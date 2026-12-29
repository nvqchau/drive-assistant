import AVFoundation
import CoreLocation
import CoreMotion
import Photos
import SwiftUI
import UIKit

// MARK: - ADAS Popup Event Priority Resolver (Testable)

/// Internal event type for HUD popup badges with explicit priority ordering.
/// Priority: FCW Critical > LDW Departure > FMW Stop-and-Go
internal enum ADASPopupEvent: Equatable, Comparable {
    case fcwCritical
    case ldwDepartureLeft
    case ldwDepartureRight
    case fmwStopAndGo
    case none

    var priority: Int {
        switch self {
        case .fcwCritical: return 3
        case .ldwDepartureLeft, .ldwDepartureRight: return 2
        case .fmwStopAndGo: return 1
        case .none: return 0
        }
    }

    static func < (lhs: ADASPopupEvent, rhs: ADASPopupEvent) -> Bool {
        lhs.priority < rhs.priority
    }

    /// Resolves the highest-priority active event from model state.
    /// - Returns: The highest priority event, or .none if none active.
    @MainActor
    internal static func resolve(from model: DriveAssistantModel) -> ADASPopupEvent {
        if model.alertState == .critical {
            return .fcwCritical
        }
        if model.laneDetector.departureAlertActive {
            switch model.laneDetector.departureState {
            case .driftingLeft: return .ldwDepartureLeft
            case .driftingRight: return .ldwDepartureRight
            case .none: return .ldwDepartureLeft // fallback
            }
        }
        if model.isLeadVehicleMovingAlertActive {
            return .fmwStopAndGo
        }
        return .none
    }

    /// Localized badge title for the event.
    func badgeTitle(usesVietnamese: Bool) -> String {
        switch self {
        case .fcwCritical:
            return usesVietnamese ? "PHANH GẤP" : "FCW"
        case .ldwDepartureLeft:
            return usesVietnamese ? "LỆCH TRÁI" : "LDW LEFT"
        case .ldwDepartureRight:
            return usesVietnamese ? "LỆCH PHẢI" : "LDW RIGHT"
        case .fmwStopAndGo:
            return usesVietnamese ? "XE TRƯỚC DI CHUYỂN" : "FMW"
        case .none:
            return ""
        }
    }

    /// Localized badge subtitle for the event.
    func badgeSubtitle(usesVietnamese: Bool) -> String {
        switch self {
        case .fcwCritical:
            return usesVietnamese ? "CẢNH BÁO VA CHẠM" : "CRITICAL FCW"
        case .ldwDepartureLeft:
            return usesVietnamese ? "CẢNH BÁO LỆCH LÀN TRÁI" : "LEFT LANE DEPARTURE"
        case .ldwDepartureRight:
            return usesVietnamese ? "CẢNH BÁO LỆCH LÀN PHẢI" : "RIGHT LANE DEPARTURE"
        case .fmwStopAndGo:
            return usesVietnamese ? "XE PHÍA TRƯỚC ĐÃ KHỞI HÀNH" : "LEAD VEHICLE MOVING"
        case .none:
            return ""
        }
    }

    /// System image name for the badge icon.
    var systemImageName: String {
        switch self {
        case .fcwCritical: return "exclamationmark.triangle.fill"
        case .ldwDepartureLeft, .ldwDepartureRight: return "car.side"
        case .fmwStopAndGo: return "chevron.up.2"
        case .none: return ""
        }
    }

    /// Badge background color (high contrast).
    var badgeColor: Color {
        switch self {
        case .fcwCritical: return Color(red: 1.0, green: 0.09, blue: 0.267) // Red
        case .ldwDepartureLeft, .ldwDepartureRight: return Color(red: 1.0, green: 0.5, blue: 0.0) // Orange-red
        case .fmwStopAndGo: return Color(red: 0.0, green: 0.902, blue: 0.463) // Emerald
        case .none: return .clear
        }
    }

    /// Badge glow color (lighter variant for glow effect).
    var glowColor: Color {
        switch self {
        case .fcwCritical: return Color(red: 1.0, green: 0.3, blue: 0.4)
        case .ldwDepartureLeft, .ldwDepartureRight: return Color(red: 1.0, green: 0.65, blue: 0.1)
        case .fmwStopAndGo: return Color(red: 0.2, green: 1.0, blue: 0.5)
        case .none: return .clear
        }
    }
}

// MARK: - Distance Floor Bar Geometry Helper (Testable)

/// Extracts the floor bar geometry math from VehicleTargetOverlay for unit testing.
/// Computes 3 stacked trapezoidal bars below the vehicle's rear bumper with perspective widening.
internal struct DistanceFloorBarGeometry {
    /// Bar configuration constants
    private static let barCount = 3
    private static let barHeight: CGFloat = 4
    private static let verticalSpacing: CGFloat = 4
    private static let topWidthRatio: CGFloat = 0.72
    private static let bottomWidthRatio: CGFloat = 0.90

    /// Returns which bars should glow for a given alert state.
    /// - Returns: Array of 3 bools (barIndex 0=top, 1=middle, 2=bottom).
    ///   - `.normal`: `[false, true, true]` (top dimmed, bottom 2 glowing)
    ///   - `.warning`: `[false, true, true]` (top dimmed, bottom 2 glowing)
    ///   - `.critical`: `[true, true, true]` (all 3 glowing)
    internal static func activeBarStates(for alertState: ADASAlertState) -> [Bool] {
        switch alertState {
        case .normal, .warning:
            return [false, true, true]
        case .critical:
            return [true, true, true]
        }
    }

    /// Computes screen-space rectangles for 3 perspective floor bars below a vehicle rect.
    /// - Parameters:
    ///   - vehicleRect: The vehicle's screen-space bounding rect (from `screenRect(forVisionBox:in:)`).
    ///   - canvasSize: The full screen/view size in points.
    /// - Returns: Array of 3 CGRects (barIndex 0=top, 1=middle, 2=bottom), clamped to canvas bounds.
    internal static func barRects(forVehicleRect vehicleRect: CGRect, in canvasSize: CGSize) -> [CGRect] {
        let bumperY = vehicleRect.maxY
        let baseWidth = vehicleRect.width

        var rects: [CGRect] = []
        rects.reserveCapacity(barCount)

        for barIndex in 0..<barCount {
            // Perspective widening: linearly interpolate width ratio from top (0.72) to bottom (0.90)
            let progress = barCount > 1 ? CGFloat(barIndex) / CGFloat(barCount - 1) : 0
            let widthRatio = topWidthRatio + (bottomWidthRatio - topWidthRatio) * progress
            let barWidth = baseWidth * widthRatio

            // Stack bars downward from bumperY with spacing
            let yOffset = CGFloat(barIndex) * (barHeight + verticalSpacing)
            let barY = bumperY + yOffset

            // Center bars horizontally on vehicle center
            let barX = vehicleRect.midX - barWidth / 2

            var barRect = CGRect(x: barX, y: barY, width: barWidth, height: barHeight)

            // Clamp to screen bounds
            barRect = clampToScreen(barRect, canvasSize: canvasSize)

            // Only add if visible (non-zero height after clamping)
            if barRect.height > 0 && barRect.width > 0 {
                rects.append(barRect)
            }
        }

        return rects
    }

    /// Clamps a rect to stay within canvas bounds, preserving as much as possible.
    private static func clampToScreen(_ rect: CGRect, canvasSize: CGSize) -> CGRect {
        var result = rect

        // Clamp X
        if result.minX < 0 {
            result.size.width += result.minX
            result.origin.x = 0
        }
        if result.maxX > canvasSize.width {
            result.size.width = canvasSize.width - result.minX
        }

        // Clamp Y
        if result.minY < 0 {
            result.size.height += result.minY
            result.origin.y = 0
        }
        if result.maxY > canvasSize.height {
            result.size.height = canvasSize.height - result.minY
        }

        // Ensure non-negative dimensions
        result.size.width = max(0, result.size.width)
        result.size.height = max(0, result.size.height)

        return result
    }
}

// MARK: - LaneCarpet Geometry Helper (Testable)

/// Extracts the coordinate projection & clipping math from LaneCarpet for unit testing.
/// Matches the aspect-fill transform used in `screenRect(forVisionBox:in:)` and `LaneCarpet.buildLanePaths`.
internal struct LaneCarpetGeometry {
    /// Projects a normalized point (0..1, top-left origin) from video space to screen space
    /// using aspect-fill scaling identical to `screenRect(forVisionBox:in:)`.
    /// - Parameters:
    ///   - norm: Normalized point (x, y in 0..1, top-left origin)
    ///   - canvasSize: Screen/view size in points
    ///   - videoSize: Camera frame size in pixels (e.g., 1280x720)
    /// - Returns: Screen-space point in canvas coordinate system (top-left origin)
    internal static func projectNormalizedPoint(_ norm: CGPoint, canvasSize: CGSize, videoSize: CGSize) -> CGPoint {
        let scale = max(canvasSize.width / videoSize.width, canvasSize.height / videoSize.height)
        let scaledVideoSize = CGSize(width: videoSize.width * scale, height: videoSize.height * scale)
        let xOffset = (canvasSize.width - scaledVideoSize.width) / 2
        let yOffset = (canvasSize.height - scaledVideoSize.height) / 2
        let rawX = norm.x * videoSize.width
        let rawY = norm.y * videoSize.height
        return CGPoint(x: rawX * scale + xOffset, y: rawY * scale + yOffset)
    }

    /// Clips an array of points to y >= minY, interpolating the exact X at the clip boundary.
    /// Preserves the rail's perspective angle at the lead vehicle's rear bumper.
    /// - Parameters:
    ///   - points: Array of screen-space points (top-left origin, y increases downward)
    ///   - minY: Minimum Y value (screen-space); points above this are clipped
    /// - Returns: Clipped array with interpolated crossing points at minY
    internal static func clipPointsToY(_ points: [CGPoint], minY: CGFloat) -> [CGPoint] {
        guard points.count >= 2 else { return points }
        var result: [CGPoint] = []

        for i in 0..<points.count - 1 {
            let p1 = points[i]
            let p2 = points[i + 1]
            let y1 = p1.y
            let y2 = p2.y

            if y1 >= minY && y2 >= minY {
                // Entire segment below — add p1 (avoid duplicate if already added)
                if result.isEmpty || result.last != p1 {
                    result.append(p1)
                }
            } else if y1 < minY && y2 >= minY {
                // Crossing from above to below — add interpolated crossing
                let t = (minY - y1) / (y2 - y1)
                let x = p1.x + (p2.x - p1.x) * t
                result.append(CGPoint(x: x, y: minY))
            } else if y1 >= minY && y2 < minY {
                // Crossing from below to above — add p1 and interpolated crossing
                if result.isEmpty || result.last != p1 {
                    result.append(p1)
                }
                let t = (minY - y1) / (y2 - y1)
                let x = p1.x + (p2.x - p1.x) * t
                result.append(CGPoint(x: x, y: minY))
            }
            // Both above — skip
        }

        // Add last point if below and not already added
        if points.last!.y >= minY {
            if result.isEmpty || result.last != points.last {
                result.append(points.last!)
            }
        }
        return result
    }

    /// Computes the LaneCarpet top Y (screen-space), with a 5 pt clearance gap below the
    /// lead vehicle's rear bumper, hard-clamped to the top 76% of the canvas, and EMA-smoothed
    /// (alpha = 0.25) across frames to suppress YOLO jitter/dropouts.
    /// - Parameters:
    ///   - horizonTopY: Horizon top Y in screen-space points
    ///   - canvasHeight: Canvas height in points
    ///   - vehicleMaxY: Lead vehicle rear-bumper maxY in screen-space points, if tracked
    ///   - previousTopY: Previously smoothed top Y, if any (for EMA)
    /// - Returns: Smoothed effective top Y in screen-space points
    internal static func effectiveTopY(
        horizonTopY: CGFloat,
        canvasHeight: CGFloat,
        vehicleMaxY: CGFloat?,
        previousTopY: CGFloat?
    ) -> CGFloat {
        let ceiling = canvasHeight * 0.76
        let target: CGFloat
        if let vehicleMaxY = vehicleMaxY {
            // 5 pt gap below the rear bumper; never above horizon; never above ceiling
            target = min(ceiling, max(horizonTopY, vehicleMaxY + 5))
        } else {
            target = horizonTopY
        }
        if let previousTopY = previousTopY {
            return 0.25 * target + 0.75 * previousTopY
        }
        return target
    }
}

// MARK: - Authentic Vietnam Advisory Sign Graphics
private struct VietnamAdvisorySign: View {
    let advisoryKey: String
    let size: CGFloat = 38

    var body: some View {
        switch advisoryKey {
        case "no_entry":          // P.102 — Cấm ngược chiều
            ZStack {
                Circle()
                    .fill(Color.red)
                    .frame(width: size, height: size)
                Rectangle()
                    .fill(Color.white)
                    .frame(width: 22, height: 6)
                    .cornerRadius(1.5)
            }
        case "no_cars":           // P.103a — Cấm ô tô
            ZStack {
                Circle()
                    .stroke(Color.red, lineWidth: 4)
                    .frame(width: size, height: size)
                    .background(Circle().fill(Color.white))
                Image(systemName: "car.fill")
                    .font(.system(size: size * 0.5, weight: .bold))
                    .foregroundColor(.black)
                Rectangle()
                    .fill(Color.red)
                    .frame(width: 34, height: 3.5)
                    .rotationEffect(.degrees(-45))
            }
        case "no_overtaking":     // P.125 — Cấm vượt
            ZStack {
                Circle()
                    .stroke(Color.red, lineWidth: 4)
                    .frame(width: size, height: size)
                    .background(Circle().fill(Color.white))
                HStack(spacing: 2) {
                    Image(systemName: "car.fill")
                        .font(.system(size: size * 0.38, weight: .bold))
                        .foregroundColor(.red)
                    Image(systemName: "car.fill")
                        .font(.system(size: size * 0.38, weight: .bold))
                        .foregroundColor(.black)
                }
                Rectangle()
                    .fill(Color.red)
                    .frame(width: 34, height: 3.5)
                    .rotationEffect(.degrees(-45))
            }
        case "residential_area":  // R.420 — Khu dân cư (authentic landscape blue rectangle 52x38)
            ZStack {
                // Outer blue landscape rectangle (52 x 38) matching SpeedLimitSignBadge height
                RoundedRectangle(cornerRadius: 5)
                    .fill(Color(red: 0.0, green: 0.35, blue: 0.85))  // Vietnam traffic sign blue
                    .frame(width: 52, height: 38)
                // White inner border (inset by 2pt on each side = 48 x 34)
                RoundedRectangle(cornerRadius: 4)
                    .stroke(Color.white, lineWidth: 2)
                    .frame(width: 48, height: 34)
                // Authentic QCVN 41:2019 R.420 skyline silhouette
                VietnamResidentialSilhouette()
            }
        default:
            Circle()
                .fill(Color.gray.opacity(0.3))
                .frame(width: size, height: size)
                .overlay(
                    Text(advisoryKey)
                        .font(.system(size: 8, weight: .bold))
                        .foregroundColor(.white)
                )
        }
    }
}

// Authentic QCVN 41:2019 R.420 residential area sign silhouette — landscape 48x34 inner frame
private struct VietnamResidentialSilhouette: View {
    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width   // 48
            let h = geo.size.height  // 34
            let groundY = h * 0.84   // Continuous ground baseline

            ZStack {
                ApartmentBuildingView(w: w, h: h, groundY: groundY)
                TwoHousesView(w: w, h: h, groundY: groundY)
                GroundBaselineView(w: w, h: h, groundY: groundY)
            }
        }
        .frame(width: 48, height: 34)
    }
}

// MARK: - VietnamResidentialSilhouette Sub-Views

private struct ApartmentBuildingView: View {
    let w: CGFloat
    let h: CGFloat
    let groundY: CGFloat

    var body: some View {
        let aptLeft = w * 0.14
        let aptRight = w * 0.38
        let aptTopY = h * 0.18
        let aptBottomY = groundY

        ZStack {
            // Building body (flat roof)
            Path { path in
                path.addRect(CGRect(x: aptLeft, y: aptTopY, width: aptRight - aptLeft, height: aptBottomY - aptTopY))
            }
            .fill(Color.white)

            // 4 dark-blue rectangular windows in 2x2 grid
            ApartmentWindowsView(aptLeft: aptLeft, aptRight: aptRight, aptTopY: aptTopY, aptBottomY: aptBottomY)
        }
    }
}

private struct ApartmentWindowsView: View {
    let aptLeft: CGFloat
    let aptRight: CGFloat
    let aptTopY: CGFloat
    let aptBottomY: CGFloat

    var body: some View {
        let windowW = (aptRight - aptLeft) * 0.25
        let windowH = (aptBottomY - aptTopY) * 0.20
        let startX = aptLeft + (aptRight - aptLeft) * 0.15
        let startY = aptTopY + (aptBottomY - aptTopY) * 0.20
        let gapX = (aptRight - aptLeft) * 0.35
        let gapY = (aptBottomY - aptTopY) * 0.40

        Path { path in
            // Row 0, Col 0
            path.addRect(CGRect(x: startX, y: startY, width: windowW, height: windowH))
            // Row 0, Col 1
            path.addRect(CGRect(x: startX + gapX, y: startY, width: windowW, height: windowH))
            // Row 1, Col 0
            path.addRect(CGRect(x: startX, y: startY + gapY, width: windowW, height: windowH))
            // Row 1, Col 1
            path.addRect(CGRect(x: startX + gapX, y: startY + gapY, width: windowW, height: windowH))
        }
        .fill(Color(red: 0.0, green: 0.15, blue: 0.55))
    }
}

private struct TwoHousesView: View {
    let w: CGFloat
    let h: CGFloat
    let groundY: CGFloat

    var body: some View {
        let houseRegionLeft = w * 0.41
        let houseRegionRight = w * 0.86
        let houseRegionWidth = houseRegionRight - houseRegionLeft
        let houseWidth = houseRegionWidth / 2.0

        ZStack {
            PitchedRoofHouseView(
                xStart: houseRegionLeft,
                houseWidth: houseWidth,
                groundY: groundY,
                h: h
            )
            PitchedRoofHouseView(
                xStart: houseRegionLeft + houseWidth,
                houseWidth: houseWidth,
                groundY: groundY,
                h: h
            )
        }
    }
}

private struct PitchedRoofHouseView: View {
    let xStart: CGFloat
    let houseWidth: CGFloat
    let groundY: CGFloat
    let h: CGFloat

    var body: some View {
        let xMid = xStart + houseWidth * 0.5
        let xEnd = xStart + houseWidth
        let wallLeft = xStart + houseWidth * 0.12
        let wallRight = xEnd - houseWidth * 0.12
        let wallTopY = groundY - (groundY - h * 0.18) * 0.75
        let wallBottomY = groundY
        let peakY = wallTopY - houseWidth * 0.35
        let winSize = houseWidth * 0.18

        ZStack {
            // House: roof triangle + rectangular wall
            Path { path in
                path.move(to: CGPoint(x: wallLeft, y: wallTopY))
                path.addLine(to: CGPoint(x: xMid, y: peakY))
                path.addLine(to: CGPoint(x: wallRight, y: wallTopY))
                path.closeSubpath()
                path.addRect(CGRect(x: wallLeft, y: wallTopY, width: wallRight - wallLeft, height: wallBottomY - wallTopY))
            }
            .fill(Color.white)

            // Small dark-blue window (centered)
            Path { path in
                path.addRect(CGRect(x: xMid - winSize / 2, y: wallTopY + (wallBottomY - wallTopY) * 0.25 - winSize / 2, width: winSize, height: winSize))
            }
            .fill(Color(red: 0.0, green: 0.15, blue: 0.55))
        }
    }
}

private struct GroundBaselineView: View {
    let w: CGFloat
    let h: CGFloat
    let groundY: CGFloat

    var body: some View {
        Path { path in
            path.addRect(CGRect(x: 0, y: groundY, width: w, height: h - groundY))
        }
        .fill(Color.white)
    }
}

struct ContentView: View {
    @ObservedObject var model: DriveAssistantModel
    @State private var screenshotFlash = false
    @State private var isCapturingScreenshot = false
    @State private var currentTimestamp = Date()
    @State private var timestampTimer = Timer.publish(every: 1.0, on: .main, in: .common).autoconnect()

    private var activeStateColor: Color {
        switch model.alertState {
        case .normal: return Color(red: 0.0, green: 0.902, blue: 0.463)
        case .warning: return Color(red: 1.0, green: 0.769, blue: 0.0)
        case .critical: return Color(red: 1.0, green: 0.09, blue: 0.267)
        }
    }

    private func takeScreenshot(silent: Bool = false) {
        // 1. Fetch camera image FIRST (may be nil if session not running)
        let cameraImage = model.camera.snapshotCameraImage()

        // 2. Only hide CameraPreview if we got a camera image; otherwise keep it visible
        isCapturingScreenshot = cameraImage != nil

        if !silent {
            // Flash screen
            withAnimation(.easeInOut(duration: 0.08)) { screenshotFlash = true }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                withAnimation(.easeInOut(duration: 0.15)) { screenshotFlash = false }
            }
            // Subtle haptic on manual capture — no modal alert
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        }

        // 3. Wait 0.06s for SwiftUI to flush transparent background before compositing
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
            guard let window = UIApplication.shared.connectedScenes
                .compactMap({ ($0 as? UIWindowScene)?.keyWindow }).first else {
                isCapturingScreenshot = false
                return
            }

            let bounds = window.bounds

            // Save original backgrounds to restore after HUD capture
            let originalWindowBg = window.backgroundColor
            let originalRootViewBg = window.rootViewController?.view.backgroundColor

            // Force transparent backgrounds so HUD layer captures without black window background
            window.backgroundColor = .clear
            window.rootViewController?.view.backgroundColor = .clear

            // Capture HUD layer into transparent UIImage (opaque=false)
            let hudFormat = UIGraphicsImageRendererFormat()
            hudFormat.opaque = false
            hudFormat.scale = UIScreen.main.scale
            let hudRenderer = UIGraphicsImageRenderer(bounds: bounds, format: hudFormat)
            let hudImage = hudRenderer.image { ctx in
                window.layer.render(in: ctx.cgContext)
            }

            // Restore original backgrounds immediately
            window.backgroundColor = originalWindowBg
            window.rootViewController?.view.backgroundColor = originalRootViewBg

            // Composite camera + HUD into final opaque image
            let renderer = UIGraphicsImageRenderer(bounds: bounds)
            let composited = renderer.image { ctx in
                // 1. Draw camera image (aspectFill to match CameraPreview)
                if let camImg = cameraImage {
                    let videoSize = model.camera.cameraFrameSize
                    let scale = max(bounds.width / videoSize.width, bounds.height / videoSize.height)
                    let scaledVideoSize = CGSize(width: videoSize.width * scale, height: videoSize.height * scale)
                    let xOffset = (bounds.width - scaledVideoSize.width) / 2
                    let yOffset = (bounds.height - scaledVideoSize.height) / 2
                    camImg.draw(in: CGRect(x: xOffset, y: yOffset, width: scaledVideoSize.width, height: scaledVideoSize.height))
                }

                // 2. Draw HUD overlay on top (transparent background, no CameraPreview black)
                hudImage.draw(in: bounds)
            }

            isCapturingScreenshot = false

            // Save to photo library
            PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
                guard status == .authorized else { return }
                PHPhotoLibrary.shared().performChanges({
                    PHAssetChangeRequest.creationRequestForAsset(from: composited)
                }) { _, _ in }
            }
        }
    }

    var body: some View {
        GeometryReader { proxy in
            let screenBox = model.camera.leadVehicleBox.map { screenRect(forVisionBox: $0, in: proxy.size) }
            ZStack {
                if model.ecoBlackHUD || model.hudMirrorMode {
                    Color.black
                } else if isCapturingScreenshot {
                    Color.clear
                } else {
                    CameraPreview(camera: model.camera)
                }

                if model.showHorizonGuide && model.motion.isActive {
                    HorizonOverlay(motion: model.motion)
                }

                LaneCarpet(cameraFrameSize: model.camera.cameraFrameSize, laneDetector: model.laneDetector, vehicleRect: screenBox, horizonY: model.motion.effectiveHorizonY, laneCenterOffsetX: model.laneCenterOffsetX, isLDWSEnabled: model.enableLaneDetection)

                if let screenBox {
                    VehicleTargetOverlay(screenRect: screenBox, distance: model.distance, alertState: model.alertState, leadTrackID: model.camera.leadVehicleTrackID)
                }

                // Out-of-ROI vehicles: subtle gray boxes (no alerts)
                if model.showOutOfROIVehicles {
                    ForEach(Array(model.camera.outOfROIVehicles.enumerated()), id: \.offset) { _, item in
                        let (box, conf, label) = item
                        let screenRect = screenRect(forVisionBox: box, in: proxy.size)
                        Rectangle()
                            .stroke(Color.gray.opacity(0.35), lineWidth: 1)
                            .frame(width: screenRect.width, height: screenRect.height)
                            .position(x: screenRect.midX, y: screenRect.midY)
                            .allowsHitTesting(false)
                    }
                }

                hud
            }
            .overlay(alignment: .bottom) {
                // Dynamic ADAS event popup badge (lower-center safe zone)
                ADASEventPopupBadge(
                    model: model,
                    usesVietnamese: model.usesVietnamese,
                    ecoBlackHUD: model.ecoBlackHUD,
                    hudMirrorMode: model.hudMirrorMode
                )
                .padding(.bottom, 140) // Above DistanceCard & action buttons
                .allowsHitTesting(false)
            }
        }
        .background(isCapturingScreenshot ? Color.clear : Color.black)
        .ignoresSafeArea(.all)
        .scaleEffect(x: 1, y: model.hudMirrorMode ? -1 : 1)
        .sheet(isPresented: $model.isSettingsPresented) { SettingsView(model: model) }
        .sheet(isPresented: $model.tripSummaryShouldShowPostTripSummary) {
            if let report = model.tripSummary.currentTrip {
                TripSummaryView(report: report, usesVietnamese: model.usesVietnamese)
            }
        }
        .statusBarHidden(true)
        .onAppear { model.start() }
        .onDisappear { model.stop() }
        .overlay(alignment: .top) {
            if model.camera.cameraAuthorizationStatus == .denied || model.camera.cameraAuthorizationStatus == .restricted {
                CameraPermissionBanner()
            }
        }
        .fullScreenCover(isPresented: Binding(
            get: { model.shouldShowPreDriveSetup },
            set: { if !$0 { model.completePreDriveSetup() } }
        )) {
            PreDriveSetupView(model: model)
        }
        .overlay(alignment: .topTrailing) {
            if screenshotFlash {
                Color.white.opacity(0.3)
                    .ignoresSafeArea()
                    .transition(.opacity)
            }
        }
        .overlay(alignment: .top) {
            if model.camera.isReplayingVideo {
                VStack(spacing: 8) {
                    // Replay speed control pill (compact)
                    HStack(spacing: 8) {
                        Text("\(Int(model.replaySimulatedSpeedKMPH)) km/h")
                            .font(.system(size: 13, weight: .bold, design: .rounded))
                            .foregroundColor(.white)
                            .monospacedDigit()
                            .frame(width: 65, alignment: .trailing)

                        Slider(value: $model.replaySimulatedSpeedKMPH, in: 0...120, step: 5)
                            .frame(width: 120)
                            .tint(.cyan)

                        Text(model.usesVietnamese ? "Mô phỏng" : "Sim")
                            .font(.system(size: 10, weight: .medium, design: .rounded))
                            .foregroundColor(.white.opacity(0.7))
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(Color.black.opacity(0.6), in: Capsule())
                    .overlay(
                        Capsule().stroke(Color.white.opacity(0.2), lineWidth: 1)
                    )
                    .shadow(color: Color.black.opacity(0.3), radius: 8, x: 0, y: 4)

                    // Stop Replay button
                    Button(action: { model.camera.stopVideoReplay() }) {
                        HStack(spacing: 8) {
                            Image(systemName: "stop.fill")
                                .font(.system(size: 16, weight: .bold))
                            Text(model.usesVietnamese ? "Dừng phát video" : "Stop Replay")
                                .font(.system(size: 16, weight: .semibold, design: .rounded))
                        }
                        .foregroundColor(.white)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 12)
                        .background(Color.red.opacity(0.9), in: Capsule())
                        .shadow(color: Color.black.opacity(0.4), radius: 8, x: 0, y: 4)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.top, 12)
                .transition(.move(edge: .top).combined(with: .opacity))
                .animation(.spring(response: 0.3, dampingFraction: 0.8), value: model.camera.isReplayingVideo)
            }
        }
    }

    private func screenRect(forVisionBox box: CGRect, in screenSize: CGSize) -> CGRect {
        let videoSize = model.camera.cameraFrameSize
        let scale = max(screenSize.width / videoSize.width, screenSize.height / videoSize.height)
        let scaledVideoSize = CGSize(width: videoSize.width * scale, height: videoSize.height * scale)
        let xOffset = (screenSize.width - scaledVideoSize.width) / 2
        let yOffset = (screenSize.height - scaledVideoSize.height) / 2
        let rawRect = CGRect(
            x: box.minX * videoSize.width,
            y: (1 - box.maxY) * videoSize.height,
            width: box.width * videoSize.width,
            height: box.height * videoSize.height
        )
        return CGRect(
            x: rawRect.minX * scale + xOffset,
            y: rawRect.minY * scale + yOffset,
            width: rawRect.width * scale,
            height: rawRect.height * scale
        )
    }

    private var hud: some View {
        GeometryReader { proxy in
            VStack {
                HStack(alignment: .top) {
                    // LEFT: Circular speedometer + SpeedLimitSignBadge (44x44) + transient prohibitory advisories
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 10) {
                            // Circular speedometer (64x64)
                            GPSSpeedPill(speed: model.speedKMPH, accuracy: model.gpsAccuracy, glassEnabled: model.glassHUD, nightDim: model.isNightThemeActive && !model.hudMirrorMode, isOverspeeding: model.isOverspeeding)

                            if model.enableSpeedSignRecognition {
                                HStack(spacing: 6) {
                                    // Speed limit sign badge (44x44)
                                    SpeedLimitSignBadge(
                                        limit: model.detectedSpeedLimit,
                                        isOverspeeding: model.isOverspeeding,
                                        onTap: { model.camera.trafficSignDetector.clearDetectedLimit() }
                                    )
                                    // Transient prohibitory advisory signs only (no_entry, no_cars, no_overtaking)
                                    if let advisoryKey = model.activeAdvisorySignText {
                                        let isProhibitory = advisoryKey == "no_entry" || advisoryKey == "no_cars" || advisoryKey == "no_overtaking"
                                        if isProhibitory {
                                            let badgeColor: Color = .red
                                            let advisoryText: String = {
                                                switch advisoryKey {
                                                case "no_entry": return model.usesVietnamese ? "Cấm ngược chiều" : "No Entry"
                                                case "no_cars": return model.usesVietnamese ? "Cấm ô tô" : "No Cars"
                                                case "no_overtaking": return model.usesVietnamese ? "Cấm vượt" : "No Overtaking"
                                                default: return advisoryKey
                                                }
                                            }()
                                            VStack(spacing: 2) {
                                                VietnamAdvisorySign(advisoryKey: advisoryKey)
                                                    .shadow(color: Color.black.opacity(0.3), radius: 4)
                                                Text(advisoryText)
                                                    .font(.system(size: 8, weight: .bold, design: .rounded))
                                                    .foregroundColor(badgeColor)
                                                    .padding(.horizontal, 4)
                                                    .padding(.vertical, 1)
                                                    .background(Color.black.opacity(0.5), in: Capsule())
                                            }
                                            .transition(.opacity.combined(with: .scale))
                                        }
                                    }
                                }
                            }
                        }
                        // Speed limit cleared micro-badge (DP.134 / DP.135)
                        if model.showSpeedLimitCleared {
                            Text(model.usesVietnamese ? "Hết hạn chế" : "Limit ended")
                                .font(.system(size: 10, weight: .bold, design: .rounded))
                                .foregroundColor(Color(red: 0.0, green: 0.902, blue: 0.463))  // Emerald
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.black.opacity(0.6), in: Capsule())
                                .transition(.opacity.combined(with: .move(edge: .top)))
                        }

                        // Speed Camera HUD Pill
                        if let camera = model.speedCameraStore.approachingCamera,
                           let distance = model.speedCameraStore.distanceToCameraMeters,
                           model.speedCameraAlertsEnabled {
                            SpeedCameraHUDPill(
                                camera: camera,
                                distance: distance,
                                speedKMPH: model.speedKMPH,
                                isPinned: model.isPinnedSpeedCamera,
                                onPin: { model.pinCurrentSpeedCamera() },
                                usesVietnamese: model.usesVietnamese,
                                glassEnabled: model.glassHUD,
                                nightDim: model.isNightThemeActive && !model.hudMirrorMode
                            )
                            .transition(.opacity.combined(with: .move(edge: .top)))
                        }

                        // Headlight Reminder Pill
                        if model.isHeadlightReminderActive {
                            HeadlightReminderPill(usesVietnamese: model.usesVietnamese, glassEnabled: model.glassHUD)
                                .transition(.opacity.combined(with: .move(edge: .top)))
                        }

                        ThermalBadge(state: model.camera.thermalState)
                    }

                    Spacer()

                    // RIGHT: Consolidated status pill
                    RuleWeatherPill(model: model, nightDim: model.isNightThemeActive && !model.hudMirrorMode)
                }
                .padding(.horizontal, 28)
                .padding(.top, 22)

                Spacer()

                HStack(alignment: .bottom) {
                    DistanceCard(model: model, color: activeStateColor, nightDim: model.isNightThemeActive && !model.hudMirrorMode)
                    Spacer()
                    VStack(alignment: .trailing, spacing: 8) {
                        // Live timestamp capsule
                        Text(timestampString)
                            .font(.system(size: 11, weight: .regular, design: .monospaced))
                            .foregroundColor(.white.opacity(0.8))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(Color.black.opacity(0.35), in: Capsule())
                        // 3 circular action buttons
                        HStack(spacing: 10) {
                            Button { takeScreenshot() } label: {
                                Image(systemName: "camera.fill")
                                    .foregroundColor(.white)
                                    .font(.system(size: 20, weight: .semibold))
                                    .frame(width: 50, height: 50)
                                    .glassCircle(enabled: model.glassHUD)
                            }
                            Button { model.ecoBlackHUD.toggle() } label: {
                                Image(systemName: model.ecoBlackHUD ? "leaf.fill" : "flame.fill")
                                    .foregroundColor(model.ecoBlackHUD ? .green : .white)
                                    .font(.system(size: 20, weight: .semibold))
                                    .frame(width: 50, height: 50)
                                    .glassCircle(enabled: model.glassHUD)
                            }
                            Button { model.isSettingsPresented = true } label: {
                                Image(systemName: "gearshape.fill")
                                    .foregroundColor(.white)
                                    .font(.system(size: 20, weight: .semibold))
                                    .frame(width: 50, height: 50)
                                    .glassCircle(enabled: model.glassHUD)
                            }
                        }
                    }
                }
                .padding(.horizontal, 28)
                .padding(.bottom, 24)
            }
        }
        .ignoresSafeArea(.all)
        .onReceive(timestampTimer) { currentTimestamp = $0 }
        .onChange(of: model.debugCaptureTrigger) { trigger in
            if trigger != nil {
                takeScreenshot(silent: true)
            }
        }
    }

    private var timestampString: String {
        let formatter = DateFormatter()
        formatter.dateFormat = "dd/MM/yyyy HH:mm:ss"
        return formatter.string(from: currentTimestamp)
    }

}

private struct CameraPermissionBanner: View {
    var body: some View {
        HStack {
            Image(systemName: "camera.fill")
                .font(.system(size: 16, weight: .semibold))
            Text("Camera access denied. Enable in Settings to use DriveAssistant.")
                .font(.system(size: 14, weight: .medium, design: .rounded))
            Spacer()
        }
        .foregroundColor(.white)
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(Color.red.opacity(0.9), in: RoundedRectangle(cornerRadius: 12))
        .padding(.horizontal, 20)
        .padding(.top, 12)
    }
}

private struct GPSSpeedPill: View {
    let speed: Double
    let accuracy: CLLocationAccuracy
    let glassEnabled: Bool
    let nightDim: Bool
    let isOverspeeding: Bool

    private var signalColor: Color { accuracy >= 0 && accuracy < 20 ? .cyan : .gray }
    private var speedColor: Color { isOverspeeding ? Color(red: 1.0, green: 0.2, blue: 0.0) : .white }
    private var borderColor: Color { isOverspeeding ? .red : .white.opacity(0.35) }

    var body: some View {
        ZStack {
            // Subtle border
            Circle()
                .stroke(borderColor, lineWidth: isOverspeeding ? 3 : 1.5)
                .frame(width: 64, height: 64)

            VStack(spacing: -2) {
                // Speed digits
                Text(String(format: "%.0f", speed))
                    .font(.system(size: 24, weight: .black, design: .rounded))
                    .monospacedDigit()
                    .foregroundColor(speedColor)
                    .minimumScaleFactor(0.75)
                    .lineLimit(1)
                    .frame(width: 52)
                // "km/h" label
                Text("km/h")
                    .font(.system(size: 10, weight: .semibold, design: .rounded))
                    .foregroundColor(speedColor.opacity(nightDim ? 0.78 : 0.82))
            }
        }
        .frame(width: 64, height: 64)
        .glassCircle(enabled: glassEnabled, nightDim: nightDim)
    }
}


private struct RuleWeatherPill: View {
    @ObservedObject var model: DriveAssistantModel
    let nightDim: Bool

    var body: some View {
        HStack(spacing: 0) {
            // GPS antenna icon
            Image(systemName: "antenna.radiowaves.left.and.right")
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(.white.opacity(nightDim ? 0.78 : 1.0))
                .padding(.horizontal, 10)

            Divider().frame(height: 20).overlay(Color.white.opacity(nightDim ? 0.27 : 0.35))

            // 2-line TT38 stack
            VStack(alignment: .leading, spacing: 0) {
                // Line 1: TT38•MIN Xm
                Text(model.distanceRuleMode == .vnLaw ? "TT38 • MIN \(String(format: "%.0f", model.displayMinimumDistance))m" : "MIN \(String(format: "%.0f", model.displayMinimumDistance))m")
                    .font(.system(size: 12, weight: .bold, design: .rounded))
                    .foregroundColor(.white.opacity(nightDim ? 0.78 : 1.0))
                // Line 2: Tappable context-aware road-type toggle
                Button(action: { model.location.roadMetadata.toggleDividedRoad() }) {
                    Text(line2Label)
                        .font(.system(size: 10, weight: .semibold, design: .rounded))
                        .foregroundColor(.white.opacity(nightDim ? 0.65 : 0.85))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(Color.blue.opacity(0.4), in: Capsule())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 8)

            Divider().frame(height: 28).overlay(Color.white.opacity(nightDim ? 0.27 : 0.35))

            // LDWS indicator
            if model.enableLaneDetection {
                VStack(spacing: 1) {
                    Image(systemName: "road.lanes")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(ldwsStatusColor)
                    Text("LDWS")
                        .font(.system(size: 8, weight: .medium, design: .rounded))
                        .foregroundColor(ldwsStatusColor)
                }
                .padding(.horizontal, 8)
                Divider().frame(height: 28).overlay(Color.white.opacity(nightDim ? 0.27 : 0.35))
            }

            // Weather button wrapping only weather VStack
            Button(action: model.cycleRoadCondition) {
                VStack(spacing: 1) {
                    Image(systemName: weatherIcon)
                        .font(.system(size: 13, weight: .semibold))
                    Text(weatherText)
                        .font(.system(size: 8, weight: .medium, design: .rounded))
                }
                .foregroundColor(.white.opacity(nightDim ? 0.78 : 1.0))
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }
            .buttonStyle(.plain)
        }
        .padding(.vertical, 7)
        .glassCapsule(enabled: model.glassHUD, nightDim: nightDim)
    }

    private var line2Label: String {
        let isDivided = model.isDividedRoad
        let detectedLimit = model.detectedSpeedLimit ?? 0
        let inResidential = model.isInResidentialArea == true

        if inResidential {
            return model.usesVietnamese
                ? (isDivided ? "Khu dân cư • Đôi • 60/90" : "Khu dân cư • 2 chiều • 50/80")
                : (isDivided ? "Urban • Divided • 60/90" : "Urban • 2-Way • 50/80")
        } else if detectedLimit >= 100 {
            return model.usesVietnamese
                ? (isDivided ? "Cao tốc • Đôi • 60/90" : "Cao tốc • 2 chiều • 50/80")
                : (isDivided ? "Expressway • Divided • 60/90" : "Expressway • 2-Way • 50/80")
        } else {
            return model.usesVietnamese
                ? (isDivided ? "Đôi • 60/90" : "2 chiều • 50/80")
                : (isDivided ? "Divided • 60/90" : "2-Way • 50/80")
        }
    }

    private var ldwsStatusColor: Color {
        if model.laneDetector.isSpeedGated || !model.laneDetector.isLaneDetectionActive {
            return .gray
        }
        switch model.laneDetector.departureState {
        case .driftingLeft, .driftingRight:
            return model.laneDetector.departureAlertActive ? .red : .orange
        case .none:
            return .cyan
        }
    }

    private var weatherText: String {
        if model.usesVietnamese {
            switch model.roadCondition {
            case .auto: return "Tự động"
            case .dry: return "Nắng"
            case .wet: return "Mưa"
            }
        } else {
            switch model.roadCondition {
            case .auto: return "Auto"
            case .dry: return "Dry"
            case .wet: return "Wet"
            }
        }
    }

    private var weatherIcon: String { model.effectiveRoadCondition == .wet ? "cloud.rain.fill" : "sun.max.fill" }
}

// MARK: - Vietnam Speed Limit Sign Badge (TSR)
private struct SpeedLimitSignBadge: View {
    let limit: Int?
    let isOverspeeding: Bool
    let onTap: () -> Void

    @State private var pulse = false

    var body: some View {
        ZStack {
            // White circle background
            Circle()
                .fill(Color.white)
                .frame(width: 38, height: 38)

            // Red border (Vietnam speed limit sign style)
            Circle()
                .stroke(Color.red, lineWidth: 4)
                .frame(width: 38, height: 38)

            // Speed limit number or "--"
            Text(limit.map { String($0) } ?? "--")
                .font(.system(size: 16, weight: .black, design: .rounded))
                .foregroundColor(limit == nil ? .gray.opacity(0.5) : .black)
                .monospacedDigit()

            // Red glow pulse when overspeeding
            if isOverspeeding {
                Circle()
                    .stroke(Color.red, lineWidth: 3)
                    .frame(width: 46, height: 46)
                    .scaleEffect(pulse ? 1.15 : 1.0)
                    .opacity(pulse ? 0.3 : 0.7)
                    .animation(.easeInOut(duration: 0.6).repeatForever(autoreverses: true), value: pulse)
                    .onAppear { pulse = true }
            }
        }
        .frame(width: 38, height: 38)
        .contentShape(Circle())
        .onTapGesture(perform: onTap)
        .shadow(color: isOverspeeding ? Color.red.opacity(0.6) : Color.black.opacity(0.3), radius: isOverspeeding ? 8 : 4)
    }
}

private struct DistanceCard: View {
    @ObservedObject var model: DriveAssistantModel
    let color: Color
    let nightDim: Bool

    private var progress: Double {
        guard let distance = model.distance else { return 0 }
        return min(max(distance / max(model.activeMinimumDistance * 1.5, 1), 0), 1)
    }

    private var statusText: String {
        if model.usesVietnamese {
            switch model.alertState {
            case .normal: return "Đủ khoảng cách"
            case .warning: return "Thiếu khoảng cách"
            case .critical: return "Quá gần"
            }
        } else {
            switch model.alertState {
            case .normal: return "Safe gap"
            case .warning: return "Gap closing"
            case .critical: return "Too close"
            }
        }
    }

    // Calibration status text for HUD
    private var calibrationStatusText: String? {
        let motion = model.motion
        if motion.isMountShifted {
            return model.usesVietnamese ? "⚠ Máy bị xê dịch" : "⚠ Mount shifted"
        } else if !motion.isAutoCalibrated && model.speedKMPH > 25 {
            return model.usesVietnamese ? "Đang tự hiệu chỉnh \(motion.calibrationProgress)%" : "Auto-calibrating \(motion.calibrationProgress)%"
        }
        return nil
    }

    private var calibrationStatusColor: Color {
        if model.motion.isMountShifted {
            return .orange
        }
        return .cyan
    }

    // Stop-and-Go alert status (emerald when active)
    private var stopAndGoStatusText: String? {
        guard model.isLeadVehicleMovingAlertActive else { return nil }
        return model.usesVietnamese ? "Xe trước đã di chuyển" : "Lead vehicle moving"
    }

    private var stopAndGoStatusColor: Color {
        Color(red: 0.0, green: 0.902, blue: 0.463)  // Emerald
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .lastTextBaseline, spacing: 7) {
                Text(model.distance.map { String(format: "%.0f", $0) } ?? "--")
                    .font(.system(size: 54, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundColor(.white)
                Text("m")
                    .font(.system(size: 22, weight: .bold, design: .rounded))
                    .foregroundColor(.white.opacity(0.9))
            }
            Text(statusText)
                .font(.system(size: 13, weight: .bold, design: .rounded))
                .foregroundColor(color)
            SegmentedProgressBar(progress: progress, color: color, activeMinimumDistance: model.activeMinimumDistance)

            // Calibration status indicator (only when relevant)
            if let statusText = calibrationStatusText {
                Text(statusText)
                    .font(.system(size: 11, weight: .medium, design: .rounded))
                    .foregroundColor(calibrationStatusColor)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }

            // Stop-and-Go alert status
            if let statusText = stopAndGoStatusText {
                Text(statusText)
                    .font(.system(size: 11, weight: .medium, design: .rounded))
                    .foregroundColor(stopAndGoStatusColor)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .padding(18)
        .frame(width: 245, alignment: .leading)
        .glassCard(cornerRadius: 20, enabled: model.glassHUD, nightDim: nightDim)
        .animation(.easeInOut(duration: 0.3), value: calibrationStatusText)
        .animation(.easeInOut(duration: 0.3), value: stopAndGoStatusText)
    }
}

private struct SegmentedProgressBar: View {
    let progress: Double
    let color: Color
    let activeMinimumDistance: Double

    private var thresholdRatio: Double {
        activeMinimumDistance / (activeMinimumDistance * 1.5)
    }

    var body: some View {
        GeometryReader { proxy in
            let spacing: CGFloat = 4
            let segmentWidth = (proxy.size.width - spacing * 9) / 10
            ZStack(alignment: .leading) {
                HStack(spacing: spacing) {
                    ForEach(0..<10, id: \.self) { index in
                        RoundedRectangle(cornerRadius: 2)
                            .fill(Double(index) / 10 < progress ? color : Color.white.opacity(0.20))
                            .frame(width: segmentWidth, height: 6)
                    }
                }
                Rectangle()
                    .fill(Color.white)
                    .frame(width: 2, height: 14)
                    .offset(x: proxy.size.width * thresholdRatio - 1)
            }
        }
        .frame(height: 14)
    }
}

private struct LaneCarpet: View {
    let cameraFrameSize: CGSize
    @ObservedObject var laneDetector: LaneDetector
    let vehicleRect: CGRect?
    let horizonY: Double
    let laneCenterOffsetX: Double
    let isLDWSEnabled: Bool

    @State private var previousTopY: CGFloat? = nil

    var body: some View {
        GeometryReader { proxy in
            let canvasSize = proxy.size

            // EMA-smoothed carpet top Y: 5 pt bumper gap, 0.76 ceiling, 0.25 alpha
            let horizonTopY = canvasSize.height * horizonY
            let effectiveTopY = LaneCarpetGeometry.effectiveTopY(
                horizonTopY: horizonTopY,
                canvasHeight: canvasSize.height,
                vehicleMaxY: vehicleRect?.maxY,
                previousTopY: previousTopY
            )

            // Use dynamic lanes if detected with good confidence, else static fallback
            let (leftPath, rightPath, fillPath, leftColor, rightColor, showLeftAlert, showRightAlert) = buildLanePaths(canvasSize: canvasSize, cameraFrameSize: cameraFrameSize, effectiveTopY: effectiveTopY)
            
            ZStack {
                // Interior fill - increased daylight visibility
                fillPath
                    .fill(
                        LinearGradient(
                            colors: [.cyan.opacity(0.32), .cyan.opacity(0.08)],
                            startPoint: .bottom,
                            endPoint: .top
                        )
                    )

                // Left lane line - color based on state: cyan (normal) -> amber (drifting) -> red (alert)
                leftPath
                    .stroke(
                        LinearGradient(
                            colors: [leftColor.opacity(0.95), leftColor.opacity(0.25)],
                            startPoint: .bottom,
                            endPoint: .top
                        ),
                        style: StrokeStyle(lineWidth: 4.0, lineCap: .round)
                    )

                // Right lane line
                rightPath
                    .stroke(
                        LinearGradient(
                            colors: [rightColor.opacity(0.95), rightColor.opacity(0.25)],
                            startPoint: .bottom,
                            endPoint: .top
                        ),
                        style: StrokeStyle(lineWidth: 4.0, lineCap: .round)
                    )

                // Departure pulsing alert on crossed rail
                if showLeftAlert {
                    leftPath
                        .stroke(Color.red.opacity(0.9), style: StrokeStyle(lineWidth: 5, lineCap: .round, dash: [6, 3]))
                        .animation(.easeInOut(duration: 0.4).repeatForever(autoreverses: true), value: laneDetector.departureAlertActive)
                }
                if showRightAlert {
                    rightPath
                        .stroke(Color.red.opacity(0.9), style: StrokeStyle(lineWidth: 5, lineCap: .round, dash: [6, 3]))
                        .animation(.easeInOut(duration: 0.4).repeatForever(autoreverses: true), value: laneDetector.departureAlertActive)
                }
            }
            .onChange(of: vehicleRect) { _ in
                recomputeSmoothedTopY(canvasSize: canvasSize)
            }
            .onChange(of: horizonY) { _ in
                recomputeSmoothedTopY(canvasSize: canvasSize)
            }
        }
        .ignoresSafeArea(.all)
        .allowsHitTesting(false)
    }
    
        private func buildLanePaths(canvasSize: CGSize, cameraFrameSize: CGSize, effectiveTopY: CGFloat) -> (left: Path, right: Path, fill: Path, leftColor: Color, rightColor: Color, showLeftAlert: Bool, showRightAlert: Bool) {
        var leftPath = Path()
        var rightPath = Path()
        var fillPath = Path()
        
        let hasDynamicLanes = laneDetector.isLaneDetectionActive &&
                              laneDetector.leftLaneConfidence > 0.5 &&
                              laneDetector.rightLaneConfidence > 0.5 &&
                              !laneDetector.leftLanePoints.isEmpty &&
                              !laneDetector.rightLanePoints.isEmpty
        
        // Determine colors based on departure state
        let leftColor: Color
        let rightColor: Color
        let showLeftAlert: Bool
        let showRightAlert: Bool
        
        switch laneDetector.departureState {
        case .driftingLeft:
            leftColor = .orange
            rightColor = .cyan
            showLeftAlert = laneDetector.departureAlertActive
            showRightAlert = false
        case .driftingRight:
            leftColor = .cyan
            rightColor = .orange
            showLeftAlert = false
            showRightAlert = laneDetector.departureAlertActive
        case .none:
            leftColor = .cyan
            rightColor = .cyan
            showLeftAlert = false
            showRightAlert = false
        }

        // Use corridor points during lane change (merged dual-lane corridor), else ego-lane points
        let useCorridor = laneDetector.isChangingLanes &&
                          !laneDetector.corridorLeftPoints.isEmpty &&
                          !laneDetector.corridorRightPoints.isEmpty

        if hasDynamicLanes {
            // Aspect-fill transform matching screenRect(forVisionBox:in:)
            let videoSize = cameraFrameSize
            let scale = max(canvasSize.width / videoSize.width, canvasSize.height / videoSize.height)
            let scaledVideoSize = CGSize(width: videoSize.width * scale, height: videoSize.height * scale)
            let xOffset = (canvasSize.width - scaledVideoSize.width) / 2
            let yOffset = (canvasSize.height - scaledVideoSize.height) / 2
            func transformPoint(_ pt: CGPoint) -> CGPoint {
                // pt is normalized (0..1) top-left origin from LaneDetector
                // Convert directly to raw video pixel coordinates (no Y-flip needed)
                let rawX = pt.x * videoSize.width
                let rawY = pt.y * videoSize.height
                // Apply aspect-fill scale and offset
                return CGPoint(x: rawX * scale + xOffset, y: rawY * scale + yOffset)
            }

            var leftPoints = (useCorridor ? laneDetector.corridorLeftPoints : laneDetector.leftLanePoints).map(transformPoint)
            var rightPoints = (useCorridor ? laneDetector.corridorRightPoints : laneDetector.rightLanePoints).map(transformPoint)

            // Clip dynamic curved rails to effectiveTopY (interpolate at boundary)
            leftPoints = clipPointsToY(leftPoints, minY: effectiveTopY)
            rightPoints = clipPointsToY(rightPoints, minY: effectiveTopY)

            if !leftPoints.isEmpty && !rightPoints.isEmpty {
                leftPath.move(to: leftPoints[0])
                for i in 1..<leftPoints.count {
                    leftPath.addLine(to: leftPoints[i])
                }

                rightPath.move(to: rightPoints[0])
                for i in 1..<rightPoints.count {
                    rightPath.addLine(to: rightPoints[i])
                }

                fillPath.move(to: leftPoints[0])
                for point in leftPoints { fillPath.addLine(to: point) }
                for point in rightPoints.reversed() { fillPath.addLine(to: point) }
                fillPath.closeSubpath()

                return (leftPath, rightPath, fillPath, leftColor, rightColor, showLeftAlert, showRightAlert)
            }
            // Fallback to static if clipping leaves nothing
        }

        // Static fallback trapezoid in NORMALIZED VIDEO SPACE (0..1, top-left origin)
        // Matches CameraManager.isInsideForwardLaneROI static ROI and model.laneCenterOffsetX
        let videoSize = cameraFrameSize
        let scale = max(canvasSize.width / videoSize.width, canvasSize.height / videoSize.height)
        let scaledVideoSize = CGSize(width: videoSize.width * scale, height: videoSize.height * scale)
        let xOffset = (canvasSize.width - scaledVideoSize.width) / 2
        let yOffset = (canvasSize.height - scaledVideoSize.height) / 2

        func projectNorm(_ norm: CGPoint) -> CGPoint {
            let rawX = norm.x * videoSize.width
            let rawY = norm.y * videoSize.height
            return CGPoint(x: rawX * scale + xOffset, y: rawY * scale + yOffset)
        }

        let centerXNorm = 0.5 + laneCenterOffsetX
        let horizonTopYNorm = max(0.25, min(0.65, horizonY))
        let bottomYNorm = 0.85
        let topWidthNorm = 0.14
        let bottomWidthNorm = 0.44

        // Compute effectiveTopY in normalized video space (clip at lead vehicle bottom)
        let effectiveTopYNorm: CGFloat
        if let vRect = vehicleRect {
            // Convert screen vehicleRect.maxY back to normalized video Y
            let rawY = (vRect.maxY - yOffset) / scale
            let normY = rawY / videoSize.height
            effectiveTopYNorm = max(horizonTopYNorm, min(bottomYNorm, normY))
        } else {
            effectiveTopYNorm = horizonTopYNorm
        }

        // Interpolate top width at effectiveTopYNorm to preserve true perspective angle
        let totalHeightNorm = bottomYNorm - horizonTopYNorm
        let tNorm = totalHeightNorm > 0 ? (effectiveTopYNorm - horizonTopYNorm) / totalHeightNorm : 0
        let clippedTopWidthNorm = topWidthNorm + (bottomWidthNorm - topWidthNorm) * tNorm

        // Four corners in normalized video space
        let leftTopNorm = CGPoint(x: centerXNorm - clippedTopWidthNorm / 2, y: effectiveTopYNorm)
        let rightTopNorm = CGPoint(x: centerXNorm + clippedTopWidthNorm / 2, y: effectiveTopYNorm)
        let leftBottomNorm = CGPoint(x: centerXNorm - bottomWidthNorm / 2, y: bottomYNorm)
        let rightBottomNorm = CGPoint(x: centerXNorm + bottomWidthNorm / 2, y: bottomYNorm)

        // Project all corners through aspect-fill transform
        let leftTop = projectNorm(leftTopNorm)
        let rightTop = projectNorm(rightTopNorm)
        let leftBottom = projectNorm(leftBottomNorm)
        let rightBottom = projectNorm(rightBottomNorm)

        leftPath.move(to: leftBottom)
        leftPath.addLine(to: leftTop)

        rightPath.move(to: rightTop)
        rightPath.addLine(to: rightBottom)

        fillPath.move(to: leftTop)
        fillPath.addLine(to: rightTop)
        fillPath.addLine(to: rightBottom)
        fillPath.addLine(to: leftBottom)
        fillPath.closeSubpath()

        return (leftPath, rightPath, fillPath, leftColor, rightColor, showLeftAlert, showRightAlert)
    }

    // Re-persist the EMA-smoothed carpet top Y when the lead vehicle or horizon moves,
    // so single-frame jitter/dropouts do not snap the carpet top edge.
    private func recomputeSmoothedTopY(canvasSize: CGSize) {
        let horizonTopY = canvasSize.height * horizonY
        previousTopY = LaneCarpetGeometry.effectiveTopY(
            horizonTopY: horizonTopY,
            canvasHeight: canvasSize.height,
            vehicleMaxY: vehicleRect?.maxY,
            previousTopY: previousTopY
        )
    }

    // Clip a point array to y >= minY, interpolating the exact crossing point
    private func clipPointsToY(_ points: [CGPoint], minY: CGFloat) -> [CGPoint] {
        guard points.count >= 2 else { return points }
        var result: [CGPoint] = []

        for i in 0..<points.count - 1 {
            let p1 = points[i]
            let p2 = points[i + 1]
            let y1 = p1.y
            let y2 = p2.y

            if y1 >= minY && y2 >= minY {
                // Entire segment below — add p1 (avoid duplicate if already added)
                if result.isEmpty || result.last != p1 {
                    result.append(p1)
                }
            } else if y1 < minY && y2 >= minY {
                // Crossing from above to below — add interpolated crossing
                let t = (minY - y1) / (y2 - y1)
                let x = p1.x + (p2.x - p1.x) * t
                result.append(CGPoint(x: x, y: minY))
            } else if y1 >= minY && y2 < minY {
                // Crossing from below to above — add p1 and interpolated crossing
                if result.isEmpty || result.last != p1 {
                    result.append(p1)
                }
                let t = (minY - y1) / (y2 - y1)
                let x = p1.x + (p2.x - p1.x) * t
                result.append(CGPoint(x: x, y: minY))
            }
            // Both above — skip
        }

        // Add last point if below and not already added
        if points.last!.y >= minY {
            if result.isEmpty || result.last != points.last {
                result.append(points.last!)
            }
        }
        if let last = points.last, last.y >= minY, result.last?.x != last.x || result.last?.y != last.y {
            result.append(last)
        }
        return result
    }
}

private struct LaneCarpetShape: Shape {
    let vehicleRect: CGRect?
    let canvasSize: CGSize
    let horizonY: Double

    func path(in rect: CGRect) -> Path {
        let topY = vehicleRect?.maxY ?? canvasSize.height * horizonY
        let topWidth = vehicleRect?.width ?? canvasSize.width * 0.12
        let topCenter = vehicleRect?.midX ?? canvasSize.width / 2
        let bottomY = canvasSize.height
        let bottomWidth = canvasSize.width * 0.36
        return Path { path in
            path.move(to: CGPoint(x: topCenter - topWidth / 2, y: topY))
            path.addLine(to: CGPoint(x: topCenter + topWidth / 2, y: topY))
            path.addLine(to: CGPoint(x: canvasSize.width / 2 + bottomWidth / 2, y: bottomY))
            path.addLine(to: CGPoint(x: canvasSize.width / 2 - bottomWidth / 2, y: bottomY))
            path.closeSubpath()
        }
    }
}

private struct VehicleTargetOverlay: View {
    let screenRect: CGRect
    let distance: Double?
    let alertState: ADASAlertState
    let leadTrackID: Int?
    @State private var pulse = false

    private var barColor: Color {
        switch alertState {
        case .normal: return Color(red: 0.0, green: 0.902, blue: 0.463)    // emerald
        case .warning: return Color(red: 1.0, green: 0.769, blue: 0.0)      // amber
        case .critical: return Color(red: 1.0, green: 0.09, blue: 0.267)    // red
        }
    }

    private var isCriticalPulse: Bool {
        alertState == .critical
    }

    var body: some View {
        GeometryReader { proxy in
            let tagX = min(max(screenRect.maxX + 6 + 24, 24), proxy.size.width - 24)
            let tagY = min(max(screenRect.minY - 12, 14), proxy.size.height - 14)

            ZStack {
                // Bracket around vehicle
                BracketShape(screenRect: screenRect)
                    .stroke(barColor, style: StrokeStyle(lineWidth: 3, lineCap: .square, lineJoin: .round))
                    .shadow(color: barColor.opacity(0.8), radius: 5)
                    .opacity(pulse ? 0.45 : 1)
                    .animation(.easeInOut(duration: 0.55).repeatForever(autoreverses: true), value: pulse)

                // Distance + Track ID tag
                VStack(alignment: .leading, spacing: 2) {
                    if let distance {
                        Text(String(format: "%.0fm", distance))
                            .font(.system(size: 13, weight: .bold, design: .rounded))
                            .foregroundColor(.white)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(Color.black.opacity(0.62), in: Capsule())
                    }
                    if let trackID = leadTrackID {
                        Text("#\(trackID)")
                            .font(.system(size: 11, weight: .bold, design: .rounded))
                            .foregroundColor(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(Color.black.opacity(0.62), in: Capsule())
                    }
                }
                .position(x: tagX, y: tagY)

                // Perspective floor bars below bumper
                DistanceFloorBars(
                    vehicleRect: screenRect,
                    canvasSize: proxy.size,
                    alertState: alertState,
                    barColor: barColor,
                    isCriticalPulse: isCriticalPulse
                )
            }
        }
        .onAppear {
            withAnimation(.easeInOut(duration: 0.55).repeatForever(autoreverses: true)) { pulse = true }
        }
        .allowsHitTesting(false)
    }
}

private struct DistanceFloorBars: View {
    let vehicleRect: CGRect
    let canvasSize: CGSize
    let alertState: ADASAlertState
    let barColor: Color
    let isCriticalPulse: Bool
    @State private var criticalPulse = false

    var body: some View {
        let barRects = DistanceFloorBarGeometry.barRects(forVehicleRect: vehicleRect, in: canvasSize)
        let activeStates = DistanceFloorBarGeometry.activeBarStates(for: alertState)

        ZStack {
            ForEach(Array(barRects.enumerated()), id: \.offset) { index, rect in
                let shouldGlow = activeStates[index]
                let opacity: CGFloat = shouldGlow ? 1.0 : 0.35

                Rectangle()
                    .fill(barColor.opacity(opacity))
                    .frame(width: rect.width, height: rect.height)
                    .position(x: rect.midX, y: rect.midY)
                    .shadow(color: barColor.opacity(shouldGlow ? 0.6 : 0.2), radius: shouldGlow ? 4 : 1)
                    .scaleEffect(isCriticalPulse && criticalPulse ? 1.02 : 1.0)
                    .animation(
                        isCriticalPulse
                        ? .easeInOut(duration: 0.8).repeatForever(autoreverses: true)
                        : .default,
                        value: criticalPulse
                    )
            }
        }
        .onAppear {
            if isCriticalPulse {
                withAnimation(.easeInOut(duration: 0.8).repeatForever(autoreverses: true)) {
                    criticalPulse = true
                }
            }
        }
        .allowsHitTesting(false)
    }
}

private struct ThermalBadge: View {
    let state: ProcessInfo.ThermalState

    var body: some View {
        if state == .serious || state == .critical {
            Label(state == .critical ? "AI PAUSED (COOLING)" : "Phone warm · AI 3 FPS", systemImage: "thermometer.high")
                .font(.system(size: 12, weight: .bold, design: .rounded))
                .foregroundColor(.orange)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Color.black.opacity(0.55), in: Capsule())
        }
    }
}

/// Dynamic pop-up event badge for ADAS alerts (FCW, LDW, FMW/Stop-and-Go).
/// Renders in lower-center HUD safe zone with smooth scale+opacity transition.
/// Respects priority: FCW Critical > LDW Departure > FMW Stop-and-Go.
internal struct ADASEventPopupBadge: View {
    @ObservedObject var model: DriveAssistantModel
    let usesVietnamese: Bool
    let ecoBlackHUD: Bool
    let hudMirrorMode: Bool

    private var activeEvent: ADASPopupEvent {
        ADASPopupEvent.resolve(from: model)
    }

    var body: some View {
        if activeEvent != .none {
            VStack(spacing: 6) {
                // Icon
                Image(systemName: activeEvent.systemImageName)
                    .font(.system(size: 36, weight: .bold))
                    .foregroundColor(.white)
                    .shadow(color: activeEvent.glowColor, radius: 8)

                // Title
                Text(activeEvent.badgeTitle(usesVietnamese: usesVietnamese))
                    .font(.system(size: 18, weight: .black, design: .rounded))
                    .foregroundColor(.white)
                    .shadow(color: .black.opacity(0.6), radius: 2)

                // Subtitle
                Text(activeEvent.badgeSubtitle(usesVietnamese: usesVietnamese))
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .foregroundColor(.white.opacity(0.9))
                    .shadow(color: .black.opacity(0.5), radius: 1)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
            .background(
                ZStack {
                    Capsule()
                        .fill(activeEvent.badgeColor.opacity(0.95))
                    Capsule()
                        .stroke(Color.white.opacity(0.3), lineWidth: 1.5)
                }
                .shadow(color: activeEvent.glowColor.opacity(0.7), radius: 12)
            )
            .scaleEffect(1.0)
            .opacity(1.0)
            .transition(.scale.combined(with: .opacity))
            .animation(.spring(response: 0.25, dampingFraction: 0.7), value: activeEvent)
        }
    }
}

private struct BracketShape: Shape {
    let screenRect: CGRect

    func path(in rect: CGRect) -> Path {
        let left = screenRect.minX
        let right = screenRect.maxX
        let top = screenRect.minY
        let bottom = screenRect.maxY
        let length = min(22, min(right - left, bottom - top) * 0.3)
        return Path { path in
            path.move(to: CGPoint(x: left, y: top + length)); path.addLine(to: CGPoint(x: left, y: top)); path.addLine(to: CGPoint(x: left + length, y: top))
            path.move(to: CGPoint(x: right - length, y: top)); path.addLine(to: CGPoint(x: right, y: top)); path.addLine(to: CGPoint(x: right, y: top + length))
            path.move(to: CGPoint(x: left, y: bottom - length)); path.addLine(to: CGPoint(x: left, y: bottom)); path.addLine(to: CGPoint(x: left + length, y: bottom))
            path.move(to: CGPoint(x: right - length, y: bottom)); path.addLine(to: CGPoint(x: right, y: bottom)); path.addLine(to: CGPoint(x: right, y: bottom - length))
        }
    }
}

private struct HorizonOverlay: View {
    @ObservedObject var motion: MotionManager
    
    private var levelColor: Color {
        (motion.isLevel || motion.isMountAligned) ? Color(red: 0.0, green: 0.902, blue: 0.463) : Color(red: 1.0, green: 0.769, blue: 0.0)
    }
    
    private var levelText: String {
        if motion.isMountAligned {
            return "MOUNT ALIGNED"
        } else if motion.isLevel {
            return "0.0° LEVEL"
        } else {
            return String(format: "R: %.1f° P: %.1f°", motion.deltaRoll, motion.deltaPitch)
        }
    }
    
    private var rollRadians: Double { motion.rollDegrees * .pi / 180 }
    
    private func makeLinePath(in size: CGSize) -> Path {
        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        let horizonY = size.height * motion.effectiveHorizonY
        let lineLen = size.width * 1.2
        let halfLen = lineLen / 2
        let rollRad = rollRadians
        let dy = horizonY - center.y
        
        let rotCenterX = center.x - dy * sin(rollRad)
        let rotCenterY = center.y + dy * cos(rollRad)
        let dirX = cos(rollRad)
        let dirY = sin(rollRad)
        
        let startX = rotCenterX - dirX * halfLen
        let startY = rotCenterY - dirY * halfLen
        let endX = rotCenterX + dirX * halfLen
        let endY = rotCenterY + dirY * halfLen
        
        return Path { path in
            path.move(to: CGPoint(x: startX, y: startY))
            path.addLine(to: CGPoint(x: endX, y: endY))
        }
    }
    
    var body: some View {
        GeometryReader { proxy in
            let linePath = makeLinePath(in: proxy.size)
            let center = CGPoint(x: proxy.size.width / 2, y: proxy.size.height / 2)
            
            let horizonLine = linePath
                .stroke(style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: [12, 8], dashPhase: 0))
                .foregroundColor(levelColor)
                .shadow(color: levelColor.opacity(0.6), radius: 3)
            
            let centerText = Text(levelText)
                .font(.system(size: 14, weight: .bold, design: .rounded))
                .foregroundColor(levelColor)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Color.black.opacity(0.65), in: Capsule())
                .position(center)
            
            ZStack {
                horizonLine
                centerText
            }
        }
        .allowsHitTesting(false)
        .ignoresSafeArea(.all)
    }
}

extension View {
    func glassCapsule(enabled: Bool, nightDim: Bool = false) -> some View {
        modifier(GlassBackgroundModifier(shape: Capsule(), isEnabled: enabled, nightDim: nightDim))
    }

    func glassCard(cornerRadius: CGFloat, enabled: Bool, nightDim: Bool = false) -> some View {
        modifier(GlassBackgroundModifier(shape: RoundedRectangle(cornerRadius: cornerRadius), isEnabled: enabled, nightDim: nightDim))
    }

    func glassCircle(enabled: Bool, nightDim: Bool = false) -> some View {
        modifier(GlassBackgroundModifier(shape: Circle(), isEnabled: enabled, nightDim: nightDim))
    }
}

private struct GlassBackgroundModifier<ShapeType: Shape>: ViewModifier {
    let shape: ShapeType
    let isEnabled: Bool
    let nightDim: Bool

    func body(content: Content) -> some View {
        content.background {
            if isEnabled {
                GlassSurface(shape: shape, nightDim: nightDim)
            } else {
                SolidSurface(shape: shape, nightDim: nightDim)
            }
        }
    }
}

private struct GlassSurface<ShapeType: Shape>: View {
    let shape: ShapeType
    let nightDim: Bool

    var body: some View {
        shape
            .fill(.ultraThinMaterial)
            .overlay(
                LinearGradient(
                    colors: [
                        Color.white.opacity(nightDim ? 0.15 : 0.22),
                        Color.white.opacity(nightDim ? 0.03 : 0.05),
                        Color.black.opacity(nightDim ? 0.10 : 0.07)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                .clipShape(shape)
            )
            .overlay(
                shape
                    .stroke(
                        LinearGradient(
                            colors: [
                                Color.white.opacity(nightDim ? 0.30 : 0.45),
                                Color.white.opacity(nightDim ? 0.05 : 0.08),
                                Color.white.opacity(nightDim ? 0.15 : 0.22)
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 1
                    )
            )
            .shadow(color: Color.black.opacity(nightDim ? 0.20 : 0.16), radius: 10, x: 0, y: 5)
    }
}

private struct SolidSurface<ShapeType: Shape>: View {
    let shape: ShapeType
    let nightDim: Bool

    var body: some View {
        shape
            .fill(Color.black.opacity(nightDim ? 0.75 : 0.58))
            .overlay(shape.stroke(Color.white.opacity(nightDim ? 0.08 : 0.12), lineWidth: 1))
    }
}

// MARK: - Speed Camera HUD Pill
private struct SpeedCameraHUDPill: View {
    let camera: SpeedCamera
    let distance: CLLocationDistance
    let speedKMPH: Double
    let isPinned: Bool
    let onPin: () -> Void
    let usesVietnamese: Bool
    let glassEnabled: Bool
    let nightDim: Bool

    private var isOverspeeding: Bool { speedKMPH > Double(camera.speedLimit) }
    private var distanceText: String { "\(Int(distance))m" }
    private var limitText: String { "\(camera.speedLimit) km/h" }

    @State private var showPinAction = false

    var body: some View {
        HStack(spacing: 8) {
            // Camera icon
            Image(systemName: "camera.metering.spot")
                .font(.system(size: 16, weight: .semibold))
                .foregroundColor(isOverspeeding ? .orange : .cyan)

            // Speed limit
            Text(limitText)
                .font(.system(size: 13, weight: .bold, design: .rounded))
                .foregroundColor(isOverspeeding ? .orange : .white)
                .monospacedDigit()

            // Distance countdown
            Text(distanceText)
                .font(.system(size: 13, weight: .bold, design: .rounded))
                .foregroundColor(isOverspeeding ? .orange : .white.opacity(0.85))
                .monospacedDigit()

            // Pin indicator
            if isPinned {
                Image(systemName: "pin.fill")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundColor(.orange)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .glassCapsule(enabled: glassEnabled, nightDim: nightDim)
        .overlay(
            // Overspeeding border pulse
            Capsule()
                .stroke(isOverspeeding ? Color.orange : Color.clear, lineWidth: isOverspeeding ? 2 : 0)
                .animation(.easeInOut(duration: 0.6).repeatForever(autoreverses: true), value: isOverspeeding)
        )
        .contextMenu {
            Button(action: onPin) {
                Label(usesVietnamese ? "Ghim camera này" : "Pin Speed Camera", systemImage: "pin")
            }
        }
        .onLongPressGesture {
            onPin()
        }
        .animation(.spring(response: 0.3, dampingFraction: 0.8), value: isPinned)
    }
}

// MARK: - Headlight Reminder Pill
private struct HeadlightReminderPill: View {
    let usesVietnamese: Bool
    let glassEnabled: Bool

    private var label: String { usesVietnamese ? "Bật đèn chiếu sáng" : "Turn on headlights" }
    private var iconColor: Color { .orange }

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "headlight.low.beam.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(iconColor)

            Text(label)
                .font(.system(size: 12, weight: .bold, design: .rounded))
                .foregroundColor(.white)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .glassCapsule(enabled: glassEnabled, nightDim: false)
        .background(
            // Background view to provide a UIView with accessibility identifier for UI testing
            Color.clear
                .accessibilityIdentifier("headlight_reminder_pill")
                .accessibilityLabel(label)
        )
    }
}
