import SwiftUI
import Combine

/// 3-step Pre-Drive Setup Wizard:
/// Step 1 – Language & Units
/// Step 2 – Hardware & AI Check
/// Step 3 – Windshield Mount & Hood Alignment
struct PreDriveSetupView: View {
    @ObservedObject var model: DriveAssistantModel
    @Environment(\.dismiss) private var dismiss
    @State private var step: Int = 0
    @State private var checkStatus: PreDriveCheckEvaluator.PreDriveCheckStatus?
    @State private var hardwareStatus: HardwareReadinessEvaluator.HardwareStatus?
    @State private var timer: Timer?
    @State private var unitsPreference: String = "metric"
    @State private var fcwSensitivity: Double = 0.7
    @State private var ldwSensitivity: Double = 0.6
    @State private var headlightReminderEnabled: Bool = true

    private let totalSteps = 3

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                TabView(selection: $step) {
                    languageRegionStep
                        .tag(0)
                    hardwareAICheckStep
                        .tag(1)
                    mountAlignmentStep
                        .tag(2)
                }
                .tabViewStyle(.page(indexDisplayMode: .never))
                .animation(.easeInOut(duration: 0.3), value: step)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle(navTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { model.completePreDriveSetup(); dismiss() } label: {
                        Image(systemName: "xmark")
                    }
                }

                ToolbarItem(placement: .navigationBarTrailing) {
                    // Previous
                    Button {
                        withAnimation { step -= 1 }
                    } label: {
                        Image(systemName: "chevron.left")
                    }
                    .disabled(step == 0)
                    .opacity(step == 0 ? 0 : 1)
                }

                ToolbarItem(placement: .navigationBarTrailing) {
                    // Next / Complete
                    if step == totalSteps - 1 {
                        Button {
                            savePreferences()
                            model.start()
                            dismiss()
                        } label: {
                            Image(systemName: "checkmark")
                                .foregroundStyle(.green)
                                .font(.title3.weight(.semibold))
                        }
                        .disabled(!(hardwareStatus?.isHardwareReady ?? false))
                    } else {
                        Button {
                            if step == 1 && !(hardwareStatus?.isHardwareReady ?? false) { return }
                            withAnimation { step += 1 }
                        } label: {
                            Image(systemName: "chevron.right")
                        }
                        .disabled(step == 1 && !(hardwareStatus?.isHardwareReady ?? false))
                    }
                }
            }
            .onAppear {
                startPeriodicCheck()
                loadPreferences()
            }
            .onDisappear {
                timer?.invalidate()
            }
        }
    }

    // MARK: - Nav Title

    private var navTitle: String {
        switch step {
        case 0: return model.usesVietnamese ? "1/3 • Ngôn ngữ & Đơn vị" : "1/3 • Language & Units"
        case 1: return model.usesVietnamese ? "2/3 • Phần cứng & AI" : "2/3 • Hardware & AI"
        case 2: return model.usesVietnamese ? "3/3 • Khoảng cách đầu xe" : "3/3 • Camera-to-Bumper"
        default: return ""
        }
    }

    // MARK: - Step 1: Language & Units

    private var languageRegionStep: some View {
        ScrollView {
            VStack(spacing: 20) {
                // Compact subtitle
                Text(model.usesVietnamese
                     ? "Thiết lập cảnh báo giọng nói ADAS, hiển thị giới hạn tốc độ và đơn vị đo."
                     : "Configure ADAS voice alerts, speed limit display, and units.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)

                // Compact GroupBox with segmented pickers
                GroupBox {
                    VStack(spacing: 14) {
                        Picker(model.usesVietnamese ? "Ngôn ngữ" : "Language", selection: Binding(
                            get: { model.usesVietnamese ? "vi-VN" : "en-US" },
                            set: { newValue in
                                model.usesVietnamese = (newValue == "vi-VN")
                            }
                        )) {
                            Text("Tiếng Việt").tag("vi-VN")
                            Text("English").tag("en-US")
                        }
                        .pickerStyle(.segmented)
                        .padding(.horizontal, 4)

                        Picker(model.usesVietnamese ? "Đơn vị" : "Units", selection: $unitsPreference) {
                            Text("km/h, m").tag("metric")
                            Text("mph, ft").tag("imperial")
                        }
                        .pickerStyle(.segmented)
                        .padding(.horizontal, 4)
                    }
                    .padding(.vertical, 12)
                } label: {
                    EmptyView()
                }
                .padding(.horizontal, 24)

                Text(model.usesVietnamese
                     ? "Bạn có thể thay đổi tùy chọn này trong Cài đặt bất cứ lúc nào."
                     : "You can change these anytime in Settings.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
                    .padding(.bottom, 24)
            }
            .padding(.top, 24)
        }
    }

    // MARK: - Step 2: Hardware & AI Check

    private var hardwareAICheckStep: some View {
        ScrollView {
            VStack(spacing: 0) {
                LazyVGrid(columns: [
                    GridItem(.flexible(), spacing: 10),
                    GridItem(.flexible(), spacing: 10),
                    GridItem(.flexible(), spacing: 10),
                ], spacing: 10) {
                    // Camera
                    CompactCheckRow(
                        icon: "camera.fill",
                        title: model.usesVietnamese ? "Camera" : "Camera",
                        subtitle: cameraSubtitle,
                        status: checkStatus?.cameraReady ?? false,
                        isChecking: checkStatus == nil
                    )

                    // AI Models
                    CompactCheckRow(
                        icon: "brain.head.profile",
                        title: model.usesVietnamese ? "AI Models" : "AI Models",
                        subtitle: aiModelsSubtitle,
                        status: checkStatus?.aiModelsReady ?? false,
                        isChecking: checkStatus == nil
                    )

                    // GPS
                    CompactCheckRow(
                        icon: "location.fill",
                        title: model.usesVietnamese ? "GPS" : "GPS",
                        subtitle: gpsSubtitle,
                        status: checkStatus?.gpsReady ?? false,
                        isChecking: checkStatus == nil
                    )

                    // Motion
                    CompactCheckRow(
                        icon: "gyroscope",
                        title: model.usesVietnamese ? "Motion" : "Motion",
                        subtitle: motionSubtitle,
                        status: checkStatus?.motionReady ?? false,
                        isChecking: checkStatus == nil
                    )

                    // AI Compute Engine
                    if let status = checkStatus {
                        CompactCheckRow(
                            icon: "cpu",
                            title: model.usesVietnamese ? "AI Engine" : "AI Engine",
                            subtitle: status.computeAcceleratorLabel,
                            status: status.metalGPUAvailable,
                            isChecking: false
                        )
                    } else {
                        CompactCheckRow(
                            icon: "cpu",
                            title: model.usesVietnamese ? "AI Engine" : "AI Engine",
                            subtitle: model.usesVietnamese ? "Đang kiểm tra…" : "Checking…",
                            status: false,
                            isChecking: true
                        )
                    }

                    // Thermal Status
                    if let status = checkStatus {
                        CompactCheckRow(
                            icon: "thermometer",
                            title: model.usesVietnamese ? "Thermal" : "Thermal",
                            subtitle: status.isThermalHealthy
                                ? (model.usesVietnamese ? "Mát (Nominal)" : "Nominal")
                                : (model.usesVietnamese ? "Ấm (Warm)" : "Warm"),
                            status: status.isThermalHealthy,
                            isChecking: false
                        )
                    } else {
                        CompactCheckRow(
                            icon: "thermometer",
                            title: model.usesVietnamese ? "Thermal" : "Thermal",
                            subtitle: model.usesVietnamese ? "Đang kiểm tra…" : "Checking…",
                            status: false,
                            isChecking: true
                        )
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 16)

                if let status = checkStatus, status.isFullyReady {
                    VStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 32))
                            .foregroundStyle(.green)
                        Text(model.usesVietnamese ? "Tất cả hệ thống sẵn sàng" : "All Systems Ready")
                            .font(.subheadline.weight(.medium))
                        Text(model.usesVietnamese ? "Nhấn Tiếp theo để căn chỉnh giá đỡ." : "Tap Next to continue to mount alignment.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .padding(.top, 12)
                    .padding(.bottom, 24)
                } else if let hw = hardwareStatus, hw.isHardwareReady {
                    VStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 32))
                            .foregroundStyle(.orange)
                        Text(model.usesVietnamese ? "Phần cứng đã sẵn sàng" : "Hardware Ready")
                            .font(.subheadline.weight(.medium))
                        Text(model.usesVietnamese ? "GPS chưa sẵn sàng." : "GPS not yet ready.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .padding(.top, 12)
                    .padding(.bottom, 24)
                }
            }
        }
    }

    // MARK: - Step 2 Subtitles

    private var cameraSubtitle: String {
        guard let status = checkStatus else { return model.usesVietnamese ? "Đang kiểm tra…" : "Checking…" }
        return status.cameraReady
            ? (model.usesVietnamese ? "Đã cấp quyền • 15 FPS" : "Authorized • 15 FPS")
            : (model.usesVietnamese ? "Chưa cấp quyền" : "Permission required")
    }

    private var aiModelsSubtitle: String {
        guard let status = checkStatus else { return model.usesVietnamese ? "Đang nạp mô hình…" : "Loading models…" }
        return status.aiModelsReady
            ? (model.usesVietnamese ? "YOLOv8 + UFLDv2 sẵn sàng" : "YOLOv8 + UFLDv2 ready")
            : (model.usesVietnamese ? "Đang nạp mô hình…" : "Loading models…")
    }

    private var gpsSubtitle: String {
        guard let status = checkStatus else { return model.usesVietnamese ? "Đang dò vệ tinh…" : "Acquiring signal…" }
        return status.gpsReady
            ? (model.usesVietnamese ? "Tín hiệu vệ tinh tốt" : "Strong satellite fix")
            : (model.usesVietnamese ? "Đang dò vệ tinh…" : "Acquiring signal…")
    }

    private var motionSubtitle: String {
        guard let status = checkStatus else { return model.usesVietnamese ? "Chưa kích hoạt" : "Inactive" }
        return status.motionReady
            ? (model.usesVietnamese ? "Cảm biến nghiêng 10 Hz" : "10 Hz attitude active")
            : (model.usesVietnamese ? "Chưa kích hoạt" : "Inactive")
    }

    // MARK: - Step 3: Mount Alignment

    private var mountAlignmentStep: some View {
        ScrollView {
            VStack(spacing: 10) {
                calibrationStatusSection

                HoodOffsetDiagramView(hoodOffsetMeters: $model.hoodOffsetMeters, usesVietnamese: model.usesVietnamese)
                    .frame(height: 135)
                    .padding(.horizontal, 16)

                VStack(spacing: 8) {
                    HStack {
                        Text(model.usesVietnamese ? "Khoảng cách:" : "Distance:").font(.subheadline.weight(.medium))
                        Spacer()
                        Text(String(format: "%.1f m", model.hoodOffsetMeters)).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                    }
                    Slider(value: $model.hoodOffsetMeters, in: 0.0...3.0, step: 0.1) {
                        Text(model.usesVietnamese ? "Khoảng cách nắp capo" : "Hood Offset")
                    } minimumValueLabel: { Text("0.0 m").font(.caption2).foregroundStyle(.secondary) } maximumValueLabel: { Text("3.0 m").font(.caption2).foregroundStyle(.secondary) }
                    .tint(Color.accentColor)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(Color(.secondarySystemGroupedBackground)).clipShape(RoundedRectangle(cornerRadius: 10))
                .padding(.horizontal, 16)
            }
            .padding(.top, 16)
            .padding(.bottom, 24)
        }
    }

    private var calibrationStatusSection: some View {
        VStack(spacing: 8) {
            HStack {
                Image(systemName: model.motion.isAutoCalibrating ? "arrow.clockwise" : "checkmark.circle")
                    .foregroundStyle(model.motion.isAutoCalibrated ? .green : .orange)
                    .rotationEffect(.degrees(model.motion.isAutoCalibrating ? 360 : 0))
                    .animation(model.motion.isAutoCalibrating ? .linear(duration: 1).repeatForever(autoreverses: false) : .default, value: model.motion.isAutoCalibrating)
                Text(model.motion.isAutoCalibrated
                     ? (model.usesVietnamese ? "Đã hiệu chuẩn tự động" : "Auto-Calibrated")
                     : (model.motion.isAutoCalibrating
                        ? (model.usesVietnamese ? "Đang hiệu chuẩn tự động…" : "Auto-Calibrating…")
                        : (model.usesVietnamese ? "Cần căn chỉnh thủ công" : "Manual Alignment Needed")))
                    .font(.subheadline.weight(.medium))
                Spacer()
            }

            if model.motion.hasSavedMountProfile {
                Label(model.usesVietnamese ? "Đã phát hiện hồ sơ giá đỡ đã lưu" : "Saved Mount Profile Detected", systemImage: "checkmark.circle.fill")
                    .font(.caption2).foregroundStyle(.green)
            }
        }
        .padding(.horizontal, 16)
    }

    // MARK: - Helpers

    private func startPeriodicCheck() {
        checkStatus = PreDriveCheckEvaluator.evaluate(model: model)
        hardwareStatus = HardwareReadinessEvaluator.evaluate(model: model)
        timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { _ in
            Task { @MainActor in
                checkStatus = PreDriveCheckEvaluator.evaluate(model: model)
                hardwareStatus = HardwareReadinessEvaluator.evaluate(model: model)
            }
        }
    }

    private func loadPreferences() {
        unitsPreference = UserDefaults.standard.string(forKey: "preDriveUnits") ?? "metric"
        fcwSensitivity = UserDefaults.standard.double(forKey: "preDriveFCWSensitivity") == 0 ? 0.7 : UserDefaults.standard.double(forKey: "preDriveFCWSensitivity")
        ldwSensitivity = UserDefaults.standard.double(forKey: "preDriveLDWSensitivity") == 0 ? 0.6 : UserDefaults.standard.double(forKey: "preDriveLDWSensitivity")
        headlightReminderEnabled = UserDefaults.standard.bool(forKey: "preDriveHeadlightReminder")
    }

    private func savePreferences() {
        UserDefaults.standard.set(unitsPreference, forKey: "preDriveUnits")
        UserDefaults.standard.set(fcwSensitivity, forKey: "preDriveFCWSensitivity")
        UserDefaults.standard.set(ldwSensitivity, forKey: "preDriveLDWSensitivity")
        UserDefaults.standard.set(headlightReminderEnabled, forKey: "preDriveHeadlightReminder")
        model.applyPreDrivePreferences(
            language: model.usesVietnamese ? "vi-VN" : "en-US",
            units: unitsPreference,
            fcwSensitivity: fcwSensitivity,
            ldwSensitivity: ldwSensitivity,
            headlightReminderEnabled: headlightReminderEnabled
        )
        model.completePreDriveSetup()
    }
}

// MARK: - Supporting Views

private struct CompactCheckRow: View {
    let icon: String
    let title: String
    var subtitle: String? = nil
    let status: Bool
    let isChecking: Bool

    var body: some View {
        VStack(spacing: 6) {
            ZStack {
                Circle()
                    .fill(status ? Color.green.opacity(0.15) : Color(.systemGray5))
                    .frame(width: 36, height: 36)
                if isChecking {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: icon)
                        .font(.title3)
                        .foregroundStyle(status ? .green : .secondary)
                }
            }

            Text(title)
                .font(.caption2.weight(.medium))
                .multilineTextAlignment(.center)

            if let subtitle = subtitle {
                Text(subtitle)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
            }

            if isChecking {
                ProgressView().controlSize(.small)
            } else {
                Image(systemName: status ? "checkmark.circle.fill" : "xmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(status ? .green : .red)
            }
        }
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }
}

/// Layout metrics for the hood offset diagram
private struct HoodOffsetLayout {
    let w: CGFloat
    let h: CGFloat
    let groundY: CGFloat
    let carLength: CGFloat
    let carHeight: CGFloat
    let rearX: CGFloat
    let frontX: CGFloat
    let roofY: CGFloat
    let beltY: CGFloat
    let rearRoofX: CGFloat
    let frontRoofX: CGFloat
    let hoodStartX: CGFloat
    let bumperTipX: CGFloat
    let camX: CGFloat
    let camY: CGFloat
    let measureY: CGFloat
    let wheelRadius: CGFloat

    init(width: CGFloat, height: CGFloat, hoodOffsetMeters: Double) {
        self.w = width
        self.h = height
        self.groundY = height * 0.80
        self.carLength = min(width * 0.62, 260.0)
        self.carHeight = min(height * 0.56, 68.0)
        self.rearX = (width - carLength) / 2.0
        self.frontX = rearX + carLength
        self.roofY = groundY - carHeight
        self.beltY = groundY - carHeight * 0.52
        self.rearRoofX = rearX + carLength * 0.16
        self.frontRoofX = rearX + carLength * 0.54
        self.hoodStartX = rearX + carLength * 0.72
        self.bumperTipX = frontX

        let ratio = CGFloat(min(max(hoodOffsetMeters / 3.0, 0.0), 1.0))
        self.camX = frontRoofX + (hoodStartX - frontRoofX) * (0.28 + 0.25 * (1.0 - ratio))
        self.camY = roofY + (beltY - roofY) * 0.34
        self.measureY = roofY - 14.0
        self.wheelRadius = min(carHeight * 0.24, 21.0)
    }
}

/// Side-view SUV/sedan silhouette showing camera-to-hood offset with dynamic dimension arrow
private struct HoodOffsetDiagramView: View {
    @Binding var hoodOffsetMeters: Double
    let usesVietnamese: Bool

    var body: some View {
        GeometryReader { geo in
            let layout = HoodOffsetLayout(width: geo.size.width, height: geo.size.height, hoodOffsetMeters: hoodOffsetMeters)
            HoodOffsetDiagramContent(layout: layout, hoodOffsetMeters: hoodOffsetMeters)
        }
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }
}

private struct HoodOffsetDiagramContent: View {
    let layout: HoodOffsetLayout
    let hoodOffsetMeters: Double

    var body: some View {
        ZStack {
            roadBaseline(layout: layout)
            fovCone(layout: layout)
            carBody(layout: layout)
            cabinWindows(layout: layout)
            wheels(layout: layout)
            cameraDot(layout: layout)
            verticalExtensions(layout: layout)
            dimensionArrow(layout: layout, hoodOffsetMeters: hoodOffsetMeters)
        }
    }

    @ViewBuilder
    private func roadBaseline(layout: HoodOffsetLayout) -> some View {
        Path { p in
            p.move(to: CGPoint(x: layout.rearX - 24, y: layout.groundY))
            p.addLine(to: CGPoint(x: layout.frontX + 36, y: layout.groundY))
        }
        .stroke(Color.secondary.opacity(0.35), lineWidth: 2)
    }

    @ViewBuilder
    private func fovCone(layout: HoodOffsetLayout) -> some View {
        Path { p in
            p.move(to: CGPoint(x: layout.camX, y: layout.camY))
            p.addLine(to: CGPoint(x: layout.frontX + 32, y: layout.camY - 16))
            p.addLine(to: CGPoint(x: layout.frontX + 32, y: layout.groundY - 2))
            p.closeSubpath()
        }
        .fill(
            LinearGradient(
                colors: [Color.cyan.opacity(0.28), Color.cyan.opacity(0.03)],
                startPoint: .leading,
                endPoint: .trailing
            )
        )
    }

    @ViewBuilder
    private func carBody(layout: HoodOffsetLayout) -> some View {
        let bodyPath = Path { p in
            p.move(to: CGPoint(x: layout.rearX + 8, y: layout.groundY - 12))
            p.addLine(to: CGPoint(x: layout.rearX + 4, y: layout.beltY + 4))
            p.addQuadCurve(
                to: CGPoint(x: layout.rearRoofX, y: layout.roofY),
                control: CGPoint(x: layout.rearX + 6, y: layout.roofY + 4)
            )
            p.addLine(to: CGPoint(x: layout.frontRoofX, y: layout.roofY))
            p.addLine(to: CGPoint(x: layout.hoodStartX, y: layout.beltY))
            p.addLine(to: CGPoint(x: layout.bumperTipX - 6, y: layout.beltY + 4))
            p.addQuadCurve(
                to: CGPoint(x: layout.bumperTipX, y: layout.groundY - 12),
                control: CGPoint(x: layout.bumperTipX + 2, y: layout.beltY + 14)
            )
            p.addLine(to: CGPoint(x: layout.rearX + 8, y: layout.groundY - 12))
            p.closeSubpath()
        }

        bodyPath.fill(Color(.secondarySystemBackground))
        bodyPath.stroke(Color.primary.opacity(0.75), lineWidth: 2)
    }

    @ViewBuilder
    private func cabinWindows(layout: HoodOffsetLayout) -> some View {
        Path { p in
            p.move(to: CGPoint(x: layout.rearRoofX + 6, y: layout.roofY + 6))
            p.addLine(to: CGPoint(x: layout.frontRoofX - 4, y: layout.roofY + 6))
            p.addLine(to: CGPoint(x: layout.hoodStartX - 10, y: layout.beltY - 3))
            p.addLine(to: CGPoint(x: layout.rearRoofX - 2, y: layout.beltY - 3))
            p.closeSubpath()
        }
        .fill(Color.cyan.opacity(0.18))
    }

    @ViewBuilder
    private func wheels(layout: HoodOffsetLayout) -> some View {
        ForEach([layout.rearX + layout.carLength * 0.23, layout.rearX + layout.carLength * 0.79], id: \.self) { wx in
            ZStack {
                Circle()
                    .fill(Color(.systemBackground))
                    .frame(width: layout.wheelRadius * 2 + 4, height: layout.wheelRadius * 2 + 4)
                Circle()
                    .fill(Color.primary.opacity(0.85))
                    .frame(width: layout.wheelRadius * 2, height: layout.wheelRadius * 2)
                Circle()
                    .fill(Color(.systemGray4))
                    .frame(width: layout.wheelRadius * 0.9, height: layout.wheelRadius * 0.9)
            }
            .position(x: wx, y: layout.groundY - layout.wheelRadius + 1)
        }
    }

    @ViewBuilder
    private func cameraDot(layout: HoodOffsetLayout) -> some View {
        Circle()
            .fill(Color.cyan)
            .frame(width: 11, height: 11)
            .overlay(Circle().stroke(Color.white, lineWidth: 1.5))
            .position(x: layout.camX, y: layout.camY)
    }

    @ViewBuilder
    private func verticalExtensions(layout: HoodOffsetLayout) -> some View {
        Path { p in
            p.move(to: CGPoint(x: layout.camX, y: layout.camY - 6))
            p.addLine(to: CGPoint(x: layout.camX, y: layout.measureY - 4))
            p.move(to: CGPoint(x: layout.bumperTipX, y: layout.groundY - 12))
            p.addLine(to: CGPoint(x: layout.bumperTipX, y: layout.measureY - 4))
        }
        .stroke(Color.cyan, style: StrokeStyle(lineWidth: 1.2, dash: [4, 3]))
    }

    @ViewBuilder
    private func dimensionArrow(layout: HoodOffsetLayout, hoodOffsetMeters: Double) -> some View {
        Path { p in
            p.move(to: CGPoint(x: layout.camX, y: layout.measureY))
            p.addLine(to: CGPoint(x: layout.bumperTipX, y: layout.measureY))
            p.move(to: CGPoint(x: layout.camX + 6, y: layout.measureY - 4))
            p.addLine(to: CGPoint(x: layout.camX, y: layout.measureY))
            p.addLine(to: CGPoint(x: layout.camX + 6, y: layout.measureY + 4))
            p.move(to: CGPoint(x: layout.bumperTipX - 6, y: layout.measureY - 4))
            p.addLine(to: CGPoint(x: layout.bumperTipX, y: layout.measureY))
            p.addLine(to: CGPoint(x: layout.bumperTipX - 6, y: layout.measureY + 4))
        }
        .stroke(Color.cyan, lineWidth: 1.8)

        Text(String(format: "%.1f m", hoodOffsetMeters))
            .font(.system(size: 12, weight: .bold, design: .rounded))
            .monospacedDigit()
            .foregroundColor(.white)
            .padding(.horizontal, 8)
            .padding(.vertical, 2)
            .background(Color.cyan.opacity(0.9), in: Capsule())
            .position(x: (layout.camX + layout.bumperTipX) / 2.0, y: layout.measureY)
    }
}
