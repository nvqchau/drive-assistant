import AVFoundation
import SwiftUI
import UIKit
import os

struct CameraPreview: UIViewRepresentable {
    let camera: CameraManager

    func makeUIView(context: Context) -> PreviewView {
        PreviewView(camera: camera)
    }

    func updateUIView(_ view: PreviewView, context: Context) {
        view.updatePreviewLayout()
        view.updateReplayState()
    }
}

final class PreviewView: UIView {
    private let camera: CameraManager
    private var orientationObserver: NSObjectProtocol?
    private var sessionObserver: NSObjectProtocol?
    private var replayObserver: NSObjectProtocol?
    private let logger = Logger(subsystem: "vn.ai.driveassistant", category: "Preview")

    private var videoPlayerLayer: AVPlayerLayer?
    private var isShowingReplay = false

    override class var layerClass: AnyClass {
        AVCaptureVideoPreviewLayer.self
    }

    var previewLayer: AVCaptureVideoPreviewLayer? {
        layer as? AVCaptureVideoPreviewLayer
    }

    init(camera: CameraManager) {
        self.camera = camera
        super.init(frame: .zero)
        configurePreview()
    }

    required init?(coder: NSCoder) {
        self.camera = CameraManager()
        super.init(coder: coder)
        configurePreview()
    }

    private func configurePreview() {
        backgroundColor = .black
        isOpaque = true
        autoresizingMask = [.flexibleWidth, .flexibleHeight]
        if let previewLayer = previewLayer {
            previewLayer.session = camera.session
            previewLayer.videoGravity = .resizeAspectFill
        }
        logger.info("Preview created; bounds=\(self.bounds.debugDescription, privacy: .public)")

        // DO NOT call UIDevice.current.beginGeneratingDeviceOrientationNotifications()
        // It crashes on iOS 26 Simulator when deinit runs on background thread
        // PreviewView.layoutSubviews() handles orientation via camera.updateVideoOrientation()
        orientationObserver = NotificationCenter.default.addObserver(
            forName: UIDevice.orientationDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            DispatchQueue.main.async {
                self?.updatePreviewLayout()
            }
        }
        sessionObserver = NotificationCenter.default.addObserver(
            forName: NSNotification.Name.AVCaptureSessionDidStartRunning,
            object: camera.session,
            queue: .main
        ) { [weak self] _ in
            self?.updatePreviewLayout()
        }

        // Observe replay state changes
        replayObserver = NotificationCenter.default.addObserver(
            forName: .init("CameraReplayStateChanged"),
            object: camera,
            queue: .main
        ) { [weak self] _ in
            self?.updateReplayState()
        }
    }

    deinit {
        if let orientationObserver {
            NotificationCenter.default.removeObserver(orientationObserver)
        }
        if let sessionObserver {
            NotificationCenter.default.removeObserver(sessionObserver)
        }
        if let replayObserver {
            NotificationCenter.default.removeObserver(replayObserver)
        }
        // DO NOT call UIDevice.current.endGeneratingDeviceOrientationNotifications()
        // It crashes on iOS 26 Simulator when deinit runs on background thread
        videoPlayerLayer?.removeFromSuperlayer()
        videoPlayerLayer = nil
    }

    func updateReplayState() {
        let shouldShowReplay = camera.isReplayingVideo && camera.replayPlayer != nil
        let playerChanged = videoPlayerLayer?.player !== camera.replayPlayer
        guard shouldShowReplay != isShowingReplay || playerChanged else { return }
        isShowingReplay = shouldShowReplay

        if shouldShowReplay {
            // Keep capture preview layer visible (it IS self.layer); just add video player layer on top
            if let player = camera.replayPlayer {
                // Reuse existing layer if player is same, otherwise replace
                if playerChanged {
                    videoPlayerLayer?.removeFromSuperlayer()
                    let playerLayer = AVPlayerLayer(player: player)
                    playerLayer.videoGravity = AVLayerVideoGravity.resizeAspectFill
                    playerLayer.frame = bounds
                    layer.addSublayer(playerLayer)
                    videoPlayerLayer = playerLayer
                    logger.info("Video replay layer added; bounds=\(self.bounds.debugDescription, privacy: .public)")
                } else if videoPlayerLayer == nil {
                    let playerLayer = AVPlayerLayer(player: player)
                    playerLayer.videoGravity = AVLayerVideoGravity.resizeAspectFill
                    playerLayer.frame = bounds
                    layer.addSublayer(playerLayer)
                    videoPlayerLayer = playerLayer
                }
            }
        } else {
            // Remove video player layer; live camera previewLayer (self.layer) remains visible
            videoPlayerLayer?.removeFromSuperlayer()
            videoPlayerLayer = nil
            logger.info("Video replay layer removed; live camera restored")
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        updatePreviewLayout()
    }

    func updatePreviewLayout() {
        guard let previewLayer = previewLayer else { return }
        previewLayer.frame = bounds
        previewLayer.videoGravity = AVLayerVideoGravity.resizeAspectFill
        camera.updateVideoOrientation()
        logger.debug("Preview layout; bounds=\(self.bounds.debugDescription, privacy: .public) orientation=\(String(describing: self.camera.videoOrientation), privacy: .public)")
        guard let connection = previewLayer.connection else { return }
        if connection.isVideoOrientationSupported {
            connection.videoOrientation = camera.videoOrientation
        }

        // Also update video player layer frame
        videoPlayerLayer?.frame = bounds
        videoPlayerLayer?.videoGravity = AVLayerVideoGravity.resizeAspectFill

        // Ensure replay state is in sync (handles bounds changes before player layer exists)
        updateReplayState()
    }
}
