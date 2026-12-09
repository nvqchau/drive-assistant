import Foundation
import CoreLocation
import SwiftUI
import Metal

/// Evaluates live system readiness for the Pre-Drive Setup wizard.
/// Reads directly from `DriveAssistantModel` subsystems (CameraManager, MotionManager, LocationManager).
@MainActor
struct PreDriveCheckEvaluator {
    /// Aggregated readiness status for the pre-drive system check.
    struct PreDriveCheckStatus: Equatable {
        let cameraReady: Bool
        let aiModelsReady: Bool
        let gpsReady: Bool
        let motionReady: Bool
        let mountCalibrated: Bool

        // AI Compute Engine & Thermal
        let metalGPUAvailable: Bool
        let computeAcceleratorLabel: String
        let isThermalHealthy: Bool

        /// Overall readiness: all subsystems green.
        var isFullyReady: Bool {
            cameraReady && aiModelsReady && gpsReady && motionReady && mountCalibrated
        }

        /// Number of ready subsystems (0...5).
        var readyCount: Int {
            [cameraReady, aiModelsReady, gpsReady, motionReady, mountCalibrated].filter { $0 }.count
        }
    }

    /// Evaluates current readiness from the model.
    /// - Parameter model: The live `DriveAssistantModel` instance.
    /// - Returns: A `PreDriveCheckStatus` with individual and aggregate readiness.
    static func evaluate(model: DriveAssistantModel) -> PreDriveCheckStatus {
        let cameraReady = model.camera.cameraAuthorizationStatus == .authorized
        let aiModelsReady = model.camera.isModelReady
        let gpsReady = model.location.horizontalAccuracy >= 0 && model.location.horizontalAccuracy <= 30
        let motionReady = model.motion.isActive
        let mountCalibrated = model.motion.hasSavedMountProfile || model.motion.isAutoCalibrated

        // AI Compute Engine detection
        let metalDevice = MTLCreateSystemDefaultDevice()
        let metalGPUAvailable = metalDevice != nil
        #if targetEnvironment(simulator)
        let computeAcceleratorLabel = "CPU Simulation"
        #else
        let computeAcceleratorLabel = "Apple Neural Engine + Metal GPU"
        #endif

        // Thermal health
        let isThermalHealthy = ProcessInfo.processInfo.thermalState != .critical

        return PreDriveCheckStatus(
            cameraReady: cameraReady,
            aiModelsReady: aiModelsReady,
            gpsReady: gpsReady,
            motionReady: motionReady,
            mountCalibrated: mountCalibrated,
            metalGPUAvailable: metalGPUAvailable,
            computeAcceleratorLabel: computeAcceleratorLabel,
            isThermalHealthy: isThermalHealthy
        )
    }
}

/// Hardware-only readiness (camera + AI + motion). Excludes GPS and mount calibration.
/// Used to gate Step 1 "Next" in PreDriveSetupView — allows proceeding even if GPS/mount not ready.
@MainActor
struct HardwareReadinessEvaluator {
    struct HardwareStatus: Equatable {
        let cameraReady: Bool
        let aiModelsReady: Bool
        let motionReady: Bool

        var isHardwareReady: Bool {
            cameraReady && aiModelsReady && motionReady
        }
    }

    static func evaluate(model: DriveAssistantModel) -> HardwareStatus {
        let cameraReady = model.camera.cameraAuthorizationStatus == .authorized
        let aiModelsReady = model.camera.isModelReady
        let motionReady = model.motion.isActive

        return HardwareStatus(
            cameraReady: cameraReady,
            aiModelsReady: aiModelsReady,
            motionReady: motionReady
        )
    }
}