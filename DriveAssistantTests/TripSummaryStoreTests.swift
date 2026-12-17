import XCTest
import CoreLocation
import SwiftUI
@testable import DriveAssistant

@MainActor
final class TripSummaryStoreTests: XCTestCase {
    var store: TripSummaryStore!

    override func setUp() {
        super.setUp()
        store = TripSummaryStore.shared
        store.resetForTesting()
    }

    override func tearDown() {
        store.cancelTrip()
        store.resetForTesting()
        super.tearDown()
    }

    func testStartTrip_InitializesCounters() {
        store.startTrip()

        XCTAssertTrue(store.isTripActive)
        XCTAssertEqual(store.currentTrip, nil)
        XCTAssertFalse(store.shouldShowPostTripSummary)
    }

    func testEndTrip_BuildsReportWithCorrectFields() async throws {
        store.startTrip()

        let location = CLLocation(latitude: 10.0, longitude: 106.0)
        store.updateLocation(location, speedLimitKMPH: 60)
        store.recordLaneLock(isLocked: true)
        store.recordLaneLock(isLocked: true)
        store.recordLaneLock(isLocked: false)
        store.recordCriticalFCW()
        store.recordFCWWarning()
        store.recordLDWSDeparture()
        store.recordTargetSwitch()
        store.recordOncomingSuspect()
        store.recordTSRConfirmed()
        store.recordTSRConfirmed()
        store.recordTSRMissed()
        store.recordTSRChange(limitKMPH: 50)

        store.endTrip()

        let report = try XCTUnwrap(store.currentTrip)
        XCTAssertEqual(report.totalDistanceMeters, 0, accuracy: 1.0)
        XCTAssertEqual(report.maxSpeedKMPH, 0, accuracy: 0.1)
        XCTAssertEqual(report.overspeedEventCount, 0)
        XCTAssertEqual(report.criticalFCWCount, 1)
        XCTAssertEqual(report.fcwWarningCount, 1)
        XCTAssertEqual(report.ldwsDepartureCount, 1)
        XCTAssertEqual(report.dynamicLaneLockRatio, 2.0/3.0, accuracy: 0.01)
        XCTAssertEqual(report.targetSwitchCount, 1)
        XCTAssertEqual(report.oncomingSuspectCount, 1)
        XCTAssertEqual(report.tsrConfirmedCount, 2)
        XCTAssertEqual(report.tsrMissedCount, 1)
        XCTAssertGreaterThan(report.aiHealthBadge.overallScore, 0)
        XCTAssertLessThanOrEqual(report.aiHealthBadge.overallScore, 100)
        XCTAssertNotNil(report.speedSamples)
    }

    func testUpdateLocation_AccumulatesDistanceAndSpeed() throws {
        store.startTrip()

        let loc1 = CLLocation(latitude: 10.0, longitude: 106.0)
        store.updateLocation(loc1, speedLimitKMPH: 60)

        let loc2 = CLLocation(latitude: 10.001, longitude: 106.001)
        store.updateLocation(loc2, speedLimitKMPH: 60)

        let loc3 = CLLocation(latitude: 10.002, longitude: 106.002)
        store.updateLocation(loc3, speedLimitKMPH: 60)

        store.endTrip()

        let report = try XCTUnwrap(store.currentTrip)
        XCTAssertGreaterThan(report.totalDistanceMeters, 0)
    }

    func testUpdateLocation_RecordsOverspeedEvent() throws {
        store.startTrip()

        // Moving location at 80 km/h (22.22 m/s) against 60 km/h limit -> overspeed (80 > 60 + 5)
        let movingLocation = CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: 10.0, longitude: 106.0),
            altitude: 0,
            horizontalAccuracy: 5,
            verticalAccuracy: 5,
            course: 0,
            speed: 22.22,  // 80 km/h
            timestamp: Date()
        )
        store.updateLocation(movingLocation, speedLimitKMPH: 60)

        // Stationary/indoor fix: speed = -1.0 should be clamped to 0.0 km/h (never negative)
        // Note: speedSamples are recorded every 5s real-time; in unit tests we verify the
        // conversion logic by checking maxSpeed and that no negative values reach the report.
        let stationaryLocation = CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: 10.002, longitude: 106.002),
            altitude: 0,
            horizontalAccuracy: 5,
            verticalAccuracy: 5,
            course: -1,
            speed: -1.0,
            timestamp: Date()
        )
        store.updateLocation(stationaryLocation, speedLimitKMPH: 60)

        store.endTrip()

        let report = try XCTUnwrap(store.currentTrip)
        XCTAssertEqual(report.overspeedEventCount, 1, "Should record 1 overspeed event at 80 km/h vs 60 km/h limit")
        XCTAssertEqual(report.maxSpeedKMPH, 80.0, accuracy: 0.2, "Max speed should be 80 km/h from moving location")

        // Verify stationary/negative speed never produces negative values in report
        XCTAssertTrue(report.speedSamples.allSatisfy { $0.speedKMPH >= 0 }, "No speed sample should be negative")
        XCTAssertGreaterThanOrEqual(report.maxSpeedKMPH, 0, "Max speed should never be negative")
    }

    func testRecordLaneLock_TracksRatioCorrectly() throws {
        store.startTrip()

        for _ in 0..<7 { store.recordLaneLock(isLocked: true) }
        for _ in 0..<3 { store.recordLaneLock(isLocked: false) }

        store.endTrip()

        let report = try XCTUnwrap(store.currentTrip)
        XCTAssertEqual(report.dynamicLaneLockRatio, 7.0/10.0, accuracy: 0.01)
    }

    func testDismissPostTripSummary() {
        store.startTrip()
        store.endTrip()

        // shouldShowPostTripSummary is @Published with private setter - test dismissal via cancelTrip instead
        store.dismissPostTripSummary()
        XCTAssertFalse(store.shouldShowPostTripSummary)
    }

    func testCancelTrip_ResetsState() {
        store.startTrip()
        store.recordCriticalFCW()
        store.cancelTrip()

        XCTAssertFalse(store.isTripActive)
        XCTAssertFalse(store.shouldShowPostTripSummary)
        XCTAssertNil(store.currentTrip)
    }

    func testBuildReportFromLog_HandlesEmptyLog() async throws {
        let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("empty_log.jsonl")
        try "".write(to: tempURL, atomically: true, encoding: .utf8)

        let report = try await TripSummaryStore.buildReport(from: tempURL)
        XCTAssertEqual(report.totalDistanceMeters, 0)
        XCTAssertEqual(report.criticalFCWCount, 0)

        try FileManager.default.removeItem(at: tempURL)
    }

    func testBuildReportFromLog_ParsesRealDiagnosticEvents() async throws {
        let diagnostics = DiagnosticsLogStore()

        // Clear any existing log files first to ensure clean test state
        let documentsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory
        let logsDir = documentsURL.appendingPathComponent("DriveAssistantLogs", isDirectory: true)
        if FileManager.default.fileExists(atPath: logsDir.path) {
            let files = try FileManager.default.contentsOfDirectory(at: logsDir, includingPropertiesForKeys: nil)
            for file in files where file.pathExtension == "jsonl" {
                try FileManager.default.removeItem(at: file)
            }
        }

        // Record real DiagnosticEvent types that DiagnosticsLogStore writes
        await diagnostics.record(type: "alert_state_changed", speedKMPH: 60, distanceMeters: 1000, isDangerous: true, orientation: "portrait", details: "state=critical, closingSpeedMPS=10.5, ttc=1.2")
        await diagnostics.record(type: "alert_state_changed", speedKMPH: 55, distanceMeters: 1500, isDangerous: false, orientation: "portrait", details: "state=warning, closingSpeedMPS=5.2, ttc=3.1")
        await diagnostics.record(type: "overspeed_alert", speedKMPH: 85, distanceMeters: 2000, isDangerous: true, orientation: "portrait", details: "speedKMPH=85.0, limit=60, toleranceKmh=3.0")
        await diagnostics.record(type: "ldws_departure_alert", speedKMPH: 50, distanceMeters: 2500, isDangerous: true, orientation: "portrait", details: "side=left")
        await diagnostics.record(type: "target_switched_track_id", speedKMPH: 52, distanceMeters: 3000, isDangerous: false, orientation: "portrait", details: "oldTrackID=5 newTrackID=8")
        await diagnostics.record(type: "oncoming_lane_suspect", speedKMPH: 48, distanceMeters: 3500, isDangerous: true, orientation: "portrait", details: "closingSpeedMPS=25.0")
        await diagnostics.record(type: "tsr_state", speedKMPH: 55, distanceMeters: 4000, isDangerous: false, orientation: "portrait", details: "P127_confirmed")
        await diagnostics.record(type: "tsr_state", speedKMPH: 55, distanceMeters: 4500, isDangerous: false, orientation: "portrait", details: "tsr_tt38_statutory")
        await diagnostics.record(type: "tsr_state", speedKMPH: 55, distanceMeters: 5000, isDangerous: false, orientation: "portrait", details: "P127_confirmed")
        await diagnostics.record(type: "cut_in_detected", speedKMPH: 58, distanceMeters: 5500, isDangerous: true, orientation: "portrait", details: "trackID=12")

        // Record ldws_debug events for lane lock ratio calculation
        // dynamic=true (lane locked) and dynamic=false (lane unlocked)
        await diagnostics.record(type: "ldws_debug", speedKMPH: 72, distanceMeters: 0, isDangerous: false, orientation: "portrait", details: "dynamic=true")
        await diagnostics.record(type: "ldws_debug", speedKMPH: 72, distanceMeters: 0, isDangerous: false, orientation: "portrait", details: "dynamic=false")

        // Two speed-bearing events separated by 1.0s at 72 km/h (20 m/s)
        // Distance = 20 m/s * 1.0 s = 20 meters
        await diagnostics.record(type: "heartbeat", speedKMPH: 72, distanceMeters: 0, isDangerous: false, orientation: "portrait", details: "periodic")
        try await Task.sleep(nanoseconds: 1_100_000_000)  // ~1.1s delay to ensure dt >= 1.0s
        await diagnostics.record(type: "heartbeat", speedKMPH: 72, distanceMeters: 0, isDangerous: false, orientation: "portrait", details: "periodic")

        // Wait for async file writes to complete
        try await Task.sleep(nanoseconds: 500_000_000)

        // Find the generated daily log file
        let logFiles = await diagnostics.listDailyLogFiles()
        XCTAssertFalse(logFiles.isEmpty, "Should have at least one daily log file")

        let latestLog = logFiles.first!
        XCTAssertGreaterThan(latestLog.eventCount, 0, "Log file should have events")

        // Parse with TripSummaryStore.buildReport(from:)
        let report = try await TripSummaryStore.buildReport(from: latestLog.url)

        // Verify all event types parsed correctly
        XCTAssertEqual(report.criticalFCWCount, 1, "Should parse alert_state_changed with state=critical")
        XCTAssertEqual(report.fcwWarningCount, 1, "Should parse alert_state_changed with state=warning")
        XCTAssertEqual(report.overspeedEventCount, 1, "Should parse overspeed_alert")
        XCTAssertEqual(report.ldwsDepartureCount, 1, "Should parse ldws_departure_alert")
        XCTAssertEqual(report.targetSwitchCount, 1, "Should parse target_switched_track_id")
        XCTAssertEqual(report.oncomingSuspectCount, 1, "Should parse oncoming_lane_suspect")
        XCTAssertEqual(report.tsrConfirmedCount, 2, "Should parse tsr_state with P127_confirmed (2 occurrences)")
        XCTAssertEqual(report.tsrMissedCount, 1, "Should parse tsr_state with tsr_tt38_statutory")
        XCTAssertGreaterThan(report.maxSpeedKMPH, 0, "Should track max speed from event.speedKMPH")
        XCTAssertEqual(report.maxSpeedKMPH, 85.0, accuracy: 0.1, "Max speed should be 85 from overspeed_alert")
        XCTAssertFalse(report.speedSamples.isEmpty, "Should generate speedSamples from event.speedKMPH every 5s")

        // Verify lane lock ratio from ldws_debug events (1 true, 1 false = 50%)
        XCTAssertEqual(report.dynamicLaneLockRatio, 0.5, accuracy: 0.01, "Should compute lane lock ratio from ldws_debug dynamic=true/false")

        // Verify distance integration: 72 km/h = 20 m/s * 1.0s dt = 20m (minimum 15m with dt clamping)
        XCTAssertGreaterThanOrEqual(report.totalDistanceMeters, 15.0, "Should integrate distance from speedKMPH * dt (72 km/h * 1s = 20m)")

        // Cleanup
        try FileManager.default.removeItem(at: latestLog.url)
    }

    func testAIHealthBadge_CalculatesOverallScore() throws {
        store.startTrip()

        for _ in 0..<10 { store.recordLaneLock(isLocked: true) }
        for _ in 0..<5 { store.recordTargetSwitch() }
        store.recordTSRConfirmed()
        store.recordTSRConfirmed()
        store.recordTSRMissed()

        store.endTrip()

        let report = try XCTUnwrap(store.currentTrip)
        XCTAssertEqual(report.aiHealthBadge.laneLockPercent, 100.0, accuracy: 1.0)
        XCTAssertEqual(report.aiHealthBadge.tsrAccuracyPercent, 66.66, accuracy: 1.0)
        XCTAssertGreaterThan(report.aiHealthBadge.overallScore, 0)
        XCTAssertLessThanOrEqual(report.aiHealthBadge.overallScore, 100)
    }

    func testEventPin_CreatedForCriticalFCW() throws {
        store.startTrip()
        store.recordCriticalFCW()
        store.endTrip()

        let report = try XCTUnwrap(store.currentTrip)
        XCTAssertEqual(report.eventPins.count, 1)
        XCTAssertEqual(report.eventPins.first?.kind, .fcwCritical)
    }

    func testEventPin_CreatedForLDWS() throws {
        store.startTrip()
        store.recordLDWSDeparture()
        store.endTrip()

        let report = try XCTUnwrap(store.currentTrip)
        XCTAssertEqual(report.eventPins.count, 1)
        XCTAssertEqual(report.eventPins.first?.kind, .ldwsDeparture)
    }

    func testTripEventPinEquality() {
        let id = UUID()
        let coord = CodableCoordinate(CLLocationCoordinate2D(latitude: 10.0, longitude: 106.0))
        let timestamp = Date()
        let pin1 = TripEventPin(id: id, timestamp: timestamp, coordinate: coord, kind: .fcwCritical, speedKMPH: 60, limitKMPH: 50, metadata: [:])
        let pin2 = TripEventPin(id: id, timestamp: timestamp, coordinate: coord, kind: .fcwCritical, speedKMPH: 60, limitKMPH: 50, metadata: [:])
        let pin3 = TripEventPin(id: UUID(), timestamp: timestamp, coordinate: coord, kind: .fcwCritical, speedKMPH: 60, limitKMPH: 50, metadata: [:])

        XCTAssertEqual(pin1, pin2)
        XCTAssertNotEqual(pin1, pin3)
    }

    func testAutoShowPostTripSummaryDefaultsToFalse() {
        // Verify that autoShowPostTripSummary defaults to false
        let model = DriveAssistantModel()
        XCTAssertFalse(model.autoShowPostTripSummary, "autoShowPostTripSummary should default to false")
    }

    func testEndTrip_RespectsAutoShowPostTripSummaryFlag() throws {
        // Trip >= 1.0 km with autoShowPostTripSummary: false -> should NOT arm post-trip summary
        store.startTrip(autoShowPostTripSummary: false)

        // Simulate 1.5 km trip at 50 km/h
        let loc1 = CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: 10.0, longitude: 106.0),
            altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
            course: 0, speed: 13.89, timestamp: Date()  // 50 km/h
        )
        store.updateLocation(loc1, speedLimitKMPH: 60)

        let loc2 = CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: 10.015, longitude: 106.015),
            altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
            course: 0, speed: 13.89, timestamp: Date().addingTimeInterval(100)
        )
        store.updateLocation(loc2, speedLimitKMPH: 60)

        store.endTrip()

        XCTAssertFalse(store.shouldShowPostTripSummary, "With autoShowPostTripSummary=false, should not show post-trip summary")
        XCTAssertNotNil(store.currentTrip, "currentTrip should be set with trip data")
        XCTAssertGreaterThan(store.currentTrip?.totalDistanceMeters ?? 0, 1000, "Trip distance should exceed 1 km")

        // Reset for next test
        store.resetForTesting()

        // Trip >= 1.0 km with autoShowPostTripSummary: true -> arms post-trip after parked timer
        // Note: We can't easily test the timer, but we verify the flag is stored and trip is recorded
        store.startTrip(autoShowPostTripSummary: true)

        let loc3 = CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: 10.0, longitude: 106.0),
            altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
            course: 0, speed: 13.89, timestamp: Date()
        )
        store.updateLocation(loc3, speedLimitKMPH: 60)

        let loc4 = CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: 10.015, longitude: 106.015),
            altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
            course: 0, speed: 13.89, timestamp: Date().addingTimeInterval(100)
        )
        store.updateLocation(loc4, speedLimitKMPH: 60)

        store.endTrip()

        // Trip recorded, autoShowPostTripSummary=true means parked timer will eventually trigger
        XCTAssertNotNil(store.currentTrip)
        // The actual shouldShowPostTripSummary becomes true after 90s parked (tested via parked timer logic)
        // Here we just verify the flag is respected during trip recording
    }

    func testTripSummaryViewRendersWithUIHostingController() throws {
        // Create a sample report
        let report = TripSummaryReport(
            tripID: UUID(),
            startTime: Date().addingTimeInterval(-3600),
            endTime: Date(),
            totalDistanceMeters: 15000,
            maxSpeedKMPH: 85,
            overspeedEventCount: 2,
            criticalFCWCount: 1,
            fcwWarningCount: 3,
            ldwsDepartureCount: 2,
            dynamicLaneLockRatio: 0.85,
            targetSwitchCount: 4,
            oncomingSuspectCount: 1,
            tsrConfirmedCount: 10,
            tsrMissedCount: 2,
            routeBreadcrumbs: [
                CodableCoordinate(CLLocationCoordinate2D(latitude: 10.762622, longitude: 106.660172)),
                CodableCoordinate(CLLocationCoordinate2D(latitude: 10.763622, longitude: 106.661172)),
                CodableCoordinate(CLLocationCoordinate2D(latitude: 10.764622, longitude: 106.662172))
            ],
            eventPins: [],
            speedSamples: [
                SpeedSample(timestamp: Date().addingTimeInterval(-3600), speedKMPH: 50, limitKMPH: 60),
                SpeedSample(timestamp: Date().addingTimeInterval(-3000), speedKMPH: 65, limitKMPH: 60),
                SpeedSample(timestamp: Date().addingTimeInterval(-2400), speedKMPH: 85, limitKMPH: 60),
                SpeedSample(timestamp: Date().addingTimeInterval(-1800), speedKMPH: 70, limitKMPH: 60),
                SpeedSample(timestamp: Date().addingTimeInterval(-1200), speedKMPH: 55, limitKMPH: 60)
            ],
            aiHealthBadge: TripSummaryReport.AIHealthBadge(
                laneLockPercent: 85,
                trackerStabilityScore: 92,
                tsrAccuracyPercent: 83,
                overallScore: 86.7
            )
        )

        // Test Vietnamese localization
        try renderTripSummaryView(report: report, usesVietnamese: true)
        // Test English localization
        try renderTripSummaryView(report: report, usesVietnamese: false)
    }

    private func renderTripSummaryView(report: TripSummaryReport, usesVietnamese: Bool) throws {
        // Mount TripSummaryView in UIHostingController inside UIWindow
        let hostingController = UIHostingController(rootView: TripSummaryView(report: report, usesVietnamese: usesVietnamese))
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = hostingController
        window.makeKeyAndVisible()

        // Force layout pass
        window.layoutIfNeeded()

        // Verify root view controller is set
        XCTAssertNotNil(window.rootViewController)
        XCTAssertNotNil(window.rootViewController?.view)

        // Verify view hierarchy loaded
        let view = hostingController.view!
        XCTAssertFalse(view.isHidden, "View should not be hidden (\(usesVietnamese ? "VN" : "EN"))")
        XCTAssertGreaterThan(view.bounds.width, 0, "View should have non-zero width (\(usesVietnamese ? "VN" : "EN"))")
        XCTAssertGreaterThan(view.bounds.height, 0, "View should have non-zero height (\(usesVietnamese ? "VN" : "EN"))")

        // Verify CALayer is visible
        let layer = view.layer
        XCTAssertFalse(layer.isHidden, "Root layer should not be hidden (\(usesVietnamese ? "VN" : "EN"))")
        XCTAssertGreaterThan(layer.bounds.width, 0, "Layer should have non-zero width (\(usesVietnamese ? "VN" : "EN"))")
        XCTAssertGreaterThan(layer.bounds.height, 0, "Layer should have non-zero height (\(usesVietnamese ? "VN" : "EN"))")

        // Cleanup
        window.isHidden = true
        window.rootViewController = nil
    }
}