import ServiceManagement
import SwiftUI

final class IslandSettings: ObservableObject {
    @Published var page: IslandSettingsPage = .island
    @Published var musicEnabled: Bool {
        didSet { defaults.set(musicEnabled, forKey: Self.musicKey) }
    }
    @Published var adjustmentsEnabled: Bool {
        didSet { defaults.set(adjustmentsEnabled, forKey: Self.adjustmentsKey) }
    }
    @Published var externalBrightnessEnabled: Bool {
        didSet { defaults.set(externalBrightnessEnabled, forKey: Self.externalBrightnessKey) }
    }
    @Published var externalDisplaysEnabled: Bool {
        didSet { defaults.set(externalDisplaysEnabled, forKey: Self.externalDisplaysKey) }
    }
    @Published var notificationsEnabled: Bool {
        didSet { defaults.set(notificationsEnabled, forKey: Self.notificationsKey) }
    }
    @Published var showsMenuBarIcon: Bool {
        didSet { defaults.set(showsMenuBarIcon, forKey: Self.menuBarIconKey) }
    }
    @Published var statusOverviewEnabled: Bool {
        didSet { defaults.set(statusOverviewEnabled, forKey: Self.statusOverviewKey) }
    }
    @Published private(set) var loginItemStatus: SMAppService.Status = .notRegistered
    @Published private(set) var loginItemError: String?

    private static let musicKey = "MusicIslandEnabled"
    // The old setting defaulted to on. Ask for a fresh opt-in before installing a global event tap.
    private static let adjustmentsKey = "AdjustmentIslandOptIn"
    private static let externalBrightnessKey = "ExternalDisplayBrightnessEnabled"
    private static let externalDisplaysKey = "ExternalDisplaysIslandEnabled"
    private static let notificationsKey = "NotificationsIslandEnabled"
    private static let menuBarIconKey = "ShowsMenuBarIcon"
    private static let statusOverviewKey = "StatusOverviewEnabled"
    private static let loginItemConfiguredKey = "LoginItemConfigured"
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        defaults.register(defaults: [Self.musicKey: true, Self.adjustmentsKey: false,
                                     Self.externalBrightnessKey: true,
                                     Self.externalDisplaysKey: true, Self.notificationsKey: false, Self.menuBarIconKey: false,
                                     Self.statusOverviewKey: true])
        musicEnabled = defaults.bool(forKey: Self.musicKey)
        adjustmentsEnabled = defaults.bool(forKey: Self.adjustmentsKey)
        externalBrightnessEnabled = defaults.bool(forKey: Self.externalBrightnessKey)
        externalDisplaysEnabled = defaults.bool(forKey: Self.externalDisplaysKey)
        notificationsEnabled = defaults.bool(forKey: Self.notificationsKey)
        showsMenuBarIcon = defaults.bool(forKey: Self.menuBarIconKey)
        statusOverviewEnabled = defaults.bool(forKey: Self.statusOverviewKey)
    }

    var startsAtLogin: Bool { loginItemStatus == .enabled || loginItemStatus == .requiresApproval }

    func configureDefaultLoginItem() {
        refreshLoginItem()
        if !defaults.bool(forKey: Self.loginItemConfiguredKey) { setStartsAtLogin(true) }
    }

    func refreshLoginItem() {
        let status = SMAppService.mainApp.status
        if loginItemStatus != status {
            loginItemStatus = status
            loginItemError = nil
        }
    }

    func setStartsAtLogin(_ enabled: Bool) {
        refreshLoginItem()
        loginItemError = nil
        let service = SMAppService.mainApp
        defer { refreshLoginItem() }
        do {
            if enabled && !startsAtLogin { try service.register() }
            if !enabled && startsAtLogin { try service.unregister() }
            defaults.set(true, forKey: Self.loginItemConfiguredKey)
        } catch {
            loginItemError = enabled ? "无法添加登录项。" : "无法移除登录项。"
        }
    }
}

enum IslandSettingsPage {
    case island, menuStatus, launchpad, keyboardCleaning, application

    var title: String {
        switch self {
        case .island: "功能"
        case .menuStatus: "菜单状态"
        case .launchpad: "启动台"
        case .keyboardCleaning: "清洁键盘"
        case .application: "应用设置"
        }
    }
}

struct IslandSettingsView: View {
    @ObservedObject var settings: IslandSettings
    @ObservedObject var adjustments: SystemAdjustments
    @ObservedObject var keyboardCleaning: KeyboardCleaning
    @ObservedObject var notificationInbox: NotificationInbox
    let launchpad: LaunchpadController

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Divider()
            if settings.page == .launchpad {
                LaunchpadSettingsView(store: launchpad.store, show: launchpad.show)
                    .onAppear(perform: launchpad.loadSettings)
                    .background(Color(nsColor: .windowBackgroundColor))
            } else {
                islandSettings
            }
        }
        .frame(minWidth: 620, minHeight: 270)
    }

    private var islandSettings: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Text(settings.page.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)

                VStack(spacing: 0) {
                    switch settings.page {
                    case .island: islandRows
                    case .menuStatus: menuStatusRows
                    case .launchpad: EmptyView()
                    case .keyboardCleaning: keyboardCleaningRows
                    case .application: applicationRows
                    }
                }
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
                .overlay {
                    RoundedRectangle(cornerRadius: 12).strokeBorder(Color(nsColor: .separatorColor).opacity(0.5))
                        .allowsHitTesting(false)
                }
            }
            .frame(maxWidth: 650)
            .padding(24)
            .frame(maxWidth: .infinity)
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 8) {
            sidebarButton("灵动岛", symbol: "rectangle.topthird.inset.filled", destination: .island)
            sidebarButton("菜单状态", symbol: "gauge.with.dots.needle.50percent", destination: .menuStatus)
            sidebarButton("启动台", symbol: "square.grid.3x3", destination: .launchpad)
            sidebarButton("清洁键盘", symbol: "keyboard", destination: .keyboardCleaning)
            Spacer(minLength: 0)
            sidebarButton("应用设置", symbol: "gearshape", destination: .application)
        }
        .padding(12)
        .padding(.top, 8)
        .frame(width: 152)
        .background(Color(nsColor: .underPageBackgroundColor))
    }

    private func sidebarButton(_ title: String, symbol: String, destination: IslandSettingsPage) -> some View {
        Button {
            settings.page = destination
            if destination == .keyboardCleaning { keyboardCleaning.refreshPermission() }
            if destination == .application { settings.refreshLoginItem() }
        } label: {
            Label(title, systemImage: symbol)
                .font(.system(size: 13, weight: .semibold))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(settings.page == destination ? Color.accentColor.opacity(0.17) : .clear, in: RoundedRectangle(cornerRadius: 7))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(settings.page == destination ? .isSelected : [])
    }

    @ViewBuilder private var islandRows: some View {
        settingRow("音乐灵动岛", description: "播放音乐时，在屏幕顶部显示封面和播放控制。",
                   symbol: "music.note", tint: .indigo, isOn: $settings.musicEnabled)
        rowDivider
        settingRow("音量与内置屏亮度上岛", description: "用灵动岛替换 macOS 的音量、静音和内置屏亮度提示。",
                   symbol: "slider.horizontal.3", tint: .teal, isOn: $settings.adjustmentsEnabled)
        rowDivider
        settingRow("外接显示器亮度", description: "鼠标所在的外接屏支持 DDC/CI 时，亮度键每次调节 5%，并记住亮度。调节时在该屏幕上岛。",
                   symbol: "sun.max.fill", tint: .orange, isOn: $settings.externalBrightnessEnabled)
        if (settings.adjustmentsEnabled || settings.externalBrightnessEnabled) && !adjustments.hasHUDReplacementPermission {
            rowDivider
            permissionRow("快捷键需要辅助功能权限。", open: adjustments.requestHUDReplacement)
        }
        rowDivider
        settingRow("扩展屏上岛", description: "在扩展显示器顶部显示灵动岛。面板只在当前操作的屏幕展开。",
                   symbol: "display.2", tint: .blue, isOn: $settings.externalDisplaysEnabled)
        rowDivider
        settingRow("通知上岛", description: "显示微信、ChatGPT 和 Codex 的新通知，悬停保持展开，移开 3.5 秒后收起，点击可打开来源应用。开启桌面横幅并授予辅助功能权限时可直接监听横幅。关闭横幅后从通知数据库读取。",
                   symbol: "bell.fill", tint: .orange, isOn: $settings.notificationsEnabled)
        if settings.notificationsEnabled, let issue = notificationInbox.issue {
            rowDivider
            if issue == .permission {
                permissionRow("无法读取通知数据库。请为 LightIsland 开启完全磁盘访问权限，然后重新打开应用。") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
                        NSWorkspace.shared.open(url)
                    }
                }
            } else {
                permissionRow("系统通知数据库暂时不可用。", buttonTitle: "重新连接", open: notificationInbox.start)
            }
        }
    }


    @ViewBuilder private var keyboardCleaningRows: some View {
        settingRow("清洁键盘", description: "暂停键盘输入，触控板和鼠标仍可用。",
                   symbol: "keyboard", tint: .indigo, isOn: Binding(
                    get: { keyboardCleaning.isActive },
                    set: { enabled in
                        if enabled { keyboardCleaning.start() } else { keyboardCleaning.stop() }
                    }))
        rowDivider
        if !keyboardCleaning.hasPermission {
            permissionRow("开启清洁键盘需要辅助功能权限。", open: AccessibilityPermission.openSettings)
        } else {
            Text(keyboardCleaning.couldNotStart ? "暂时无法拦截键盘输入，请稍后重试。" : "同时按住左右 ⌘ 2 秒，或用光标关闭开关。")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, 62)
                .padding(.trailing, 16)
                .padding(.vertical, 12)
        }
    }

    @ViewBuilder private var applicationRows: some View {
        settingRow("开机自启", description: "登录 macOS 后自动启动 LightIsland。",
                   symbol: "power", tint: .green, isOn: Binding(get: { settings.startsAtLogin }, set: settings.setStartsAtLogin))
        if let message = settings.loginItemError ?? (settings.loginItemStatus == .requiresApproval ? "请在系统设置中允许 LightIsland 在登录时启动。" : nil) {
            rowDivider
            permissionRow(message, buttonTitle: "打开登录项", open: SMAppService.openSystemSettingsLoginItems)
        }
        rowDivider
        settingRow("在菜单栏显示图标", description: "隐藏后，可从灵动岛右键菜单或重新打开 LightIsland 进入设置。",
                   symbol: "menubar.rectangle", tint: .blue, isOn: $settings.showsMenuBarIcon)
    }

    private var menuStatusRows: some View {
        settingRow("菜单栏三合一状态", description: "在菜单栏查看电池、Wi‑Fi 和内存压力。悬浮显示附近网络及应用内存占用。",
                   symbol: "gauge.with.dots.needle.50percent", tint: .indigo, isOn: $settings.statusOverviewEnabled)
    }

    private var rowDivider: some View { Divider().padding(.leading, 62) }

    private func settingRow(_ title: String, description: String, symbol: String, tint: Color, isOn: Binding<Bool>) -> some View {
        Toggle(isOn: isOn) {
            HStack(spacing: 12) {
                Image(systemName: symbol)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 32, height: 32)
                    .background(tint.gradient, in: RoundedRectangle(cornerRadius: 8))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.system(size: 14, weight: .medium))
                    Text(description).font(.system(size: 12)).foregroundStyle(.secondary)
                }
                Spacer(minLength: 12)
            }
        }
        .toggleStyle(.switch)
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
    }

    private func permissionRow(_ description: String, buttonTitle: String = "打开授权设置", open: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "info.circle").accessibilityHidden(true)
            Text(description)
            Spacer(minLength: 8)
            Button(buttonTitle, action: open)
        }
        .font(.system(size: 12))
        .foregroundStyle(.secondary)
        .padding(.leading, 62)
        .padding(.trailing, 16)
        .padding(.vertical, 12)
    }
}
