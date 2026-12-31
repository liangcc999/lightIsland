import AppKit

final class AppIconSource: @unchecked Sendable {
    static let shared = AppIconSource()

    private init() {}

    func image(for app: AppInfo) -> NSImage {
        let source = NSWorkspace.shared.icon(forFile: app.url.path)
        return (source.copy() as? NSImage) ?? source
    }
}
