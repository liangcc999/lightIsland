import AppKit
import CoreLocation
import SwiftUI

private final class StatusOverviewPanel: NSPanel {
    var onCancel: (() -> Void)?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func cancelOperation(_ sender: Any?) { onCancel?() }
}

private final class StatusOverviewHostingView: NSHostingView<StatusOverviewView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

final class StatusOverviewController: NSObject, CLLocationManagerDelegate {
    var onOpenSettings: (() -> Void)?
    var onQuit: (() -> Void)?

    private let model = StatusOverviewModel()
    private let readingsQueue = DispatchQueue(label: "org.musicisland.app.status-overview")
    private let scanQueue = DispatchQueue(label: "org.musicisland.app.wifi-scan", qos: .utility)
    private var item: NSStatusItem?
    private var panel: StatusOverviewPanel?
    private var refreshTimer: Timer?
    private var pointerWasOnButton = false
    private var chargingTimer: Timer?
    private var glyphAppearance: NSAppearance.Name?
    private var hoverDeadline: TimeInterval?
    private var panelHeight: CGFloat = 180
    private var showsWiFi = false
    private var showsMemory = false
    private var nextScan = Date.distantPast
    private var readingInFlight = false
    private var scanInFlight = false
    private var generation = 0

    private lazy var locationManager: CLLocationManager = {
        let manager = CLLocationManager()
        manager.delegate = self
        return manager
    }()

    func setVisible(_ visible: Bool) {
        guard visible != (item != nil) else { return }
        generation += 1
        if visible {
            let item = NSStatusBar.system.statusItem(withLength: StatusOverviewGlyph.size.width)
            guard let button = item.button else {
                NSStatusBar.system.removeStatusItem(item)
                return
            }
            self.item = item
            button.target = self
            button.action = #selector(openFromButton)
            button.imagePosition = .imageOnly
            button.setAccessibilityLabel("电池、Wi‑Fi 和内存")
            renderGlyph()
            scheduleRefresh()
        } else {
            let previousItem = item
            item = nil
            closePanel()
            refreshTimer?.invalidate()
            refreshTimer = nil
            chargingTimer?.invalidate()
            chargingTimer = nil
            if let previousItem { NSStatusBar.system.removeStatusItem(previousItem) }
            pointerWasOnButton = false
            readingInFlight = false
            nextScan = .distantPast
            model.networks = []
            model.applications = []
            model.memoryLoaded = false
            model.scansInProgress = false
        }
    }

    @objc private func openFromButton() {
        showPanel()
    }

    private func showPanel() {
        guard panel == nil, let anchor = buttonFrame(), let screen = screen(containing: anchor) else { return }
        model.locationAuthorization = locationManager.authorizationStatus
        model.memoryActionError = nil
        showsMemory = true
        panelHeight = 180
        let content = StatusOverviewView(
            model: model,
            connect: { [weak self] in self?.openWiFiSettings() },
            requestLocation: { [weak self] in self?.requestNetworkNames() },
            openActivityMonitor: { [weak self] in self?.openActivityMonitor() },
            openSettings: { [weak self] in
                self?.closePanel()
                self?.onOpenSettings?()
            },
            quit: { [weak self] in
                self?.closePanel()
                self?.onQuit?()
            },
            quitApplication: { [weak self] in self?.quitApplication($0) },
            wifiVisibilityChanged: { [weak self] visible in
                self?.showsWiFi = visible
                if visible { self?.refreshNearbyWiFi() }
            },
            memoryVisibilityChanged: { [weak self] visible in
                self?.showsMemory = visible
                if visible { self?.refresh() }
            },
            resize: { [weak self] height in self?.fitPanel(to: height) }
        )
        let panel = StatusOverviewPanel(contentRect: placedFrame(anchor: anchor, screen: screen),
                                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.statusWindow)) + 2)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.onCancel = { [weak self] in self?.closePanel() }
        self.panel = panel
        panel.contentView = StatusOverviewHostingView(rootView: content)
        panel.orderFrontRegardless()
        scheduleRefresh()
        hoverDeadline = nil
    }

    private func closePanel() {
        guard let panel else { return }
        hoverDeadline = nil
        panel.orderOut(nil)
        self.panel = nil
        showsWiFi = false
        showsMemory = false
        scheduleRefresh()
    }

    private func quitApplication(_ row: StatusMemoryApp) {
        model.memoryActionError = nil
        guard let application = NSRunningApplication(processIdentifier: row.id),
              !application.isTerminated,
              application.localizedName == row.name else {
            refresh()
            return
        }
        if !application.terminate() { model.memoryActionError = "无法退出\(row.name)。" }
        refresh()
    }

    func checkHover(at point: NSPoint) {
        guard let anchor = buttonFrame() else {
            pointerWasOnButton = false
            closePanel()
            return
        }
        let pointerIsOnButton = anchor.insetBy(dx: 0, dy: -1).contains(point)
        let enteredButton = pointerIsOnButton && !pointerWasOnButton
        pointerWasOnButton = pointerIsOnButton
        guard let panel else {
            if enteredButton { showPanel() }
            return
        }
        // Leave a small bridge below the button and allow a diagonal move into
        // the panel. Neither an outside click nor an input monitor is needed.
        let bridge = NSRect(x: anchor.minX - 2, y: panel.frame.maxY - 1,
                            width: anchor.width + 4, height: anchor.maxY - panel.frame.maxY + 2)
        if pointerIsOnButton || panel.frame.contains(point) || bridge.contains(point) {
            hoverDeadline = nil
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        if let hoverDeadline {
            if now >= hoverDeadline { closePanel() }
        } else {
            hoverDeadline = now + 0.22
        }
    }

    private func buttonFrame() -> NSRect? {
        guard let item, item.isVisible, let button = item.button, let window = button.window, window.isVisible else { return nil }
        return window.convertToScreen(button.convert(button.bounds, to: nil))
    }

    private func screen(containing anchor: NSRect) -> NSScreen? {
        item?.button?.window?.screen ?? NSScreen.screens.first { screen in
            anchor.midX >= screen.frame.minX && anchor.midX < screen.frame.maxX
                && anchor.midY >= screen.frame.minY && anchor.midY <= screen.frame.maxY
        }
    }

    private func placedFrame(anchor: NSRect, screen: NSScreen) -> NSRect {
        let available = screen.visibleFrame
        let width = min(320, available.width - 16)
        let top = anchor.minY - 5
        let height = min(panelHeight, max(48, top - available.minY - 8))
        let x = max(available.minX + 8, min(anchor.midX - width / 2, available.maxX - width - 8))
        return NSRect(x: x, y: top - height, width: width, height: height)
    }

    private func fitPanel(to contentHeight: CGFloat) {
        guard contentHeight > 0, let panel, let anchor = buttonFrame(), let screen = screen(containing: anchor) else { return }
        panelHeight = ceil(contentHeight)
        let frame = placedFrame(anchor: anchor, screen: screen)
        if panel.frame != frame { panel.setFrame(frame, display: true) }
    }

    private func scheduleRefresh() {
        refreshTimer?.invalidate()
        guard item != nil else { refreshTimer = nil; return }
        let interval: TimeInterval = panel == nil ? 8 : 2
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in self?.refresh() }
        timer.tolerance = interval / 5
        RunLoop.main.add(timer, forMode: .common)
        refreshTimer = timer
        refresh()
    }

    private func refresh() {
        guard item != nil, !readingInFlight else { return }
        readingInFlight = true
        let generation = generation
        let applications = showsMemory ? Dictionary(NSWorkspace.shared.runningApplications.compactMap { app -> (pid_t, String)? in
            guard app.activationPolicy == .regular, !app.isTerminated, let name = app.localizedName else { return nil }
            return (app.processIdentifier, name)
        }, uniquingKeysWith: { first, _ in first }) : nil
        readingsQueue.async { [weak self] in
            let indicator = StatusOverviewMetrics.indicator()
            let memory = applications.map(StatusOverviewMetrics.appMemory)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == generation else { return }
                self.readingInFlight = false
                let indicatorChanged = self.model.indicator != indicator
                if indicatorChanged {
                    let wasPowered = self.model.indicator.wifi.powered
                    self.model.indicator = indicator
                    if wasPowered != indicator.wifi.powered {
                        self.model.networks = []
                        self.model.scanFailed = false
                        self.nextScan = .distantPast
                    }
                }
                if indicatorChanged || self.glyphAppearance != self.item?.button?.effectiveAppearance.name { self.renderGlyph() }
                self.updateChargingAnimation()
                if self.showsMemory, let memory {
                    let cached = Dictionary(uniqueKeysWithValues: self.model.applications.map { ($0.id, $0) })
                    let rows = memory.map { reading in
                        var row = reading
                        let previous = cached[row.id]
                        row.icon = (previous?.name == row.name ? previous?.icon : nil)
                            ?? NSRunningApplication(processIdentifier: row.id)?.icon
                        return row
                    }
                    if self.model.applications != rows { self.model.applications = rows }
                    if !self.model.memoryLoaded { self.model.memoryLoaded = true }
                }
                self.refreshNearbyWiFi()
            }
        }
    }

    private func refreshNearbyWiFi() {
        guard showsWiFi, model.indicator.wifi.powered, !scanInFlight, Date() >= nextScan else { return }
        scanInFlight = true
        model.scansInProgress = true
        nextScan = Date().addingTimeInterval(24)
        let generation = generation
        scanQueue.async { [weak self] in
            let networks = try? StatusOverviewMetrics.scanWiFi()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.scanInFlight = false
                guard self.generation == generation else { self.refreshNearbyWiFi(); return }
                self.model.scansInProgress = false
                guard self.model.indicator.wifi.powered else { return }
                if let networks {
                    if self.model.networks != networks { self.model.networks = networks }
                }
                self.model.scanFailed = networks == nil
            }
        }
    }

    private func updateChargingAnimation() {
        let shouldAnimate = model.indicator.battery?.charging == true
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if shouldAnimate, chargingTimer == nil {
            let timer = Timer(timeInterval: 1.0 / 12, repeats: true) { [weak self] _ in self?.renderGlyph(updateAccessibility: false) }
            timer.tolerance = 0.02
            RunLoop.main.add(timer, forMode: .common)
            chargingTimer = timer
        } else if !shouldAnimate, chargingTimer != nil {
            chargingTimer?.invalidate()
            chargingTimer = nil
            renderGlyph()
        }
    }

    private func renderGlyph(updateAccessibility: Bool = true) {
        guard let button = item?.button else { return }
        let reading = model.indicator
        let appearance = button.effectiveAppearance
        let darkMenuBar = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        glyphAppearance = appearance.name
        let time = ProcessInfo.processInfo.systemUptime
        let phase = chargingTimer == nil ? nil : time.truncatingRemainder(dividingBy: 1.3) / 1.3
        button.image = StatusOverviewGlyph.image(for: reading, chargingPhase: phase, onDarkMenuBar: darkMenuBar)
        guard updateAccessibility else { return }
        let battery = reading.battery.map { "电量 \($0.percent)%\($0.charging ? "，正在充电" : "")" } ?? "无电池"
        let wifi = reading.wifi.connected ? "Wi-Fi 信号 \(StatusWiFi.signalBars(reading.wifi.rssi)) 格" : "Wi-Fi 未连接"
        let memory = reading.isMemoryPressureHigh ? "内存压力高" : "内存压力正常"
        button.setAccessibilityValue("\(battery)，\(wifi)，\(memory)")
    }

    private func openActivityMonitor() {
        let workspace = NSWorkspace.shared
        guard let url = workspace.urlForApplication(withBundleIdentifier: "com.apple.ActivityMonitor") else { return }
        closePanel()
        workspace.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
    }

    private func openWiFiSettings() {
        closePanel()
        nextScan = .distantPast
        // The native Wi-Fi settings pane owns network selection and credentials.
        // macOS does not expose an SSID parameter for this settings URL.
        if let url = URL(string: "x-apple.systempreferences:com.apple.wifi-settings-extension"),
           !NSWorkspace.shared.open(url),
           let fallback = URL(string: "x-apple.systempreferences:com.apple.Network-Settings.extension") {
            NSWorkspace.shared.open(fallback)
        }
    }

    private func requestNetworkNames() {
        closePanel()
        if locationManager.authorizationStatus == .notDetermined {
            NSApp.activate()
            locationManager.requestWhenInUseAuthorization()
        } else if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocationServices") {
            NSWorkspace.shared.open(url)
        }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        model.locationAuthorization = manager.authorizationStatus
        nextScan = .distantPast
        refresh()
    }
}
