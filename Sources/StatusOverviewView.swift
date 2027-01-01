import AppKit
import CoreLocation
import SwiftUI

final class StatusOverviewModel: ObservableObject {
    @Published var indicator = StatusOverviewReading()
    @Published var networks: [NearbyStatusNetwork] = []
    @Published var scansInProgress = false
    @Published var scanFailed = false
    @Published var applications: [StatusMemoryApp] = []
    @Published var memoryLoaded = false
    @Published var memoryActionError: String?
    @Published var locationAuthorization: CLAuthorizationStatus = .notDetermined

    var nearbyNetworks: [NearbyStatusNetwork] {
        Array(networks.lazy.filter { $0.name != self.indicator.wifi.name }.prefix(8))
    }

    var canReadNetworkName: Bool {
        locationAuthorization == .authorizedAlways
    }
}

enum StatusOverviewGlyph {
    static let size = NSSize(width: 20, height: 22)
    private static let ringWidth: CGFloat = 1.9
    private static let wifiRadius: CGFloat = 7.5

    static func image(for reading: StatusOverviewReading, chargingPhase: Double?, onDarkMenuBar: Bool) -> NSImage {
        let foreground: NSColor = onDarkMenuBar ? .white : NSColor(white: 0.12, alpha: 1)
        let green = onDarkMenuBar ? NSColor(srgbRed: 0.43, green: 0.87, blue: 0.64, alpha: 1)
            : NSColor(srgbRed: 0.15, green: 0.55, blue: 0.33, alpha: 1)
        let yellow = onDarkMenuBar ? NSColor(srgbRed: 1, green: 0.77, blue: 0.33, alpha: 1)
            : NSColor(srgbRed: 0.70, green: 0.45, blue: 0.12, alpha: 1)
        let track = NSColor(white: onDarkMenuBar ? 0.51 : 0.69, alpha: 0.9)
        return NSImage(size: size, flipped: false) { bounds in
            let center = NSPoint(x: bounds.midX, y: bounds.midY)
            let radius: CGFloat = 8.65
            if let battery = reading.battery {
                func strokeRing(_ range: ClosedRange<CGFloat>, color: NSColor) {
                    strokeBatteryRing(center: center, radius: radius, range: range,
                                      hasTopGap: battery.isLow, color: color)
                }
                strokeRing(0...1, color: track)
                let filled = CGFloat(battery.percent) / 100
                let color = battery.isLow ? yellow : green
                strokeRing(0...filled, color: color)
                if let phase = chargingPhase {
                    let length = min(0.08, filled)
                    let start = (filled - length) * CGFloat(phase)
                    strokeRing(start...(start + length), color: foreground.withAlphaComponent(0.80))
                }
                if battery.isLow {
                    let value = NSAttributedString(string: String(battery.percent), attributes: [
                        .font: NSFont.monospacedDigitSystemFont(ofSize: 7.5, weight: .semibold),
                        .foregroundColor: foreground
                    ])
                    value.draw(at: NSPoint(x: center.x - value.size().width / 2, y: center.y + 2))
                }
            }

            let wifiCenterY = center.y - (reading.battery?.isLow == true ? 2 : 0)
            drawWiFi(apex: NSPoint(x: center.x, y: wifiCenterY - wifiRadius / 2),
                     bars: StatusWiFi.signalBars(reading.wifi.rssi), color: foreground)

            (reading.isMemoryPressureHigh ? yellow : green).setFill()
            let dotRadius: CGFloat = 1.25
            for offset: CGFloat in [-3.95, 0, 3.95] {
                let y = center.y - (radius * radius - offset * offset).squareRoot() - 0.5
                NSBezierPath(ovalIn: NSRect(x: center.x + offset - dotRadius, y: y - dotRadius,
                                           width: 2 * dotRadius, height: 2 * dotRadius)).fill()
            }
            return true
        }
    }

    private static func strokeBatteryRing(center: NSPoint, radius: CGFloat, range: ClosedRange<CGFloat>,
                                          hasTopGap: Bool, color: NSColor) {
        // The bottom gap always leaves space for the memory dots.
        if !hasTopGap {
            let sweep: CGFloat = 254
            strokeArc(center: center, radius: radius, start: 217 - range.lowerBound * sweep,
                      sweep: (range.upperBound - range.lowerBound) * sweep, width: ringWidth, color: color)
            return
        }
        let sideSweep: CGFloat = 77
        for (index, angle) in [CGFloat(217), 40].enumerated() {
            let offset = CGFloat(index)
            let start = max(0, 2 * range.lowerBound - offset)
            let end = min(1, 2 * range.upperBound - offset)
            guard end > start else { continue }
            strokeArc(center: center, radius: radius, start: angle - start * sideSweep,
                      sweep: (end - start) * sideSweep, width: ringWidth, color: color)
        }
    }

    private static func drawWiFi(apex: NSPoint, bars: Int, color: NSColor) {
        let left: CGFloat = 132
        let right: CGFloat = 48
        // Filled circular sectors keep both edges on the same rays from the tip.
        let bands: [ClosedRange<CGFloat>] = [0...2.65, 3.6...5.1, 6.0...wifiRadius]
        for (index, band) in bands.enumerated() {
            let path = NSBezierPath()
            path.appendArc(withCenter: apex, radius: band.upperBound, startAngle: left, endAngle: right, clockwise: true)
            if band.lowerBound == 0 {
                path.line(to: apex)
            } else {
                path.appendArc(withCenter: apex, radius: band.lowerBound, startAngle: right, endAngle: left, clockwise: false)
            }
            path.close()
            color.withAlphaComponent(bars > index ? 1 : 0.24).setFill()
            path.fill()
        }
    }

    private static func strokeArc(center: NSPoint, radius: CGFloat, start: CGFloat, sweep: CGFloat,
                                  width: CGFloat, color: NSColor) {
        guard sweep > 0 else { return }
        let path = NSBezierPath()
        path.appendArc(withCenter: center, radius: radius, startAngle: start, endAngle: start - sweep, clockwise: true)
        path.lineWidth = width
        path.lineCapStyle = .round
        color.setStroke()
        path.stroke()
    }
}

struct StatusOverviewView: View {
    @ObservedObject var model: StatusOverviewModel
    var connect: () -> Void
    var requestLocation: () -> Void
    var openActivityMonitor: () -> Void
    var openSettings: () -> Void
    var quit: () -> Void
    var quitApplication: (StatusMemoryApp) -> Void
    var wifiVisibilityChanged: (Bool) -> Void
    var memoryVisibilityChanged: (Bool) -> Void
    var resize: (CGFloat) -> Void

    @State private var showsWiFi = false
    @State private var showsMemory = true
    private static let footerHeight: CGFloat = 43

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: 0) {
                    StatusTransferRow()
                    Divider().padding(.horizontal, 12)
                    if let battery = model.indicator.battery {
                        headingRow("电量", symbol: "battery.100") {
                            Text(verbatim: "\(battery.percent)%")
                                .font(.system(size: 13).monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        .accessibilityElement(children: .combine)
                        Divider().padding(.horizontal, 12)
                    }
                    heading("Wi-Fi", symbol: "wifi", expanded: $showsWiFi)
                    if showsWiFi { wifiRows.padding(.bottom, 7) }
                    Divider().padding(.horizontal, 12)
                    heading("内存", symbol: "memorychip", expanded: $showsMemory,
                            summary: "压力 \(model.indicator.memoryPressure)%")
                        .overlay(alignment: .trailing) {
                            Button(action: openActivityMonitor) {
                                Image(systemName: "waveform.path.ecg.rectangle")
                                    .font(.system(size: 13))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 28, height: 33)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("打开活动监视器")
                            .help("打开活动监视器")
                            .padding(.trailing, 30)
                        }
                    if showsMemory { memoryRows.padding(.bottom, 7) }
                }
                .padding(5)
                .background {
                    GeometryReader { proxy in
                        Color.clear.preference(key: ContentHeight.self, value: proxy.size.height)
                    }
                }
            }
            footer
        }
        .onPreferenceChange(ContentHeight.self) { height in
            if height > 0 { resize(height + Self.footerHeight) }
        }
        .onChange(of: showsWiFi) { _, visible in wifiVisibilityChanged(visible) }
        .onChange(of: showsMemory) { _, visible in memoryVisibilityChanged(visible) }
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay {
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(.primary.opacity(0.10), lineWidth: 1)
                .allowsHitTesting(false)
        }
    }

    private var footer: some View {
        VStack(spacing: 0) {
            Divider().padding(.horizontal, 16)
            HStack {
                Button(action: openSettings) { Label("设置", systemImage: "gearshape") }
                Spacer()
                Button(action: quit) { Label("退出", systemImage: "power") }
            }
            .buttonStyle(.borderless)
            .font(.system(size: 12))
            .padding(.horizontal, 16)
            .frame(maxHeight: .infinity)
        }
        .frame(height: Self.footerHeight)
    }

    private func heading(_ title: String, symbol: String, expanded: Binding<Bool>, summary: String? = nil) -> some View {
        Button {
            expanded.wrappedValue.toggle()
        } label: {
            headingRow(title, symbol: symbol, summary: summary) {
                Image(systemName: expanded.wrappedValue ? "chevron.down" : "chevron.right")
                    .font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
            }
        }
        .buttonStyle(.plain)
        .accessibilityValue(expanded.wrappedValue ? "已展开" : "已折叠")
    }

    private func headingRow<Trailing: View>(_ title: String, symbol: String, summary: String? = nil,
                                            @ViewBuilder trailing: () -> Trailing) -> some View {
        HStack(spacing: 8) {
            Image(systemName: symbol).frame(width: 18).accessibilityHidden(true)
            Text(title).font(.system(size: 13, weight: .semibold))
            if let summary {
                Text(summary)
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Spacer()
            trailing()
        }
        .padding(.horizontal, 12).frame(height: 33)
        .contentShape(Rectangle())
    }

    private var wifiRows: some View {
        VStack(spacing: 0) {
            let wifi = model.indicator.wifi
            if wifi.connected {
                wifiRow(wifi.name ?? "当前网络", rssi: wifi.rssi, connected: true)
            }
            if wifi.powered {
                ForEach(model.nearbyNetworks) { network in
                    wifiRow(network.name, rssi: network.rssi, connected: false)
                }
                if !model.canReadNetworkName && ((wifi.connected && wifi.name == nil) || model.nearbyNetworks.isEmpty && !model.scansInProgress) {
                    messageRow("系统需要定位权限才能读取 Wi‑Fi 名称。") {
                        Button(model.locationAuthorization == .notDetermined ? "允许访问" : "打开设置", action: requestLocation)
                    }
                } else if model.nearbyNetworks.isEmpty {
                    messageRow(model.scansInProgress ? "正在搜索附近网络…" : model.scanFailed ? "暂时无法搜索附近网络" : "未发现其他网络") {
                        if !model.scansInProgress { Button("Wi‑Fi 设置", action: connect) }
                    }
                }
            } else {
                messageRow("Wi‑Fi 未开启") { Button("打开设置", action: connect) }
            }
        }
    }

    private func wifiRow(_ name: String, rssi: Int?, connected: Bool) -> some View {
        let bars = StatusWiFi.signalBars(rssi)
        return HStack(spacing: 8) {
            Image(systemName: "wifi", variableValue: Double(bars) / 3)
                .font(.system(size: 13))
                .foregroundStyle(connected ? Color(nsColor: .systemBlue) : .primary)
                .frame(width: 18)
                .accessibilityLabel("信号 \(bars) 格")
            Text(name).lineLimit(1).truncationMode(.middle).help(name)
            Spacer(minLength: 8)
            if connected {
                Label("已连接", systemImage: "checkmark.circle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            } else {
                Button("连接", action: connect)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .accessibilityLabel("连接 \(name)")
                    .help("在 macOS 的 Wi‑Fi 设置中选择 \(name)")
            }
        }
        .font(.system(size: 12)).padding(.horizontal, 12).frame(height: 26)
    }

    private var memoryRows: some View {
        VStack(spacing: 0) {
            if model.applications.isEmpty {
                messageRow(model.memoryLoaded ? "没有可用的内存数据" : "正在读取内存…") { EmptyView() }
            }
            if !model.applications.isEmpty {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(model.applications) { app in memoryRow(app) }
                    }
                }
                .frame(height: CGFloat(min(8, model.applications.count)) * 24)
            }
            if let error = model.memoryActionError {
                messageRow(error) { EmptyView() }
            }
        }
    }

    private func memoryRow(_ app: StatusMemoryApp) -> some View {
        HStack(spacing: 8) {
            Group {
                if let icon = app.icon {
                    Image(nsImage: icon).resizable().aspectRatio(contentMode: .fit)
                } else {
                    Image(systemName: "app").foregroundStyle(.secondary)
                }
            }
            .frame(width: 17, height: 17)
            .frame(width: 20)
            .accessibilityHidden(true)
            Text(app.name).lineLimit(1).help(app.name)
            Spacer(minLength: 8)
            if app.canQuit {
                MemoryUsageButton(app: app) { quitApplication(app) }
            } else {
                Text(app.displaySize).monospacedDigit().foregroundStyle(.secondary)
            }
        }
        .font(.system(size: 12)).padding(.horizontal, 12).frame(height: 24)
    }

    private func messageRow<Trailing: View>(_ text: String, @ViewBuilder trailing: () -> Trailing) -> some View {
        HStack(spacing: 8) {
            Text(text).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            trailing().controlSize(.small)
        }
        .font(.system(size: 11)).padding(.horizontal, 12).padding(.vertical, 5)
    }

    private struct ContentHeight: PreferenceKey {
        static let defaultValue: CGFloat = 0
        static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
    }
}

private struct StatusTransferRow: View {
    private static let speedColumnWidth: CGFloat = 94
    @State private var download = "—"
    @State private var upload = "—"
    @State private var disk = "—"

    var body: some View {
        HStack(spacing: 4) {
            metric("下载速度", symbol: "arrow.down", value: download)
                .frame(width: Self.speedColumnWidth, alignment: .leading)
            metric("上传速度", symbol: "arrow.up", value: upload)
                .frame(width: Self.speedColumnWidth, alignment: .leading)
            metric("启动磁盘：已用 / 总容量", symbol: "internaldrive", value: disk)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .font(.system(size: 12).monospacedDigit())
        .lineLimit(1)
        .minimumScaleFactor(0.85)
        .padding(.horizontal, 12)
        .frame(height: 33)
        .task {
            var previous: StatusNetworkSample?
            while !Task.isCancelled {
                let (network, usage) = await Self.readMetrics()
                guard !Task.isCancelled else { return }
                let rates = network?.rates(since: previous)
                previous = network
                download = rates.map { Self.speed($0.download) } ?? "—"
                upload = rates.map { Self.speed($0.upload) } ?? "—"
                disk = usage.map { String(format: "%.0f / %.0f G", Double($0.used) / 1e9, Double($0.total) / 1e9) } ?? "—"
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    nonisolated private static func readMetrics() async -> (StatusNetworkSample?, StatusDiskUsage?) {
        (StatusNetworkSample.read(), StatusDiskUsage.read())
    }

    private static func speed(_ bytes: Double) -> String {
        if bytes >= 1e9 { return String(format: "%.1f GB/s", bytes / 1e9) }
        if bytes >= 1e6 { return String(format: "%.1f MB/s", bytes / 1e6) }
        if bytes >= 1e3 { return String(format: "%.0f KB/s", bytes / 1e3) }
        return String(format: "%.0f B/s", bytes)
    }

    private func metric(_ title: String, symbol: String, value: String) -> some View {
        HStack(spacing: 3) {
            Image(systemName: symbol).font(.system(size: 11)).foregroundStyle(.secondary)
            Text(verbatim: value)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(value)
        .help(title)
    }
}

private struct MemoryUsageButton: View {
    let app: StatusMemoryApp
    let quit: () -> Void
    @State private var isHovering = false

    var body: some View {
        Button(action: quit) {
            ZStack(alignment: .trailing) {
                Text(app.displaySize).monospacedDigit().foregroundStyle(.secondary)
                    .opacity(isHovering ? 0 : 1)
                if isHovering {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(width: 19, height: 19)
                        .background(.primary.opacity(0.08), in: Circle())
                }
            }
            .frame(height: 24)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .accessibilityLabel("退出 \(app.name)")
        .accessibilityValue(app.displaySize)
    }
}
