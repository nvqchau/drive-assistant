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

struct SpeedSample: Codable, Equatable, Identifiable {
    let id: UUID
    let timestamp: Date
    let speedKMPH: Double
    let limitKMPH: Double?

    init(id: UUID = UUID(), timestamp: Date, speedKMPH: Double, limitKMPH: Double?) {
        self.id = id
        self.timestamp = timestamp
        self.speedKMPH = speedKMPH
        self.limitKMPH = limitKMPH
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
    let speedSamples: [SpeedSample]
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
    @Published var shouldShowPostTripSummary = false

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
    private var speedSamples: [SpeedSample] = []
    private var lastBreadcrumbTime: Date?
    private var lastSpeedKMPH: Double = 0
    private var lastLimitKMPH: Double?
    private var trackerSwitchEvents: Int = 0
    private var laneLockLostEvents: Int = 0
    private var lastSpeedSampleTime: Date?

    private let minimumTripDistanceMeters: Double = 1000
    private let minimumParkedDurationSeconds: Double = 90
    private var parkedTimer: Timer?
    private var isParked = false
    private var autoShowPostTripSummary = false

    private init() {}

    func startTrip(autoShowPostTripSummary: Bool = false) {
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
        speedSamples = []
        lastBreadcrumbTime = nil
        lastSpeedKMPH = 0
        lastLimitKMPH = nil
        trackerSwitchEvents = 0
        laneLockLostEvents = 0
        lastSpeedSampleTime = nil
        isTripActive = true
        shouldShowPostTripSummary = false
        self.autoShowPostTripSummary = autoShowPostTripSummary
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
            speedSamples: speedSamples,
            aiHealthBadge: TripSummaryReport.AIHealthBadge(
                laneLockPercent: laneLockRatio * 100,
                trackerStabilityScore: trackerStability * 100,
                tsrAccuracyPercent: tsrAccuracy * 100,
                overallScore: overallScore
            )
        )

        currentTrip = report
        isTripActive = false

        if accumulatedDistance >= minimumTripDistanceMeters && autoShowPostTripSummary {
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
        speedSamples = []
        lastBreadcrumbTime = nil
        lastSpeedKMPH = 0
        lastLimitKMPH = nil
        trackerSwitchEvents = 0
        laneLockLostEvents = 0
        lastSpeedSampleTime = nil
        parkedTimer?.invalidate()
        parkedTimer = nil
        isParked = false
        autoShowPostTripSummary = false
    }

    func updateLocation(_ location: CLLocation, speedLimitKMPH: Double?) {
        guard isTripActive else { return }

        let speedKMPH = location.speed >= 0 ? location.speed * 3.6 : 0.0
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

        // Record speed sample every 5s for Swift Charts timeline
        if lastSpeedSampleTime == nil || now.timeIntervalSince(lastSpeedSampleTime!) >= 5.0 {
            speedSamples.append(SpeedSample(timestamp: now, speedKMPH: speedKMPH, limitKMPH: speedLimitKMPH))
            lastSpeedSampleTime = now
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
        if parkedDuration >= minimumParkedDurationSeconds && autoShowPostTripSummary {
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
        var speedSamples: [SpeedSample] = []
        var lastLocation: CLLocation?
        var lastBreadcrumbTime: Date?
        var lastSpeedSampleTime: Date?

        // For distance integration from speedKMPH * dt
        var prevTimestamp: Date?
        var prevSpeedKMPH: Double = 0

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        for line in lines {
            guard let jsonData = line.data(using: .utf8) else { continue }
            if let event = try? decoder.decode(DiagnosticEvent.self, from: jsonData) {
                if startTime == nil { startTime = event.timestamp }
                endTime = event.timestamp

                // Track max speed from event.speedKMPH
                if let speedKMPH = event.speedKMPH, speedKMPH > maxSpeedKMPH {
                    maxSpeedKMPH = speedKMPH
                }

                // Parse lat/lon from event.details if present
                let eventCoordinate = extractCoordinateFromDetails(event.details) ?? lastLocation?.coordinate

                // Record speed sample every 5s for Swift Charts timeline
                if let speedKMPH = event.speedKMPH {
                    if lastSpeedSampleTime == nil || event.timestamp.timeIntervalSince(lastSpeedSampleTime!) >= 5.0 {
                        speedSamples.append(SpeedSample(timestamp: event.timestamp, speedKMPH: speedKMPH, limitKMPH: nil))
                        lastSpeedSampleTime = event.timestamp
                    }
                }

                // Add breadcrumb from parsed coordinate (throttle to every 5s like live recording)
                if let coord = eventCoordinate, coord.latitude != 0 || coord.longitude != 0 {
                    if lastBreadcrumbTime == nil || event.timestamp.timeIntervalSince(lastBreadcrumbTime!) >= 5.0 {
                        routeBreadcrumbs.append(CodableCoordinate(coord))
                        lastBreadcrumbTime = event.timestamp
                    }
                }

                // Process event types
                switch event.type {
                case "alert_state_changed":
                    let details = event.details ?? ""
                    if details.contains("state=critical") {
                        criticalFCWCount += 1
                        if let speedKMPH = event.speedKMPH,
                           let coord = eventCoordinate {
                            eventPins.append(TripEventPin(
                                id: UUID(),
                                timestamp: event.timestamp,
                                coordinate: CodableCoordinate(coord),
                                kind: .fcwCritical,
                                speedKMPH: speedKMPH,
                                limitKMPH: nil,
                                metadata: [:]
                            ))
                        }
                    } else if details.contains("state=warning") {
                        fcwWarningCount += 1
                        if let speedKMPH = event.speedKMPH,
                           let coord = eventCoordinate {
                            eventPins.append(TripEventPin(
                                id: UUID(),
                                timestamp: event.timestamp,
                                coordinate: CodableCoordinate(coord),
                                kind: .fcwWarning,
                                speedKMPH: speedKMPH,
                                limitKMPH: nil,
                                metadata: [:]
                            ))
                        }
                    }
                case "overspeed_alert":
                    overspeedEventCount += 1
                    if let speedKMPH = event.speedKMPH,
                       let limit = extractSpeedLimitFromDetails(event.details),
                       let coord = eventCoordinate {
                        eventPins.append(TripEventPin(
                            id: UUID(),
                            timestamp: event.timestamp,
                            coordinate: CodableCoordinate(coord),
                            kind: .overspeed,
                            speedKMPH: speedKMPH,
                            limitKMPH: limit,
                            metadata: [:]
                        ))
                    }
                case "ldws_departure_alert":
                    ldwsDepartureCount += 1
                    if let speedKMPH = event.speedKMPH,
                       let coord = eventCoordinate {
                        eventPins.append(TripEventPin(
                            id: UUID(),
                            timestamp: event.timestamp,
                            coordinate: CodableCoordinate(coord),
                            kind: .ldwsDeparture,
                            speedKMPH: speedKMPH,
                            limitKMPH: nil,
                            metadata: [:]
                        ))
                    }
                case "ldws_mode_changed":
                    // LDWS mode change - could track but not a countable event
                    break
                case "ldws_debug":
                    // Parse dynamic lane lock state from ldws_debug events
                    let details = event.details ?? ""
                    if details.contains("dynamic=true") || details.contains("dynamic=false") {
                        totalLaneFrames += 1
                        if details.contains("dynamic=true") {
                            laneLockFrames += 1
                        }
                    }
                    break
                case "target_switched_track_id":
                    targetSwitchCount += 1
                    if let speedKMPH = event.speedKMPH,
                       let coord = eventCoordinate {
                        eventPins.append(TripEventPin(
                            id: UUID(),
                            timestamp: event.timestamp,
                            coordinate: CodableCoordinate(coord),
                            kind: .trackerSwitch,
                            speedKMPH: speedKMPH,
                            limitKMPH: nil,
                            metadata: [:]
                        ))
                    }
                case "oncoming_lane_suspect":
                    oncomingSuspectCount += 1
                    if let speedKMPH = event.speedKMPH,
                       let coord = eventCoordinate {
                        eventPins.append(TripEventPin(
                            id: UUID(),
                            timestamp: event.timestamp,
                            coordinate: CodableCoordinate(coord),
                            kind: .oncomingSuspect,
                            speedKMPH: speedKMPH,
                            limitKMPH: nil,
                            metadata: [:]
                        ))
                    }
                case "tsr_state":
                    let details = event.details ?? ""
                    if details.contains("P127_confirmed") {
                        tsrConfirmedCount += 1
                    } else if details.contains("tsr_tt38_statutory") {
                        tsrMissedCount += 1
                    }
                case "cut_in_detected", "cut_in_promoted":
                    if let speedKMPH = event.speedKMPH,
                       let coord = eventCoordinate {
                        eventPins.append(TripEventPin(
                            id: UUID(),
                            timestamp: event.timestamp,
                            coordinate: CodableCoordinate(coord),
                            kind: .cutIn,
                            speedKMPH: speedKMPH,
                            limitKMPH: nil,
                            metadata: [:]
                        ))
                    }
                case "session_started", "session_stopped", "manual_export", "logs_cleared":
                    // Meta events - ignore for stats
                    break
                default:
                    // Unknown event type - ignore
                    break
                }

                // Update lastLocation from parsed coordinate for fallback
                if let coord = eventCoordinate {
                    lastLocation = CLLocation(latitude: coord.latitude, longitude: coord.longitude)
                }

                // Integrate distance from speedKMPH * dt (not event.distanceMeters which is lead-vehicle gap)
                if let speedKMPH = event.speedKMPH, speedKMPH > 0 {
                    if let prevTs = prevTimestamp {
                        let dt = min(30.0, max(0.0, event.timestamp.timeIntervalSince(prevTs)))
                        let distance = (prevSpeedKMPH / 3.6) * dt // prevSpeedKMPH km/h -> m/s * dt
                        totalDistanceMeters += distance
                    }
                    prevTimestamp = event.timestamp
                    prevSpeedKMPH = speedKMPH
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
            speedSamples: speedSamples,
            aiHealthBadge: TripSummaryReport.AIHealthBadge(
                laneLockPercent: laneLockRatio * 100,
                trackerStabilityScore: trackerStability * 100,
                tsrAccuracyPercent: tsrAccuracy * 100,
                overallScore: overallScore
            )
        )
    }

    private static func extractSpeedLimitFromDetails(_ details: String?) -> Double? {
        guard let details = details else { return nil }
        // details format: "speedKMPH=60.0, limit=50, toleranceKmh=3.0"
        let components = details.split(separator: ",")
        for comp in components {
            let parts = comp.split(separator: "=")
            if parts.count == 2, parts[0].trimmingCharacters(in: .whitespaces) == "limit",
               let limit = Double(parts[1].trimmingCharacters(in: .whitespaces)) {
                return limit
            }
        }
        return nil
    }

    /// Extracts coordinate from event.details string if present.
    /// Expected format: "lat=16.4637, lon=107.5909" or similar key=value pairs.
    private static func extractCoordinateFromDetails(_ details: String?) -> CLLocationCoordinate2D? {
        guard let details = details else { return nil }
        var lat: Double?
        var lon: Double?

        let components = details.split(separator: ",")
        for comp in components {
            let parts = comp.split(separator: "=")
            if parts.count == 2 {
                let key = parts[0].trimmingCharacters(in: .whitespaces)
                let value = parts[1].trimmingCharacters(in: .whitespaces)
                if key == "lat", let v = Double(value) {
                    lat = v
                } else if key == "lon", let v = Double(value) {
                    lon = v
                }
            }
        }

        if let lat = lat, let lon = lon {
            return CLLocationCoordinate2D(latitude: lat, longitude: lon)
        }
        return nil
    }
}