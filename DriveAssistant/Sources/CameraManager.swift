import AVFoundation
import SwiftUI
import CoreML
import ImageIO
import os
import Vision
import UIKit
import QuartzCore

struct VehicleObservation: Identifiable {
    let id = UUID()
    let boundingBox: CGRect
    let distance: Double
}

final class CameraManager: NSObject, ObservableObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    @Published private(set) var leadVehicleDistance: Double?
    @Published private(set) var leadVehicleBox: CGRect?
    @Published private(set) var cameraFrameSize = CGSize(width: 1280, height: 720)
    @Published private(set) var thermalState: ProcessInfo.ThermalState = ProcessInfo.processInfo.thermalState
    @Published var cameraAuthorizationStatus: AVAuthorizationStatus = .notDetermined
    @Published var isModelReady: Bool = false
    @Published private(set) var leadVehicleConfidence: Float = 0
    @Published private(set) var outOfROIVehicles: [(CGRect, Float, String)] = []
    @Published private(set) var inROIVehicles: [(CGRect, Float, String)] = []

    // Traffic sign detector (TSR)
    let trafficSignDetector = TrafficSignDetector()

    // TSR enable toggle (set from DriveAssistantModel)
    var enableSpeedSignRecognition: Bool = true

    // Live camera ambient luminance
    @Published private(set) var isLowLightScene: Bool = false
    @Published private(set) var hasValidCameraBrightness: Bool = false

    // Test helpers for camera brightness state
    func setCameraBrightnessForTest(hasValid: Bool, isLowLight: Bool) {
        DispatchQueue.main.async {
            self.hasValidCameraBrightness = hasValid
            self.isLowLightScene = isLowLight
        }
    }

    // Test helpers for authorization and model ready state
    func setCameraAuthorizationStatusForTest(_ status: AVAuthorizationStatus) {
        DispatchQueue.main.async {
            self.cameraAuthorizationStatus = status
        }
    }

    func setModelReadyForTest(_ ready: Bool) {
        DispatchQueue.main.async {
            self.isModelReady = ready
        }
    }

    // Static cache for shared VNCoreMLModel (loaded once per process)
    private static var sharedVisionModel: VNCoreMLModel?
    private static let modelLock = NSLock()

    let session = AVCaptureSession()
    private let output = AVCaptureVideoDataOutput()
    @Published var currentSpeedKMPH: Double = 0
    @Published var currentYawRateRadPerSec: Double = 0
    var laneDetector: LaneDetector?
    private let sessionQueue = DispatchQueue(label: "drive-assistant.session", qos: .userInitiated)
    private let queue = DispatchQueue(label: "drive-assistant.camera", qos: .userInitiated)
    private var visionModel: VNCoreMLModel?
    private var isConfigured = false
    private var lastInference = CACurrentMediaTime()
    private let fairInferenceInterval = 1.0 / 6.5
    private let seriousInferenceInterval = 1.0 / 5.0
    private let criticalInferenceInterval = 1.0 / 2.5
    private var baselineInferenceFPS = 10.0
    private var warmupFrameCount = 0
    private var warmupTotalDuration: TimeInterval = 0
    private var warmupComplete = false
    private let calibrationLock = NSLock()
    private var calibrationFactor: Double = 1.40
    private let laneOffsetLock = NSLock()
    private var laneCenterOffsetX: Double = 0.02
    private let horizonLock = NSLock()
    private var horizonFilterEnabled: Bool = true
    private var horizonY: Double = 0.45
    private var orientationObserver: NSObjectProtocol?
    private var runtimeErrorObserver: NSObjectProtocol?
    private let orientationLock = NSLock()
    private var diagnostics: DiagnosticsLogStore?
    private var hasLoggedFrameFormat = false
    private var trackedBox: CGRect?
    private var trackedBoxTimestamp = CACurrentMediaTime()
    private var pendingBox: CGRect?
    private var pendingBoxFrames = 0
    private var lastDetectionLogTime = CACurrentMediaTime()
    private var frameCount = 0
    private var inferenceCount = 0
    private var performanceWindowStart = CACurrentMediaTime()
    private var thermalObserver: NSObjectProtocol?
    private let thermalLock = NSLock()
    private let trackingLock = NSLock() // Protects trackedBox and trackedBoxTimestamp
    private let frameLock = NSLock()
    private var latestFramePixelBuffer: CVPixelBuffer?
    private var currentThermalState = ProcessInfo.processInfo.thermalState
    private var cachedVideoOrientation: AVCaptureVideoOrientation = .landscapeRight
    private var cachedVisionOrientation: CGImagePropertyOrientation = .up
    private let logger = Logger(subsystem: "vn.ai.driveassistant", category: "Camera")

    // ByteTracker for persistent vehicle tracking
    private let byteTracker = ByteTracker()
    @Published private(set) var leadVehicleTrackID: Int? = nil

    // Video Replay
    @Published var isReplayingVideo: Bool = false
    var replayPlayer: AVPlayer?  // Internal for CameraPreview access
    private var replayPlayerItem: AVPlayerItem?
    private var videoOutput: AVPlayerItemVideoOutput?
    private var replayDisplayLink: CADisplayLink?
    private var replayEndObserver: NSObjectProtocol?
    private let replayTargetFPS: TimeInterval = 1.0 / 15.0
    private var lastReplayFrameTime: TimeInterval = 0
    private var temporaryReplayURL: URL?
    private var hasExtractedReplayFrame = false

    // Camera brightness sampling (every ~1.5s)
    private var lastBrightnessSampleTime: TimeInterval = 0
    private let brightnessSampleInterval: TimeInterval = 1.5
    private let lowLightThreshold: Double = 1.2    // switch to night
    private let daylightThreshold: Double = 2.2    // switch back to day (hysteresis)

    // Unified model thermal throttling (4 Hz nominal, 2 Hz on .fair/.serious)
    private var lastTSRProcessTime: TimeInterval = 0
    private let baseTSRInterval: TimeInterval = 0.25
    private let thermalTSRInterval: TimeInterval = 0.5

    override init() {
        super.init()
        updateCachedOrientation(for: UIDevice.current.orientation)
        // DO NOT call UIDevice.current.beginGeneratingDeviceOrientationNotifications()
        // It crashes on iOS 26 Simulator when deinit runs on background thread
        orientationObserver = NotificationCenter.default.addObserver(
            forName: UIDevice.orientationDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            DispatchQueue.main.async {
                self?.updateVideoOrientation()
            }
        }
        runtimeErrorObserver = NotificationCenter.default.addObserver(
            forName: NSNotification.Name.AVCaptureSessionRuntimeError,
            object: session,
            queue: .main
        ) { [weak self] notification in
            let error = notification.userInfo?[AVCaptureSessionErrorKey] as? NSError
            self?.logger.error("Capture session runtime error: domain=\(error?.domain ?? "unknown", privacy: .public) code=\(error?.code ?? -1, privacy: .public)")
        }
        thermalObserver = NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.updateThermalState()
        }
        updateThermalState()
        loadModelAsync()
        cameraAuthorizationStatus = AVCaptureDevice.authorizationStatus(for: .video)
    }

    func setLaneCenterOffsetX(_ offset: Double) {
        laneOffsetLock.lock()
        laneCenterOffsetX = offset
        laneOffsetLock.unlock()
    }

    private var currentLaneCenterOffsetX: Double {
        laneOffsetLock.lock()
        defer { laneOffsetLock.unlock() }
        return laneCenterOffsetX
    }

    func setHorizonFilterEnabled(_ enabled: Bool) {
        horizonLock.lock()
        horizonFilterEnabled = enabled
        horizonLock.unlock()
    }

    func updateHorizonY(_ y: Double) {
        horizonLock.lock()
        horizonY = max(0.25, min(0.65, y))
        horizonLock.unlock()
    }

    func setEffectiveHorizonY(_ y: Double) {
        horizonLock.lock()
        horizonY = max(0.25, min(0.65, y))
        horizonLock.unlock()
    }

    private var currentHorizonY: Double {
        horizonLock.lock()
        defer { horizonLock.unlock() }
        return horizonY
    }

    var isHorizonFilterEnabled: Bool {
        horizonLock.lock()
        defer { horizonLock.unlock() }
        return horizonFilterEnabled
    }

    private func loadModelAsync() {
        // Fast path: use statically cached model if already loaded
        if let cached = Self.sharedVisionModel {
            DispatchQueue.main.async {
                self.visionModel = cached
                self.isModelReady = true
                self.logger.info("Unified ADAS model loaded from static cache")
            }
            return
        }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let modelConfiguration = MLModelConfiguration()
            modelConfiguration.computeUnits = .cpuAndNeuralEngine
            let extensions = ["mlmodelc"]
            var loaded = false
            for ext in extensions {
                if let modelURL = Bundle.main.url(forResource: "vn_adas_unified_ios16", withExtension: ext),
                   let model = try? MLModel(contentsOf: modelURL, configuration: modelConfiguration),
                   let visionModel = try? VNCoreMLModel(for: model) {
                    // Cache for all future instances
                    Self.modelLock.lock()
                    Self.sharedVisionModel = visionModel
                    Self.modelLock.unlock()

                    DispatchQueue.main.async {
                        self.visionModel = visionModel
                        self.isModelReady = true
                        self.logger.info("Unified ADAS model loaded and cached from .\(ext)")
                    }
                    loaded = true
                    break
                }
            }
            if !loaded {
                DispatchQueue.main.async {
                    self.logger.error("Failed to load Unified ADAS model (tried .mlmodelc)")
                }
            }
        }
    }

    func attachDiagnostics(_ diagnostics: DiagnosticsLogStore) {
        self.diagnostics = diagnostics
        trafficSignDetector.attachDiagnostics(diagnostics)
    }

    func setCalibrationFactor(_ factor: Double) {
        calibrationLock.lock()
        calibrationFactor = factor
        calibrationLock.unlock()
    }

    deinit {
        if let orientationObserver {
            NotificationCenter.default.removeObserver(orientationObserver)
        }
        if let runtimeErrorObserver {
            NotificationCenter.default.removeObserver(runtimeErrorObserver)
        }
        if let thermalObserver {
            NotificationCenter.default.removeObserver(thermalObserver)
        }
        // DO NOT call UIDevice.current.endGeneratingDeviceOrientationNotifications()
        // It crashes on iOS 26 Simulator when deinit runs on background thread

        // Clean up replay resources - inline to avoid @Published property access from deinit
        replayDisplayLink?.invalidate()
        replayDisplayLink = nil

        if let observer = replayEndObserver {
            NotificationCenter.default.removeObserver(observer)
            replayEndObserver = nil
        }

        replayPlayer?.pause()
        replayPlayer = nil
        replayPlayerItem = nil
        videoOutput = nil

        if let tempURL = temporaryReplayURL {
            try? FileManager.default.removeItem(at: tempURL)
            temporaryReplayURL = nil
        }

        frameLock.lock()
        latestFramePixelBuffer = nil
        frameLock.unlock()
    }

    /// Thread-safe snapshot of the latest camera frame as UIImage
    /// AVCaptureConnection.videoOrientation already rotates the CVPixelBuffer, so no extra orientation needed
    func snapshotCameraImage() -> UIImage? {
        frameLock.lock()
        defer { frameLock.unlock() }
        
        guard let pixelBuffer = latestFramePixelBuffer else { return nil }
        
        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        let context = CIContext()
        
        guard let cgImage = context.createCGImage(ciImage, from: ciImage.extent) else {
            return nil
        }
        
        return UIImage(cgImage: cgImage)
    }

    func start() {
        logger.info("Camera start requested")
        let currentStatus = AVCaptureDevice.authorizationStatus(for: .video)
        DispatchQueue.main.async { self.cameraAuthorizationStatus = currentStatus }
        
        switch currentStatus {
        case .authorized:
            configureAndStartSession()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                guard let self else { return }
                let status = AVCaptureDevice.authorizationStatus(for: .video)
                DispatchQueue.main.async { self.cameraAuthorizationStatus = status }
                self.logger.info("Camera permission result: \(granted ? "granted" : "denied", privacy: .public)")
                if granted {
                    self.configureAndStartSession()
                }
            }
        case .denied, .restricted:
            logger.warning("Camera access denied/restricted")
        @unknown default:
            logger.warning("Unknown camera authorization status")
        }
    }

    private func configureAndStartSession() {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.logger.info("Configuring capture session")
            self.configureIfNeeded()
            self.logger.info("Starting capture session")
            self.session.startRunning()
            self.logger.info("Capture session running: \(self.session.isRunning, privacy: .public)")
            DispatchQueue.main.async {
                self.updateVideoOrientation()
            }
        }
    }

    func stop() {
        logger.info("Camera stop requested")
        sessionQueue.async { [weak self] in
            guard let self, self.session.isRunning else { return }
            self.session.stopRunning()
            self.logger.info("Capture session stopped")
        }
        // Reset camera brightness state, lead vehicle, and ByteTracker
        DispatchQueue.main.async {
            self.hasValidCameraBrightness = false
            self.isLowLightScene = false
            self.trackingLock.lock()
            self.leadVehicleTrackID = nil
            self.trackingLock.unlock()
            self.byteTracker.reset()
        }
    }

    // MARK: - Video Replay Pipeline

    func startVideoReplay(url: URL) {
        logger.info("Starting video replay: \(url.lastPathComponent, privacy: .public)")
        stop()
        stopVideoReplayInternal()

        self.temporaryReplayURL = url

        let asset = AVAsset(url: url)
        let playerItem = AVPlayerItem(asset: asset)
        self.replayPlayerItem = playerItem

        let pixelBufferAttributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ]
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: pixelBufferAttributes)
        output.requestNotificationOfMediaDataChange(withAdvanceInterval: replayTargetFPS)
        playerItem.add(output)
        self.videoOutput = output

        let player = AVPlayer(playerItem: playerItem)
        self.replayPlayer = player

        self.replayEndObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: playerItem,
            queue: .main
        ) { [weak self] _ in
            guard let self, self.isReplayingVideo else { return }
            self.logger.info("Video replay reached end, looping")
            self.replayPlayer?.seek(to: .zero)
            self.replayPlayer?.play()
        }

        self.lastReplayFrameTime = CACurrentMediaTime()
        self.replayDisplayLink = CADisplayLink(target: self, selector: #selector(processReplayFrame))
        self.replayDisplayLink?.preferredFrameRateRange = CAFrameRateRange(minimum: 15, maximum: 15, preferred: 15)
        self.replayDisplayLink?.add(to: .main, forMode: .common)

        player.play()

        DispatchQueue.main.async {
            self.isReplayingVideo = true
            NotificationCenter.default.post(name: .init("CameraReplayStateChanged"), object: self)
            // Re-initialize LaneDetector with clean Kalman filters and active state for this replay session
            self.laneDetector?.resetDynamicLanes()
            self.laneDetector?.start()
        }
        self.logger.info("Video replay started at 15 FPS")
        Task { await diagnostics?.record(type: "video_replay_started", details: "filename=\(url.lastPathComponent)") }
    }

    func stopVideoReplay() {
        logger.info("Stopping video replay")
        stopVideoReplayInternal()
        DispatchQueue.main.async {
            self.isReplayingVideo = false
            NotificationCenter.default.post(name: .init("CameraReplayStateChanged"), object: self)
        }
        Task { await diagnostics?.record(type: "video_replay_stopped", details: "") }
        start()
    }

    private func stopVideoReplayInternal() {
        replayDisplayLink?.invalidate()
        replayDisplayLink = nil

        if let observer = replayEndObserver {
            NotificationCenter.default.removeObserver(observer)
            replayEndObserver = nil
        }

        replayPlayer?.pause()
        replayPlayer = nil
        replayPlayerItem = nil
        videoOutput = nil
        hasExtractedReplayFrame = false

        if let tempURL = temporaryReplayURL {
            try? FileManager.default.removeItem(at: tempURL)
            logger.info("Removed temporary replay file: \(tempURL.lastPathComponent, privacy: .public)")
            temporaryReplayURL = nil
        }

        frameLock.lock()
        latestFramePixelBuffer = nil
        frameLock.unlock()

        // Reset LaneDetector dynamic lanes so stale LaneCarpet never persists on live HUD
        laneDetector?.resetDynamicLanes()

        // Reset ByteTracker so stale tracks never leak across video replays
        byteTracker.reset()
        DispatchQueue.main.async {
            self.trackingLock.lock()
            self.leadVehicleTrackID = nil
            self.trackingLock.unlock()
            self.leadVehicleBox = nil
            self.leadVehicleDistance = nil
            self.leadVehicleConfidence = 0
            self.inROIVehicles = []
            self.outOfROIVehicles = []
        }
    }

    /// Test-only helper to simulate leadVehicleTrackID change via Combine publisher
    internal func setLeadVehicleTrackIDForTest(_ id: Int?) {
        if Thread.isMainThread {
            self.trackingLock.lock()
            self.leadVehicleTrackID = id
            self.trackingLock.unlock()
        } else {
            DispatchQueue.main.sync {
                self.trackingLock.lock()
                self.leadVehicleTrackID = id
                self.trackingLock.unlock()
            }
        }
    }

    /// Test-only helper to simulate leadVehicleDistance for testing alert logic
    internal func setTestLeadVehicleDistance(_ distance: Double) {
        DispatchQueue.main.async {
            self.leadVehicleDistance = distance
        }
    }

    /// Test-only helper to simulate leadVehicleBox for testing alert logic
    internal func setTestLeadVehicleBox(_ box: CGRect) {
        DispatchQueue.main.async {
            self.leadVehicleBox = box
        }
    }

    @objc private func processReplayFrame() {
        let now = CACurrentMediaTime()
        guard now - lastReplayFrameTime >= replayTargetFPS,
              let videoOutput,
              let playerItem = replayPlayerItem,
              playerItem.status == .readyToPlay else { return }

        // Prefer host time for sync, but fall back to playerItem.currentTime() if no new buffer
        // (software H.264 decode on headless CI can lag hostTime behind player time)
        let hostItemTime = videoOutput.itemTime(forHostTime: CACurrentMediaTime())
        var itemTime = hostItemTime
        var pixelBuffer: CVPixelBuffer?

        if !videoOutput.hasNewPixelBuffer(forItemTime: hostItemTime) {
            let playerItemTime = playerItem.currentTime()
            if videoOutput.hasNewPixelBuffer(forItemTime: playerItemTime) {
                itemTime = playerItemTime
                pixelBuffer = videoOutput.copyPixelBuffer(forItemTime: itemTime, itemTimeForDisplay: nil)
            } else if !hasExtractedReplayFrame {
                // On busy headless CI, synthetic MP4 loops to .zero before software H.264 delivers a new buffer.
                // Probe CMTime.zero once to extract the first frame after loop.
                if videoOutput.hasNewPixelBuffer(forItemTime: .zero) {
                    itemTime = .zero
                    pixelBuffer = videoOutput.copyPixelBuffer(forItemTime: .zero, itemTimeForDisplay: nil)
                    hasExtractedReplayFrame = true
                }
            }
        } else {
            pixelBuffer = videoOutput.copyPixelBuffer(forItemTime: itemTime, itemTimeForDisplay: nil)
        }

        guard let finalPixelBuffer = pixelBuffer else { return }

        lastReplayFrameTime = now

        let frameSize = CGSize(width: CVPixelBufferGetWidth(finalPixelBuffer), height: CVPixelBufferGetHeight(finalPixelBuffer))
        if cameraFrameSize != frameSize {
            DispatchQueue.main.async { [weak self] in
                self?.cameraFrameSize = frameSize
            }
        }

        frameLock.lock()
        latestFramePixelBuffer = finalPixelBuffer
        frameLock.unlock()

        let thermal = thermalStateForInference()
        // LaneDetector: run at ~10 FPS nominal, ~6.5 FPS fair, ~5 FPS serious, ~2.5 FPS critical (on 15 FPS capture)
        if thermal != .critical {
            let runLaneDetector: Bool
            switch thermal {
            case .serious:
                runLaneDetector = (frameCount % 3 == 0)  // ~5 FPS at 15 FPS capture
            case .fair:
                runLaneDetector = (frameCount % 2 == 0)  // ~7.5 FPS at 15 FPS capture
            case .nominal:
                runLaneDetector = true  // ~15 FPS at 15 FPS capture
            @unknown default:
                runLaneDetector = true
            }
            if runLaneDetector {
                laneDetector?.processFrame(pixelBuffer: finalPixelBuffer, speedKMPH: currentSpeedKMPH, yawRateRadPerSec: currentYawRateRadPerSec)
            }
        }

        autoreleasepool {
            let inferenceStart = CACurrentMediaTime()
            guard let visionModel else { return }
            let request = VNCoreMLRequest(model: visionModel) { [weak self] request, error in
                if let error {
                    self?.logger.error("Vision request failed: \(error.localizedDescription, privacy: .public)")
                    return
                }
                self?.recordInferenceDuration(CACurrentMediaTime() - inferenceStart)
                // Use .up orientation for desk replay videos so they're never upside-down
                self?.handle(request: request, pixelBuffer: finalPixelBuffer, orientation: .up)
            }
            request.imageCropAndScaleOption = .scaleFill
            request.regionOfInterest = CGRect(x: 0, y: 0, width: 1, height: 1)
            // Use .up orientation for desk replay videos
            do {
                try VNImageRequestHandler(cvPixelBuffer: finalPixelBuffer, orientation: .up).perform([request])
            } catch {
                logger.error("Vision handler failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private func configureIfNeeded() {
        guard !isConfigured else { return }
        session.beginConfiguration()
        session.sessionPreset = .hd1280x720
        defer { session.commitConfiguration(); isConfigured = true }
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
              let input = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input) else {
            logger.error("Unable to create or add the rear wide-angle camera input")
            return
        }
        session.addInput(input)
        configureFrameRate(for: device)
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: queue)
        guard session.canAddOutput(output) else {
            logger.error("Unable to add video data output")
            return
        }
        session.addOutput(output)
        updateVideoOrientation()
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        updateVideoOrientation(connection: connection)
        frameCount += 1
        recordPerformanceIfNeeded()
        let thermalState = thermalStateForInference()
        let now = CACurrentMediaTime()
        let interval = inferenceInterval(for: thermalState)
        guard now - lastInference >= interval, let visionModel else { return }
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            logger.error("Capture frame has no pixel buffer")
            return
        }
        let frameSize = CGSize(width: CVPixelBufferGetWidth(pixelBuffer), height: CVPixelBufferGetHeight(pixelBuffer))
        if cameraFrameSize != frameSize {
            DispatchQueue.main.async { [weak self] in
                self?.cameraFrameSize = frameSize
            }
        }

        // Store latest frame for snapshot (no manual retain needed - ARC handles it)
        frameLock.lock()
        latestFramePixelBuffer = pixelBuffer
        frameLock.unlock()

        if !hasLoggedFrameFormat {
            hasLoggedFrameFormat = true
            Task { await diagnostics?.record(type: "camera_frame_format", details: "width=\(CVPixelBufferGetWidth(pixelBuffer)), height=\(CVPixelBufferGetHeight(pixelBuffer)), videoOrientation=\(videoOrientation)") }
        }
        lastInference = now
        inferenceCount += 1

        // Sample camera ambient brightness every ~1.5s
        if now - lastBrightnessSampleTime >= brightnessSampleInterval {
            lastBrightnessSampleTime = now
            sampleCameraBrightness(sampleBuffer: sampleBuffer)
        }

        // Feed frame to lane detector: runs on every inference (inference already throttled to ~10/6.5/5/2.5 FPS by thermal state)
        let thermal = thermalStateForInference()
        if thermal != .critical {
            laneDetector?.processFrame(pixelBuffer: pixelBuffer, speedKMPH: currentSpeedKMPH, yawRateRadPerSec: currentYawRateRadPerSec)
        }

        autoreleasepool {
            let inferenceStart = CACurrentMediaTime()
            let request = VNCoreMLRequest(model: visionModel) { [weak self] request, error in
                if let error {
                    self?.logger.error("Vision request failed: \(error.localizedDescription, privacy: .public)")
                    return
                }
                self?.recordInferenceDuration(CACurrentMediaTime() - inferenceStart)
                self?.handle(request: request, pixelBuffer: pixelBuffer, orientation: self?.visionOrientation)
            }
            // Use .scaleFill to match 640x640 unified training aspect ratio (YOLO bbox coords preserved)
            request.imageCropAndScaleOption = .scaleFill
            request.regionOfInterest = CGRect(x: 0, y: 0, width: 1, height: 1)
            let orientation = visionOrientation
            do {
                try VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: orientation).perform([request])
            } catch {
                logger.error("Vision handler failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private func sampleCameraBrightness(sampleBuffer: CMSampleBuffer) {
        // Try EXIF brightness value first
        if let exifDict = CMGetAttachment(sampleBuffer, key: kCGImagePropertyExifDictionary, attachmentModeOut: nil) as? [String: Any],
           let brightnessValue = exifDict[kCGImagePropertyExifBrightnessValue as String] as? Double {
            updateBrightnessState(brightnessValue)
            return
        }
        
        // Fallback: compute average luma from pixel buffer
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let brightness = computeAverageLuma(pixelBuffer: pixelBuffer)
        updateBrightnessState(brightness)
    }
    
    private func computeAverageLuma(pixelBuffer: CVPixelBuffer) -> Double {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        
        guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else { return 1.0 }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        
        // Sample every 8th pixel for performance
        var totalLuma: Double = 0
        var sampleCount = 0
        let sampleStride = 8
        
        for y in stride(from: 0, to: height, by: sampleStride) {
            let rowPtr = baseAddress.advanced(by: y * bytesPerRow).assumingMemoryBound(to: UInt8.self)
            for x in stride(from: 0, to: width, by: sampleStride) {
                let pixelOffset = x * 4 // Assuming BGRA/ARGB 32-bit
                if pixelOffset + 2 < bytesPerRow {
                    let b = Double(rowPtr[pixelOffset])
                    let g = Double(rowPtr[pixelOffset + 1])
                    let r = Double(rowPtr[pixelOffset + 2])
                    // Standard luma coefficients (Rec. 709)
                    let luma = 0.2126 * r + 0.7152 * g + 0.0722 * b
                    totalLuma += luma
                    sampleCount += 1
                }
            }
        }
        
        guard sampleCount > 0 else { return 1.0 }
        let avgLuma = totalLuma / Double(sampleCount)
        // Normalize to EV-like scale (0-255 -> roughly -3 to +3 EV)
        return (avgLuma / 255.0) * 6.0 - 3.0
    }
    
    private func updateBrightnessState(_ brightnessEV: Double) {
        DispatchQueue.main.async {
            self.hasValidCameraBrightness = true
            if !self.isLowLightScene && brightnessEV < self.lowLightThreshold {
                self.isLowLightScene = true
                Task { await self.diagnostics?.record(type: "camera_brightness_night", details: "brightnessEV=\(brightnessEV)") }
            } else if self.isLowLightScene && brightnessEV > self.daylightThreshold {
                self.isLowLightScene = false
                Task { await self.diagnostics?.record(type: "camera_brightness_day", details: "brightnessEV=\(brightnessEV)") }
            }
        }
    }

    private func recordInferenceDuration(_ duration: TimeInterval) {
        recordWarmupDuration(duration)
        guard duration >= 0.25 else { return }
        logger.warning("Slow Vision inference: \(duration, privacy: .public)s")
        Task { await diagnostics?.record(type: "slow_inference", details: "durationSeconds=\(duration), thermalState=\(String(describing: thermalStateForInference()))") }
    }

    private func recordWarmupDuration(_ duration: TimeInterval) {
        guard !warmupComplete else { return }
        warmupFrameCount += 1
        warmupTotalDuration += duration
        guard warmupFrameCount >= 5 else { return }
        let averageMilliseconds = warmupTotalDuration / Double(warmupFrameCount) * 1000
        baselineInferenceFPS = averageMilliseconds < 40 ? 10 : 6
        warmupComplete = true
        Task { await diagnostics?.record(type: "vision_warmup_completed", details: "frames=5, averageLatencyMS=\(averageMilliseconds), baselineFPS=\(baselineInferenceFPS), computeUnits=cpuAndNeuralEngine") }
        logger.info("Vision warm-up complete: average latency \(averageMilliseconds, privacy: .public) ms, baseline \(self.baselineInferenceFPS, privacy: .public) FPS")
    }

    private func inferenceInterval(for state: ProcessInfo.ThermalState) -> TimeInterval {
        switch state {
        case .critical:
            return criticalInferenceInterval
        case .serious:
            return seriousInferenceInterval
        case .fair:
            return fairInferenceInterval
        case .nominal:
            return 1.0 / baselineInferenceFPS
        @unknown default:
            return 1.0 / baselineInferenceFPS
        }
    }

    private func recordPerformanceIfNeeded() {
        let now = CACurrentMediaTime()
        let elapsed = now - performanceWindowStart
        guard elapsed >= 5 else { return }
        let captureFPS = Double(frameCount) / elapsed
        let inferenceFPS = Double(inferenceCount) / elapsed
        Task { await diagnostics?.record(type: "camera_performance", details: "captureFPS=\(captureFPS), inferenceFPS=\(inferenceFPS), thermalState=\(String(describing: thermalStateForInference()))") }
        frameCount = 0
        inferenceCount = 0
        performanceWindowStart = now
    }

    private func configureFrameRate(for device: AVCaptureDevice) {
        let targetFrameDuration = CMTime(value: 1, timescale: 15)
        guard device.activeFormat.videoSupportedFrameRateRanges.contains(where: {
            $0.minFrameRate <= 15 && $0.maxFrameRate >= 15
        }) else {
            logger.warning("15 FPS not supported by active camera format")
            return
        }
        do {
            try device.lockForConfiguration()
            device.activeVideoMinFrameDuration = targetFrameDuration
            device.activeVideoMaxFrameDuration = targetFrameDuration
            device.unlockForConfiguration()
            logger.info("Camera frame rate limited to 15 FPS")
        } catch {
            logger.error("Unable to configure camera frame rate: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func updateThermalState() {
        let state = ProcessInfo.processInfo.thermalState
        thermalLock.lock()
        let wasCritical = currentThermalState == .critical
        let changed = currentThermalState != state
        currentThermalState = state
        thermalLock.unlock()
        thermalState = state
        guard changed else { return }
        Task { await diagnostics?.record(type: "thermal_state_changed", details: "state=\(String(describing: state))") }
        logger.warning("Thermal state changed: \(String(describing: state), privacy: .public)")
        if state == .critical {
            DispatchQueue.main.async { [weak self] in
                self?.leadVehicleDistance = nil
                self?.leadVehicleBox = nil
            }
        } else if wasCritical {
            trackingLock.lock()
            trackedBox = nil
            trackedBoxTimestamp = CACurrentMediaTime()
            trackingLock.unlock()
            // Reset ByteTracker on thermal recovery
            byteTracker.reset()
            DispatchQueue.main.async {
                self.trackingLock.lock()
                self.leadVehicleTrackID = nil
                self.trackingLock.unlock()
            }
            Task { await diagnostics?.record(type: "thermal_recovery_tracking_reset", details: "state=\(String(describing: state))") }
        }
    }

    private func thermalStateForInference() -> ProcessInfo.ThermalState {
        thermalLock.lock()
        defer { thermalLock.unlock() }
        return currentThermalState
    }

    func updateVideoOrientation() {
        updateCachedOrientation(for: UIDevice.current.orientation)
        updateVideoOrientation(connection: output.connection(with: .video))
    }

    private func updateVideoOrientation(connection: AVCaptureConnection?) {
        guard let connection, connection.isVideoOrientationSupported else { return }
        connection.videoOrientation = videoOrientation
    }

    private func updateCachedOrientation(for deviceOrientation: UIDeviceOrientation) {
        guard let videoOrientation = Self.videoOrientation(for: deviceOrientation),
              let visionOrientation = Self.visionOrientation(for: deviceOrientation) else {
            return
        }
        orientationLock.lock()
        let changed = cachedVideoOrientation != videoOrientation || cachedVisionOrientation != visionOrientation
        cachedVideoOrientation = videoOrientation
        cachedVisionOrientation = visionOrientation
        orientationLock.unlock()
        if changed {
            Task { await diagnostics?.record(type: "camera_orientation_changed", orientation: String(describing: deviceOrientation), details: "video=\(videoOrientation), vision=\(visionOrientation)") }
        }
    }

    private static func videoOrientation(for deviceOrientation: UIDeviceOrientation) -> AVCaptureVideoOrientation? {
        switch deviceOrientation {
        case .landscapeLeft: return .landscapeRight
        case .landscapeRight: return .landscapeLeft
        case .faceUp, .faceDown, .unknown, .portrait, .portraitUpsideDown:
            return nil
        @unknown default:
            return nil
        }
    }

    private static func visionOrientation(for deviceOrientation: UIDeviceOrientation) -> CGImagePropertyOrientation? {
        switch deviceOrientation {
        case .landscapeLeft: return .up
        case .landscapeRight: return .down
        case .faceUp, .faceDown, .unknown, .portrait, .portraitUpsideDown:
            return nil
        @unknown default:
            return nil
        }
    }

    var videoOrientation: AVCaptureVideoOrientation {
        orientationLock.lock()
        defer { orientationLock.unlock() }
        return cachedVideoOrientation
    }

    private var visionOrientation: CGImagePropertyOrientation {
        orientationLock.lock()
        defer { orientationLock.unlock() }
        return cachedVisionOrientation
    }

    private func handle(request: VNRequest, pixelBuffer: CVPixelBuffer, orientation: CGImagePropertyOrientation? = nil) {
        let now = CACurrentMediaTime()
        // Get ALL observations from unified model (vehicles + traffic signs)
        let allObservations = request.results as? [VNRecognizedObjectObservation] ?? []

        // Use .up for replay, visionOrientation for live camera
        let tsrOrientation = orientation ?? visionOrientation

        // Forward ALL observations to TrafficSignDetector for TSR processing (single-pass unified inference)
        if enableSpeedSignRecognition {
            // Thermal throttling for TSR (4 Hz nominal, 2 Hz on .fair/.serious)
            let currentThermal = thermalStateForInference()
            let tsrInterval = (currentThermal == .nominal) ? baseTSRInterval : thermalTSRInterval
            if now - lastTSRProcessTime >= tsrInterval {
                lastTSRProcessTime = now
                trafficSignDetector.setThermalState(currentThermal)
                trafficSignDetector.setVisionOrientation(tsrOrientation)
                trafficSignDetector.processObservations(allObservations, pixelBuffer: pixelBuffer, orientation: tsrOrientation)
            }
        }

        // Filter vehicle observations for FCW pipeline
        // Lower initial threshold to 0.15 to feed ByteTracker (handles low-conf dips via Stage 2)
        let candidates = allObservations.compactMap { observation -> (CGRect, Float, String)? in
            guard let label = observation.labels.first,
                  ["car", "truck", "bus", "motorcycle", "motorbike"].contains(label.identifier) else { return nil }
            guard label.confidence >= 0.15 else { return nil }
            let box = observation.boundingBox
            guard box.width >= 0.025, box.height >= 0.025 else { return nil }
            return (box, label.confidence, label.identifier)
        }

        let laneOffset = currentLaneCenterOffsetX
        let horizonEnabled = isHorizonFilterEnabled
        let horizonY = currentHorizonY

        // True vanishing-point physics: ceiling is horizonY - 0.04 (tires on ground)
        // Only reject detections whose BOTTOM edge sits ABOVE the true horizon
        // Tall vehicles (trucks/buses) with roofs above horizon are KEPT
        let ceilingY = horizonEnabled ? horizonY - 0.04 : horizonY

        let horizonFiltered = mergeOverlappingDetections(candidates).filter { observation in
            let box = observation.0

            if horizonEnabled {
                let boxBottomYFromTop = 1.0 - box.minY
                if boxBottomYFromTop < ceilingY {
                    return false
                }
            }
            return true
        }

        // Ego-vehicle hood exclusion: discard very wide detections touching very bottom of frame
        // Tightened from 0.88/0.55 to 0.96/0.80 to keep close SUVs directly ahead
        let hoodFiltered = horizonFiltered.filter { observation in
            let box = observation.0
            let boxBottomYFromTop = 1.0 - box.minY
            return !(boxBottomYFromTop >= 0.96 && box.width > 0.80)
        }

        // Run ByteTracker on hood-filtered detections (preserves track IDs through low-conf dips)
        let trackedVehicles = byteTracker.update(detections: hoodFiltered)

        // Read leadVehicleTrackID under trackingLock for thread safety
        let currentLeadID: Int?
        trackingLock.lock()
        currentLeadID = leadVehicleTrackID
        trackingLock.unlock()

        // Filter vehicles by lane membership (dynamic lanes or static ROI fallback)
        // Includes predictive cut-in detection using 1.5s Kalman trajectory projection
        let filtered = filterVehiclesByLane(
            trackedVehicles.map { ($0.boundingBox, $0.confidence, $0.label) },
            trackedVehicles: trackedVehicles,
            laneOffset: laneOffset,
            frameSize: cameraFrameSize
        )
        let inROI = filtered.inROI
        let outOfROI = filtered.outOfROI

        DispatchQueue.main.async {
            self.inROIVehicles = inROI
            self.outOfROIVehicles = outOfROI
        }

        // Build inROITrackIDs: trackIDs of inROI vehicles (must have timeSinceUpdate == 0)
        let inROITrackIDs = Set(inROI.compactMap { candidate in
            trackedVehicles.first(where: { $0.boundingBox == candidate.0 && $0.timeSinceUpdate == 0 })?.trackID
        })

        // Thread-safe lead track selection with coasting logic
        let (usableTracks, selectedTrack) = self.selectUsableAndLeadTrack(
            from: trackedVehicles,
            currentLeadID: currentLeadID,
            inROITrackIDs: inROITrackIDs
        )

        // Diagnostic: log oncoming lane suspect when lead switches to a track on left side
        if let selectedTrack,
           let currentLeadID = currentLeadID,
           selectedTrack.trackID != currentLeadID,
           selectedTrack.boundingBox.midX < 0.35 {
            Task { await diagnostics?.record(type: "oncoming_lane_suspect", details: "trackID=\(selectedTrack.trackID), midX=\(selectedTrack.boundingBox.midX)") }
        }

        logDetectionFrame(inROI, selected: selectedTrack.map { ($0.boundingBox, $0.confidence, $0.label) })
        guard let selectedTrack else {
            if trackedBox != nil && now - trackedBoxTimestamp < 0.20 {
                return
            }
            self.trackedBox = nil
            DispatchQueue.main.async {
                self.leadVehicleDistance = nil
                self.leadVehicleBox = nil
                self.leadVehicleConfidence = 0
                self.trackingLock.lock()
                self.leadVehicleTrackID = nil
                self.trackingLock.unlock()
            }
            return
        }

        let smoothedBox = smoothTrackedBox(selectedTrack.boundingBox)
        let realWidth: Double
        switch selectedTrack.label {
        case "car": realWidth = 1.8
        case "truck", "bus": realWidth = 2.5
        case "motorcycle", "motorbike": realWidth = 0.75
        default: realWidth = 1.8
        }
        calibrationLock.lock()
        let factor = calibrationFactor
        calibrationLock.unlock()
        let normalizedBoxWidth = Double(smoothedBox.width)
        guard normalizedBoxWidth > 0 else { return }
        let distance = (realWidth * factor) / normalizedBoxWidth
        DispatchQueue.main.async {
            self.leadVehicleDistance = distance
            self.leadVehicleBox = smoothedBox
            self.leadVehicleConfidence = selectedTrack.confidence
            self.trackingLock.lock()
            self.leadVehicleTrackID = selectedTrack.trackID
            self.trackingLock.unlock()
        }
    }

    private func selectLeadVehicle(from observations: [(CGRect, Float, String)]) -> (CGRect, Float, String)? {
        guard !observations.isEmpty else {
            pendingBox = nil
            pendingBoxFrames = 0
            return nil
        }
        trackingLock.lock()
        let currentTrackedBox = self.trackedBox
        trackingLock.unlock()
        
        if let trackedBox = currentTrackedBox {
            let matching = observations.filter { isPlausibleContinuation(from: trackedBox, to: $0.0) }
            if let closestMatch = closestVehicle(in: matching) {
                pendingBox = nil
                pendingBoxFrames = 0
                return closestMatch
            }

            guard let candidate = closestVehicle(in: observations) else { return nil }
            if let pendingBox, isPlausiblePendingMatch(from: pendingBox, to: candidate.0) {
                self.pendingBox = candidate.0
                pendingBoxFrames += 1
            } else {
                pendingBox = candidate.0
                pendingBoxFrames = 1
            }
            guard pendingBoxFrames >= 3 else { return nil }
            
            trackingLock.lock()
            self.trackedBox = nil
            trackingLock.unlock()

            pendingBox = nil
            pendingBoxFrames = 0
            Task { await diagnostics?.record(type: "target_switched", details: "newBox=\(candidate.0.debugDescription), confidence=\(candidate.1), label=\(candidate.2)") }
            // Oncoming lane suspect diagnostic — tighten threshold to 0.10 (was 0.035)
            // Use dynamic left edge when UFLDv2 has high confidence (>0.5)
            let laneOffset = currentLaneCenterOffsetX
            let leftLaneConf = laneDetector?.leftLaneConfidence ?? 0
            let frameSize = cameraFrameSize
            let dynamicLeftEdge = (leftLaneConf > 0.5 && frameSize.width > 0) ? (laneDetector?.getLaneEdgesAtY(0.95, imageSize: frameSize)?.left ?? 0) : 0
            let suspectThreshold = dynamicLeftEdge > 0 ? dynamicLeftEdge : ((0.5 + laneOffset) - 0.10)
            if candidate.0.midX < suspectThreshold {
                Task { await diagnostics?.record(type: "oncoming_lane_suspect", details: "midX=\(String(format: "%.3f", candidate.0.midX)), box=\(candidate.0.debugDescription), laneOffset=\(String(format: "%.3f", laneOffset)), dynamicLeftEdge=\(String(format: "%.3f", dynamicLeftEdge)), confidence=\(candidate.1), label=\(candidate.2)") }
            }
            return candidate
        }
        pendingBox = nil
        pendingBoxFrames = 0
        let candidate = closestVehicle(in: observations)
        // Oncoming lane suspect diagnostic for first selection — tighten threshold to 0.10
        if let candidate {
            let laneOffset = currentLaneCenterOffsetX
            let leftLaneConf = laneDetector?.leftLaneConfidence ?? 0
            let frameSize = cameraFrameSize
            let dynamicLeftEdge = (leftLaneConf > 0.5 && frameSize.width > 0) ? (laneDetector?.getLaneEdgesAtY(0.95, imageSize: frameSize)?.left ?? 0) : 0
            let suspectThreshold = dynamicLeftEdge > 0 ? dynamicLeftEdge : ((0.5 + laneOffset) - 0.10)
            if candidate.0.midX < suspectThreshold {
                Task { await diagnostics?.record(type: "oncoming_lane_suspect", details: "midX=\(String(format: "%.3f", candidate.0.midX)), box=\(candidate.0.debugDescription), laneOffset=\(String(format: "%.3f", laneOffset)), dynamicLeftEdge=\(String(format: "%.3f", dynamicLeftEdge)), confidence=\(candidate.1), label=\(candidate.2)") }
            }
        }
        return candidate
    }

    // MARK: - Thread-Safe Lead Track Selection & Coasting Helper

    /// Selects usable tracks (including coasting lead) and the lead track to lock.
    /// Protects leadVehicleTrackID reads on queue via trackingLock.
    /// - Parameters:
    ///   - trackedVehicles: All tracked vehicles from ByteTracker
    ///   - currentLeadID: Current leadVehicleTrackID (read under trackingLock)
    ///   - inROITrackIDs: Set of trackIDs currently in ROI (must have timeSinceUpdate == 0)
    /// - Returns: (usable tracks for downstream, selected lead track to lock)
    internal func selectUsableAndLeadTrack(
        from trackedVehicles: [TrackedVehicle],
        currentLeadID: Int?,
        inROITrackIDs: Set<Int>
    ) -> (usable: [TrackedVehicle], selectedLead: TrackedVehicle?) {
        // usable = active tracks (timeSinceUpdate == 0) + coasting lead (timeSinceUpdate <= 3)
        let usable = trackedVehicles.filter { track in
            track.timeSinceUpdate == 0 || (currentLeadID != nil && track.trackID == currentLeadID! && track.timeSinceUpdate <= 3)
        }

        // inROI tracks (timeSinceUpdate == 0 by construction) are candidates for NEW lead acquisition
        let inROITracks = usable.filter { inROITrackIDs.contains($0.trackID) }

        // Penalize/exclude tracks hugging far-left edge (oncoming traffic on left side of frame)
        // when a valid centered in-lane vehicle exists
        let leftEdgeTracks = inROITracks.filter { track in
            track.boundingBox.minX <= 0.02 && track.boundingBox.maxX < 0.35
        }
        let centeredTracks = inROITracks.filter { track in
            track.boundingBox.midX >= 0.35 && track.boundingBox.midX <= 0.65
        }

        // If we have centered in-lane tracks, exclude left-edge tracks from selection
        let candidateTracks = !centeredTracks.isEmpty ? inROITracks.filter { !leftEdgeTracks.contains($0) } : inROITracks

        var selectedLead: TrackedVehicle? = nil

        // FIRST: If we have a current lead ID and it's in usable (active or coasting <=3), retain it
        // UNLESS a significantly closer inROI track preempts it
        if let currentLeadID = currentLeadID,
           let currentTrack = usable.first(where: { $0.trackID == currentLeadID }) {
            // Check if any candidate track is significantly closer (preempts distant coasting lead)
            let currentBottom = 1.0 - currentTrack.boundingBox.minY
            let closerTrack = candidateTracks.first { track in
                guard track.trackID != currentLeadID else { return false }
                let trackBottom = 1.0 - track.boundingBox.minY
                return trackBottom > currentBottom + 0.06
            }
            selectedLead = closerTrack ?? currentTrack
        } else if let closest = candidateTracks.max(by: { a, b in
            // SECOND: No current lead in usable - pick closest candidate track
            let aBottom = 1.0 - a.boundingBox.minY
            let bBottom = 1.0 - b.boundingBox.minY
            return aBottom < bBottom
        }) {
            selectedLead = closest
        }
        // Coasting lead (timeSinceUpdate > 0) is NEVER selected as NEW lock - only retained if already currentLeadID

        return (usable, selectedLead)
    }

    private func isPlausibleContinuation(from previous: CGRect, to candidate: CGRect) -> Bool {
        if intersectionOverUnion(previous, candidate) >= 0.10 {
            return true
        }
        let widthRatio = candidate.width / max(previous.width, 0.001)
        let heightRatio = candidate.height / max(previous.height, 0.001)
        return centerDistance(previous, candidate) <= 0.10 &&
            abs(previous.midY - candidate.midY) <= 0.14 &&
            (0.55...1.80).contains(widthRatio) &&
            (0.55...1.80).contains(heightRatio)
    }

    private func isPlausiblePendingMatch(from previous: CGRect, to candidate: CGRect) -> Bool {
        intersectionOverUnion(previous, candidate) >= 0.05 || centerDistance(previous, candidate) <= 0.14
    }

    private func logDetectionFrame(_ observations: [(CGRect, Float, String)], selected: (CGRect, Float, String)?) {
        let now = CACurrentMediaTime()
        guard now - lastDetectionLogTime >= 1 else { return }
        lastDetectionLogTime = now
        let candidates = observations.map {
            String(format: "%@ conf=%.2f box=(%.3f,%.3f,%.3f,%.3f)", $0.2, $0.1, $0.0.minX, $0.0.minY, $0.0.width, $0.0.height)
        }.joined(separator: ";")
        let selectedDetails = selected.map {
            String(format: "%@ conf=%.2f box=(%.3f,%.3f,%.3f,%.3f)", $0.2, $0.1, $0.0.minX, $0.0.minY, $0.0.width, $0.0.height)
        } ?? "none"
        Task { await diagnostics?.record(type: "detection_frame", details: "candidateCount=\(observations.count), candidates=[\(candidates)], selected=\(selectedDetails), tracked=\(trackedBox?.debugDescription ?? "none"), pendingFrames=\(pendingBoxFrames)") }
    }

    private func closestVehicle(in observations: [(CGRect, Float, String)]) -> (CGRect, Float, String)? {
        observations.max { lhs, rhs in
            let lhsBottom = 1 - lhs.0.minY
            let rhsBottom = 1 - rhs.0.minY
            if abs(lhsBottom - rhsBottom) < 0.01 {
                return lhs.0.width < rhs.0.width
            }
            return lhsBottom < rhsBottom
        }
    }

    private func mergeOverlappingDetections(_ observations: [(CGRect, Float, String)]) -> [(CGRect, Float, String)] {
        var merged: [(CGRect, Float, String)] = []
        for observation in observations {
            guard let index = merged.firstIndex(where: { intersectionOverUnion($0.0, observation.0) > 0.30 }) else {
                merged.append(observation)
                continue
            }
            let existing = merged[index]
            let label = existing.1 >= observation.1 ? existing.2 : observation.2
            merged[index] = (existing.0.union(observation.0), max(existing.1, observation.1), label)
        }
        return merged
    }

    private func smoothTrackedBox(_ box: CGRect) -> CGRect {
        let alpha: CGFloat = 0.35
        let smoothed: CGRect
        if let trackedBox {
            smoothed = CGRect(
                x: trackedBox.minX + (box.minX - trackedBox.minX) * alpha,
                y: trackedBox.minY + (box.minY - trackedBox.minY) * alpha,
                width: trackedBox.width + (box.width - trackedBox.width) * alpha,
                height: trackedBox.height + (box.height - trackedBox.height) * alpha
            )
        } else {
            smoothed = box
        }
        trackedBox = smoothed
        trackedBoxTimestamp = CACurrentMediaTime()
        return smoothed
    }

    private func intersectionOverUnion(_ lhs: CGRect, _ rhs: CGRect) -> CGFloat {
        let intersection = lhs.intersection(rhs)
        guard !intersection.isNull, intersection.width > 0, intersection.height > 0 else { return 0 }
        let union = lhs.area + rhs.area - intersection.area
        return union > 0 ? intersection.area / union : 0
    }

    private func centerDistance(_ lhs: CGRect, _ rhs: CGRect) -> CGFloat {
        hypot(lhs.midX - rhs.midX, lhs.midY - rhs.midY)
    }

    // MARK: - Forward Lane ROI
    
    private static func isInsideForwardLaneROI(x: CGFloat, yFromTop: CGFloat,
                                                laneCenterOffsetX: Double,
                                                truncateTopY: CGFloat? = nil) -> Bool {
        let topY: CGFloat = 0.38
        let bottomY: CGFloat = 0.95
        let topWidth: CGFloat = 0.14   // tightened for ego-lane centering, prevents oncoming bleed
        let bottomWidth: CGFloat = 0.44 // narrowed from 0.54 to reject cross-street/storefront detections
        
        guard yFromTop >= topY && yFromTop <= bottomY else { return false }
        
        let progress = (yFromTop - topY) / (bottomY - topY)
        let centerX = 0.5 + laneCenterOffsetX
        let halfTopWidth = topWidth / 2
        let halfBottomWidth = bottomWidth / 2
        
        let left = centerX - (halfTopWidth + (halfBottomWidth - halfTopWidth) * progress)
        let right = centerX + (halfTopWidth + (halfBottomWidth - halfTopWidth) * progress)
        
        if let truncateY = truncateTopY, yFromTop < truncateY {
            return false
        }
        
        return x >= left && x <= right
    }
    
    private static func hasSufficientBottomEdgeOverlap(box: CGRect, laneCenterOffsetX: Double, bottomYFromTop: CGFloat) -> Bool {
        hasSufficientBottomEdgeOverlapWithThreshold(box: box, laneCenterOffsetX: laneCenterOffsetX, bottomYFromTop: bottomYFromTop, threshold: 0.40)
    }

    private static func hasSufficientBottomEdgeOverlapWithThreshold(box: CGRect, laneCenterOffsetX: Double, bottomYFromTop: CGFloat, threshold: CGFloat) -> Bool {
        let topY: CGFloat = 0.38
        let bottomY: CGFloat = 0.95
        let topWidth: CGFloat = 0.14   // tightened for ego-lane centering
        let bottomWidth: CGFloat = 0.44 // narrowed to match ego-lane ROI

        let boxBottomY = box.minY
        let yFromTop = bottomYFromTop
        guard yFromTop >= topY && yFromTop <= bottomY else { return false }

        let progress = (yFromTop - topY) / (bottomY - topY)
        let centerX = 0.5 + laneCenterOffsetX
        let halfTopWidth = topWidth / 2
        let halfBottomWidth = bottomWidth / 2

        let trapLeft = centerX - (halfTopWidth + (halfBottomWidth - halfTopWidth) * progress)
        let trapRight = centerX + (halfTopWidth + (halfBottomWidth - halfTopWidth) * progress)

        let boxLeft = box.minX
        let boxRight = box.maxX
        let boxWidth = boxRight - boxLeft
        guard boxWidth > 0 else { return false }

        let overlapLeft = max(boxLeft, trapLeft)
        let overlapRight = min(boxRight, trapRight)
        let overlapWidth = max(0, overlapRight - overlapLeft)

        return overlapWidth / boxWidth >= threshold
    }

    // MARK: - Vehicle Lane Filtering (Internal for Testing)

    /// Filters vehicle candidates by lane membership using dynamic lane edges (when available) or static ROI fallback.
    /// Also promotes adjacent vehicles cutting laterally into the ego lane based on 1.5s Kalman trajectory prediction.
    /// - Parameters:
    ///   - candidates: Array of (boundingBox, confidence, label) tuples in normalized coordinates [0..1], top-left origin
    ///   - trackedVehicles: Active tracked vehicles with trackIDs (from ByteTracker) for cut-in prediction
    ///   - laneOffset: Ego-lane center offset from frame center (0.5)
    ///   - frameSize: Camera frame size for dynamic lane edge interpolation
    ///   - tracker: ByteTracker instance to use for trajectory prediction (defaults to self.byteTracker)
    /// - Returns: Tuple of (inROI, outOfROI) vehicle candidates
    internal func filterVehiclesByLane(
        _ candidates: [(CGRect, Float, String)],
        trackedVehicles: [TrackedVehicle],
        laneOffset: Double,
        frameSize: CGSize,
        tracker: ByteTracker? = nil
    ) -> (inROI: [(CGRect, Float, String)], outOfROI: [(CGRect, Float, String)]) {
        let byteTracker = tracker ?? self.byteTracker
        var inROI: [(CGRect, Float, String)] = []
        var outOfROI: [(CGRect, Float, String)] = []

        // Build trackID -> TrackedVehicle map for quick lookup
        let trackMap = Dictionary(uniqueKeysWithValues: trackedVehicles.map { ($0.trackID, $0) })

        // Get dynamic lane edges from LaneDetector (normalized 0...1, top-left origin)
        let dynamicLaneEdgesAvailable = laneDetector?.leftLaneConfidence ?? 0 > 0.5 && laneDetector?.rightLaneConfidence ?? 0 > 0.5

        let laneCenterX = 0.5 + laneOffset

        for candidate in candidates {
            let box = candidate.0
            let label = candidate.2
            let bottomYFromTop = 1.0 - box.minY  // Convert from Vision bottom-origin to top-origin
            var isInLane = false

            let isLeftOfLaneCenter = box.midX < laneCenterX
            let isMultiTrack = label == "car" || label == "truck" || label == "bus"

            // --- Static ROI / Dynamic Lane Edge Check (existing logic) ---
            if dynamicLaneEdgesAvailable,
               let laneEdges = laneDetector?.getLaneEdgesAtY(bottomYFromTop, imageSize: frameSize) {
                let leftEdge = laneEdges.left
                let rightEdge = laneEdges.right

                let centerInside = box.midX >= leftEdge && box.midX <= rightEdge
                let boxLeft = box.minX
                let boxRight = box.maxX
                let boxWidth = boxRight - boxLeft
                if boxWidth > 0 {
                    let overlapLeft = max(boxLeft, leftEdge)
                    let overlapRight = min(boxRight, rightEdge)
                    let overlapWidth = max(0, overlapRight - overlapLeft)
                    let edgeOverlap = overlapWidth / boxWidth >= 0.40
                    let leftEdgeOverlap = overlapWidth / boxWidth >= 0.35
                    if isLeftOfLaneCenter {
                        isInLane = isMultiTrack ? (centerInside || leftEdgeOverlap) : centerInside
                    } else {
                        isInLane = centerInside || edgeOverlap
                    }
                }
            } else {
                let bottomCenterInside = Self.isInsideForwardLaneROI(x: box.midX, yFromTop: bottomYFromTop,
                                                                      laneCenterOffsetX: laneOffset,
                                                                      truncateTopY: nil)
                let bottomEdgeOverlap = Self.hasSufficientBottomEdgeOverlap(box: box, laneCenterOffsetX: laneOffset, bottomYFromTop: bottomYFromTop)
                let leftEdgeOverlap = Self.hasSufficientBottomEdgeOverlapWithThreshold(box: box, laneCenterOffsetX: laneOffset, bottomYFromTop: bottomYFromTop, threshold: 0.35)
                if isLeftOfLaneCenter {
                    isInLane = isMultiTrack ? (bottomCenterInside || leftEdgeOverlap) : bottomCenterInside
                } else {
                    isInLane = bottomCenterInside || bottomEdgeOverlap
                }
            }

            // --- Predictive Cut-In Detection (NEW) ---
            // If not already in lane, check if an adjacent vehicle's 1.5s predicted trajectory
            // enters the ego lane while moving laterally inward and approaching.
            if !isInLane {
                // Find the tracked vehicle matching this candidate:
                // 1. Exact boundingBox match first
                // 2. Fall back to IoU >= 0.3
                var matchedTrack: TrackedVehicle?
                if let exactMatch = trackedVehicles.first(where: { $0.boundingBox == box }) {
                    matchedTrack = exactMatch
                } else {
                    var bestIoU: CGFloat = 0
                    for track in trackedVehicles {
                        let iou = intersectionOverUnion(track.boundingBox, box)
                        if iou > bestIoU && iou >= 0.3 {
                            bestIoU = iou
                            matchedTrack = track
                        }
                    }
                }

                if let track = matchedTrack,
                   let predictedBox = byteTracker.predictedBoundingBox(for: track.trackID, horizonSeconds: 1.5) {
                    let predictedBottomYFromTop = 1.0 - predictedBox.minY
                    let predictedMidX = predictedBox.midX

                    // Check if predicted bottom center enters ego lane corridor
                    let predictedInEgoLane: Bool
                    if dynamicLaneEdgesAvailable,
                       let laneEdges = laneDetector?.getLaneEdgesAtY(predictedBottomYFromTop, imageSize: frameSize) {
                        predictedInEgoLane = predictedMidX >= laneEdges.left && predictedMidX <= laneEdges.right
                    } else {
                        predictedInEgoLane = Self.isInsideForwardLaneROI(x: predictedMidX, yFromTop: predictedBottomYFromTop,
                                                                          laneCenterOffsetX: laneOffset,
                                                                          truncateTopY: nil)
                    }

                    // Lateral velocity toward lane center (|vx| >= 0.03 normalized/s inward)
                    // Approximate vx from current box vs predicted box center shift over 1.5s
                    let currentMidX = box.midX
                    let lateralShift = predictedMidX - currentMidX  // Positive = rightward, negative = leftward
                    let lateralVelocity = lateralShift / 1.5  // normalized/s

                    // Longitudinal velocity (vy) from vertical shift over 1.5s
                    let currentBottomYFromTop = bottomYFromTop
                    let longitudinalShift = predictedBottomYFromTop - currentBottomYFromTop  // Positive = downward/approaching
                    let longitudinalVelocity = longitudinalShift / 1.5  // normalized/s

                    // Moving laterally inward toward lane center
                    let movingInward: Bool
                    if isLeftOfLaneCenter {
                        movingInward = lateralVelocity >= 0.03  // Moving rightward toward center
                    } else {
                        movingInward = lateralVelocity <= -0.03  // Moving leftward toward center
                    }

                    // Genuine inward lateral angle: |vx| >= abs(vy) * 0.25
                    // Prevents false cut-in promotions on gentle highway curves where minor lateral jitter
                    // accompanies fast forward motion.
                    let genuineInwardAngle = abs(lateralVelocity) >= abs(longitudinalVelocity) * 0.25

                    // Approaching (bottomYFromTop >= 0.55)
                    let isApproaching = bottomYFromTop >= 0.55

                    if predictedInEgoLane && movingInward && genuineInwardAngle && isApproaching {
                        isInLane = true  // Promote to inROI
                    }
                }
            }

            if isInLane {
                inROI.append(candidate)
            } else {
                outOfROI.append(candidate)
            }
        }

        return (inROI, outOfROI)
    }
}

private extension CGRect {
    var area: CGFloat { width * height }
}
