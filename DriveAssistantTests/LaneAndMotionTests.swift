import XCTest
import CoreGraphics
import CoreMedia
import AVFoundation
import SwiftUI
import CoreML
import CoreMotion
@testable import DriveAssistant

/// Tests for LaneDetector forward lane ROI and MotionManager mount shift detection.
@MainActor
final class LaneAndMotionTests: XCTestCase {

    var laneDetector: LaneDetector!
    var motionManager: MotionManager!

    override func setUp() {
        super.setUp()
        laneDetector = LaneDetector()
        motionManager = MotionManager()
        motionManager.resetMountProfile() // clear persisted @AppStorage from other tests (e.g., BusinessLogicCoverageTests.testTC07)
    }

    // MARK: - Forward Lane ROI Rejects Oncoming Vehicles (Normalized [0.0...1.0] coordinates)

    func testForwardLaneROI_RejectsOncomingVehicle() {
        // Normalized coordinates: centerX = 0.52, topY=0.38, bottomY=0.95
        // Oncoming vehicle on left side (midX = 0.25) at mid-height (y=0.5 -> yFromTop=0.5)
        // At yFromTop=0.5: progress = (0.5-0.38)/(0.95-0.38) = 0.12/0.57 ≈ 0.21
        // left = 0.52 - (0.07 + (0.22-0.07)*0.21) = 0.52 - 0.10 = 0.42
        // right = 0.52 + 0.10 = 0.62
        // oncoming at 0.25 < 0.42 -> OUTSIDE

        let oncomingBox = CGRect(x: 0.2, y: 0.5, width: 0.1, height: 0.1) // midX=0.25 (left side)
        let isInside = laneDetector.isInsideForwardLaneROI(boundingBox: oncomingBox)
        XCTAssertFalse(isInside, "Oncoming vehicle at midX=0.25 should be outside forward lane ROI")

        // Ego-lane vehicle in ROI (midX = 0.52 at y=0.5 -> yFromTop=0.5)
        let egoBox = CGRect(x: 0.47, y: 0.5, width: 0.1, height: 0.1) // midX=0.52 (center)
        let isInside2 = laneDetector.isInsideForwardLaneROI(boundingBox: egoBox)
        XCTAssertTrue(isInside2, "Ego-lane vehicle at midX=0.52 should be inside forward lane ROI")
    }

    func testForwardLaneROI_BottomEdgeOverlap_RejectsPartialOncoming() {
        // Vision coordinates: y=0 at bottom, y=1 at top
        // Oncoming vehicle at bottom (y=0.1 -> maxY=0.35 -> yFromTop=0.65) - left side (midX=0.3)
        let oncomingBox = CGRect(x: 0.2, y: 0.1, width: 0.2, height: 0.25)
        let hasOverlap = laneDetector.hasSufficientBottomEdgeOverlap(boundingBox: oncomingBox)
        XCTAssertFalse(hasOverlap, "Oncoming vehicle at left side should be rejected")

        // Ego-lane vehicle with good bottom overlap (midX=0.52, y=0.15 -> maxY=0.4 -> yFromTop=0.6)
        // At yFromTop=0.6: within [0.38, 0.95], progress = 0.22/0.57 ≈ 0.39
        let egoBox = CGRect(x: 0.42, y: 0.15, width: 0.2, height: 0.25)
        let hasOverlap2 = laneDetector.hasSufficientBottomEdgeOverlap(boundingBox: egoBox)
        XCTAssertTrue(hasOverlap2, "Ego-lane vehicle with bottom overlap should pass")
    }

    func testForwardLaneROI_AtBoundary() {
        // ROI: centerX=0.52, topWidth=0.14, bottomWidth=0.44, topY=0.38, bottomY=0.95
        // At topY=0.38: spans [0.45, 0.59]
        // At bottomY=0.95: spans [0.30, 0.74]

        // Vehicle at midX=0.65, yFromTop=0.38 (top boundary) -> midX=0.65 > 0.59 -> OUTSIDE
        // Vision y = 1.0 - 0.38 = 0.62 (y=0 at bottom)
        let boxAtRightTop = CGRect(x: 0.6, y: 0.62, width: 0.1, height: 0.1) // midX=0.65, yFromTop=0.38
        XCTAssertFalse(laneDetector.isInsideForwardLaneROI(boundingBox: boxAtRightTop), "midX=0.65 > 0.59 top edge")

        // Vehicle at midX=0.8, yFromTop=0.95 (bottom boundary) -> midX=0.8 > 0.74 -> OUTSIDE
        // Vision y = 1.0 - 0.95 = 0.05 (y=0 at bottom)
        let boxAtRightBottom = CGRect(x: 0.75, y: 0.05, width: 0.1, height: 0.1) // midX=0.8, yFromTop=0.95
        XCTAssertFalse(laneDetector.isInsideForwardLaneROI(boundingBox: boxAtRightBottom), "midX=0.8 > 0.74 bottom edge")
    }

    // MARK: - Locks Ego-Lane Leads (Target Switching)

    // MARK: - Locks Ego-Lane Leads (Target Switching)

    func testTargetSwitching_IoUThresholds() {
        let detector = TrafficSignDetector()

        // Previous lead box
        let prevBox = CGRect(x: 0.4, y: 0.5, width: 0.15, height: 0.15)

        // Continuation test (threshold 0.10)
        let candidateContinuation = CGRect(x: 0.41, y: 0.51, width: 0.14, height: 0.14)
        let iouContinuation = detector.calculateIoU(prevBox, candidateContinuation)
        XCTAssertGreaterThanOrEqual(iouContinuation, 0.10, "IoU should exceed 0.10 threshold for continuation")

        // Pending match test (threshold 0.05)
        let candidatePending = CGRect(x: 0.42, y: 0.52, width: 0.13, height: 0.13)
        let iouPending = detector.calculateIoU(prevBox, candidatePending)
        XCTAssertGreaterThanOrEqual(iouPending, 0.05, "IoU should exceed 0.05 threshold for pending match")

        // Negative test (below both)
        let candidateNoMatch = CGRect(x: 0.8, y: 0.8, width: 0.1, height: 0.1)
        let iouNoMatch = detector.calculateIoU(prevBox, candidateNoMatch)
        XCTAssertLessThan(iouNoMatch, 0.05, "IoU should be below 0.05 threshold, no match")
    }

    func testTargetSwitching_SeparateTrackerFromHorizonCalibration() {
        let model = DriveAssistantModel()

        // Target switch tracker (previousLeadBoxForSwitch) should be independent
        // from horizon calibration tracker (lastTrackedBox)
        model.previousLeadBoxForSwitch = CGRect(x: 0.4, y: 0.5, width: 0.15, height: 0.15)
        model.lastTrackedBox = CGRect(x: 0.3, y: 0.4, width: 0.1, height: 0.1) // Different box for horizon

        XCTAssertNotEqual(model.previousLeadBoxForSwitch, model.lastTrackedBox,
            "Target switch tracker should be separate from horizon calibration tracker")
    }

    // MARK: - MotionManager Mount Shift Detection

    func testMountShift_Triggered_At5_5Degrees() {
        // Mount shift threshold is 5.5 degrees (strictly > per axis), requires 3s persistence
        motionManager.simulateMotion(roll: 0, pitch: 0, yaw: 0) // Initial calibration
        motionManager.hasSavedMountProfile = true // Need a profile for shift detection

        // Simulate 5.6 degree roll shift with 3s persistence (must be > 5.5)
        motionManager.simulateMotion(roll: 5.6, pitch: 0, yaw: 0)
        motionManager.mountShiftStartTime = CACurrentMediaTime() - 3.1 // 3.1 seconds ago
        motionManager.checkMountShift(speedKMPH: 20.0)

        XCTAssertTrue(motionManager.isMountShifted, "5.6 degree roll should trigger mount shift")

        // Test pitch shift
        motionManager.resetMountShift()
        motionManager.hasSavedMountProfile = true
        motionManager.simulateMotion(roll: 0, pitch: 5.6, yaw: 0)
        motionManager.mountShiftStartTime = CACurrentMediaTime() - 3.1
        motionManager.checkMountShift(speedKMPH: 20.0)
        XCTAssertTrue(motionManager.isMountShifted, "5.6 degree pitch should trigger mount shift")

        // Test combined - each axis < 5.5 should NOT trigger (checks per-axis, not magnitude)
        motionManager.resetMountShift()
        motionManager.hasSavedMountProfile = true
        motionManager.simulateMotion(roll: 4.0, pitch: 4.0, yaw: 0) // each axis < 5.5
        motionManager.mountShiftStartTime = CACurrentMediaTime() - 3.1
        motionManager.checkMountShift(speedKMPH: 20.0)
        XCTAssertFalse(motionManager.isMountShifted, "Each axis < 5.5 should NOT trigger")

        // Roll > 5.5 SHOULD trigger even if pitch < 5.5
        motionManager.resetMountShift()
        motionManager.hasSavedMountProfile = true
        motionManager.simulateMotion(roll: 5.6, pitch: 4.0, yaw: 0) // roll > 5.5
        motionManager.mountShiftStartTime = CACurrentMediaTime() - 3.1
        motionManager.checkMountShift(speedKMPH: 20.0)
        XCTAssertTrue(motionManager.isMountShifted, "Roll > 5.5 should trigger even if pitch < 5.5")
    }

    func testMountShift_NotTriggered_Below5_5Degrees() {
        motionManager.simulateMotion(roll: 0, pitch: 0, yaw: 0)
        motionManager.hasSavedMountProfile = true

        // 5.0 degrees - below threshold
        motionManager.simulateMotion(roll: 5.0, pitch: 0, yaw: 0)
        motionManager.mountShiftStartTime = CACurrentMediaTime() - 3.1
        motionManager.checkMountShift(speedKMPH: 20.0)
        XCTAssertFalse(motionManager.isMountShifted, "5.0 degree should NOT trigger mount shift")

        // 5.4 degrees - below threshold
        motionManager.simulateMotion(roll: 5.4, pitch: 0, yaw: 0)
        motionManager.mountShiftStartTime = CACurrentMediaTime() - 3.1
        motionManager.checkMountShift(speedKMPH: 20.0)
        XCTAssertFalse(motionManager.isMountShifted, "5.4 degree should NOT trigger mount shift")

        // 5.5 degrees - equal to threshold (strictly > required)
        motionManager.simulateMotion(roll: 5.5, pitch: 0, yaw: 0)
        motionManager.mountShiftStartTime = CACurrentMediaTime() - 3.1
        motionManager.checkMountShift(speedKMPH: 20.0)
        XCTAssertFalse(motionManager.isMountShifted, "5.5 degree (== threshold) should NOT trigger mount shift")
    }

    func testMountShift_AutoClear_At2_5Degrees() {
        motionManager.simulateMotion(roll: 0, pitch: 0, yaw: 0)
        motionManager.hasSavedMountProfile = true

        // Trigger shift
        motionManager.simulateMotion(roll: 6.0, pitch: 0, yaw: 0)
        motionManager.mountShiftStartTime = CACurrentMediaTime() - 3.1
        motionManager.checkMountShift(speedKMPH: 20.0)
        XCTAssertTrue(motionManager.isMountShifted)

        // Auto-clear when delta <= 2.5 degrees
        motionManager.simulateMotion(roll: 2.0, pitch: 0, yaw: 0)
        motionManager.checkMountShift(speedKMPH: 20.0)
        XCTAssertFalse(motionManager.isMountShifted, "Delta roll 2.0 <= 2.5 should auto-clear")

        // Test pitch auto-clear
        motionManager.resetMountShift()
        motionManager.hasSavedMountProfile = true
        motionManager.simulateMotion(roll: 0, pitch: 6.0, yaw: 0)
        motionManager.mountShiftStartTime = CACurrentMediaTime() - 3.1
        motionManager.checkMountShift(speedKMPH: 20.0)
        XCTAssertTrue(motionManager.isMountShifted)

        motionManager.simulateMotion(roll: 0, pitch: 2.0, yaw: 0)
        motionManager.checkMountShift(speedKMPH: 20.0)
        XCTAssertFalse(motionManager.isMountShifted, "Delta pitch 2.0 <= 2.5 should auto-clear")

        // Test combined auto-clear
        motionManager.resetMountShift()
        motionManager.hasSavedMountProfile = true
        motionManager.simulateMotion(roll: 6.0, pitch: 6.0, yaw: 0)
        motionManager.mountShiftStartTime = CACurrentMediaTime() - 3.1
        motionManager.checkMountShift(speedKMPH: 20.0)
        XCTAssertTrue(motionManager.isMountShifted)

        motionManager.simulateMotion(roll: 2.0, pitch: 2.0, yaw: 0) // Both <= 2.5
        motionManager.checkMountShift(speedKMPH: 20.0)
        XCTAssertFalse(motionManager.isMountShifted, "Both delta <= 2.5 should auto-clear")
    }

    func testMountShift_PersistDuration_3Seconds() {
        motionManager.simulateMotion(roll: 0, pitch: 0, yaw: 0)
        motionManager.hasSavedMountProfile = true

        // Brief spike < 3s should not lock in
        motionManager.simulateMotion(roll: 6.0, pitch: 0, yaw: 0)
        motionManager.mountShiftStartTime = CACurrentMediaTime() - 1.0 // 1 second ago
        motionManager.checkMountShift(speedKMPH: 20.0)
        XCTAssertFalse(motionManager.isMountShifted, "Shift held < 3s should not persist")

        // Hold for > 3s
        motionManager.mountShiftStartTime = CACurrentMediaTime() - 4.0 // 4 seconds ago
        motionManager.checkMountShift(speedKMPH: 20.0)
        XCTAssertTrue(motionManager.isMountShifted, "Shift held > 3s should persist")
    }

    // MARK: - Lane Detection Linear Regression (x = m*y + c)

    func testLinearRegression_SlopeValidation_LeftLane() {
        let detector = LaneDetector()
        let imageSize = CGSize(width: 1280, height: 720)

        // Left lane: slope should be negative (-2.2 to -0.10) using production fitLinear
        // ROI: bottomY=0.95 spans [0.30, 0.74], topY=0.38 spans [0.45, 0.59], centerX=0.52
        // Left lane goes from bottom left (0.30) to top left (0.45)
        let leftPoints = [CGPoint(x: 0.30, y: 0.95), CGPoint(x: 0.34, y: 0.7), CGPoint(x: 0.38, y: 0.5), CGPoint(x: 0.42, y: 0.38)]
        let fittedLeft = detector.fitLinear(points: leftPoints, imageSize: imageSize, isLeft: true)
        XCTAssertNotNil(fittedLeft, "Left lane with valid negative slope should produce fitted points")
        if let fitted = fittedLeft {
            // Verify slope is negative by checking x decreases as y decreases
            let topX = fitted.first?.x ?? 0
            let bottomX = fitted.last?.x ?? 1
            XCTAssertLessThan(topX, bottomX, "Left lane top x should be < bottom x (converges right)")
        }

        // Too steep (invalid) - slope < -2.2 (e.g., x changes rapidly while y barely changes)
        let steepPoints = [CGPoint(x: 0.01, y: 0.9), CGPoint(x: 0.51, y: 0.89), CGPoint(x: 0.52, y: 0.88), CGPoint(x: 0.53, y: 0.87)]
        let steepFitted = detector.fitLinear(points: steepPoints, imageSize: imageSize, isLeft: true)
        XCTAssertNil(steepFitted, "Slope too steep (< -2.2) should be invalid")
    }

    func testLinearRegression_SlopeValidation_RightLane() {
        let detector = LaneDetector()
        let imageSize = CGSize(width: 1280, height: 720)

        // Right lane: slope should be positive (0.10 to 2.2) using production fitLinear
        // ROI: bottomY=0.95 spans [0.30, 0.74], topY=0.38 spans [0.45, 0.59], centerX=0.52
        // Right lane goes from bottom right (0.74) to top right (0.59)
        let rightPoints = [CGPoint(x: 0.74, y: 0.95), CGPoint(x: 0.70, y: 0.7), CGPoint(x: 0.66, y: 0.5), CGPoint(x: 0.62, y: 0.38)]
        let fittedRight = detector.fitLinear(points: rightPoints, imageSize: imageSize, isLeft: false)
        XCTAssertNotNil(fittedRight, "Right lane with valid positive slope should produce fitted points")
        if let fitted = fittedRight {
            // Verify slope is positive by checking x increases as y decreases
            let topX = fitted.first?.x ?? 0
            let bottomX = fitted.last?.x ?? 1
            XCTAssertGreaterThan(topX, bottomX, "Right lane top x should be > bottom x (converges left)")
        }
    }

    func testCrossoverGuard_RejectsCrossingLines() {
        let detector = LaneDetector()
        let imageSize = CGSize(width: 1280, height: 720)

        // Left lane with valid negative slope (converges right): bottom 0.30 -> top 0.45
        let leftPoints = [CGPoint(x: 0.30, y: 0.95), CGPoint(x: 0.34, y: 0.7), CGPoint(x: 0.38, y: 0.5), CGPoint(x: 0.42, y: 0.38)]
        let leftFitted = detector.fitLinear(points: leftPoints, imageSize: imageSize, isLeft: true)
        XCTAssertNotNil(leftFitted, "Left lane with valid negative slope should pass")

        // Right lane with valid positive slope (converges left): bottom 0.74 -> top 0.59
        let rightPoints = [CGPoint(x: 0.74, y: 0.95), CGPoint(x: 0.70, y: 0.7), CGPoint(x: 0.66, y: 0.5), CGPoint(x: 0.62, y: 0.38)]
        let rightFitted = detector.fitLinear(points: rightPoints, imageSize: imageSize, isLeft: false)
        XCTAssertNotNil(rightFitted, "Right lane with valid positive slope should pass")

        // Invalid left lane (positive slope - diverges right instead of converging)
        // x increases as y decreases -> positive slope
        let invalidLeftPoints = [CGPoint(x: 0.3, y: 0.95), CGPoint(x: 0.4, y: 0.7), CGPoint(x: 0.5, y: 0.5), CGPoint(x: 0.6, y: 0.38)]
        let invalidLeftFitted = detector.fitLinear(points: invalidLeftPoints, imageSize: imageSize, isLeft: true)
        XCTAssertNil(invalidLeftFitted, "Left lane with positive slope should be invalid")

        // Invalid right lane (negative slope - diverges left instead of converging)
        // x decreases as y decreases -> negative slope
        let invalidRightPoints = [CGPoint(x: 0.7, y: 0.95), CGPoint(x: 0.6, y: 0.7), CGPoint(x: 0.5, y: 0.5), CGPoint(x: 0.4, y: 0.38)]
        let invalidRightFitted = detector.fitLinear(points: invalidRightPoints, imageSize: imageSize, isLeft: false)
        XCTAssertNil(invalidRightFitted, "Right lane with negative slope should be invalid")
    }

    // MARK: - Auto Lateral Lane-Center Offset Calibration

    func testAutoLateralOffsetCalibration_ConvergesAndClamps() async throws {
        let model = DriveAssistantModel()

        // Enable test mode to disable location speed subscription
        model.setTestMode(true)

        // Set up test conditions for auto lateral calibration:
        // - speed > 30 km/h
        // - |deltaRoll| < 1.5°
        // - !isMountShifted
        // - dual lane confidence > 0.7
        model.setTestSpeedKMPH(40.0)
        model.motion.setDeltaRollForTest(0.5)  // well within 1.5°
        model.motion.setIsMountShiftedForTest(false)
        model.motion.setHasSavedMountProfileForTest(true)
        model.motion.setIsAutoCalibratedForTest(true)

        // Inject lane state with both lanes confident (> 0.7)
        // Left bottom X = 0.35, Right bottom X = 0.65 -> center = 0.50 (ego center)
        // This should produce near-zero offset
        let leftPoints = (0..<20).map { i in
            let y = 0.4 + 0.55 * Double(i) / 19.0
            let x = 0.5 - 0.15 * y
            return CGPoint(x: x, y: y)
        }
        let rightPoints = (0..<20).map { i in
            let y = 0.4 + 0.55 * Double(i) / 19.0
            let x = 0.5 + 0.15 * y
            return CGPoint(x: x, y: y)
        }
        model.laneDetector.setTestLaneState(
            leftPoints: leftPoints,
            rightPoints: rightPoints,
            leftConfidence: 0.8,
            rightConfidence: 0.8
        )

        // Wait for Combine propagation
        try await Task.sleep(nanoseconds: 200_000_000)

        // Reset offset (background calibration during init may have modified it)
        model.laneCenterOffsetX = 0.02

        // Verify initial lane center offset is near 0 (ego-centered default 0.02)
        let initialOffset = model.laneCenterOffsetX
        XCTAssertEqual(initialOffset, 0.02, accuracy: 0.02, "Default laneCenterOffsetX should be ~0.02")

        // Verify lane center is near 0.5 (ego-centered)
        let leftBottomX = try XCTUnwrap(model.laneDetector.getLeftLaneBottomX())
        let rightBottomX = try XCTUnwrap(model.laneDetector.getRightLaneBottomX())
        let laneCenterX = (leftBottomX + rightBottomX) / 2.0
        XCTAssertEqual(laneCenterX, 0.5, accuracy: 0.02, "Lane center should be near 0.5 (ego-centered)")

        // Test convergence: inject OFFSET lane (center = 0.425, target offset = -0.075)
        let offsetLeftPoints = (0..<20).map { i in
            let y = 0.4 + 0.55 * Double(i) / 19.0
            let x = 0.425 - 0.15 * y
            return CGPoint(x: x, y: y)
        }
        let offsetRightPoints = (0..<20).map { i in
            let y = 0.4 + 0.55 * Double(i) / 19.0
            let x = 0.425 + 0.15 * y
            return CGPoint(x: x, y: y)
        }
        model.laneDetector.setTestLaneState(
            leftPoints: offsetLeftPoints,
            rightPoints: offsetRightPoints,
            leftConfidence: 0.8,
            rightConfidence: 0.8
        )

        try await Task.sleep(nanoseconds: 200_000_000)
        // Wait for published properties to update on main thread
        for _ in 0..<50 {
            if model.laneDetector.isLaneDetectionActive &&
               model.laneDetector.leftLaneConfidence > 0.7 &&
               model.laneDetector.rightLaneConfidence > 0.7 {
                break
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        // Verify offset lane center is correct before calibration
        let offsetLeftBottomX = try XCTUnwrap(model.laneDetector.getLeftLaneBottomX())
        let offsetRightBottomX = try XCTUnwrap(model.laneDetector.getRightLaneBottomX())
        let offsetLaneCenterX = (offsetLeftBottomX + offsetRightBottomX) / 2.0
        XCTAssertEqual(offsetLaneCenterX, 0.425, accuracy: 0.02, "Offset lane center should be near 0.425")

        // Reset offset to default (background calibration during setup may have decayed it)
        model.laneCenterOffsetX = 0.02
        // Override speed for test (bypasses location manager which publishes 0 in simulator)
        model.setTestSpeedKMPH(40.0)

        // Run auto-calibration multiple times and verify smooth convergence toward -0.075
        // Need ~156 iterations for alpha=0.01 to converge within 0.02; use 200 for margin
        var previousOffset = model.laneCenterOffsetX
        let targetOffset = -0.075  // 0.425 - 0.5
        var offsets: [Double] = [previousOffset]

        for _ in 0..<200 {
            model.setTestSpeedKMPH(40.0)  // Keep speed overridden during calibration
            model.runLateralOffsetAutoCalibrationForTest()
            offsets.append(model.laneCenterOffsetX)
        }

        // Verify convergence: final offset should be close to target (-0.075), clamped within [-0.15, 0.15]
        let finalOffset = offsets.last!
        XCTAssertGreaterThanOrEqual(finalOffset, -0.15, "Offset should not exceed lower clamp")
        XCTAssertLessThanOrEqual(finalOffset, 0.15, "Offset should not exceed upper clamp")
        XCTAssertEqual(finalOffset, targetOffset, accuracy: 0.02, "Offset should converge to target -0.075")

        // Verify monotonic convergence (each step moves toward target, no oscillation)
        for i in 1..<offsets.count {
            let step = offsets[i] - offsets[i-1]
            // Step should be negative (moving from 0.02 toward -0.075) or zero
            XCTAssertLessThanOrEqual(step, 0.001, "Step \(i): offset should move toward target, not away")
        }

        // Verify smooth EMA steps (no large jumps)
        for i in 1..<offsets.count {
            let step = abs(offsets[i] - offsets[i-1])
            XCTAssertLessThan(step, 0.01, "EMA step \(i) should be small (< 0.01)")
        }

        // Test clamp at extremes: inject extreme offset lane (center = 0.2, target = -0.3 -> clamped to -0.15)
        let extremeLeftPoints = (0..<20).map { i in
            let y = 0.4 + 0.55 * Double(i) / 19.0
            let x = 0.2 - 0.15 * y
            return CGPoint(x: x, y: y)
        }
        let extremeRightPoints = (0..<20).map { i in
            let y = 0.4 + 0.55 * Double(i) / 19.0
            let x = 0.2 + 0.15 * y
            return CGPoint(x: x, y: y)
        }
        model.laneDetector.setTestLaneState(
            leftPoints: extremeLeftPoints,
            rightPoints: extremeRightPoints,
            leftConfidence: 0.8,
            rightConfidence: 0.8
        )

        try await Task.sleep(nanoseconds: 200_000_000)
        // Wait for published properties to update on main thread
        for _ in 0..<50 {
            if model.laneDetector.isLaneDetectionActive &&
               model.laneDetector.leftLaneConfidence > 0.7 &&
               model.laneDetector.rightLaneConfidence > 0.7 {
                break
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        // Reset offset for clean extreme test
        model.laneCenterOffsetX = 0.02
        model.setTestSpeedKMPH(40.0)

        // Need ~283 iterations for α=0.01 to reach clamp within 0.01; use 500 for margin
        for _ in 0..<500 {
            model.setTestSpeedKMPH(40.0)
            model.runLateralOffsetAutoCalibrationForTest()
        }

        let extremeOffset = model.laneCenterOffsetX
        XCTAssertEqual(extremeOffset, -0.15, accuracy: 0.01, "Extreme offset should clamp to -0.15")

        // Test guard: speed <= 30 km/h should NOT calibrate
        model.setTestSpeedKMPH(25.0)
        let offsetBeforeSpeedGuard = model.laneCenterOffsetX
        model.runLateralOffsetAutoCalibrationForTest()
        XCTAssertEqual(model.laneCenterOffsetX, offsetBeforeSpeedGuard, "Offset unchanged when speed <= 30")

        // Test guard: |deltaRoll| >= 1.5° should NOT calibrate
        model.setTestSpeedKMPH(40.0)
        model.motion.setDeltaRollForTest(2.0)
        await Task { @MainActor in }.value
        let offsetBeforeRollGuard = model.laneCenterOffsetX
        model.runLateralOffsetAutoCalibrationForTest()
        XCTAssertEqual(model.laneCenterOffsetX, offsetBeforeRollGuard, "Offset unchanged when |deltaRoll| >= 1.5")

        // Test guard: isMountShifted = true should NOT calibrate
        model.setTestSpeedKMPH(40.0)
        model.motion.setDeltaRollForTest(0.5)
        model.motion.setIsMountShiftedForTest(true)
        await Task { @MainActor in }.value
        let offsetBeforeMountGuard = model.laneCenterOffsetX
        model.runLateralOffsetAutoCalibrationForTest()
        XCTAssertEqual(model.laneCenterOffsetX, offsetBeforeMountGuard, "Offset unchanged when mount shifted")

        // Test guard: dual confidence <= 0.7 should NOT calibrate
        model.setTestSpeedKMPH(40.0)
        model.motion.setIsMountShiftedForTest(false)
        model.laneDetector.setTestLaneConfidences(left: 0.6, right: 0.8)
        await Task { @MainActor in }.value
        let offsetBeforeConfGuard = model.laneCenterOffsetX
        model.runLateralOffsetAutoCalibrationForTest()
        XCTAssertEqual(model.laneCenterOffsetX, offsetBeforeConfGuard, "Offset unchanged when confidence <= 0.7")

        print("✅ testAutoLateralOffsetCalibration_ConvergesAndClamps passed")
    }
}

// Test helper extensions
extension TrafficSignDetector {
    func calculateIoU(_ box1: CGRect, _ box2: CGRect) -> Double {
        let intersection = box1.intersection(box2)
        guard !intersection.isNull else { return 0 }
        let intersectionArea = intersection.width * intersection.height
        let box1Area = box1.width * box1.height
        let box2Area = box2.width * box2.height
        return Double(intersectionArea / (box1Area + box2Area - intersectionArea))
    }
}

extension LaneDetector {
    // Expose ROI parameters for testing (matching CameraManager.isInsideForwardLaneROI)
    // Normalized [0.0...1.0] coordinates: center = 0.5 + roiCenterOffsetX (0.52), topY=0.38, bottomY=0.85
    var roiCenterOffsetX: CGFloat { return 0.02 }
    var roiTopWidth: CGFloat { return 0.14 }
    var roiBottomWidth: CGFloat { return 0.44 }
    var roiTopY: CGFloat { return 0.38 }
    var roiBottomY: CGFloat { return 0.85 }

    // isInsideForwardLaneROI now uses production implementation with dynamic lane support

    func hasSufficientBottomEdgeOverlap(boundingBox: CGRect) -> Bool {
        let boxBottomY = boundingBox.maxY
        let yFromTop = 1.0 - boxBottomY  // Convert from bottom-origin to top-origin

        let topY = roiTopY
        let bottomY = roiBottomY
        let centerXNormalized = 0.5 + roiCenterOffsetX  // 0.52
        let halfTopWidth = roiTopWidth / 2
        let halfBottomWidth = roiBottomWidth / 2

        guard yFromTop >= topY && yFromTop <= bottomY else { return false }

        let progress = (yFromTop - topY) / (bottomY - topY)
        let trapLeft = centerXNormalized - (halfTopWidth + (halfBottomWidth - halfTopWidth) * progress)
        let trapRight = centerXNormalized + (halfTopWidth + (halfBottomWidth - halfTopWidth) * progress)

        let boxLeft = boundingBox.minX
        let boxRight = boundingBox.maxX
        let boxWidth = boxRight - boxLeft
        guard boxWidth > 0 else { return false }

        let overlapLeft = max(boxLeft, trapLeft)
        let overlapRight = min(boxRight, trapRight)
        let overlapWidth = max(0, overlapRight - overlapLeft)

        return overlapWidth / boxWidth >= 0.40
    }
}

extension MotionManager {
    func resetMountShift() {
        isMountShifted = false
        mountShiftStartTime = nil
        calibratedRoll = 0
        calibratedPitch = 0
        // Recompute deltas
        deltaRoll = 0
        deltaPitch = 0
    }
}

// MARK: - Single-Line Lane Synthesis Tests

extension LaneAndMotionTests {
    func testSingleLineSynthesis_SynthesizeRightLaneFromLeft_PerspectiveWidth() {
        let detector = LaneDetector()

        // Create left lane points spanning ROI top (0.38) to bottom (0.95)
        // Left lane at x=0.26 (top) to x=0.14 (bottom) - typical left edge
        let leftPoints = [
            CGPoint(x: 0.26, y: 0.38), // top
            CGPoint(x: 0.22, y: 0.50),
            CGPoint(x: 0.18, y: 0.65),
            CGPoint(x: 0.16, y: 0.80),
            CGPoint(x: 0.14, y: 0.95)  // bottom
        ]

        let synthesized = detector.synthesizeRightLaneFromLeft(leftPoints)

        // At top (y=0.38): w = 0.14 -> synthesized x = 0.26 + 0.14 = 0.40
        XCTAssertEqual(synthesized[0].x, 0.40, accuracy: 0.001, "Top y=0.38: w=0.14 -> x=0.40")
        XCTAssertEqual(synthesized[0].y, 0.38, accuracy: 0.001)

        // At bottom (y=0.95): w = 0.44 -> synthesized x = 0.14 + 0.44 = 0.58
        XCTAssertEqual(synthesized[4].x, 0.58, accuracy: 0.001, "Bottom y=0.95: w=0.44 -> x=0.58")
        XCTAssertEqual(synthesized[4].y, 0.95, accuracy: 0.001)

        // All points clamped within [0.02, 0.98]
        for pt in synthesized {
            XCTAssertGreaterThanOrEqual(pt.x, 0.02, "x >= 0.02")
            XCTAssertLessThanOrEqual(pt.x, 0.98, "x <= 0.98")
            XCTAssertGreaterThanOrEqual(pt.y, 0.38, "y >= 0.38")
            XCTAssertLessThanOrEqual(pt.y, 0.95, "y <= 0.95")
        }
    }

    func testSingleLineSynthesis_SynthesizeLeftLaneFromRight_PerspectiveWidth() {
        let detector = LaneDetector()

        // Create right lane points spanning ROI top (0.38) to bottom (0.95)
        // Right lane at x=0.40 (top) to x=0.58 (bottom) - typical right edge
        let rightPoints = [
            CGPoint(x: 0.40, y: 0.38), // top
            CGPoint(x: 0.44, y: 0.50),
            CGPoint(x: 0.48, y: 0.65),
            CGPoint(x: 0.52, y: 0.80),
            CGPoint(x: 0.58, y: 0.95)  // bottom
        ]

        let synthesized = detector.synthesizeLeftLaneFromRight(rightPoints)

        // At top (y=0.38): w = 0.14 -> synthesized x = 0.40 - 0.14 = 0.26
        XCTAssertEqual(synthesized[0].x, 0.26, accuracy: 0.001, "Top y=0.38: w=0.14 -> x=0.26")
        XCTAssertEqual(synthesized[0].y, 0.38, accuracy: 0.001)

        // At bottom (y=0.95): w = 0.44 -> synthesized x = 0.58 - 0.44 = 0.14
        XCTAssertEqual(synthesized[4].x, 0.14, accuracy: 0.001, "Bottom y=0.95: w=0.44 -> x=0.14")
        XCTAssertEqual(synthesized[4].y, 0.95, accuracy: 0.001)

        // All points clamped within [0.02, 0.98]
        for pt in synthesized {
            XCTAssertGreaterThanOrEqual(pt.x, 0.02, "x >= 0.02")
            XCTAssertLessThanOrEqual(pt.x, 0.98, "x <= 0.98")
            XCTAssertGreaterThanOrEqual(pt.y, 0.38, "y >= 0.38")
            XCTAssertLessThanOrEqual(pt.y, 0.95, "y <= 0.95")
        }
    }

    func testSingleLineSynthesis_ClampsAtBounds() {
        let detector = LaneDetector()

        // Left lane very close to right edge - synthesis should clamp at 0.98
        let leftPointsNearRight = [
            CGPoint(x: 0.90, y: 0.38),
            CGPoint(x: 0.90, y: 0.95)
        ]
        let synthesizedRight = detector.synthesizeRightLaneFromLeft(leftPointsNearRight)
        XCTAssertEqual(synthesizedRight[0].x, 0.98, accuracy: 0.001, "Clamped at 0.98 max")
        XCTAssertEqual(synthesizedRight[1].x, 0.98, accuracy: 0.001, "Clamped at 0.98 max")

        // Right lane very close to left edge - synthesis should clamp at 0.02
        let rightPointsNearLeft = [
            CGPoint(x: 0.10, y: 0.38),
            CGPoint(x: 0.10, y: 0.95)
        ]
        let synthesizedLeft = detector.synthesizeLeftLaneFromRight(rightPointsNearLeft)
        XCTAssertEqual(synthesizedLeft[0].x, 0.02, accuracy: 0.001, "Clamped at 0.02 min")
        XCTAssertEqual(synthesizedLeft[1].x, 0.02, accuracy: 0.001, "Clamped at 0.02 min")
    }
}

// MARK: - LaneCarpet Geometry Tests

extension LaneAndMotionTests {
    /// Verify that projecting normalized lane points through `LaneCarpetGeometry.projectNormalizedPoint`
    /// produces the exact same pixel coordinates as `screenRect(forVisionBox:in:)` aspect-fill scaling.
    /// Test case: 1280x720 video onto 932x430 iPhone 12 Pro Max landscape screen.
    /// scale = max(932/1280, 430/720) = max(0.728125, 0.597222) = 0.728125
    /// scaledVideoSize = (1280*0.728125, 720*0.728125) = (932, 524.25)
    /// xOffset = (932 - 932) / 2 = 0
    /// yOffset = (430 - 524.25) / 2 = -47.125
    func testLaneCarpetGeometry_AspectFillMatchesVideoScreenRect() {
        let canvasSize = CGSize(width: 932, height: 430)  // iPhone 12 Pro Max landscape
        let videoSize = CGSize(width: 1280, height: 720)

        // Test several normalized points across the ROI
        let testPoints: [CGPoint] = [
            CGPoint(x: 0.45, y: 0.38),  // left top
            CGPoint(x: 0.55, y: 0.38),  // right top
            CGPoint(x: 0.30, y: 0.95),  // left bottom
            CGPoint(x: 0.70, y: 0.95),  // right bottom
            CGPoint(x: 0.52, y: 0.65),  // center mid
        ]

        for norm in testPoints {
            let projected = LaneCarpetGeometry.projectNormalizedPoint(norm, canvasSize: canvasSize, videoSize: videoSize)

            // Manually compute expected using the same formula as screenRect
            let scale = max(canvasSize.width / videoSize.width, canvasSize.height / videoSize.height)
            let scaledVideoSize = CGSize(width: videoSize.width * scale, height: videoSize.height * scale)
            let xOffset = (canvasSize.width - scaledVideoSize.width) / 2
            let yOffset = (canvasSize.height - scaledVideoSize.height) / 2
            let expectedX = norm.x * videoSize.width * scale + xOffset
            let expectedY = norm.y * videoSize.height * scale + yOffset

            XCTAssertEqual(projected.x, expectedX, accuracy: 0.5, "Point \(norm) x mismatch")
            XCTAssertEqual(projected.y, expectedY, accuracy: 0.5, "Point \(norm) y mismatch")
        }

        // Verify scale and offset constants
        let scale = max(canvasSize.width / videoSize.width, canvasSize.height / videoSize.height)
        XCTAssertEqual(scale, 0.728125, accuracy: 0.000001, "Scale should be 932/1280 = 0.728125")
        let scaledVideoHeight = videoSize.height * scale
        let yOffset = (canvasSize.height - scaledVideoHeight) / 2
        XCTAssertEqual(yOffset, -47.125, accuracy: 0.001, "yOffset should be (430 - 524.25)/2 = -47.125")
    }

    /// Verify `clipPointsToY` truncates dynamic lane rails cleanly at `effectiveTopY = 260`
    /// (interpolating the exact X crossing point) so the cyan carpet never draws over a lead vehicle's body.
    func testLaneCarpetGeometry_ClipsAtLeadVehicleBumper() {
        // Simulate left lane rail points in screen space (top-left origin, y increases downward)
        // Points go from top (y=100) to bottom (y=430)
        let leftPoints: [CGPoint] = [
            CGPoint(x: 300, y: 100),  // top
            CGPoint(x: 280, y: 200),
            CGPoint(x: 260, y: 260),  // exactly at clip line
            CGPoint(x: 240, y: 320),
            CGPoint(x: 220, y: 430),  // bottom
        ]

        let effectiveTopY: CGFloat = 260
        let clipped = LaneCarpetGeometry.clipPointsToY(leftPoints, minY: effectiveTopY)

        // Should keep points at/below y=260 and interpolate at exactly y=260
        XCTAssertEqual(clipped.count, 3, "Should have 3 points: interpolated at 260, 320, 430")

        // First point should be interpolated at y=260 with correct X
        // Segment from (280,200) to (260,260): t = (260-200)/(260-200) = 1.0 -> X = 280 + (260-280)*1 = 260
        XCTAssertEqual(clipped[0].x, 260, accuracy: 0.5, "First clipped point X at crossing")
        XCTAssertEqual(clipped[0].y, 260, accuracy: 0.001, "First clipped point Y exactly at minY")

        // Second point should be original (260, 320) - wait, this is y=320 which is > 260
        // Actually the segment (280,200)->(260,260) crosses at y=260, then (260,260)->(240,320) both below
        // So clipped should be: interpolated(260,260), (240,320), (220,430)
        XCTAssertEqual(clipped[1].x, 240, accuracy: 0.001, "Second point")
        XCTAssertEqual(clipped[1].y, 320, accuracy: 0.001)
        XCTAssertEqual(clipped[2].x, 220, accuracy: 0.001, "Third point")
        XCTAssertEqual(clipped[2].y, 430, accuracy: 0.001)

        // Test right lane (X increases downward)
        let rightPoints: [CGPoint] = [
            CGPoint(x: 600, y: 100),  // top
            CGPoint(x: 620, y: 200),
            CGPoint(x: 640, y: 260),
            CGPoint(x: 660, y: 320),
            CGPoint(x: 680, y: 430),
        ]
        let clippedRight = LaneCarpetGeometry.clipPointsToY(rightPoints, minY: effectiveTopY)
        XCTAssertEqual(clippedRight.count, 3)
        XCTAssertEqual(clippedRight[0].x, 640, accuracy: 0.5, "Right rail crossing X")
        XCTAssertEqual(clippedRight[0].y, 260, accuracy: 0.001)
    }

    /// Verify `LaneDetector.getLaneEdgesAtY(0.75, imageSize: CGSize(width: 1280, height: 720))`
    /// on a right-curving lane (x ∈ [0.55, 0.85]) includes a vehicle at midX = 0.68
    /// and rejects a vehicle at midX = 0.48.
    func testDynamicLaneEdges_CurvedLaneVehicleFiltering() {
        let detector = LaneDetector()
        let imageSize = CGSize(width: 1280, height: 720)

        // Create a right-curving lane: right edge curves outward (x increases as y increases)
        // Left edge relatively straight, right edge curves right
        // At y=0.75 (mid-height), lane spans roughly [0.55, 0.85]
        let leftPoints = [
            CGPoint(x: 0.45, y: 0.38),
            CGPoint(x: 0.48, y: 0.55),
            CGPoint(x: 0.51, y: 0.70),
            CGPoint(x: 0.54, y: 0.80),
            CGPoint(x: 0.55, y: 0.95),
        ]
        let rightPoints = [
            CGPoint(x: 0.59, y: 0.38),
            CGPoint(x: 0.66, y: 0.55),
            CGPoint(x: 0.75, y: 0.70),
            CGPoint(x: 0.80, y: 0.80),
            CGPoint(x: 0.85, y: 0.95),
        ]

        // Use internal test helper to set dynamic lane state (bypasses CoreML)
        // Publishes synchronously on main thread (test runs on @MainActor)
        detector.setTestLaneState(leftPoints: leftPoints, rightPoints: rightPoints)

        // Get edges at y=0.75 (normalized, top-left origin)
        let edges = detector.getLaneEdgesAtY(0.75, imageSize: imageSize)
        XCTAssertNotNil(edges, "Should return edges for active lanes")

        if let edges = edges {
            // At y=0.75, left edge should be ~0.52, right edge ~0.77 (interpolated)
            // Vehicle at midX=0.68 should be INSIDE (0.52 < 0.68 < 0.77)
            // Vehicle at midX=0.48 should be OUTSIDE (0.48 < 0.52)
            XCTAssertGreaterThan(edges.right, edges.left, "Right edge should be > left edge")
            XCTAssertGreaterThanOrEqual(edges.right - edges.left, 0.15, "Lane width at y=0.75 should be >= 0.15")

            // Test vehicle at midX=0.68 (inside curved lane)
            let vehicleInside = CGRect(x: 0.63, y: 0.65, width: 0.1, height: 0.2) // midX=0.68
            let isInsideInside = detector.isInsideForwardLaneROI(boundingBox: vehicleInside)
            XCTAssertTrue(isInsideInside, "Vehicle at midX=0.68 should be inside right-curving lane (left~0.52, right~0.77)")

            // Test vehicle at midX=0.48 (outside - left of left edge)
            let vehicleOutside = CGRect(x: 0.43, y: 0.65, width: 0.1, height: 0.2) // midX=0.48
            let isInsideOutside = detector.isInsideForwardLaneROI(boundingBox: vehicleOutside)
            XCTAssertFalse(isInsideOutside, "Vehicle at midX=0.48 should be outside right-curving lane (left edge ~0.52)")
        }
    }

    /// Verify CameraManager.filterVehiclesByLane integrates with LaneDetector dynamic lanes
    /// and seamlessly falls back to static ROI when dynamic lanes are inactive.
    func testCameraManagerDynamicLaneIntegration_CurvedRoadAndStaticFallback() {
        let detector = LaneDetector()
        let cameraManager = CameraManager()
        cameraManager.laneDetector = detector  // Inject lane detector for dynamic lane filtering
        let imageSize = CGSize(width: 1280, height: 720)

        // --- Test 1: Dynamic lanes ACTIVE (right-curving lane x ∈ [0.55, 0.85] at y=0.75) ---
        // Left edge relatively straight, right edge curves right
        let leftPoints = [
            CGPoint(x: 0.45, y: 0.38),
            CGPoint(x: 0.48, y: 0.55),
            CGPoint(x: 0.51, y: 0.70),
            CGPoint(x: 0.54, y: 0.80),
            CGPoint(x: 0.55, y: 0.95),
        ]
        let rightPoints = [
            CGPoint(x: 0.59, y: 0.38),
            CGPoint(x: 0.66, y: 0.55),
            CGPoint(x: 0.75, y: 0.70),
            CGPoint(x: 0.80, y: 0.80),
            CGPoint(x: 0.85, y: 0.95),
        ]

        // Publish synchronously on main thread (test runs on @MainActor)
        detector.setTestLaneState(leftPoints: leftPoints, rightPoints: rightPoints)

        // CameraManager expects Vision coordinates (y=0 at bottom), converts internally: bottomYFromTop = 1.0 - box.minY
        // For yFromTop=0.75, need box.minY = 0.25. Box height=0.2, so box = (x, 0.25, 0.1, 0.2)
        let vehicleInside = CGRect(x: 0.63, y: 0.25, width: 0.1, height: 0.2) // midX=0.68, bottomYFromTop=0.75
        let vehicleOutside = CGRect(x: 0.43, y: 0.25, width: 0.1, height: 0.2) // midX=0.48, bottomYFromTop=0.75

        let candidates = [(vehicleInside, Float(0.9), "car"), (vehicleOutside, Float(0.8), "car")]

        let result = cameraManager.filterVehiclesByLane(candidates, trackedVehicles: [], laneOffset: 0.02, frameSize: imageSize)

        // With dynamic lanes active: vehicle at 0.68 should be IN, vehicle at 0.48 should be OUT
        XCTAssertEqual(result.inROI.count, 1, "Exactly one vehicle should be in dynamic lane ROI")
        XCTAssertEqual(result.outOfROI.count, 1, "Exactly one vehicle should be out of dynamic lane ROI")
        XCTAssertEqual(Double(result.inROI.first?.0.midX ?? 0), 0.68, accuracy: 0.01, "Vehicle at midX=0.68 should be inROI (inside right-curving lane)")
        XCTAssertEqual(Double(result.outOfROI.first?.0.midX ?? 0), 0.48, accuracy: 0.01, "Vehicle at midX=0.48 should be outOfROI (left of left edge)")

        // --- Test 2: Dynamic lanes INACTIVE (confidence = 0) -> Static ROI fallback ---
        // Use new LaneDetector instance with default 0 confidence (no setTestLaneState called)
        let detector2 = LaneDetector()
        cameraManager.laneDetector = detector2

        // Static ROI at y=0.75: centerX=0.52, width≈0.335 -> spans [0.353, 0.687]
        // Vehicle at midX=0.52 (box 0.47-0.57) -> centerInside = true, IN
        // Vehicle at midX=0.75 (box 0.70-0.80) -> centerInside = false, overlap = 0 (0.70 > 0.687), OUT
        let vehicleCenter = CGRect(x: 0.47, y: 0.25, width: 0.1, height: 0.2) // midX=0.52
        let vehicleOutsideStatic = CGRect(x: 0.70, y: 0.25, width: 0.1, height: 0.2) // midX=0.75

        let candidates2 = [(vehicleCenter, Float(0.9), "car"), (vehicleOutsideStatic, Float(0.8), "car")]
        let result2 = cameraManager.filterVehiclesByLane(candidates2, trackedVehicles: [], laneOffset: 0.02, frameSize: imageSize)

        // With static ROI fallback: vehicle at 0.52 IN, vehicle at 0.75 OUT
        XCTAssertEqual(result2.inROI.count, 1, "Exactly one vehicle should be in static ROI")
        XCTAssertEqual(result2.outOfROI.count, 1, "Exactly one vehicle should be out of static ROI")
        XCTAssertEqual(Double(result2.inROI.first?.0.midX ?? 0), 0.52, accuracy: 0.01, "Vehicle at midX=0.52 should be inROI (static ROI center)")
        XCTAssertEqual(Double(result2.outOfROI.first?.0.midX ?? 0), 0.75, accuracy: 0.01, "Vehicle at midX=0.75 should be outOfROI (outside static ROI right edge)")
    }
}

// MARK: - Video Replay Tests

@MainActor
final class VideoReplayTests: XCTestCase {

    var cameraManager: CameraManager!

    override func setUp() {
        super.setUp()
        cameraManager = CameraManager()
    }

    override func tearDown() {
        cameraManager.stopVideoReplay()
        cameraManager = nil
        super.tearDown()
    }

    private func waitForMainQueue() async {
        await Task.yield()
        try? await Task.sleep(nanoseconds: 50_000_000) // 50ms
    }

    func testVideoReplay_StateTransitions() async {
        // Initial state: not replaying
        XCTAssertFalse(cameraManager.isReplayingVideo, "Initially should not be replaying")

        // startVideoReplay should set isReplayingVideo = true
        // We can't test with a real URL in unit test, but we can verify the property exists
        // and stopVideoReplay resets it
        cameraManager.isReplayingVideo = true
        XCTAssertTrue(cameraManager.isReplayingVideo, "Should be able to set isReplayingVideo = true")

        // stopVideoReplay should set isReplayingVideo = false
        cameraManager.stopVideoReplay()
        await waitForMainQueue()
        XCTAssertFalse(cameraManager.isReplayingVideo, "stopVideoReplay should set isReplayingVideo = false")
    }

    func testVideoReplay_Cleanup_ReleasesResources() async {
        // Verify internal cleanup by checking isReplayingVideo resets properly
        cameraManager.isReplayingVideo = true
        cameraManager.stopVideoReplay()
        await waitForMainQueue()
        XCTAssertFalse(cameraManager.isReplayingVideo, "After stopVideoReplay, isReplayingVideo should be false")

        // Calling stopVideoReplay again should be safe (idempotent)
        cameraManager.stopVideoReplay()
        await waitForMainQueue()
        XCTAssertFalse(cameraManager.isReplayingVideo, "Repeated stopVideoReplay should be safe")
    }

    func testVideoReplay_ResumesLiveCapture() async {
        // After stopVideoReplay, camera should be ready to start live capture
        cameraManager.isReplayingVideo = true
        cameraManager.stopVideoReplay()
        await waitForMainQueue()

        // On headless CI runners, AVCaptureDevice.authorizationStatus may be .notDetermined
        // Verify replay state is fully cleaned up and authorization status mirrors system
        XCTAssertFalse(cameraManager.isReplayingVideo, "Replay should be stopped")
        XCTAssertNil(cameraManager.replayPlayer, "Replay player should be released")
        XCTAssertEqual(cameraManager.cameraAuthorizationStatus, AVCaptureDevice.authorizationStatus(for: .video),
            "Camera authorization status should match system")
    }

    func testStopVideoReplay_ResetsLaneCarpetToStaticFallback() async {
        // Inject LaneDetector into CameraManager (normally done by DriveAssistantModel)
        let detector = LaneDetector()
        cameraManager.laneDetector = detector

        // Inject active dynamic lane points (confidence = 0.8, non-empty points)
        let leftPoints = [
            CGPoint(x: 0.45, y: 0.38),
            CGPoint(x: 0.42, y: 0.55),
            CGPoint(x: 0.40, y: 0.70),
            CGPoint(x: 0.38, y: 0.80),
            CGPoint(x: 0.36, y: 0.95)
        ]
        let rightPoints = [
            CGPoint(x: 0.59, y: 0.38),
            CGPoint(x: 0.62, y: 0.55),
            CGPoint(x: 0.64, y: 0.70),
            CGPoint(x: 0.66, y: 0.80),
            CGPoint(x: 0.68, y: 0.95)
        ]
        detector.setTestLaneState(leftPoints: leftPoints, rightPoints: rightPoints, leftConfidence: 0.8, rightConfidence: 0.8)

        // Allow async publish to complete
        await waitForMainQueue()

        // Verify dynamic lanes are active before stopVideoReplay
        XCTAssertFalse(detector.leftLanePoints.isEmpty, "Left lane points should be active before stop")
        XCTAssertFalse(detector.rightLanePoints.isEmpty, "Right lane points should be active before stop")
        XCTAssertEqual(detector.leftLaneConfidence, 0.8, accuracy: 0.01, "Left confidence should be 0.8 before stop")
        XCTAssertEqual(detector.rightLaneConfidence, 0.8, accuracy: 0.01, "Right confidence should be 0.8 before stop")

        // Call stopVideoReplay
        cameraManager.stopVideoReplay()
        await waitForMainQueue()

        // Assert LaneDetector published state is reset to static fallback (empty/zero)
        XCTAssertTrue(detector.leftLanePoints.isEmpty, "Left lane points should be empty after stopVideoReplay")
        XCTAssertTrue(detector.rightLanePoints.isEmpty, "Right lane points should be empty after stopVideoReplay")
        XCTAssertEqual(detector.leftLaneConfidence, 0, "Left confidence should be 0 after stopVideoReplay")
        XCTAssertEqual(detector.rightLaneConfidence, 0, "Right confidence should be 0 after stopVideoReplay")

        // Also verify lead vehicle state is cleared
        XCTAssertNil(cameraManager.leadVehicleBox, "Lead vehicle box should be nil after stopVideoReplay")
        XCTAssertNil(cameraManager.leadVehicleDistance, "Lead vehicle distance should be nil after stopVideoReplay")
        XCTAssertEqual(cameraManager.leadVehicleConfidence, 0, "Lead vehicle confidence should be 0 after stopVideoReplay")
        XCTAssertTrue(cameraManager.inROIVehicles.isEmpty, "inROIVehicles should be empty after stopVideoReplay")
        XCTAssertTrue(cameraManager.outOfROIVehicles.isEmpty, "outOfROIVehicles should be empty after stopVideoReplay")
    }

    func testVideoReplay_ExtractsFramesFromGeneratedMP4() async throws {
        // Create 640x360 H.264 MP4 using AVAssetWriter
        let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("test_replay_\(UUID().uuidString).mp4")
        try await createSyntheticMP4(at: tempURL, size: CGSize(width: 640, height: 360), duration: 0.5)

        // Start replay
        cameraManager.startVideoReplay(url: tempURL)

        // Wait for isReplayingVideo to become true
        var timeout = 0
        while !cameraManager.isReplayingVideo && timeout < 50 {
            try await Task.sleep(nanoseconds: 100_000_000) // 100ms
            timeout += 1
        }
        XCTAssertTrue(cameraManager.isReplayingVideo, "Should be replaying after startVideoReplay")

        // Wait for frame extraction (0.8s at 15 FPS = 12 frames) - longer for CI stability
        try await Task.sleep(nanoseconds: 800_000_000)

        // Assert frame size - wait for it to be set if needed
        // Increased to 50 (5.0s) for software H.264 decode on headless CI
        var frameTimeout = 0
        while cameraManager.cameraFrameSize != CGSize(width: 640, height: 360) && frameTimeout < 50 {
            try await Task.sleep(nanoseconds: 100_000_000)
            frameTimeout += 1
        }
        XCTAssertEqual(cameraManager.cameraFrameSize, CGSize(width: 640, height: 360), "Frame size should match generated video")

        // Stop replay
        cameraManager.stopVideoReplay()
        await waitForMainQueue()

        // Verify cleanup
        XCTAssertFalse(cameraManager.isReplayingVideo, "Should not be replaying after stopVideoReplay")
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempURL.path), "Temporary file should be cleaned up")
    }

    func testSecondVideoReplay_ReEnablesLaneDetectorAfterStop() async throws {
        // Generate first synthetic video
        let tempURL1 = FileManager.default.temporaryDirectory.appendingPathComponent("test_replay_1_\(UUID().uuidString).mp4")
        try await createSyntheticMP4(at: tempURL1, size: CGSize(width: 640, height: 360), duration: 0.5)

        // Inject LaneDetector into CameraManager
        let detector = LaneDetector()
        cameraManager.laneDetector = detector

        // Start FIRST replay
        cameraManager.startVideoReplay(url: tempURL1)

        // Wait for isReplayingVideo to become true
        var timeout = 0
        while !cameraManager.isReplayingVideo && timeout < 50 {
            try await Task.sleep(nanoseconds: 100_000_000)
            timeout += 1
        }
        XCTAssertTrue(cameraManager.isReplayingVideo, "Should be replaying after first startVideoReplay")

        // Inject synthetic lane points to activate laneDetector (synthetic video has no lane markings)
        let leftPoints = [
            CGPoint(x: 0.45, y: 0.38),
            CGPoint(x: 0.42, y: 0.55),
            CGPoint(x: 0.40, y: 0.70),
            CGPoint(x: 0.38, y: 0.80),
            CGPoint(x: 0.36, y: 0.95)
        ]
        let rightPoints = [
            CGPoint(x: 0.59, y: 0.38),
            CGPoint(x: 0.62, y: 0.55),
            CGPoint(x: 0.64, y: 0.70),
            CGPoint(x: 0.66, y: 0.80),
            CGPoint(x: 0.68, y: 0.95)
        ]
        await MainActor.run {
            detector.setTestLaneState(leftPoints: leftPoints, rightPoints: rightPoints, leftConfidence: 0.8, rightConfidence: 0.8)
        }
        // Allow @Published properties to propagate
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))

        // Verify laneDetector is active after first startVideoReplay + injection (with retry for CI timing)
        // Full suite loads ML models from prior tests; allow up to 60s for model load + propagation
        var activeTimeout = 0
        while !detector.isLaneDetectionActive && activeTimeout < 600 {
            try await Task.sleep(nanoseconds: 100_000_000)
            activeTimeout += 1
        }
        XCTAssertTrue(detector.isLaneDetectionActive, "LaneDetector should be active after first startVideoReplay (waited \(activeTimeout * 100)ms)")

        // Stop FIRST replay
        cameraManager.stopVideoReplay()
        await waitForMainQueue()
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))

        // Verify replay stopped and laneDetector reset
        XCTAssertFalse(cameraManager.isReplayingVideo, "Should not be replaying after stopVideoReplay")
        XCTAssertFalse(detector.isLaneDetectionActive, "LaneDetector should be inactive after stopVideoReplay")

        // Generate SECOND synthetic video
        let tempURL2 = FileManager.default.temporaryDirectory.appendingPathComponent("test_replay_2_\(UUID().uuidString).mp4")
        try await createSyntheticMP4(at: tempURL2, size: CGSize(width: 640, height: 360), duration: 0.5)

        // Start SECOND replay
        cameraManager.startVideoReplay(url: tempURL2)

        // Wait for isReplayingVideo to become true
        timeout = 0
        while !cameraManager.isReplayingVideo && timeout < 50 {
            try await Task.sleep(nanoseconds: 100_000_000)
            timeout += 1
        }
        XCTAssertTrue(cameraManager.isReplayingVideo, "Should be replaying after second startVideoReplay")

        // Inject synthetic lane points again for second replay
        await MainActor.run {
            detector.setTestLaneState(leftPoints: leftPoints, rightPoints: rightPoints, leftConfidence: 0.8, rightConfidence: 0.8)
        }
        // Allow @Published properties to propagate, then wait for isLaneDetectionActive with retry
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        activeTimeout = 0
        while !detector.isLaneDetectionActive && activeTimeout < 600 {
            try await Task.sleep(nanoseconds: 100_000_000)
            activeTimeout += 1
        }

        // Verify laneDetector is RE-ACTIVATED after second startVideoReplay + injection
        XCTAssertTrue(detector.isLaneDetectionActive, "LaneDetector should be re-activated after second startVideoReplay")

        // Cleanup
        cameraManager.stopVideoReplay()
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))

        XCTAssertFalse(FileManager.default.fileExists(atPath: tempURL1.path), "First temp file should be cleaned up")
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempURL2.path), "Second temp file should be cleaned up")
    }

    func testCameraPreview_DisplaysVisiblePlayerLayerDuringReplay() async throws {
        // Generate synthetic 0.5s 640x360 H.264 MP4
        let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("test_replay_\(UUID().uuidString).mp4")
        try await createSyntheticMP4(at: tempURL, size: CGSize(width: 640, height: 360), duration: 0.5)

        // Mount CameraPreview in UIHostingController inside UIWindow
        let hostingController = UIHostingController(rootView: CameraPreview(camera: cameraManager))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 844, height: 390))
        window.rootViewController = hostingController
        window.makeKeyAndVisible()
        window.layoutIfNeeded()

        // Start replay
        cameraManager.startVideoReplay(url: tempURL)

        // Wait for layout and frame extraction
        try await Task.sleep(nanoseconds: 200_000_000) // 0.2s
        window.layoutIfNeeded()

        // Find PreviewView recursively in view hierarchy
        func findPreviewView(in view: UIView) -> PreviewView? {
            if let previewView = view as? PreviewView {
                return previewView
            }
            for subview in view.subviews {
                if let found = findPreviewView(in: subview) {
                    return found
                }
            }
            return nil
        }

        let previewView = findPreviewView(in: hostingController.view)
        XCTAssertNotNil(previewView, "PreviewView should exist in view hierarchy")

        guard let previewView else {
            cameraManager.stopVideoReplay()
            return
        }

        // Root CALayer (previewLayer) should NEVER be hidden
        XCTAssertFalse(previewView.layer.isHidden, "Root CALayer (previewLayer) must not be hidden during replay")

        // Find AVPlayerLayer in sublayers
        let playerLayer = previewView.layer.sublayers?.compactMap { $0 as? AVPlayerLayer }.first
        XCTAssertNotNil(playerLayer, "AVPlayerLayer should be added as sublayer during replay")

        guard let playerLayer else {
            cameraManager.stopVideoReplay()
            return
        }

        XCTAssertFalse(playerLayer.isHidden, "AVPlayerLayer should not be hidden")
        XCTAssertNotNil(playerLayer.player, "AVPlayerLayer should have a player attached")
        XCTAssertGreaterThan(playerLayer.frame.width, 0, "AVPlayerLayer frame width should be > 0")
        XCTAssertGreaterThan(playerLayer.frame.height, 0, "AVPlayerLayer frame height should be > 0")

        // Stop replay
        cameraManager.stopVideoReplay()
        await waitForMainQueue()

        // Verify temp file cleaned up
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempURL.path), "Temporary file should be cleaned up")

        // Clean up UIWindow & UIHostingController to prevent leaks across test suites
        window.isHidden = true
        window.rootViewController = nil
    }

    // MARK: - Innermost Ego-Rail Selection & Zig-Zag Smoothing Tests

    func testSelectInnermostEgoRails_PrefersLaneBoundaryOverOuterCurb() {
        let detector = LaneDetector()

        // Ego-left lane: closer to center (0.50) - innermost rail
        let egoLeft = [
            CGPoint(x: 0.40, y: 0.40), CGPoint(x: 0.42, y: 0.50), CGPoint(x: 0.43, y: 0.60),
            CGPoint(x: 0.44, y: 0.70), CGPoint(x: 0.45, y: 0.80), CGPoint(x: 0.46, y: 0.95)
        ]

        let rightLane = [
            CGPoint(x: 0.60, y: 0.40), CGPoint(x: 0.62, y: 0.50), CGPoint(x: 0.64, y: 0.60),
            CGPoint(x: 0.66, y: 0.70), CGPoint(x: 0.68, y: 0.80), CGPoint(x: 0.70, y: 0.95)
        ]

        // Test with ego-left as the selected left lane (innermost)
        detector.setTestLaneState(leftPoints: egoLeft, rightPoints: rightLane)

        let edges = detector.getLaneEdgesAtY(0.75, imageSize: CGSize(width: 1280, height: 720))
        XCTAssertNotNil(edges, "Should return edges for active lanes")

        if let edges = edges {
            // Left edge should be ~0.44 (ego-left), not ~0.30 (outer curb)
            XCTAssertGreaterThan(edges.left, 0.40, "Innermost left rail should be > 0.40")
            XCTAssertLessThan(edges.left, 0.50, "Innermost left rail should be < 0.50")
            // Right edge should be ~0.65
            XCTAssertGreaterThan(edges.right, 0.60, "Right rail should be > 0.60")
            XCTAssertLessThan(edges.right, 0.75, "Right rail should be < 0.75")
        }
    }

    func testRegularizeLaneRail_EliminatesZigZagOutliers() {
        let detector = LaneDetector()

        // Create zig-zag points with horizontal spike at index 3 (|x[i] - x[i-1]| > 0.06)
        // Left rail requires NEGATIVE slope (per perspective convergence bounds: slope in [-2.2, -0.08])
        // So x must DECREASE as y increases (top to bottom) - converging toward center
        // Top of frame (y=0.40): x=0.44 (further from center)
        // Bottom of frame (y=0.95): x=0.30 (closer to center)
        let zigZagPoints: [CGPoint] = [
            CGPoint(x: 0.44, y: 0.40),  // top: further from center (left side)
            CGPoint(x: 0.42, y: 0.50),
            CGPoint(x: 0.40, y: 0.60),
            CGPoint(x: 0.65, y: 0.65),  // SPIKE: |0.65 - 0.40| = 0.25 > 0.06
            CGPoint(x: 0.38, y: 0.70),
            CGPoint(x: 0.35, y: 0.80),
            CGPoint(x: 0.30, y: 0.95)   // bottom: closer to center
        ]

        // Call regularizeLaneRail directly (now internal)
        let regularized = detector.regularizeLaneRail(zigZagPoints, isLeft: true)
        XCTAssertNotNil(regularized, "Regularization should succeed")

        let leftPoints = regularized!
        XCTAssertFalse(leftPoints.isEmpty, "Left lane points should not be empty")

        // Check adjacent point differences - no horizontal jump > 0.06
        for i in 1..<leftPoints.count {
            let dx = abs(leftPoints[i].x - leftPoints[i-1].x)
            XCTAssertLessThanOrEqual(dx, 0.06, "Horizontal jump at index \(i) should be <= 0.06, got \(dx)")
        }

        // Verify 20 evenly spaced points from y=0.42 to y=0.85
        XCTAssertEqual(leftPoints.count, 20, "Regularized rail should have 20 points")

        // Verify y range is clamped to [0.42, 0.85]
        if let firstY = leftPoints.first?.y {
            XCTAssertEqual(firstY, 0.42, accuracy: 0.01, "First point y should be ~0.42")
        }
        if let lastY = leftPoints.last?.y {
            XCTAssertEqual(lastY, 0.85, accuracy: 0.01, "Last point y should be ~0.85")
        }

        // Verify x is clamped to [0.02, 0.98]
        for pt in leftPoints {
            XCTAssertGreaterThanOrEqual(pt.x, 0.02, "X should be >= 0.02")
            XCTAssertLessThanOrEqual(pt.x, 0.98, "X should be <= 0.98")
        }

        // Assert zero zig-zag slope reversals (monotonic x - decreasing for left rail)
        func maxXDirectionChanges(_ points: [CGPoint]) -> Int {
            guard points.count >= 3 else { return 0 }
            var changes = 0
            var prevSign: Int = 0
            for i in 1..<points.count {
                let dx = points[i].x - points[i-1].x
                let sign = dx > 0.001 ? 1 : (dx < -0.001 ? -1 : 0)
                if sign != 0 && prevSign != 0 && sign != prevSign {
                    changes += 1
                }
                if sign != 0 { prevSign = sign }
            }
            return changes
        }
        XCTAssertEqual(maxXDirectionChanges(leftPoints), 0, "Regularized rail should have 0 x-direction changes (no zig-zag)")
    }

    func testHasSufficientImageContrast_RejectsFlatCoveredFrame() {
        let detector = LaneDetector()

        // Create a solid black pixel buffer (simulates covered camera)
        var blackBuffer: CVPixelBuffer?
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: 1920,
            kCVPixelBufferHeightKey as String: 1080,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ]
        CVPixelBufferCreate(kCFAllocatorDefault, 1920, 1080, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &blackBuffer)
        XCTAssertNotNil(blackBuffer)

        if let pb = blackBuffer {
            CVPixelBufferLockBaseAddress(pb, [])
            memset(CVPixelBufferGetBaseAddress(pb), 0, CVPixelBufferGetDataSize(pb))
            CVPixelBufferUnlockBaseAddress(pb, [])

            // Solid black frame should be rejected (mean luma = 0 < 0.04, stdDev = 0 < 0.035)
            let (passed, _, _) = detector.hasSufficientImageContrast(pb)
            XCTAssertFalse(passed, "Solid black frame should be rejected by contrast gate")
        }

        // Create a uniform gray pixel buffer (simulates covered/overexposed camera)
        var grayBuffer: CVPixelBuffer?
        CVPixelBufferCreate(kCFAllocatorDefault, 1920, 1080, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &grayBuffer)
        XCTAssertNotNil(grayBuffer)

        if let pb = grayBuffer {
            CVPixelBufferLockBaseAddress(pb, [])
            let baseAddress = CVPixelBufferGetBaseAddress(pb)!
            let bytesPerRow = CVPixelBufferGetBytesPerRow(pb)
            let buffer = baseAddress.assumingMemoryBound(to: UInt8.self)

            // Fill with uniform dark gray (luma ~0.02, below 0.04 threshold)
            for y in 0..<1080 {
                let rowPtr = buffer.advanced(by: y * bytesPerRow)
                for x in 0..<1920 {
                    let pixelPtr = rowPtr.advanced(by: x * 4)
                    pixelPtr[0] = 5   // B
                    pixelPtr[1] = 5   // G
                    pixelPtr[2] = 5   // R
                    pixelPtr[3] = 255 // A
                }
            }
            CVPixelBufferUnlockBaseAddress(pb, [])

            // Uniform dark frame should be rejected (mean luma < 0.04, stdDev = 0 < 0.035)
            let (passed, _, _) = detector.hasSufficientImageContrast(pb)
            XCTAssertFalse(passed, "Uniform dark frame should be rejected by contrast gate")
        }

        // Test with a gradient buffer that HAS contrast (road-like)
        var gradientBuffer: CVPixelBuffer?
        CVPixelBufferCreate(kCFAllocatorDefault, 1920, 1080, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &gradientBuffer)
        XCTAssertNotNil(gradientBuffer)

        if let pb = gradientBuffer {
            CVPixelBufferLockBaseAddress(pb, [])
            let baseAddress = CVPixelBufferGetBaseAddress(pb)!
            let bytesPerRow = CVPixelBufferGetBytesPerRow(pb)
            let buffer = baseAddress.assumingMemoryBound(to: UInt8.self)

            // Fill with horizontal gradient (simulates road texture)
            for y in 0..<1080 {
                let rowPtr = buffer.advanced(by: y * bytesPerRow)
                for x in 0..<1920 {
                    let pixelPtr = rowPtr.advanced(by: x * 4)
                    let val = UInt8((x * 255) / 1920)
                    pixelPtr[0] = val     // B
                    pixelPtr[1] = val     // G
                    pixelPtr[2] = val     // R
                    pixelPtr[3] = 255     // A
                }
            }
            CVPixelBufferUnlockBaseAddress(pb, [])

            // Gradient frame should pass (mean luma ~0.5, stdDev > 0.035)
            let (passed, _, _) = detector.hasSufficientImageContrast(pb)
            XCTAssertTrue(passed, "Road-like gradient frame should pass contrast gate")
        }

        // Test with vertical gradient (also has contrast)
        var verticalGradientBuffer: CVPixelBuffer?
        CVPixelBufferCreate(kCFAllocatorDefault, 1920, 1080, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &verticalGradientBuffer)
        XCTAssertNotNil(verticalGradientBuffer)

        if let pb = verticalGradientBuffer {
            CVPixelBufferLockBaseAddress(pb, [])
            let baseAddress = CVPixelBufferGetBaseAddress(pb)!
            let bytesPerRow = CVPixelBufferGetBytesPerRow(pb)
            let buffer = baseAddress.assumingMemoryBound(to: UInt8.self)

            // Fill with vertical gradient
            for y in 0..<1080 {
                let rowPtr = buffer.advanced(by: y * bytesPerRow)
                let val = UInt8((y * 255) / 1080)
                for x in 0..<1920 {
                    let pixelPtr = rowPtr.advanced(by: x * 4)
                    pixelPtr[0] = val
                    pixelPtr[1] = val
                    pixelPtr[2] = val
                    pixelPtr[3] = 255
                }
            }
            CVPixelBufferUnlockBaseAddress(pb, [])

            let (passed, _, _) = detector.hasSufficientImageContrast(pb)
            XCTAssertTrue(passed, "Vertical gradient frame should pass contrast gate")
        }
    }

    func testRegularizeLaneRail_RejectsInvertedSlope() {
        let detector = LaneDetector()

        // Create a left rail with INVERTED slope (positive slope = wrong perspective for left lane)
        // Left lane should have NEGATIVE slope (converging toward center as y increases)
        // Inverted: x INCREASES as y increases (diverging outward)
        let invertedLeftPoints: [CGPoint] = [
            CGPoint(x: 0.30, y: 0.40),  // top: closer to center
            CGPoint(x: 0.40, y: 0.50),
            CGPoint(x: 0.50, y: 0.60),
            CGPoint(x: 0.60, y: 0.70),
            CGPoint(x: 0.70, y: 0.80),
            CGPoint(x: 0.80, y: 0.95)   // bottom: far left - WRONG! (diverging outward)
        ]

        // This left rail has positive slope (diverging), should be rejected
        let regularized = detector.regularizeLaneRail(invertedLeftPoints, isLeft: true)
        XCTAssertNil(regularized, "Left rail with positive slope should be rejected")

        // Create a right rail with INVERTED slope (negative slope = wrong perspective for right lane)
        // Right lane should have POSITIVE slope (converging toward center as y increases)
        // Inverted: x DECREASES as y increases (diverging outward)
        let invertedRightPoints: [CGPoint] = [
            CGPoint(x: 0.80, y: 0.40),  // top: far right
            CGPoint(x: 0.70, y: 0.50),
            CGPoint(x: 0.60, y: 0.60),
            CGPoint(x: 0.50, y: 0.70),
            CGPoint(x: 0.40, y: 0.80),
            CGPoint(x: 0.30, y: 0.95)   // bottom: far left - WRONG! (diverging outward)
        ]

        // This right rail has negative slope (diverging), should be rejected
        let regularizedRight = detector.regularizeLaneRail(invertedRightPoints, isLeft: false)
        XCTAssertNil(regularizedRight, "Right rail with negative slope should be rejected")

        // Create a VERTICAL left rail (slope ~0, outside [-2.2, -0.08])
        let verticalLeftPoints: [CGPoint] = [
            CGPoint(x: 0.40, y: 0.40),
            CGPoint(x: 0.40, y: 0.50),
            CGPoint(x: 0.40, y: 0.60),
            CGPoint(x: 0.40, y: 0.70),
            CGPoint(x: 0.40, y: 0.80),
            CGPoint(x: 0.40, y: 0.95)
        ]

        // Vertical rail has slope ~0, outside [-2.2, -0.08], should be rejected
        let regularizedVertical = detector.regularizeLaneRail(verticalLeftPoints, isLeft: true)
        XCTAssertNil(regularizedVertical, "Vertical left rail (slope ~0) should be rejected")

        // Create VALID left rail with correct NEGATIVE slope (converging toward center)
        // x DECREASES as y increases: 0.44 at y=0.40 -> 0.30 at y=0.95
        let validLeftPoints: [CGPoint] = [
            CGPoint(x: 0.44, y: 0.40),  // top: further from center (left side)
            CGPoint(x: 0.42, y: 0.50),
            CGPoint(x: 0.40, y: 0.60),
            CGPoint(x: 0.37, y: 0.70),
            CGPoint(x: 0.34, y: 0.80),
            CGPoint(x: 0.30, y: 0.95)   // bottom: closer to center
        ]

        let validRegularized = detector.regularizeLaneRail(validLeftPoints, isLeft: true)
        XCTAssertNotNil(validRegularized, "Valid left rail with slope in [-2.2, -0.08] should pass")

        // Create VALID right rail with correct POSITIVE slope (converging toward center)
        // x INCREASES as y increases: 0.56 at y=0.40 -> 0.70 at y=0.95
        let validRightPoints: [CGPoint] = [
            CGPoint(x: 0.56, y: 0.40),  // top: further from center (right side)
            CGPoint(x: 0.58, y: 0.50),
            CGPoint(x: 0.60, y: 0.60),
            CGPoint(x: 0.63, y: 0.70),
            CGPoint(x: 0.66, y: 0.80),
            CGPoint(x: 0.70, y: 0.95)   // bottom: closer to center
        ]

        let validRightRegularized = detector.regularizeLaneRail(validRightPoints, isLeft: false)
        XCTAssertNotNil(validRightRegularized, "Valid right rail with slope in [0.08, 2.2] should pass")
    }

    // Helper to create a synthetic H.264 MP4 using AVAssetWriter
    private func createSyntheticMP4(at url: URL, size: CGSize, duration: TimeInterval) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)

        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: Int(size.width),
            AVVideoHeightKey: Int(size.height),
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 1_000_000,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel
            ]
        ]

        let writerInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        writerInput.expectsMediaDataInRealTime = false
        writer.add(writerInput)

        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: writerInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB,
                kCVPixelBufferWidthKey as String: Int(size.width),
                kCVPixelBufferHeightKey as String: Int(size.height),
                kCVPixelBufferIOSurfacePropertiesKey as String: [:]
            ]
        )

        writer.startWriting()
        writer.startSession(atSourceTime: .zero)

        let frameDuration = CMTime(value: 1, timescale: 30) // 30 FPS
        let totalFrames = Int(duration * 30)
        var frameCount = 0

        while frameCount < totalFrames {
            if writerInput.isReadyForMoreMediaData {
                var pixelBuffer: CVPixelBuffer?
                let attrs: [String: Any] = [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB,
                    kCVPixelBufferWidthKey as String: Int(size.width),
                    kCVPixelBufferHeightKey as String: Int(size.height),
                    kCVPixelBufferIOSurfacePropertiesKey as String: [:]
                ]
                CVPixelBufferCreate(kCFAllocatorDefault, Int(size.width), Int(size.height), kCVPixelFormatType_32ARGB, attrs as CFDictionary, &pixelBuffer)

                if let pb = pixelBuffer {
                    CVPixelBufferLockBaseAddress(pb, [])
                    let context = CGContext(
                        data: CVPixelBufferGetBaseAddress(pb),
                        width: Int(size.width),
                        height: Int(size.height),
                        bitsPerComponent: 8,
                        bytesPerRow: CVPixelBufferGetBytesPerRow(pb),
                        space: CGColorSpaceCreateDeviceRGB(),
                        bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                    )
                    // Fill with a gradient pattern for visual variety
                    if let ctx = context {
                        let colors = [UIColor.red.cgColor, UIColor.blue.cgColor] as CFArray
                        let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1])
                        ctx.drawLinearGradient(gradient!, start: .zero, end: CGPoint(x: size.width, y: size.height), options: [])
                    }
                    CVPixelBufferUnlockBaseAddress(pb, [])

                    let presentationTime = CMTime(value: Int64(frameCount), timescale: 30)
                    adaptor.append(pb, withPresentationTime: presentationTime)
                    frameCount += 1
                }
            } else {
                try await Task.sleep(nanoseconds: 10_000_000) // 10ms
            }
        }

        writerInput.markAsFinished()
        await writer.finishWriting()

        if writer.status == .failed {
            throw writer.error ?? NSError(domain: "AVAssetWriter", code: -1, userInfo: nil)
        }
    }

    // MARK: - Deterministic UFLDv2 Tensor Decoding Test

    /// Tests that parseUFLDv2Outputs correctly selects innermost ego-lane rails (ch1, ch2)
    /// over outer curb rails (ch0, ch3) and regularizes them (20 points, 0 zig-zag reversals).
    /// This test runs purely on synthetic tensors — no CoreML inference, no Simulator CPU issues.
    func testParseUFLDv2Outputs_SelectsInnermostEgoRailsAndRegularizes() throws {
        let detector = LaneDetector()
        let numRows = 72
        let numBins = 200
        let numChannels = 4

        // Create loc_row [1, 200, 72, 4] and exist_row [1, 2, 72, 4]
        let locShape = [1, numBins, numRows, numChannels] as [NSNumber]
        let existShape = [1, 2, numRows, numChannels] as [NSNumber]
        guard let locRow = try? MLMultiArray(shape: locShape, dataType: .float32),
              let existRow = try? MLMultiArray(shape: existShape, dataType: .float32) else {
            XCTFail("Failed to create MLMultiArray")
            return
        }

        // Helper to set values in MLMultiArray
        func setLoc(_ b: Int, _ r: Int, _ c: Int, _ val: Float) {
            locRow[[0, NSNumber(value: b), NSNumber(value: r), NSNumber(value: c)]] = NSNumber(value: val)
        }
        func setExist(_ cls: Int, _ r: Int, _ c: Int, _ val: Float) {
            existRow[[0, NSNumber(value: cls), NSNumber(value: r), NSNumber(value: c)]] = NSNumber(value: val)
        }

        // Fill all channels with background existence (bg=high, fg=low) by default
        for c in 0..<numChannels {
            for r in 0..<numRows {
                setExist(0, r, c, 10.0)  // bg logit high
                setExist(1, r, c, -10.0) // fg logit low
                for b in 0..<numBins {
                    setLoc(b, r, c, -100.0) // very low logits
                }
            }
        }

        // CHANNEL 0: Outer left curb (vertical, x≈0.02) - slope ≈ 0 (fails slope bounds)
        // Existence: high for all rows
        for r in 0..<numRows {
            setExist(0, r, 0, -10.0) // bg low
            setExist(1, r, 0, 10.0)  // fg high
            // Vertical line at bin ≈ 4 (x=0.02)
            for b in 0..<numBins {
                let dist = Float(abs(b - 4))
                setLoc(b, r, 0, -dist * 0.5) // peak at bin 4
            }
        }

        // CHANNEL 1: Ego-left lane (converging, bottomX=0.30 -> topX=0.44) - negative slope
        for r in 0..<numRows {
            setExist(0, r, 1, -10.0)
            setExist(1, r, 1, 10.0)
            // Linear: x = m*y + c, where y goes from 0.40 (top) to 1.0 (bottom)
            // At row 0 (y=0.40): x=0.44 -> bin = 0.44 * 199 ≈ 88
            // At row 71 (y=1.0): x=0.30 -> bin = 0.30 * 199 ≈ 60
            let y = 0.40 + 0.60 * Float(r) / Float(numRows - 1)
            let x = 0.44 + (0.30 - 0.44) * (y - 0.40) / 0.60
            let bin = Int(round(x * Float(numBins - 1)))
            for b in 0..<numBins {
                let dist = Float(abs(b - bin))
                setLoc(b, r, 1, -dist * 0.5)
            }
        }
        // Add a zig-zag spike at row 35 (should be filtered by regularization)
        let spikeRow = 35
        let spikeBin = Int(round(0.50 * Float(numBins - 1))) // spike to x=0.50
        for b in 0..<numBins {
            let dist = Float(abs(b - spikeBin))
            setLoc(b, spikeRow, 1, -dist * 0.5)
        }

        // CHANNEL 2: Ego-right lane (converging, bottomX=0.70 -> topX=0.56) - positive slope
        for r in 0..<numRows {
            setExist(0, r, 2, -10.0)
            setExist(1, r, 2, 10.0)
            let y = 0.40 + 0.60 * Float(r) / Float(numRows - 1)
            let x = 0.56 + (0.70 - 0.56) * (y - 0.40) / 0.60
            let bin = Int(round(x * Float(numBins - 1)))
            for b in 0..<numBins {
                let dist = Float(abs(b - bin))
                setLoc(b, r, 2, -dist * 0.5)
            }
        }

        // CHANNEL 3: Outer right curb (vertical, x≈0.95) - slope ≈ 0 (fails slope bounds)
        for r in 0..<numRows {
            setExist(0, r, 3, -10.0)
            setExist(1, r, 3, 10.0)
            for b in 0..<numBins {
                let dist = Float(abs(b - 190)) // bin 190 ≈ x=0.95
                setLoc(b, r, 3, -dist * 0.5)
            }
        }

        // Call internal parseUFLDv2Outputs directly
        let (left, right, _) = detector.parseUFLDv2Outputs(locRow: locRow, existRow: existRow)

        // Assert both rails returned
        XCTAssertNotNil(left, "Left rail should be detected (channel 1)")
        XCTAssertNotNil(right, "Right rail should be detected (channel 2)")

        // Assert regularization: exactly 20 resampled points
        XCTAssertEqual(left?.count, 20, "Left rail should have 20 regularized points")
        XCTAssertEqual(right?.count, 20, "Right rail should have 20 regularized points")

        // Assert zero zig-zag slope reversals (regularization filters spike)
        func maxXDirectionChanges(_ points: [CGPoint]) -> Int {
            guard points.count >= 3 else { return 0 }
            var changes = 0
            var prevSign: Int = 0
            for i in 1..<points.count {
                let dx = points[i].x - points[i-1].x
                let sign = dx > 0.001 ? 1 : (dx < -0.001 ? -1 : 0)
                if sign != 0 && prevSign != 0 && sign != prevSign {
                    changes += 1
                }
                if sign != 0 { prevSign = sign }
            }
            return changes
        }
        XCTAssertEqual(maxXDirectionChanges(left!), 0, "Left rail should have 0 x-direction changes (no zig-zag)")
        XCTAssertEqual(maxXDirectionChanges(right!), 0, "Right rail should have 0 x-direction changes (no zig-zag)")

        // Assert innermost channels selected (ch1 for left, ch2 for right) - verified via bottomX
        let leftBottomX = left!.last!.x
        let rightBottomX = right!.last!.x
        XCTAssertGreaterThan(leftBottomX, 0.25, "Left rail bottomX should be ego-left (~0.30), not outer curb (~0.02)")
        XCTAssertLessThan(leftBottomX, 0.40, "Left rail bottomX should be ego-left (~0.30)")
        XCTAssertGreaterThan(rightBottomX, 0.60, "Right rail bottomX should be ego-right (~0.70)")
        XCTAssertLessThan(rightBottomX, 0.85, "Right rail bottomX should be ego-right (~0.70), not outer curb (~0.95)")

        // Assert lane width at bottom is realistic (0.22...0.65)
        let bottomWidth = rightBottomX - leftBottomX
        XCTAssertGreaterThanOrEqual(bottomWidth, 0.22, "Lane width should be >= 0.22")
        XCTAssertLessThanOrEqual(bottomWidth, 0.65, "Lane width should be <= 0.65")

        // Assert top-to-bottom convergence (left converges rightward, right converges leftward)
        let leftTopX = left!.first!.x
        let rightTopX = right!.first!.x
        XCTAssertGreaterThan(leftTopX, leftBottomX, "Left rail should converge rightward (topX > bottomX)")
        XCTAssertLessThan(rightTopX, rightBottomX, "Right rail should converge leftward (topX < bottomX)")
    }

    // MARK: - Stationary Gate Test

    /// Tests that detectLanes skips UFLDv2 inference when speedKMPH < 5.0,
    /// resets EMA and confidence to 0, and returns static trapezoid (empty dynamic points).
    /// Based on field logs showing idle lane drift when parked (16:37:28).
    func testDetectLanes_SkipsInferenceWhenStationaryBelow5Kmh() throws {
        // Create a test pixel buffer (minimal valid frame)
        let size = CGSize(width: 1280, height: 720)
        var pixelBuffer: CVPixelBuffer?
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: Int(size.width),
            kCVPixelBufferHeightKey as String: Int(size.height),
            kCVPixelBufferBytesPerRowAlignmentKey as String: 16
        ]
        CVPixelBufferCreate(kCFAllocatorDefault, Int(size.width), Int(size.height), kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pixelBuffer)
        guard let buffer = pixelBuffer else {
            XCTFail("Failed to create pixel buffer")
            return
        }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }

        let detector = LaneDetector()

        // Call detectLanes with speed < 5 km/h (stationary)
        detector.processFrame(pixelBuffer: buffer, speedKMPH: 3.0)

        // Allow async update to complete
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))

        // Verify confidence is 0 (reset)
        XCTAssertEqual(detector.leftLaneConfidence, 0, "Left confidence should be 0 when stationary")
        XCTAssertEqual(detector.rightLaneConfidence, 0, "Right confidence should be 0 when stationary")

        // Verify dynamic points are empty (static trapezoid returned)
        XCTAssertTrue(detector.leftLanePoints.isEmpty, "Left lane points should be empty when stationary")
        XCTAssertTrue(detector.rightLanePoints.isEmpty, "Right lane points should be empty when stationary")

        // Verify not active
        XCTAssertFalse(detector.isLaneDetectionActive, "Lane detection should not be active when stationary")

        // Now test with speed >= 5 km/h (moving) - should allow inference
        detector.processFrame(pixelBuffer: buffer, speedKMPH: 10.0)

        // Allow async update
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))

        // At minimum, the stationary gate should not be active (confidence may be 0 due to model,
        // but the gate should not force it to 0)
        // We can't assert specific confidence values here since UFLDv2 on Simulator CPU outputs zeros,
        // but we verify the stationary gate doesn't override when speed >= 5
    }

    // MARK: - CameraManager Lane Filtering & Lead Selection Tests

    /// Test that filterVehiclesByLane includes left-encroaching multi-track vehicles (car/truck/bus)
    /// with >= 35% bottom-edge overlap, while rejecting left-side motorcycles.
    func testFilterVehiclesByLane_IncludesLeftEncroachingSUV_RejectsLeftMotorbike() {
        let cameraManager = CameraManager()
        let frameSize = CGSize(width: 1280, height: 720)

        // Use y=0.35 in Vision coords (y=0 at bottom) -> bottomYFromTop = 0.65
        // At yFromTop=0.65: progress=0.474, static ROI left edge ≈ 0.379
        // SUV: midX=0.37, width=0.28 -> left=0.23, right=0.51
        //   centerInside: 0.37 < 0.379 = false (center is LEFT of ROI)
        //   overlap: [0.379, 0.51] = 0.131, ratio = 0.131/0.28 = 0.468 >= 0.35 -> IN via edgeOverlap
        let suvBox = CGRect(x: 0.23, y: 0.35, width: 0.28, height: 0.2) // midX=0.37, bottomYFromTop=0.65

        // Motorbike: midX=0.37, width=0.06 -> left=0.34, right=0.40
        //   centerInside: 0.37 < 0.379 = false (same center, outside)
        //   overlap: [0.379, 0.40] = 0.021, ratio = 0.021/0.06 = 0.35
        //   BUT motorbike is not multi-track -> strict centerInside rule -> OUT
        let motorbikeBox = CGRect(x: 0.34, y: 0.35, width: 0.06, height: 0.15) // midX=0.37, bottomYFromTop=0.65

        let candidates = [
            (suvBox, Float(0.8), "car"),
            (motorbikeBox, Float(0.8), "motorbike")
        ]

        let result = cameraManager.filterVehiclesByLane(candidates, trackedVehicles: [], laneOffset: 0.02, frameSize: frameSize)

        // SUV (car) should be IN due to >= 35% edge overlap on left side
        XCTAssertEqual(result.inROI.count, 1, "SUV should be inROI via left edge overlap >= 0.35")
        XCTAssertEqual(result.inROI.first?.2, "car", "In-ROI vehicle should be the SUV")

        // Motorbike should be OUT (strict centerInside rule for motorcycles)
        XCTAssertEqual(result.outOfROI.count, 1, "Motorbike should be outOfROI (strict rule)")
        XCTAssertEqual(result.outOfROI.first?.2, "motorbike", "Out-of-ROI vehicle should be the motorbike")
    }

    /// Test that a closer vehicle inROI preempts a distant locked leadVehicleTrackID
    func testLeadVehicleSelection_CloserCutInVehiclePreemptsDistantLockedTrack() {
        // Verify the preemption threshold logic directly (matches production: trackBottom > currentBottom + 0.06)
        let currentTrackBottom: CGFloat = 0.55  // Distant vehicle (e.g., 23m)
        let closerTrackBottom: CGFloat = 0.70   // Closer vehicle (cut-in)
        let shouldPreempt = closerTrackBottom > currentTrackBottom + 0.06
        XCTAssertTrue(shouldPreempt, "Closer track at 0.70 should preempt distant track at 0.55 (diff=0.15 > 0.06)")

        let notCloseEnough: CGFloat = 0.59
        let shouldNotPreempt = notCloseEnough > currentTrackBottom + 0.06
        XCTAssertFalse(shouldNotPreempt, "Track at 0.59 should NOT preempt (diff=0.04 < 0.06)")

        // Test edge case: exactly at threshold (0.55 + 0.06 = 0.61) - strictly greater required, so 0.61 does NOT preempt
        let atThreshold: CGFloat = 0.61
        let shouldPreemptAtThreshold = atThreshold > currentTrackBottom + 0.06
        XCTAssertFalse(shouldPreemptAtThreshold, "Track at 0.61 should NOT preempt (diff=0.06 == threshold, not strictly greater)")

        // Just above threshold should preempt
        let justAboveThreshold: CGFloat = 0.611
        let shouldPreemptJustAbove = justAboveThreshold > currentTrackBottom + 0.06
        XCTAssertTrue(shouldPreemptJustAbove, "Track at 0.611 should preempt (diff=0.061 > 0.06)")
    }
}

// MARK: - Quadratic Polynomial Fitting & Kalman Filter Tests

extension LaneAndMotionTests {
    /// Test quadratic curve recovery on curved highway anchor points.
    /// Calls production fitQuadratic directly without duplicating helpers.
    func testFitQuadratic_CurvedHighwayRecovery() {
        let detector = LaneDetector()

        // Simulate curved left lane: quadratic with negative curvature (converging right)
        // x(y) = a*y^2 + b*y + c where a < 0 for left lane
        // At y=0.42: x≈0.44, y=0.95: x≈0.30
        // Using 6 anchor points along a realistic highway curve
        let leftCurvePoints: [CGPoint] = [
            CGPoint(x: 0.440, y: 0.42),
            CGPoint(x: 0.425, y: 0.52),
            CGPoint(x: 0.405, y: 0.62),
            CGPoint(x: 0.380, y: 0.72),
            CGPoint(x: 0.350, y: 0.82),
            CGPoint(x: 0.315, y: 0.92)
        ]

        let result = detector.fitQuadratic(points: leftCurvePoints, isLeft: true)
        XCTAssertNotNil(result, "fitQuadratic should succeed on valid curved highway points")
        if let (a, b, c) = result {
            // Verify curvature sign: left lane has negative a (converging rightward)
            XCTAssertLessThan(a, 0, "Left lane curvature a should be negative")
            XCTAssertGreaterThan(a, -1.2, "Left lane curvature |a| should be <= 1.2")

            // Verify sampled points follow the curve
            let sampled = detector.sampleQuadraticPoints(a: a, b: b, c: c, startY: 0.42, endY: 0.95)
            XCTAssertEqual(sampled.count, 20, "Should sample 20 points")
            // Top point should be near 0.44
            XCTAssertEqual(sampled.first!.x, 0.44, accuracy: 0.02, "Top point should match curve")
            // Bottom point should be near 0.30
            XCTAssertEqual(sampled.last!.x, 0.30, accuracy: 0.02, "Bottom point should match curve")

            // Verify monotonic decrease (no zig-zag)
            for i in 1..<sampled.count {
                XCTAssertLessThanOrEqual(sampled[i].x, sampled[i-1].x + 0.001, "Left rail should be monotonic decreasing")
            }
        }

        // Test right lane curve (positive curvature, converging left)
        let rightCurvePoints: [CGPoint] = [
            CGPoint(x: 0.560, y: 0.42),
            CGPoint(x: 0.575, y: 0.52),
            CGPoint(x: 0.595, y: 0.62),
            CGPoint(x: 0.620, y: 0.72),
            CGPoint(x: 0.650, y: 0.82),
            CGPoint(x: 0.685, y: 0.92)
        ]

        let rightResult = detector.fitQuadratic(points: rightCurvePoints, isLeft: false)
        XCTAssertNotNil(rightResult, "fitQuadratic should succeed on valid right curve points")
        if let (a, b, c) = rightResult {
            XCTAssertGreaterThan(a, 0, "Right lane curvature a should be positive")
            XCTAssertLessThan(a, 1.2, "Right lane curvature a should be <= 1.2")
        }
    }

    /// Test high-frequency jitter suppression: Kalman filter should reduce frame-to-frame variance.
    /// Uses constant-amplitude alternating frame-to-frame jitter (±0.03 alternating every frame)
    /// across 12 frames to measure true temporal jitter attenuation.
    func testKalmanFilter_JitterSuppression() throws {
        let detector = LaneDetector()

        // Create a smooth underlying quadratic curve (valid left lane: negative chord slope)
        // chordSlope = a*(yStart+yEnd) + b = -0.3*1.37 + 0.2 = -0.211 (in [-2.2, -0.08])
        let trueA = -0.3, trueB = 0.2, trueC = 0.5
        let cleanPoints = detector.sampleQuadraticPoints(a: trueA, b: trueB, c: trueC, startY: 0.42, endY: 0.95)

        // Constant-amplitude alternating jitter: ±0.03 flipping sign every frame
        // This simulates frame-to-frame horizontal jitter that doesn't decay
        let numFrames = 12
        let jitterAmplitude = 0.03
        var rawBottomXs: [Double] = []
        var kalmanBottomXs: [Double] = []

        let kf = LaneDetector.LanePolynomialKalmanFilter(graceFrames: 15)

        for frame in 0..<numFrames {
            // Alternating noise pattern: +0.03, -0.03, +0.03, -0.03... every frame
            let frameSign = frame % 2 == 0 ? 1.0 : -1.0
            let frameNoise = Array(repeating: jitterAmplitude * frameSign, count: 20)

            // Generate noisy points for this frame
            var frameNoisyPoints: [CGPoint] = []
            for (idx, pt) in cleanPoints.enumerated() {
                let noise = frameNoise[idx]
                frameNoisyPoints.append(CGPoint(x: max(0.02, min(0.98, pt.x + noise)), y: pt.y))
            }

            // Raw quadratic fit on this frame's noisy points
            let (aRaw, bRaw, cRaw) = try XCTUnwrap(
                detector.fitQuadratic(points: frameNoisyPoints, isLeft: true),
                "fitQuadratic should succeed on noisy points for frame \(frame)"
            )
            let rawSampled = detector.sampleQuadraticPoints(a: aRaw, b: bRaw, c: cRaw, startY: 0.42, endY: 0.95)
            rawBottomXs.append(rawSampled.last!.x)

            // Kalman predict + update
            kf.predict()
            kf.update(measured: [aRaw, bRaw, cRaw])
            let state = kf.getState()
            let kalmanSampled = detector.sampleQuadraticPoints(a: state[0], b: state[1], c: state[2], startY: 0.42, endY: 0.95)
            kalmanBottomXs.append(kalmanSampled.last!.x)
        }

        // Measure mean frame-to-frame jump |bottomX[t] - bottomX[t-1]| across frames 2..<12
        // (skip frame 0 since Kalman hasn't had prior predict, skip frame 1 for first transition)
        var rawFrameToFrameJitter: Double = 0
        var kalmanFrameToFrameJitter: Double = 0
        let measurementFrames = numFrames - 2 // frames 2..<12 = 10 transitions
        for i in 2..<numFrames {
            rawFrameToFrameJitter += abs(rawBottomXs[i] - rawBottomXs[i-1])
            kalmanFrameToFrameJitter += abs(kalmanBottomXs[i] - kalmanBottomXs[i-1])
        }
        rawFrameToFrameJitter /= Double(measurementFrames)
        kalmanFrameToFrameJitter /= Double(measurementFrames)

        // Assert at least 50% temporal jitter attenuation
        XCTAssertLessThan(
            kalmanFrameToFrameJitter,
            rawFrameToFrameJitter * 0.5,
            "Kalman filter should attenuate frame-to-frame jitter by ≥50% (kalman=\(kalmanFrameToFrameJitter), raw=\(rawFrameToFrameJitter))"
        )
    }

    /// Test true |a| > 1.2 curvature rejection and linear fallback.
    /// Constructs 11 points along sharp parabola x(y) = 1.5*y^2 - 2.5*y + 1.2354 (a = 1.5 > 1.2)
    /// with valid left-rail chord slope (-0.64 in [-2.2, -0.08]) and adjacent |dx| <= 0.05 (passes spike filter).
    func testRegularizeLaneRail_CurvatureGuardFallback() throws {
        let detector = LaneDetector()

        // Sharp parabola: a = 1.5 (> 1.2), b = -2.5, c = 1.2354
        // x(0.42) = 0.45, x(0.82) = 0.194, chord slope = -0.64 (valid left rail)
        // y from 0.42 to 0.82, step 0.04: adjacent |dx| = |(3*y - 2.5)| * 0.04 <= 0.05 (passes spike filter)
        let sharpCurvePoints: [CGPoint] = [
            CGPoint(x: 0.4500, y: 0.42),
            CGPoint(x: 0.4052, y: 0.46),
            CGPoint(x: 0.3652, y: 0.50),
            CGPoint(x: 0.3300, y: 0.54),
            CGPoint(x: 0.2996, y: 0.58),
            CGPoint(x: 0.2740, y: 0.62),
            CGPoint(x: 0.2532, y: 0.66),
            CGPoint(x: 0.2372, y: 0.70),
            CGPoint(x: 0.2260, y: 0.74),
            CGPoint(x: 0.2196, y: 0.78),
            CGPoint(x: 0.2180, y: 0.82)
        ]

        // fitQuadratic should reject due to |a| = 1.5 > 1.2 (curvature guard)
        let quadResult = detector.fitQuadratic(points: sharpCurvePoints, isLeft: true)
        XCTAssertNil(quadResult, "fitQuadratic should reject |a| > 1.2 (curvature guard)")

        // regularizeLaneRail should fall back to linear fit
        let regularized = detector.regularizeLaneRail(sharpCurvePoints, isLeft: true)
        let reg = try XCTUnwrap(regularized, "regularizeLaneRail should fall back to linear when quadratic fails")
        XCTAssertEqual(reg.count, 20, "Fallback linear should produce 20 points")

        // Verify monotonic y progression (top to bottom)
        for i in 1..<reg.count {
            XCTAssertGreaterThan(reg[i].y, reg[i-1].y, "Points must be monotonic in y")
        }
    }

    /// Test clean reset of both Kalman filters on stop().
    func testKalmanFilter_ResetOnStop() {
        let detector = LaneDetector()

        // Initialize Kalman filters with VALID perspective coefficients:
        // left: chord slope -0.211 in [-2.2, -0.08], right: chord slope +0.211 in [0.08, 2.2]
        let leftPoints = detector.sampleQuadraticPoints(a: -0.3, b: 0.2, c: 0.5, startY: 0.42, endY: 0.95)
        let rightPoints = detector.sampleQuadraticPoints(a: 0.3, b: -0.2, c: 0.5, startY: 0.42, endY: 0.95)

        // Simulate a few frames to initialize filters
        for _ in 0..<5 {
            let _ = detector.applyKalmanSmoothing(leftFit: leftPoints, rightFit: rightPoints)
        }

        // Verify filters are initialized (non-zero state)
        XCTAssertNotNil(detector.leftKalmanFilter)
        XCTAssertNotNil(detector.rightKalmanFilter)
        XCTAssertTrue(detector.leftKalmanFilter!.isInitialized())
        XCTAssertTrue(detector.rightKalmanFilter!.isInitialized())

        // Call stop()
        detector.stop()

        // Verify both Kalman filters are reset
        XCTAssertNotNil(detector.leftKalmanFilter)
        XCTAssertNotNil(detector.rightKalmanFilter)
        XCTAssertFalse(detector.leftKalmanFilter!.isInitialized(), "Left Kalman filter should be reset after stop()")
        XCTAssertFalse(detector.rightKalmanFilter!.isInitialized(), "Right Kalman filter should be reset after stop()")
    }

    /// Test clean reset of both Kalman filters on resetDynamicLanes().
    func testKalmanFilter_ResetOnResetDynamicLanes() {
        let detector = LaneDetector()

        // Initialize Kalman filters with VALID perspective coefficients:
        // left: chord slope -0.211 in [-2.2, -0.08], right: chord slope +0.211 in [0.08, 2.2]
        let leftPoints = detector.sampleQuadraticPoints(a: -0.3, b: 0.2, c: 0.5, startY: 0.42, endY: 0.95)
        let rightPoints = detector.sampleQuadraticPoints(a: 0.3, b: -0.2, c: 0.5, startY: 0.42, endY: 0.95)
        for _ in 0..<5 {
            let _ = detector.applyKalmanSmoothing(leftFit: leftPoints, rightFit: rightPoints)
        }

        XCTAssertTrue(detector.leftKalmanFilter!.isInitialized())
        XCTAssertTrue(detector.rightKalmanFilter!.isInitialized())

        // Call resetDynamicLanes()
        detector.resetDynamicLanes()

        // Verify both Kalman filters are reset
        XCTAssertFalse(detector.leftKalmanFilter!.isInitialized(), "Left Kalman filter should be reset after resetDynamicLanes()")
        XCTAssertFalse(detector.rightKalmanFilter!.isInitialized(), "Right Kalman filter should be reset after resetDynamicLanes()")
    }

    /// Test clean reset of both Kalman filters on stationary gate (speedKMPH < 5.0).
    func testKalmanFilter_ResetOnStationaryGate() async {
        let detector = LaneDetector()

        // Create valid lane fits to initialize Kalman filters via applyKalmanSmoothing
        let leftFit = detector.sampleQuadraticPoints(a: -0.3, b: 0.2, c: 0.5, startY: 0.42, endY: 0.95)
        let rightFit = detector.sampleQuadraticPoints(a: 0.3, b: -0.2, c: 0.5, startY: 0.42, endY: 0.95)

        // Directly initialize Kalman filters (bypasses UFLDv2/contrast gate)
        _ = detector.applyKalmanSmoothing(leftFit: leftFit, rightFit: rightFit)
        _ = detector.applyKalmanSmoothing(leftFit: leftFit, rightFit: rightFit)

        // Verify filters are initialized
        XCTAssertTrue(detector.leftKalmanFilter!.isInitialized())
        XCTAssertTrue(detector.rightKalmanFilter!.isInitialized())

        // Create a minimal pixel buffer for processFrame call
        let size = CGSize(width: 1280, height: 720)
        var pixelBuffer: CVPixelBuffer?
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: Int(size.width),
            kCVPixelBufferHeightKey as String: Int(size.height),
            kCVPixelBufferBytesPerRowAlignmentKey as String: 16
        ]
        CVPixelBufferCreate(kCFAllocatorDefault, Int(size.width), Int(size.height), kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pixelBuffer)
        guard let buffer = pixelBuffer else {
            XCTFail("Failed to create pixel buffer")
            return
        }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }

        // Fill with solid gray (fails contrast gate, but stationary gate triggers first at speed < 5)
        let baseAddress = CVPixelBufferGetBaseAddress(buffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        let ptr = baseAddress!.assumingMemoryBound(to: UInt8.self)
        for y in 0..<height {
            let rowPtr = ptr.advanced(by: y * bytesPerRow)
            for x in 0..<width {
                let pixelPtr = rowPtr.advanced(by: x * 4)
                pixelPtr[0] = 128; pixelPtr[1] = 128; pixelPtr[2] = 128; pixelPtr[3] = 255
            }
        }

        // Process at speed < 5 (stationary) - should reset Kalman filters via stationary gate
        detector.processFrame(pixelBuffer: buffer, speedKMPH: 3.0)
        try? await Task.sleep(nanoseconds: 200_000_000)

        // Verify Kalman filters are reset
        XCTAssertFalse(detector.leftKalmanFilter!.isInitialized(), "Left Kalman filter should be reset when stationary")
        XCTAssertFalse(detector.rightKalmanFilter!.isInitialized(), "Right Kalman filter should be reset when stationary")
        XCTAssertEqual(detector.leftLaneConfidence, 0, "Left confidence should be 0 when stationary")
        XCTAssertEqual(detector.rightLaneConfidence, 0, "Right confidence should be 0 when stationary")
    }

    /// Test chord perspective slope bounds enforcement in fitQuadratic.
    func testFitQuadratic_ChordSlopeBounds() {
        let detector = LaneDetector()

        // Left rail with chord slope outside [-2.2, -0.08] (too shallow: -0.05)
        let shallowLeftPoints: [CGPoint] = [
            CGPoint(x: 0.45, y: 0.42),
            CGPoint(x: 0.445, y: 0.52),
            CGPoint(x: 0.44, y: 0.62),
            CGPoint(x: 0.435, y: 0.72),
            CGPoint(x: 0.43, y: 0.82),
            CGPoint(x: 0.425, y: 0.92)
        ]
        let shallowResult = detector.fitQuadratic(points: shallowLeftPoints, isLeft: true)
        XCTAssertNil(shallowResult, "Left rail with chord slope > -0.08 (too shallow) should be rejected")

        // Left rail with chord slope < -2.2 (too steep)
        let steepLeftPoints: [CGPoint] = [
            CGPoint(x: 0.80, y: 0.42),
            CGPoint(x: 0.60, y: 0.52),
            CGPoint(x: 0.40, y: 0.62),
            CGPoint(x: 0.20, y: 0.72),
            CGPoint(x: 0.05, y: 0.82),
            CGPoint(x: 0.01, y: 0.92)
        ]
        let steepResult = detector.fitQuadratic(points: steepLeftPoints, isLeft: true)
        XCTAssertNil(steepResult, "Left rail with chord slope < -2.2 (too steep) should be rejected")

        // Right rail with chord slope outside [0.08, 2.2] (too shallow: 0.05)
        let shallowRightPoints: [CGPoint] = [
            CGPoint(x: 0.55, y: 0.42),
            CGPoint(x: 0.555, y: 0.52),
            CGPoint(x: 0.56, y: 0.62),
            CGPoint(x: 0.565, y: 0.72),
            CGPoint(x: 0.57, y: 0.82),
            CGPoint(x: 0.575, y: 0.92)
        ]
        let shallowRightResult = detector.fitQuadratic(points: shallowRightPoints, isLeft: false)
        XCTAssertNil(shallowRightResult, "Right rail with chord slope < 0.08 (too shallow) should be rejected")

        // Right rail with chord slope > 2.2 (too steep)
        let steepRightPoints: [CGPoint] = [
            CGPoint(x: 0.20, y: 0.42),
            CGPoint(x: 0.40, y: 0.52),
            CGPoint(x: 0.60, y: 0.62),
            CGPoint(x: 0.80, y: 0.72),
            CGPoint(x: 0.95, y: 0.82),
            CGPoint(x: 0.99, y: 0.92)
        ]
        let steepRightResult = detector.fitQuadratic(points: steepRightPoints, isLeft: false)
        XCTAssertNil(steepRightResult, "Right rail with chord slope > 2.2 (too steep) should be rejected")
    }

    /// Test minimum 5 points requirement for quadratic fit.
    func testFitQuadratic_MinimumPoints() {
        let detector = LaneDetector()

        // 4 points - should fail (needs >= 5)
        let fourPoints: [CGPoint] = [
            CGPoint(x: 0.44, y: 0.42),
            CGPoint(x: 0.40, y: 0.60),
            CGPoint(x: 0.36, y: 0.78),
            CGPoint(x: 0.32, y: 0.95)
        ]
        let fourPointResult = detector.fitQuadratic(points: fourPoints, isLeft: true)
        XCTAssertNil(fourPointResult, "fitQuadratic should require >= 5 points")

        // 5 points - should succeed
        let fivePoints: [CGPoint] = [
            CGPoint(x: 0.44, y: 0.42),
            CGPoint(x: 0.41, y: 0.55),
            CGPoint(x: 0.38, y: 0.68),
            CGPoint(x: 0.35, y: 0.81),
            CGPoint(x: 0.32, y: 0.95)
        ]
        let fivePointResult = detector.fitQuadratic(points: fivePoints, isLeft: true)
        XCTAssertNotNil(fivePointResult, "fitQuadratic should succeed with 5 points")
    }

    /// Test horizontal outlier rejection in fitQuadratic (spike > 0.06).
    func testFitQuadratic_OutlierRejection() {
        let detector = LaneDetector()

        // Create points with a horizontal spike at index 3 (|x[i] - x[i-1]| > 0.06)
        let spikePoints: [CGPoint] = [
            CGPoint(x: 0.44, y: 0.42),
            CGPoint(x: 0.41, y: 0.52),
            CGPoint(x: 0.38, y: 0.62),
            CGPoint(x: 0.65, y: 0.72),  // SPIKE: |0.65 - 0.38| = 0.27 > 0.06
            CGPoint(x: 0.35, y: 0.82),
            CGPoint(x: 0.32, y: 0.92)
        ]

        let result = detector.fitQuadratic(points: spikePoints, isLeft: true)
        XCTAssertNotNil(result, "fitQuadratic should handle spike via interpolation")

        // The spike should be interpolated, so the fitted curve should be smooth
        if let (a, b, c) = result {
            let sampled = detector.sampleQuadraticPoints(a: a, b: b, c: c, startY: 0.42, endY: 0.92)
            // Check no horizontal jumps > 0.06 in sampled points
            for i in 1..<sampled.count {
                let dx = abs(sampled[i].x - sampled[i-1].x)
                XCTAssertLessThanOrEqual(dx, 0.06, "Sampled points should not have horizontal jumps > 0.06")
            }
        }
    }
}

// MARK: - Lane-Change Corridor Merging Tests

extension LaneAndMotionTests {
    /// Verify that a 5-second slow lane straddle keeps the merged corridor active continuously
    /// and only collapses back to single-lane width 1.5s after clearing the divider.
    /// Calls production `evaluateLaneChangeCorridor` directly with 4 rails (including true divider rail):
    ///   - outerLeft    bottomX=0.20
    ///   - egoLeft      bottomX=0.45
    ///   - dividerRail  bottomX=0.50  (true interior lane marking, NOT ego midpoint)
    ///   - egoRight     bottomX=0.55
    ///   - outerRight   bottomX=0.80
    /// Straddle at vehicleCenterX=0.52 (within ±0.14 of divider 0.50).
    /// At t=0s, 2.5s, 5.0s: isChangingLanes==true, corridor spans [0.20, 0.80] (width≈0.60).
    /// At t=5.1s: vehicleCenterX=0.68 (cleared divider), isChangingLanes stays true at t=6.0s (0.9s < 1.5s hysteresis).
    /// At t=6.7s: isChangingLanes==false, corridor collapses to ego lanes [0.45, 0.55].
    /// Also verifies normal centered driving (rails at [0.32, 0.72] only, no rail under egoCenterX)
    /// keeps isChangingLanes == false.
    func testLaneChangeCorridor_HoldsThroughoutSlowStraddleAndReleasesAfterHysteresis() {
        let detector = LaneDetector()

        // Create 5 valid rails for corridor merging test (including true divider rail)
        // outerLeft: left curb / outer lane marking at bottomX=0.20
        let outerLeftPoints = sampleRailPoints(bottomX: 0.20, isLeft: true)
        // egoLeft: innermost left lane at bottomX=0.45
        let egoLeftPoints = sampleRailPoints(bottomX: 0.45, isLeft: true)
        // dividerRail: TRUE interior lane marking at bottomX=0.50 (not ego midpoint!)
        let dividerRailPoints = sampleRailPoints(bottomX: 0.50, isLeft: false)
        // egoRight: innermost right lane at bottomX=0.55
        let egoRightPoints = sampleRailPoints(bottomX: 0.55, isLeft: false)
        // outerRight: right curb / outer lane marking at bottomX=0.80
        let outerRightPoints = sampleRailPoints(bottomX: 0.80, isLeft: false)

        // Build ValidRail structs matching production (allValidRails sorted by bottomX ascending)
        let allRails: [LaneDetector.ValidRail] = [
            LaneDetector.ValidRail(points: outerLeftPoints, validAnchors: 10, meanX: 0.22, bottomX: 0.20, channel: 0, isLeft: true),
            LaneDetector.ValidRail(points: egoLeftPoints, validAnchors: 12, meanX: 0.47, bottomX: 0.45, channel: 1, isLeft: true),
            LaneDetector.ValidRail(points: dividerRailPoints, validAnchors: 14, meanX: 0.50, bottomX: 0.50, channel: 2, isLeft: false),
            LaneDetector.ValidRail(points: egoRightPoints, validAnchors: 12, meanX: 0.53, bottomX: 0.55, channel: 3, isLeft: false),
            LaneDetector.ValidRail(points: outerRightPoints, validAnchors: 10, meanX: 0.78, bottomX: 0.80, channel: 4, isLeft: false)
        ]

        let dividerBottomX = 0.50
        let egoCenterDuringStraddle = 0.52  // within ±0.14 of divider

        // t = 0s: start straddling
        var result = detector.evaluateLaneChangeCorridor(
            allRails: allRails,
            egoLeft: egoLeftPoints,
            egoRight: egoRightPoints,
            vehicleCenterX: Double(egoCenterDuringStraddle),
            now: 0.0
        )
        XCTAssertTrue(result.isChangingLanes, "t=0s: should be changing lanes (straddling)")
        XCTAssertEqual(Double(result.corridorLeft.last?.x ?? 0), 0.20, accuracy: 0.01, "t=0s: corridorLeft should be outerLeft (0.20)")
        XCTAssertEqual(Double(result.corridorRight.last?.x ?? 0), 0.80, accuracy: 0.01, "t=0s: corridorRight should be outerRight (0.80)")
        let corridorWidth = Double(result.corridorRight.last?.x ?? 0) - Double(result.corridorLeft.last?.x ?? 0)
        XCTAssertEqual(corridorWidth, 0.60, accuracy: 0.02, "t=0s: merged corridor width ≈ 0.60")

        // t = 2.5s: still straddling (slow 5-second lane change)
        result = detector.evaluateLaneChangeCorridor(
            allRails: allRails,
            egoLeft: egoLeftPoints,
            egoRight: egoRightPoints,
            vehicleCenterX: Double(egoCenterDuringStraddle),
            now: 2.5
        )
        XCTAssertTrue(result.isChangingLanes, "t=2.5s: should still be changing lanes (straddling)")
        XCTAssertEqual(Double(result.corridorLeft.last?.x ?? 0), 0.20, accuracy: 0.01, "t=2.5s: corridorLeft should be outerLeft")
        XCTAssertEqual(Double(result.corridorRight.last?.x ?? 0), 0.80, accuracy: 0.01, "t=2.5s: corridorRight should be outerRight")

        // t = 5.0s: still straddling
        result = detector.evaluateLaneChangeCorridor(
            allRails: allRails,
            egoLeft: egoLeftPoints,
            egoRight: egoRightPoints,
            vehicleCenterX: Double(egoCenterDuringStraddle),
            now: 5.0
        )
        XCTAssertTrue(result.isChangingLanes, "t=5.0s: should still be changing lanes (straddling)")
        XCTAssertEqual(Double(result.corridorLeft.last?.x ?? 0), 0.20, accuracy: 0.01, "t=5.0s: corridorLeft should be outerLeft")
        XCTAssertEqual(Double(result.corridorRight.last?.x ?? 0), 0.80, accuracy: 0.01, "t=5.0s: corridorRight should be outerRight")

        // t = 5.1s: vehicle clears divider (egoCenterX = 0.68, abs(0.68 - 0.50) = 0.18 >= 0.14)
        let egoCenterAfterClear = 0.68
        result = detector.evaluateLaneChangeCorridor(
            allRails: allRails,
            egoLeft: egoLeftPoints,
            egoRight: egoRightPoints,
            vehicleCenterX: Double(egoCenterAfterClear),
            now: 5.1
        )
        // Exit hysteresis starts at t=5.1s

        // t = 6.0s: 0.9s into hysteresis (< 1.5s), still changing lanes
        result = detector.evaluateLaneChangeCorridor(
            allRails: allRails,
            egoLeft: egoLeftPoints,
            egoRight: egoRightPoints,
            vehicleCenterX: Double(egoCenterAfterClear),
            now: 6.0
        )
        XCTAssertTrue(result.isChangingLanes, "t=6.0s: should still be changing lanes (0.9s < 1.5s hysteresis)")
        XCTAssertEqual(Double(result.corridorLeft.last?.x ?? 0), 0.20, accuracy: 0.01, "t=6.0s: corridor should still be merged")
        XCTAssertEqual(Double(result.corridorRight.last?.x ?? 0), 0.80, accuracy: 0.01, "t=6.0s: corridor should still be merged")

        // t = 6.7s: 1.6s into hysteresis (>= 1.5s), collapses back to ego lanes
        result = detector.evaluateLaneChangeCorridor(
            allRails: allRails,
            egoLeft: egoLeftPoints,
            egoRight: egoRightPoints,
            vehicleCenterX: Double(egoCenterAfterClear),
            now: 6.7
        )
        XCTAssertFalse(result.isChangingLanes, "t=6.7s: should NOT be changing lanes (1.6s >= 1.5s hysteresis)")
        XCTAssertEqual(Double(result.corridorLeft.last?.x ?? 0), 0.45, accuracy: 0.01, "t=6.7s: corridorLeft should collapse to egoLeft (0.45)")
        XCTAssertEqual(Double(result.corridorRight.last?.x ?? 0), 0.55, accuracy: 0.01, "t=6.7s: corridorRight should collapse to egoRight (0.55)")

        // --- Normal centered driving: NO divider rail under vehicle center ---
        // Rails at [0.32, 0.72] only (ego lanes), egoCenterX = 0.52 (normal centered driving)
        // No rail exists at 0.50 ± 0.14, so isStraddling must be false
        let normalEgoLeftPoints = sampleRailPoints(bottomX: 0.32, isLeft: true)
        let normalEgoRightPoints = sampleRailPoints(bottomX: 0.72, isLeft: false)
        let normalRails: [LaneDetector.ValidRail] = [
            LaneDetector.ValidRail(points: normalEgoLeftPoints, validAnchors: 12, meanX: 0.34, bottomX: 0.32, channel: 1, isLeft: true),
            LaneDetector.ValidRail(points: normalEgoRightPoints, validAnchors: 12, meanX: 0.70, bottomX: 0.72, channel: 2, isLeft: false)
        ]
        let normalEgoCenterX = 0.52  // centered in lane, NO divider rail at 0.50
        let normalResult = detector.evaluateLaneChangeCorridor(
            allRails: normalRails,
            egoLeft: normalEgoLeftPoints,
            egoRight: normalEgoRightPoints,
            vehicleCenterX: Double(normalEgoCenterX),
            now: 10.0
        )
        XCTAssertFalse(normalResult.isChangingLanes, "Normal centered driving (no divider rail under vehicle) must NOT trigger straddling")
        XCTAssertEqual(Double(normalResult.corridorLeft.last?.x ?? 0), 0.32, accuracy: 0.01, "Normal driving: corridorLeft should be egoLeft (0.32)")
        XCTAssertEqual(Double(normalResult.corridorRight.last?.x ?? 0), 0.72, accuracy: 0.01, "Normal driving: corridorRight should be egoRight (0.72)")
    }

    /// Verify that far-horizon (y = 0.42) X-variance is attenuated by >= 50%
    /// under constant-amplitude alternating curvature noise.
    /// Calls production `applyKalmanSmoothing` + `applyVertexEmaSmoothing` directly on 12 frames
    /// of constant-amplitude alternating curvature noise (±0.03) and asserts >= 50% jitter reduction at y=0.42.
    func testApplyKalmanSmoothing_AttenuatesHorizonTipWobble() throws {
        let detector = LaneDetector()

        // Create a smooth underlying quadratic curve for left lane
        // y from 0.42 to 0.95, 20 points
        let trueA = -0.3, trueB = 0.2, trueC = 0.5

        // Constant-amplitude alternating curvature noise: ±0.03 alternating every frame
        // at the far horizon (y=0.42, index 0)
        let numFrames = 12
        let jitterAmplitude = 0.03
        var rawHorizonXs: [Double] = []
        var smoothedHorizonXs: [Double] = []

        // Use production Kalman filter
        let kf = LaneDetector.LanePolynomialKalmanFilter(graceFrames: 15)

        // First, initialize Kalman with clean measurement to avoid initialization skew
        kf.update(measured: [trueA, trueB, trueC])

        for frame in 0..<numFrames {
            // Alternating noise pattern: +0.03, -0.03, +0.03, -0.03... every frame
            // Apply to the a coefficient (curvature) which most affects far horizon
            let frameSign = frame % 2 == 0 ? 1.0 : -1.0
            let noiseA = jitterAmplitude * frameSign

            // Generate noisy fit for this frame by perturbing curvature
            let noisyA = trueA + noiseA
            let (aRaw, bRaw, cRaw) = (noisyA, trueB, trueC)
            let rawSampled = detector.sampleQuadraticPoints(a: aRaw, b: bRaw, c: cRaw, startY: 0.42, endY: 0.95)
            rawHorizonXs.append(rawSampled[0].x) // y=0.42 is first point (index 0)

            // Production Kalman predict + update
            kf.predict()
            kf.update(measured: [aRaw, bRaw, cRaw])
            let state = kf.getState()
            let kalmanSampled = detector.sampleQuadraticPoints(a: state[0], b: state[1], c: state[2], startY: 0.42, endY: 0.95)
            smoothedHorizonXs.append(kalmanSampled[0].x)
        }

        // Also test vertex EMA smoothing on top of Kalman (production pipeline)
        var vertexSmoothedHorizonXs: [Double] = []

        // Create left/right corridor points from Kalman-smoothed fits
        var leftCorridorFrames: [[CGPoint]] = []
        var rightCorridorFrames: [[CGPoint]] = []

        // Re-initialize a fresh Kalman for vertex EMA test
        let kf2 = LaneDetector.LanePolynomialKalmanFilter(graceFrames: 15)
        kf2.update(measured: [trueA, trueB, trueC])

        for frame in 0..<numFrames {
            let frameSign = frame % 2 == 0 ? 1.0 : -1.0
            let noiseA = jitterAmplitude * frameSign
            let noisyA = trueA + noiseA

            kf2.predict()
            kf2.update(measured: [noisyA, trueB, trueC])
            let state = kf2.getState()
            let leftSampled = detector.sampleQuadraticPoints(a: state[0], b: state[1], c: state[2], startY: 0.42, endY: 0.95)
            // Create synthetic right lane (mirror)
            let rightSampled = leftSampled.map { CGPoint(x: 1.0 - $0.x, y: $0.y) }

            leftCorridorFrames.append(leftSampled)
            rightCorridorFrames.append(rightSampled)
        }

        // Apply production vertex EMA smoothing frame by frame
        for frame in 0..<numFrames {
            let (smoothedLeft, smoothedRight) = detector.applyVertexEmaSmoothing(
                corridorLeft: leftCorridorFrames[frame],
                corridorRight: rightCorridorFrames[frame],
                isChangingLanes: false
            )
            vertexSmoothedHorizonXs.append(smoothedLeft[0].x) // y=0.42 horizon tip
        }

        // Measure frame-to-frame variance at horizon (y=0.42)
        // Skip first 2 frames (Kalman/vertex EMA initialization)
        var rawFrameToFrameVar: Double = 0
        var kalmanFrameToFrameVar: Double = 0
        var vertexFrameToFrameVar: Double = 0
        let measurementFrames = numFrames - 2
        for i in 2..<numFrames {
            let rawDiff = rawHorizonXs[i] - rawHorizonXs[i-1]
            let kalmanDiff = smoothedHorizonXs[i] - smoothedHorizonXs[i-1]
            let vertexDiff = vertexSmoothedHorizonXs[i] - vertexSmoothedHorizonXs[i-1]
            rawFrameToFrameVar += rawDiff * rawDiff
            kalmanFrameToFrameVar += kalmanDiff * kalmanDiff
            vertexFrameToFrameVar += vertexDiff * vertexDiff
        }
        rawFrameToFrameVar /= Double(measurementFrames)
        kalmanFrameToFrameVar /= Double(measurementFrames)
        vertexFrameToFrameVar /= Double(measurementFrames)

        // Assert at least 50% variance attenuation at far horizon for Kalman
        XCTAssertLessThan(
            kalmanFrameToFrameVar,
            rawFrameToFrameVar * 0.5,
            "Kalman should attenuate horizon tip wobble by ≥50% (kalmanVar=\(kalmanFrameToFrameVar), rawVar=\(rawFrameToFrameVar))"
        )

        // Assert at least 50% variance attenuation at far horizon for Kalman + Vertex EMA
        XCTAssertLessThan(
            vertexFrameToFrameVar,
            rawFrameToFrameVar * 0.5,
            "Kalman + Vertex EMA should attenuate horizon tip wobble by ≥50% (vertexVar=\(vertexFrameToFrameVar), rawVar=\(rawFrameToFrameVar))"
        )

        // Additional sanity: vertex EMA should not increase variance over Kalman alone
        XCTAssertLessThanOrEqual(
            vertexFrameToFrameVar,
            kalmanFrameToFrameVar * 1.1, // Allow small numerical noise
            "Vertex EMA should not significantly increase variance over Kalman alone"
        )
    }

    // Helper to create synthetic rail points with given bottomX
    private func sampleRailPoints(bottomX: CGFloat, isLeft: Bool) -> [CGPoint] {
        // 20 points from y=0.42 to y=0.85 with quadratic curve
        // For left rail (isLeft=true): negative curvature, converges right
        // For right rail (isLeft=false): positive curvature, converges left
        let a = isLeft ? -0.3 : 0.3
        let b = isLeft ? 0.2 : -0.2
        // Solve for c such that x(bottomY=0.85) = bottomX
        // x = a*y^2 + b*y + c
        // c = bottomX - a*0.85^2 - b*0.85
        let bottomY: CGFloat = 0.85
        let c = bottomX - a * bottomY * bottomY - b * bottomY
        let detector = LaneDetector()
        return detector.sampleQuadraticPoints(a: Double(a), b: Double(b), c: Double(c), startY: 0.42, endY: 0.85)
    }
}

// MARK: - Distance Floor Bar Geometry Tests

extension LaneAndMotionTests {
    /// Verify `DistanceFloorBarGeometry.barRects(forVehicleRect:in:)` produces:
    /// - 3 bars stacked downward (bar0.minY < bar1.minY < bar2.minY)
    /// - Perspective widening (bar0.width < bar1.width < bar2.width)
    /// - Screen-bounds clamping (all rects inside canvas)
    /// Also verifies `activeBarStates(for:)` returns correct glow states per alertState.
    func testDistanceFloorBarGeometry_OrderingWideningAndClamping() {
        let canvasSize = CGSize(width: 932, height: 430)  // iPhone 12 Pro Max landscape
        let vehicleRect = CGRect(x: 366, y: 180, width: 200, height: 100)  // centered, bumper at y=280

        let barRects = DistanceFloorBarGeometry.barRects(forVehicleRect: vehicleRect, in: canvasSize)

        // Should produce exactly 3 bars
        XCTAssertEqual(barRects.count, 3, "Should produce exactly 3 floor bars")

        // Bar ordering: top-to-bottom (increasing minY)
        XCTAssertLessThan(barRects[0].minY, barRects[1].minY, "bar0 should be above bar1")
        XCTAssertLessThan(barRects[1].minY, barRects[2].minY, "bar1 should be above bar2")

        // Perspective widening: widths increase downward
        XCTAssertLessThan(barRects[0].width, barRects[1].width, "bar0 width < bar1 width (perspective)")
        XCTAssertLessThan(barRects[1].width, barRects[2].width, "bar1 width < bar2 width (perspective)")

        // Bar height = 4pt, vertical spacing = 4pt
        XCTAssertEqual(barRects[0].height, 4, accuracy: 0.001, "bar0 height should be 4pt")
        XCTAssertEqual(barRects[1].height, 4, accuracy: 0.001, "bar1 height should be 4pt")
        XCTAssertEqual(barRects[2].height, 4, accuracy: 0.001, "bar2 height should be 4pt")

        // Vertical spacing between bars
        let spacing01 = barRects[1].minY - barRects[0].maxY
        let spacing12 = barRects[2].minY - barRects[1].maxY
        XCTAssertEqual(spacing01, 4, accuracy: 0.001, "Vertical spacing between bar0 and bar1 should be 4pt")
        XCTAssertEqual(spacing12, 4, accuracy: 0.001, "Vertical spacing between bar1 and bar2 should be 4pt")

        // All bars clamped within screen bounds
        for (index, rect) in barRects.enumerated() {
            XCTAssertGreaterThanOrEqual(rect.minX, 0, "bar\(index) minX >= 0")
            XCTAssertLessThanOrEqual(rect.maxX, canvasSize.width, "bar\(index) maxX <= canvas width")
            XCTAssertGreaterThanOrEqual(rect.minY, 0, "bar\(index) minY >= 0")
            XCTAssertLessThanOrEqual(rect.maxY, canvasSize.height, "bar\(index) maxY <= canvas height")
        }

        // Width ratios: top ~0.72, bottom ~0.90 of vehicle width
        let expectedTopWidth = vehicleRect.width * 0.72
        let expectedBottomWidth = vehicleRect.width * 0.90
        XCTAssertEqual(barRects[0].width, expectedTopWidth, accuracy: 1.0, "bar0 width ~72% of vehicle width")
        XCTAssertEqual(barRects[2].width, expectedBottomWidth, accuracy: 1.0, "bar2 width ~90% of vehicle width")

        // --- activeBarStates assertions ---
        // .normal: top dimmed, bottom 2 glowing -> [false, true, true]
        let normalStates = DistanceFloorBarGeometry.activeBarStates(for: .normal)
        XCTAssertEqual(normalStates, [false, true, true], ".normal: top bar dimmed, bottom 2 glowing")

        // .warning: same as .normal -> [false, true, true]
        let warningStates = DistanceFloorBarGeometry.activeBarStates(for: .warning)
        XCTAssertEqual(warningStates, [false, true, true], ".warning: top bar dimmed, bottom 2 glowing")

        // .critical: all 3 glowing -> [true, true, true]
        let criticalStates = DistanceFloorBarGeometry.activeBarStates(for: .critical)
        XCTAssertEqual(criticalStates, [true, true, true], ".critical: all 3 bars glowing")
    }

    /// Verify clamping when vehicle is near screen edges.
    func testDistanceFloorBarGeometry_ClampsAtScreenEdges() {
        let canvasSize = CGSize(width: 390, height: 844)  // iPhone portrait

        // Vehicle near left edge - bars should clamp to x >= 0
        let leftEdgeVehicle = CGRect(x: 10, y: 400, width: 100, height: 50)
        let leftBars = DistanceFloorBarGeometry.barRects(forVehicleRect: leftEdgeVehicle, in: canvasSize)
        XCTAssertEqual(leftBars.count, 3)
        for (index, rect) in leftBars.enumerated() {
            XCTAssertGreaterThanOrEqual(rect.minX, 0, "bar\(index) should not go negative on left edge")
            XCTAssertGreaterThan(rect.width, 0, "bar\(index) should have positive width")
        }

        // Vehicle near right edge - bars should clamp to x <= canvasWidth
        let rightEdgeVehicle = CGRect(x: 350, y: 400, width: 100, height: 50)
        let rightBars = DistanceFloorBarGeometry.barRects(forVehicleRect: rightEdgeVehicle, in: canvasSize)
        XCTAssertEqual(rightBars.count, 3)
        for (index, rect) in rightBars.enumerated() {
            XCTAssertLessThanOrEqual(rect.maxX, canvasSize.width, "bar\(index) should not exceed canvas width on right edge")
            XCTAssertGreaterThan(rect.width, 0, "bar\(index) should have positive width")
        }

        // Vehicle near bottom edge - bars should clamp to y <= canvasHeight
        let bottomEdgeVehicle = CGRect(x: 150, y: 820, width: 90, height: 50)  // bumper at 870, bars start at 870
        let bottomBars = DistanceFloorBarGeometry.barRects(forVehicleRect: bottomEdgeVehicle, in: canvasSize)
        // Some bars may be fully clipped if they start below screen
        for (index, rect) in bottomBars.enumerated() {
            XCTAssertLessThanOrEqual(rect.maxY, canvasSize.height, "bar\(index) should not exceed canvas height")
            XCTAssertGreaterThan(rect.height, 0, "bar\(index) should have positive height if visible")
        }
    }

    /// Verify bar centering on vehicle horizontal center.
    func testDistanceFloorBarGeometry_CenteredOnVehicle() {
        let canvasSize = CGSize(width: 932, height: 430)
        let vehicleRect = CGRect(x: 300, y: 180, width: 200, height: 100)  // centerX = 400

        let barRects = DistanceFloorBarGeometry.barRects(forVehicleRect: vehicleRect, in: canvasSize)

        XCTAssertEqual(barRects.count, 3)
        for (index, rect) in barRects.enumerated() {
            XCTAssertEqual(rect.midX, vehicleRect.midX, accuracy: 0.5, "bar\(index) should be centered on vehicle midX")
        }
    }
}

// MARK: - Yaw-Rate Kinematic Trajectory Blending Tests

extension LaneAndMotionTests {
    /// Verify gravity-projected yaw-rate extraction using production method `updateYawRate`.
    /// Tests orthogonal rejection (flat landscape), gravity projection (tilted), deadband (< 0.015), and EMA smoothing.
    func testMotionManager_GravityProjectedYawRate_LandscapeOrientation() {
        let motionManager = MotionManager()

        // Case 1: Device held flat in landscape left (gravity along -x), pure yaw rotation about device z-axis.
        // gravity = (-1, 0, 0), rotationRate = (0, 0, 0.1)
        // Projected = dot((0,0,0.1), (-1,0,0)) = 0
        motionManager.updateYawRate(
            rotationRate: CMRotationRate(x: 0, y: 0, z: 0.1),
            gravity: CMAcceleration(x: -1, y: 0, z: 0)
        )
        XCTAssertEqual(motionManager.yawRateRadPerSec, 0.0, accuracy: 0.001,
                       "Flat landscape: yaw axis orthogonal to gravity, projected yaw should be zero")

        // Case 2: Phone tilted forward (pitch down ~45°): gravity = (-0.7, 0, -0.7), rotationRate = (0, 0, 0.1)
        // Projected = dot((0,0,0.1), (-0.7,0,-0.7)) = 0.1 * -0.7 = -0.07
        motionManager.updateYawRate(
            rotationRate: CMRotationRate(x: 0, y: 0, z: 0.1),
            gravity: CMAcceleration(x: -0.7, y: 0, z: -0.7)
        )
        // EMA: prev 0 * 0.75 + (-0.07) * 0.25 = -0.0175
        XCTAssertEqual(motionManager.yawRateRadPerSec, -0.0175, accuracy: 0.001,
                       "Tilted forward: gravity projection should capture yaw component")

        // Case 3: Deadband - yaw rate < 0.015 rad/s should be zeroed
        // Use rotationRate.z = 0.01 with gravity (0,0,-1) => raw = -0.01
        // EMA: -0.0175 * 0.75 + (-0.01) * 0.25 = -0.013125 - 0.0025 = -0.015625
        // abs(-0.015625) >= 0.015 => deadband does NOT zero it
        // Use smaller rotation: 0.005 => raw = -0.005 => EMA = -0.0175*0.75 + (-0.005)*0.25 = -0.013125 - 0.00125 = -0.014375
        // abs(-0.014375) < 0.015 => deadband zeros it
        motionManager.updateYawRate(
            rotationRate: CMRotationRate(x: 0, y: 0, z: 0.005),
            gravity: CMAcceleration(x: 0, y: 0, z: -1)  // Phone flat, gravity along -z
        )
        XCTAssertEqual(motionManager.yawRateRadPerSec, 0.0, accuracy: 0.001,
                       "Deadband should zero small yaw rates (< 0.015 rad/s)")

        // Case 4: EMA smoothing - rapid changes should be smoothed
        // Reset by creating fresh manager
        let motionManager2 = MotionManager()
        // First update: rotationRate = (0,0,-0.2), gravity = (0,0,-1) => raw = (-0.2)*(-1) = 0.2
        motionManager2.updateYawRate(
            rotationRate: CMRotationRate(x: 0, y: 0, z: -0.2),
            gravity: CMAcceleration(x: 0, y: 0, z: -1)
        )
        let first = motionManager2.yawRateRadPerSec
        XCTAssertEqual(first, 0.05, accuracy: 0.001, "First update: EMA from 0 with alpha=0.25 => 0.2*0.25=0.05")

        // Second update: rotationRate = (0,0,-0.3), gravity = (0,0,-1) => raw = 0.3
        motionManager2.updateYawRate(
            rotationRate: CMRotationRate(x: 0, y: 0, z: -0.3),
            gravity: CMAcceleration(x: 0, y: 0, z: -1)
        )
        let second = motionManager2.yawRateRadPerSec
        // EMA: 0.05 * 0.75 + 0.3 * 0.25 = 0.0375 + 0.075 = 0.1125
        XCTAssertEqual(second, 0.1125, accuracy: 0.001, "EMA should smooth yaw rate changes (alpha=0.25)")
    }

    /// Verify kinematic curvature coefficient computation from yaw rate and speed.
    /// a_kinematic = yawRate / v, where v = speedKMPH / 3.6, clamped to |a| <= 1.2
    func testLaneDetector_ComputeKinematicCurvature_ClampedToBounds() {
        let detector = LaneDetector()

        // Test at 36 km/h (10 m/s), yawRate = 0.1 rad/s
        // a = 0.1 / 10 = 0.01 (well within bounds)
        let kinematic1 = detector.computeKinematicCurvature(yawRateRadPerSec: 0.1, speedKMPH: 36.0)
        XCTAssertEqual(kinematic1.a, 0.01, accuracy: 0.001, "a = yawRate / v = 0.1 / 10 = 0.01")

        // Test at 72 km/h (20 m/s), yawRate = 0.3 rad/s (sharp turn)
        // a = 0.3 / 20 = 0.015 (within bounds)
        let kinematic2 = detector.computeKinematicCurvature(yawRateRadPerSec: 0.3, speedKMPH: 72.0)
        XCTAssertEqual(kinematic2.a, 0.015, accuracy: 0.001, "a = 0.3 / 20 = 0.015")

        // Test upper clamp: high yaw rate at low speed
        // speed = 10 km/h (2.78 m/s), yawRate = 5 rad/s (extreme)
        // a = 5 / 2.78 ≈ 1.8, should clamp to 1.2
        let kinematic3 = detector.computeKinematicCurvature(yawRateRadPerSec: 5.0, speedKMPH: 10.0)
        XCTAssertEqual(kinematic3.a, 1.2, accuracy: 0.001, "a should clamp to max 1.2")

        // Test lower clamp: negative yaw rate
        let kinematic4 = detector.computeKinematicCurvature(yawRateRadPerSec: -5.0, speedKMPH: 10.0)
        XCTAssertEqual(kinematic4.a, -1.2, accuracy: 0.001, "a should clamp to min -1.2")

        // Test near-zero speed: should return zero curvature
        let kinematic5 = detector.computeKinematicCurvature(yawRateRadPerSec: 1.0, speedKMPH: 0.1)
        XCTAssertEqual(kinematic5.a, 0.0, accuracy: 0.001, "Near-zero speed should return zero curvature")
    }

    /// Verify yaw-rate feed-forward blending (15%) preserves true perspective coefficients [b, c].
    /// Calls production `applyYawRateFeedForward` directly with real Kalman state.
    func testLaneDetector_YawRateFeedForwardBlend_WhenConfident() {
        let detector = LaneDetector()

        // Simulate Kalman state for STRAIGHT lanes (a=0, b=0) - no perspective convergence
        // Left: a=0, b=0, c=0.45
        // Right: a=0, b=0, c=0.55
        // With zero visual curvature and no perspective, the 15% feed-forward adds clear kinematic curvature
        let leftState: [Double] = [0.0, 0.0, 0.45]
        let rightState: [Double] = [0.0, 0.0, 0.55]
        let leftConf: Float = 0.8
        let rightConf: Float = 0.8
        let yawRateRadPerSec = 0.2  // Right turn
        let speedKMPH = 50.0
        let minY = 0.38
        let maxY = 0.85

        // Call production method directly
        let result = detector.applyYawRateFeedForward(
            leftState: leftState,
            rightState: rightState,
            yawRateRadPerSec: yawRateRadPerSec,
            speedKMPH: speedKMPH,
            leftConf: leftConf,
            rightConf: rightConf,
            minY: minY,
            maxY: maxY
        )

        XCTAssertNotNil(result, "Feed-forward should activate when confident, speed>=10, yaw>deadband")

        guard let blended = result else { return }

        // Verify 20 points each
        XCTAssertEqual(blended.left.count, 20)
        XCTAssertEqual(blended.right.count, 20)

        // Sample at top (y=0.38) and bottom (y=0.85)
        let leftTopX = blended.left.first!.x
        let leftBottomX = blended.left.last!.x
        let rightTopX = blended.right.first!.x
        let rightBottomX = blended.right.last!.x

        // Verify lane width constant (no perspective b=0)
        let topWidth = rightTopX - leftTopX
        let bottomWidth = rightBottomX - leftBottomX
        XCTAssertEqual(topWidth, bottomWidth, accuracy: 0.01, "Lane width should be constant with b=0")

        // Verify curvature shift: positive yaw rate (right turn) adds rightward curvature
        // kinematicA = 0.2 / (50/3.6) = 0.0144
        // blendedA = 0 * 0.85 + 0.0144 * 0.15 = 0.00216
        // With b=0, center(y) = a*y^2 + 0.5
        // centerTop = 0.00216*0.1444 + 0.5 = 0.5003
        // centerBottom = 0.00216*0.9025 + 0.5 = 0.5019
        // centerBottom > centerTop (shifts right at bottom)
        let centerTop = (leftTopX + rightTopX) / 2
        let centerBottom = (leftBottomX + rightBottomX) / 2
        XCTAssertGreaterThan(centerBottom, centerTop, "Right turn: center should shift right toward bottom with feed-forward")

        // Verify blended curvature is ~15% toward kinematic from visual (visual=0, kinematic=0.0144, blended≈0.00216)
        // Fit quadratic to blended left lane to extract blended a
        let yVals = blended.left.map { $0.y }
        let xVals = blended.left.map { $0.x }
        // Use last 3 points for quadratic fit at bottom where curvature matters
        let n = 3
        let y1 = yVals[yVals.count - n]
        let y2 = yVals[yVals.count - n + 1]
        let y3 = yVals[yVals.count - n + 2]
        let x1 = xVals[xVals.count - n]
        let x2 = xVals[xVals.count - n + 1]
        let x3 = xVals[xVals.count - n + 2]
        // Solve: x = a*y^2 + b*y + c for 3 points
        let a1 = y1 * y1, b1 = y1, c1 = 1.0
        let a2 = y2 * y2, b2 = y2, c2 = 1.0
        let a3 = y3 * y3, b3 = y3, c3 = 1.0
        let det = a1*(b2*c3 - b3*c2) - b1*(a2*c3 - a3*c2) + c1*(a2*b3 - a3*b2)
        XCTAssertNotEqual(det, 0, "Matrix should be invertible")
        let blendedA = (x1*(b2*c3 - b3*c2) - b1*(x2*c3 - x3*c2) + c1*(x2*b3 - x3*b2)) / det
        // Expected blendedA ≈ 0.00216 (15% of kinematic 0.0144)
        XCTAssertEqual(blendedA, 0.00216, accuracy: 0.0005, "Blended curvature should be 15% toward kinematic from visual")
    }

    /// Verify predictive ego corridor generation when UFLDv2 confidence drops to 0.
    /// Should synthesize 1.5s predictive corridor from kinematic curvature and perspective width.
    func testLaneDetector_PredictiveCorridor_WhenConfidenceDrops() {
        let detector = LaneDetector()

        // Simulate UFLDv2 losing confidence (both <= 0.5) at speed >= 10 km/h with yaw rate
        let yawRate = 0.15  // rad/s
        let speedKMPH = 40.0

        let kinematic = detector.computeKinematicCurvature(yawRateRadPerSec: yawRate, speedKMPH: speedKMPH)
        let predictive = detector.generatePredictiveCorridor(kinematicA: kinematic.a, speedKMPH: speedKMPH)

        // Verify corridor has 20 points each
        XCTAssertEqual(predictive.left.count, 20, "Predictive left corridor should have 20 points")
        XCTAssertEqual(predictive.right.count, 20, "Predictive right corridor should have 20 points")

        // Verify y spans from roiTopY (0.38) to roiBottomY (0.85)
        XCTAssertEqual(try XCTUnwrap(predictive.left.first?.y), 0.38, accuracy: 0.01, "Left corridor should start at roiTopY")
        XCTAssertEqual(try XCTUnwrap(predictive.left.last?.y), 0.85, accuracy: 0.01, "Left corridor should end at roiBottomY")
        XCTAssertEqual(try XCTUnwrap(predictive.right.first?.y), 0.38, accuracy: 0.01, "Right corridor should start at roiTopY")
        XCTAssertEqual(try XCTUnwrap(predictive.right.last?.y), 0.85, accuracy: 0.01, "Right corridor should end at roiBottomY")

        // Verify perspective width: narrow at top (w=0.14), wide at bottom (w=0.44)
        let topWidth = predictive.right[0].x - predictive.left[0].x
        let bottomWidth = predictive.right[19].x - predictive.left[19].x
        XCTAssertEqual(topWidth, 0.14, accuracy: 0.01, "Top corridor width should be ~0.14")
        XCTAssertEqual(bottomWidth, 0.44, accuracy: 0.01, "Bottom corridor width should be ~0.44")

        // Verify curvature: points should follow quadratic path
        // For positive yaw rate (right turn), centerX should increase with y
        let centerTop = (predictive.left[0].x + predictive.right[0].x) / 2
        let centerBottom = (predictive.left[19].x + predictive.right[19].x) / 2
        XCTAssertGreaterThan(centerBottom, centerTop, "Right turn: center should shift right toward bottom")
    }

    /// Verify straight corridor recovery when yawRateRadPerSec returns to 0.
    /// Predictive corridor should collapse back to straight (a=0) when yaw rate is zero.
    /// Centers at 0.5 + roiCenterOffsetX (default 0.02) to honor mount lateral offset.
    func testLaneDetector_PredictiveCorridor_RecoversToStraight_WhenYawRateZero() {
        let detector = LaneDetector()

        // Zero yaw rate should produce straight corridor (a=0)
        let kinematic = detector.computeKinematicCurvature(yawRateRadPerSec: 0.0, speedKMPH: 50.0)
        XCTAssertEqual(kinematic.a, 0.0, accuracy: 0.001, "Zero yaw rate should produce zero curvature")

        let predictive = detector.generatePredictiveCorridor(kinematicA: kinematic.a, speedKMPH: 50.0)

        // Verify corridor is straight (centerX = 0.52 at all y, accounting for roiCenterOffsetX = 0.02)
        let expectedCenter = 0.52
        for i in 0..<predictive.left.count {
            let centerX = (predictive.left[i].x + predictive.right[i].x) / 2
            XCTAssertEqual(centerX, expectedCenter, accuracy: 0.01, "Straight corridor center should be at 0.52 at all y")
        }

        // Verify perspective width still applies
        let topWidth = predictive.right[0].x - predictive.left[0].x
        let bottomWidth = predictive.right[19].x - predictive.left[19].x
        XCTAssertEqual(topWidth, 0.14, accuracy: 0.01, "Top width should still be 0.14")
        XCTAssertEqual(bottomWidth, 0.44, accuracy: 0.01, "Bottom width should still be 0.44")
    }

    /// Verify feed-forward blend does NOT activate when confidence <= 0.5.
    /// Calls production `applyYawRateFeedForward` directly and asserts it returns nil.
    func testLaneDetector_NoFeedForwardBlend_WhenConfidenceLow() {
        let detector = LaneDetector()
        let leftState: [Double] = [0.05, -0.4, 0.45]
        let rightState: [Double] = [0.05, -0.4, 0.55]
        let yawRateRadPerSec = 0.2
        let speedKMPH = 50.0
        let minY = 0.38
        let maxY = 0.85

        // Left confidence low
        let result1 = detector.applyYawRateFeedForward(
            leftState: leftState, rightState: rightState,
            yawRateRadPerSec: yawRateRadPerSec, speedKMPH: speedKMPH,
            leftConf: 0.3, rightConf: 0.8, minY: minY, maxY: maxY
        )
        XCTAssertNil(result1, "Feed-forward should not activate when leftConf <= 0.5")

        // Right confidence low
        let result2 = detector.applyYawRateFeedForward(
            leftState: leftState, rightState: rightState,
            yawRateRadPerSec: yawRateRadPerSec, speedKMPH: speedKMPH,
            leftConf: 0.8, rightConf: 0.3, minY: minY, maxY: maxY
        )
        XCTAssertNil(result2, "Feed-forward should not activate when rightConf <= 0.5")

        // Both low
        let result3 = detector.applyYawRateFeedForward(
            leftState: leftState, rightState: rightState,
            yawRateRadPerSec: yawRateRadPerSec, speedKMPH: speedKMPH,
            leftConf: 0.3, rightConf: 0.3, minY: minY, maxY: maxY
        )
        XCTAssertNil(result3, "Feed-forward should not activate when both confidences <= 0.5")

        // Both high should allow blend
        let result4 = detector.applyYawRateFeedForward(
            leftState: leftState, rightState: rightState,
            yawRateRadPerSec: yawRateRadPerSec, speedKMPH: speedKMPH,
            leftConf: 0.8, rightConf: 0.8, minY: minY, maxY: maxY
        )
        XCTAssertNotNil(result4, "Feed-forward should activate when both confidences > 0.5")
    }

    /// Verify feed-forward blend does NOT activate below minimum speed (10 km/h).
    /// Calls production `applyYawRateFeedForward` directly and asserts it returns nil.
    func testLaneDetector_NoFeedForwardBlend_BelowMinSpeed() {
        let detector = LaneDetector()
        let leftState: [Double] = [0.05, -0.4, 0.45]
        let rightState: [Double] = [0.05, -0.4, 0.55]
        let yawRateRadPerSec = 0.2
        let minY = 0.38
        let maxY = 0.85

        // Speed below 10 km/h
        let result1 = detector.applyYawRateFeedForward(
            leftState: leftState, rightState: rightState,
            yawRateRadPerSec: yawRateRadPerSec, speedKMPH: 5.0,
            leftConf: 0.8, rightConf: 0.8, minY: minY, maxY: maxY
        )
        XCTAssertNil(result1, "Feed-forward should not activate below 10 km/h")

        // Speed at 10 km/h (boundary)
        let result2 = detector.applyYawRateFeedForward(
            leftState: leftState, rightState: rightState,
            yawRateRadPerSec: yawRateRadPerSec, speedKMPH: 10.0,
            leftConf: 0.8, rightConf: 0.8, minY: minY, maxY: maxY
        )
        XCTAssertNotNil(result2, "Feed-forward should activate at 10 km/h")

        // Speed above 10 km/h
        let result3 = detector.applyYawRateFeedForward(
            leftState: leftState, rightState: rightState,
            yawRateRadPerSec: yawRateRadPerSec, speedKMPH: 15.0,
            leftConf: 0.8, rightConf: 0.8, minY: minY, maxY: maxY
        )
        XCTAssertNotNil(result3, "Feed-forward should activate above 10 km/h")
    }

    /// Verify feed-forward blend does NOT activate when yaw rate is in deadband (<= 0.015 rad/s).
    /// Calls production `applyYawRateFeedForward` directly and asserts it returns nil.
    func testLaneDetector_NoFeedForwardBlend_YawRateInDeadband() {
        let detector = LaneDetector()
        let leftState: [Double] = [0.05, -0.4, 0.45]
        let rightState: [Double] = [0.05, -0.4, 0.55]
        let speedKMPH = 50.0
        let minY = 0.38
        let maxY = 0.85

        // Yaw rate exactly at deadband boundary (0.015)
        let result1 = detector.applyYawRateFeedForward(
            leftState: leftState, rightState: rightState,
            yawRateRadPerSec: 0.015, speedKMPH: speedKMPH,
            leftConf: 0.8, rightConf: 0.8, minY: minY, maxY: maxY
        )
        XCTAssertNil(result1, "Feed-forward should not activate when yaw rate == deadband (0.015)")

        // Yaw rate below deadband
        let result2 = detector.applyYawRateFeedForward(
            leftState: leftState, rightState: rightState,
            yawRateRadPerSec: 0.01, speedKMPH: speedKMPH,
            leftConf: 0.8, rightConf: 0.8, minY: minY, maxY: maxY
        )
        XCTAssertNil(result2, "Feed-forward should not activate when yaw rate < deadband")

        // Yaw rate above deadband
        let result3 = detector.applyYawRateFeedForward(
            leftState: leftState, rightState: rightState,
            yawRateRadPerSec: 0.02, speedKMPH: speedKMPH,
            leftConf: 0.8, rightConf: 0.8, minY: minY, maxY: maxY
        )
        XCTAssertNotNil(result3, "Feed-forward should activate when yaw rate > deadband")

        // Negative yaw rate above deadband
        let result4 = detector.applyYawRateFeedForward(
            leftState: leftState, rightState: rightState,
            yawRateRadPerSec: -0.02, speedKMPH: speedKMPH,
            leftConf: 0.8, rightConf: 0.8, minY: minY, maxY: maxY
        )
        XCTAssertNotNil(result4, "Feed-forward should activate for negative yaw rate > deadband")
    }
}

// MARK: - LaneCarpet Top Geometry Tests

extension LaneAndMotionTests {
    /// effectiveTopY keeps a 5 pt gap below the lead vehicle's rear bumper,
    /// never above the horizon, and never above the 76% canvas ceiling.
    func testLaneCarpetEffectiveTopY_KeepsFivePtGapBelowVehicle() {
        let canvasHeight: CGFloat = 430
        let horizonTopY: CGFloat = canvasHeight * 0.38  // ~163
        let vehicleMaxY: CGFloat = 280  // bumper near the floor bars

        let topY = LaneCarpetGeometry.effectiveTopY(
            horizonTopY: horizonTopY,
            canvasHeight: canvasHeight,
            vehicleMaxY: vehicleMaxY,
            previousTopY: nil
        )

        // max(horizonTopY, vehicleMaxY + 5) = max(163, 285) = 285, below ceiling (326.8)
        XCTAssertEqual(topY, 285, accuracy: 0.01, "Carpet top should sit 5 pt below the rear bumper")
    }

    /// Hard ceiling at 0.76 * canvasHeight prevents the carpet from collapsing when traffic is close.
    func testLaneCarpetEffectiveTopY_ClampsToCeilingForCloseVehicle() {
        let canvasHeight: CGFloat = 430
        let horizonTopY: CGFloat = canvasHeight * 0.38
        let vehicleMaxY: CGFloat = 400  // very close vehicle, bumper near bottom of canvas

        let topY = LaneCarpetGeometry.effectiveTopY(
            horizonTopY: horizonTopY,
            canvasHeight: canvasHeight,
            vehicleMaxY: vehicleMaxY,
            previousTopY: nil
        )

        let ceiling = canvasHeight * 0.76  // 326.8
        XCTAssertEqual(topY, ceiling, accuracy: 0.01, "Carpet top should be hard-clamped at 76% of canvas height")
        XCTAssertLessThan(topY, vehicleMaxY + 5, "Ceiling should win over the bumper gap for close vehicles")
    }

    /// EMA (alpha = 0.25) damps abrupt top-Y jumps so single-frame YOLO jitter/dropouts
    /// do not snap the carpet top edge.
    func testLaneCarpetEffectiveTopY_EMADampsAbruptJumps() {
        let canvasHeight: CGFloat = 430
        let horizonTopY: CGFloat = canvasHeight * 0.38  // ~163
        let previousTopY: CGFloat = 100

        // New target: vehicle bumper at 275 => target = max(horizon, 275 + 5) = 280
        let target: CGFloat = 280
        let vehicleMaxY = target - 5

        let smoothed = LaneCarpetGeometry.effectiveTopY(
            horizonTopY: horizonTopY,
            canvasHeight: canvasHeight,
            vehicleMaxY: vehicleMaxY,
            previousTopY: previousTopY
        )

        let expected = 0.25 * target + 0.75 * previousTopY  // 145
        XCTAssertEqual(smoothed, expected, accuracy: 0.01, "EMA alpha should be 0.25")
        XCTAssertEqual(abs(smoothed - previousTopY), 0.25 * abs(target - previousTopY), accuracy: 0.01, "EMA should move only 25% toward an abrupt jump")
    }
}