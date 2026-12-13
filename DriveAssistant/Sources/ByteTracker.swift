import Foundation
import CoreGraphics

/// Tracked vehicle with persistent track ID across frames
public struct TrackedVehicle: Equatable {
    public let trackID: Int
    public let boundingBox: CGRect
    public let confidence: Float
    public let label: String
    public let age: Int
    public let timeSinceUpdate: Int
    public let isHighConfidence: Bool
}

/// 2D constant-velocity Kalman filter state: [centerX, centerY, width, height, vx, vy, vw, vh]
private struct KalmanState {
    var x: [Double] = Array(repeating: 0, count: 8)  // State vector
    var P: [[Double]] = Array(repeating: Array(repeating: 0, count: 8), count: 8)  // Covariance matrix
    var initialized = false
}

/// ByteTracker: tracks vehicles across frames using Kalman filtering and IoU-based association
/// Tuned for Vietnamese urban traffic (agile motorbikes + cars, higher process noise on velocity)
public final class ByteTracker {
    // Kalman filter parameters tuned for Vietnamese traffic
    private let dt: Double = 1.0 / 15.0  // 15 FPS assumption

    // Process noise - higher on velocity for agile motorbikes
    private let qPos: Double = 0.01       // Position process noise
    private let qVel: Double = 0.5        // Velocity process noise (higher for agile vehicles)
    private let qSize: Double = 0.005     // Size process noise

    // Measurement noise
    private let rPos: Double = 0.02       // Position measurement noise
    private let rSize: Double = 0.01      // Size measurement noise

    // Tracking parameters
    private let maxTimeSinceUpdate: Int = 10
    private let highConfidenceThreshold: Float = 0.35
    private let lowConfidenceThreshold: Float = 0.15
    private let stage1IoUThreshold: CGFloat = 0.25
    private let stage2IoUThreshold: CGFloat = 0.20

    // State
    private var tracks: [Int: TrackState] = [:]
    private var nextTrackID: Int = 1
    private let lock = NSLock()

    private struct TrackState {
        var kalman: KalmanState
        var label: String
        var confidence: Float
        var age: Int = 0
        var timeSinceUpdate: Int = 0
        var hits: Int = 0  // Consecutive successful updates
    }

    public init() {}

    /// Reset all tracks and ID counter
    public func reset() {
        lock.lock()
        defer { lock.unlock() }
        tracks.removeAll()
        nextTrackID = 1
    }

    /// Update tracks with new detections
    /// - Parameter detections: Array of (boundingBox, confidence, label) in normalized coordinates [0..1]
    /// - Returns: Array of currently active tracked vehicles
    public func update(detections: [(CGRect, Float, String)]) -> [TrackedVehicle] {
        lock.lock()
        defer { lock.unlock() }

        // Separate detections by confidence
        let highConfDetections = detections.filter { $0.1 >= highConfidenceThreshold }
        let lowConfDetections = detections.filter { $0.1 >= lowConfidenceThreshold && $0.1 < highConfidenceThreshold }

        // Predict all existing tracks
        for trackID in tracks.keys {
            var track = tracks[trackID]!
            predict(&track.kalman)
            tracks[trackID] = track
        }

        // Stage 1: Match high-confidence detections to ALL active/coasting tracks (IoU >= 0.25)
        var matchedTrackIDs: Set<Int> = []
        var matchedDetectionIndices: Set<Int> = []

        // Get all track IDs sorted by age (older tracks first for stability)
        let allTrackIDs = tracks.keys.sorted { tracks[$0]!.age > tracks[$1]!.age }

        for trackID in allTrackIDs {
            guard var track = tracks[trackID] else { continue }
            let predictedBox = getBoundingBox(from: track.kalman)

            var bestIoU: CGFloat = 0
            var bestDetIdx: Int = -1

            for (idx, detection) in highConfDetections.enumerated() {
                guard !matchedDetectionIndices.contains(idx) else { continue }
                let iou = intersectionOverUnion(predictedBox, detection.0)
                if iou >= stage1IoUThreshold && iou > bestIoU {
                    bestIoU = iou
                    bestDetIdx = idx
                }
            }

            if bestDetIdx >= 0 {
                // Match found - update track
                let detection = highConfDetections[bestDetIdx]
                updateKalman(&track.kalman, with: detection.0)
                track.confidence = detection.1
                track.label = detection.2
                track.timeSinceUpdate = 0
                track.age += 1
                track.hits += 1
                tracks[trackID] = track
                matchedTrackIDs.insert(trackID)
                matchedDetectionIndices.insert(bestDetIdx)
            }
        }

        // Stage 2: Match remaining low-confidence detections to unmatched tracks (IoU >= 0.20)
        let unmatchedTrackIDs = allTrackIDs.filter { !matchedTrackIDs.contains($0) }

        for trackID in unmatchedTrackIDs {
            guard var track = tracks[trackID] else { continue }
            let predictedBox = getBoundingBox(from: track.kalman)

            var bestIoU: CGFloat = 0
            var bestDetIdx: Int = -1

            for (idx, detection) in lowConfDetections.enumerated() {
                guard !matchedDetectionIndices.contains(idx) else { continue }
                let iou = intersectionOverUnion(predictedBox, detection.0)
                if iou >= stage2IoUThreshold && iou > bestIoU {
                    bestIoU = iou
                    bestDetIdx = idx
                }
            }

            if bestDetIdx >= 0 {
                // Match found - update track with low-confidence detection (coasting)
                let detection = lowConfDetections[bestDetIdx]
                updateKalman(&track.kalman, with: detection.0)
                track.confidence = detection.1
                track.label = detection.2
                track.timeSinceUpdate = 0
                track.age += 1
                track.hits += 1
                tracks[trackID] = track
                matchedTrackIDs.insert(trackID)
                matchedDetectionIndices.insert(bestDetIdx)
            } else {
                // No match - increment timeSinceUpdate
                track.timeSinceUpdate += 1
                tracks[trackID] = track
            }
        }

        // Initialize new tracks from unmatched high-confidence detections
        for (idx, detection) in highConfDetections.enumerated() {
            guard !matchedDetectionIndices.contains(idx) else { continue }
            let trackID = nextTrackID
            nextTrackID += 1

            var kalman = KalmanState()
            initializeKalman(&kalman, with: detection.0)

            let track = TrackState(
                kalman: kalman,
                label: detection.2,
                confidence: detection.1,
                age: 1,
                timeSinceUpdate: 0,
                hits: 1
            )
            tracks[trackID] = track
        }

        // Prune tracks with timeSinceUpdate > maxTimeSinceUpdate
        tracks = tracks.filter { $0.value.timeSinceUpdate <= maxTimeSinceUpdate }

        // Build output array (only active tracks with timeSinceUpdate == 0)
        var results: [TrackedVehicle] = []
        for (trackID, track) in tracks {
            let box = getBoundingBox(from: track.kalman)
            let isHighConf = track.confidence >= highConfidenceThreshold
            let vehicle = TrackedVehicle(
                trackID: trackID,
                boundingBox: box,
                confidence: track.confidence,
                label: track.label,
                age: track.age,
                timeSinceUpdate: track.timeSinceUpdate,
                isHighConfidence: isHighConf
            )
            results.append(vehicle)
        }

        // Sort by trackID for deterministic output
        results.sort { $0.trackID < $1.trackID }
        return results
    }

    // MARK: - Kalman Filter Implementation

    private func initializeKalman(_ state: inout KalmanState, with box: CGRect) {
        // State: [cx, cy, w, h, vx, vy, vw, vh]
        state.x[0] = Double(box.midX)
        state.x[1] = Double(box.midY)
        state.x[2] = Double(box.width)
        state.x[3] = Double(box.height)
        state.x[4] = 0  // vx
        state.x[5] = 0  // vy
        state.x[6] = 0  // vw
        state.x[7] = 0  // vh

        // Initial covariance
        for i in 0..<8 {
            for j in 0..<8 {
                state.P[i][j] = (i == j) ? (i < 4 ? 0.1 : 1.0) : 0
            }
        }
        state.initialized = true
    }

    private func predict(_ state: inout KalmanState) {
        guard state.initialized else { return }

        // State transition matrix F (constant velocity model)
        // x = F * x
        // [cx']   [1 0 0 0 dt 0  0  0] [cx]
        // [cy']   [0 1 0 0 0  dt 0  0] [cy]
        // [w' ] = [0 0 1 0 0  0  dt 0] [w ]
        // [h' ]   [0 0 0 1 0  0  0 dt] [h ]
        // [vx']   [0 0 0 0 1  0  0  0] [vx]
        // [vy']   [0 0 0 0 0  1  0  0] [vy]
        // [vw']   [0 0 0 0 0  0  1  0] [vw]
        // [vh']   [0 0 0 0 0  0  0  1] [vh]

        // Predict state
        state.x[0] += state.x[4] * dt
        state.x[1] += state.x[5] * dt
        state.x[2] += state.x[6] * dt
        state.x[3] += state.x[7] * dt

        // Predict covariance: P = F * P * F^T + Q
        var newP = Array(repeating: Array(repeating: 0.0, count: 8), count: 8)

        // F * P
        for i in 0..<8 {
            for j in 0..<8 {
                var sum = 0.0
                for k in 0..<8 {
                    let f = (i == k) ? 1.0 : ((i < 4 && k == i + 4) ? dt : 0.0)
                    sum += f * state.P[k][j]
                }
                newP[i][j] = sum
            }
        }

        // (F * P) * F^T
        var newP2 = Array(repeating: Array(repeating: 0.0, count: 8), count: 8)
        for i in 0..<8 {
            for j in 0..<8 {
                var sum = 0.0
                for k in 0..<8 {
                    let f = (j == k) ? 1.0 : ((j < 4 && k == j + 4) ? dt : 0.0)
                    sum += newP[i][k] * f
                }
                newP2[i][j] = sum
            }
        }

        // Add process noise Q
        for i in 0..<8 {
            let q: Double
            if i < 4 { q = (i < 2) ? qPos : qSize }
            else { q = (i < 6) ? qVel : qSize }
            newP2[i][i] += q
        }

        state.P = newP2
    }

    private func updateKalman(_ state: inout KalmanState, with box: CGRect) {
        guard state.initialized else { return }

        // Measurement: [cx, cy, w, h]
        let z = [Double(box.midX), Double(box.midY), Double(box.width), Double(box.height)]

        // Measurement matrix H (selects position and size)
        // H = [I_4x4, 0_4x4]

        // Innovation: y = z - H * x
        var y = [0.0, 0.0, 0.0, 0.0]
        for i in 0..<4 {
            y[i] = z[i] - state.x[i]
        }

        // Innovation covariance: S = H * P * H^T + R
        var S = Array(repeating: Array(repeating: 0.0, count: 4), count: 4)
        for i in 0..<4 {
            for j in 0..<4 {
                var sum = 0.0
                for k in 0..<8 {
                    for l in 0..<8 {
                        let h1 = (i == k) ? 1.0 : 0.0
                        let h2 = (j == l) ? 1.0 : 0.0
                        sum += h1 * state.P[k][l] * h2
                    }
                }
                S[i][j] = sum
            }
            // Add measurement noise
            S[i][i] += (i < 2) ? rPos : rSize
        }

        // Kalman gain: K = P * H^T * S^-1
        // We only need the 8x4 gain matrix
        var K = Array(repeating: Array(repeating: 0.0, count: 4), count: 8)

        // Compute S inverse (4x4)
        let SInv = invertMatrix(S)
        if SInv.isEmpty { return } // Singular matrix

        // K = P * H^T * S^-1
        for i in 0..<8 {
            for j in 0..<4 {
                var sum = 0.0
                for k in 0..<8 {
                    let h = (j == k) ? 1.0 : 0.0
                    sum += state.P[i][k] * h
                }
                // Multiply by S^-1
                var kSum = 0.0
                for l in 0..<4 {
                    kSum += sum * SInv[l][j]
                }
                K[i][j] = kSum
            }
        }

        // Update state: x = x + K * y
        for i in 0..<8 {
            var sum = 0.0
            for j in 0..<4 {
                sum += K[i][j] * y[j]
            }
            state.x[i] += sum
        }

        // Update covariance: P = (I - K * H) * P
        var IminusKH = Array(repeating: Array(repeating: 0.0, count: 8), count: 8)
        for i in 0..<8 {
            for j in 0..<8 {
                var sum = 0.0
                for k in 0..<4 {
                    sum += K[i][k] * ((j == k) ? 1.0 : 0.0)
                }
                IminusKH[i][j] = (i == j ? 1.0 : 0.0) - sum
            }
        }

        var newP = Array(repeating: Array(repeating: 0.0, count: 8), count: 8)
        for i in 0..<8 {
            for j in 0..<8 {
                var sum = 0.0
                for k in 0..<8 {
                    sum += IminusKH[i][k] * state.P[k][j]
                }
                newP[i][j] = sum
            }
        }
        state.P = newP
    }

    private func getBoundingBox(from state: KalmanState) -> CGRect {
        guard state.initialized else { return .zero }
        let cx = state.x[0]
        let cy = state.x[1]
        let w = max(0.001, state.x[2])
        let h = max(0.001, state.x[3])
        return CGRect(
            x: cx - w/2,
            y: cy - h/2,
            width: w,
            height: h
        )
    }

    /// Returns the Kalman-predicted bounding box at `t + horizonSeconds` for a given track.
    /// Only projects for confirmed tracks (age >= 3, timeSinceUpdate == 0).
    /// Clamps lateral velocity to prevent stationary roadside objects from drifting into the ego lane.
    /// Projects bounding-box size rates (vw, vh) clamped to [0.7x, 1.5x] of current size.
    /// - Parameters:
    ///   - trackID: The track ID to project
    ///   - horizonSeconds: Time horizon in seconds (e.g., 1.5 for 1.5s projection)
    /// - Returns: Predicted bounding box, or `nil` if track is unconfirmed/unstable or doesn't exist
    public func predictedBoundingBox(for trackID: Int, horizonSeconds: Double) -> CGRect? {
        lock.lock()
        defer { lock.unlock() }

        guard let track = tracks[trackID] else { return nil }
        guard track.age >= 3, track.timeSinceUpdate == 0 else { return nil }
        guard track.kalman.initialized else { return nil }

        let dt = self.dt
        let steps = Int(horizonSeconds / dt)
        guard steps > 0 else { return getBoundingBox(from: track.kalman) }

        // Extract current Kalman state
        var x = track.kalman.x
        // State: [cx, cy, w, h, vx, vy, vw, vh]
        let vx = x[4]
        let vy = x[5]
        let vw = x[6]
        let vh = x[7]

        // Stationary noise deadband + realistic physical cap:
        // - Objects with |vx| < 0.01 normalized/s (jitter) project 0.0 lateral drift
        // - Genuine cut-in vehicles with |vx| >= 0.03 normalized/s project accurately
        // - Cap at ±0.45 normalized/s (≈ 6.75 m/s at 15m range) for physical realism
        let effectiveVx = abs(vx) < 0.01 ? 0.0 : max(-0.45, min(0.45, vx))

        // Project forward
        let projectedCx = x[0] + effectiveVx * horizonSeconds
        let projectedCy = x[1] + vy * horizonSeconds
        let currentW = max(0.001, x[2])
        let currentH = max(0.001, x[3])

        // Project size rates with clamping to [0.7x, 1.5x] of current size
        let projectedW = min(currentW * 1.5, max(currentW * 0.7, currentW + vw * horizonSeconds))
        let projectedH = min(currentH * 1.5, max(currentH * 0.7, currentH + vh * horizonSeconds))

        return CGRect(
            x: projectedCx - projectedW/2,
            y: projectedCy - projectedH/2,
            width: projectedW,
            height: projectedH
        )
    }

    // MARK: - Matrix Utilities

    private func invertMatrix(_ m: [[Double]]) -> [[Double]] {
        let n = m.count
        guard n > 0 else { return [] }

        // Augment with identity
        var aug = Array(repeating: Array(repeating: 0.0, count: 2*n), count: n)
        for i in 0..<n {
            for j in 0..<n {
                aug[i][j] = m[i][j]
            }
            aug[i][n + i] = 1.0
        }

        // Gaussian elimination
        for col in 0..<n {
            // Find pivot
            var pivot = col
            for row in col..<n {
                if abs(aug[row][col]) > abs(aug[pivot][col]) {
                    pivot = row
                }
            }

            if abs(aug[pivot][col]) < 1e-10 {
                return [] // Singular
            }

            // Swap rows
            if pivot != col {
                aug.swapAt(pivot, col)
            }

            // Normalize pivot row
            let pivotVal = aug[col][col]
            for j in 0..<2*n {
                aug[col][j] /= pivotVal
            }

            // Eliminate other rows
            for row in 0..<n {
                if row == col { continue }
                let factor = aug[row][col]
                for j in 0..<2*n {
                    aug[row][j] -= factor * aug[col][j]
                }
            }
        }

        // Extract inverse
        var inv = Array(repeating: Array(repeating: 0.0, count: n), count: n)
        for i in 0..<n {
            for j in 0..<n {
                inv[i][j] = aug[i][n + j]
            }
        }
        return inv
    }

    // MARK: - IoU

    private func intersectionOverUnion(_ lhs: CGRect, _ rhs: CGRect) -> CGFloat {
        let intersection = lhs.intersection(rhs)
        guard !intersection.isNull, intersection.width > 0, intersection.height > 0 else { return 0 }
        let union = lhs.width * lhs.height + rhs.width * rhs.height - intersection.width * intersection.height
        return union > 0 ? intersection.width * intersection.height / union : 0
    }
}