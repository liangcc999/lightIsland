import AppKit
import ApplicationServices
import SwiftUI

struct IslandNotification: Equatable {
    let appName: String
    let bundleID: String?
    let title: String
    let body: String
}

private struct VisibleBanner {
    let element: AXUIElement
    let notification: IslandNotification
}

final class NotificationBanners: ObservableObject {
    @Published private(set) var hasPermission = AccessibilityPermission.isGranted
    var onBanner: ((IslandNotification, @escaping () -> Void) -> Void)?

    private let queue = DispatchQueue(label: "org.musicisland.notification-banners", qos: .utility)
    private var timer: Timer?
    private var session: UUID?
    private var scanning = false
    private var dismissalWork: DispatchWorkItem?

    // Accessed only on the polling queue. A new session starts with a baseline.
    private var scannedSession: UUID?
    private var visibleBanners: [VisibleBanner] = []

    func start() {
        guard timer == nil else { return }
        session = UUID()
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in self?.poll() }
        timer.tolerance = 0.1
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        poll()
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        session = nil
        cancelDismissal()
        queue.async { [weak self] in
            self?.visibleBanners.removeAll()
            self?.scannedSession = nil
        }
    }

    private func poll() {
        let granted = AccessibilityPermission.isGranted
        if hasPermission != granted {
            hasPermission = granted
            session = UUID()
            cancelDismissal()
        }
        guard granted, !scanning, let session else { return }
        scanning = true
        queue.async { [weak self] in
            guard let self else { return }
            let banner = self.scan(session: session)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.scanning = false
                if self.session == session, let banner {
                    self.onBanner?(banner.notification) { [weak self] in
                        guard let self, self.session == session, AccessibilityPermission.isGranted else { return }
                        self.cancelDismissal()
                        let dismiss = DispatchWorkItem { BannerReader.dismiss(banner) }
                        self.dismissalWork = dismiss
                        self.queue.async(execute: dismiss)
                    }
                }
            }
        }
    }

    private func cancelDismissal() {
        dismissalWork?.cancel()
        dismissalWork = nil
    }

    private func scan(session: UUID) -> VisibleBanner? {
        guard let banners = BannerReader.read() else { return nil }
        defer {
            scannedSession = session
            visibleBanners = banners
        }
        guard scannedSession == session else { return nil }

        var previous = visibleBanners
        var newBanners: [VisibleBanner] = []
        for banner in banners {
            if let index = previous.firstIndex(where: { CFEqual($0.element, banner.element) && $0.notification == banner.notification }) {
                previous.remove(at: index)
            } else {
                newBanners.append(banner)
            }
        }
        // macOS can recreate the element while moving an existing banner into a stack.
        return newBanners.first { banner in
            guard let index = previous.firstIndex(where: { $0.notification == banner.notification }) else { return true }
            previous.remove(at: index)
            return false
        }
    }
}

private enum BannerReader {
    private static let individualSubroles: Set<String> = ["AXNotificationCenterBanner", "AXNotificationCenterAlert"]
    private static let stackSubroles: Set<String> = ["AXNotificationCenterBannerStack", "AXNotificationCenterAlertStack"]
    private static let closeName: String = {
        guard #available(macOS 15.4, *),
              let bundle = Bundle(path: "/System/Library/CoreServices/NotificationCenter.app") else { return "Close" }
        return bundle.localizedString(forKey: "Close", value: "Close", table: nil,
                                      localizations: Locale.preferredLanguages.map(Locale.Language.init(identifier:)))
    }()

    static func dismiss(_ banner: VisibleBanner) {
        // The tree can change between displaying the island and closing the system banner.
        guard let live = read()?.first(where: {
            CFEqual($0.element, banner.element) && $0.notification == banner.notification
        }), individualSubroles.contains(text(live.element, kAXSubroleAttribute)) else { return }

        AXUIElementSetMessagingTimeout(live.element, 0.15)
        var rawActions: CFArray?
        guard AXUIElementCopyActionNames(live.element, &rawActions) == .success,
              let actions = rawActions as? [String],
              let close = actions.first(where: isCloseAction) else { return }
        AXUIElementPerformAction(live.element, close as CFString)
    }

    private static func isCloseAction(_ action: String) -> Bool {
        let name = action.prefix { !$0.isNewline }
        return name == "Name:\(closeName)" || name == "Name:Close"
    }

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
            : [fields["subtitle"], fields["body"]].compactMap { $0 }.joined(separator: "\n")
        guard !title.isEmpty || !body.isEmpty else { return nil }

        let group = text(banner, "AXStackingIdentifier")
        let bundleID = group.range(of: "bundleIdentifier=").flatMap { range -> String? in
            let id = group[range.upperBound...].prefix { $0.isASCII && ($0.isLetter || $0.isNumber || ".-_".contains($0)) }
            return id.isEmpty ? nil : String(id)
        }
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

struct IslandNotificationView: View {
    let notification: IslandNotification

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Group {
                if let icon { Image(nsImage: icon).resizable().scaledToFit() }
                else { Image(systemName: "bell.fill").font(.system(size: 17)).foregroundStyle(.white.opacity(0.85)) }
            }
            .frame(width: 32, height: 32)
            .background(.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 7))
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline) {
                    Text(notification.title.isEmpty ? appName : notification.title)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                    Spacer(minLength: 6)
                    Text("刚刚").font(.system(size: 10)).foregroundStyle(.white.opacity(0.55)).fixedSize()
                }
                if !notification.body.isEmpty {
                    Text(notification.body.split(whereSeparator: \.isNewline).joined(separator: " "))
                        .font(.system(size: 12))
                        .foregroundStyle(.white.opacity(0.85))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .accessibilityLabel(notification.body)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var appName: String { notification.appName.isEmpty ? "通知" : notification.appName }

    private var icon: NSImage? {
        guard let id = notification.bundleID,
              let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else { return nil }
        return NSWorkspace.shared.icon(forFile: url.path)
    }
}
