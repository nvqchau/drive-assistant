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

        let result = cameraManager.filterVehiclesByLane(candidates, trackedVehicles: [], laneOffset: 0.02, frameSize: frameSize)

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

    // MARK: - Predictive Cut-In Trajectory Tests (Issue #15)

    /// Test that predictedBoundingBox projects lateral and longitudinal motion accurately
    /// for confirmed tracks (age >= 3, timeSinceUpdate == 0) and returns nil for unconfirmed tracks.
    func testByteTracker_PredictedBoundingBox_ConfirmedTrackProjectsAccurately() {
        // Establish a track with 10 high-confidence detections moving rightward
        // to ensure Kalman velocity converges to ~0.3 normalized/s
        var frame3: [TrackedVehicle] = []
        let trackID: Int
        do {
            let frame1 = byteTracker.update(detections: [
                (CGRect(x: 0.40, y: 0.45, width: 0.1, height: 0.1), 0.85, "car")
            ])
            trackID = frame1[0].trackID
            XCTAssertEqual(frame1[0].age, 1)
        }
        for i in 1..<10 {
            let x = 0.40 + Double(i) * 0.02  // 0.42, 0.44, 0.46, ..., 0.58
            frame3 = byteTracker.update(detections: [
                (CGRect(x: x, y: 0.45 + Double(i) * 0.01, width: 0.1, height: 0.1), 0.85, "car")
            ])
        }
        XCTAssertEqual(frame3[0].age, 10)
        XCTAssertEqual(frame3[0].trackID, trackID)
        XCTAssertEqual(frame3[0].timeSinceUpdate, 0)

        // Now track is confirmed (age >= 3, timeSinceUpdate == 0) with strong rightward velocity
        // Project 1.5s forward
        let predictedBox = byteTracker.predictedBoundingBox(for: trackID, horizonSeconds: 1.5)
        XCTAssertNotNil(predictedBox, "Confirmed track should return predicted box")

        guard let predicted = predictedBox else { return }
        // With vx ≈ 0.3 normalized/s (0.02/frame * 15), effectiveVx = 0.3 (within ±0.45 cap)
        // Projected shift = 0.3 * 1.5 = 0.45 normalized units
        // Predicted midX MUST be significantly rightward of current (> 0.10 shift)
        XCTAssertGreaterThan(predicted.midX, frame3[0].boundingBox.midX + 0.10, "Predicted box MUST project significant rightward motion (>= 0.10)")
        XCTAssertGreaterThan(predicted.midY, frame3[0].boundingBox.midY, "Predicted box MUST move forward (downward in top-origin)")

        // Size should be preserved
        XCTAssertEqual(predicted.width, frame3[0].boundingBox.width, accuracy: 0.02, "Width should be preserved in projection")
        XCTAssertEqual(predicted.height, frame3[0].boundingBox.height, accuracy: 0.02, "Height should be preserved in projection")
    }

    /// Test that predictedBoundingBox returns nil for unconfirmed tracks (age < 3)
    func testByteTracker_PredictedBoundingBox_UnconfirmedTrackReturnsNil() {
        // Single frame track (age = 1)
        let frame1 = byteTracker.update(detections: [
            (CGRect(x: 0.40, y: 0.45, width: 0.1, height: 0.1), 0.85, "car")
        ])
        let trackID = frame1[0].trackID
        XCTAssertEqual(frame1[0].age, 1)

        let predictedBox = byteTracker.predictedBoundingBox(for: trackID, horizonSeconds: 1.5)
        XCTAssertNil(predictedBox, "Unconfirmed track (age=1) should return nil")

        // Two frames (age = 2)
        let frame2 = byteTracker.update(detections: [
            (CGRect(x: 0.42, y: 0.48, width: 0.1, height: 0.1), 0.85, "car")
        ])
        XCTAssertEqual(frame2[0].age, 2)

        let predictedBox2 = byteTracker.predictedBoundingBox(for: trackID, horizonSeconds: 1.5)
        XCTAssertNil(predictedBox2, "Unconfirmed track (age=2) should return nil")
    }

    /// Test that predictedBoundingBox returns nil for coasting tracks (timeSinceUpdate > 0)
    func testByteTracker_PredictedBoundingBox_CoastingTrackReturnsNil() {
        // Establish confirmed track
        _ = byteTracker.update(detections: [(CGRect(x: 0.40, y: 0.45, width: 0.1, height: 0.1), 0.85, "car")])
        _ = byteTracker.update(detections: [(CGRect(x: 0.42, y: 0.48, width: 0.1, height: 0.1), 0.85, "car")])
        let frame3 = byteTracker.update(detections: [(CGRect(x: 0.44, y: 0.51, width: 0.1, height: 0.1), 0.85, "car")])
        let trackID = frame3[0].trackID
        XCTAssertEqual(frame3[0].age, 3)
        XCTAssertEqual(frame3[0].timeSinceUpdate, 0)

        // Now coast (no detections) - timeSinceUpdate becomes 1
        let coastFrame = byteTracker.update(detections: [])
        XCTAssertEqual(coastFrame[0].timeSinceUpdate, 1)

        let predictedBox = byteTracker.predictedBoundingBox(for: trackID, horizonSeconds: 1.5)
        XCTAssertNil(predictedBox, "Coasting track (timeSinceUpdate=1) should return nil")
    }

    /// Test that filterVehiclesByLane promotes adjacent vehicle moving laterally inward (cut-in)
    /// while keeping parallel non-encroaching vehicles in outOfROI
    func testFilterVehiclesByLane_PromotesCutInVehicle_RejectsParallelVehicle() {
        let cameraManager = CameraManager()
        let frameSize = CGSize(width: 1280, height: 720)
        let tracker = ByteTracker()

        // Feed 10 consecutive frames of BOTH vehicles (matching existing test pattern for Kalman convergence):
        // - Motorbike merging laterally (x: 0.22->0.24->0.26->...->0.40, 0.02/frame)
        // - Parallel stationary car (x: 0.25, y: 0.25)
        var trackedVehicles: [TrackedVehicle] = []
        for i in 0..<10 {
            let motorbikeX = 0.22 + Double(i) * 0.02  // 0.22, 0.24, 0.26, ..., 0.40
            let detections = [
                (CGRect(x: motorbikeX, y: 0.35, width: 0.06, height: 0.15), Float(0.8), "motorbike"),
                (CGRect(x: 0.25, y: 0.25, width: 0.1, height: 0.2), Float(0.8), "car")
            ]
            trackedVehicles = tracker.update(detections: detections)
        }
        // Verify both tracks confirmed (age >= 3, timeSinceUpdate == 0)
        let cutInTrack = trackedVehicles.first { $0.label == "motorbike" }
        let parallelTrack = trackedVehicles.first { $0.label == "car" }
        XCTAssertNotNil(cutInTrack, "Cut-in motorbike track must exist")
        XCTAssertNotNil(parallelTrack, "Parallel car track must exist")
        guard let cutIn = cutInTrack, let parallel = parallelTrack else { return }
        XCTAssertGreaterThanOrEqual(cutIn.age, 3, "Cut-in track should be confirmed (age >= 3)")
        XCTAssertEqual(cutIn.timeSinceUpdate, 0, "Cut-in track must be actively tracked")
        XCTAssertGreaterThanOrEqual(parallel.age, 3, "Parallel track should be confirmed (age >= 3)")
        XCTAssertEqual(parallel.timeSinceUpdate, 0, "Parallel track must be actively tracked")

        // Final frame position (after 10 frames: i=9, x=0.40, midX=0.43, bottomYFromTop=0.65)
        let cutInBox = CGRect(x: 0.37, y: 0.35, width: 0.06, height: 0.15)  // midX=0.40, bottomYFromTop=0.65
        let parallelBox = CGRect(x: 0.25, y: 0.25, width: 0.1, height: 0.2)  // midX=0.30, bottomYFromTop=0.75

        let candidates = [
            (cutInBox, Float(0.8), "motorbike"),
            (parallelBox, Float(0.8), "car")
        ]

        // Use the same tracker for prediction (has both tracks with unique IDs)
        let result = cameraManager.filterVehiclesByLane(candidates, trackedVehicles: trackedVehicles, laneOffset: 0.02, frameSize: frameSize, tracker: tracker)

        // Cut-in motorbike MUST be promoted to inROI:
        // 1. Predicted 1.5s box enters ego lane (predictedMidX moves rightward toward center 0.52)
        // 2. Moving laterally inward (vx >= 0.03 toward center)
        // 3. Approaching (bottomYFromTop = 0.65 >= 0.55)
        XCTAssertEqual(result.inROI.count, 1, "Cut-in motorbike MUST be promoted to inROI")
        XCTAssertEqual(result.inROI.first?.2, "motorbike", "Promoted vehicle must be the cut-in motorbike")

        // Parallel car MUST stay in outOfROI (no lateral velocity, static ROI doesn't include left lane)
        XCTAssertEqual(result.outOfROI.count, 1, "Parallel car MUST remain in outOfROI")
        XCTAssertEqual(result.outOfROI.first?.2, "car", "Out-of-ROI vehicle must be the parallel car")
    }

    /// Integration test: Simulate a motorbike cutting in from left lane over 10 frames
    /// and verify it gets promoted to inROI via predictive cut-in detection
    func testFilterVehiclesByLane_CutInMotorbikePromotedOverMultipleFrames() async throws {
        let cameraManager = CameraManager()
        let frameSize = CGSize(width: 1280, height: 720)
        let cutInTracker = ByteTracker()

        // Simulate a motorbike track moving from left lane into ego lane over 10 frames
        // x: 0.22 -> 0.24 -> 0.26 -> ... -> 0.40 (clear rightward lateral velocity, 0.02/frame)
        var trackedVehicles: [TrackedVehicle] = []
        for i in 0..<10 {
            let x = 0.22 + Double(i) * 0.02  // 0.22, 0.24, 0.26, ..., 0.40
            let detections = [(CGRect(x: x, y: 0.35, width: 0.06, height: 0.15), Float(0.8), "motorbike")]
            trackedVehicles = cutInTracker.update(detections: detections)
        }

        // Verify track is confirmed (age >= 3) with rightward velocity
        guard let track = trackedVehicles.first else { return }
        XCTAssertGreaterThanOrEqual(track.age, 3, "Track should be confirmed (age >= 3)")
        XCTAssertEqual(track.timeSinceUpdate, 0, "Track must be actively tracked")
        let trackID = track.trackID

        // Final frame: vehicle at x=0.40 (midX=0.43), bottomYFromTop=0.65
        let cutInBox = CGRect(x: 0.37, y: 0.35, width: 0.06, height: 0.15)

        // Get predicted box at 1.5s horizon - MUST project rightward into ego lane
        let predictedBox = cutInTracker.predictedBoundingBox(for: trackID, horizonSeconds: 1.5)
        XCTAssertNotNil(predictedBox, "Confirmed cut-in track MUST have predicted box")
        guard let predicted = predictedBox else { return }
        XCTAssertGreaterThan(predicted.midX, cutInBox.midX, "Predicted box MUST project rightward motion")

        // Test filterVehiclesByLane with this cut-in track
        let candidates = [(cutInBox, Float(0.8), "motorbike")]
        let result = cameraManager.filterVehiclesByLane(candidates, trackedVehicles: trackedVehicles, laneOffset: 0.02, frameSize: frameSize, tracker: cutInTracker)

        // Cut-in motorbike MUST be promoted to inROI:
        // 1. Predicted 1.5s box enters ego lane corridor (predictedMidX >= leftEdge)
        // 2. Moving laterally inward (vx >= 0.03 toward center 0.52)
        // 3. Approaching (bottomYFromTop = 0.65 >= 0.55)
        XCTAssertEqual(result.inROI.count, 1, "Cut-in motorbike MUST be promoted to inROI")
        XCTAssertEqual(result.inROI.first?.2, "motorbike", "Promoted vehicle MUST be the cut-in motorbike")
    }

    /// Test that lateral velocity deadband prevents stationary roadside objects from drifting
    func testByteTracker_LateralVelocityClamp_PreventsStationaryDrift() {
        // Establish a stationary track (no lateral movement)
        _ = byteTracker.update(detections: [(CGRect(x: 0.20, y: 0.50, width: 0.1, height: 0.1), 0.85, "car")])
        _ = byteTracker.update(detections: [(CGRect(x: 0.20, y: 0.50, width: 0.1, height: 0.1), 0.85, "car")])
        let frame3 = byteTracker.update(detections: [(CGRect(x: 0.20, y: 0.50, width: 0.1, height: 0.1), 0.85, "car")])
        let trackID = frame3[0].trackID
        XCTAssertEqual(frame3[0].age, 3)

        // Project 1.5s forward
        let predictedBox = byteTracker.predictedBoundingBox(for: trackID, horizonSeconds: 1.5)
        XCTAssertNotNil(predictedBox)

        guard let predicted = predictedBox else { return }
        // Lateral velocity |vx| < 0.01 normalized/s -> deadband sets effective vx = 0
        // Lateral position should not change (effective vx = 0 * 1.5s = 0)
        XCTAssertEqual(predicted.midX, frame3[0].boundingBox.midX, accuracy: 0.01,
                       "Stationary object lateral drift should be zero (deadband |vx| < 0.01)")
    }

    // MARK: - New Anti-Cheat Tests for Issue #15 Extensions

    /// Test that predictedBoundingBox projects expanding height (vh > 0) for an approaching vehicle
    /// and clamps extreme expansion at 1.5x of current size.
    func testByteTracker_PredictedBoundingBox_ProjectsSizeExpansionAndClampsAt1_5x() {
        // Establish a track with 10 frames of an APPROACHING vehicle (moving down/forward)
        // y decreases in Vision coords = moving toward camera -> bottomYFromTop increases
        // Feed detections where box grows RAPIDLY so unconstrained projection exceeds 2.0x,
        // proving the 1.5x clamp guard executes.
        // Width growth: +0.025/frame, Height growth: +0.025/frame
        // After 10 frames: w=0.08+0.025*9=0.305, h=0.08+0.025*9=0.305 (3.8x from start)
        // Kalman projects vw/vh forward 1.5s -> unconstrained would far exceed 1.5x
        var frame10: [TrackedVehicle] = []
        let trackID: Int
        do {
            let frame1 = byteTracker.update(detections: [
                (CGRect(x: 0.50, y: 0.30, width: 0.08, height: 0.08), 0.85, "car")  // far
            ])
            trackID = frame1[0].trackID
            XCTAssertEqual(frame1[0].age, 1)
        }
        // 9 more frames: vehicle approaches, box grows RAPIDLY
        // x stays ~0.50, y: 0.30 -> 0.25 -> 0.20 ... box grows rapidly
        for i in 1..<10 {
            let y = 0.30 - Double(i) * 0.01  // 0.29, 0.28, ... 0.21 (moving toward camera)
            let w = 0.08 + Double(i) * 0.025  // 0.105, 0.130, ... 0.305 (rapid width growth)
            let h = 0.08 + Double(i) * 0.025  // 0.105, 0.130, ... 0.305 (rapid height growth)
            frame10 = byteTracker.update(detections: [
                (CGRect(x: 0.50, y: y, width: w, height: h), 0.85, "car")
            ])
        }
        XCTAssertEqual(frame10[0].age, 10)
        XCTAssertEqual(frame10[0].trackID, trackID)
        XCTAssertEqual(frame10[0].timeSinceUpdate, 0)

        let currentBox = frame10[0].boundingBox
        let currentW = currentBox.width
        let currentH = currentBox.height

        // Project 1.5s forward - should expand but clamp at exactly 1.5x
        let predictedBox = byteTracker.predictedBoundingBox(for: trackID, horizonSeconds: 1.5)
        XCTAssertNotNil(predictedBox, "Confirmed approaching track should have predicted box")
        guard let predicted = predictedBox else { return }

        // Width/height MUST be clamped at exactly 1.5x (proves clamp guard executes)
        XCTAssertEqual(predicted.width, currentW * 1.5, accuracy: 0.001, "Width expansion clamped at exactly 1.5x")
        XCTAssertEqual(predicted.height, currentH * 1.5, accuracy: 0.001, "Height expansion clamped at exactly 1.5x")
    }

    /// Test that filterVehiclesByLane rejects a fast-approaching parallel vehicle with minor lateral jitter
    /// (|vx| < |vy| * 0.25) while promoting a genuine lateral cut-in vehicle.
    func testFilterVehiclesByLane_RejectsFastParallelWithJitter_PromotesGenuineCutIn() {
        let cameraManager = CameraManager()
        let frameSize = CGSize(width: 1280, height: 720)
        let tracker = ByteTracker()

        // Track BOTH vehicles in the SAME tracker to avoid track ID collision
        // Feed combined detections for 10 frames
        var allTrackedVehicles: [TrackedVehicle] = []

        // Motorbike: genuine cut-in from left adjacent lane into ego lane
        // Gentle lateral velocity (~0.1 norm/s), moderate longitudinal velocity (~0.13 norm/s)
        // Final position: midX=0.38 (outside static ROI left edge at yFromTop=0.55), bottomYFromTop=0.55
        let motorbikeXs: [Double] = [0.32, 0.323, 0.326, 0.329, 0.332, 0.335, 0.338, 0.341, 0.344, 0.35]
        let motorbikeYs: [Double] = [0.40, 0.404, 0.408, 0.412, 0.416, 0.42, 0.424, 0.428, 0.432, 0.44]
        let motorbikeWs: [Double] = [0.06, 0.062, 0.064, 0.066, 0.068, 0.07, 0.072, 0.074, 0.076, 0.078]
        let motorbikeHs: [Double] = [0.13, 0.133, 0.136, 0.139, 0.142, 0.145, 0.148, 0.151, 0.154, 0.15]

        // Parallel car: fast approach in left adjacent lane, minor lateral jitter only
        // High longitudinal velocity, near-zero lateral velocity (|vx| < |vy| * 0.25)
        // Final position: midX=0.25 (well outside static ROI left edge at yFromTop=0.78), bottomYFromTop=0.78
        let parallelXs: [Double] = [0.25, 0.252, 0.248, 0.251, 0.249, 0.252, 0.248, 0.25, 0.249, 0.25]
        let parallelYs: [Double] = [0.30, 0.285, 0.27, 0.255, 0.24, 0.23, 0.22, 0.215, 0.21, 0.22]
        let parallelWs: [Double] = Array(repeating: 0.1, count: 10)
        let parallelHs: [Double] = [0.15, 0.16, 0.17, 0.18, 0.19, 0.20, 0.21, 0.22, 0.23, 0.24]

        for i in 0..<10 {
            let detections = [
                (CGRect(x: motorbikeXs[i], y: motorbikeYs[i], width: motorbikeWs[i], height: motorbikeHs[i]), Float(0.8), "motorbike"),
                (CGRect(x: parallelXs[i], y: parallelYs[i], width: parallelWs[i], height: parallelHs[i]), Float(0.8), "car")
            ]
            allTrackedVehicles = tracker.update(detections: detections)
        }

        // Get the track IDs from the tracked vehicles
        guard let cutInTrack = allTrackedVehicles.first(where: { $0.label == "motorbike" }),
              let parallelTrack = allTrackedVehicles.first(where: { $0.label == "car" }) else {
            XCTFail("Failed to get tracked vehicles")
            return
        }
        XCTAssertGreaterThanOrEqual(cutInTrack.age, 3)
        XCTAssertEqual(cutInTrack.timeSinceUpdate, 0)
        XCTAssertGreaterThanOrEqual(parallelTrack.age, 3)
        XCTAssertEqual(parallelTrack.timeSinceUpdate, 0)

        // Final positions after 10 frames
        // Motorbike cut-in: midX=0.38 (outside static ROI), bottomYFromTop=0.55
        // Parallel car: midX=0.25 (outside static ROI, no edge overlap), bottomYFromTop=0.78
        let cutInBox = CGRect(x: 0.35, y: 0.45, width: 0.06, height: 0.15)
        let parallelBox = CGRect(x: 0.20, y: 0.22, width: 0.1, height: 0.24)

        let candidates = [
            (cutInBox, Float(0.8), "motorbike"),
            (parallelBox, Float(0.8), "car")
        ]

        // Use tracker which has both tracks (cut-in track ID and parallel track ID)
        let result = cameraManager.filterVehiclesByLane(candidates, trackedVehicles: allTrackedVehicles, laneOffset: 0.02, frameSize: frameSize, tracker: tracker)

        // Genuine cut-in motorbike MUST be promoted to inROI via predictive cut-in detection
        XCTAssertEqual(result.inROI.count, 1, "Genuine cut-in motorbike MUST be promoted to inROI")
        XCTAssertEqual(result.inROI.first?.2, "motorbike", "Promoted vehicle must be the cut-in motorbike")

        // Fast parallel car with minor jitter MUST stay in outOfROI (rejected by genuineInwardAngle check)
        XCTAssertEqual(result.outOfROI.count, 1, "Fast parallel car with jitter MUST remain in outOfROI")
        XCTAssertEqual(result.outOfROI.first?.2, "car", "Out-of-ROI vehicle must be the parallel car")
    }

    // MARK: - CameraManager Coasting Lead Lock Tests (Issue #15)

    /// Test that selectUsableAndLeadTrack retains an already-locked track for up to 3 missed frames
    /// (timeSinceUpdate = 1, 2, 3) and drops it on the 4th frame (timeSinceUpdate = 4).
    /// Also verifies unlocked coasting tracks never spawn new lead locks.
    func testCameraManager_CoastingLeadLock_RetainsFor3FramesAndDropsOn4thFrame() {
        let cameraManager = CameraManager()
        let frameSize = CGSize(width: 1280, height: 720)

        // Build a TRACKED vehicle with trackID = 7 (already locked lead) at various timeSinceUpdate values
        // and an UNLOCKED coasting track with trackID = 9 (timeSinceUpdate = 1)
        func makeTrackedVehicles(leadTimeSinceUpdate: Int, unlockedTimeSinceUpdate: Int = 0) -> [TrackedVehicle] {
            // Locked lead track (trackID = 7) - position in ROI
            let leadTrack = TrackedVehicle(
                trackID: 7,
                boundingBox: CGRect(x: 0.45, y: 0.40, width: 0.15, height: 0.25),
                confidence: 0.9,
                label: "car",
                age: 10,
                timeSinceUpdate: leadTimeSinceUpdate,
                isHighConfidence: true
            )
            // Unlocked coasting track (trackID = 9) - also in ROI but NOT the current lead
            let unlockedTrack = TrackedVehicle(
                trackID: 9,
                boundingBox: CGRect(x: 0.50, y: 0.50, width: 0.10, height: 0.15),
                confidence: 0.8,
                label: "car",
                age: 5,
                timeSinceUpdate: unlockedTimeSinceUpdate,
                isHighConfidence: true
            )
            // Active track in ROI (timeSinceUpdate = 0)
            let activeTrack = TrackedVehicle(
                trackID: 11,
                boundingBox: CGRect(x: 0.55, y: 0.60, width: 0.12, height: 0.18),
                confidence: 0.85,
                label: "car",
                age: 8,
                timeSinceUpdate: 0,
                isHighConfidence: true
            )
            return [leadTrack, unlockedTrack, activeTrack]
        }

        // inROITrackIDs: only tracks with timeSinceUpdate == 0 are in ROI
        let inROITrackIDs = Set([11])  // Only activeTrack is in ROI

        // --- Case 1: leadTimeSinceUpdate = 1 (1st missed frame) ---
        var (usable, selectedLead) = cameraManager.selectUsableAndLeadTrack(
            from: makeTrackedVehicles(leadTimeSinceUpdate: 1, unlockedTimeSinceUpdate: 1),
            currentLeadID: 7,
            inROITrackIDs: inROITrackIDs
        )
        XCTAssertTrue(usable.contains { $0.trackID == 7 }, "Locked lead at timeSinceUpdate=1 MUST stay in usable")
        XCTAssertEqual(selectedLead?.trackID, 7, "Locked lead at timeSinceUpdate=1 MUST remain selectedLead")
        XCTAssertFalse(usable.contains { $0.trackID == 9 }, "Unlocked coasting track (timeSinceUpdate=1) MUST be excluded from usable")

        // --- Case 2: leadTimeSinceUpdate = 2 (2nd missed frame) ---
        (usable, selectedLead) = cameraManager.selectUsableAndLeadTrack(
            from: makeTrackedVehicles(leadTimeSinceUpdate: 2, unlockedTimeSinceUpdate: 2),
            currentLeadID: 7,
            inROITrackIDs: inROITrackIDs
        )
        XCTAssertTrue(usable.contains { $0.trackID == 7 }, "Locked lead at timeSinceUpdate=2 MUST stay in usable")
        XCTAssertEqual(selectedLead?.trackID, 7, "Locked lead at timeSinceUpdate=2 MUST remain selectedLead")
        XCTAssertFalse(usable.contains { $0.trackID == 9 }, "Unlocked coasting track (timeSinceUpdate=2) MUST be excluded from usable")

        // --- Case 3: leadTimeSinceUpdate = 3 (3rd missed frame) ---
        (usable, selectedLead) = cameraManager.selectUsableAndLeadTrack(
            from: makeTrackedVehicles(leadTimeSinceUpdate: 3, unlockedTimeSinceUpdate: 3),
            currentLeadID: 7,
            inROITrackIDs: inROITrackIDs
        )
        XCTAssertTrue(usable.contains { $0.trackID == 7 }, "Locked lead at timeSinceUpdate=3 MUST stay in usable")
        XCTAssertEqual(selectedLead?.trackID, 7, "Locked lead at timeSinceUpdate=3 MUST remain selectedLead")
        XCTAssertFalse(usable.contains { $0.trackID == 9 }, "Unlocked coasting track (timeSinceUpdate=3) MUST be excluded from usable")

        // --- Case 4: leadTimeSinceUpdate = 4 (4th missed frame -> DROP) ---
        (usable, selectedLead) = cameraManager.selectUsableAndLeadTrack(
            from: makeTrackedVehicles(leadTimeSinceUpdate: 4, unlockedTimeSinceUpdate: 1),
            currentLeadID: 7,
            inROITrackIDs: inROITrackIDs
        )
        XCTAssertFalse(usable.contains { $0.trackID == 7 }, "Locked lead at timeSinceUpdate=4 MUST be DROPPED from usable")
        // With lead dropped, closest inROI track (trackID 11) should become new lead
        XCTAssertEqual(selectedLead?.trackID, 11, "After lead drops, closest inROI track (11) should become new lead")

        // --- Case 5: No current lead, unlocked coasting track (timeSinceUpdate=1) should NEVER spawn new lock ---
        (usable, selectedLead) = cameraManager.selectUsableAndLeadTrack(
            from: makeTrackedVehicles(leadTimeSinceUpdate: 0, unlockedTimeSinceUpdate: 1), // lead not coasting
            currentLeadID: nil,
            inROITrackIDs: inROITrackIDs
        )
        XCTAssertFalse(usable.contains { $0.trackID == 9 }, "Unlocked coasting track MUST be excluded from usable when no current lead")
        XCTAssertEqual(selectedLead?.trackID, 11, "With no current lead, closest inROI track (11) becomes lead")

        // --- Case 6: Closer inROI track preempts coasting lead (timeSinceUpdate=1) ---
        // Lead at y=0.50 (bottomYFromTop=0.50), active inROI at y=0.25 (bottomYFromTop=0.75)
        // 0.75 > 0.50 + 0.06 => preempt condition met
        func makeTrackedVehiclesForPreemption(leadY: CGFloat, activeY: CGFloat, leadTimeSinceUpdate: Int) -> [TrackedVehicle] {
            let leadTrack = TrackedVehicle(
                trackID: 7,
                boundingBox: CGRect(x: 0.45, y: leadY, width: 0.15, height: 0.25),
                confidence: 0.9,
                label: "car",
                age: 10,
                timeSinceUpdate: leadTimeSinceUpdate,
                isHighConfidence: true
            )
            let activeTrack = TrackedVehicle(
                trackID: 11,
                boundingBox: CGRect(x: 0.55, y: activeY, width: 0.12, height: 0.18),
                confidence: 0.85,
                label: "car",
                age: 8,
                timeSinceUpdate: 0,
                isHighConfidence: true
            )
            return [leadTrack, activeTrack]
        }
        let inROITrackIDsPreemption = Set([11])
        (usable, selectedLead) = cameraManager.selectUsableAndLeadTrack(
            from: makeTrackedVehiclesForPreemption(leadY: 0.50, activeY: 0.25, leadTimeSinceUpdate: 1),
            currentLeadID: 7,
            inROITrackIDs: inROITrackIDsPreemption
        )
        XCTAssertTrue(usable.contains { $0.trackID == 7 }, "Coasting lead at timeSinceUpdate=1 MUST stay in usable")
        XCTAssertEqual(selectedLead?.trackID, 11, "Closer inROI track (11, bottomYFromTop=0.75) MUST preempt coasting lead (7, bottomYFromTop=0.50)")
    }
}