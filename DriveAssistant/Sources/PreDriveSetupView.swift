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
    @State private var hoodAlignmentConfirmed = false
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
            .navigationTitle("Pre-Drive Setup")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Skip") {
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
        case 0: return "Step 1 of 3 – Language & Region"
        case 1: return "Step 2 of 3 – Hardware & AI Check"
        case 2: return "Step 3 of 3 – Windshield Mount & Hood Alignment"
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
                    Text("Choose Language & Region")
                        .font(.title2.bold())
                        .multilineTextAlignment(.center)
                    Text("This sets the ADAS voice alerts, speed limit display, and measurement units.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 16)
                }
                .padding(.top, 40)

                GroupBox {
                    VStack(spacing: 16) {
                        Picker("Language", selection: Binding(
                            get: { model.usesVietnamese ? "vi-VN" : "en-US" },
                            set: { newValue in
                                model.usesVietnamese = (newValue == "vi-VN")
                            }
                        )) {
                            Text("Tiếng Việt (Vietnamese)").tag("vi-VN")
                            Text("English").tag("en-US")
                        }
                        .pickerStyle(.menu)

                        Picker("Units", selection: $unitsPreference) {
                            Text("Metric (km/h, m)").tag("metric")
                            Text("Imperial (mph, ft)").tag("imperial")
                        }
                        .pickerStyle(.menu)
                    }
                } label: {
                    Label("Language & Units", systemImage: "globe")
                        .font(.headline)
                }
                .padding(.horizontal, 20)

                Spacer()

                Text("You can change these anytime in Settings.")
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
                    title: "Camera",
                    subtitle: "Back camera access for ADAS vision",
                    status: checkStatus?.cameraReady ?? false,
                    isChecking: checkStatus == nil
                )

                // AI Models
                CheckRow(
                    icon: "brain.head.profile",
                    title: "AI Models",
                    subtitle: "Unified YOLOv8 + UFLDv2 Core ML model",
                    status: checkStatus?.aiModelsReady ?? false,
                    isChecking: checkStatus == nil
                )

                // GPS
                CheckRow(
                    icon: "location.fill",
                    title: "GPS",
                    subtitle: "Location accuracy ≤ 30 m",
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
                        Text("All Systems Ready")
                            .font(.headline)
                        Text("Tap Next to continue to mount alignment.")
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
                        Text("Hardware Ready")
                            .font(.headline)
                        Text("Camera, AI Models, and Motion Sensors are ready. GPS or Mount Calibration not yet ready.")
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

    // MARK: - Step 2: Mount Alignment
    private var mountAlignmentStep: some View {
        ScrollView {
            VStack(spacing: 24) {
                // Horizon guide preview
                VStack(spacing: 12) {
                    Text("Align Horizon Line with Real Horizon")
                        .font(.headline)
                        .multilineTextAlignment(.center)

                    Text("Mount phone on windshield. The yellow line should match the real horizon. Adjust mount until aligned.")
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

                        // Simulated horizon line
                        HorizonAlignmentGuide(
                            pitchOffset: model.motion.calibratedPitch,
                            rollOffset: model.motion.calibratedRoll
                        )
                        .frame(height: 200)
                        .clipShape(RoundedRectangle(cornerRadius: 12))

                        // Hood reference line
                        VStack {
                            Spacer()
                            Rectangle()
                                .fill(Color.white.opacity(0.5))
                                .frame(height: 1)
                            Text("Hood Reference")
                                .font(.caption2)
                                .foregroundStyle(.white.opacity(0.7))
                                .padding(.bottom, 8)
                        }
                    }
                    .frame(height: 200)
                    .padding(.horizontal, 16)
                }

                // Calibration status
                VStack(spacing: 12) {
                    HStack {
                        Image(systemName: model.motion.isAutoCalibrating ? "arrow.clockwise" : "checkmark.circle")
                            .foregroundStyle(model.motion.isAutoCalibrated ? .green : .orange)
                            .rotationEffect(.degrees(model.motion.isAutoCalibrating ? 360 : 0))
                            .animation(model.motion.isAutoCalibrating ? .linear(duration: 1).repeatForever(autoreverses: false) : .default, value: model.motion.isAutoCalibrating)
                        Text(model.motion.isAutoCalibrated ? "Auto-Calibrated" : (model.motion.isAutoCalibrating ? "Auto-Calibrating…" : "Manual Alignment Needed"))
                            .font(.subheadline.weight(.medium))
                        Spacer()
                    }

                    if model.motion.hasSavedMountProfile {
                        Label("Saved Mount Profile Detected", systemImage: "checkmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.green)
                    }

                    if !model.motion.isAutoCalibrated && !model.motion.hasSavedMountProfile {
                        Button {
                            model.motion.startAutoCalibration()
                        } label: {
                            Label("Start Auto-Calibration", systemImage: "wand.and.stars")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                    }
                }
                .padding(.horizontal, 20)

                // Hood alignment confirmation
                VStack(spacing: 12) {
                    Toggle(isOn: $hoodAlignmentConfirmed) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Hood Alignment Confirmed")
                                .font(.subheadline.weight(.medium))
                            Text("The bottom of the camera view shows the vehicle's hood. This reference is used for distance calibration.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .toggleStyle(.switch)
                    .padding(.horizontal, 20)
                }

                // Complete Setup button (shown on final step)
                Button {
                    savePreferences()
                    showCompletion = true
                } label: {
                    Text("Complete Setup")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .padding(.horizontal, 20)
                .padding(.top, 8)
            }
            .padding(.top, 16)
        }
    }

    // MARK: - Navigation Buttons
    private var navigationButtons: some View {
        HStack(spacing: 16) {
            if step > 0 {
                Button("Back") {
                    withAnimation { step -= 1 }
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
            }

            Spacer()

            if step < totalSteps - 1 {
                if step == 0 {
                    // Step 1 (Language): Always allow Next
                    Button("Next") {
                        withAnimation { step += 1 }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                } else if step == 1 {
                    // Step 2 (Hardware): Allow Next if hardware ready, or Continue Anyway if GPS/mount not ready
                    if let hw = hardwareStatus, hw.isHardwareReady {
                        if let status = checkStatus, status.isFullyReady {
                            Button("Next") {
                                withAnimation { step += 1 }
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.large)
                        } else {
                            // Hardware ready but GPS or mount not ready — show Continue Anyway
                            Button("Continue Anyway") {
                                withAnimation { step += 1 }
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.large)
                        }
                    } else {
                        Button("Next") {
                            withAnimation { step += 1 }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .disabled(true)
                    }
                } else if step == 2 {
                    // Step 3 (Mount): Allow Next if hood alignment confirmed
                    Button("Next") {
                        withAnimation { step += 1 }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(!hoodAlignmentConfirmed)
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
        hoodAlignmentConfirmed = model.motion.hasSavedMountProfile || model.motion.isAutoCalibrated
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
                    Text("Setup Complete!")
                        .font(.title.bold())
                    Text("Your Drive Assistant is ready for the road.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }

                Button("Start Driving") {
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