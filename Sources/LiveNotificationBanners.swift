import AppKit
import ApplicationServices

private struct VisibleBanner {
    let element: AXUIElement
    let notification: IslandNotification
}

// Listen for UI changes only while notification delivery is enabled. The
// observer never acts on the system banner or opens Notification Center.
final class LiveNotificationBanners {
    private let queue = DispatchQueue(label: "org.musicisland.visible-notifications", qos: .userInitiated)
    private var workspaceObservation: NSKeyValueObservation?
    private var observer: AXObserver?
    private var pid: pid_t?
    private var session = UUID()
    private var receive: ((IslandNotification) -> Void)?
    // Accessed only on queue.
    private var visible: [VisibleBanner] = []

    func start(receive: @escaping (IslandNotification) -> Void) {
        self.receive = receive
        workspaceObservation = NSWorkspace.shared.observe(\.runningApplications, options: [.new]) { [weak self] _, _ in
            DispatchQueue.main.async { self?.connect() }
        }
        connect()
    }

    func connect() {
        guard receive != nil else { return }
        let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.notificationcenterui").first
        guard pid != app?.processIdentifier || (observer == nil && app != nil) else { return }
        disconnect()
        guard AXIsProcessTrusted(), let app else { return }
        let target = app.processIdentifier
        var result: AXObserver?
        guard AXObserverCreate(target, { _, _, _, pointer in
            guard let pointer else { return }
            Unmanaged<LiveNotificationBanners>.fromOpaque(pointer).takeUnretainedValue().scan()
        }, &result) == .success, let result else { return }
        let root = AXUIElementCreateApplication(target)
        let events = [kAXWindowCreatedNotification, kAXCreatedNotification, kAXLayoutChangedNotification,
                      kAXValueChangedNotification, kAXUIElementDestroyedNotification]
        var subscribed = false
        for event in events {
            if AXObserverAddNotification(result, root, event as CFString, Unmanaged.passUnretained(self).toOpaque()) == .success {
                subscribed = true
            }
        }
        guard subscribed else { return }
        pid = target
        observer = result
        scan(baseline: true)
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(result), .commonModes)
    }

    private var scanning = false
    private var needsScan = false
    private func scan(baseline: Bool = false) {
        if scanning { needsScan = true; return }
        scanning = true
        let generation = session
        queue.async {
            var incoming: [IslandNotification] = []
            if let snapshot = BannerReader.read() {
                var previous = self.visible
                for banner in snapshot {
                    if let index = previous.firstIndex(where: { CFEqual($0.element, banner.element) && $0.notification == banner.notification }) {
                        previous.remove(at: index)
                    } else if !baseline {
                        incoming.append(banner.notification)
                    }
                }
                self.visible = snapshot
            }
            DispatchQueue.main.async {
                guard self.session == generation else { return }
                self.scanning = false
                for item in incoming { self.receive?(item) }
                if self.needsScan {
                    self.needsScan = false
                    self.scan()
                }
            }
        }
    }

    private func disconnect() {
        if let observer {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        }
        observer = nil
        pid = nil
        session = UUID()
        scanning = false
        needsScan = false
        queue.async { self.visible.removeAll() }
    }

    func stop() {
        workspaceObservation = nil
        receive = nil
        disconnect()
    }
}

private enum BannerReader {
    private static let individualSubroles: Set<String> = ["AXNotificationCenterBanner", "AXNotificationCenterAlert"]
    private static let stackSubroles: Set<String> = ["AXNotificationCenterBannerStack", "AXNotificationCenterAlertStack"]
    static func read() -> [VisibleBanner]? {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.notificationcenterui").first else { return nil }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.15)
        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(root, kAXWindowsAttribute as CFString, &value)
        if result == .noValue { return [] }
        guard result == .success, let windows = value as? [AXUIElement] else { return nil }

        var visible: [VisibleBanner] = []
        let deadline = ProcessInfo.processInfo.systemUptime + 0.35
        for window in windows.prefix(8) {
            var budget = 100
            var containsHistory = false
            var banners: [VisibleBanner] = []

            func visit(_ element: AXUIElement, depth: Int) {
                guard !containsHistory, budget > 0, depth <= 10,
                      ProcessInfo.processInfo.systemUptime < deadline else { return }
                budget -= 1
                let identifier = text(element, kAXIdentifierAttribute)
                if identifier == "header" || identifier == "AXNotificationListItems" || identifier == "widget-editor-button" {
                    containsHistory = true
                    return
                }
                let subrole = text(element, kAXSubroleAttribute)
                if individualSubroles.contains(subrole) {
                    if let content = content(of: element, budget: &budget, deadline: deadline) {
                        banners.append(VisibleBanner(element: element, notification: content))
                    }
                    return
                }
                if identifier.hasPrefix("widget"), identifier != "widgets-overlay-view" { return }
                let firstBannerIndex = banners.count
                for child in children(element) { visit(child, depth: depth + 1) }
                if stackSubroles.contains(subrole), banners.count == firstBannerIndex,
                   let content = content(of: element, budget: &budget, deadline: deadline) {
                    banners.append(VisibleBanner(element: element, notification: content))
                }
            }

            visit(window, depth: 0)
            // Keep the previous snapshot while Notification Center is showing its history.
            if containsHistory || budget == 0 || ProcessInfo.processInfo.systemUptime >= deadline { return nil }
            visible.append(contentsOf: banners)
        }
        return visible
    }

    private static func content(of banner: AXUIElement, budget: inout Int, deadline: TimeInterval) -> IslandNotification? {
        var fields: [String: String] = [:]
        func readFields(_ element: AXUIElement, depth: Int, budget: inout Int) {
            guard depth <= 5, budget > 0, ProcessInfo.processInfo.systemUptime < deadline else { return }
            budget -= 1
            let identifier = text(element, kAXIdentifierAttribute)
            if ["title", "subtitle", "body"].contains(identifier), fields[identifier] == nil {
                let value = label(element)
                if !value.isEmpty { fields[identifier] = value }
            }
            for child in children(element) { readFields(child, depth: depth + 1, budget: &budget) }
        }
        for child in children(banner) { readFields(child, depth: 0, budget: &budget) }

        let summary = label(banner)
        let separator = summary.contains(", ") ? ", " : "，"
        let pieces = summary.components(separatedBy: separator)
        let title = fields["title"] ?? (fields.isEmpty && pieces.count > 1 ? pieces[1] : "")
        let body = fields.isEmpty
            ? (pieces.count > 2 ? pieces.dropFirst(2).joined(separator: separator) : (pieces.count == 1 ? summary : ""))
            : [fields["subtitle"], fields["body"]].compactMap { $0 }.joined(separator: " · ")
        guard !title.isEmpty || !body.isEmpty else { return nil }

        let group = text(banner, "AXStackingIdentifier")
        let bundleID = group.range(of: "bundleIdentifier=").flatMap { range -> String? in
            let id = group[range.upperBound...].prefix { $0.isASCII && ($0.isLetter || $0.isNumber || ".-_".contains($0)) }
            return id.isEmpty ? nil : String(id)
        }
        guard let bundleID, ["com.tencent.xinwechat", "com.openai.chat", "com.openai.codex"].contains(bundleID.lowercased()) else { return nil }
        let firstField = fields["title"] ?? fields["subtitle"] ?? fields["body"]
        let appName: String
        if let firstField, let fieldStart = summary.range(of: separator + firstField) {
            appName = String(summary[..<fieldStart.lowerBound])
        } else {
            appName = pieces.count > 1 ? pieces[0] : ""
        }
        return IslandNotification(appName: String(appName.prefix(80)), bundleID: bundleID,
                                  title: String(title.prefix(160)), body: String(body.prefix(500)))
    }

    private static func children(_ element: AXUIElement) -> [AXUIElement] {
        attribute(element, kAXChildrenAttribute) ?? []
    }

    private static func label(_ element: AXUIElement) -> String {
        for key in [kAXValueAttribute, kAXDescriptionAttribute, kAXTitleAttribute] {
            let value = text(element, key)
            if !value.isEmpty { return value }
        }
        return ""
    }

    private static func text(_ element: AXUIElement, _ key: String) -> String {
        let value: String = attribute(element, key) ?? ""
        return String(value.prefix(1_000)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func attribute<Value>(_ element: AXUIElement, _ key: String) -> Value? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, key as CFString, &value) == .success else { return nil }
        return value as? Value
    }
}
