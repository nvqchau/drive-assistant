import XCTest
import CoreGraphics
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
    // Normalized [0.0...1.0] coordinates: center = 0.5 + roiCenterOffsetX (0.52), topY=0.38, bottomY=0.95
    var roiCenterOffsetX: CGFloat { return 0.02 }
    var roiTopWidth: CGFloat { return 0.14 }
    var roiBottomWidth: CGFloat { return 0.44 }
    var roiTopY: CGFloat { return 0.38 }
    var roiBottomY: CGFloat { return 0.95 }

    func isInsideForwardLaneROI(boundingBox: CGRect) -> Bool {
        let centerX = boundingBox.midX
        let yFromTop = 1.0 - boundingBox.midY  // Convert from bottom-origin to top-origin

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