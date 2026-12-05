import CoreLocation
import Foundation
import Combine

struct SpeedCamera: Codable, Equatable, Identifiable {
    let id: String
    let lat: Double
    let lon: Double
    let heading: Double?
    let speedLimit: Int
    let name: String

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: lat, longitude: lon)
    }

    var location: CLLocation {
        CLLocation(latitude: lat, longitude: lon)
    }
}

struct VersionedCameraPayload: Codable {
    let version: Int
    let cameras: [SpeedCamera]
}

struct OverpassElement: Codable {
    let type: String
    let id: Int64
    let lat: Double
    let lon: Double
    let tags: [String: String]?
}

struct OverpassResponse: Codable {
    let elements: [OverpassElement]
}

final class SpeedCameraStore: ObservableObject {
    @Published private(set) var approachingCamera: SpeedCamera? = nil
    @Published private(set) var distanceToCameraMeters: Double? = nil

    private var cameras: [SpeedCamera] = []
    private let proximityThresholdMeters: Double = 500.0
    private let headingToleranceDegrees: Double = 35.0

    // Persistence paths
    private let otaDirectory: URL
    private let otaCamerasFile: URL
    private let overpassCamerasFile: URL
    private let userPinnedCamerasFile: URL
    private let otaVersionKey = "speedCameraOTAVersion"
    private let lastOTASyncKey = "lastSpeedCameraOTASync"
    private let lastOverpassSyncKey = "lastOverpassSync"
    private let lastOverpassLocationKey = "lastOverpassSyncLocation"

    // Sync thresholds
    private let otaSyncInterval: TimeInterval = 24 * 60 * 60 // 24 hours
    private let overpassMinDisplacementMeters: Double = 25_000 // 25 km
    private let overpassMinInterval: TimeInterval = 7 * 24 * 60 * 60 // 7 days
    private let overpassSearchRadiusMeters: Double = 30_000 // 30 km
    private let deduplicationRadiusMeters: Double = 50.0 // 50m

    // URLs
    private let githubOTAURL = URL(string: "https://raw.githubusercontent.com/nvqchau/drive-assistant/main/data/vn_speed_cameras.json")!
    private let overpassAPIURL = URL(string: "https://overpass-api.de/api/interpreter")!

    init() {
        // Setup persistence directories
        let documentsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        otaDirectory = documentsURL.appendingPathComponent("SpeedCameras", isDirectory: true)
        otaCamerasFile = otaDirectory.appendingPathComponent("ota_cameras.json")
        overpassCamerasFile = otaDirectory.appendingPathComponent("overpass_cameras.json")
        userPinnedCamerasFile = otaDirectory.appendingPathComponent("user_pinned_cameras.json")

        try? FileManager.default.createDirectory(at: otaDirectory, withIntermediateDirectories: true)

        // Load all camera sources
        loadAllCameras()

        // Trigger OTA sync if not running in tests (runtime check for unit tests)
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil {
            Task { await syncFromGitHubOTAIfNeeded() }
        }
    }

    // MARK: - Camera Loading (4-Tier: User-Pinned > Bundled > OTA > Overpass)

    private func loadAllCameras() {
        var allCameras: [SpeedCamera] = []

        // Tier 0: User-pinned cameras (highest priority, never overwritten)
        let userPinned = loadUserPinnedCameras()
        allCameras.append(contentsOf: userPinned)
        print("SpeedCameraStore: Tier 0 (user-pinned) loaded \(userPinned.count) cameras")

        // Tier 1: Bundled JSON (always present)
        let bundled = Self.loadBundledCameras()
        allCameras.append(contentsOf: bundled)
        print("SpeedCameraStore: Tier 1 (bundled) loaded \(bundled.count) cameras")

        // Tier 2: OTA cameras from GitHub
        let ota = loadOTACameras()
        allCameras.append(contentsOf: ota)
        print("SpeedCameraStore: Tier 2 (OTA) loaded \(ota.count) cameras")

        // Tier 3: Overpass auto-learned cameras
        let overpass = loadOverpassCameras()
        allCameras.append(contentsOf: overpass)
        print("SpeedCameraStore: Tier 3 (Overpass) loaded \(overpass.count) cameras")

        // Deduplicate by coordinate (50m radius), preferring: user-pinned > bundled > OTA > Overpass
        self.cameras = deduplicateCameras(allCameras)
        print("SpeedCameraStore: Total unique cameras after deduplication: \(self.cameras.count)")
    }

    private static func loadBundledCameras() -> [SpeedCamera] {
        guard let url = Bundle.main.url(forResource: "vn_speed_cameras", withExtension: "json") else {
            print("SpeedCameraStore: vn_speed_cameras.json not found in bundle")
            return []
        }
        do {
            let data = try Data(contentsOf: url)
            let (_, cameras) = try parseCameraPayload(data)
            return cameras
        } catch {
            print("SpeedCameraStore: Failed to decode bundled vn_speed_cameras.json: \(error)")
            return []
        }
    }

    private func loadOTACameras() -> [SpeedCamera] {
        guard FileManager.default.fileExists(atPath: otaCamerasFile.path) else { return [] }
        do {
            let data = try Data(contentsOf: otaCamerasFile)
            let (_, cameras) = try Self.parseCameraPayload(data)
            return cameras
        } catch {
            print("SpeedCameraStore: Failed to decode OTA cameras: \(error)")
            return []
        }
    }

    private func loadOverpassCameras() -> [SpeedCamera] {
        guard FileManager.default.fileExists(atPath: overpassCamerasFile.path) else { return [] }
        do {
            let data = try Data(contentsOf: overpassCamerasFile)
            let cameras = try Self.parseOverpassCameraResponse(data)
            return cameras
        } catch {
            print("SpeedCameraStore: Failed to decode Overpass cameras: \(error)")
            return []
        }
    }

    // MARK: - Tier 0: User-Pinned Cameras

    private func loadUserPinnedCameras() -> [SpeedCamera] {
        guard FileManager.default.fileExists(atPath: userPinnedCamerasFile.path) else { return [] }
        do {
            let data = try Data(contentsOf: userPinnedCamerasFile)
            let cameras = try JSONDecoder().decode([SpeedCamera].self, from: data)
            return cameras
        } catch {
            print("SpeedCameraStore: Failed to decode user-pinned cameras: \(error)")
            return []
        }
    }

    private func saveUserPinnedCameras(_ cameras: [SpeedCamera]) {
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(cameras)
            try data.write(to: userPinnedCamerasFile, options: .atomic)
        } catch {
            print("SpeedCameraStore: Failed to save user-pinned cameras: \(error)")
        }
    }

    /// Add a new user-pinned camera at current GPS location (Tier 0 - highest priority)
    func addUserPinnedCamera(at location: CLLocation, speedLimit: Int, name: String) {
        let heading = location.course >= 0 ? location.course : nil
        let id = "user_\(Int(location.coordinate.latitude * 1_000_000))_\(Int(location.coordinate.longitude * 1_000_000))"
        let camera = SpeedCamera(
            id: id,
            lat: location.coordinate.latitude,
            lon: location.coordinate.longitude,
            heading: heading,
            speedLimit: speedLimit,
            name: name
        )
        var userPinned = loadUserPinnedCameras()
        // Remove any existing camera at same coordinate (within 10m)
        userPinned.removeAll { existing in
            existing.coordinate.distance(to: camera.coordinate) <= 10.0
        }
        userPinned.append(camera)
        saveUserPinnedCameras(userPinned)
        reloadAllCameras()
        print("SpeedCameraStore: Added user-pinned camera \(id) at \(location.coordinate)")
    }

    /// Remove a user-pinned camera by ID
    func removeUserPinnedCamera(id: String) {
        var userPinned = loadUserPinnedCameras()
        userPinned.removeAll { $0.id == id }
        saveUserPinnedCameras(userPinned)
        reloadAllCameras()
        print("SpeedCameraStore: Removed user-pinned camera \(id)")
    }

    // MARK: - Payload Parsing

    /// Parses both versioned `{ "version": Int, "cameras": [...] }` and flat `[SpeedCamera]` payloads.
    internal static func parseCameraPayload(_ data: Data) throws -> (version: Int, cameras: [SpeedCamera]) {
        let decoder = JSONDecoder()

        // Try versioned payload first
        if let versioned = try? decoder.decode(VersionedCameraPayload.self, from: data) {
            return (versioned.version, versioned.cameras)
        }

        // Fallback: flat array
        let cameras = try decoder.decode([SpeedCamera].self, from: data)
        return (0, cameras)
    }

    /// Parses Overpass API response into SpeedCamera array
    internal static func parseOverpassCameraResponse(_ data: Data) throws -> [SpeedCamera] {
        let decoder = JSONDecoder()
        let response = try decoder.decode(OverpassResponse.self, from: data)

        var cameras: [SpeedCamera] = []
        var seenCoords = Set<String>()

        for element in response.elements {
            let lat = round(element.lat * 1_000_000) / 1_000_000
            let lon = round(element.lon * 1_000_000) / 1_000_000
            let coordKey = "\(round(lat * 10000)),\(round(lon * 10000))"

            if seenCoords.contains(coordKey) { continue }
            seenCoords.insert(coordKey)

            let tags = element.tags ?? [:]

            // Skip indoor/building/shop surveillance
            let survZone = tags["surveillance"]?.lowercased() ?? ""
            if survZone == "indoor" || survZone == "building" || survZone == "shop" {
                continue
            }

            // Parse speed limit
            let rawSpeed = tags["maxspeed"] ?? ""
            let digits = rawSpeed.filter { $0.isNumber }
            let speedLimit = (Int(digits) ?? 0)
            let finalSpeedLimit = (20...120).contains(speedLimit) ? speedLimit : 60

            // Parse heading/direction
            let rawDir = tags["direction"] ?? ""
            let dirDigits = rawDir.filter { $0.isNumber || $0 == "." }
            let heading = Double(dirDigits).map { $0.truncatingRemainder(dividingBy: 360.0) }

            let name = tags["name"] ?? tags["description"] ?? "Camera giao thông #\(element.id)"
            let id = "osm_vn_\(element.id)"

            cameras.append(SpeedCamera(
                id: id,
                lat: lat,
                lon: lon,
                heading: heading,
                speedLimit: finalSpeedLimit,
                name: name
            ))
        }

        return cameras
    }

    // MARK: - Deduplication

    private func deduplicateCameras(_ cameras: [SpeedCamera]) -> [SpeedCamera] {
        var unique: [SpeedCamera] = []
        var seenCoords: [(lat: Double, lon: Double)] = []

        for camera in cameras {
            let isDuplicate = seenCoords.contains { existing in
                let dist = camera.coordinate.distance(to: CLLocationCoordinate2D(latitude: existing.lat, longitude: existing.lon))
                return dist <= deduplicationRadiusMeters
            }
            if !isDuplicate {
                unique.append(camera)
                seenCoords.append((camera.lat, camera.lon))
            }
        }
        return unique
    }

    // MARK: - Update Logic (Zero-Distance Bearing Fix)

    func update(with location: CLLocation) {
        guard location.speed >= 0, location.course >= 0 else {
            clearApproachingCamera()
            return
        }

        let vehicleCourse = location.course
        let vehicleCoordinate = location.coordinate

        var bestCamera: SpeedCamera? = nil
        var bestDistance: Double = .infinity

        for camera in cameras {
            let cameraCoordinate = camera.coordinate
            let distance = vehicleCoordinate.distance(to: cameraCoordinate)

            guard distance <= proximityThresholdMeters else { continue }

            // Check if camera is ahead: for distance > 25m use bearing-to-camera vs vehicle course;
            // for distance <= 25m (zero-distance singularity), compare vehicle course directly against camera's enforcement heading.
            var isAhead = false
            if distance > 25.0 {
                let bearingToCamera = vehicleCoordinate.bearing(to: cameraCoordinate)
                let headingDelta = abs(normalizeAngle(bearingToCamera - vehicleCourse))
                isAhead = headingDelta <= headingToleranceDegrees
            } else if let cameraHeading = camera.heading {
                let headingDelta = abs(normalizeAngle(vehicleCourse - cameraHeading))
                isAhead = headingDelta <= headingToleranceDegrees
            } else {
                isAhead = true
            }
            guard isAhead else { continue }

            // Camera must also have a compatible heading (if camera has a heading set)
            if let cameraHeading = camera.heading {
                let refAngle = distance > 25.0
                    ? vehicleCoordinate.bearing(to: cameraCoordinate)
                    : vehicleCourse
                let cameraHeadingDelta = abs(normalizeAngle(refAngle - cameraHeading))
                guard cameraHeadingDelta <= headingToleranceDegrees else { continue }
            }

            if distance < bestDistance {
                bestDistance = distance
                bestCamera = camera
            }
        }

        if let camera = bestCamera {
            approachingCamera = camera
            distanceToCameraMeters = bestDistance
        } else {
            clearApproachingCamera()
        }
    }

    private func clearApproachingCamera() {
        approachingCamera = nil
        distanceToCameraMeters = nil
    }

    private func normalizeAngle(_ angle: Double) -> Double {
        var normalized = angle.truncatingRemainder(dividingBy: 360.0)
        if normalized < 0 { normalized += 360.0 }
        if normalized > 180.0 { normalized = 360.0 - normalized }
        return normalized
    }

    // MARK: - Tier 2: GitHub OTA Sync

    func syncFromGitHubOTAIfNeeded() async {
        let lastSync = UserDefaults.standard.object(forKey: lastOTASyncKey) as? Date ?? .distantPast
        guard Date().timeIntervalSince(lastSync) >= otaSyncInterval else {
            print("SpeedCameraStore: OTA sync skipped (last sync: \(lastSync))")
            return
        }

        do {
            let (data, _) = try await URLSession.shared.data(from: githubOTAURL)
            let (remoteVersion, remoteCameras) = try Self.parseCameraPayload(data)

            let storedOTAVersion = UserDefaults.standard.integer(forKey: otaVersionKey)
            guard remoteVersion > storedOTAVersion else {
                print("SpeedCameraStore: OTA version \(remoteVersion) not newer than stored \(storedOTAVersion)")
                UserDefaults.standard.set(Date(), forKey: lastOTASyncKey)
                return
            }

            try data.write(to: otaCamerasFile, options: .atomic)
            UserDefaults.standard.set(remoteVersion, forKey: otaVersionKey)
            UserDefaults.standard.set(Date(), forKey: lastOTASyncKey)

            // Reload and merge
            let newOTACameras = loadOTACameras()
            let oldCount = cameras.count
            reloadAllCameras()
            print("SpeedCameraStore: OTA sync updated from v\(storedOTAVersion) to v\(remoteVersion), cameras: \(oldCount) -> \(cameras.count)")

        } catch {
            print("SpeedCameraStore: OTA sync failed: \(error)")
        }
    }

    // MARK: - Tier 3: Regional Overpass Auto-Learning

    func learnFromOverpassIfNeeded(around location: CLLocation) async {
        let lastSync = UserDefaults.standard.object(forKey: lastOverpassSyncKey) as? Date ?? .distantPast
        let lastLocation = UserDefaults.standard.object(forKey: lastOverpassLocationKey) as? Data
        let lastCoord = lastLocation.flatMap { try? NSKeyedUnarchiver.unarchivedObject(ofClass: CLLocation.self, from: $0) }

        let timeElapsed = Date().timeIntervalSince(lastSync)
        let distanceMoved = lastCoord.map { location.distance(from: $0) } ?? .infinity

        guard timeElapsed >= overpassMinInterval || distanceMoved >= overpassMinDisplacementMeters else {
            print("SpeedCameraStore: Overpass learning skipped (time: \(timeElapsed)s, distance: \(distanceMoved)m)")
            return
        }

        let query = """
        [out:json][timeout:30];
        (
          node(around:\(Int(overpassSearchRadiusMeters)),\(location.coordinate.latitude),\(location.coordinate.longitude))["highway"="speed_camera"];
          node(around:\(Int(overpassSearchRadiusMeters)),\(location.coordinate.latitude),\(location.coordinate.longitude))["enforcement"];
          node(around:\(Int(overpassSearchRadiusMeters)),\(location.coordinate.latitude),\(location.coordinate.longitude))["man_made"="surveillance"]["surveillance:type"="camera"];
        );
        out body;
        """

        var request = URLRequest(url: overpassAPIURL)
        request.httpMethod = "POST"
        request.httpBody = "data=\(query)".data(using: .utf8)
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("DriveAssistant-VN/1.0", forHTTPHeaderField: "User-Agent")

        do {
            let (data, _) = try await URLSession.shared.data(for: request)
            let newCameras = try Self.parseOverpassCameraResponse(data)

            // Merge with existing Overpass cameras (deduplicate)
            let existingOverpass = loadOverpassCameras()
            let merged = deduplicateCameras(existingOverpass + newCameras)

            // Persist merged Overpass cameras
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let mergedData = try encoder.encode(merged)
            try mergedData.write(to: overpassCamerasFile, options: .atomic)

            // Update sync metadata
            let locationData = try? NSKeyedArchiver.archivedData(withRootObject: location, requiringSecureCoding: false)
            UserDefaults.standard.set(locationData, forKey: lastOverpassLocationKey)
            UserDefaults.standard.set(Date(), forKey: lastOverpassSyncKey)

            // Reload all cameras
            let oldCount = cameras.count
            reloadAllCameras()
            print("SpeedCameraStore: Overpass learning added \(newCameras.count) new cameras, total: \(oldCount) -> \(cameras.count)")

        } catch {
            print("SpeedCameraStore: Overpass learning failed: \(error)")
        }
    }

    private func reloadAllCameras() {
        loadAllCameras()
    }

    // MARK: - Test Helpers

    /// Expose cameras for testing
    var allCameras: [SpeedCamera] { cameras }
}

extension CLLocationCoordinate2D {
    func distance(to coordinate: CLLocationCoordinate2D) -> CLLocationDistance {
        let location1 = CLLocation(latitude: latitude, longitude: longitude)
        let location2 = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        return location1.distance(from: location2)
    }

    func bearing(to coordinate: CLLocationCoordinate2D) -> Double {
        let lat1 = latitude * .pi / 180.0
        let lon1 = longitude * .pi / 180.0
        let lat2 = coordinate.latitude * .pi / 180.0
        let lon2 = coordinate.longitude * .pi / 180.0

        let dLon = lon2 - lon1

        let y = sin(dLon) * cos(lat2)
        let x = cos(lat1) * sin(lat2) - sin(lat1) * cos(lat2) * cos(dLon)
        let bearing = atan2(y, x) * 180.0 / .pi

        var result = bearing
        if result < 0 { result += 360.0 }
        return result
    }
}