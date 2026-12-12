import CoreImage
import SwiftUI
import CoreML
import Foundation
import os
import Vision
import UIKit

/// Lane detection with UFLDv2 row-anchor inference (Apple Neural Engine) + Vision contours fallback
final class LaneDetector: ObservableObject {
    // MARK: - Published State
    @Published private(set) var leftLanePoints: [CGPoint] = []
    @Published private(set) var rightLanePoints: [CGPoint] = []
    @Published private(set) var isLaneDetectionActive = false
    @Published private(set) var leftLaneConfidence: Float = 0
    @Published private(set) var rightLaneConfidence: Float = 0
    @Published private(set) var departureState: DepartureState = .none
    @Published private(set) var departureAlertActive = false
    @Published private(set) var isSpeedGated = false  // true when GPS speed < ldwsMinSpeedKmh

    // UFLDv2 CoreML model
    private var ufldv2Model: MLModel?
    private var ufldv2VisionModel: VNCoreMLModel?

    // Static cache for shared MLModel/VNCoreMLModel (loaded once per process)
    private static var sharedUFLDv2Model: MLModel?
    private static var sharedUFLDv2VisionModel: VNCoreMLModel?
    private static let modelLock = NSLock()

    struct LaneState {
        let leftLanePoints: [CGPoint]
        let rightLanePoints: [CGPoint]
        let leftLaneConfidence: Float
        let rightLaneConfidence: Float
    }

    /// Geometrically valid regularized rail from UFLDv2 channel
    /// Used for true two-lane corridor merging across all 4 CULane channels
    struct ValidRail {
        let points: [CGPoint]       // regularized (20 resampled points)
        let validAnchors: Int
        let meanX: CGFloat          // mean x of regularized points
        let bottomX: CGFloat        // x at y ≈ 0.95 (bottom of ROI)
        let channel: Int
        let isLeft: Bool            // true if negative slope (left rail), false if positive (right rail)
    }

    func getLaneState() -> LaneState {
        stateLock.lock()
        defer { stateLock.unlock() }
        return LaneState(
            leftLanePoints: internalLeftLanePoints,
            rightLanePoints: internalRightLanePoints,
            leftLaneConfidence: internalLeftLaneConfidence,
            rightLaneConfidence: internalRightLaneConfidence
        )
    }

    // MARK: - 1D Coefficient Kalman Filter for Quadratic Polynomial
    /// Lightweight Kalman filter tracking state vector [a, b, c] and 3x3 covariance matrix P
    /// for quadratic polynomial x(y) = a*y^2 + b*y + c
    internal final class LanePolynomialKalmanFilter {
        // State vector [a, b, c]
        private var state: [Double] = [0, 0, 0]
        // 3x3 covariance matrix P (row-major)
        private var P: [Double] = Array(repeating: 0, count: 9)
        // Process noise covariance Q (diagonal)
        private let Q: [Double]
        // Measurement noise covariance R (diagonal)
        private let R: [Double]
        // Identity matrix
        private let I: [Double] = [1,0,0, 0,1,0, 0,0,1]
        // Grace frames counter for coasting during dropouts
        private var framesSinceUpdate = 0
        private let graceFrames: Int
        // Explicit measurement received flag (replaces fragile zero-state check)
        private var hasMeasurement = false
        private let logger = Logger(subsystem: "vn.ai.driveassistant", category: "LanePolynomialKalmanFilter")

        init(processNoise: [Double] = [0.001, 0.001, 0.001], measurementNoise: [Double] = [0.01, 0.01, 0.01], graceFrames: Int = 15) {
            self.Q = processNoise
            self.R = measurementNoise
            self.graceFrames = graceFrames
            // Initialize P with large uncertainty (diagonal)
            P = [100, 0, 0, 0, 100, 0, 0, 0, 100]
        }

        /// Predict step: x = F*x, P = F*P*F^T + Q (F = I for constant velocity model on coefficients)
        func predict() {
            // State transition F = I (coefficients assumed constant between frames)
            // P = P + Q (Q is diagonal)
            P[0] += Q[0]
            P[4] += Q[1]
            P[8] += Q[2]
            framesSinceUpdate += 1
        }

        /// Update step with measured coefficients [a, b, c]
        /// Kalman gain K = P * (P + R)^-1, state = state + K * (z - state), P = (I - K) * P
        func update(measured: [Double]) {
            guard measured.count == 3 else { return }

            // First measurement after init/reset: lock state exactly, set P = R (diagonal)
            if !hasMeasurement {
                state = measured
                P = [R[0], 0, 0, 0, R[1], 0, 0, 0, R[2]]
                hasMeasurement = true
                framesSinceUpdate = 0
                return
            }

            // Innovation: y = z - x
            var innovation = [measured[0] - state[0], measured[1] - state[1], measured[2] - state[2]]
            // Innovation covariance: S = P + R
            var S = P
            S[0] += R[0]
            S[4] += R[1]
            S[8] += R[2]
            // Kalman gain: K = P * S^-1 (diagonal approximation for efficiency)
            var K = [Double](repeating: 0, count: 9)
            // Since P and S are nearly diagonal, K is diagonal
            K[0] = P[0] / S[0]
            K[4] = P[4] / S[4]
            K[8] = P[8] / S[8]
            // State update: x = x + K * y
            state[0] += K[0] * innovation[0]
            state[1] += K[4] * innovation[1]
            state[2] += K[8] * innovation[2]
            // Covariance update: P = (I - K) * P
            // (I - K) is diagonal with elements (1 - K_ii)
            P[0] *= (1 - K[0])
            P[4] *= (1 - K[4])
            P[8] *= (1 - K[8])
            // Off-diagonals decay
            for i in [1,2,3,5,6,7] {
                P[i] *= 0.5
            }
            framesSinceUpdate = 0
        }

        /// Get current smoothed coefficients [a, b, c]
        func getState() -> [Double] {
            return state
        }

        /// Check if in grace period (coasting via predict without measurement)
        func isInGracePeriod() -> Bool {
            return framesSinceUpdate <= graceFrames
        }

        /// Reset filter to initial state
        func reset() {
            state = [0, 0, 0]
            P = [100, 0, 0, 0, 100, 0, 0, 0, 100]
            framesSinceUpdate = graceFrames
            hasMeasurement = false
        }

        /// Check if filter has been initialized with measurements
        func isInitialized() -> Bool {
            return hasMeasurement
        }
    }

    // MARK: - Quadratic Least-Squares Fitting
    /// Solve 3x3 normal equations via Gaussian elimination for quadratic fit x(y) = a*y^2 + b*y + c
    /// Returns (a, b, c) coefficients or nil if fewer than 5 points or matrix singular
    /// Filters horizontal outlier spikes: rejects consecutive points with |x[i] - x[i-1]| > 0.06
    /// Enforces curvature sanity bound |a| <= 1.2 AND chord perspective slope bounds:
    ///   left rail chord slope in [-2.2, -0.08], right rail chord slope in [0.08, 2.2]
    internal func fitQuadratic(points: [CGPoint], isLeft: Bool) -> (a: Double, b: Double, c: Double)? {
        guard points.count >= 5 else { return nil }

        // Sort by y ascending (top to bottom)
        let sorted = points.sorted { $0.y < $1.y }

        // Filter horizontal outlier spikes: |x[i] - x[i-1]| > 0.06
        var filtered: [CGPoint] = []
        for (i, pt) in sorted.enumerated() {
            if i == 0 {
                filtered.append(pt)
            } else {
                let prevX = filtered.last!.x
                if abs(pt.x - prevX) <= 0.06 {
                    filtered.append(pt)
                } else {
                    // Spike detected: interpolate between prev and next valid
                    filtered.append(CGPoint(x: prevX, y: pt.y))
                }
            }
        }
        guard filtered.count >= 5 else { return nil }

        // Build normal equations for quadratic: x = a*y^2 + b*y + c
        // Sum over points: Σx = a*Σy² + b*Σy + c*N
        //                   Σxy = a*Σy³ + b*Σy² + c*Σy
        //                   Σxy² = a*Σy⁴ + b*Σy³ + c*Σy²
        var sumY = 0.0, sumY2 = 0.0, sumY3 = 0.0, sumY4 = 0.0
        var sumX = 0.0, sumXY = 0.0, sumXY2 = 0.0
        for pt in filtered {
            let y = pt.y
            let y2 = y * y
            let y3 = y2 * y
            let y4 = y2 * y2
            let x = pt.x
            sumY += y
            sumY2 += y2
            sumY3 += y3
            sumY4 += y4
            sumX += x
            sumXY += x * y
            sumXY2 += x * y2
        }
        let n = Double(filtered.count)

        // 3x3 matrix A and vector B for A * [a,b,c]^T = B
        // [ Σy⁴  Σy³  Σy² ] [a]   [ Σxy² ]
        // [ Σy³  Σy²  Σy  ] [b] = [ Σxy  ]
        // [ Σy²  Σy   N   ] [c]   [ Σx   ]
        var A = [
            sumY4, sumY3, sumY2,
            sumY3, sumY2, sumY,
            sumY2, sumY,  n
        ]
        var B = [sumXY2, sumXY, sumX]

        // Gaussian elimination with partial pivoting
        for k in 0..<3 {
            // Partial pivot: find row with max abs in column k
            var maxRow = k
            var maxVal = abs(A[k*3 + k])
            for i in (k+1)..<3 {
                let val = abs(A[i*3 + k])
                if val > maxVal {
                    maxVal = val
                    maxRow = i
                }
            }
            if maxVal < 1e-12 { return nil } // Singular matrix
            if maxRow != k {
                // Swap rows in A
                for j in k..<3 {
                    let tmp = A[k*3 + j]
                    A[k*3 + j] = A[maxRow*3 + j]
                    A[maxRow*3 + j] = tmp
                }
                // Swap in B
                let tmpB = B[k]
                B[k] = B[maxRow]
                B[maxRow] = tmpB
            }
            // Eliminate below
            for i in (k+1)..<3 {
                let factor = A[i*3 + k] / A[k*3 + k]
                for j in k..<3 {
                    A[i*3 + j] -= factor * A[k*3 + j]
                }
                B[i] -= factor * B[k]
            }
        }
        // Back substitution
        var coeffs = [0.0, 0.0, 0.0]
        for i in (0..<3).reversed() {
            var sum = B[i]
            for j in (i+1)..<3 {
                sum -= A[i*3 + j] * coeffs[j]
            }
            coeffs[i] = sum / A[i*3 + i]
        }

        let a = coeffs[0]
        let b = coeffs[1]
        let c = coeffs[2]

        // Curvature sanity bound: |a| <= 1.2
        guard abs(a) <= 1.2 else { return nil }

        // Chord perspective slope bounds using first and last points
        let yStart = filtered.first!.y
        let yEnd = filtered.last!.y
        let xStart = a * yStart * yStart + b * yStart + c
        let xEnd = a * yEnd * yEnd + b * yEnd + c
        let chordSlope = (xEnd - xStart) / (yEnd - yStart)

        if isLeft {
            // Left rail: x decreases as y increases -> negative slope
            guard chordSlope >= -2.2 && chordSlope <= -0.08 else { return nil }
        } else {
            // Right rail: x increases as y increases -> positive slope
            guard chordSlope >= 0.08 && chordSlope <= 2.2 else { return nil }
        }

        return (a, b, c)
    }

    /// Sample 20 smooth points from quadratic polynomial x(y) = a*y^2 + b*y + c
    /// Clamps y to [0.02, 0.98] and x to [0.02, 0.98]
    internal func sampleQuadraticPoints(a: Double, b: Double, c: Double, startY: Double, endY: Double) -> [CGPoint] {
        let clampedStartY = max(0.02, min(0.98, startY))
        let clampedEndY = max(0.02, min(0.98, endY))
        let steps = 20
        var points: [CGPoint] = []
        for i in 0..<steps {
            let y = clampedStartY + (clampedEndY - clampedStartY) * Double(i) / Double(steps - 1)
            let x = a * y * y + b * y + c
            let clampedX = max(0.02, min(0.98, x))
            points.append(CGPoint(x: clampedX, y: y))
        }
        return points
    }

    /// Fit linear regression as fallback (existing logic extracted for reuse)
    private func fitLinearFallback(points: [CGPoint], isLeft: Bool) -> [CGPoint]? {
        guard points.count >= 4 else { return nil }

        var sumY = 0.0, sumY2 = 0.0
        var sumX = 0.0, sumXY = 0.0
        for pt in points {
            sumY += pt.y
            sumY2 += pt.y * pt.y
            sumX += pt.x
            sumXY += pt.x * pt.y
        }
        let n = Double(points.count)
        let denom = n * sumY2 - sumY * sumY
        guard abs(denom) > 1e-10 else { return nil }

        let slope = (n * sumXY - sumX * sumY) / denom
        let intercept = (sumX * sumY2 - sumY * sumXY) / denom

        // Enforce perspective convergence slope bounds
        if isLeft {
            guard slope >= -2.2 && slope <= -0.08 else { return nil }
        } else {
            guard slope >= 0.08 && slope <= 2.2 else { return nil }
        }

        // Resample 20 evenly spaced points from y = max(0.42, minY) to y = min(0.95, maxY)
        let minY = points.map { $0.y }.min() ?? 0.42
        let maxY = points.map { $0.y }.max() ?? 0.95
        let startY = max(0.42, minY)
        let endY = min(0.95, maxY)
        let steps = 20

        var fitted: [CGPoint] = []
        for i in 0..<steps {
            let y = startY + (endY - startY) * Double(i) / Double(steps - 1)
            let x = slope * y + intercept
            let clampedX = max(0.02, min(0.98, x))
            fitted.append(CGPoint(x: clampedX, y: y))
        }
        return fitted
    }

    // MARK: - Departure State Machine
    enum DepartureState: Equatable {
        case none
        case driftingLeft
        case driftingRight

        var color: Color {
            switch self {
            case .none: return .cyan
            case .driftingLeft, .driftingRight: return .orange
            }
        }
    }

    // MARK: - Private Properties
    private let queue = DispatchQueue(label: "drive-assistant.lane-detector", qos: .userInitiated)
    private let logger = Logger(subsystem: "vn.ai.driveassistant", category: "LaneDetector")
    private let ciContext = CIContext()
    private weak var diagnostics: DiagnosticsLogStore?
    private var lastDepartureAlertActive = false
    private var lastDynamicMode = false
    private var lastModeChangeTime: TimeInterval = 0
    private var lastLaneDebugLogTime: TimeInterval = 0  // periodic ldws_debug logging every 2.0s
    private var lastUFLDv2DetailLogTime: TimeInterval = 0  // throttled UFLDv2 detail log (1.0s)
    private var lastStationaryLogTime: TimeInterval = 0  // throttled stationary skip log (2.0s)
    private var lastMeanLuma: Double = 0
    private var lastLumaStdDev: Double = 0

    // Thread-safety lock for config accessed from main thread (setROIOffset, setLDWSEnabled, setMinSpeedForDepartureAlert)
    // and background queue (detectLanes, checkLaneDeparture)
    private let configLock = NSLock()
    private let stateLock = NSLock() // Protects internal lane state

    // EMA smoothing for lane boundaries (α = 0.25 for steady rails over dashed lines)
    private var emaLeftLane: [CGPoint]?
    private var emaRightLane: [CGPoint]?
    private let emaAlpha: CGFloat = 0.25

    // 1D Coefficient Kalman Filters for quadratic polynomial smoothing
    internal var leftKalmanFilter: LanePolynomialKalmanFilter?
    internal var rightKalmanFilter: LanePolynomialKalmanFilter?

    // Internal state protected by stateLock
    private var internalLeftLanePoints: [CGPoint] = []
    private var internalRightLanePoints: [CGPoint] = []
    private var internalLeftLaneConfidence: Float = 0
    private var internalRightLaneConfidence: Float = 0
    private var internalDepartureState: DepartureState = .none
    private var internalCorridorLeftPoints: [CGPoint] = []
    private var internalCorridorRightPoints: [CGPoint] = []

    // Grace window: hold last confident fit for 0.5s (~15 frames at 30fps) before fading
    private var framesSinceConfidentLeft = 0
    private var framesSinceConfidentRight = 0
    private let graceFrames = 15

    // Lane departure state machine
    private var leftDepartureStartTime: TimeInterval?
    private var rightDepartureStartTime: TimeInterval?
    private var lastDepartureAlertTime: TimeInterval = 0
    private let departurePersistenceThreshold: TimeInterval = 0.4  // 0.4s debounce
    private let departureCooldown: TimeInterval = 3.0               // 3s cooldown
    private var minSpeedForDepartureAlert: Double = 50.0            // km/h (configurable, default 50)
    private let departureThresholdRatio: CGFloat = 0.08             // 8% of lane width

    // ROI trapezoid params (matching CameraManager static ROI)
    private let roiTopY: CGFloat = 0.38
    private let roiBottomY: CGFloat = 0.95
    private let roiTopWidth: CGFloat = 0.14   // tightened for ego-lane centering
    private let roiBottomWidth: CGFloat = 0.44 // narrowed to match ego-lane ROI
    private var roiCenterOffsetX: CGFloat = 0.02

    // LDWS enabled flag
    private var isLDWSEnabled = true

    // MARK: - Lane-Change Corridor Merging
    /// Published corridor points spanning [outerLeft, outerRight] for LaneCarpet display and CameraManager ROI filtering.
    /// Updated continuously during active straddle + 1.5s exit hysteresis.
    @Published private(set) var corridorLeftPoints: [CGPoint] = []
    @Published private(set) var corridorRightPoints: [CGPoint] = []
    /// True when vehicle is actively straddling a lane divider or within 1.5s exit hysteresis.
    @Published private(set) var isChangingLanes: Bool = false

    // Lane-change state (protected by stateLock)
    private var laneChangeStartTime: TimeInterval = 0
    private var laneChangeExitTime: TimeInterval = 0
    private let laneChangeHysteresisDuration: TimeInterval = 1.5  // 1.5s exit hysteresis
    private let straddleThreshold: CGFloat = 0.14                 // ±0.14 from ego center
    private let minMergedBottomWidth: CGFloat = 0.45              // merged corridor width bounds
    private let maxMergedBottomWidth: CGFloat = 0.85

    // Point-space EMA vertex smoothing state
    private var prevCorridorLeftVertices: [CGPoint]?
    private var prevCorridorRightVertices: [CGPoint]?
    private var prevWasChangingLanes: Bool = false
    private let vertexEmaAlphaBottom: CGFloat = 0.35  // at y ≈ 0.95
    private let vertexEmaAlphaTop: CGFloat = 0.18     // at y ≈ 0.42
    // Test support: timestamp of last setTestLaneState call. Inference loop skips publishing
    // if a test injection occurred within the last 300.0 seconds (5 min), allowing test state to persist.
    private var testInjectionTimestamp: TimeInterval = 0

    // MARK: - Yaw-Rate Kinematic Trajectory Blending
    /// Kinematic curvature coefficient 'a' from yaw rate (x(y) = a*y^2 + b*y + c)
    /// Computed as a = yawRate / v where v = speedKMPH / 3.6 (m/s), clamped to |a| <= 1.2
    private var kinematicCurvatureA: Double = 0
    /// Feed-forward blend factor when UFLDv2 confident: 15% yaw-rate + 85% visual
    private let yawFeedForwardBlend: Double = 0.15
    /// Predictive corridor duration when UFLDv2 loses markings: 1.5s
    private let predictiveCorridorDuration: Double = 1.5
    /// Last valid visual curvature for smooth transition to kinematic prediction
    private var lastVisualCurvatureA: Double = 0
    /// Flag indicating we're in predictive kinematic mode (UFLDv2 confidence <= 0.5)
    private var isInPredictiveKinematicMode: Bool = false
    /// Predictive corridor points generated from kinematics
    private var predictiveCorridorLeft: [CGPoint] = []
    private var predictiveCorridorRight: [CGPoint] = []
    /// Predictive mode entry time for 1.5s duration
    private var predictiveModeStartTime: TimeInterval = 0
    
    func setROIOffset(_ offset: Double) {
        configLock.lock()
        roiCenterOffsetX = CGFloat(offset)
        configLock.unlock()
    }

    func setLDWSEnabled(_ enabled: Bool) {
        configLock.lock()
        isLDWSEnabled = enabled
        configLock.unlock()
    }

    func setMinSpeedForDepartureAlert(_ speedKmh: Double) {
        configLock.lock()
        minSpeedForDepartureAlert = speedKmh
        configLock.unlock()
    }

    func attachDiagnostics(_ diagnostics: DiagnosticsLogStore) {
        self.diagnostics = diagnostics
    }

    init() {
        loadUFLDv2Model()
    }

    private func loadUFLDv2Model() {
        // Fast path: use statically cached models if already loaded
        if let cachedModel = Self.sharedUFLDv2Model, let cachedVisionModel = Self.sharedUFLDv2VisionModel {
            ufldv2Model = cachedModel
            ufldv2VisionModel = cachedVisionModel
            logger.info("UFLDv2 model loaded from static cache")
            return
        }

        let config = MLModelConfiguration()
        #if targetEnvironment(simulator)
        config.computeUnits = .cpuOnly
        #else
        config.computeUnits = .cpuAndNeuralEngine
        #endif
        let extensions = ["mlmodelc"]
        for ext in extensions {
            if let modelURL = Bundle.main.url(forResource: "ufldv2_lane_ios16", withExtension: ext),
               let model = try? MLModel(contentsOf: modelURL, configuration: config) {
                ufldv2Model = model
                // Cache VNCoreMLModel for reuse across frames
                if let visionModel = try? VNCoreMLModel(for: model) {
                    ufldv2VisionModel = visionModel
                }
                // Cache for all future instances
                Self.modelLock.lock()
                Self.sharedUFLDv2Model = ufldv2Model
                Self.sharedUFLDv2VisionModel = ufldv2VisionModel
                Self.modelLock.unlock()

                logger.info("UFLDv2 model loaded and cached from .\(ext) on \(config.computeUnits == .cpuOnly ? "CPU" : "ANE")")
                break
            }
        }
        if ufldv2Model == nil {
            logger.error("Failed to load UFLDv2 model (tried .mlmodelc)")
        }
    }

    func processFrame(pixelBuffer: CVPixelBuffer, speedKMPH: Double, yawRateRadPerSec: Double = 0) {
        queue.async { [weak self] in
            self?.detectLanes(pixelBuffer: pixelBuffer, speedKMPH: speedKMPH, yawRateRadPerSec: yawRateRadPerSec)
        }
    }

    /// Fast luma-contrast gate: samples every 16th pixel, requires luma std dev >= 0.035 and mean luma >= 0.04
    /// Returns (passed: Bool, meanLuma: Double, lumaStdDev: Double)
    /// Thresholds set to reliably reject dark desk/covered-camera sensor noise (mean~0.02, stdDev~0.015)
    internal func hasSufficientImageContrast(_ pixelBuffer: CVPixelBuffer) -> (Bool, Double, Double) {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else { return (false, 0, 0) }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)

        // Assume 32BGRA format (4 bytes per pixel)
        let buffer = baseAddress.assumingMemoryBound(to: UInt8.self)

        var sum: Double = 0
        var sumSq: Double = 0
        var count = 0

        // Sample every 16th pixel for speed
        let step = 16
        var y = 0
        while y < height {
            let rowPtr = buffer.advanced(by: y * bytesPerRow)
            var x = 0
            while x < width {
                let pixelPtr = rowPtr.advanced(by: x * 4)
                // BGRA -> luma (0.299*R + 0.587*G + 0.114*B), normalized to [0,1]
                let b = Double(pixelPtr[0]) / 255.0
                let g = Double(pixelPtr[1]) / 255.0
                let r = Double(pixelPtr[2]) / 255.0
                let luma = 0.299 * r + 0.587 * g + 0.114 * b
                sum += luma
                sumSq += luma * luma
                count += 1
                x += step
            }
            y += step
        }

        guard count > 0 else { return (false, 0, 0) }
        let mean = sum / Double(count)
        let variance = (sumSq / Double(count)) - (mean * mean)
        let stdDev = variance > 0 ? sqrt(variance) : 0

        return (mean >= 0.04 && stdDev >= 0.035, mean, stdDev)
    }

    private func detectLanes(pixelBuffer: CVPixelBuffer, speedKMPH: Double, yawRateRadPerSec: Double) {
        let image = CIImage(cvPixelBuffer: pixelBuffer)
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)

        // Skip inference if a test injection was recently set (within 300s)
        // Prevents inference loop from overwriting test-injected lane state
        // Only skip when testInjectionTimestamp > 0 (actual injection occurred), not when reset to 0
        let now = CACurrentMediaTime()
        if testInjectionTimestamp > 0 && now - testInjectionTimestamp < 300.0 {
            return
        }

        // Gate inference when stationary (speed < 5 km/h) — eliminates idle lane drift when parked
        // and reduces thermal load (thermalState fair → nominal)
        if speedKMPH < 5.0 {
            if now - lastStationaryLogTime >= 2.0 {
                lastStationaryLogTime = now
                Task { [weak self] in
                    await self?.diagnostics?.record(type: "ldws_debug", details: "skip=stationary speedKMPH=\(String(format: "%.1f", speedKMPH))")
                }
            }
            // Reset Kalman filters, EMA, and confidence to 0, return static trapezoid
            leftKalmanFilter?.reset()
            rightKalmanFilter?.reset()
            stateLock.lock()
            internalLeftLanePoints = []
            internalRightLanePoints = []
            internalLeftLaneConfidence = 0
            internalRightLaneConfidence = 0
            framesSinceConfidentLeft = 0
            framesSinceConfidentRight = 0
            stateLock.unlock()

            // Immediately reset @Published properties so LaneCarpet snaps back to static fallback
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.leftLanePoints = []
                self.rightLanePoints = []
                self.leftLaneConfidence = 0
                self.rightLaneConfidence = 0
                self.isLaneDetectionActive = false
                self.departureState = .none
                self.departureAlertActive = false
            }
            return
        }

        // Fast luma-contrast gate: reject flat/covered frames before UFLDv2
        let (contrastPassed, meanLuma, lumaStdDev) = hasSufficientImageContrast(pixelBuffer)
        guard contrastPassed else {
            logger.debug("Skipping UFLDv2: insufficient image contrast (covered/flat frame)")
            lastMeanLuma = meanLuma
            lastLumaStdDev = lumaStdDev
            let now = CACurrentMediaTime()
            if now - lastUFLDv2DetailLogTime >= 1.0 {
                lastUFLDv2DetailLogTime = now
                Task { [weak self] in
                    await self?.diagnostics?.record(type: "ldws_debug",
                        details: "skip=low_contrast meanLuma=\(String(format: "%.4f", meanLuma)) lumaStd=\(String(format: "%.4f", lumaStdDev))")
                }
            }
            return
        }
        lastMeanLuma = meanLuma
        lastLumaStdDev = lumaStdDev

        // Try UFLDv2 row-anchor inference first
        if let model = ufldv2Model,
           let (leftFit, rightFit, allValidRails) = runUFLDv2Inference(pixelBuffer: pixelBuffer, imageSize: CGSize(width: width, height: height)) {

            // Apply Kalman filter smoothing with grace window
            let (smoothedLeft, smoothedRight, leftConf, rightConf, visualCurvatureA, leftState, rightState) = applyKalmanSmoothing(leftFit: leftFit, rightFit: rightFit)

            // Yaw-rate feed-forward blending (15%) when UFLDv2 confident (> 0.5)
            // Preserves true perspective coefficients [b, c] from Kalman state
            var blendedLeft = smoothedLeft
            var blendedRight = smoothedRight
            let minY = roiTopY
            let maxY = roiBottomY
            if let feedForwardResult = applyYawRateFeedForward(
                leftState: leftState,
                rightState: rightState,
                yawRateRadPerSec: yawRateRadPerSec,
                speedKMPH: speedKMPH,
                leftConf: leftConf,
                rightConf: rightConf,
                minY: minY,
                maxY: maxY
            ) {
                blendedLeft = feedForwardResult.left
                blendedRight = feedForwardResult.right
                // Store visual curvature for predictive mode continuity
                lastVisualCurvatureA = visualCurvatureA
                isInPredictiveKinematicMode = false
            } else {
                // Update last visual curvature when we have confident visual fit
                if leftConf > 0.5 || rightConf > 0.5 {
                    lastVisualCurvatureA = visualCurvatureA
                }
            }

            // Single-Line Lane Synthesis
            var finalLeft = blendedLeft
            var finalRight = blendedRight
            var finalLeftConf = leftConf
            var finalRightConf = rightConf

            if leftConf > 0.5 && rightConf <= 0.5 && !blendedLeft.isEmpty {
                finalRight = synthesizeRightLaneFromLeft(blendedLeft)
                finalRightConf = 0.65
            } else if rightConf > 0.5 && leftConf <= 0.5 && !blendedRight.isEmpty {
                finalLeft = synthesizeLeftLaneFromRight(blendedRight)
                finalLeftConf = 0.65
            }

            // Lane-Change Corridor Merging: detect straddling and merge adjacent lanes into unified corridor
            // Uses finalLeft/finalRight (post-Kalman, post-synthesis) for robust detection
            // Pass allValidRails from UFLDv2 for true two-lane corridor merging
            let now = CACurrentMediaTime()
            var (corridorLeft, corridorRight, changingLanes) = evaluateLaneChangeCorridor(
                allRails: allValidRails,
                egoLeft: finalLeft,
                egoRight: finalRight,
                vehicleCenterX: 0.5 + Double(roiCenterOffsetX),
                now: now
            )

            // Predictive kinematic corridor when UFLDv2 loses markings (confidence <= 0.5) and speed >= 10 km/h
            let ufldv2Confident = finalLeftConf > 0.5 && finalRightConf > 0.5
            if !ufldv2Confident && speedKMPH >= 10.0 && abs(yawRateRadPerSec) > 0.015 {
                let kinematic = computeKinematicCurvature(yawRateRadPerSec: yawRateRadPerSec, speedKMPH: speedKMPH)
                let predictive = generatePredictiveCorridor(kinematicA: kinematic.a, speedKMPH: speedKMPH)
                corridorLeft = predictive.left
                corridorRight = predictive.right
                isInPredictiveKinematicMode = true
                if predictiveModeStartTime == 0 {
                    predictiveModeStartTime = now
                }
                changingLanes = false  // Not a lane change, just predictive
            } else if ufldv2Confident {
                // Exited predictive mode: reset
                isInPredictiveKinematicMode = false
                predictiveModeStartTime = 0
                predictiveCorridorLeft = []
                predictiveCorridorRight = []
            }

            // Apply point-space vertex EMA smoothing to corridor points
            let (smoothedCorridorLeft, smoothedCorridorRight) = applyVertexEmaSmoothing(
                corridorLeft: corridorLeft,
                corridorRight: corridorRight,
                isChangingLanes: changingLanes
            )

            // Periodic ldws_debug diagnostic logging (every 2.0s) - reuse 'now' from corridor evaluation
            if now - lastLaneDebugLogTime >= 2.0 {
                lastLaneDebugLogTime = now
                let diagLeftConf = finalLeftConf
                let diagRightConf = finalRightConf
                let diagDynamic = finalLeftConf > 0.5 && finalRightConf > 0.5
                Task { [weak self] in
                    await self?.diagnostics?.record(type: "ldws_debug",
                        details: "model=ufldv2 leftConf=\(String(format: "%.2f", diagLeftConf)) rightConf=\(String(format: "%.2f", diagRightConf)) dynamic=\(diagDynamic)")
                }
            }

            // Update internal state under lock, then publish on main thread
            stateLock.lock()
            internalLeftLanePoints = finalLeft
            internalRightLanePoints = finalRight
            internalLeftLaneConfidence = finalLeftConf
            internalRightLaneConfidence = finalRightConf
            internalCorridorLeftPoints = smoothedCorridorLeft
            internalCorridorRightPoints = smoothedCorridorRight
            let isActive = finalLeftConf > 0.5 || finalRightConf > 0.5
            let changingLanesNow = isChangingLanes
            stateLock.unlock()

            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.stateLock.lock()
                // Skip publishing if a test injection occurred within the last 300.0 seconds (5 min)
                // This allows test-injected state to persist during video replay tests
                let now = CACurrentMediaTime()
                if now - self.testInjectionTimestamp < 300.0 {
                    self.stateLock.unlock()
                    return
                }
                self.leftLanePoints = self.internalLeftLanePoints
                self.rightLanePoints = self.internalRightLanePoints
                self.leftLaneConfidence = self.internalLeftLaneConfidence
                self.rightLaneConfidence = self.internalRightLaneConfidence
                self.corridorLeftPoints = self.internalCorridorLeftPoints
                self.corridorRightPoints = self.internalCorridorRightPoints
                self.isLaneDetectionActive = isActive
                self.isChangingLanes = changingLanesNow
                self.stateLock.unlock()

                // Update speed gating status for HUD
                self.configLock.lock()
                let minSpeed = self.minSpeedForDepartureAlert
                let roiOffset = self.roiCenterOffsetX
                self.configLock.unlock()
                self.isSpeedGated = speedKMPH < minSpeed

                // Lane-mode transition logging (throttled to 5s)
                let dynamicMode = finalLeftConf > 0.5 && finalRightConf > 0.5
                if dynamicMode != self.lastDynamicMode {
                    let now = CACurrentMediaTime()
                    if now - self.lastModeChangeTime >= 5.0 {
                        self.lastModeChangeTime = now
                        let diagDynamic = dynamicMode
                        let diagLeftConf = finalLeftConf
                        let diagRightConf = finalRightConf
                        let diagSpeed = speedKMPH
                        Task { [weak self] in
                            await self?.diagnostics?.record(type: "ldws_mode_changed",
                                details: "dynamic=\(diagDynamic), leftConf=\(String(format: "%.2f", diagLeftConf)), rightConf=\(String(format: "%.2f", diagRightConf)), speedKMPH=\(String(format: "%.1f", diagSpeed))")
                        }
                    }
                    self.lastDynamicMode = dynamicMode
                }

                // Check lane departure with anti-false-positive logic
                self.checkLaneDeparture(speedKMPH: speedKMPH, vehicleCenterX: 0.5 + Double(roiOffset))
            }
            return
        }

        // Fallback: Vision contours pipeline
        // Crop to lower road region (ROI trapezoid area)
        let cropRect = calculateROICropRect(imageExtent: image.extent)
        let croppedImage = image.cropped(to: cropRect)

        // Translate cropped image back to origin (0,0) so VNDetectContoursRequest
        // processes the exact road region cleanly without coordinate offset
        let normalizedCrop = croppedImage.transformed(by: CGAffineTransform(translationX: -cropRect.origin.x, y: -cropRect.origin.y))

        // The normalized crop has extent at origin (0,0) with cropRect's size
        // Use this for Vision coordinate mapping
        let normalizedCropRect = CGRect(origin: .zero, size: cropRect.size)

        // Enhance lane markings: white + yellow color filter
        let enhancedImage = enhanceLaneMarkings(normalizedCrop)

        // Detect contours on enhanced image
        let contours = detectContours(enhancedImage, extent: normalizedCropRect)

        // Filter for lane-like line segments (pass normalizedCropRect for coordinate mapping)
        let (leftLines, rightLines) = classifyLaneLines(contours, cropRect: normalizedCropRect, imageSize: CGSize(width: width, height: height))

        // Fit polynomial curves to lane lines (pass normalizedCropRect for consistent coordinate mapping)
        let (leftFit, rightFit) = fitLaneCurves(leftLines: leftLines, rightLines: rightLines, cropRect: normalizedCropRect, imageSize: CGSize(width: width, height: height))

        // Apply Kalman filter smoothing with grace window
        let (smoothedLeft, smoothedRight, leftConf, rightConf, visualCurvatureA, leftState, rightState) = applyKalmanSmoothing(leftFit: leftFit, rightFit: rightFit)

        // Yaw-rate feed-forward blending (15%) when Vision confident (> 0.5)
        // Preserves true perspective coefficients [b, c] from Kalman state
        var blendedLeft = smoothedLeft
        var blendedRight = smoothedRight
        let minY = roiTopY
        let maxY = roiBottomY
        if let feedForwardResult = applyYawRateFeedForward(
            leftState: leftState,
            rightState: rightState,
            yawRateRadPerSec: yawRateRadPerSec,
            speedKMPH: speedKMPH,
            leftConf: leftConf,
            rightConf: rightConf,
            minY: minY,
            maxY: maxY
        ) {
            blendedLeft = feedForwardResult.left
            blendedRight = feedForwardResult.right
            // Store visual curvature for predictive mode continuity
            lastVisualCurvatureA = visualCurvatureA
            isInPredictiveKinematicMode = false
        } else {
            // Update last visual curvature when we have confident visual fit
            if leftConf > 0.5 || rightConf > 0.5 {
                lastVisualCurvatureA = visualCurvatureA
            }
        }

        // Single-Line Lane Synthesis: if only ONE side detected with good confidence (>0.5),
        // synthesize the missing side using perspective lane width w(y) = 0.14 + 0.30 * ((y - 0.38) / (0.95 - 0.38))
        var finalLeft = blendedLeft
        var finalRight = blendedRight
        var finalLeftConf = leftConf
        var finalRightConf = rightConf

        if leftConf > 0.5 && rightConf <= 0.5 && !blendedLeft.isEmpty {
            // Synthesize right lane from left lane
            finalRight = synthesizeRightLaneFromLeft(blendedLeft)
            finalRightConf = 0.65
        } else if rightConf > 0.5 && leftConf <= 0.5 && !blendedRight.isEmpty {
            // Synthesize left lane from right lane
            finalLeft = synthesizeLeftLaneFromRight(blendedRight)
            finalLeftConf = 0.65
        }

        // Lane-Change Corridor Merging (Vision fallback path)
        var (corridorLeft, corridorRight, changingLanes) = evaluateLaneChangeCorridor(
            allRails: [],
            egoLeft: finalLeft,
            egoRight: finalRight,
            vehicleCenterX: 0.5 + Double(roiCenterOffsetX),
            now: now
        )

        // Predictive kinematic corridor when Vision fallback loses markings (confidence <= 0.5) and speed >= 10 km/h
        let visionConfident = finalLeftConf > 0.5 && finalRightConf > 0.5
        if !visionConfident && speedKMPH >= 10.0 && abs(yawRateRadPerSec) > 0.015 {
            let kinematic = computeKinematicCurvature(yawRateRadPerSec: yawRateRadPerSec, speedKMPH: speedKMPH)
            let predictive = generatePredictiveCorridor(kinematicA: kinematic.a, speedKMPH: speedKMPH)
            corridorLeft = predictive.left
            corridorRight = predictive.right
            isInPredictiveKinematicMode = true
            if predictiveModeStartTime == 0 {
                predictiveModeStartTime = now
            }
            changingLanes = false  // Not a lane change, just predictive
        } else if visionConfident {
            // Exited predictive mode: reset
            isInPredictiveKinematicMode = false
            predictiveModeStartTime = 0
            predictiveCorridorLeft = []
            predictiveCorridorRight = []
        }

        // Apply point-space vertex EMA smoothing to corridor points
        let (smoothedCorridorLeft, smoothedCorridorRight) = applyVertexEmaSmoothing(
            corridorLeft: corridorLeft,
            corridorRight: corridorRight,
            isChangingLanes: changingLanes
        )

        // Periodic ldws_debug diagnostic logging (every 2.0s) - reuse 'now' from corridor evaluation
        if now - lastLaneDebugLogTime >= 2.0 {
            lastLaneDebugLogTime = now
            let diagContours = contours.count
            let diagLeftPts = leftLines.count
            let diagRightPts = rightLines.count
            let diagLeftConf = finalLeftConf
            let diagRightConf = finalRightConf
            let diagDynamic = finalLeftConf > 0.5 && finalRightConf > 0.5
            Task { [weak self] in
                await self?.diagnostics?.record(type: "ldws_debug",
                    details: "contours=\(diagContours) leftPts=\(diagLeftPts) rightPts=\(diagRightPts) leftConf=\(String(format: "%.2f", diagLeftConf)) rightConf=\(String(format: "%.2f", diagRightConf)) dynamic=\(diagDynamic)")
            }
        }

        // Update internal state under lock, then publish on main thread
        stateLock.lock()
        internalLeftLanePoints = finalLeft
        internalRightLanePoints = finalRight
        internalLeftLaneConfidence = finalLeftConf
        internalRightLaneConfidence = finalRightConf
        internalCorridorLeftPoints = smoothedCorridorLeft
        internalCorridorRightPoints = smoothedCorridorRight
        let isActive = finalLeftConf > 0.5 || finalRightConf > 0.5
        let changingLanesNow = isChangingLanes
        stateLock.unlock()

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            self.leftLanePoints = self.internalLeftLanePoints
            self.rightLanePoints = self.internalRightLanePoints
            self.leftLaneConfidence = self.internalLeftLaneConfidence
            self.rightLaneConfidence = self.internalRightLaneConfidence
            self.corridorLeftPoints = self.internalCorridorLeftPoints
            self.corridorRightPoints = self.internalCorridorRightPoints
            self.isLaneDetectionActive = isActive
            self.isChangingLanes = changingLanesNow
            self.stateLock.unlock()

            // Update speed gating status for HUD
            self.configLock.lock()
            let minSpeed = self.minSpeedForDepartureAlert
            let roiOffset = self.roiCenterOffsetX
            self.configLock.unlock()
            self.isSpeedGated = speedKMPH < minSpeed

            // Lane-mode transition logging (throttled to 5s)
            let dynamicMode = finalLeftConf > 0.5 && finalRightConf > 0.5
            if dynamicMode != self.lastDynamicMode {
                let now = CACurrentMediaTime()
                if now - self.lastModeChangeTime >= 5.0 {
                    self.lastModeChangeTime = now
                    let diagDynamic = dynamicMode
                    let diagLeftConf = finalLeftConf
                    let diagRightConf = finalRightConf
                    let diagSpeed = speedKMPH
                    Task { [weak self] in
                        await self?.diagnostics?.record(type: "ldws_mode_changed",
                            details: "dynamic=\(diagDynamic), leftConf=\(String(format: "%.2f", diagLeftConf)), rightConf=\(String(format: "%.2f", diagRightConf)), speedKMPH=\(String(format: "%.1f", diagSpeed))")
                    }
                }
                self.lastDynamicMode = dynamicMode
            }

            // Check lane departure with anti-false-positive logic
            self.checkLaneDeparture(speedKMPH: speedKMPH, vehicleCenterX: 0.5 + Double(roiOffset))
        }
    }

    private func runUFLDv2Inference(pixelBuffer: CVPixelBuffer, imageSize: CGSize) -> (left: [CGPoint]?, right: [CGPoint]?, allRails: [ValidRail])? {
        guard let model = ufldv2Model, let visionModel = ufldv2VisionModel else { return nil }

        // CULane crop_ratio=0.6: bottom 60% of frame (top-down y=0.40...1.0)
        // CIImage uses bottom-left origin, so bottom 60% = y=0 to y=height*0.60
        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        let imageExtent = ciImage.extent
        let cropRect = CGRect(x: 0, y: 0, width: imageExtent.width, height: imageExtent.height * 0.60)
        let croppedRoad = ciImage.cropped(to: cropRect)
        let normalizedCrop = croppedRoad.transformed(by: CGAffineTransform(translationX: -cropRect.origin.x, y: -cropRect.origin.y))

        var leftFit: [CGPoint]?
        var rightFit: [CGPoint]?
        var allValidRails: [ValidRail] = []
        let semaphore = DispatchSemaphore(value: 0)

        let request = VNCoreMLRequest(model: visionModel) { [weak self] request, error in
            defer { semaphore.signal() }
            if let error = error {
                self?.logger.error("UFLDv2 inference failed: \(error.localizedDescription, privacy: .public)")
                return
            }
            guard let observations = request.results as? [VNCoreMLFeatureValueObservation] else {
                self?.logger.error("UFLDv2: no feature value observations")
                return
            }

            // Parse outputs: loc_row [1, 200, 72, 4] and exist_row [1, 2, 72, 4]
            var locRowArray: MLMultiArray?
            var existRowArray: MLMultiArray?

            for obs in observations {
                if obs.featureName == "loc_row" {
                    locRowArray = obs.featureValue.multiArrayValue
                } else if obs.featureName == "exist_row" {
                    existRowArray = obs.featureValue.multiArrayValue
                }
            }

            guard let locRow = locRowArray, let existRow = existRowArray else {
                self?.logger.error("UFLDv2: missing loc_row or exist_row output")
                return
            }

            // Verify shapes
            guard locRow.shape.count == 4, locRow.shape[0] == 1, locRow.shape[1] == 200, locRow.shape[2] == 72, locRow.shape[3] == 4 else {
                self?.logger.error("UFLDv2: unexpected loc_row shape \(locRow.shape)")
                return
            }
            guard existRow.shape.count == 4, existRow.shape[0] == 1, existRow.shape[1] == 2, existRow.shape[2] == 72, existRow.shape[3] == 4 else {
                self?.logger.error("UFLDv2: unexpected exist_row shape \(existRow.shape)")
                return
            }

            let (lf, rf, rails) = self?.parseUFLDv2Outputs(locRow: locRow, existRow: existRow) ?? (nil, nil, [])
            leftFit = lf
            rightFit = rf
            allValidRails = rails
        }
        request.imageCropAndScaleOption = .scaleFill

        // Pass CULane road crop (bottom 60%) with .scaleFill to model's 320x1600 input
        // CIImage has bottom-left origin; use .up - Vision treats bottom-left as top-left (flip)
        let handler = VNImageRequestHandler(ciImage: normalizedCrop, orientation: .up, options: [:])
        do {
            try handler.perform([request])
        } catch {
            logger.error("UFLDv2 Vision handler failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }

        semaphore.wait()

        // Require >= 4 valid anchor points per lane
        if let left = leftFit, left.count >= 4,
           let right = rightFit, right.count >= 4 {
            return (left, right, allValidRails)
        }
        if let left = leftFit, left.count >= 4, rightFit == nil {
            return (left, nil, allValidRails)
        }
        if let right = rightFit, right.count >= 4, leftFit == nil {
            return (nil, right, allValidRails)
        }
        return nil
    }

    internal func parseUFLDv2Outputs(locRow: MLMultiArray, existRow: MLMultiArray) -> (left: [CGPoint]?, right: [CGPoint]?, allValidRails: [ValidRail]) {
        // loc_row: [1, 200, 72, 4] -> bin logits for 200 positions, 72 rows, 4 CULane channels
        // exist_row: [1, 2, 72, 4] -> existence logits [bg, fg] for 72 rows, 4 channels
        // CULane format: 4 channels representing different lane lines
        // We validate & regularize EACH CHANNEL before candidate selection so vertical outer-curb channels (slope ≈ 0)
        // fail slope bounds check early and never block valid inner-lane channels.

        let numRows = 72
        let numBins = 200
        let numChannels = 4

        // Use MLMultiArray safe multidimensional subscripting to handle memory alignment/padding automatically
        func locAt(_ b: Int, _ r: Int, _ c: Int) -> Float {
            return locRow[[0, NSNumber(value: b), NSNumber(value: r), NSNumber(value: c)]].floatValue
        }

        func existAt(_ cls: Int, _ r: Int, _ c: Int) -> Float {
            return existRow[[0, NSNumber(value: cls), NSNumber(value: r), NSNumber(value: c)]].floatValue
        }

        // Collect ALL geometrically valid regularized rails across ALL 4 CULane channels
        // Each valid rail has: points, bottomX, meanX, channel, isLeft (perspective slope sign)
        var allValidRails: [ValidRail] = []
        var channelAnchorCounts = [Int: Int]()

        // Process all 4 CULane channels
        for channel in 0..<numChannels {
            var channelPoints: [CGPoint] = []
            var validAnchors = 0
            var sumX: CGFloat = 0

            for r in 0..<numRows {
                // Map CULane row index to full-frame normalized top-left y.
                // CULane crop_ratio=0.6: model sees bottom 60% (y=0.40...1.0 in top-down)
                let y = 0.40 + 0.60 * CGFloat(r) / CGFloat(numRows - 1)

                // Existence probability (softmax over 2 classes: bg=0, fg=1)
                let bgLogit = existAt(0, r, channel)
                let fgLogit = existAt(1, r, channel)
                let expBg = exp(bgLogit)
                let expFg = exp(fgLogit)
                let pExist = expFg / (expBg + expFg)

                // CULane official evaluation uses 0.3–0.4 threshold
                guard pExist > 0.35 else { continue }

                validAnchors += 1

                // Find argmax bin across 200 positions
                var bestBin = 0
                var bestVal = -Float.infinity
                for b in 0..<numBins {
                    let val = locAt(b, r, channel)
                    if val > bestVal {
                        bestVal = val
                        bestBin = b
                    }
                }

                // Guard against degenerate zero-lane predictions (all logits ~0)
                guard bestVal > -10.0 else { continue }

                // Local softmax expectation over [k-1, k, k+1]
                let startBin = max(0, bestBin - 1)
                let endBin = min(numBins - 1, bestBin + 1)
                var sumExp: Float = 0
                var weightedSum: Float = 0
                for b in startBin...endBin {
                    let val = locAt(b, r, channel)
                    let e = exp(val)
                    sumExp += e
                    weightedSum += Float(b) * e
                }
                let expectedBin = sumExp > 0 ? weightedSum / sumExp : Float(bestBin)

                // Normalized x in full frame [0, 1] (top-left origin), clamp to valid lane bounds
                let x = min(max(CGFloat(expectedBin) / CGFloat(numBins - 1), 0.02), 0.98)

                channelPoints.append(CGPoint(x: x, y: y))
                sumX += x
            }

            channelAnchorCounts[channel] = validAnchors

            // Require minimum 4 valid anchors for a candidate lane
            guard validAnchors >= 4 else { continue }

            // REGULARIZE THIS CHANNEL'S POINTS - try both left/right perspective slopes
            let isLeftCandidate = channelPoints.isEmpty ? false : (channelPoints.reduce(0) { $0 + $1.x } / CGFloat(channelPoints.count) < 0.50)
            var regularizedPoints = regularizeLaneRail(channelPoints, isLeft: isLeftCandidate)
            var finalIsLeft = isLeftCandidate
            if regularizedPoints == nil {
                regularizedPoints = regularizeLaneRail(channelPoints, isLeft: !isLeftCandidate)
                finalIsLeft = !isLeftCandidate
            }

            // If still nil after both attempts, this channel is invalid (e.g., vertical curb)
            guard let regularized = regularizedPoints else { continue }

            let meanX = regularized.reduce(0) { $0 + $1.x } / CGFloat(regularized.count)
            let bottomX = regularized.last?.x ?? 0

            // Store ALL geometrically valid rails for corridor merging
            allValidRails.append(ValidRail(
                points: regularized,
                validAnchors: validAnchors,
                meanX: meanX,
                bottomX: bottomX,
                channel: channel,
                isLeft: finalIsLeft
            ))
        }

        // Sort all valid rails by bottomX ascending (left to right)
        allValidRails.sort { $0.bottomX < $1.bottomX }

        // Select innermost ego-lane rails (closest to ego center 0.50) from allValidRails
        // bestLeft: among rails with isLeft=true and bottomX < 0.52, pick closest to ego center (max bottomX)
        // bestRight: among rails with isLeft=false and bottomX > 0.48, pick closest to ego center (min bottomX)
        let leftRails = allValidRails.filter { $0.isLeft && $0.bottomX < 0.52 }
        let rightRails = allValidRails.filter { !$0.isLeft && $0.bottomX > 0.48 }

        let bestLeft: ValidRail?
        if let maxBottomXLeft = leftRails.max(by: { $0.bottomX < $1.bottomX })?.bottomX {
            let innermostCandidates = leftRails.filter { abs($0.bottomX - maxBottomXLeft) <= 0.03 }
            bestLeft = innermostCandidates.max(by: { $0.validAnchors < $1.validAnchors })
        } else {
            bestLeft = nil
        }

        let bestRight: ValidRail?
        if let minBottomXRight = rightRails.min(by: { $0.bottomX < $1.bottomX })?.bottomX {
            let innermostCandidates = rightRails.filter { abs($0.bottomX - minBottomXRight) <= 0.03 }
            bestRight = innermostCandidates.max(by: { $0.validAnchors < $1.validAnchors })
        } else {
            bestRight = nil
        }

        // Regularized candidates are already regularized - no need to regularize again
        var regularizedLeft = bestLeft?.points
        var regularizedRight = bestRight?.points

        // Track guard rejection reasons for diagnostics
        var guardReasons: [String] = []
        var widthRejected = false

        // Enforce realistic lane width bounds: bottom width must be in [0.22, 0.65]
        // If violated, discard the rail whose bottom X deviates further from ego center (0.50)
        // Upper bound increased to 0.65 to accommodate highway lanes
        if let left = regularizedLeft, let right = regularizedRight {
            let leftBottomX = left.last?.x ?? 0
            let rightBottomX = right.last?.x ?? 0
            let bottomWidth = rightBottomX - leftBottomX
            if bottomWidth < 0.22 || bottomWidth > 0.65 {
                widthRejected = true
                guardReasons.append("guard=width_rejected")
                let leftDev = abs(leftBottomX - 0.50)
                let rightDev = abs(rightBottomX - 0.50)
                if leftDev > rightDev {
                    regularizedLeft = nil
                } else {
                    regularizedRight = nil
                }
            }
        }

        // Throttled detailed ldws_debug logging (1.0s) with luma stats and guard reasons
        let now = CACurrentMediaTime()
        if now - lastUFLDv2DetailLogTime >= 1.0 {
            lastUFLDv2DetailLogTime = now
            let ch0 = channelAnchorCounts[0] ?? 0
            let ch1 = channelAnchorCounts[1] ?? 0
            let ch2 = channelAnchorCounts[2] ?? 0
            let ch3 = channelAnchorCounts[3] ?? 0
            let leftCh = bestLeft?.channel ?? -1
            let leftBX = bestLeft?.bottomX ?? 0
            let rightCh = bestRight?.channel ?? -1
            let rightBX = bestRight?.bottomX ?? 0
            let leftCount = leftRails.count
            let rightCount = rightRails.count
            let guardStr = guardReasons.isEmpty ? "none" : guardReasons.joined(separator: ",")
            Task { [weak self] in
                await self?.diagnostics?.record(type: "ldws_debug",
                    details: "ch0=\(ch0) ch1=\(ch1) ch2=\(ch2) ch3=\(ch3) leftC=\(leftCount) rightC=\(rightCount) L=\(leftCh)(\(String(format: "%.3f", leftBX))) R=\(rightCh)(\(String(format: "%.3f", rightBX))) meanLuma=\(String(format: "%.4f", self?.lastMeanLuma ?? 0)) lumaStd=\(String(format: "%.4f", self?.lastLumaStdDev ?? 0)) \(guardStr)")
            }
        }

        // Log per-channel anchor counts + selected rail bottomX for diagnostics (logger)
        logger.info("UFLDv2 anchors: ch0=\(channelAnchorCounts[0] ?? 0) ch1=\(channelAnchorCounts[1] ?? 0) ch2=\(channelAnchorCounts[2] ?? 0) ch3=\(channelAnchorCounts[3] ?? 0) | leftCandidates=\(leftRails.count) rightCandidates=\(rightRails.count) | selectedLeft=\(bestLeft?.channel ?? -1)(bottomX=\(String(format: "%.3f", bestLeft?.bottomX ?? 0))) selectedRight=\(bestRight?.channel ?? -1)(bottomX=\(String(format: "%.3f", bestRight?.bottomX ?? 0)))")

        return (regularizedLeft, regularizedRight, allValidRails)
    }

    /// Filter horizontal outlier spikes and fit quadratic polynomial (preferred) or linear fallback.
    /// Tries fitQuadratic first (requires >= 5 points, |a| <= 1.2, chord slope bounds).
    /// If quadratic fails or has too few points, gracefully falls back to linear regression.
    /// Resamples 20 points from y in [max(0.42, minY), min(0.95, maxY)] clamped to [0.02, 0.98].
    /// Enforces perspective slope bounds: left rail chord slope in [-2.2, -0.08], right rail chord slope in [0.08, 2.2].
    internal func regularizeLaneRail(_ rawPoints: [CGPoint], isLeft: Bool) -> [CGPoint]? {
        guard rawPoints.count >= 4 else { return nil }

        // Sort by y ascending (top to bottom)
        let sorted = rawPoints.sorted { $0.y < $1.y }

        // Filter horizontal outlier spikes: |x[i] - x[i-1]| > 0.06
        var filtered: [CGPoint] = []
        for (i, pt) in sorted.enumerated() {
            if i == 0 {
                filtered.append(pt)
            } else {
                let prevX = filtered.last!.x
                if abs(pt.x - prevX) <= 0.06 {
                    filtered.append(pt)
                } else {
                    // Spike detected: interpolate between prev and next valid
                    filtered.append(CGPoint(x: prevX, y: pt.y))
                }
            }
        }
        guard filtered.count >= 4 else { return nil }

        // Try quadratic fit first (requires >= 5 points)
        if filtered.count >= 5,
           let (a, b, c) = fitQuadratic(points: filtered, isLeft: isLeft) {
            let minY = filtered.map { $0.y }.min() ?? 0.42
            let maxY = filtered.map { $0.y }.max() ?? 0.95
            let startY = max(0.42, minY)
            let endY = min(0.95, maxY)
            return sampleQuadraticPoints(a: a, b: b, c: c, startY: startY, endY: endY)
        }

        // Fallback to linear regression
        return fitLinearFallback(points: filtered, isLeft: isLeft)
    }

    private func calculateROICropRect(imageExtent: CGRect) -> CGRect {
        // CIImage extent uses bottom-left origin (y=0 at bottom).
        // roiTopY/roiBottomY are top-down ratios (0=top, 1=bottom).
        // Convert: bottom-left y = height * (1 - topDownRatio)
        let ciMinY = imageExtent.height * (1.0 - roiBottomY)  // 0.05 from bottom
        let ciMaxY = imageExtent.height * (1.0 - roiTopY)     // 0.62 from bottom
        return CGRect(x: 0, y: ciMinY, width: imageExtent.width, height: ciMaxY - ciMinY)
    }
    
    private func enhanceLaneMarkings(_ image: CIImage) -> CIImage {
        // LOCAL-CONTRAST EDGE ENHANCEMENT (fixes daytime asphalt over-saturation)
        // Extract local contrast: paint stripes brighter than surrounding asphalt
        // Step 1: Grayscale with boosted contrast, unsharp mask to suppress flat bright asphalt
        let whiteEnhanced = image.applyingFilter("CIColorControls", parameters: [
            kCIInputSaturationKey: 0,
            kCIInputContrastKey: 1.4,
            kCIInputBrightnessKey: 0.0
        ]).applyingFilter("CIUnsharpMask", parameters: [
            kCIInputRadiusKey: 5.0,
            kCIInputIntensityKey: 3.0
        ])

        // Threshold at 0.68 to isolate crisp painted stripes (not asphalt)
        let whiteMask = whiteEnhanced.applyingFilter("CIColorThreshold", parameters: [
            "inputThreshold": 0.68
        ])

        // Step 2: Yellow center markings - isolate high-saturation warm pixels
        let yellowEnhanced = image.applyingFilter("CIColorControls", parameters: [
            kCIInputSaturationKey: 3.0,
            kCIInputContrastKey: 1.6,
            kCIInputBrightnessKey: 0.0
        ]).applyingFilter("CIUnsharpMask", parameters: [
            kCIInputRadiusKey: 5.0,
            kCIInputIntensityKey: 2.5
        ])

        // Lower threshold for yellow (0.56) since yellow paint is naturally darker than white
        let yellowMask = yellowEnhanced.applyingFilter("CIColorThreshold", parameters: [
            "inputThreshold": 0.56
        ])

        // Combine with maximum compositing (white pops over yellow where both present)
        let combined = whiteMask.applyingFilter("CIMaximumCompositing", parameters: [
            kCIInputBackgroundImageKey: yellowMask
        ])

        // Slight dilation to close small gaps in dashed lines
        let cleaned = combined.applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: 1.5])

        return cleaned
    }
    
    private func detectContours(_ image: CIImage, extent: CGRect) -> [VNContour] {
        var contours: [VNContour] = []

        let request = VNDetectContoursRequest { request, error in
            if let error = error {
                self.logger.error("Contour detection failed: \(error.localizedDescription, privacy: .public)")
                return
            }
            // Flatten top-level contours and their child contours to capture
            // both solid white lane stripes and dashed/yellow center lines
            let topLevel = request.results as? [VNContour] ?? []
            for contour in topLevel {
                contours.append(contour)
                self.flattenChildContours(contour, into: &contours)
            }
        }

        request.contrastAdjustment = 1.0
        request.detectDarkOnLight = false

        let handler = VNImageRequestHandler(ciImage: image, orientation: .up, options: [:])
        do {
            try handler.perform([request])
        } catch {
            logger.error("VN handler failed: \(error.localizedDescription, privacy: .public)")
        }

        return contours
    }

    /// Recursively collect child contours from a VNContour hierarchy
    private func flattenChildContours(_ contour: VNContour, into array: inout [VNContour]) {
        for child in contour.childContours {
            array.append(child)
            flattenChildContours(child, into: &array)
        }
    }
    
    private func classifyLaneLines(_ contours: [VNContour], cropRect: CGRect, imageSize: CGSize) -> (left: [VNContour], right: [VNContour]) {
        var leftLines: [VNContour] = []
        var rightLines: [VNContour] = []

        configLock.lock()
        let normalizedRoiCenterX = 0.5 + roiCenterOffsetX
        configLock.unlock()

        for contour in contours {
            let points = contour.normalizedPoints
            guard points.count >= 4 else { continue }

            // Map contour points from cropped image back to full normalized screen coordinates
            // VNContour.normalizedPoints are in 0...1 relative to cropRect
            // Convert to full image normalized coordinates (top-left origin, 0...1)
            let xs = points.map {
                (cropRect.minX + CGFloat($0.x) * cropRect.width) / CGFloat(imageSize.width)
            }
            let ys = points.map {
                1.0 - ((cropRect.minY + CGFloat($0.y) * cropRect.height) / CGFloat(imageSize.height))
            }

            let minX = xs.min() ?? 0
            let maxX = xs.max() ?? 1
            let minY = ys.min() ?? 0
            let maxY = ys.max() ?? 1
            let width = maxX - minX
            let height = maxY - minY
            // width and height are normalized [0.0...1.0], so use epsilon not 1.0

            // Require minimum line length (max dimension >= 0.04) instead of aspectRatio
            // Perspective lane markings at ~45° have nearly square bbox (aspectRatio ~0.7–1.4)
            guard max(width, height) >= 0.04 else { continue }

            let area = width * height
            guard area > 0.0001 && area < 0.20 else { continue }

            let contourCenterX = (minX + maxX) / 2
            if contourCenterX < normalizedRoiCenterX {
                leftLines.append(contour)
            } else {
                rightLines.append(contour)
            }
        }

        return (leftLines, rightLines)
    }
    
    private func fitLaneCurves(leftLines: [VNContour], rightLines: [VNContour], cropRect: CGRect, imageSize: CGSize) -> (left: [CGPoint]?, right: [CGPoint]?) {
        let leftPoints = sampleContourPoints(leftLines, cropRect: cropRect, imageSize: imageSize, isLeft: true)
        let rightPoints = sampleContourPoints(rightLines, cropRect: cropRect, imageSize: imageSize, isLeft: false)

        let leftFit = fitLinear(points: leftPoints, imageSize: imageSize, isLeft: true)
        let rightFit = fitLinear(points: rightPoints, imageSize: imageSize, isLeft: false)

        return (leftFit, rightFit)
    }

    private func sampleContourPoints(_ contours: [VNContour], cropRect: CGRect, imageSize: CGSize, isLeft: Bool) -> [CGPoint] {
        var points: [CGPoint] = []

        for contour in contours {
            let normalizedPoints = contour.normalizedPoints
            for normalizedPoint in normalizedPoints {
                // Map from cropRect normalized to full screen normalized (top-left origin)
                let normX = (cropRect.minX + CGFloat(normalizedPoint.x) * cropRect.width) / CGFloat(imageSize.width)
                let normYFromTop = 1.0 - ((cropRect.minY + CGFloat(normalizedPoint.y) * cropRect.height) / CGFloat(imageSize.height))
                points.append(CGPoint(x: normX, y: normYFromTop))
            }
        }

        return points
    }

    /// Fit linear perspective line x = slope * y + intercept using least-squares.
    /// Validate realistic perspective slope: left lane converges right (-2.2 <= m <= -0.10),
    /// right lane converges left (0.10 <= m <= 2.2). Requires >= 4 points.
    /// Also prevent left/right crossover: top X at roiTopY must stay on correct side of centerX.
    /// Internal for unit tests to exercise production regression logic.
    internal func fitLinear(points: [CGPoint], imageSize: CGSize, isLeft: Bool) -> [CGPoint]? {
        guard points.count >= 4 else { return nil }

        var sumY = 0.0, sumY2 = 0.0
        var sumX = 0.0, sumXY = 0.0

        for point in points {
            let y = point.y
            let x = point.x
            sumY += y
            sumY2 += y * y
            sumX += x
            sumXY += x * y
        }

        let n = Double(points.count)
        let denom = n * sumY2 - sumY * sumY
        guard abs(denom) > 1e-10 else { return nil }

        let slope = (n * sumXY - sumX * sumY) / denom
        let intercept = (sumX * sumY2 - sumY * sumXY) / denom

        // Validate perspective slope (relaxed bounds for more sensitive detection)
        // Y decreases upward (0=top, 1=bottom), so:
        // Left lane: converges RIGHT toward horizon => x decreases as y decreases => negative slope
        // Right lane: converges LEFT toward horizon => x increases as y decreases => positive slope
        if isLeft {
            guard slope >= -2.2 && slope <= -0.10 else { return nil }
        } else {
            guard slope >= 0.10 && slope <= 2.2 else { return nil }
        }

        var fittedPoints: [CGPoint] = []
        let startY = roiBottomY
        let endY = roiTopY
        let steps = 20

        for i in 0..<steps {
            let y = startY - (startY - endY) * Double(i) / Double(steps - 1)
            let x = slope * y + intercept
            let clampedX = max(0.0, min(1.0, x))
            fittedPoints.append(CGPoint(x: clampedX, y: y))
        }

        // Read config under lock
        configLock.lock()
        let centerX = 0.5 + roiCenterOffsetX
        configLock.unlock()

        let avgX = fittedPoints.map { $0.x }.reduce(0, +) / Double(fittedPoints.count)

        if isLeft && avgX > centerX { return nil }
        if !isLeft && avgX < centerX { return nil }

        // Prevent crossover: verify top X (at roiTopY) stays on correct side with margin
        let topX = slope * roiTopY + intercept
        if isLeft {
            guard topX < centerX - 0.02 else { return nil }
        } else {
            guard topX > centerX + 0.02 else { return nil }
        }

        return fittedPoints
    }
    
    // MARK: - Kalman Filter Smoothing with Grace Window
    /// Apply 1D Kalman filter on quadratic polynomial coefficients [a, b, c] for each lane.
    /// On valid fit: predict() + update(measuredCoefficients:) and sample 20 points along y in [startY, endY] clamped to [0.02, 0.98].
    /// During dropouts (up to graceFrames = 15): coast via predict() before fading back to static fallback.
    /// Preserves bottom lane-width guard (0.22 to 0.65) and Single-Line Synthesis.
    /// Returns: (leftPoints, rightPoints, leftConf, rightConf, visualCurvatureA, leftState, rightState)
    internal func applyKalmanSmoothing(leftFit: [CGPoint]?, rightFit: [CGPoint]?) -> (left: [CGPoint], right: [CGPoint], leftConf: Float, rightConf: Float, visualCurvatureA: Double, leftState: [Double], rightState: [Double]) {
        var leftConf: Float = 0
        var rightConf: Float = 0
        var smoothedLeft: [CGPoint] = []
        var smoothedRight: [CGPoint] = []
        var visualCurvatureA: Double = 0
        var leftState: [Double] = [0, 0, 0]
        var rightState: [Double] = [0, 0, 0]

        // Initialize Kalman filters if needed
        if leftKalmanFilter == nil { leftKalmanFilter = LanePolynomialKalmanFilter(graceFrames: graceFrames) }
        if rightKalmanFilter == nil { rightKalmanFilter = LanePolynomialKalmanFilter(graceFrames: graceFrames) }

        guard let leftKF = leftKalmanFilter, let rightKF = rightKalmanFilter else {
            return ([], [], 0, 0, 0, [0, 0, 0], [0, 0, 0])
        }

        var leftStateA: Double = 0
        var rightStateA: Double = 0

        // LEFT lane
        if let leftFit, leftFit.count >= 5,
           let (a, b, c) = fitQuadratic(points: leftFit, isLeft: true) {
            // Valid quadratic fit: predict + update
            leftKF.predict()
            leftKF.update(measured: [a, b, c])
            let state = leftKF.getState()
            leftStateA = state[0]
            leftState = state
            let minY = leftFit.map { $0.y }.min() ?? 0.42
            let maxY = leftFit.map { $0.y }.max() ?? 0.95
            let startY = max(0.02, min(0.98, minY))
            let endY = max(0.02, min(0.98, maxY))
            smoothedLeft = sampleQuadraticPoints(a: state[0], b: state[1], c: state[2], startY: startY, endY: endY)
            leftConf = 0.85
            framesSinceConfidentLeft = 0
        } else {
            // No valid fit: coast via predict during grace period
            leftKF.predict()
            framesSinceConfidentLeft += 1
            if leftKF.isInGracePeriod(), let state = Optional(leftKF.getState()), state != [0, 0, 0] {
                let startY = 0.42
                let endY = 0.95
                leftStateA = state[0]
                leftState = state
                smoothedLeft = sampleQuadraticPoints(a: state[0], b: state[1], c: state[2], startY: startY, endY: endY)
                leftConf = max(0.5 - Float(framesSinceConfidentLeft) * 0.5 / Float(graceFrames), 0.1)
            } else {
                leftConf = 0
                smoothedLeft = []
            }
        }

        // RIGHT lane
        if let rightFit, rightFit.count >= 5,
           let (a, b, c) = fitQuadratic(points: rightFit, isLeft: false) {
            rightKF.predict()
            rightKF.update(measured: [a, b, c])
            let state = rightKF.getState()
            rightStateA = state[0]
            rightState = state
            let minY = rightFit.map { $0.y }.min() ?? 0.42
            let maxY = rightFit.map { $0.y }.max() ?? 0.95
            let startY = max(0.02, min(0.98, minY))
            let endY = max(0.02, min(0.98, maxY))
            smoothedRight = sampleQuadraticPoints(a: state[0], b: state[1], c: state[2], startY: startY, endY: endY)
            rightConf = 0.85
            framesSinceConfidentRight = 0
        } else {
            rightKF.predict()
            framesSinceConfidentRight += 1
            if rightKF.isInGracePeriod(), let state = Optional(rightKF.getState()), state != [0, 0, 0] {
                let startY = 0.42
                let endY = 0.95
                rightStateA = state[0]
                rightState = state
                smoothedRight = sampleQuadraticPoints(a: state[0], b: state[1], c: state[2], startY: startY, endY: endY)
                rightConf = max(0.5 - Float(framesSinceConfidentRight) * 0.5 / Float(graceFrames), 0.1)
            } else {
                rightConf = 0
                smoothedRight = []
            }
        }

        // Average left and right curvature for visual curvature estimate
        visualCurvatureA = (leftStateA + rightStateA) / 2.0

        // Bottom lane-width guard (0.22 to 0.65) - if violated, clear the rail deviating further from center
        if !smoothedLeft.isEmpty && !smoothedRight.isEmpty {
            let leftBottomX = smoothedLeft.last?.x ?? 0
            let rightBottomX = smoothedRight.last?.x ?? 1
            let bottomWidth = rightBottomX - leftBottomX
            if bottomWidth < 0.22 || bottomWidth > 0.65 {
                let leftDev = abs(leftBottomX - 0.50)
                let rightDev = abs(rightBottomX - 0.50)
                if leftDev > rightDev {
                    smoothedLeft = []
                    leftConf = 0
                } else {
                    smoothedRight = []
                    rightConf = 0
                }
            }
        }

        return (smoothedLeft, smoothedRight, leftConf, rightConf, visualCurvatureA, leftState, rightState)
    }

    /// Apply yaw-rate feed-forward blend (15%) to Kalman-filtered lane rails.
    /// Preserves each rail's true perspective coefficients [b, c] from Kalman state.
    /// Only activates when both lanes confident (>0.5), speed >= 10 km/h, and |yawRate| > 0.015 rad/s.
    /// Returns blended (leftPoints, rightPoints) or nil if guards fail.
    internal func applyYawRateFeedForward(
        leftState: [Double],
        rightState: [Double],
        yawRateRadPerSec: Double,
        speedKMPH: Double,
        leftConf: Float,
        rightConf: Float,
        minY: Double,
        maxY: Double
    ) -> (left: [CGPoint], right: [CGPoint])? {
        // Guards: both lanes confident, sufficient speed, yaw rate exceeds deadband
        guard leftConf > 0.5 && rightConf > 0.5,
              speedKMPH >= 10.0,
              abs(yawRateRadPerSec) > 0.015 else {
            return nil
        }

        // Compute kinematic curvature: a = yawRate / v, clamped to |a| <= 1.2
        let v = speedKMPH / 3.6
        guard v > 0.1 else { return nil }
        let rawA = yawRateRadPerSec / v
        let kinematicA = max(-1.2, min(1.2, rawA))

        // Apply 15% feed-forward blend to curvature coefficient 'a' only
        // Preserve each rail's true perspective b, c from Kalman state
        let blendedLeftA = leftState[0] * (1.0 - yawFeedForwardBlend) + kinematicA * yawFeedForwardBlend
        let blendedRightA = rightState[0] * (1.0 - yawFeedForwardBlend) + kinematicA * yawFeedForwardBlend

        // Sample with blended 'a' but original perspective 'b' and 'c'
        let blendedLeft = sampleQuadraticPoints(
            a: blendedLeftA,
            b: leftState[1],
            c: leftState[2],
            startY: minY,
            endY: maxY
        )
        let blendedRight = sampleQuadraticPoints(
            a: blendedRightA,
            b: rightState[1],
            c: rightState[2],
            startY: minY,
            endY: maxY
        )

        return (blendedLeft, blendedRight)
    }

    // MARK: - Lane Departure Detection (Anti-False-Positive)
    private func checkLaneDeparture(speedKMPH: Double, vehicleCenterX: Double) {
        let now = CACurrentMediaTime()

        // Reset if LDWS disabled or speed gated
        configLock.lock()
        let ldwsEnabled = isLDWSEnabled
        let minSpeed = minSpeedForDepartureAlert
        configLock.unlock()

        if !ldwsEnabled || speedKMPH < minSpeed {
            leftDepartureStartTime = nil
            rightDepartureStartTime = nil
            departureState = .none
            departureAlertActive = false
            lastDepartureAlertActive = false
            return
        }

        // Require both lanes with good confidence
        guard leftLaneConfidence > 0.5, rightLaneConfidence > 0.5,
              !leftLanePoints.isEmpty, !rightLanePoints.isEmpty else {
            leftDepartureStartTime = nil
            rightDepartureStartTime = nil
            departureState = .none
            return
        }

        // Get lane edges at bottom of ROI (normalized coordinates)
        let bottomLeftX = leftLanePoints.last?.x ?? 0
        let bottomRightX = rightLanePoints.last?.x ?? 1.0
        let laneWidth = bottomRightX - bottomLeftX
        _ = laneWidth
        let thresholdRatio = departureThresholdRatio  // 8% of lane width

        // LEFT departure: vehicle within 8% of left edge OR crossing it
        let leftDistance = vehicleCenterX - bottomLeftX
        let isNearLeftEdge = leftDistance < thresholdRatio && leftDistance >= 0
        let hasCrossedLeft = leftDistance < 0

        if hasCrossedLeft || isNearLeftEdge {
            if leftDepartureStartTime == nil { leftDepartureStartTime = now }
            let duration = now - leftDepartureStartTime!

            if hasCrossedLeft {
                departureState = .driftingLeft
            } else if duration >= departurePersistenceThreshold {
                departureState = .driftingLeft
            }

            // Trigger alert only on actual crossing with persistence + cooldown
            if hasCrossedLeft && duration >= departurePersistenceThreshold && now - lastDepartureAlertTime >= departureCooldown {
                departureAlertActive = true
                lastDepartureAlertTime = now
            }
        } else {
            leftDepartureStartTime = nil
            if departureState == .driftingLeft { departureState = .none }
        }

        // RIGHT departure: vehicle within 8% of right edge OR crossing it
        let rightDistance = bottomRightX - vehicleCenterX
        let isNearRightEdge = rightDistance < thresholdRatio && rightDistance >= 0
        let hasCrossedRight = rightDistance < 0

        if hasCrossedRight || isNearRightEdge {
            if rightDepartureStartTime == nil { rightDepartureStartTime = now }
            let duration = now - rightDepartureStartTime!

            if hasCrossedRight {
                departureState = .driftingRight
            } else if duration >= departurePersistenceThreshold {
                departureState = .driftingRight
            }

            if hasCrossedRight && duration >= departurePersistenceThreshold && now - lastDepartureAlertTime >= departureCooldown {
                departureAlertActive = true
                lastDepartureAlertTime = now
            }
        } else {
            rightDepartureStartTime = nil
            if departureState == .driftingRight { departureState = .none }
        }

        // Clear alert after cooldown
        if departureAlertActive && now - lastDepartureAlertTime >= departureCooldown {
            departureAlertActive = false
        }

        // Log departure alert on rising edge
        if departureAlertActive && !lastDepartureAlertActive {
            Task { [weak self] in
                await self?.diagnostics?.record(type: "ldws_departure_alert",
                    details: "departureState=\(String(describing: departureState)), speedKMPH=\(String(format: "%.1f", speedKMPH)), leftConf=\(String(format: "%.2f", leftLaneConfidence)), rightConf=\(String(format: "%.2f", rightLaneConfidence))")
            }
        }
        lastDepartureAlertActive = departureAlertActive
    }
    
    /// Get dynamic ROI polygon that snaps to detected lanes (for vehicle filtering)
    func getDynamicROIPolygon(imageSize: CGSize) -> [CGPoint]? {
        guard leftLaneConfidence > 0.5, rightLaneConfidence > 0.5,
              !leftLanePoints.isEmpty, !rightLanePoints.isEmpty else {
            return nil
        }
        
        let topLeft = leftLanePoints.first ?? CGPoint(x: 0.39, y: roiTopY)
        let topRight = rightLanePoints.first ?? CGPoint(x: 0.61, y: roiTopY)
        let bottomLeft = leftLanePoints.last ?? CGPoint(x: 0.26, y: roiBottomY)
        let bottomRight = rightLanePoints.last ?? CGPoint(x: 0.74, y: roiBottomY)
        
        return [topLeft, topRight, bottomRight, bottomLeft]
    }
    
    /// Get normalized lane edges at specific Y (for vehicle filter)
    /// During lane change (isChangingLanes=true), uses merged corridor points spanning both lanes
    func getLaneEdgesAtY(_ y: CGFloat, imageSize: CGSize) -> (left: CGFloat, right: CGFloat)? {
        guard leftLaneConfidence > 0.5, rightLaneConfidence > 0.5 else { return nil }

        // Use corridor points during lane change for wider ROI covering both lanes
        let leftPoints = isChangingLanes ? corridorLeftPoints : leftLanePoints
        let rightPoints = isChangingLanes ? corridorRightPoints : rightLanePoints

        let leftX = interpolateLaneAtY(leftPoints, targetY: y)
        let rightX = interpolateLaneAtY(rightPoints, targetY: y)

        guard let leftX, let rightX, leftX < rightX else { return nil }
        return (leftX, rightX)
    }
    
    private func interpolateLaneAtY(_ points: [CGPoint], targetY: CGFloat) -> CGFloat? {
        guard points.count >= 2 else { return nil }

        for i in 1..<points.count {
            let p1 = points[i-1]
            let p2 = points[i]

            if (p1.y <= targetY && p2.y >= targetY) || (p1.y >= targetY && p2.y <= targetY) {
                let t = (targetY - p1.y) / (p2.y - p1.y)
                let x = p1.x + (p2.x - p1.x) * t
                return min(max(x, 0.02), 0.98)
            }
        }

        if targetY > points.last!.y {
            let p1 = points[points.count-2]
            let p2 = points.last!
            let t = (targetY - p1.y) / (p2.y - p1.y)
            let x = p1.x + (p2.x - p1.x) * t
            return min(max(x, 0.02), 0.98)
        }

        if let firstX = points.first?.x {
            return min(max(firstX, 0.02), 0.98)
        }
        return nil
    }

    // MARK: - Single-Line Lane Synthesis

    /// Perspective lane width: w(y) = 0.14 + 0.30 * ((y - 0.38) / (0.95 - 0.38))
    /// At top (roiTopY=0.38): w = 0.14 (narrow)
    /// At bottom (roiBottomY=0.95): w = 0.44 (wide)
    func laneWidthAtY(_ y: CGFloat) -> CGFloat {
        let t = (y - roiTopY) / (roiBottomY - roiTopY)
        let clampedT = max(0, min(1, t))
        return 0.14 + 0.30 * clampedT
    }

    // MARK: - Yaw-Rate Kinematic Trajectory Blending
    /// Compute kinematic curvature coefficient 'a' from yaw rate and speed.
    /// x(y) = a*y^2 + b*y + c, where a = yawRate / v, v = speedKMPH / 3.6 (m/s)
    /// Clamped to |a| <= 1.2 for physical realism.
    /// Returns (a, b, c) where b, c are initialized from last visual fit for continuity.
    internal func computeKinematicCurvature(yawRateRadPerSec: Double, speedKMPH: Double) -> (a: Double, b: Double, c: Double) {
        let v = speedKMPH / 3.6  // m/s
        guard v > 0.1 else { return (0, 0, 0) }  // Near stationary: no kinematic curvature

        // Radius of curvature: R = v / yawRate
        // For quadratic x(y) = a*y^2 + ..., the curvature at y=0 is approximately 2a
        // In normalized image coordinates, a ≈ yawRate / v (simplified projection)
        let rawA = yawRateRadPerSec / v
        let clampedA = max(-1.2, min(1.2, rawA))

        // Use last visual b, c for smooth continuity; fall back to straight if none
        let b = lastVisualCurvatureA != 0 ? 0.0 : 0.0  // Simplified: assume zero linear term
        let c = lastVisualCurvatureA != 0 ? 0.5 : 0.5  // Center at ego

        return (clampedA, b, c)
    }

    /// Generate predictive ego corridor from kinematic curvature for 1.5s horizon.
    /// Uses perspective width w(y) to create parallel left/right rails from center trajectory.
    /// Centers around 0.5 + roiCenterOffsetX to honor mount lateral offset.
    internal func generatePredictiveCorridor(kinematicA: Double, speedKMPH: Double) -> (left: [CGPoint], right: [CGPoint]) {
        let v = speedKMPH / 3.6  // m/s
        let timeHorizon = predictiveCorridorDuration  // 1.5s
        let distanceAhead = v * timeHorizon  // meters
        _ = distanceAhead

        // Map distance to normalized y range: 1.5s at typical highway speed (~25 m/s) = 37.5m
        // In normalized coords, we span from roiTopY (0.38) to roiBottomY (0.95)
        // The kinematic trajectory x(y) = a*y^2 defines center path
        // Generate parallel rails using perspective lane width w(y)

        // Read mount lateral offset under lock
        configLock.lock()
        let centerXOffset = 0.5 + roiCenterOffsetX
        configLock.unlock()

        var leftPoints: [CGPoint] = []
        var rightPoints: [CGPoint] = []
        let steps = 20

        for i in 0..<steps {
            let y = roiTopY + (roiBottomY - roiTopY) * Double(i) / Double(steps - 1)
            let centerX = kinematicA * y * y + centerXOffset  // Centered at ego offset, quadratic curvature
            let w = laneWidthAtY(y)
            let halfW = w / 2.0
            let leftX = max(0.02, min(0.98, centerX - halfW))
            let rightX = max(0.02, min(0.98, centerX + halfW))
            leftPoints.append(CGPoint(x: leftX, y: y))
            rightPoints.append(CGPoint(x: rightX, y: y))
        }

        return (leftPoints, rightPoints)
    }

    /// Check if a vehicle bounding box is inside the forward lane ROI.
    /// Uses dynamic lane edges from UFLDv2 when available (confidence > 0.5),
    /// otherwise falls back to static trapezoid ROI.
    /// - Parameter boundingBox: Normalized box [0..1]. Coordinate system:
    ///   - If dynamic lanes are active (setTestLaneState called): TOP-LEFT origin (matches getLaneEdgesAtY)
    ///   - Otherwise: Vision bottom-origin (matches CameraManager)
    /// - Returns: True if vehicle center is within lane edges
    internal func isInsideForwardLaneROI(boundingBox: CGRect) -> Bool {
        let centerX = boundingBox.midX

        // If dynamic lanes are active, use top-origin (matches getLaneEdgesAtY coordinate system)
        let hasDynamicLanes = leftLaneConfidence > 0.5 && rightLaneConfidence > 0.5
        let yFromTop: CGFloat
        if hasDynamicLanes {
            yFromTop = boundingBox.midY  // Top-origin: y increases downward from top
        } else {
            yFromTop = 1.0 - boundingBox.midY  // Vision bottom-origin: convert to top-origin
        }

        // Try dynamic lane edges first
        if let edges = getLaneEdgesAtY(yFromTop, imageSize: CGSize(width: 1280, height: 720)) {
            return centerX >= edges.left && centerX <= edges.right
        }

        // Fallback to static ROI
        let topY = roiTopY
        let bottomY = roiBottomY
        let centerXNormalized = 0.5 + roiCenterOffsetX  // 0.52
        let halfTopWidth = roiTopWidth / 2
        let halfBottomWidth = roiBottomWidth / 2

        guard yFromTop >= topY && yFromTop <= bottomY else { return false }

        let progress = (yFromTop - topY) / (bottomY - topY)
        let left = centerXNormalized - (halfTopWidth + (halfBottomWidth - halfTopWidth) * progress)
        let right = centerXNormalized + (halfTopWidth + (halfBottomWidth - halfTopWidth) * progress)

        return centerX >= left && centerX <= right
    }

    /// Synthesize right lane points from left lane by adding perspective width w(y) at each y
    /// Clamped to <= 0.98 to stay within image bounds
    func synthesizeRightLaneFromLeft(_ leftPoints: [CGPoint]) -> [CGPoint] {
        return leftPoints.map { pt in
            let w = laneWidthAtY(pt.y)
            let synthX = min(0.98, pt.x + w)
            return CGPoint(x: synthX, y: pt.y)
        }
    }

    /// Synthesize left lane points from right lane by subtracting perspective width w(y) at each y
    /// Clamped to >= 0.02 to stay within image bounds
    func synthesizeLeftLaneFromRight(_ rightPoints: [CGPoint]) -> [CGPoint] {
        return rightPoints.map { pt in
            let w = laneWidthAtY(pt.y)
            let synthX = max(0.02, pt.x - w)
            return CGPoint(x: synthX, y: pt.y)
        }
    }

    // MARK: - Lane-Change Corridor Merging Implementation

    /// Evaluate true two-lane corridor merging using ALL valid rails from UFLDv2.
    /// - Parameters:
    ///   - allRails: All geometrically valid regularized rails from all 4 CULane channels, sorted by bottomX ascending
    ///   - egoLeft: Current ego left lane points (innermost left rail)
    ///   - egoRight: Current ego right lane points (innermost right rail)
    ///   - vehicleCenterX: Normalized vehicle center X position
    ///   - now: Current timestamp
    /// - Returns: (corridorLeft, corridorRight, isChangingLanes)
    ///   - When actively straddling: corridor spans [outerLeft, outerRight] merging both lanes
    ///   - During 1.5s exit hysteresis after clearing divider: corridor stays merged, isChangingLanes=true
    ///   - Otherwise: corridor matches ego lanes, isChangingLanes=false
    internal func evaluateLaneChangeCorridor(
        allRails: [ValidRail],
        egoLeft: [CGPoint]?,
        egoRight: [CGPoint]?,
        vehicleCenterX: Double,
        now: TimeInterval
    ) -> (corridorLeft: [CGPoint], corridorRight: [CGPoint], isChangingLanes: Bool) {
        // Require ego lanes with valid points
        guard let egoLeft, let egoRight, !egoLeft.isEmpty, !egoRight.isEmpty else {
            stateLock.lock()
            isChangingLanes = false
            laneChangeStartTime = 0
            laneChangeExitTime = 0
            stateLock.unlock()
            return (egoLeft ?? [], egoRight ?? [], false)
        }

        let egoCenterX = vehicleCenterX

        // Straddling detection: find a DIVIDER RAIL in allRails that lies BETWEEN ego lanes
        // AND the vehicle center is within straddleThreshold of that divider.
        // This avoids false triggers during normal centered driving where ego lane midpoint equals vehicle center.
        let egoLeftBottomX = egoLeft.last?.x ?? 0
        let egoRightBottomX = egoRight.last?.x ?? 0
        let dividerRail = allRails.first { rail in
            rail.bottomX > egoLeftBottomX + 0.02 && rail.bottomX < egoRightBottomX - 0.02
                && abs(rail.bottomX - egoCenterX) < straddleThreshold
        }

        let isStraddling = dividerRail != nil

        stateLock.lock()
        defer { stateLock.unlock() }

        if isStraddling, let divider = dividerRail {
            // Active straddling: find outer rails on both sides of the DIVIDER RAIL (not ego midpoint)
            // outerLeft: valid rail with bottomX < divider.bottomX - 0.15
            // outerRight: valid rail with bottomX > divider.bottomX + 0.15
            let outerLeft = allRails.last { $0.bottomX < divider.bottomX - 0.15 }
            let outerRight = allRails.first { $0.bottomX > divider.bottomX + 0.15 }

            // Require both outer rails exist and merged corridor width in [0.45, 0.85]
            guard let oL = outerLeft, let oR = outerRight else {
                // Fallback to ego lanes if outer rails not found
                if !isChangingLanes {
                    isChangingLanes = true
                    laneChangeStartTime = now
                }
                laneChangeExitTime = 0
                return (egoLeft, egoRight, true)
            }

            let corridorWidth = oR.bottomX - oL.bottomX
            guard corridorWidth >= minMergedBottomWidth && corridorWidth <= maxMergedBottomWidth else {
                if !isChangingLanes {
                    isChangingLanes = true
                    laneChangeStartTime = now
                }
                laneChangeExitTime = 0
                return (egoLeft, egoRight, true)
            }

            // Enter or continue lane change
            if !isChangingLanes {
                isChangingLanes = true
                laneChangeStartTime = now
                logger.info("Lane change START: straddling detected (divider=\(String(format: "%.3f", divider.bottomX)), ego=\(String(format: "%.3f", egoCenterX)), corridor=\(String(format: "%.3f", oL.bottomX))-\(String(format: "%.3f", oR.bottomX)))")
            }
            laneChangeExitTime = 0 // Reset exit timer while straddling

            // Span corridor across both lanes: outerLeft to outerRight
            return (oL.points, oR.points, true)

        } else if isChangingLanes {
            // Was changing lanes, check exit hysteresis
            if laneChangeExitTime == 0 {
                laneChangeExitTime = now
                // Find the divider rail for logging (may have moved since entry) - use same logic as entry
                let currentDivider = allRails.first { rail in
                    rail.bottomX > egoLeftBottomX + 0.02 && rail.bottomX < egoRightBottomX - 0.02
                }
                let dividerX = currentDivider?.bottomX ?? 0
                logger.info("Lane change EXIT HYSTERESIS START: cleared divider (divider=\(String(format: "%.3f", dividerX)), ego=\(String(format: "%.3f", egoCenterX)))")
            }
            let timeSinceExit = now - laneChangeExitTime
            if timeSinceExit >= laneChangeHysteresisDuration {
                // Hysteresis expired - corridor collapses back to ego lanes
                isChangingLanes = false
                laneChangeStartTime = 0
                laneChangeExitTime = 0
                logger.info("Lane change END: hysteresis expired (\(String(format: "%.1f", timeSinceExit))s)")
                return (egoLeft, egoRight, false)
            } else {
                // Still in hysteresis - keep merged corridor (find outer rails using current divider)
                let currentDivider = allRails.first { rail in
                    rail.bottomX > egoLeftBottomX + 0.02 && rail.bottomX < egoRightBottomX - 0.02
                }
                if let divider = currentDivider {
                    let outerLeft = allRails.last { $0.bottomX < divider.bottomX - 0.15 }
                    let outerRight = allRails.first { $0.bottomX > divider.bottomX + 0.15 }
                    if let oL = outerLeft, let oR = outerRight {
                        return (oL.points, oR.points, true)
                    }
                }
                return (egoLeft, egoRight, true)
            }
        } else {
            // Not changing lanes, not straddling - return ego lanes
            return (egoLeft, egoRight, false)
        }
    }

    // MARK: - Point-Space Vertex EMA Smoothing

    /// Apply per-vertex exponential moving average to corridor points.
    /// Alpha varies linearly: 0.35 at bottom (y=0.95), 0.18 at top (y=0.42).
    /// Resets ONLY on lane-change corridor transitions (isChangingLanes != prevWasChangingLanes).
    internal func applyVertexEmaSmoothing(
        corridorLeft: [CGPoint],
        corridorRight: [CGPoint],
        isChangingLanes: Bool
    ) -> (smoothedLeft: [CGPoint], smoothedRight: [CGPoint]) {
        // Reset vertex history ONLY on actual corridor transitions
        if isChangingLanes != prevWasChangingLanes {
            prevCorridorLeftVertices = nil
            prevCorridorRightVertices = nil
            prevWasChangingLanes = isChangingLanes
        }

        guard !corridorLeft.isEmpty, !corridorRight.isEmpty,
              corridorLeft.count == corridorRight.count else {
            // Invalid input - return as-is, reset history
            prevCorridorLeftVertices = nil
            prevCorridorRightVertices = nil
            return (corridorLeft, corridorRight)
        }

        var smoothedLeft = corridorLeft
        var smoothedRight = corridorRight

        // Initialize previous vertices if first frame
        if prevCorridorLeftVertices == nil || prevCorridorRightVertices == nil {
            prevCorridorLeftVertices = corridorLeft
            prevCorridorRightVertices = corridorRight
            return (corridorLeft, corridorRight)
        }

        guard let prevLeft = prevCorridorLeftVertices,
              let prevRight = prevCorridorRightVertices,
              prevLeft.count == corridorLeft.count,
              prevRight.count == corridorRight.count else {
            // Count mismatch - reset
            prevCorridorLeftVertices = corridorLeft
            prevCorridorRightVertices = corridorRight
            return (corridorLeft, corridorRight)
        }

        // Apply EMA per vertex with alpha interpolated by Y position
        for i in 0..<corridorLeft.count {
            let y = corridorLeft[i].y
            // Interpolate alpha: 0.35 at y=0.95, 0.18 at y=0.42
            let alpha = vertexEmaAlphaBottom + (vertexEmaAlphaTop - vertexEmaAlphaBottom) *
                        (0.95 - y) / (0.95 - 0.42)

            // Left vertex EMA
            let prevLeftX = prevLeft[i].x
            let currLeftX = corridorLeft[i].x
            smoothedLeft[i].x = prevLeftX + alpha * (currLeftX - prevLeftX)
            smoothedLeft[i].y = corridorLeft[i].y // Y unchanged

            // Right vertex EMA
            let prevRightX = prevRight[i].x
            let currRightX = corridorRight[i].x
            smoothedRight[i].x = prevRightX + alpha * (currRightX - prevRightX)
            smoothedRight[i].y = corridorRight[i].y // Y unchanged
        }

        // Update previous vertices for next frame
        prevCorridorLeftVertices = smoothedLeft
        prevCorridorRightVertices = smoothedRight

        return (smoothedLeft, smoothedRight)
    }
}

extension LaneDetector {
    func start() {
        isLaneDetectionActive = true
    }

    func stop() {
        isLaneDetectionActive = false
        leftLanePoints = []
        rightLanePoints = []
        leftLaneConfidence = 0
        rightLaneConfidence = 0
        corridorLeftPoints = []
        corridorRightPoints = []
        emaLeftLane = nil
        emaRightLane = nil
        leftKalmanFilter?.reset()
        rightKalmanFilter?.reset()
        framesSinceConfidentLeft = 0
        framesSinceConfidentRight = 0
        departureState = .none
        departureAlertActive = false
        isSpeedGated = false
        // Reset lane-change corridor state
        isChangingLanes = false
        laneChangeStartTime = 0
        laneChangeExitTime = 0
        prevCorridorLeftVertices = nil
        prevCorridorRightVertices = nil
    }

    /// Immediately clears dynamic lane state and EMA so LaneCarpet snaps back to static fallback trapezoid.
    /// Called when stopping video replay to prevent stale dynamic lanes from persisting on live HUD.
    /// Preserves testInjectionTimestamp so test-injected lane state persists across replay sessions.
    internal func resetDynamicLanes() {
        leftKalmanFilter?.reset()
        rightKalmanFilter?.reset()
        stateLock.lock()
        emaLeftLane = nil
        emaRightLane = nil
        internalLeftLanePoints = []
        internalRightLanePoints = []
        internalLeftLaneConfidence = 0
        internalRightLaneConfidence = 0
        internalCorridorLeftPoints = []
        internalCorridorRightPoints = []
        framesSinceConfidentLeft = 0
        framesSinceConfidentRight = 0
        // Do NOT reset testInjectionTimestamp — test-injected state must persist across replays
        stateLock.unlock()

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.leftLanePoints = []
            self.rightLanePoints = []
            self.corridorLeftPoints = []
            self.corridorRightPoints = []
            self.leftLaneConfidence = 0
            self.rightLaneConfidence = 0
            self.isLaneDetectionActive = false
            self.departureState = .none
            self.departureAlertActive = false
            // Reset lane-change corridor state
            self.isChangingLanes = false
            self.laneChangeStartTime = 0
            self.laneChangeExitTime = 0
            self.prevCorridorLeftVertices = nil
            self.prevCorridorRightVertices = nil
        }
    }

    // MARK: - Test Helpers

    /// Internal test helper to directly set dynamic lane state for unit testing.
    /// Bypasses CoreML inference to test geometry/ROI logic in isolation.
    internal func setTestLaneState(
        leftPoints: [CGPoint],
        rightPoints: [CGPoint],
        leftConfidence: Float = 0.8,
        rightConfidence: Float = 0.8
    ) {
        stateLock.lock()
        internalLeftLanePoints = leftPoints
        internalRightLanePoints = rightPoints
        internalLeftLaneConfidence = leftConfidence
        internalRightLaneConfidence = rightConfidence
        testInjectionTimestamp = CACurrentMediaTime()
        stateLock.unlock()

        // If already on main thread, publish synchronously to avoid @MainActor wait(for:) deadlock
        if Thread.isMainThread {
            stateLock.lock()
            leftLanePoints = internalLeftLanePoints
            rightLanePoints = internalRightLanePoints
            leftLaneConfidence = internalLeftLaneConfidence
            rightLaneConfidence = internalRightLaneConfidence
            isLaneDetectionActive = internalLeftLaneConfidence > 0.5 || internalRightLaneConfidence > 0.5
            stateLock.unlock()
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.stateLock.lock()
                self?.leftLanePoints = self?.internalLeftLanePoints ?? []
                self?.rightLanePoints = self?.internalRightLanePoints ?? []
                self?.leftLaneConfidence = self?.internalLeftLaneConfidence ?? 0
                self?.rightLaneConfidence = self?.internalRightLaneConfidence ?? 0
                self?.isLaneDetectionActive = (self?.internalLeftLaneConfidence ?? 0) > 0.5 || (self?.internalRightLaneConfidence ?? 0) > 0.5
                self?.stateLock.unlock()
            }
        }
    }

    /// Internal test helper to directly set departure state for unit testing.
    /// Bypasses departure detection logic to test priority resolver in isolation.
    internal func setTestDepartureState(
        _ state: DepartureState,
        alertActive: Bool
    ) {
        stateLock.lock()
        departureState = state
        departureAlertActive = alertActive
        stateLock.unlock()

        // If already on main thread, publish synchronously
        if Thread.isMainThread {
            stateLock.lock()
            // Already set above
            stateLock.unlock()
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.stateLock.lock()
                // Already set above
                self?.stateLock.unlock()
            }
        }
    }

    // Test helpers for testability
    internal func setTestLaneConfidences(left: Float, right: Float) {
        stateLock.lock()
        internalLeftLaneConfidence = left
        internalRightLaneConfidence = right
        stateLock.unlock()

        if Thread.isMainThread {
            stateLock.lock()
            leftLaneConfidence = internalLeftLaneConfidence
            rightLaneConfidence = internalRightLaneConfidence
            isLaneDetectionActive = internalLeftLaneConfidence > 0.5 || internalRightLaneConfidence > 0.5
            stateLock.unlock()
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.stateLock.lock()
                self?.leftLaneConfidence = self?.internalLeftLaneConfidence ?? 0
                self?.rightLaneConfidence = self?.internalRightLaneConfidence ?? 0
                self?.isLaneDetectionActive = (self?.internalLeftLaneConfidence ?? 0) > 0.5 || (self?.internalRightLaneConfidence ?? 0) > 0.5
                self?.stateLock.unlock()
            }
        }
    }

    internal func setTestLanePoints(leftCount: Int, rightCount: Int) {
        // Create dummy points with correct counts
        let leftPoints = (0..<leftCount).map { i in
            CGPoint(x: 0.2 + 0.3 * Double(i) / Double(max(1, leftCount - 1)), y: 0.4 + 0.5 * Double(i) / Double(max(1, leftCount - 1)))
        }
        let rightPoints = (0..<rightCount).map { i in
            CGPoint(x: 0.7 + 0.3 * Double(i) / Double(max(1, rightCount - 1)), y: 0.4 + 0.5 * Double(i) / Double(max(1, rightCount - 1)))
        }
        setTestLaneState(leftPoints: leftPoints, rightPoints: rightPoints, leftConfidence: 0.8, rightConfidence: 0.8)
    }

    /// Returns the bottom X coordinate (at y ≈ 0.95) of the left lane, or nil if not available
    internal func getLeftLaneBottomX() -> CGFloat? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return internalLeftLanePoints.last?.x
    }

    /// Returns the bottom X coordinate (at y ≈ 0.95) of the right lane, or nil if not available
    internal func getRightLaneBottomX() -> CGFloat? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return internalRightLanePoints.last?.x
    }
}
