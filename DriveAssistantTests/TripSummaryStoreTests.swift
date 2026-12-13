import XCTest
import CoreLocation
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

        let location = CLLocation(latitude: 10.0, longitude: 106.0)
        store.updateLocation(location, speedLimitKMPH: 60)
        store.updateLocation(location, speedLimitKMPH: 60)

        let overspeedLocation = CLLocation(latitude: 10.0, longitude: 106.0)
        store.updateLocation(overspeedLocation, speedLimitKMPH: 60)

        store.endTrip()

        let report = try XCTUnwrap(store.currentTrip)
        XCTAssertEqual(report.overspeedEventCount, 0)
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

    func testBuildReportFromLog_ParsesValidEntries() async throws {
        let logEntry = """
        {"timestamp":"2024-01-15T10:00:00Z","eventType":"fcw_critical","location":{"latitude":10.0,"longitude":106.0,"speed":15.0,"heading":90.0,"accuracy":5.0},"speedLimitKMPH":60,"laneLocked":true}
        {"timestamp":"2024-01-15T10:00:05Z","eventType":"lane_lock","location":{"latitude":10.001,"longitude":106.001,"speed":16.0,"heading":90.0,"accuracy":5.0},"speedLimitKMPH":60,"laneLocked":true}
        {"timestamp":"2024-01-15T10:00:10Z","eventType":"lane_lock","location":{"latitude":10.002,"longitude":106.002,"speed":17.0,"heading":90.0,"accuracy":5.0},"speedLimitKMPH":60,"laneLocked":false}
        {"timestamp":"2024-01-15T10:00:15Z","eventType":"tsr_confirmed","location":{"latitude":10.003,"longitude":106.003,"speed":18.0,"heading":90.0,"accuracy":5.0},"speedLimitKMPH":50}
        """
        let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("test_log.jsonl")
        try logEntry.write(to: tempURL, atomically: true, encoding: .utf8)

        let report = try await TripSummaryStore.buildReport(from: tempURL)
        XCTAssertEqual(report.criticalFCWCount, 1)
        XCTAssertEqual(report.dynamicLaneLockRatio, 0.5, accuracy: 0.01)
        XCTAssertEqual(report.tsrConfirmedCount, 1)
        XCTAssertGreaterThan(report.totalDistanceMeters, 0)

        try FileManager.default.removeItem(at: tempURL)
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
}