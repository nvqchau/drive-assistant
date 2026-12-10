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

                ToolbarItem(placement: .primaryAction) {
                    HStack(spacing: 16) {
                        // Previous
                        Button {
                            withAnimation { step -= 1 }
                        } label: {
                            Image(systemName: "chevron.left")
                        }
                        .disabled(step == 0)
                        .opacity(step == 0 ? 0 : 1)

                        // Next / Complete
                        if step == totalSteps - 1 {
                            // Step 3 -> complete directly (no extra completion screen)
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
                            // Step 0 -> 1 or 1 -> 2
                            Button {
                                if step == 1 && !(hardwareStatus?.isHardwareReady ?? false) { return }
                                withAnimation { step += 1 }
                            } label: {
                                Image(systemName: "chevron.right")
                            }
                            .disabled(
                                step == 1 && !(hardwareStatus?.isHardwareReady ?? false)
                            )
                        }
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

            Spacer(minLength: 0)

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

    // MARK: - Step 2: Hardware & AI Check

    private var hardwareAICheckStep: some View {
        VStack(spacing: 0) {
            LazyVGrid(columns: [
                GridItem(.flexible(), spacing: 12),
                GridItem(.flexible(), spacing: 12),
            ], spacing: 12) {
                // Camera
                CompactCheckRow(
                    icon: "camera.fill",
                    title: model.usesVietnamese ? "Camera" : "Camera",
                    status: checkStatus?.cameraReady ?? false,
                    isChecking: checkStatus == nil
                )

                // AI Models
                CompactCheckRow(
                    icon: "brain.head.profile",
                    title: model.usesVietnamese ? "AI Models" : "AI Models",
                    status: checkStatus?.aiModelsReady ?? false,
                    isChecking: checkStatus == nil
                )

                // GPS
                CompactCheckRow(
                    icon: "location.fill",
                    title: model.usesVietnamese ? "GPS" : "GPS",
                    status: checkStatus?.gpsReady ?? false,
                    isChecking: checkStatus == nil
                )

                // Motion
                CompactCheckRow(
                    icon: "gyroscope",
                    title: model.usesVietnamese ? "Motion" : "Motion",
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
                }

                // Thermal Status
                if let status = checkStatus {
                    CompactCheckRow(
                        icon: "thermometer",
                        title: model.usesVietnamese ? "Thermal" : "Thermal",
                        subtitle: status.isThermalHealthy ? (model.usesVietnamese ? "Mát" : "Nominal") : (model.usesVietnamese ? "Ấm" : "Warm"),
                        status: status.isThermalHealthy,
                        isChecking: false
                    )
                }

                // Mount Calibration
                CompactCheckRow(
                    icon: "iphone.gen3.radiowaves.left.and.right",
                    title: model.usesVietnamese ? "Hiệu chuẩn" : "Mount",
                    status: checkStatus?.mountCalibrated ?? false,
                    isChecking: checkStatus == nil
                )
            }
            .padding(.horizontal, 12)
            .padding(.top, 16)

            Spacer(minLength: 0)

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
                .padding(.bottom, 24)
            } else if let hw = hardwareStatus, hw.isHardwareReady {
                VStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 32))
                        .foregroundStyle(.orange)
                    Text(model.usesVietnamese ? "Phần cứng đã sẵn sàng" : "Hardware Ready")
                        .font(.subheadline.weight(.medium))
                    Text(model.usesVietnamese ? "GPS hoặc Hiệu chuẩn chưa sẵn sàng." : "GPS or Mount Calibration not yet ready.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(.bottom, 24)
            }
        }
    }

    // MARK: - Step 3: Mount Alignment

    private var mountAlignmentStep: some View {
        VStack(spacing: 0) {
            calibrationStatusSection

            HoodOffsetDiagramView(hoodOffsetMeters: $model.hoodOffsetMeters, usesVietnamese: model.usesVietnamese)
                .frame(height: 200)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)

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

            Button { model.motion.saveCurrentMountAngle() } label: {
                Label(model.usesVietnamese ? "Lưu góc gắn hiện tại" : "Save Mount Angle", systemImage: "square.and.arrow.down").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent).controlSize(.regular).padding(.horizontal, 16)
            .padding(.bottom, 24)
        }
        .padding(.top, 16)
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

/// Side-view sedan/SUV silhouette showing camera-to-hood offset with dynamic dimension arrow
private struct HoodOffsetDiagramView: View {
    @Binding var hoodOffsetMeters: Double
    let usesVietnamese: Bool

    var body: some View {
        GeometryReader { geo in
            HoodOffsetDiagramContent(
                width: geo.size.width,
                height: geo.size.height,
                hoodOffsetMeters: hoodOffsetMeters,
                usesVietnamese: usesVietnamese
            )
        }
        .background(Color(.systemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color(.systemGray4), lineWidth: 1))
    }
}

private struct HoodOffsetDiagramContent: View {
    let width: CGFloat
    let height: CGFloat
    let hoodOffsetMeters: Double
    let usesVietnamese: Bool

    private var layout: HoodOffsetLayout {
        HoodOffsetLayout(width: width, height: height, hoodOffsetMeters: hoodOffsetMeters)
    }

    var body: some View {
        ZStack {
            // Ground line
            Path { p in
                p.move(to: CGPoint(x: layout.carLeft - 20, y: layout.groundY))
                p.addLine(to: CGPoint(x: layout.carRight + 20, y: layout.groundY))
            }
            .stroke(Color(.label).opacity(0.6), lineWidth: 2)

            // Car body fill
            Group {
                Path { p in
                    p.move(to: CGPoint(x: layout.carLeft, y: layout.groundY))
                    p.addLine(to: CGPoint(x: layout.carLeft + 20, y: layout.groundY - 24))
                    p.addLine(to: CGPoint(x: layout.carLeft + 30, y: layout.groundY - 80))
                    p.addLine(to: CGPoint(x: layout.carLeft + 80, y: layout.groundY - 100))
                    p.addLine(to: CGPoint(x: layout.carLeft + 100, y: layout.groundY - 50))
                }
                .fill(Color(.systemBackground).opacity(0.85))
                Path { p in
                    p.move(to: CGPoint(x: layout.carLeft + 100, y: layout.groundY - 50))
                    p.addLine(to: CGPoint(x: layout.carRight - 20, y: layout.groundY - 4))
                    p.addLine(to: CGPoint(x: layout.carRight, y: layout.groundY))
                    p.addLine(to: CGPoint(x: layout.carLeft, y: layout.groundY))
                }
                .fill(Color(.systemBackground).opacity(0.85))
            }

            // Car body outline
            Group {
                Path { p in
                    p.move(to: CGPoint(x: layout.carLeft, y: layout.groundY))
                    p.addLine(to: CGPoint(x: layout.carLeft + 20, y: layout.groundY - 24))
                    p.addLine(to: CGPoint(x: layout.carLeft + 30, y: layout.groundY - 80))
                    p.addLine(to: CGPoint(x: layout.carLeft + 80, y: layout.groundY - 100))
                    p.addLine(to: CGPoint(x: layout.carLeft + 100, y: layout.groundY - 50))
                }
                .stroke(Color(.label).opacity(0.5), lineWidth: 1.5)
                Path { p in
                    p.move(to: CGPoint(x: layout.carLeft + 100, y: layout.groundY - 50))
                    p.addLine(to: CGPoint(x: layout.carRight - 20, y: layout.groundY - 4))
                    p.addLine(to: CGPoint(x: layout.carRight, y: layout.groundY))
                }
                .stroke(Color(.label).opacity(0.5), lineWidth: 1.5)
            }

            // Wheels
            Group {
                Circle().fill(Color(.label)).frame(width: 24, height: 24)
                    .position(x: layout.carLeft + 35, y: layout.groundY)
                Circle().fill(Color(.label)).frame(width: 24, height: 24)
                    .position(x: layout.carRight - 35, y: layout.groundY)
                Circle().fill(Color(.systemBackground)).frame(width: 10, height: 10)
                    .position(x: layout.carLeft + 35, y: layout.groundY)
                Circle().fill(Color(.systemBackground)).frame(width: 10, height: 10)
                    .position(x: layout.carRight - 35, y: layout.groundY)
            }

            // Windshield area
            Path { p in
                p.move(to: CGPoint(x: layout.carLeft + 70, y: layout.groundY - 92))
                p.addLine(to: CGPoint(x: layout.carLeft + 95, y: layout.groundY - 58))
                p.addLine(to: CGPoint(x: layout.carLeft + 95, y: layout.groundY - 50))
                p.addLine(to: CGPoint(x: layout.carLeft + 70, y: layout.groundY - 92))
            }
            .fill(Color.cyan.opacity(0.25))

            // Camera
            Group {
                Circle().fill(Color.cyan).frame(width: 12, height: 12)
                    .position(x: layout.cameraX, y: layout.cameraY)
                Image(systemName: "camera.fill")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(.white)
                    .position(x: layout.cameraX, y: layout.cameraY)
                Text(usesVietnamese ? "Camera" : "Camera")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                    .position(x: layout.cameraX, y: layout.cameraY - 18)
            }

            // Hood reference line
            Group {
                Path { p in
                    p.move(to: CGPoint(x: layout.carLeft + 15, y: layout.hoodY))
                    p.addLine(to: CGPoint(x: layout.carRight - 15, y: layout.hoodY))
                }
                .stroke(style: StrokeStyle(lineWidth: 2, dash: [6, 4])).foregroundStyle(.orange)
                Text(usesVietnamese ? "Nắp capo / Bumper" : "Hood / Bumper")
                    .font(.caption2).foregroundStyle(.orange)
                    .position(x: layout.cameraX, y: layout.hoodY + 16)
            }

            // Dynamic dimension arrow
            Group {
                Path { p in
                    p.move(to: CGPoint(x: layout.cameraX, y: layout.cameraY))
                    p.addLine(to: CGPoint(x: layout.cameraX + 22, y: layout.hoodY))
                }
                .stroke(Color.accentColor, lineWidth: 2)

                // Arrowheads at both ends
                Path { p in
                    p.move(to: CGPoint(x: layout.cameraX + 2, y: layout.cameraY + 4))
                    p.addLine(to: CGPoint(x: layout.cameraX + 6, y: layout.cameraY))
                    p.addLine(to: CGPoint(x: layout.cameraX + 2, y: layout.cameraY - 4))
                }
                .fill(Color.accentColor)
                Path { p in
                    p.move(to: CGPoint(x: layout.cameraX + 20, y: layout.hoodY + 4))
                    p.addLine(to: CGPoint(x: layout.cameraX + 24, y: layout.hoodY))
                    p.addLine(to: CGPoint(x: layout.cameraX + 20, y: layout.hoodY - 4))
                }
                .fill(Color.accentColor)

                Text(String(format: "%.1f m", hoodOffsetMeters))
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(Color.accentColor)
                    .position(x: layout.cameraX + 14, y: layout.cameraY - 22)
            }
        }
    }
}

private struct HoodOffsetLayout {
    let width: CGFloat
    let height: CGFloat
    let hoodOffsetMeters: Double

    let carWidth: CGFloat
    let carLeft: CGFloat
    let carRight: CGFloat
    let groundY: CGFloat
    let hoodY: CGFloat
    let cameraY: CGFloat
    let cameraX: CGFloat

    init(width: CGFloat, height: CGFloat, hoodOffsetMeters: Double) {
        self.width = width
        self.height = height
        self.hoodOffsetMeters = hoodOffsetMeters

        self.carWidth = width * 0.62
        self.carLeft = (width - carWidth) / 2
        self.carRight = carLeft + carWidth
        self.groundY = height * 0.82
        self.hoodY = groundY - 24
        self.cameraY = hoodY - 52
        self.cameraX = carLeft + carWidth * 0.55
    }
}
