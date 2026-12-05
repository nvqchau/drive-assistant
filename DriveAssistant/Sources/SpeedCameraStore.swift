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

final class SpeedCameraStore: ObservableObject {
    @Published private(set) var approachingCamera: SpeedCamera? = nil
    @Published private(set) var distanceToCameraMeters: Double? = nil

    private let cameras: [SpeedCamera]
    private let proximityThresholdMeters: Double = 500.0
    private let headingToleranceDegrees: Double = 35.0

    init() {
        self.cameras = Self.loadCameras()
    }

    private static func loadCameras() -> [SpeedCamera] {
        guard let url = Bundle.main.url(forResource: "vn_speed_cameras", withExtension: "json") else {
            print("SpeedCameraStore: vn_speed_cameras.json not found in bundle")
            return []
        }
        do {
            let data = try Data(contentsOf: url)
            let decoder = JSONDecoder()
            let cameras = try decoder.decode([SpeedCamera].self, from: data)
            print("SpeedCameraStore: Loaded \(cameras.count) cameras from bundle")
            return cameras
        } catch {
            print("SpeedCameraStore: Failed to decode vn_speed_cameras.json: \(error)")
            return []
        }
    }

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

            // Only consider cameras within proximity threshold
            guard distance <= proximityThresholdMeters else { continue }

            // Check if camera is ahead: for distance > 25m use bearing-to-camera vs vehicle course;
            // for distance <= 25m (zero-distance singularity), compare vehicle course directly against camera's enforcement heading.
            var isAhead = false
            if distance > 25.0 {
                let bearingToCamera = vehicleCoordinate.bearing(to: cameraCoordinate)
                let headingDelta = abs(normalizeAngle(bearingToCamera - vehicleCourse))
                isAhead = headingDelta <= headingToleranceDegrees
            } else if let cameraHeading = camera.heading {
                // At/near camera: match vehicle heading to camera's enforcement direction
                let headingDelta = abs(normalizeAngle(vehicleCourse - cameraHeading))
                isAhead = headingDelta <= headingToleranceDegrees
            } else {
                // Two-way camera (nil heading): allow approach from either direction along road axis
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

            // Prefer closest matching camera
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