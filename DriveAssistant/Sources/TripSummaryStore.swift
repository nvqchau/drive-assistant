import Foundation
import CoreLocation
import Combine

struct CodableCoordinate: Codable, Equatable, Sendable {
    let latitude: Double
    let longitude: Double

    init(_ coordinate: CLLocationCoordinate2D) {
        self.latitude = coordinate.latitude
        self.longitude = coordinate.longitude
    }

    var clCoordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }
}

struct TripEventPin: Identifiable, Codable, Equatable {
    let id: UUID
    let timestamp: Date
    let coordinate: CodableCoordinate
    let kind: EventKind
    let speedKMPH: Double
    let limitKMPH: Double?
    let metadata: [String: String]

    enum EventKind: String, Codable, Equatable {
        case fcwCritical
        case fcwWarning
        case ldwsDeparture
        case overspeed
        case tsrChange
        case cutIn
        case oncomingSuspect
        case laneLockLost
        case trackerSwitch
    }

    var clCoordinate: CLLocationCoordinate2D {
        coordinate.clCoordinate
    }
}

struct TripSummaryReport: Codable, Equatable {
    let tripID: UUID
    let startTime: Date
    let endTime: Date
    let totalDistanceMeters: Double
    let maxSpeedKMPH: Double
    let overspeedEventCount: Int
    let criticalFCWCount: Int
    let fcwWarningCount: Int
    let ldwsDepartureCount: Int
    let dynamicLaneLockRatio: Double
    let targetSwitchCount: Int
    let oncomingSuspectCount: Int
    let tsrConfirmedCount: Int
    let tsrMissedCount: Int
    let routeBreadcrumbs: [CodableCoordinate]
    let eventPins: [TripEventPin]
    let aiHealthBadge: AIHealthBadge

    struct AIHealthBadge: Codable, Equatable {
        let laneLockPercent: Double
        let trackerStabilityScore: Double
        let tsrAccuracyPercent: Double
        let overallScore: Double
    }

    var clRouteBreadcrumbs: [CLLocationCoordinate2D] {
        routeBreadcrumbs.map { $0.clCoordinate }
    }
}

@MainActor
final class TripSummaryStore: ObservableObject {
    static let shared = TripSummaryStore()

    @Published private(set) var currentTrip: TripSummaryReport?
    @Published private(set) var isTripActive = false
    @Published private(set) var shouldShowPostTripSummary = false

    private var tripStartTime: Date?
    private var tripStartLocation: CLLocation?
    private var lastLocation: CLLocation?
    private var accumulatedDistance: Double = 0
    private var maxSpeed: Double = 0
    private var overspeedEvents: Int = 0
    private var criticalFCWEvents: Int = 0
    private var fcwWarningEvents: Int = 0
    private var ldwsDepartures: Int = 0
    private var laneLockFrames: Int = 0
    private var totalLaneFrames: Int = 0
    private var targetSwitches: Int = 0
    private var oncomingSuspects: Int = 0
    private var tsrConfirmed: Int = 0
    private var tsrMissed: Int = 0
    private var routeBreadcrumbs: [CodableCoordinate] = []
    private var eventPins: [TripEventPin] = []
    private var lastBreadcrumbTime: Date?
    private var lastSpeedKMPH: Double = 0
    private var lastLimitKMPH: Double?
    private var trackerSwitchEvents: Int = 0
    private var laneLockLostEvents: Int = 0

    private let minimumTripDistanceMeters: Double = 1000
    private let minimumParkedDurationSeconds: Double = 90
    private var parkedTimer: Timer?
    private var isParked = false

    private init() {}

    func startTrip() {
        guard !isTripActive else { return }
        tripStartTime = Date()
        tripStartLocation = nil
        lastLocation = nil
        accumulatedDistance = 0
        maxSpeed = 0
        overspeedEvents = 0
        criticalFCWEvents = 0
        fcwWarningEvents = 0
        ldwsDepartures = 0
        laneLockFrames = 0
        totalLaneFrames = 0
        targetSwitches = 0
        oncomingSuspects = 0
        tsrConfirmed = 0
        tsrMissed = 0
        routeBreadcrumbs = []
        eventPins = []
        lastBreadcrumbTime = nil
        lastSpeedKMPH = 0
        lastLimitKMPH = nil
        trackerSwitchEvents = 0
        laneLockLostEvents = 0
        isTripActive = true
        shouldShowPostTripSummary = false
        isParked = false
        parkedTimer?.invalidate()
        parkedTimer = nil
    }

    func endTrip() {
        guard isTripActive, let startTime = tripStartTime else { return }
        let endTime = Date()

        let laneLockRatio = totalLaneFrames > 0 ? Double(laneLockFrames) / Double(totalLaneFrames) : 0
        let tsrTotal = tsrConfirmed + tsrMissed
        let tsrAccuracy = tsrTotal > 0 ? Double(tsrConfirmed) / Double(tsrTotal) : 1.0
        let trackerStability = targetSwitches > 0 ? max(0, 1.0 - Double(targetSwitches) / 50.0) : 1.0
        let overallScore = (laneLockRatio * 0.4 + trackerStability * 0.3 + tsrAccuracy * 0.3) * 100

        let report = TripSummaryReport(
            tripID: UUID(),
            startTime: startTime,
            endTime: endTime,
            totalDistanceMeters: accumulatedDistance,
            maxSpeedKMPH: maxSpeed,
            overspeedEventCount: overspeedEvents,
            criticalFCWCount: criticalFCWEvents,
            fcwWarningCount: fcwWarningEvents,
            ldwsDepartureCount: ldwsDepartures,
            dynamicLaneLockRatio: laneLockRatio,
            targetSwitchCount: targetSwitches,
            oncomingSuspectCount: oncomingSuspects,
            tsrConfirmedCount: tsrConfirmed,
            tsrMissedCount: tsrMissed,
            routeBreadcrumbs: routeBreadcrumbs,
            eventPins: eventPins,
            aiHealthBadge: TripSummaryReport.AIHealthBadge(
                laneLockPercent: laneLockRatio * 100,
                trackerStabilityScore: trackerStability * 100,
                tsrAccuracyPercent: tsrAccuracy * 100,
                overallScore: overallScore
            )
        )

        currentTrip = report
        isTripActive = false

        if accumulatedDistance >= minimumTripDistanceMeters {
            startParkedTimer()
        }
    }

    func cancelTrip() {
        isTripActive = false
        shouldShowPostTripSummary = false
        parkedTimer?.invalidate()
        parkedTimer = nil
        isParked = false
    }

    func resetForTesting() {
        currentTrip = nil
        isTripActive = false
        shouldShowPostTripSummary = false
        tripStartTime = nil
        tripStartLocation = nil
        lastLocation = nil
        accumulatedDistance = 0
        maxSpeed = 0
        overspeedEvents = 0
        criticalFCWEvents = 0
        fcwWarningEvents = 0
        ldwsDepartures = 0
        laneLockFrames = 0
        totalLaneFrames = 0
        targetSwitches = 0
        oncomingSuspects = 0
        tsrConfirmed = 0
        tsrMissed = 0
        routeBreadcrumbs = []
        eventPins = []
        lastBreadcrumbTime = nil
        lastSpeedKMPH = 0
        lastLimitKMPH = nil
        trackerSwitchEvents = 0
        laneLockLostEvents = 0
        parkedTimer?.invalidate()
        parkedTimer = nil
        isParked = false
    }

    func updateLocation(_ location: CLLocation, speedLimitKMPH: Double?) {
        guard isTripActive else { return }

        let speedKMPH = location.speed * 3.6
        lastSpeedKMPH = speedKMPH
        lastLimitKMPH = speedLimitKMPH

        if speedKMPH > maxSpeed {
            maxSpeed = speedKMPH
        }

        if let limit = speedLimitKMPH, speedKMPH > limit + 5 {
            overspeedEvents += 1
            addEventPin(
                kind: .overspeed,
                coordinate: location.coordinate,
                speedKMPH: speedKMPH,
                limitKMPH: limit
            )
        }

        if let lastLoc = lastLocation {
            let distance = location.distance(from: lastLoc)
            accumulatedDistance += distance
        }
        lastLocation = location

        if tripStartLocation == nil {
            tripStartLocation = location
        }

        let now = Date()
        if lastBreadcrumbTime == nil || now.timeIntervalSince(lastBreadcrumbTime!) >= 5.0 {
            routeBreadcrumbs.append(CodableCoordinate(location.coordinate))
            lastBreadcrumbTime = now
        }
    }

    func recordLaneLock(isLocked: Bool) {
        guard isTripActive else { return }
        totalLaneFrames += 1
        if isLocked {
            laneLockFrames += 1
        } else {
            laneLockLostEvents += 1
            if laneLockLostEvents == 1 || (laneLockLostEvents % 10 == 0) {
                addEventPin(
                    kind: .laneLockLost,
                    coordinate: lastLocation?.coordinate ?? CLLocationCoordinate2D(),
                    speedKMPH: lastSpeedKMPH,
                    limitKMPH: lastLimitKMPH
                )
            }
        }
    }

    func recordCriticalFCW() {
        guard isTripActive else { return }
        criticalFCWEvents += 1
        addEventPin(
            kind: .fcwCritical,
            coordinate: lastLocation?.coordinate ?? CLLocationCoordinate2D(),
            speedKMPH: lastSpeedKMPH,
            limitKMPH: lastLimitKMPH
        )
    }

    func recordFCWWarning() {
        guard isTripActive else { return }
        fcwWarningEvents += 1
        addEventPin(
            kind: .fcwWarning,
            coordinate: lastLocation?.coordinate ?? CLLocationCoordinate2D(),
            speedKMPH: lastSpeedKMPH,
            limitKMPH: lastLimitKMPH
        )
    }

    func recordLDWSDeparture() {
        guard isTripActive else { return }
        ldwsDepartures += 1
        addEventPin(
            kind: .ldwsDeparture,
            coordinate: lastLocation?.coordinate ?? CLLocationCoordinate2D(),
            speedKMPH: lastSpeedKMPH,
            limitKMPH: lastLimitKMPH
        )
    }

    func recordTargetSwitch() {
        guard isTripActive else { return }
        targetSwitches += 1
        trackerSwitchEvents += 1
        if trackerSwitchEvents <= 5 {
            addEventPin(
                kind: .trackerSwitch,
                coordinate: lastLocation?.coordinate ?? CLLocationCoordinate2D(),
                speedKMPH: lastSpeedKMPH,
                limitKMPH: lastLimitKMPH
            )
        }
    }

    func recordOncomingSuspect() {
        guard isTripActive else { return }
        oncomingSuspects += 1
        addEventPin(
            kind: .oncomingSuspect,
            coordinate: lastLocation?.coordinate ?? CLLocationCoordinate2D(),
            speedKMPH: lastSpeedKMPH,
            limitKMPH: lastLimitKMPH
        )
    }

    func recordTSRConfirmed() {
        guard isTripActive else { return }
        tsrConfirmed += 1
    }

    func recordTSRMissed() {
        guard isTripActive else { return }
        tsrMissed += 1
    }

    func recordTSRChange(limitKMPH: Double) {
        guard isTripActive else { return }
        addEventPin(
            kind: .tsrChange,
            coordinate: lastLocation?.coordinate ?? CLLocationCoordinate2D(),
            speedKMPH: lastSpeedKMPH,
            limitKMPH: limitKMPH
        )
    }

    func recordCutIn() {
        guard isTripActive else { return }
        addEventPin(
            kind: .cutIn,
            coordinate: lastLocation?.coordinate ?? CLLocationCoordinate2D(),
            speedKMPH: lastSpeedKMPH,
            limitKMPH: lastLimitKMPH
        )
    }

    private func addEventPin(kind: TripEventPin.EventKind, coordinate: CLLocationCoordinate2D, speedKMPH: Double, limitKMPH: Double?) {
        let pin = TripEventPin(
            id: UUID(),
            timestamp: Date(),
            coordinate: CodableCoordinate(coordinate),
            kind: kind,
            speedKMPH: speedKMPH,
            limitKMPH: limitKMPH,
            metadata: [:]
        )
        eventPins.append(pin)
    }

    private func startParkedTimer() {
        parkedTimer?.invalidate()
        isParked = true
        parkedTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                self.checkParkedDuration()
            }
        }
    }

    private func checkParkedDuration() {
        guard isParked, let trip = currentTrip else {
            parkedTimer?.invalidate()
            parkedTimer = nil
            isParked = false
            return
        }

        let parkedDuration = Date().timeIntervalSince(trip.endTime)
        if parkedDuration >= minimumParkedDurationSeconds {
            shouldShowPostTripSummary = true
            parkedTimer?.invalidate()
            parkedTimer = nil
            isParked = false
        }
    }

    func dismissPostTripSummary() {
        shouldShowPostTripSummary = false
    }

    static func buildReport(from logURL: URL) async throws -> TripSummaryReport {
        let data = try Data(contentsOf: logURL)
        let lines = String(data: data, encoding: .utf8)?.split(separator: "\n") ?? []

        var startTime: Date?
        var endTime: Date?
        var totalDistanceMeters: Double = 0
        var maxSpeedKMPH: Double = 0
        var overspeedEventCount: Int = 0
        var criticalFCWCount: Int = 0
        var fcwWarningCount: Int = 0
        var ldwsDepartureCount: Int = 0
        var laneLockFrames: Int = 0
        var totalLaneFrames: Int = 0
        var targetSwitchCount: Int = 0
        var oncomingSuspectCount: Int = 0
        var tsrConfirmedCount: Int = 0
        var tsrMissedCount: Int = 0
        var routeBreadcrumbs: [CodableCoordinate] = []
        var eventPins: [TripEventPin] = []
        var lastLocation: GPSLocation?
        var lastBreadcrumbTime: Date?

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        for line in lines {
            guard let jsonData = line.data(using: .utf8) else { continue }
            if let log = try? decoder.decode(DiagnosticsLogEntry.self, from: jsonData) {
                if startTime == nil { startTime = log.timestamp }
                endTime = log.timestamp

                if let loc = log.location {
                    let coordinate = CodableCoordinate(CLLocationCoordinate2D(latitude: loc.latitude, longitude: loc.longitude))
                    let speedKMPH = loc.speed * 3.6

                    if speedKMPH > maxSpeedKMPH {
                        maxSpeedKMPH = speedKMPH
                    }

                    if let limit = log.speedLimitKMPH, speedKMPH > limit + 5 {
                        overspeedEventCount += 1
                        eventPins.append(TripEventPin(
                            id: UUID(),
                            timestamp: log.timestamp,
                            coordinate: coordinate,
                            kind: .overspeed,
                            speedKMPH: speedKMPH,
                            limitKMPH: limit,
                            metadata: [:]
                        ))
                    }

                    if let lastLoc = lastLocation {
                        let clLoc = CLLocation(latitude: lastLoc.latitude, longitude: lastLoc.longitude)
                        let newLoc = CLLocation(latitude: loc.latitude, longitude: loc.longitude)
                        totalDistanceMeters += clLoc.distance(from: newLoc)
                    }
                    lastLocation = loc

                    if lastBreadcrumbTime == nil || log.timestamp.timeIntervalSince(lastBreadcrumbTime!) >= 5.0 {
                        routeBreadcrumbs.append(coordinate)
                        lastBreadcrumbTime = log.timestamp
                    }
                }

                switch log.eventType {
                case "fcw_critical":
                    criticalFCWCount += 1
                    if let loc = log.location {
                        eventPins.append(TripEventPin(
                            id: UUID(),
                            timestamp: log.timestamp,
                            coordinate: CodableCoordinate(CLLocationCoordinate2D(latitude: loc.latitude, longitude: loc.longitude)),
                            kind: .fcwCritical,
                            speedKMPH: loc.speed * 3.6,
                            limitKMPH: log.speedLimitKMPH,
                            metadata: [:]
                        ))
                    }
                case "fcw_warning":
                    fcwWarningCount += 1
                    if let loc = log.location {
                        eventPins.append(TripEventPin(
                            id: UUID(),
                            timestamp: log.timestamp,
                            coordinate: CodableCoordinate(CLLocationCoordinate2D(latitude: loc.latitude, longitude: loc.longitude)),
                            kind: .fcwWarning,
                            speedKMPH: loc.speed * 3.6,
                            limitKMPH: log.speedLimitKMPH,
                            metadata: [:]
                        ))
                    }
                case "ldws_departure":
                    ldwsDepartureCount += 1
                    if let loc = log.location {
                        eventPins.append(TripEventPin(
                            id: UUID(),
                            timestamp: log.timestamp,
                            coordinate: CodableCoordinate(CLLocationCoordinate2D(latitude: loc.latitude, longitude: loc.longitude)),
                            kind: .ldwsDeparture,
                            speedKMPH: loc.speed * 3.6,
                            limitKMPH: log.speedLimitKMPH,
                            metadata: [:]
                        ))
                    }
                case "lane_lock":
                    totalLaneFrames += 1
                    if log.laneLocked == true {
                        laneLockFrames += 1
                    }
                case "target_switch":
                    targetSwitchCount += 1
                    if let loc = log.location {
                        eventPins.append(TripEventPin(
                            id: UUID(),
                            timestamp: log.timestamp,
                            coordinate: CodableCoordinate(CLLocationCoordinate2D(latitude: loc.latitude, longitude: loc.longitude)),
                            kind: .trackerSwitch,
                            speedKMPH: loc.speed * 3.6,
                            limitKMPH: log.speedLimitKMPH,
                            metadata: [:]
                        ))
                    }
                case "oncoming_suspect":
                    oncomingSuspectCount += 1
                    if let loc = log.location {
                        eventPins.append(TripEventPin(
                            id: UUID(),
                            timestamp: log.timestamp,
                            coordinate: CodableCoordinate(CLLocationCoordinate2D(latitude: loc.latitude, longitude: loc.longitude)),
                            kind: .oncomingSuspect,
                            speedKMPH: loc.speed * 3.6,
                            limitKMPH: log.speedLimitKMPH,
                            metadata: [:]
                        ))
                    }
                case "tsr_confirmed":
                    tsrConfirmedCount += 1
                case "tsr_missed":
                    tsrMissedCount += 1
                case "tsr_change":
                    if let loc = log.location, let limit = log.speedLimitKMPH {
                        eventPins.append(TripEventPin(
                            id: UUID(),
                            timestamp: log.timestamp,
                            coordinate: CodableCoordinate(CLLocationCoordinate2D(latitude: loc.latitude, longitude: loc.longitude)),
                            kind: .tsrChange,
                            speedKMPH: loc.speed * 3.6,
                            limitKMPH: limit,
                            metadata: [:]
                        ))
                    }
                case "cut_in":
                    if let loc = log.location {
                        eventPins.append(TripEventPin(
                            id: UUID(),
                            timestamp: log.timestamp,
                            coordinate: CodableCoordinate(CLLocationCoordinate2D(latitude: loc.latitude, longitude: loc.longitude)),
                            kind: .cutIn,
                            speedKMPH: loc.speed * 3.6,
                            limitKMPH: log.speedLimitKMPH,
                            metadata: [:]
                        ))
                    }
                default:
                    break
                }
            }
        }

        let laneLockRatio = totalLaneFrames > 0 ? Double(laneLockFrames) / Double(totalLaneFrames) : 0
        let tsrTotal = tsrConfirmedCount + tsrMissedCount
        let tsrAccuracy = tsrTotal > 0 ? Double(tsrConfirmedCount) / Double(tsrTotal) : 1.0
        let trackerStability = targetSwitchCount > 0 ? max(0, 1.0 - Double(targetSwitchCount) / 50.0) : 1.0
        let overallScore = (laneLockRatio * 0.4 + trackerStability * 0.3 + tsrAccuracy * 0.3) * 100

        return TripSummaryReport(
            tripID: UUID(),
            startTime: startTime ?? Date(),
            endTime: endTime ?? Date(),
            totalDistanceMeters: totalDistanceMeters,
            maxSpeedKMPH: maxSpeedKMPH,
            overspeedEventCount: overspeedEventCount,
            criticalFCWCount: criticalFCWCount,
            fcwWarningCount: fcwWarningCount,
            ldwsDepartureCount: ldwsDepartureCount,
            dynamicLaneLockRatio: laneLockRatio,
            targetSwitchCount: targetSwitchCount,
            oncomingSuspectCount: oncomingSuspectCount,
            tsrConfirmedCount: tsrConfirmedCount,
            tsrMissedCount: tsrMissedCount,
            routeBreadcrumbs: routeBreadcrumbs,
            eventPins: eventPins,
            aiHealthBadge: TripSummaryReport.AIHealthBadge(
                laneLockPercent: laneLockRatio * 100,
                trackerStabilityScore: trackerStability * 100,
                tsrAccuracyPercent: tsrAccuracy * 100,
                overallScore: overallScore
            )
        )
    }
}

private struct DiagnosticsLogEntry: Codable {
    let timestamp: Date
    let eventType: String
    let location: GPSLocation?
    let speedLimitKMPH: Double?
    let laneLocked: Bool?
    let speedKMPH: Double?
    let metadata: [String: String]?
}

private struct GPSLocation: Codable {
    let latitude: Double
    let longitude: Double
    let speed: Double
    let heading: Double
    let accuracy: Double
}