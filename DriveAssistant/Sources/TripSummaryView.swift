import SwiftUI
import MapKit
import Charts

struct TripSummaryView: View {
    let report: TripSummaryReport
    @Environment(\.dismiss) private var dismiss
    @State private var mapRegion: MKCoordinateRegion
    @State private var selectedPin: TripEventPin?
    @State private var showEventDetail = false
    @State private var speedChartDomain: ClosedRange<Date>

    init(report: TripSummaryReport) {
        self.report = report
        let coords = report.clRouteBreadcrumbs
        if let first = coords.first, let last = coords.last {
            let center = CLLocationCoordinate2D(
                latitude: (first.latitude + last.latitude) / 2,
                longitude: (first.longitude + last.longitude) / 2
            )
            let span = MKCoordinateSpan(
                latitudeDelta: max(abs(first.latitude - last.latitude) * 1.5, 0.01),
                longitudeDelta: max(abs(first.longitude - last.longitude) * 1.5, 0.01)
            )
            _mapRegion = State(initialValue: MKCoordinateRegion(center: center, span: span))
        } else {
            _mapRegion = State(initialValue: MKCoordinateRegion(
                center: CLLocationCoordinate2D(latitude: 0, longitude: 0),
                span: MKCoordinateSpan(latitudeDelta: 0.01, longitudeDelta: 0.01)
            ))
        }
        _speedChartDomain = State(initialValue: report.startTime...report.endTime)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    headerSection
                    aiHealthBadgeSection
                    statsGridSection
                    mapSection
                    speedTimelineSection
                    eventListSection
                }
                .padding()
            }
            .navigationTitle("Tóm tắt hành trình")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Đóng") { dismiss() }
                }
            }
            .sheet(item: $selectedPin) { pin in
                EventDetailView(pin: pin, report: report)
            }
        }
    }

    private var headerSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(report.startTime, style: .date)
                        .font(.headline)
                    Text("\(report.startTime.formatted(date: .omitted, time: .shortened)) – \(report.endTime.formatted(date: .omitted, time: .shortened))")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 4) {
                    Text(String(format: "%.1f km", report.totalDistanceMeters / 1000))
                        .font(.title2.bold())
                    Text("Tổng quãng đường")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Divider()
        }
    }

    private var aiHealthBadgeSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("AI Health Score")
                .font(.headline)
            HStack(spacing: 16) {
                AIBadgeView(
                    title: "Lane Lock",
                    value: report.aiHealthBadge.laneLockPercent,
                    color: .blue
                )
                AIBadgeView(
                    title: "Tracker Stability",
                    value: report.aiHealthBadge.trackerStabilityScore,
                    color: .green
                )
                AIBadgeView(
                    title: "TSR Accuracy",
                    value: report.aiHealthBadge.tsrAccuracyPercent,
                    color: .orange
                )
                AIBadgeView(
                    title: "Overall",
                    value: report.aiHealthBadge.overallScore,
                    color: overallColor(report.aiHealthBadge.overallScore),
                    isOverall: true
                )
            }
        }
        .padding()
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
    }

    private func overallColor(_ score: Double) -> Color {
        switch score {
        case 80...: return .green
        case 60..<80: return .yellow
        case 40..<60: return .orange
        default: return .red
        }
    }

    private var statsGridSection: some View {
        LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 12) {
            StatCard(title: "Tốc độ tối đa", value: String(format: "%.0f km/h", report.maxSpeedKMPH), icon: "speedometer", color: .red)
            StatCard(title: "Vượt tốc độ", value: "\(report.overspeedEventCount)", icon: "exclamationmark.triangle.fill", color: .orange)
            StatCard(title: "FCW Critical", value: "\(report.criticalFCWCount)", icon: "car.2.fill", color: .red)
            StatCard(title: "FCW Warning", value: "\(report.fcwWarningCount)", icon: "car.fill", color: .yellow)
            StatCard(title: "LDWS Rời làn", value: "\(report.ldwsDepartureCount)", icon: "road.lanes", color: .blue)
            StatCard(title: "Đổi target", value: "\(report.targetSwitchCount)", icon: "arrow.triangle.swap", color: .purple)
            StatCard(title: "Đối đầu ngầm", value: "\(report.oncomingSuspectCount)", icon: "car.2.fill", color: .pink)
            StatCard(title: "TSR Đúng/Sai", value: "\(report.tsrConfirmedCount)/\(report.tsrMissedCount)", icon: "signpost.right.fill", color: .green)
        }
    }

    private var mapSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Lộ trình & Sự kiện")
                .font(.headline)
            Map(coordinateRegion: $mapRegion, annotationItems: routeAnnotations) { annotation in
                MapAnnotation(coordinate: annotation.coordinate) {
                    RoutePointAnnotationView(index: annotation.index, total: routeAnnotations.count)
                }
            }
            .frame(height: 300)
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .stroke(Color.secondary.opacity(0.3), lineWidth: 1)
            )
            .overlay(alignment: .topTrailing) {
                MapLayerToggleView(eventPins: report.eventPins, selectedPin: $selectedPin)
                    .padding(8)
            }
        }
    }

    private var routeAnnotations: [RoutePointAnnotation] {
        report.clRouteBreadcrumbs.enumerated().map { index, coord in
            RoutePointAnnotation(coordinate: coord, index: index, total: report.clRouteBreadcrumbs.count)
        }
    }

    private var speedTimelineSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Tốc độ vs Giới hạn")
                .font(.headline)
            Chart {
                ForEach(speedDataPoints) { point in
                    LineMark(
                        x: .value("Thời gian", point.timestamp),
                        y: .value("Tốc độ", point.speedKMPH)
                    )
                    .foregroundStyle(Color.blue)
                    .interpolationMethod(.catmullRom)

                    if let limit = point.limitKMPH {
                        LineMark(
                            x: .value("Thời gian", point.timestamp),
                            y: .value("Giới hạn", limit)
                        )
                        .foregroundStyle(Color.red.opacity(0.7))
                        .lineStyle(StrokeStyle(lineWidth: 1, dash: [5, 5]))
                        .interpolationMethod(.catmullRom)
                    }

                    if point.isOverspeed {
                        PointMark(
                            x: .value("Thời gian", point.timestamp),
                            y: .value("Tốc độ", point.speedKMPH)
                        )
                        .foregroundStyle(Color.red)
                        .symbolSize(40)
                        .symbol(.circle)
                    }
                }
            }
            .frame(height: 200)
            .chartXScale(domain: speedChartDomain)
            .chartXAxis {
                AxisMarks(values: .stride(by: .minute, count: max(1, Int(report.endTime.timeIntervalSince(report.startTime) / 60 / 6)))) { value in
                    AxisGridLine()
                    AxisValueLabel(format: .dateTime.hour().minute(), centered: true)
                }
            }
            .chartYAxis {
                AxisMarks { value in
                    AxisGridLine()
                    AxisValueLabel()
                }
            }
            .chartOverlay { proxy in
                GeometryReader { geometry in
                    Rectangle()
                        .fill(Color.clear)
                        .contentShape(Rectangle())
                        .gesture(
                            DragGesture(minimumDistance: 0)
                                .onChanged { value in
                                    let xPosition = value.location.x - geometry[proxy.plotAreaFrame].origin.x
                                    if let date: Date = proxy.value(atX: xPosition) {
                                        speedChartDomain = date...date.addingTimeInterval(60)
                                    }
                                }
                                .onEnded { _ in
                                    speedChartDomain = report.startTime...report.endTime
                                }
                        )
                }
            }
        }
        .padding()
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
    }

    private var speedDataPoints: [SpeedDataPoint] {
        var points: [SpeedDataPoint] = []
        let eventDict = Dictionary(grouping: report.eventPins) { pin in
            Int(pin.timestamp.timeIntervalSince(report.startTime))
        }

        for (index, coord) in report.clRouteBreadcrumbs.enumerated() {
            let timestamp = report.startTime.addingTimeInterval(Double(index) * 5.0)
            let events = eventDict[Int(timestamp.timeIntervalSince(report.startTime))] ?? []
            let speed = events.first?.speedKMPH ?? 0
            let limit = events.first?.limitKMPH
            let isOverspeed = events.contains { $0.kind == .overspeed }
            points.append(SpeedDataPoint(
                timestamp: timestamp,
                speedKMPH: speed,
                limitKMPH: limit,
                isOverspeed: isOverspeed
            ))
        }

        for pin in report.eventPins where pin.kind == .overspeed || pin.kind == .tsrChange {
            let timestamp = pin.timestamp
            if !points.contains(where: { abs($0.timestamp.timeIntervalSince(timestamp)) < 2.5 }) {
                points.append(SpeedDataPoint(
                    timestamp: timestamp,
                    speedKMPH: pin.speedKMPH,
                    limitKMPH: pin.limitKMPH,
                    isOverspeed: pin.kind == .overspeed
                ))
            }
        }

        return points.sorted { $0.timestamp < $1.timestamp }
    }

    private var eventListSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Sự kiện (\(report.eventPins.count))")
                .font(.headline)
            if report.eventPins.isEmpty {
                Text("Không có sự kiện ghi nhận")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding()
            } else {
                ForEach(report.eventPins.sorted { $0.timestamp < $1.timestamp }) { pin in
                    EventRowView(pin: pin) {
                        selectedPin = pin
                    }
                }
            }
        }
        .padding()
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
    }
}

struct RoutePointAnnotation: Identifiable {
    let id = UUID()
    let coordinate: CLLocationCoordinate2D
    let index: Int
    let total: Int
}

struct RoutePointAnnotationView: View {
    let index: Int
    let total: Int

    var body: some View {
        Circle()
            .fill(index == 0 ? Color.green : (index == total - 1 ? Color.red : Color.blue))
            .frame(width: 10, height: 10)
            .overlay(
                Circle().stroke(Color.white, lineWidth: 2)
            )
            .shadow(radius: 2)
    }
}

struct MapLayerToggleView: View {
    let eventPins: [TripEventPin]
    @Binding var selectedPin: TripEventPin?
    @State private var showPins = true

    var body: some View {
        VStack(spacing: 8) {
            Toggle("Hiện sự kiện", isOn: $showPins)
                .toggleStyle(.switch)
                .labelsHidden()
                .frame(width: 50)

            if showPins {
                ForEach(eventPins) { pin in
                    MapEventPinView(pin: pin) {
                        selectedPin = pin
                    }
                }
            }
        }
        .padding(8)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
    }
}

struct MapEventPinView: View {
    let pin: TripEventPin
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: pin.kind.iconName)
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 28, height: 28)
                .background(pin.kind.color, in: Circle())
                .shadow(radius: 2)
        }
        .buttonStyle(.plain)
    }
}

struct SpeedDataPoint: Identifiable {
    let id = UUID()
    let timestamp: Date
    let speedKMPH: Double
    let limitKMPH: Double?
    let isOverspeed: Bool
}

struct StatCard: View {
    let title: String
    let value: String
    let icon: String
    let color: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: icon)
                    .foregroundStyle(color)
                Spacer()
            }
            Text(value)
                .font(.title2.bold())
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
    }
}

struct AIBadgeView: View {
    let title: String
    let value: Double
    let color: Color
    var isOverall = false

    var body: some View {
        VStack(spacing: 4) {
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
            ZStack {
                Circle()
                    .stroke(color.opacity(0.2), lineWidth: isOverall ? 6 : 4)
                Circle()
                    .trim(from: 0, to: value / 100)
                    .stroke(color, style: StrokeStyle(lineWidth: isOverall ? 6 : 4, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                Text(String(format: "%.0f%%", value))
                    .font(isOverall ? .headline.bold() : .caption.bold())
                    .foregroundStyle(color)
            }
            .frame(width: isOverall ? 60 : 48, height: isOverall ? 60 : 48)
        }
        .frame(maxWidth: .infinity)
    }
}

struct EventRowView: View {
    let pin: TripEventPin
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: pin.kind.iconName)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 36, height: 36)
                    .background(pin.kind.color, in: Circle())

                VStack(alignment: .leading, spacing: 2) {
                    Text(pin.kind.displayName)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                    Text(pin.timestamp.formatted(date: .omitted, time: .standard))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                VStack(alignment: .trailing, spacing: 2) {
                    Text(String(format: "%.0f km/h", pin.speedKMPH))
                        .font(.subheadline.weight(.medium))
                    if let limit = pin.limitKMPH {
                        Text("Giới hạn: \(Int(limit)) km/h")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            .padding(.vertical, 4)
        }
        .buttonStyle(.plain)
    }
}

struct EventDetailView: View {
    let pin: TripEventPin
    let report: TripSummaryReport
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Image(systemName: pin.kind.iconName)
                                .font(.title)
                                .foregroundStyle(pin.kind.color)
                            Text(pin.kind.displayName)
                                .font(.title2.bold())
                        }
                        Text(pin.timestamp.formatted(date: .complete, time: .standard))
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    Divider()

                    DetailRow(label: "Tốc độ", value: String(format: "%.0f km/h", pin.speedKMPH))
                    if let limit = pin.limitKMPH {
                        DetailRow(label: "Giới hạn tốc độ", value: "\(Int(limit)) km/h")
                    }
                    DetailRow(label: "Vị trí", value: String(format: "%.6f, %.6f", pin.coordinate.latitude, pin.coordinate.longitude))

                    Divider()

                    Text("Mô tả sự kiện")
                        .font(.headline)
                    Text(pin.kind.description)
                        .foregroundStyle(.secondary)

                    if !pin.metadata.isEmpty {
                        Divider()
                        Text("Chi tiết bổ sung")
                            .font(.headline)
                        ForEach(Array(pin.metadata.keys.sorted()), id: \.self) { key in
                            DetailRow(label: key, value: pin.metadata[key] ?? "")
                        }
                    }
                }
                .padding()
            }
            .navigationTitle("Chi tiết sự kiện")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Đóng") { dismiss() }
                }
            }
        }
    }
}

struct DetailRow: View {
    let label: String
    let value: String

    var body: some View {
        HStack {
            Text(label)
                .foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .fontWeight(.medium)
        }
    }
}

extension TripEventPin.EventKind {
    var displayName: String {
        switch self {
        case .fcwCritical: return "FCW Critical"
        case .fcwWarning: return "FCW Warning"
        case .ldwsDeparture: return "LDWS Rời làn"
        case .overspeed: return "Vượt tốc độ"
        case .tsrChange: return "TSR Thay đổi"
        case .cutIn: return "Xe cắt làn"
        case .oncomingSuspect: return "Đối đầu ngầm"
        case .laneLockLost: return "Mất lane lock"
        case .trackerSwitch: return "Đổi target"
        }
    }

    var iconName: String {
        switch self {
        case .fcwCritical: return "exclamationmark.octagon.fill"
        case .fcwWarning: return "exclamationmark.triangle.fill"
        case .ldwsDeparture: return "road.lanes"
        case .overspeed: return "speedometer"
        case .tsrChange: return "signpost.right.fill"
        case .cutIn: return "car.2.fill"
        case .oncomingSuspect: return "car.2.fill"
        case .laneLockLost: return "lock.open.fill"
        case .trackerSwitch: return "arrow.triangle.swap"
        }
    }

    var color: Color {
        switch self {
        case .fcwCritical: return .red
        case .fcwWarning: return .orange
        case .ldwsDeparture: return .blue
        case .overspeed: return .red
        case .tsrChange: return .green
        case .cutIn: return .purple
        case .oncomingSuspect: return .pink
        case .laneLockLost: return .gray
        case .trackerSwitch: return .purple
        }
    }

    var description: String {
        switch self {
        case .fcwCritical: return "Hệ thống phát hiện nguy cơ va chạm nghiêm trọng, yêu cầu phanh ngay lập tức."
        case .fcwWarning: return "Hệ thống cảnh báo khoảng cách an toàn với xe phía trước đang giảm."
        case .ldwsDeparture: return "Xe đang lệch khỏi làn đường mà không bật xi-nhan."
        case .overspeed: return "Tốc độ xe vượt quá giới hạn cho phép của đoạn đường."
        case .tsrChange: return "Hệ thống nhận diện biển báo giao thông mới."
        case .cutIn: return "Phát hiện xe khác cắt ngang làn đường gần ego vehicle."
        case .oncomingSuspect: return "Phát hiện xe đối diện có xu hướng xâm phạm làn đường."
        case .laneLockLost: return "Hệ thống phát hiện làn đường tạm thời mất tín hiệu."
        case .trackerSwitch: return "Hệ thống chuyển đổi theo dõi target chính sang xe khác."
        }
    }
}