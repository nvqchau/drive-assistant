import SwiftUI
import UIKit
import PhotosUI

private var appVersionInfo: (short: String, build: String) {
    let info = Bundle.main.infoDictionary
    let short = info?["CFBundleShortVersionString"] as? String ?? "1.0"
    let build = info?["CFBundleVersion"] as? String ?? "1"
    return (short, build)
}

struct SettingsView: View {
    @ObservedObject var model: DriveAssistantModel
    @State private var exportURL: URL?
    @State private var isShareSheetPresented = false
    @State private var isClearConfirmationPresented = false
    @State private var selectedVideoItem: PhotosPickerItem?
    @State private var isProcessingVideo = false
    @State private var showPreDriveSetup = false
    @State private var selectedCategory: SettingsCategory = .safetyAlerts
    @State private var dailyLogFiles: [DailyLogFileInfo] = []
    @State private var isLoadingLogs = false
    @State private var logToDelete: DailyLogFileInfo?
    @State private var showDeleteLogConfirmation = false

    enum SettingsCategory: String, CaseIterable, Identifiable {
        case safetyAlerts
        case laneMount
        case hudInterface
        case pinnedCameras
        case replayDiagnostics

        var id: String { rawValue }

        var title: String {
            switch self {
            case .safetyAlerts: return "Safety & Alerts"
            case .laneMount: return "Lane & Mount"
            case .hudInterface: return "HUD Interface"
            case .pinnedCameras: return "Pinned Cameras"
            case .replayDiagnostics: return "Replay & Diagnostics"
            }
        }

        var vietnameseTitle: String {
            switch self {
            case .safetyAlerts: return "An toàn & Cảnh báo"
            case .laneMount: return "Làn & Gắn kèm"
            case .hudInterface: return "Giao diện HUD"
            case .pinnedCameras: return "Camera đã ghim"
            case .replayDiagnostics: return "Phát lại & Chẩn đoán"
            }
        }

        var icon: String {
            switch self {
            case .safetyAlerts: return "shield.lefthalf.filled"
            case .laneMount: return "road.lanes"
            case .hudInterface: return "display"
            case .pinnedCameras: return "pin.fill"
            case .replayDiagnostics: return "play.rectangle.on.rectangle"
            }
        }

        var color: Color {
            switch self {
            case .safetyAlerts: return .red
            case .laneMount: return .blue
            case .hudInterface: return .purple
            case .pinnedCameras: return .orange
            case .replayDiagnostics: return .green
            }
        }
    }

    var body: some View {
        NavigationStack {
            GeometryReader { geometry in
                let isLandscape = geometry.size.width > geometry.size.height
                let sidebarWidth: CGFloat = isLandscape ? 235 : 0

                VStack(spacing: 0) {
                    // Portrait: Horizontal scrolling category pill bar
                    if !isLandscape {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(SettingsCategory.allCases) { category in
                                    CategoryPill(
                                        category: category,
                                        isSelected: selectedCategory == category,
                                        usesVietnamese: model.usesVietnamese
                                    ) {
                                        withAnimation(.easeInOut(duration: 0.2)) {
                                            selectedCategory = category
                                        }
                                    }
                                }
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                        }
                        .background(Color(.systemGroupedBackground))
                    }

                    // Main content area
                    HStack(spacing: 0) {
                        // Left Sidebar - Only in landscape
                        if isLandscape {
                            sidebarView
                                .frame(width: sidebarWidth)
                                .background(Color(.systemGroupedBackground))
                        }

                        // Right Detail Pane
                        detailView
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(Color(.systemGroupedBackground))
                    }
                }
            }
            .navigationTitle(model.usesVietnamese ? "Cài đặt nhanh" : "Quick Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button(model.usesVietnamese ? "Xong" : "Done") {
                        model.isSettingsPresented = false
                    }
                }
            }
        }
        .sheet(isPresented: $showPreDriveSetup) {
            PreDriveSetupView(model: model)
        }
        .onChange(of: selectedVideoItem) { newItem in
            guard let newItem else { return }
            Task {
                await MainActor.run { isProcessingVideo = true }
                defer { Task { await MainActor.run { isProcessingVideo = false; selectedVideoItem = nil } } }

                do {
                    if let transferable = try await newItem.loadTransferable(type: DashcamMovieTransferable.self) {
                        let tempURL = transferable.url

                        await MainActor.run {
                            model.isSettingsPresented = false
                        }

                        // Small delay to allow sheet dismissal animation
                        try? await Task.sleep(nanoseconds: 300_000_000)

                        await MainActor.run {
                            model.camera.startVideoReplay(url: tempURL)
                        }
                    }
                } catch {
                    print("Failed to load video: \(error)")
                }
            }
        }
        .sheet(isPresented: $isShareSheetPresented) {
            if let exportURL {
                ActivityView(activityItems: [exportURL])
            }
        }
        .alert(model.usesVietnamese ? "Xóa nhật ký?" : "Clear logs?", isPresented: $isClearConfirmationPresented) {
            Button(model.usesVietnamese ? "Xóa" : "Clear", role: .destructive) {
                Task { await model.clearDiagnostics() }
            }
            Button(model.usesVietnamese ? "Hủy" : "Cancel", role: .cancel) {}
        } message: {
            Text(model.usesVietnamese ? "Không thể khôi phục nhật ký hiện tại." : "Current logs cannot be restored.")
        }
        .alert(model.usesVietnamese ? "Xóa tệp nhật ký này?" : "Delete this log file?", isPresented: $showDeleteLogConfirmation) {
            Button(model.usesVietnamese ? "Xóa" : "Delete", role: .destructive) {
                if let log = logToDelete {
                    Task { await deleteDailyLogFile(log) }
                }
            }
            Button(model.usesVietnamese ? "Hủy" : "Cancel", role: .cancel) {}
        } message: {
            Text(model.usesVietnamese ? "Không thể khôi phục tệp này." : "This file cannot be restored.")
        }
        .task {
            await loadDailyLogFiles()
        }
    }

    // MARK: - Sidebar (Landscape only)

    private var sidebarView: some View {
        VStack(spacing: 0) {
            // Pre-Drive Quick Action Card
            Button {
                showPreDriveSetup = true
            } label: {
                VStack(spacing: 8) {
                    Image(systemName: "checklist")
                        .font(.system(size: 28, weight: .medium))
                        .foregroundStyle(.white)
                    Text(model.usesVietnamese ? "Kiểm tra & Cấu hình ban đầu" : "Pre-Drive System Check")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                        .padding(.horizontal, 8)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 20)
                .background(
                    LinearGradient(
                        colors: [Color.blue, Color.blue.opacity(0.8)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .padding(12)
            }
            .buttonStyle(.plain)

            // Category List
            ScrollView {
                VStack(spacing: 8) {
                    ForEach(SettingsCategory.allCases) { category in
                        CategoryRow(
                            category: category,
                            isSelected: selectedCategory == category,
                            usesVietnamese: model.usesVietnamese
                        ) {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                selectedCategory = category
                            }
                        }
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 8)
            }

            // Version info at bottom of sidebar (landscape)
            let version = appVersionInfo
            Text("DriveAssistant v\(version.short) (\(version.build))")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .padding(.bottom, 8)
        }
    }

    // MARK: - Detail Pane

    private var detailView: some View {
        ScrollView {
            VStack(spacing: 16) {
                switch selectedCategory {
                case .safetyAlerts:
                    safetyAlertsSection
                case .laneMount:
                    laneMountSection
                case .hudInterface:
                    hudInterfaceSection
                case .pinnedCameras:
                    pinnedCamerasSection
                case .replayDiagnostics:
                    replayDiagnosticsSection
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .safeAreaInset(edge: .bottom) {
            let version = appVersionInfo
            Text("DriveAssistant v\(version.short) (\(version.build))")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity)
                .background(Color(.systemGroupedBackground))
        }
    }

    // MARK: - Category Sections

    private var safetyAlertsSection: some View {
        VStack(spacing: 16) {
            GroupBox {
                VStack(spacing: 12) {
                    Toggle(model.usesVietnamese ? "Cảnh báo bằng giọng nói" : "Voice alerts", isOn: $model.voiceAlertsEnabled)
                    Toggle(model.usesVietnamese ? "Nhắc xe trước di chuyển" : "Stop-and-Go Alert", isOn: $model.stopAndGoAlertEnabled)
                    Toggle(model.usesVietnamese ? "Nhắc bật đèn khi trời tối" : "Headlight Reminder", isOn: $model.headlightReminderEnabled)
                    Toggle(model.usesVietnamese ? "Nhận diện biển báo tốc độ" : "Speed Sign Recognition", isOn: $model.enableSpeedSignRecognition)
                    Toggle(model.usesVietnamese ? "Cảnh báo camera phạt nguội" : "Speed Camera Alerts", isOn: $model.speedCameraAlertsEnabled)
                    Toggle(model.usesVietnamese ? "Tự động hiện tóm tắt sau khi đỗ xe" : "Auto-Show Trip Summary After Parking", isOn: $model.autoShowPostTripSummary)
                }
            } label: {
                Label(model.usesVietnamese ? "Cảnh báo chung" : "General Alerts", systemImage: "bell.fill")
                    .font(.headline)
            }

            if model.enableSpeedSignRecognition {
                GroupBox {
                    VStack(spacing: 12) {
                        HStack {
                            Text(model.usesVietnamese ? "Dung sai vượt giới hạn" : "Overspeed tolerance")
                            Spacer()
                            TactileStepper(
                                value: $model.overspeedToleranceKmh,
                                range: 0...10,
                                step: 1,
                                format: "%.0f km/h",
                                usesVietnamese: model.usesVietnamese
                            )
                        }
                        Text(model.usesVietnamese ? "Cảnh báo khi vượt quá tốc độ biển báo + dung sai" : "Alert when exceeding sign speed + tolerance")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                } label: {
                    Label(model.usesVietnamese ? "Cảnh báo tốc độ" : "Speed Alerts", systemImage: "speedometer")
                        .font(.headline)
                }
            }
        }
    }

    private var laneMountSection: some View {
        VStack(spacing: 16) {
            GroupBox {
                VStack(spacing: 16) {
                    Picker(model.usesVietnamese ? "Quy tắc khoảng cách" : "Distance rule", selection: $model.distanceRuleMode) {
                        Text(model.usesVietnamese ? "Luật VN (TT38)" : "VN Law (TT38)").tag(DistanceRuleMode.vnLaw)
                        Text(model.usesVietnamese ? "Thời gian bám (giây)" : "Time Headway (Seconds)").tag(DistanceRuleMode.timeHeadway)
                    }
                    .pickerStyle(.segmented)

                    HStack {
                        Text(model.usesVietnamese ? "Hệ số khoảng cách" : "Distance calibration factor")
                        Spacer()
                        TactileStepper(
                            value: $model.calibrationFactor,
                            range: 0.50...2.00,
                            step: 0.05,
                            format: "%.2f",
                            usesVietnamese: model.usesVietnamese
                        )
                    }

                    HStack {
                        Text(model.usesVietnamese ? "Độ dài mui xe (m)" : "Hood offset (m)")
                        Spacer()
                        TactileStepper(
                            value: $model.hoodOffsetMeters,
                            range: 0.0...3.0,
                            step: 0.1,
                            format: "%.1f m",
                            usesVietnamese: model.usesVietnamese
                        )
                    }

                    HStack {
                        Text(model.usesVietnamese ? "Độ lệch làn đường" : "Lane center offset")
                        Spacer()
                        TactileStepper(
                            value: $model.laneCenterOffsetX,
                            range: -0.25...0.25,
                            step: 0.01,
                            format: "%.2f",
                            usesVietnamese: model.usesVietnamese
                        )
                    }

                    if model.distanceRuleMode == .timeHeadway {
                        HStack {
                            Text(model.usesVietnamese ? "Thời gian an toàn" : "Safe time headway")
                            Spacer()
                            TactileStepper(
                                value: $model.timeHeadway,
                                range: 1.5...4.0,
                                step: 0.1,
                                format: "%.1f s",
                                usesVietnamese: model.usesVietnamese
                            )
                        }
                    } else {
                        Picker(model.usesVietnamese ? "Điều kiện đường" : "Road condition", selection: $model.roadCondition) {
                            Text(model.usesVietnamese ? "Tự động (Thời tiết)" : "Auto (Weather)").tag(RoadCondition.auto)
                            Text(model.usesVietnamese ? "Đường khô" : "Dry Road").tag(RoadCondition.dry)
                            Text(model.usesVietnamese ? "Mưa / Ướt" : "Rain / Wet").tag(RoadCondition.wet)
                        }
                        .pickerStyle(.segmented)
                    }
                }
            } label: {
                Label(model.usesVietnamese ? "Hiệu chỉnh" : "Calibration", systemImage: "slider.horizontal.3")
                    .font(.headline)
            }

            GroupBox {
                VStack(alignment: .leading, spacing: 12) {
                    if model.motion.hasSavedMountProfile {
                        HStack {
                            Text(model.usesVietnamese ? "Góc tham chiếu đã lưu" : "Saved reference angle")
                            Spacer()
                            Text(String(format: "Pitch: %.1f°  Roll: %.1f°", model.motion.calibratedPitch, model.motion.calibratedRoll))
                                .font(.caption.monospacedDigit())
                                .foregroundColor(.secondary)
                        }
                        HStack {
                            Text(model.usesVietnamese ? "Độ lệch hiện tại" : "Current delta")
                            Spacer()
                            Text(String(format: "ΔPitch: %.1f°  ΔRoll: %.1f°", model.motion.deltaPitch, model.motion.deltaRoll))
                                .font(.caption.monospacedDigit())
                                .foregroundColor(model.motion.isMountAligned ? .green : .orange)
                        }
                        Text(model.motion.isMountAligned ? (model.usesVietnamese ? "✓ Đã căn chỉnh" : "✓ Mount aligned") : (model.usesVietnamese ? "⚠ Cần căn chỉnh lại" : "⚠ Realignment needed"))
                            .font(.caption)
                            .foregroundColor(model.motion.isMountAligned ? .green : .orange)
                    } else {
                        Text(model.usesVietnamese ? "Chưa lưu góc gắn. Đặt iPhone vào giá, chọn \"Lưu góc gắn hiện tại\"." : "No mount angle saved. Place iPhone in mount, tap \"Save Current Mount Angle\".")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }

                    Button {
                        model.motion.saveCurrentMountAngle()
                    } label: {
                        HStack {
                            Image(systemName: "checkmark.circle.fill")
                            Text(model.motion.hasSavedMountProfile ? (model.usesVietnamese ? "Cập nhật góc gắn" : "Update Mount Angle") : (model.usesVietnamese ? "Lưu góc gắn hiện tại" : "Save Current Mount Angle"))
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!model.motion.isActive)

                    if model.motion.hasSavedMountProfile {
                        Button(role: .destructive) {
                            model.motion.resetMountProfile()
                        } label: {
                            HStack {
                                Image(systemName: "arrow.counterclockwise")
                                Text(model.usesVietnamese ? "Xóa góc tham chiếu" : "Reset Mount Profile")
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                    }
                }
            } label: {
                Label(model.usesVietnamese ? "Cài đặt góc gắn" : "Mount Calibration", systemImage: "iphone.gen3.radiowaves.left.and.right")
                    .font(.headline)
            }

            GroupBox {
                VStack(spacing: 12) {
                    Toggle(model.usesVietnamese ? "Bật LDWS" : "Enable LDWS", isOn: $model.enableLaneDetection)

                    if model.enableLaneDetection {
                        HStack {
                            Text(model.usesVietnamese ? "Ngưỡng tốc độ kích hoạt" : "LDWS activation threshold")
                            Spacer()
                            TactileStepper(
                                value: $model.ldwsMinSpeedKmh,
                                range: 40...70,
                                step: 5,
                                format: "%.0f km/h",
                                usesVietnamese: model.usesVietnamese
                            )
                        }
                        Text(model.usesVietnamese ? "Chỉ cảnh báo khi tốc độ ≥ ngưỡng" : "Only alert when speed ≥ threshold")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            } label: {
                Label(model.usesVietnamese ? "Phát hiện làn đường" : "Lane Detection", systemImage: "road.lanes")
                    .font(.headline)
            }
        }
    }

    private var hudInterfaceSection: some View {
        VStack(spacing: 16) {
            GroupBox {
                VStack(spacing: 16) {
                    Picker(model.usesVietnamese ? "Ngôn ngữ" : "Language", selection: $model.usesVietnamese) {
                        Text("Tiếng Việt").tag(true)
                        Text("English").tag(false)
                    }
                    .pickerStyle(.segmented)

                    Picker(model.usesVietnamese ? "Giao diện" : "Display Theme", selection: $model.displayThemeMode) {
                        Text(model.usesVietnamese ? "Tự động" : "Auto").tag(DisplayThemeMode.auto)
                        Text(model.usesVietnamese ? "Ngày" : "Day").tag(DisplayThemeMode.day)
                        Text(model.usesVietnamese ? "Đêm" : "Night").tag(DisplayThemeMode.night)
                    }
                    .pickerStyle(.segmented)

                    Toggle(model.usesVietnamese ? "Phản chiếu kính lái (HUD Mirror)" : "Windshield Mirror Mode", isOn: $model.hudMirrorMode)
                    Toggle(model.usesVietnamese ? "HUD đen tiết kiệm" : "Eco Black HUD", isOn: $model.ecoBlackHUD)
                    Toggle(model.usesVietnamese ? "Hiển thị đường chân trời" : "Show Horizon Guide", isOn: $model.showHorizonGuide)
                    Toggle(model.usesVietnamese ? "Hiển thị xe ngoài làn" : "Show Out-of-Lane Vehicles", isOn: $model.showOutOfROIVehicles)
                }
            } label: {
                Label(model.usesVietnamese ? "Giao diện" : "Interface", systemImage: "paintbrush.fill")
                    .font(.headline)
            }
        }
    }

    private var pinnedCamerasSection: some View {
        VStack(spacing: 16) {
            GroupBox {
                VStack(spacing: 12) {
                    if model.pinnedSpeedCameraIds.isEmpty {
                        Text(model.usesVietnamese ? "Chưa có camera nào được ghim. Ghi nhớ camera bằng cách nhấn giữ biểu tượng camera trên HUD." : "No pinned cameras. Long-press HUD camera pill to pin.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        ForEach(Array(model.pinnedSpeedCameraIds).sorted(), id: \.self) { cameraId in
                            HStack {
                                Image(systemName: "pin.fill")
                                    .foregroundColor(.orange)
                                Text(cameraId)
                                    .font(.system(.caption, design: .monospaced))
                                Spacer()
                            }
                        }
                        .onDelete { indexSet in
                            let ids = Array(model.pinnedSpeedCameraIds).sorted()
                            for index in indexSet {
                                model.unpinSpeedCamera(id: ids[index])
                            }
                        }
                    }

                    // Pin camera at current GPS location
                    Button {
                        if let location = model.location.lastValidLocation {
                            let speedLimit = model.detectedSpeedLimit ?? 60
                            let name = model.usesVietnamese ? "Camera người dùng \(Int(location.coordinate.latitude * 10000))" : "User Camera \(Int(location.coordinate.latitude * 10000))"
                            model.speedCameraStore.addUserPinnedCamera(at: location, speedLimit: speedLimit, name: name)
                        }
                    } label: {
                        Label(model.usesVietnamese ? "Ghim chốt camera tại vị trí này" : "Pin Camera at Current Location", systemImage: "pin.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .disabled(model.location.lastValidLocation == nil)
                }
            } label: {
                Label(model.usesVietnamese ? "Camera đã ghim" : "Pinned Cameras", systemImage: "pin.fill")
                    .font(.headline)
            }
        }
    }

    @State private var showTripSummary = false
    @State private var tripSummaryReport: TripSummaryReport?

    private var replayDiagnosticsSection: some View {
        VStack(spacing: 16) {
            // Prominent Dashcam Video Replay Action Card
            PhotosPicker(selection: $selectedVideoItem, matching: .videos, photoLibrary: .shared()) {
                HStack(spacing: 16) {
                    ZStack {
                        Circle()
                            .fill(Color.blue.gradient)
                            .frame(width: 56, height: 56)
                        Image(systemName: "play.rectangle.on.rectangle.fill")
                            .font(.system(size: 24, weight: .medium))
                            .foregroundStyle(.white)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text(model.usesVietnamese ? "Phát lại video Dashcam" : "Replay Dashcam Video")
                            .font(.headline)
                            .foregroundStyle(.primary)
                        Text(model.usesVietnamese ? "Chọn video từ Thư viện ảnh để phát lại và phân tích" : "Select video from Photos to replay and analyze")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .padding(16)
                .background(Color(.secondarySystemGroupedBackground))
                .clipShape(RoundedRectangle(cornerRadius: 12))
            }
            .disabled(isProcessingVideo)

            if isProcessingVideo {
                HStack {
                    ProgressView().scaleEffect(0.8)
                    Text(model.usesVietnamese ? "Đang chuẩn bị video..." : "Preparing video...")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
            }

            GroupBox {
                VStack(spacing: 12) {
                    Toggle(model.usesVietnamese ? "Tự động chụp ảnh khi nghi ngờ lỗi" : "Auto-Capture Debug Snapshots", isOn: $model.autoDebugScreenshotEnabled)
                    Text(model.usesVietnamese ? "Chụp ảnh tự động khi phát hiện xe ngược chiều hoặc tốc độ đóng cửa bất thường (có thời gian chờ 5s)." : "Auto-capture when oncoming vehicle or abnormal closing speed detected (5s cooldown).")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    Button {
                        Task {
                            exportURL = await model.exportDiagnostics()
                            isShareSheetPresented = true
                        }
                    } label: {
                        Label(model.usesVietnamese ? "Xuất nhật ký kiểm tra" : "Export diagnostics", systemImage: "square.and.arrow.up")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)

                    Text(model.usesVietnamese ? "Xuất sau khi đỗ xe. Tệp gồm dữ liệu phiên chạy và trạng thái camera." : "Export after parking. File contains drive-session and camera-state data.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    Button(role: .destructive) {
                        isClearConfirmationPresented = true
                    } label: {
                        Label(model.usesVietnamese ? "Xóa tất cả nhật ký" : "Clear all logs", systemImage: "trash")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                }
            } label: {
                Label(model.usesVietnamese ? "Chẩn đoán nhanh" : "Quick Diagnostics", systemImage: "stethoscope")
                    .font(.headline)
            }

            // Trip Summary - Current Session
            GroupBox {
                VStack(spacing: 12) {
                    HStack {
                        Text(model.usesVietnamese ? "Tóm tắt hành trình hiện tại" : "Current Trip Summary")
                            .font(.headline)
                        Spacer()
                    }

                    if let report = model.tripSummary.currentTrip {
                        VStack(spacing: 8) {
                            HStack {
                                Text(model.usesVietnamese ? "Quãng đường: \(String(format: "%.1f km", report.totalDistanceMeters / 1000))" : "Distance: \(String(format: "%.1f km", report.totalDistanceMeters / 1000))")
                                Spacer()
                                Text(model.usesVietnamese ? "Tốc độ tối đa: \(Int(report.maxSpeedKMPH)) km/h" : "Max Speed: \(Int(report.maxSpeedKMPH)) km/h")
                            }
                            .font(.subheadline)
                            .foregroundStyle(.secondary)

                            HStack {
                                Text(model.usesVietnamese ? "AI Health: \(Int(report.aiHealthBadge.overallScore))%" : "AI Health: \(Int(report.aiHealthBadge.overallScore))%")
                                Spacer()
                                Text(model.usesVietnamese ? "Sự kiện: \(report.eventPins.count)" : "Events: \(report.eventPins.count)")
                            }
                            .font(.subheadline)
                            .foregroundStyle(.secondary)

                            Button {
                                tripSummaryReport = report
                                showTripSummary = true
                            } label: {
                                Label(model.usesVietnamese ? "Xem tóm tắt hành trình" : "View Trip Summary", systemImage: "doc.text.magnifyingglass")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.borderedProminent)
                        }
                    } else {
                        Text(model.usesVietnamese ? "Chưa có dữ liệu hành trình. Bắt đầu lái xe để ghi nhận." : "No trip data yet. Start driving to record.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 8)

                            if model.tripSummary.isTripActive {
                                Text(model.usesVietnamese ? "Đang ghi nhận hành trình..." : "Recording trip...")
                                    .font(.caption)
                                    .foregroundColor(.blue)
                            }
                        Button {
                            tripSummaryReport = model.tripSummary.currentTrip
                            showTripSummary = true
                        } label: {
                            Label(model.usesVietnamese ? "Xem tóm tắt (chưa hoàn tất)" : "View Summary (incomplete)", systemImage: "doc.text.magnifyingglass")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .disabled(true)
                    }
                }
            } label: {
                Label(model.usesVietnamese ? "Tóm tắt hành trình" : "Trip Summary", systemImage: "chart.line.uptrend.xyaxis")
                    .font(.headline)
            }

            // Daily Log Files Browser
            GroupBox {
                VStack(spacing: 12) {
                    HStack {
                        Text(model.usesVietnamese ? "Tệp nhật ký hàng ngày" : "Daily Log Files")
                            .font(.headline)
                        Spacer()
                        if isLoadingLogs {
                            ProgressView().controlSize(.small)
                        } else {
                            Button {
                                Task { await loadDailyLogFiles() }
                            } label: {
                                Image(systemName: "arrow.clockwise")
                                    .font(.caption.weight(.semibold))
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }

                    if dailyLogFiles.isEmpty {
                        Text(model.usesVietnamese ? "Chưa có tệp nhật ký hàng ngày nào." : "No daily log files yet.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 8)
                    } else {
                        ForEach(dailyLogFiles) { log in
                            DailyLogFileRow(
                                log: log,
                                usesVietnamese: model.usesVietnamese,
                                onExport: { await exportDailyLog(log) },
                                onDelete: { logToDelete = log; showDeleteLogConfirmation = true },
                                onViewSummary: { await loadTripSummaryFromLog(log) }
                            )
                        }
                    }
                }
            } label: {
                Label(model.usesVietnamese ? "Nhật ký hàng ngày" : "Daily Logs", systemImage: "doc.text.fill")
                    .font(.headline)
            }
        }
        .sheet(isPresented: $showTripSummary) {
            if let report = tripSummaryReport {
                TripSummaryView(report: report, usesVietnamese: model.usesVietnamese)
            }
        }
    }

    // MARK: - Helpers

    private func loadDailyLogFiles() async {
        isLoadingLogs = true
        defer { isLoadingLogs = false }
        dailyLogFiles = await model.diagnostics.listDailyLogFiles()
    }

    private func exportDailyLog(_ log: DailyLogFileInfo) async {
        let url = await model.diagnostics.exportDailyLogURL(for: log.url)
        exportURL = url
        isShareSheetPresented = true
    }

    private func deleteDailyLogFile(_ log: DailyLogFileInfo) async {
        do {
            try FileManager.default.removeItem(at: log.url)
            await loadDailyLogFiles()
        } catch {
            print("Failed to delete daily log file: \(error)")
        }
    }

    private func loadTripSummaryFromLog(_ log: DailyLogFileInfo) async {
        do {
            let report = try await TripSummaryStore.buildReport(from: log.url)
            tripSummaryReport = report
            showTripSummary = true
        } catch {
            print("Failed to load trip summary from log: \(error)")
        }
    }
}

// MARK: - Supporting Views

private struct CategoryPill: View {
    let category: SettingsView.SettingsCategory
    let isSelected: Bool
    let usesVietnamese: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: category.icon)
                    .font(.system(size: 13, weight: .medium))
                Text(usesVietnamese ? category.vietnameseTitle : category.title)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
            }
            .foregroundStyle(isSelected ? .white : .primary)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(
                Capsule()
                    .fill(isSelected ? category.color : Color(.secondarySystemGroupedBackground))
            )
            .overlay(
                Capsule()
                    .stroke(isSelected ? Color.clear : category.color.opacity(0.3), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }
}

private struct CategoryRow: View {
    let category: SettingsView.SettingsCategory
    let isSelected: Bool
    let usesVietnamese: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                ZStack {
                    Circle()
                        .fill(category.color.opacity(isSelected ? 1.0 : 0.15))
                        .frame(width: 36, height: 36)
                    Image(systemName: category.icon)
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(isSelected ? .white : category.color)
                }

                Text(usesVietnamese ? category.vietnameseTitle : category.title)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Spacer()

                if isSelected {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.vertical, 10)
            .padding(.horizontal, 12)
            .background(
                RoundedRectangle(cornerRadius: 10)
                    .fill(isSelected ? category.color.opacity(0.12) : Color(.secondarySystemGroupedBackground))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .stroke(isSelected ? category.color : Color.clear, lineWidth: 2)
            )
        }
        .buttonStyle(.plain)
    }
}

private struct TactileStepper: View {
    @Binding var value: Double
    let range: ClosedRange<Double>
    let step: Double
    let format: String
    let usesVietnamese: Bool

    var body: some View {
        HStack(spacing: 8) {
            Button {
                withAnimation(.easeInOut(duration: 0.1)) {
                    value = max(range.lowerBound, value - step)
                }
            } label: {
                Image(systemName: "minus")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 36, height: 36)
                    .background(Color(.secondarySystemGroupedBackground))
                    .clipShape(RoundedRectangle(cornerRadius: 10))
            }
            .buttonStyle(.plain)
            .disabled(value <= range.lowerBound)

            Text(String(format: format, value))
                .font(.system(.body, design: .monospaced))
                .fontWeight(.bold)
                .foregroundStyle(.primary)
                .frame(minWidth: 70, alignment: .center)

            Button {
                withAnimation(.easeInOut(duration: 0.1)) {
                    value = min(range.upperBound, value + step)
                }
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 36, height: 36)
                    .background(Color(.secondarySystemGroupedBackground))
                    .clipShape(RoundedRectangle(cornerRadius: 10))
            }
            .buttonStyle(.plain)
            .disabled(value >= range.upperBound)
        }
    }
}

private struct DailyLogFileRow: View {
    let log: DailyLogFileInfo
    let usesVietnamese: Bool
    let onExport: () async -> Void
    let onDelete: () -> Void
    let onViewSummary: () async -> Void

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(log.dateString)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                HStack(spacing: 12) {
                    Text("\(log.eventCount) \(usesVietnamese ? "sự kiện" : "events")")
                    Text(ByteCountFormatter.string(fromByteCount: log.fileSizeBytes, countStyle: .file))
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            Spacer()

            Button {
                Task { await onViewSummary() }
            } label: {
                Image(systemName: "doc.text.magnifyingglass")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(.purple)
                    .frame(width: 36, height: 36)
                    .background(Color.purple.opacity(0.1))
                    .clipShape(RoundedRectangle(cornerRadius: 10))
            }
            .buttonStyle(.plain)

            Button {
                Task { await onExport() }
            } label: {
                Image(systemName: "square.and.arrow.up")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(.blue)
                    .frame(width: 36, height: 36)
                    .background(Color.blue.opacity(0.1))
                    .clipShape(RoundedRectangle(cornerRadius: 10))
            }
            .buttonStyle(.plain)

            Button(role: .destructive) {
                onDelete()
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(.red)
                    .frame(width: 36, height: 36)
                    .background(Color.red.opacity(0.1))
                    .clipShape(RoundedRectangle(cornerRadius: 10))
            }
            .buttonStyle(.plain)
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 12)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) {
                onDelete()
            } label: {
                Label(usesVietnamese ? "Xóa" : "Delete", systemImage: "trash")
            }
        }
    }
}

private struct ActivityView: UIViewControllerRepresentable {
    let activityItems: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: activityItems, applicationActivities: nil)
    }

    func updateUIViewController(_ viewController: UIActivityViewController, context: Context) {}
}

/// Lightweight Transferable that uses FileRepresentation for zero-RAM video loading
/// Copies directly from source file to temp directory without buffering in memory
private struct DashcamMovieTransferable: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { (self: DashcamMovieTransferable) async throws -> SentTransferredFile in
            SentTransferredFile(self.url)
        } importing: { (received: ReceivedTransferredFile) async throws -> DashcamMovieTransferable in
            let ext = received.file.pathExtension.isEmpty ? "mp4" : received.file.pathExtension
            let destURL = FileManager.default.temporaryDirectory.appendingPathComponent("replay_\(UUID().uuidString).\(ext)")
            try FileManager.default.copyItem(at: received.file, to: destURL)
            return DashcamMovieTransferable(url: destURL)
        }
    }
}