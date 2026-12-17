import SwiftUI
import MapKit
import Charts

struct TripSummaryView: View {
    let report: TripSummaryReport
    let usesVietnamese: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var selectedPin: TripEventPin?
    @State private var showEventDetail = false
    @State private var speedChartDomain: ClosedRange<Date>

    init(report: TripSummaryReport, usesVietnamese: Bool = true) {
        self.report = report
        self.usesVietnamese = usesVietnamese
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
            .navigationTitle(navTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button(closeTitle) { dismiss() }
                }
            }
            .sheet(item: $selectedPin) { pin in
                EventDetailView(pin: pin, report: report, usesVietnamese: usesVietnamese)
            }
        }
    }

    private var navTitle: String { usesVietnamese ? "Tóm tắt hành trình" : "Trip Summary" }
    private var closeTitle: String { usesVietnamese ? "Đóng" : "Close" }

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
                    Text(totalDistanceLabel)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Divider()
        }
    }

    private var totalDistanceLabel: String { usesVietnamese ? "Tổng quãng đường" : "Total Distance" }

    private var aiHealthBadgeSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(aiHealthTitle)
                .font(.headline)
            HStack(spacing: 16) {
                AIBadgeView(
                    title: laneLockLabel,
                    value: report.aiHealthBadge.laneLockPercent,
                    color: .blue
                )
                AIBadgeView(
                    title: trackerStabilityLabel,
                    value: report.aiHealthBadge.trackerStabilityScore,
                    color: .green
                )
                AIBadgeView(
                    title: tsrAccuracyLabel,
                    value: report.aiHealthBadge.tsrAccuracyPercent,
                    color: .orange
                )
                AIBadgeView(
                    title: overallLabel,
                    value: report.aiHealthBadge.overallScore,
                    color: overallColor(report.aiHealthBadge.overallScore),
                    isOverall: true
                )
            }
        }
        .padding()
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
    }

    private var aiHealthTitle: String { usesVietnamese ? "Chỉ số sức khỏe AI" : "AI Health Score" }
    private var laneLockLabel: String { usesVietnamese ? "Khóa làn" : "Lane Lock" }
    private var trackerStabilityLabel: String { usesVietnamese ? "Ổn định bám xe" : "Tracker Stability" }
    private var tsrAccuracyLabel: String { usesVietnamese ? "Độ chính xác biển báo" : "TSR Accuracy" }
    private var overallLabel: String { usesVietnamese ? "Tổng điểm" : "Overall" }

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
            StatCard(title: maxSpeedLabel, value: String(format: "%.0f km/h", report.maxSpeedKMPH), icon: "speedometer", color: .red)
            StatCard(title: overspeedLabel, value: "\(report.overspeedEventCount)", icon: "exclamationmark.triangle.fill", color: .orange)
            StatCard(title: fcwCriticalLabel, value: "\(report.criticalFCWCount)", icon: "car.2.fill", color: .red)
            StatCard(title: fcwWarningLabel, value: "\(report.fcwWarningCount)", icon: "car.fill", color: .yellow)
            StatCard(title: ldwsLabel, value: "\(report.ldwsDepartureCount)", icon: "road.lanes", color: .blue)
            StatCard(title: targetSwitchLabel, value: "\(report.targetSwitchCount)", icon: "arrow.triangle.swap", color: .purple)
            StatCard(title: oncomingLabel, value: "\(report.oncomingSuspectCount)", icon: "car.2.fill", color: .pink)
            StatCard(title: tsrLabel, value: "\(report.tsrConfirmedCount)/\(report.tsrMissedCount)", icon: "signpost.right.fill", color: .green)
        }
    }

    private var maxSpeedLabel: String { usesVietnamese ? "Tốc độ tối đa" : "Max Speed" }
    private var overspeedLabel: String { usesVietnamese ? "Vượt tốc độ" : "Overspeed" }
    private var fcwCriticalLabel: String { usesVietnamese ? "Cảnh báo va chạm đỏ" : "FCW Critical" }
    private var fcwWarningLabel: String { usesVietnamese ? "Cảnh báo khoảng cách" : "FCW Warning" }
    private var ldwsLabel: String { usesVietnamese ? "Lệch làn đường" : "LDWS Departure" }
    private var targetSwitchLabel: String { usesVietnamese ? "Đổi mục tiêu" : "Target Switch" }
    private var oncomingLabel: String { usesVietnamese ? "Nghi ngờ ngược chiều" : "Oncoming Suspect" }
    private var tsrLabel: String { usesVietnamese ? "Biển báo đúng/bỏ lỡ" : "TSR Hit/Miss" }

    private var mapSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(routeEventsLabel)
                .font(.headline)
            TripRouteMapView(
                routeBreadcrumbs: report.clRouteBreadcrumbs,
                eventPins: report.eventPins,
                selectedPin: $selectedPin,
                usesVietnamese: usesVietnamese
            )
            .frame(height: 300)
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .stroke(Color.secondary.opacity(0.3), lineWidth: 1)
            )
        }
    }

    private var routeEventsLabel: String { usesVietnamese ? "Lộ trình & Sự kiện" : "Route & Events" }

    private var speedTimelineSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(speedLimitChartTitle)
                .font(.headline)
            Chart {
                ForEach(report.speedSamples) { sample in
                    LineMark(
                        x: .value(timeAxisLabel, sample.timestamp),
                        y: .value(speedAxisLabel, sample.speedKMPH)
                    )
                    .foregroundStyle(Color.blue)
                    .interpolationMethod(.catmullRom)

                    if let limit = sample.limitKMPH {
                        LineMark(
                            x: .value(timeAxisLabel, sample.timestamp),
                            y: .value(limitAxisLabel, limit)
                        )
                        .foregroundStyle(Color.red.opacity(0.7))
                        .lineStyle(StrokeStyle(lineWidth: 1, dash: [5, 5]))
                        .interpolationMethod(.catmullRom)
                    }
                }

                // Overspeed markers from event pins
                ForEach(report.eventPins.filter { $0.kind == .overspeed }) { pin in
                    PointMark(
                        x: .value(timeAxisLabel, pin.timestamp),
                        y: .value(speedAxisLabel, pin.speedKMPH)
                    )
                    .foregroundStyle(Color.red)
                    .symbolSize(40)
                    .symbol(.circle)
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

    private var speedLimitChartTitle: String { usesVietnamese ? "Tốc độ & Giới hạn" : "Speed vs. Limit" }
    private var timeAxisLabel: String { usesVietnamese ? "Thời gian" : "Time" }
    private var speedAxisLabel: String { usesVietnamese ? "Tốc độ" : "Speed" }
    private var limitAxisLabel: String { usesVietnamese ? "Giới hạn" : "Limit" }

    private var eventListSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("\(eventsLabel) (\(report.eventPins.count))")
                .font(.headline)
            if report.eventPins.isEmpty {
                Text(noEventsLabel)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding()
            } else {
                ForEach(report.eventPins.sorted { $0.timestamp < $1.timestamp }) { pin in
                    EventRowView(pin: pin, usesVietnamese: usesVietnamese) {
                        selectedPin = pin
                    }
                }
            }
        }
        .padding()
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
    }

    private var eventsLabel: String { usesVietnamese ? "Sự kiện" : "Events" }
    private var noEventsLabel: String { usesVietnamese ? "Không có sự kiện ghi nhận" : "No events recorded" }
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
    let usesVietnamese: Bool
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
                    Text(pin.kind.displayName(usesVietnamese: usesVietnamese))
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
                        Text(limitLabel(limit))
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

    private func limitLabel(_ limit: Double) -> String {
        usesVietnamese ? "Giới hạn: \(Int(limit)) km/h" : "Limit: \(Int(limit)) km/h"
    }
}

struct EventDetailView: View {
    let pin: TripEventPin
    let report: TripSummaryReport
    let usesVietnamese: Bool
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
                            Text(pin.kind.displayName(usesVietnamese: usesVietnamese))
                                .font(.title2.bold())
                        }
                        Text(pin.timestamp.formatted(date: .complete, time: .standard))
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    Divider()

                    DetailRow(label: speedLabel, value: String(format: "%.0f km/h", pin.speedKMPH))
                    if let limit = pin.limitKMPH {
                        DetailRow(label: speedLimitLabel, value: "\(Int(limit)) km/h")
                    }
                    DetailRow(label: positionLabel, value: String(format: "%.6f, %.6f", pin.coordinate.latitude, pin.coordinate.longitude))

                    Divider()

                    Text(eventDescriptionLabel)
                        .font(.headline)
                    Text(pin.kind.description(usesVietnamese: usesVietnamese))
                        .foregroundStyle(.secondary)

                    if !pin.metadata.isEmpty {
                        Divider()
                        Text(additionalDetailsLabel)
                            .font(.headline)
                        ForEach(Array(pin.metadata.keys.sorted()), id: \.self) { key in
                            DetailRow(label: key, value: pin.metadata[key] ?? "")
                        }
                    }
                }
                .padding()
            }
            .navigationTitle(eventDetailTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button(closeTitle) { dismiss() }
                }
            }
        }
    }

    private var eventDetailTitle: String { usesVietnamese ? "Chi tiết sự kiện" : "Event Detail" }
    private var closeTitle: String { usesVietnamese ? "Đóng" : "Close" }
    private var speedLabel: String { usesVietnamese ? "Tốc độ" : "Speed" }
    private var speedLimitLabel: String { usesVietnamese ? "Giới hạn tốc độ" : "Speed Limit" }
    private var positionLabel: String { usesVietnamese ? "Vị trí" : "Position" }
    private var eventDescriptionLabel: String { usesVietnamese ? "Mô tả sự kiện" : "Event Description" }
    private var additionalDetailsLabel: String { usesVietnamese ? "Chi tiết bổ sung" : "Additional Details" }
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
    func displayName(usesVietnamese: Bool) -> String {
        switch self {
        case .fcwCritical: return usesVietnamese ? "FCW Critical" : "FCW Critical"
        case .fcwWarning: return usesVietnamese ? "FCW Warning" : "FCW Warning"
        case .ldwsDeparture: return usesVietnamese ? "LDWS Rời làn" : "LDWS Departure"
        case .overspeed: return usesVietnamese ? "Vượt tốc độ" : "Overspeed"
        case .tsrChange: return usesVietnamese ? "TSR Thay đổi" : "TSR Change"
        case .cutIn: return usesVietnamese ? "Xe cắt làn" : "Cut-In"
        case .oncomingSuspect: return usesVietnamese ? "Đối đầu ngầm" : "Oncoming Suspect"
        case .laneLockLost: return usesVietnamese ? "Mất lane lock" : "Lane Lock Lost"
        case .trackerSwitch: return usesVietnamese ? "Đổi target" : "Target Switch"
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

    var uiColor: UIColor {
        switch self {
        case .fcwCritical: return .systemRed
        case .fcwWarning: return .systemOrange
        case .ldwsDeparture: return .systemBlue
        case .overspeed: return .systemRed
        case .tsrChange: return .systemGreen
        case .cutIn: return .systemPurple
        case .oncomingSuspect: return .systemPink
        case .laneLockLost: return .systemGray
        case .trackerSwitch: return .systemPurple
        }
    }

    func description(usesVietnamese: Bool) -> String {
        switch self {
        case .fcwCritical:
            return usesVietnamese
                ? "Hệ thống phát hiện nguy cơ va chạm nghiêm trọng, yêu cầu phanh ngay lập tức."
                : "System detected critical collision risk, immediate braking required."
        case .fcwWarning:
            return usesVietnamese
                ? "Hệ thống cảnh báo khoảng cách an toàn với xe phía trước đang giảm."
                : "System warns safe distance to lead vehicle is decreasing."
        case .ldwsDeparture:
            return usesVietnamese
                ? "Xe đang lệch khỏi làn đường mà không bật xi-nhan."
                : "Vehicle drifting out of lane without turn signal."
        case .overspeed:
            return usesVietnamese
                ? "Tốc độ xe vượt quá giới hạn cho phép của đoạn đường."
                : "Vehicle speed exceeds posted speed limit for this road segment."
        case .tsrChange:
            return usesVietnamese
                ? "Hệ thống nhận diện biển báo giao thông mới."
                : "System recognized a new traffic sign."
        case .cutIn:
            return usesVietnamese
                ? "Phát hiện xe khác cắt ngang làn đường gần ego vehicle."
                : "Detected another vehicle cutting into ego lane."
        case .oncomingSuspect:
            return usesVietnamese
                ? "Phát hiện xe đối diện có xu hướng xâm phạm làn đường."
                : "Detected oncoming vehicle encroaching on ego lane."
        case .laneLockLost:
            return usesVietnamese
                ? "Hệ thống phát hiện làn đường tạm thời mất tín hiệu."
                : "System temporarily lost lane detection signal."
        case .trackerSwitch:
            return usesVietnamese
                ? "Hệ thống chuyển đổi theo dõi target chính sang xe khác."
                : "System switched primary tracking target to another vehicle."
        }
    }
}

// MARK: - TripRouteMapView (MKMapView via UIViewRepresentable)

struct TripRouteMapView: UIViewRepresentable {
    let routeBreadcrumbs: [CLLocationCoordinate2D]
    let eventPins: [TripEventPin]
    @Binding var selectedPin: TripEventPin?
    let usesVietnamese: Bool

    func makeUIView(context: Context) -> MKMapView {
        let mapView = MKMapView()
        mapView.delegate = context.coordinator
        mapView.isZoomEnabled = true
        mapView.isScrollEnabled = true
        mapView.isRotateEnabled = false
        mapView.showsUserLocation = false
        mapView.mapType = .standard
        return mapView
    }

    func updateUIView(_ mapView: MKMapView, context: Context) {
        // Clear existing overlays and annotations
        mapView.removeOverlays(mapView.overlays)
        mapView.removeAnnotations(mapView.annotations)

        // Filter valid coordinates (lat != 0 || lon != 0)
        let validCoordinates = routeBreadcrumbs.filter { $0.latitude != 0 || $0.longitude != 0 }
        let validEventCoordinates = eventPins.filter { $0.coordinate.latitude != 0 || $0.coordinate.longitude != 0 }

        // If no valid GPS data, show overlay banner
        if validCoordinates.isEmpty && validEventCoordinates.isEmpty {
            // No GPS data - center on Hue, Vietnam as fallback
            let fallbackCenter = CLLocationCoordinate2D(latitude: 16.4637, longitude: 107.5909)
            let fallbackSpan = MKCoordinateSpan(latitudeDelta: 0.05, longitudeDelta: 0.05)
            mapView.setRegion(MKCoordinateRegion(center: fallbackCenter, span: fallbackSpan), animated: false)

            // Add a single annotation with the "no GPS" message
            let annotation = MKPointAnnotation()
            annotation.coordinate = fallbackCenter
            annotation.title = usesVietnamese ? "Không có dữ liệu tọa độ GPS trong tệp nhật ký này" : "No GPS coordinates recorded in this log"
            mapView.addAnnotation(annotation)
            return
        }

        // Build polyline from valid route breadcrumbs
        if validCoordinates.count >= 2 {
            let polyline = MKPolyline(coordinates: validCoordinates, count: validCoordinates.count)
            mapView.addOverlay(polyline)
        }

        // Add start/end annotations
        if let first = validCoordinates.first {
            let startAnnotation = MKPointAnnotation()
            startAnnotation.coordinate = first
            startAnnotation.title = usesVietnamese ? "Khởi hành" : "Start"
            mapView.addAnnotation(startAnnotation)
        }
        if let last = validCoordinates.last, validCoordinates.count > 1 {
            let endAnnotation = MKPointAnnotation()
            endAnnotation.coordinate = last
            endAnnotation.title = usesVietnamese ? "Kết thúc" : "End"
            mapView.addAnnotation(endAnnotation)
        }

        // Add event pin annotations
        for pin in validEventCoordinates {
            let annotation = EventPinAnnotation(pin: pin, usesVietnamese: usesVietnamese)
            mapView.addAnnotation(annotation)
        }

        // Compute bounding region that encompasses all valid coordinates
        var allCoords = validCoordinates
        allCoords.append(contentsOf: validEventCoordinates.map { $0.clCoordinate })

        let minLat = allCoords.map { $0.latitude }.min() ?? 0
        let maxLat = allCoords.map { $0.latitude }.max() ?? 0
        let minLon = allCoords.map { $0.longitude }.min() ?? 0
        let maxLon = allCoords.map { $0.longitude }.max() ?? 0

        let center = CLLocationCoordinate2D(
            latitude: (minLat + maxLat) / 2,
            longitude: (minLon + maxLon) / 2
        )

        // Minimum span of 0.008° (~880m at equator) for good visibility
        let latDelta = max(maxLat - minLat, 0.008) * 1.3
        let lonDelta = max(maxLon - minLon, 0.008) * 1.3
        let span = MKCoordinateSpan(latitudeDelta: latDelta, longitudeDelta: lonDelta)

        let region = MKCoordinateRegion(center: center, span: span)
        mapView.setRegion(region, animated: true)
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(selectedPin: $selectedPin, usesVietnamese: usesVietnamese)
    }

    final class Coordinator: NSObject, MKMapViewDelegate {
        @Binding var selectedPin: TripEventPin?
        let usesVietnamese: Bool

        init(selectedPin: Binding<TripEventPin?>, usesVietnamese: Bool) {
            _selectedPin = selectedPin
            self.usesVietnamese = usesVietnamese
        }

        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            if let polyline = overlay as? MKPolyline {
                let renderer = MKPolylineRenderer(polyline: polyline)
                renderer.strokeColor = .systemBlue
                renderer.lineWidth = 4
                return renderer
            }
            return MKOverlayRenderer(overlay: overlay)
        }

        func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
            if annotation is MKUserLocation { return nil }

            if let eventAnnotation = annotation as? EventPinAnnotation {
                let identifier = "EventPin"
                var view = mapView.dequeueReusableAnnotationView(withIdentifier: identifier) as? MKMarkerAnnotationView
                if view == nil {
                    view = MKMarkerAnnotationView(annotation: annotation, reuseIdentifier: identifier)
                    view?.canShowCallout = true
                    view?.animatesWhenAdded = true
                } else {
                    view?.annotation = annotation
                }
                view?.markerTintColor = eventAnnotation.pinKind.uiColor
                view?.glyphImage = UIImage(systemName: eventAnnotation.pinKind.iconName)
                view?.glyphTintColor = .white
                return view
            }

            if let pointAnnotation = annotation as? MKPointAnnotation {
                // Start/End or "No GPS" annotation
                let identifier = "PointPin"
                var view = mapView.dequeueReusableAnnotationView(withIdentifier: identifier) as? MKMarkerAnnotationView
                if view == nil {
                    view = MKMarkerAnnotationView(annotation: annotation, reuseIdentifier: identifier)
                    view?.canShowCallout = true
                } else {
                    view?.annotation = annotation
                }

                let title = annotation.title ?? ""
                if title == (usesVietnamese ? "Khởi hành" : "Start") {
                    view?.markerTintColor = .systemGreen
                    view?.glyphImage = UIImage(systemName: "play.fill")
                } else if title == (usesVietnamese ? "Kết thúc" : "End") {
                    view?.markerTintColor = .systemRed
                    view?.glyphImage = UIImage(systemName: "stop.fill")
                } else {
                    // "No GPS" fallback annotation
                    view?.markerTintColor = .systemGray
                    view?.glyphImage = UIImage(systemName: "location.slash")
                }
                view?.glyphTintColor = .white
                return view
            }

            return nil
        }

        func mapView(_ mapView: MKMapView, didSelect view: MKAnnotationView) {
            if let eventAnnotation = view.annotation as? EventPinAnnotation {
                selectedPin = eventAnnotation.pin
            }
        }
    }
}

final class EventPinAnnotation: NSObject, MKAnnotation {
    let pin: TripEventPin
    let pinKind: TripEventPin.EventKind
    let usesVietnamese: Bool

    var coordinate: CLLocationCoordinate2D { pin.clCoordinate }
    var title: String? { pin.kind.displayName(usesVietnamese: usesVietnamese) }
    var subtitle: String? {
        let speedStr = String(format: "%.0f km/h", pin.speedKMPH)
        let timeStr = pin.timestamp.formatted(date: .omitted, time: .standard)
        return "\(speedStr) • \(timeStr)"
    }

    init(pin: TripEventPin, usesVietnamese: Bool) {
        self.pin = pin
        self.pinKind = pin.kind
        self.usesVietnamese = usesVietnamese
        super.init()
    }
}