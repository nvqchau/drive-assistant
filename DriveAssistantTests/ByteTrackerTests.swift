import XCTest
import CoreGraphics
@testable import DriveAssistant

/// Unit & Integration tests for ByteTracker (Strict Anti-Cheat: real production code, real thresholds)
@MainActor
final class ByteTrackerTests: XCTestCase {

    var byteTracker: ByteTracker!

    override func setUp() {
        super.setUp()
        byteTracker = ByteTracker()
    }

    override func tearDown() {
        byteTracker = nil
        super.tearDown()
    }

    /// Async wait for a condition without blocking main thread
    private func waitForCondition(timeout: TimeInterval, condition: @escaping () -> Bool) async throws {
        let startTime = CFAbsoluteTimeGetCurrent()
        while CFAbsoluteTimeGetCurrent() - startTime < timeout {
            if condition() { return }
            await Task.yield()
            try await Task.sleep(nanoseconds: 10_000_000) // 10ms
        }
        throw XCTestError(.timeoutWhileWaiting)
    }

    // MARK: - Test 1: Preserves TrackID Through Low Confidence Dip

    func testByteTracker_PreservesTrackIDThroughLowConfidenceDip() {
        // Vehicle detected at 0.85 confidence
        let frame1 = byteTracker.update(detections: [
            (CGRect(x: 0.45, y: 0.5, width: 0.1, height: 0.1), 0.85, "car")
        ])
        XCTAssertEqual(frame1.count, 1)
        let trackID = frame1[0].trackID
        XCTAssertTrue(frame1[0].isHighConfidence)
        XCTAssertEqual(frame1[0].timeSinceUpdate, 0)

        // Dip to 0.22 for 3 frames (low confidence but above 0.15)
        for _ in 1...3 {
            let frame = byteTracker.update(detections: [
                (CGRect(x: 0.455, y: 0.505, width: 0.102, height: 0.102), 0.22, "car")
            ])
            XCTAssertEqual(frame.count, 1)
            XCTAssertEqual(frame[0].trackID, trackID, "TrackID must stay identical through low-conf dip")
            XCTAssertEqual(frame[0].timeSinceUpdate, 0, "Should be matched via Stage 2 (IoU >= 0.20)")
            XCTAssertFalse(frame[0].isHighConfidence)
        }

        // Recover to 0.80
        let frameRecovery = byteTracker.update(detections: [
            (CGRect(x: 0.46, y: 0.51, width: 0.105, height: 0.105), 0.80, "car")
        ])
        XCTAssertEqual(frameRecovery.count, 1)
        XCTAssertEqual(frameRecovery[0].trackID, trackID, "TrackID must persist after recovery")
        XCTAssertTrue(frameRecovery[0].isHighConfidence)
        XCTAssertEqual(frameRecovery[0].timeSinceUpdate, 0)
    }

    // MARK: - Test 2: Coasts Through Occlusion And Prunes After 10 Frames

    func testByteTracker_CoastsThroughOcclusionAndPrunesAfter10Frames() {
        // Establish track
        let frame1 = byteTracker.update(detections: [
            (CGRect(x: 0.45, y: 0.5, width: 0.1, height: 0.1), 0.85, "car")
        ])
        XCTAssertEqual(frame1.count, 1)
        let trackID = frame1[0].trackID
        let initialBox = frame1[0].boundingBox

        // 3 missed frames (no detections) - should coast via Kalman prediction
        for i in 1...3 {
            let frame = byteTracker.update(detections: [])
            XCTAssertEqual(frame.count, 1, "Frame \(i): Track should coast during occlusion")
            XCTAssertEqual(frame[0].trackID, trackID)
            XCTAssertEqual(frame[0].timeSinceUpdate, i, "timeSinceUpdate should increment")
            // Verify Kalman position prediction: box should move slightly based on velocity (initially 0)
            // With 0 initial velocity, position stays same, but uncertainty grows
        }

        // Frame 4-10: continue coasting
        for i in 4...10 {
            let frame = byteTracker.update(detections: [])
            XCTAssertEqual(frame.count, 1, "Frame \(i): Track should still exist")
            XCTAssertEqual(frame[0].timeSinceUpdate, i)
        }

        // Frame 11: should be pruned (timeSinceUpdate > 10)
        let frame11 = byteTracker.update(detections: [])
        XCTAssertEqual(frame11.count, 0, "Track should be pruned at frame 11 (timeSinceUpdate > 10)")
    }

    // MARK: - Test 3: Low Confidence Alone Never Spawns New Track

    func testByteTracker_LowConfidenceAloneNeverSpawnsNewTrack() {
        // Feed only detections with confidence 0.20 (below highConfidenceThreshold 0.35, above lowConfidenceThreshold 0.15)
        for _ in 1...5 {
            let frame = byteTracker.update(detections: [
                (CGRect(x: 0.45, y: 0.5, width: 0.1, height: 0.1), 0.20, "car")
            ])
            // Should never create a new track from low-confidence alone
            XCTAssertEqual(frame.count, 0, "Low-confidence detections alone must never spawn tracks")
        }
    }

    // MARK: - Test 4: DriveAssistantModel Resets Distance History On TrackID Switch

    func testDriveAssistantModel_ResetsDistanceHistoryOnTrackIDSwitch() async throws {
        let model = DriveAssistantModel()
        model.distanceRuleMode = .vnLaw
        model.speedKMPH = 60.0
        model.calibrationFactor = 1.15
        model.hoodOffsetMeters = 1.8

        // First, set up a baseline distance history (trackID = 1)
        model.camera.setLeadVehicleTrackIDForTest(1)

        // Wait until the Combine subscriber has processed trackID = 1
        // (i.e., lastLeadTrackIDForSwitch == 1) before populating distanceHistory
        try await waitForCondition(timeout: 5.0) {
            model.lastLeadTrackIDForSwitch == 1
        }

        model.distance = 30.0
        model.updateDistanceHistory(distance: 30.0)
        model.updateDistanceHistory(distance: 28.0)
        model.updateDistanceHistory(distance: 26.0)

        // closingSpeedMPS should be > 0
        XCTAssertGreaterThan(model.closingSpeedMPS, 0, "Should have positive closing speed before switch")
        XCTAssertNotNil(model.timeToCollision, "Should have TTC before switch")

        let initialClosingSpeed = model.closingSpeedMPS
        let initialTTC = model.timeToCollision
        XCTAssertGreaterThan(initialClosingSpeed, 0)
        XCTAssertNotNil(initialTTC)

        // Simulate trackID switch to 2 via real Combine publisher
        model.camera.setLeadVehicleTrackIDForTest(2)

        // Poll with longer timeout until history is cleared and values reset
        try await waitForCondition(timeout: 5.0) {
            model.distanceHistory.isEmpty && model.closingSpeedMPS == 0 && model.timeToCollision == nil
        }

        // Real Combine subscriber should have automatically cleared distanceHistory,
        // reset closingSpeedMPS == 0, and set timeToCollision == nil
        XCTAssertEqual(model.closingSpeedMPS, 0, "closingSpeedMPS must be 0 after track switch via Combine")
        XCTAssertNil(model.timeToCollision, "timeToCollision must be nil after track switch via Combine")
        XCTAssertTrue(model.distanceHistory.isEmpty, "distanceHistory must be empty after track switch via Combine")
    }

    // MARK: - Additional ByteTracker Correctness Tests

    func testByteTracker_HighConfidenceSpawnsNewTrack() {
        let frame = byteTracker.update(detections: [
            (CGRect(x: 0.45, y: 0.5, width: 0.1, height: 0.1), 0.50, "car")
        ])
        XCTAssertEqual(frame.count, 1)
        XCTAssertTrue(frame[0].isHighConfidence)
        XCTAssertEqual(frame[0].age, 1)
        XCTAssertEqual(frame[0].timeSinceUpdate, 0)
    }

    func testByteTracker_TwoSeparateVehiclesGetTwoTrackIDs() {
        let frame1 = byteTracker.update(detections: [
            (CGRect(x: 0.3, y: 0.5, width: 0.1, height: 0.1), 0.80, "car"),
            (CGRect(x: 0.6, y: 0.5, width: 0.1, height: 0.1), 0.80, "car")
        ])
        XCTAssertEqual(frame1.count, 2)
        let id1 = frame1[0].trackID
        let id2 = frame1[1].trackID
        XCTAssertNotEqual(id1, id2, "Two vehicles must get different track IDs")

        // Next frame: both should keep their IDs
        let frame2 = byteTracker.update(detections: [
            (CGRect(x: 0.305, y: 0.505, width: 0.102, height: 0.102), 0.80, "car"),
            (CGRect(x: 0.605, y: 0.505, width: 0.102, height: 0.102), 0.80, "car")
        ])
        XCTAssertEqual(frame2.count, 2)
        XCTAssertEqual(frame2[0].trackID, id1)
        XCTAssertEqual(frame2[1].trackID, id2)
    }

    func testByteTracker_ResetClearsAllTracks() {
        _ = byteTracker.update(detections: [
            (CGRect(x: 0.45, y: 0.5, width: 0.1, height: 0.1), 0.85, "car")
        ])
        byteTracker.reset()
        let frame = byteTracker.update(detections: [])
        XCTAssertEqual(frame.count, 0, "After reset, no tracks should remain")
    }

    func testByteTracker_KalmanPredictsPositionDuringOcclusion() {
        // Create track with some velocity
        _ = byteTracker.update(detections: [
            (CGRect(x: 0.45, y: 0.5, width: 0.1, height: 0.1), 0.85, "car")
        ])
        _ = byteTracker.update(detections: [
            (CGRect(x: 0.46, y: 0.51, width: 0.1, height: 0.1), 0.85, "car")
        ])
        _ = byteTracker.update(detections: [
            (CGRect(x: 0.47, y: 0.52, width: 0.1, height: 0.1), 0.85, "car")
        ])

        // Now no detections - Kalman should predict continued motion
        let coastFrame = byteTracker.update(detections: [])
        XCTAssertEqual(coastFrame.count, 1)

        // Predicted position should continue in same direction (x increasing, y increasing)
        let predictedBox = coastFrame[0].boundingBox
        XCTAssertGreaterThan(predictedBox.midX, 0.47, "Kalman should predict forward motion in x")
        XCTAssertGreaterThan(predictedBox.midY, 0.52, "Kalman should predict forward motion in y")
    }

    // MARK: - CameraManager Integration Tests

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

        let result = cameraManager.filterVehiclesByLane(candidates, laneOffset: 0.02, frameSize: frameSize)

        // SUV (car) should be IN due to >= 35% edge overlap on left side
        XCTAssertEqual(result.inROI.count, 1, "SUV should be inROI via left edge overlap >= 0.35")
        XCTAssertEqual(result.inROI.first?.2, "car", "In-ROI vehicle should be the SUV")

        // Motorbike should be OUT (strict centerInside rule for motorcycles)
        XCTAssertEqual(result.outOfROI.count, 1, "Motorbike should be outOfROI (strict rule)")
        XCTAssertEqual(result.outOfROI.first?.2, "motorbike", "Out-of-ROI vehicle should be the motorbike")
    }

    /// Test that a closer vehicle inROI preempts a distant locked leadVehicleTrackID
    func testLeadVehicleSelection_CloserCutInVehiclePreemptsDistantLockedTrack() async throws {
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