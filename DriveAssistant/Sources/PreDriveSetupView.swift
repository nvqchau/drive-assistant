import SwiftUI
import Combine

/// 3-step Pre-Drive Setup Wizard:
/// Step 1 – Language & Region
/// Step 2 – Hardware & AI Check
/// Step 3 – Windshield Mount & Hood Alignment
struct PreDriveSetupView: View {
    @ObservedObject var model: DriveAssistantModel
    @Environment(\.dismiss) private var dismiss
    @State private var step: Int = 0
    @State private var checkStatus: PreDriveCheckEvaluator.PreDriveCheckStatus?
    @State private var hardwareStatus: HardwareReadinessEvaluator.HardwareStatus?
    @State private var timer: Timer?
    @State private var showCompletion = false
    @State private var languagePreference: String = "vi-VN"
    @State private var unitsPreference: String = "metric"
    @State private var fcwSensitivity: Double = 0.7
    @State private var ldwSensitivity: Double = 0.6
    @State private var headlightReminderEnabled: Bool = true

    private let totalSteps = 3

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                // Progress header
                progressHeader
                    .padding(.horizontal, 20)
                    .padding(.top, 16)

                // Step content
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

                // Navigation buttons
                navigationButtons
                    .padding(.horizontal, 20)
                    .padding(.bottom, 32)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle(model.usesVietnamese ? "Cài đặt trước khi lái" : "Pre-Drive Setup")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(model.usesVietnamese ? "Bỏ qua" : "Skip") {
                        model.completePreDriveSetup()
                        dismiss()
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
            .fullScreenCover(isPresented: $showCompletion, onDismiss: { dismiss() }) {
                PreDriveCompletionView(model: model)
            }
        }
    }

    // MARK: - Progress Header
    private var progressHeader: some View {
        VStack(spacing: 8) {
            HStack {
                ForEach(0..<totalSteps, id: \.self) { index in
                    Circle()
                        .fill(index <= step ? Color.accentColor : Color(.systemGray4))
                        .frame(width: 12, height: 12)
                        .overlay(
                            Circle()
                                .stroke(Color.accentColor, lineWidth: index == step ? 2 : 0)
                                .frame(width: 16, height: 16)
                        )
                    if index < totalSteps - 1 {
                        Rectangle()
                            .fill(index < step ? Color.accentColor : Color(.systemGray4))
                            .frame(height: 2)
                    }
                }
            }
            Text(stepTitle)
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
    }

    private var stepTitle: String {
        switch step {
        case 0: return model.usesVietnamese ? "Bước 1/3 – Ngôn ngữ & Đơn vị" : "Step 1 of 3 – Language & Region"
        case 1: return model.usesVietnamese ? "Bước 2/3 – Phần cứng & AI" : "Step 2 of 3 – Hardware & AI Check"
        case 2: return model.usesVietnamese ? "Bước 3/3 – Căn chỉnh chân trời & Nắp capo" : "Step 3 of 3 – Windshield Mount & Hood Alignment"
        default: return ""
        }
    }

    // MARK: - Step 1: Language & Region
    private var languageRegionStep: some View {
        ScrollView {
            VStack(spacing: 24) {
                VStack(spacing: 12) {
                    Image(systemName: "globe")
                        .font(.system(size: 48))
                        .foregroundStyle(Color.accentColor)
                    Text(model.usesVietnamese ? "Chọn Ngôn ngữ & Đơn vị" : "Choose Language & Region")
                        .font(.title2.bold())
                        .multilineTextAlignment(.center)
                    Text(model.usesVietnamese
                         ? "Thiết lập cảnh báo giọng nói ADAS, hiển thị giới hạn tốc độ và đơn vị đo."
                         : "This sets the ADAS voice alerts, speed limit display, and measurement units.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 16)
                }
                .padding(.top, 40)

                GroupBox {
                    VStack(spacing: 16) {
                        Picker(model.usesVietnamese ? "Ngôn ngữ" : "Language", selection: Binding(
                            get: { model.usesVietnamese ? "vi-VN" : "en-US" },
                            set: { newValue in
                                model.usesVietnamese = (newValue == "vi-VN")
                            }
                        )) {
                            Text("Tiếng Việt (Vietnamese)").tag("vi-VN")
                            Text("English").tag("en-US")
                        }
                        .pickerStyle(.menu)

                        Picker(model.usesVietnamese ? "Đơn vị" : "Units", selection: $unitsPreference) {
                            Text("Metric (km/h, m)").tag("metric")
                            Text("Imperial (mph, ft)").tag("imperial")
                        }
                        .pickerStyle(.menu)
                    }
                } label: {
                    Label(model.usesVietnamese ? "Ngôn ngữ & Đơn vị" : "Language & Units", systemImage: "globe")
                        .font(.headline)
                }
                .padding(.horizontal, 20)

                Spacer()

                Text(model.usesVietnamese
                     ? "Bạn có thể thay đổi tùy chọn này trong Cài đặt bất cứ lúc nào."
                     : "You can change these anytime in Settings.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 20)
            }
            .padding(.top, 16)
        }
    }

    // MARK: - Step 2: Hardware & AI Check
    private var hardwareAICheckStep: some View {
        ScrollView {
            VStack(spacing: 20) {
                // Camera
                CheckRow(
                    icon: "camera.fill",
                    title: model.usesVietnamese ? "Camera" : "Camera",
                    subtitle: model.usesVietnamese ? "Camera sau cho thị giác ADAS" : "Back camera access for ADAS vision",
                    status: checkStatus?.cameraReady ?? false,
                    isChecking: checkStatus == nil
                )

                // AI Models
                CheckRow(
                    icon: "brain.head.profile",
                    title: model.usesVietnamese ? "Mô hình AI" : "AI Models",
                    subtitle: model.usesVietnamese ? "Mô hình Core ML YOLOv8 + UFLDv2 thống nhất" : "Unified YOLOv8 + UFLDv2 Core ML model",
                    status: checkStatus?.aiModelsReady ?? false,
                    isChecking: checkStatus == nil
                )

                // GPS
                CheckRow(
                    icon: "location.fill",
                    title: model.usesVietnamese ? "Định vị GPS" : "GPS",
                    subtitle: model.usesVietnamese ? "Độ chính xác vị trí ≤ 30 m" : "Location accuracy ≤ 30 m",
                    status: checkStatus?.gpsReady ?? false,
                    isChecking: checkStatus == nil
                )

                // Motion
                CheckRow(
                    icon: "gyroscope",
                    title: model.usesVietnamese ? "Cảm biến chuyển động" : "Motion Sensors",
                    subtitle: model.usesVietnamese ? "Vector trọng lực 10 Hz" : "10 Hz gravity-vector attitude",
                    status: checkStatus?.motionReady ?? false,
                    isChecking: checkStatus == nil
                )

                // AI Compute Engine
                if let status = checkStatus {
                    CheckRow(
                        icon: "cpu",
                        title: model.usesVietnamese ? "Bộ xử lý AI (ANE / GPU)" : "AI Compute Engine",
                        subtitle: status.computeAcceleratorLabel,
                        status: status.metalGPUAvailable,
                        isChecking: false
                    )
                }

                // Thermal Status
                if let status = checkStatus {
                    CheckRow(
                        icon: "thermometer",
                        title: model.usesVietnamese ? "Trạng thái nhiệt" : "Thermal Status",
                        subtitle: status.isThermalHealthy ? (model.usesVietnamese ? "Mát / Nominal" : "Nominal") : (model.usesVietnamese ? "Ấm / Warm" : "Warm"),
                        status: status.isThermalHealthy,
                        isChecking: false
                    )
                }

                // Mount Calibration
                CheckRow(
                    icon: "iphone.gen3.radiowaves.left.and.right",
                    title: model.usesVietnamese ? "Hiệu chuẩn giá đỡ" : "Mount Calibration",
                    subtitle: model.usesVietnamese ? "Hồ sơ đã lưu hoặc tự động hiệu chuẩn" : "Saved profile or auto-calibrated horizon",
                    status: checkStatus?.mountCalibrated ?? false,
                    isChecking: checkStatus == nil
                )

                if let status = checkStatus, status.isFullyReady {
                    VStack(spacing: 12) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 48))
                            .foregroundStyle(.green)
                        Text(model.usesVietnamese ? "Tất cả hệ thống sẵn sàng" : "All Systems Ready")
                            .font(.headline)
                        Text(model.usesVietnamese
                             ? "Nhấn Tiếp theo để chuyển sang căn chỉnh giá đỡ."
                             : "Tap Next to continue to mount alignment.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .padding(.top, 20)
                } else if let hw = hardwareStatus, hw.isHardwareReady {
                    // Hardware ready but GPS or mount not ready — offer Continue Anyway
                    VStack(spacing: 12) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 48))
                            .foregroundStyle(.orange)
                        Text(model.usesVietnamese ? "Phần cứng đã sẵn sàng" : "Hardware Ready")
                            .font(.headline)
                        Text(model.usesVietnamese
                             ? "Camera, Mô hình AI và Cảm biến chuyển động đã sẵn sàng. GPS hoặc Hiệu chuẩn giá đờ chưa sẵn sàng."
                             : "Camera, AI Models, and Motion Sensors are ready. GPS or Mount Calibration not yet ready.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 16)
                    }
                    .padding(.top, 20)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 16)
        }
    }

    // MARK: - Step 3: Mount Alignment
    private var mountAlignmentStep: some View {
        ScrollView {
            VStack(spacing: 24) {
                horizonPreviewSection
                calibrationStatusSection
                hoodOffsetSection
                completeSetupButton
            }
            .padding(.top, 16)
        }
    }

    private var horizonPreviewSection: some View {
        VStack(spacing: 12) {
            Text(model.usesVietnamese ? "Căn chỉnh đường chân trời & Mũi xe" : "Align Horizon Line with Real Horizon")
                .font(.headline)
                .multilineTextAlignment(.center)

            Text(model.usesVietnamese
                 ? "Gắn điện thoại lên kính chắn gió. Đường vàng phải khớp với đường chân trời thực. Điều chỉnh giá đỡ cho đến khi căn chỉnh."
                 : "Mount phone on windshield. The yellow line should match the real horizon. Adjust mount until aligned.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 16)

            // Horizon preview
            ZStack {
                Rectangle()
                    .fill(Color.black)
                    .frame(height: 200)
                    .clipShape(RoundedRectangle(cornerRadius: 12))

                HorizonAlignmentGuide(
                    pitchOffset: model.motion.calibratedPitch,
                    rollOffset: model.motion.calibratedRoll
                )
                .frame(height: 200)
                .clipShape(RoundedRectangle(cornerRadius: 12))

                VStack {
                    Spacer()
                    Rectangle().fill(Color.white.opacity(0.5)).frame(height: 1)
                    Text(model.usesVietnamese ? "Tham chiếu Nắp capo" : "Hood Reference")
                        .font(.caption2).foregroundStyle(.white.opacity(0.7)).padding(.bottom, 8)
                }
            }
            .frame(height: 200).padding(.horizontal, 16)
        }
    }

    private var calibrationStatusSection: some View {
        VStack(spacing: 12) {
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
                    .font(.caption).foregroundStyle(.green)
            }

            Button { model.motion.saveCurrentMountAngle() } label: {
                Label(model.usesVietnamese ? "Lưu góc gắn hiện tại" : "Save Current Mount Angle", systemImage: "square.and.arrow.down").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent).controlSize(.large).padding(.horizontal, 20)

            if !model.motion.isAutoCalibrated && !model.motion.hasSavedMountProfile {
                Button { model.motion.startAutoCalibration() } label: {
                    Label(model.usesVietnamese ? "Bắt đầu tự động hiệu chuẩn" : "Start Auto-Calibration", systemImage: "wand.and.stars").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent).controlSize(.large).padding(.horizontal, 20)
            }
        }
        .padding(.horizontal, 20)
    }

    private var hoodOffsetSection: some View {
        VStack(spacing: 16) {
            Text(model.usesVietnamese ? "Khoảng cách Camera - Nắp capo (Hood Offset)" : "Camera-to-Hood Offset")
                .font(.headline).multilineTextAlignment(.center)

            Text(model.usesVietnamese
                 ? "Kéo thanh trượt để căn chỉnh khoảng cách từ camera đến mép nắp capo. Giá trị này dùng cho hiệu chuẩn khoảng cách FCW."
                 : "Drag slider to set distance from camera to hood edge. This value calibrates FCW distance measurements.")
                .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center).padding(.horizontal, 16)

            HoodOffsetDiagramView(hoodOffsetMeters: $model.hoodOffsetMeters, usesVietnamese: model.usesVietnamese)
                .frame(height: 180).padding(.horizontal, 20)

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
            .padding(.horizontal, 20).padding(.vertical, 12)
            .background(Color(.secondarySystemGroupedBackground)).clipShape(RoundedRectangle(cornerRadius: 12)).padding(.horizontal, 20)
        }
    }

    private var completeSetupButton: some View {
        Button { savePreferences(); showCompletion = true } label: {
            Text(model.usesVietnamese ? "Hoàn tất cài đặt" : "Complete Setup").frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent).controlSize(.large).padding(.horizontal, 20).padding(.top, 8)
    }

    // MARK: - Navigation Buttons
    private var navigationButtons: some View {
        HStack(spacing: 16) {
            if step > 0 {
                Button(model.usesVietnamese ? "Quay lại" : "Back") {
                    withAnimation { step -= 1 }
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
            }

            Spacer()

            if step < totalSteps - 1 {
                if step == 0 {
                    // Step 1 (Language): Always allow Next
                    Button(model.usesVietnamese ? "Tiếp theo" : "Next") {
                        withAnimation { step += 1 }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                } else if step == 1 {
                    // Step 2 (Hardware): Allow Next if hardware ready, or Continue Anyway if GPS/mount not ready
                    if let hw = hardwareStatus, hw.isHardwareReady {
                        if let status = checkStatus, status.isFullyReady {
                            Button(model.usesVietnamese ? "Tiếp theo" : "Next") {
                                withAnimation { step += 1 }
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.large)
                        } else {
                            // Hardware ready but GPS or mount not ready — show Continue Anyway
                            Button(model.usesVietnamese ? "Tiếp tục" : "Continue Anyway") {
                                withAnimation { step += 1 }
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.large)
                        }
                    } else {
                        Button(model.usesVietnamese ? "Tiếp theo" : "Next") {
                            withAnimation { step += 1 }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .disabled(true)
                    }
                } else if step == 2 {
                    // Step 3 (Mount): Always allow Next (hood offset set via slider)
                    Button(model.usesVietnamese ? "Tiếp theo" : "Next") {
                        withAnimation { step += 1 }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                }
            } else if step == totalSteps - 1 {
                // Final step (Mount alignment): Complete Setup button shown in mount step
            }
        }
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
        languagePreference = model.usesVietnamese ? "vi-VN" : "en-US"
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

private struct CheckRow: View {
    let icon: String
    let title: String
    let subtitle: String
    let status: Bool
    let isChecking: Bool

    var body: some View {
        HStack(spacing: 16) {
            ZStack {
                Circle()
                    .fill(status ? Color.green.opacity(0.15) : Color(.systemGray5))
                    .frame(width: 44, height: 44)
                if isChecking {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Image(systemName: icon)
                        .font(.title3)
                        .foregroundStyle(status ? .green : .secondary)
                }
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline.weight(.medium))
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            if isChecking {
                ProgressView()
                    .controlSize(.small)
            } else {
                Image(systemName: status ? "checkmark.circle.fill" : "xmark.circle.fill")
                    .font(.title2)
                    .foregroundStyle(status ? .green : .red)
            }
        }
        .padding(.vertical, 4)
    }
}

private struct HorizonAlignmentGuide: View {
    let pitchOffset: Double
    let rollOffset: Double

    var body: some View {
        GeometryReader { geo in
            let centerY = geo.size.height / 2 + CGFloat(pitchOffset) * 2
            let angle = CGFloat(rollOffset) * .pi / 180

            Path { path in
                let left = CGPoint(x: 0, y: centerY)
                let right = CGPoint(x: geo.size.width, y: centerY)
                path.move(to: left)
                path.addLine(to: right)
            }
            .stroke(style: StrokeStyle(lineWidth: 3, dash: [10, 5]))
            .foregroundStyle(.yellow)
            .rotationEffect(Angle(radians: angle), anchor: .center)
        }
    }
}

/// Side-view diagram showing camera-to-hood/bumper offset with interactive slider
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
            // Ground + Car body
            VStack(spacing: 0) {
                Spacer()
                Rectangle().fill(Color(.systemGray3)).frame(height: 2)
                    .frame(width: width)
                Rectangle().fill(Color(.systemBackground).opacity(0.8))
                    .frame(width: layout.carWidth - 40, height: layout.groundY - layout.hoodY - 20)
                    .overlay(Rectangle().fill(Color(.label)).frame(height: 2), alignment: .center)
                Spacer().frame(height: 0)
            }
            .frame(width: width, height: height)
            .overlay(
                HStack {
                    Spacer()
                    // Wheels
                    Circle().fill(Color(.label)).frame(width: 30, height: 30).offset(y: layout.groundY - height/2)
                    Spacer()
                    Circle().fill(Color(.label)).frame(width: 30, height: 30).offset(y: layout.groundY - height/2)
                    Spacer()
                }
            )
            .overlay(
                HStack {
                    Spacer()
                    // Hood
                    Rectangle().fill(Color(.systemBackground).opacity(0.8)).frame(width: 60, height: 20)
                        .overlay(Rectangle().fill(Color(.label)).frame(height: 1), alignment: .center)
                        .offset(x: layout.carLeft + 20 - width/2, y: layout.hoodY - height/2)
                    Spacer()
                }
            )
            .overlay(
                HStack {
                    Spacer()
                    // Windshield
                    Rectangle().fill(Color(.systemBackground).opacity(0.8)).frame(width: 40, height: 25)
                        .overlay(Rectangle().fill(Color(.label)).frame(height: 1), alignment: .center)
                        .offset(x: layout.cameraX - width/2, y: layout.cameraY - 12 - height/2)
                    Spacer()
                }
            )
            .overlay(
                HStack {
                    Spacer()
                    // Camera
                    Circle().fill(Color.accentColor).frame(width: 16, height: 16)
                        .overlay(Image(systemName: "camera.fill").font(.system(size: 10, weight: .bold)).foregroundStyle(.white))
                        .offset(x: layout.cameraX - width/2, y: layout.cameraY - height/2)
                    Spacer()
                }
            )
            .overlay(
                HStack {
                    Spacer()
                    // Camera label
                    Text(usesVietnamese ? "Camera" : "Camera").font(.caption2.weight(.medium)).foregroundStyle(.secondary)
                        .offset(x: layout.cameraX - width/2, y: layout.cameraY - 22 - height/2)
                    Spacer()
                }
            )
            .overlay(
                HStack {
                    Spacer()
                    // Hood reference
                    Path { p in p.move(to: CGPoint(x: layout.carLeft + 5, y: layout.hoodY)); p.addLine(to: CGPoint(x: layout.carRight - 5, y: layout.hoodY)) }
                        .stroke(style: StrokeStyle(lineWidth: 2, dash: [6, 4])).foregroundStyle(.orange)
                        .offset(x: 0, y: layout.hoodY - height/2)
                    Spacer()
                }
            )
            .overlay(
                HStack {
                    Spacer()
                    Text(usesVietnamese ? "Nắp capo / Bumper" : "Hood / Bumper").font(.caption2).foregroundStyle(.orange)
                        .offset(x: layout.cameraX - width/2, y: layout.hoodY + 18 - height/2)
                    Spacer()
                }
            )
            .overlay(
                HStack {
                    Spacer()
                    // Measurement
                    Path { p in p.move(to: CGPoint(x: layout.cameraX + 30, y: layout.cameraY)); p.addLine(to: CGPoint(x: layout.cameraX + 30, y: layout.hoodY)) }
                        .stroke(Color(.systemGray3), lineWidth: 1)
                        .offset(x: 0, y: -height/2)
                    Spacer()
                }
            )
            .overlay(
                HStack {
                    Spacer()
                    Circle().fill(Color.accentColor).frame(width: 10, height: 10)
                        .offset(x: layout.cameraX + 30 - width/2, y: layout.offsetY - height/2)
                    Spacer()
                }
            )
            .overlay(
                HStack {
                    Spacer()
                    Text(String(format: "%.1f m", hoodOffsetMeters)).font(.caption.monospacedDigit().weight(.semibold)).foregroundStyle(Color.accentColor)
                        .offset(x: layout.cameraX + 65 - width/2, y: layout.offsetY - height/2)
                    Spacer()
                }
            )
            .overlay(
                HStack {
                    Spacer()
                    Path { p in
                        p.move(to: CGPoint(x: layout.cameraX + 25, y: layout.cameraY + 5))
                        p.addLine(to: CGPoint(x: layout.cameraX + 35, y: layout.cameraY + 5))
                        p.move(to: CGPoint(x: layout.cameraX + 25, y: layout.hoodY - 5))
                        p.addLine(to: CGPoint(x: layout.cameraX + 35, y: layout.hoodY - 5))
                    }.stroke(Color.accentColor, lineWidth: 2).offset(x: 0, y: -height/2)
                    Spacer()
                }
            )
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
    let offsetY: CGFloat

    init(width: CGFloat, height: CGFloat, hoodOffsetMeters: Double) {
        self.width = width
        self.height = height
        self.hoodOffsetMeters = hoodOffsetMeters

        self.carWidth = width * 0.7
        self.carLeft = (width - carWidth) / 2
        self.carRight = carLeft + carWidth
        self.groundY = height * 0.85
        self.hoodY = groundY - 30
        self.cameraY = hoodY - 50
        self.cameraX = carLeft + carWidth * 0.5
        let offsetRatio = min(max(hoodOffsetMeters / 3.0, 0.0), 1.0)
        self.offsetY = cameraY - (cameraY - hoodY) * offsetRatio
    }
}

private struct PreDriveCompletionView: View {
    @ObservedObject var model: DriveAssistantModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(spacing: 32) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 80))
                    .foregroundStyle(.green)

                VStack(spacing: 8) {
                    Text(model.usesVietnamese ? "Hoàn tất thiết lập!" : "Setup Complete!")
                        .font(.title.bold())
                    Text(model.usesVietnamese
                         ? "Trợ lý lái xe của bạn đã sẵn sàng cho hành trình."
                         : "Your Drive Assistant is ready for the road.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }

                Button(model.usesVietnamese ? "Bắt đầu lái xe" : "Start Driving") {
                    model.start()
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .frame(width: 200)
            }
            .padding()
            .navigationTitle("Ready")
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}