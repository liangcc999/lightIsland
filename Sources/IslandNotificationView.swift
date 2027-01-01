import SwiftUI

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
            .allowsHitTesting(false)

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
            .allowsHitTesting(false)
            Spacer().frame(width: 16)
        }
        .accessibilityElement(children: .contain)
    }

    private var appName: String { notification.appName.isEmpty ? "通知" : notification.appName }

    private var icon: NSImage? {
        guard let id = notification.bundleID,
              let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else { return nil }
        return NSWorkspace.shared.icon(forFile: url.path)
    }
}
