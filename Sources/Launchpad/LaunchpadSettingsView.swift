import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct LaunchpadSettingsView: View {
    private enum Section: String, CaseIterable {
        case appearance, layout, shortcuts, applications

        var title: String { L10n.tr("settings.tab.\(rawValue)") }
    }

    @ObservedObject var store: AppStore
    @ObservedObject private var language = LocalizationManager.shared
    @State private var section: Section = .appearance
    var show: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("启动台")
                    .font(.headline)
                Spacer()
                Button(L10n.tr("lightIsland.launchpad.open"), action: show)
            }
            .padding(.horizontal, 24)
            .padding(.top, 16)
            .padding(.bottom, 12)

            Picker(L10n.tr("lightIsland.launchpad.sections"), selection: $section) {
                ForEach(Section.allCases, id: \.self) { section in
                    Text(section.title).tag(section)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .padding(.horizontal, 24)
            .padding(.bottom, 12)

            Divider()

            Group {
                switch section {
                case .appearance: AppearanceSettingsView()
                case .layout: LayoutSettingsView(store: store)
                case .shortcuts: ShortcutsSettingsView()
                case .applications: ApplicationSettingsView(store: store)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .environment(\.locale, language.locale)
    }
}

private struct AppearanceSettingsView: View {
    @AppStorage(LaunchpadBackgroundPreferences.modeKey)
    private var backgroundMode = LaunchpadBackgroundMode.defaultMode.rawValue
    @AppStorage(LaunchpadBackgroundPreferences.customImagePathKey)
    private var customBackgroundPath = ""
    @AppStorage(LaunchpadBackgroundPreferences.blurAmountKey)
    private var backgroundBlurAmount = LaunchpadBackgroundPreferences.defaultBlurAmount
    var body: some View {
        Form {
            Section(L10n.tr("settings.section.background")) {
                Picker(selection: $backgroundMode) {
                    ForEach(LaunchpadBackgroundMode.allCases) { mode in
                        Text(mode.title).tag(mode.rawValue)
                    }
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L10n.tr("settings.background.mode"))
                        if let mode = LaunchpadBackgroundMode(rawValue: backgroundMode) {
                            Text(mode.detail)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .onChange(of: backgroundMode) { _, _ in
                    notifyBackgroundChanged()
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(L10n.tr("settings.background.blur"))
                        Spacer()
                        Text(backgroundBlurAmount.formatted(.number.precision(.fractionLength(0))))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    Slider(
                        value: $backgroundBlurAmount,
                        in: LaunchpadBackgroundPreferences.minimumBlurAmount...LaunchpadBackgroundPreferences.maximumBlurAmount
                    )
                    .onChange(of: backgroundBlurAmount) { _, _ in
                        notifyBackgroundChanged()
                    }
                    Text(L10n.tr("settings.background.blur.detail"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if LaunchpadBackgroundMode(rawValue: backgroundMode) == .custom {
                    HStack(alignment: .top, spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(customBackgroundName)
                            Text(L10n.tr("settings.background.custom.instructions"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer()
                        Button(L10n.tr("common.choose")) {
                            chooseCustomBackground()
                        }
                        .buttonStyle(.bordered)
                    }

                    if customBackgroundPath.isEmpty {
                        Text(L10n.tr("settings.background.custom.missing"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else if !FileManager.default.fileExists(atPath: customBackgroundPath) {
                        Text(L10n.tr("settings.background.custom.unavailable"))
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private func notifyBackgroundChanged() {
        NotificationCenter.default.post(name: .qlaunchpadBackgroundChanged, object: nil)
    }

    private var customBackgroundName: String {
        guard !customBackgroundPath.isEmpty else {
            return L10n.tr("settings.background.custom.choose")
        }
        return URL(fileURLWithPath: customBackgroundPath).lastPathComponent
    }

    private func chooseCustomBackground() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false

        let completionHandler: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url else { return }
            Self.applyCustomBackground(at: url)
        }

        if let window = NSApp.keyWindow ?? NSApp.mainWindow {
            panel.beginSheetModal(for: window, completionHandler: completionHandler)
        } else if panel.runModal() == .OK, let url = panel.url {
            Self.applyCustomBackground(at: url)
        }
    }

    private static func applyCustomBackground(at url: URL) {
        let modeWasCustom = LaunchpadBackgroundPreferences.mode == .custom
        UserDefaults.standard.set(
            url.path,
            forKey: LaunchpadBackgroundPreferences.customImagePathKey
        )
        UserDefaults.standard.set(
            LaunchpadBackgroundMode.custom.rawValue,
            forKey: LaunchpadBackgroundPreferences.modeKey
        )
        if modeWasCustom {
            NotificationCenter.default.post(name: .qlaunchpadBackgroundChanged, object: nil)
        }
    }
}

private struct LayoutSettingsView: View {
    @ObservedObject var store: AppStore
    @AppStorage("showLabels") private var showLabels = true
    @AppStorage(IconSizeTier.defaultsKey)
    private var iconSizeTier = IconSizeTier.defaultTier.rawValue
    @State private var importStatusMessage: String?

    var body: some View {
        Form {
            Section(L10n.tr("settings.section.gridAndDisplay")) {
                LabeledContent(L10n.tr("settings.layout"), value: GridLayoutPreset.current.title)

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(L10n.tr("settings.iconSize"))
                        Spacer()
                        Text(IconSizeTier(rawValue: iconSizeTier)?.localizedTitle ?? "")
                            .foregroundStyle(.secondary)
                    }
                    Slider(
                        value: Binding(
                            get: { Double(IconSizeTier.current.rawValue) },
                            set: { newValue in
                                let target = Int(newValue.rounded())
                                if iconSizeTier != target {
                                    iconSizeTier = target
                                    NotificationCenter.default.post(name: .qlaunchpadGridLayoutChanged, object: nil)
                                }
                            }
                        ),
                        in: Double(IconSizeTier.extraSmall.rawValue)...Double(IconSizeTier.extraLarge.rawValue),
                        step: 1
                    ) {
                        Text(L10n.tr("settings.iconSize"))
                    } minimumValueLabel: {
                        Text("64 pt")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    } maximumValueLabel: {
                        Text("192 pt")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .labelsHidden()
                    Text(L10n.tr("settings.iconSize.detail"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Toggle(L10n.tr("settings.showAppNames"), isOn: $showLabels)
                    .toggleStyle(.switch)
            }

            Section(L10n.tr("settings.section.importExport")) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L10n.tr("settings.layoutFile"))
                        Text(L10n.tr("settings.layoutFile.detail"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(L10n.tr("common.export")) { exportLayoutFile() }
                        .buttonStyle(.bordered)
                        .disabled(store.isLoading || store.apps.isEmpty)
                    Button(L10n.tr("common.import")) { importLayoutFile() }
                        .buttonStyle(.bordered)
                        .disabled(store.isLoading || store.apps.isEmpty)
                }

                if let importStatusMessage {
                    Text(importStatusMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
    }

    private func exportLayoutFile() {
        guard !store.isLoading, !store.apps.isEmpty else { return }
        let panel = NSSavePanel()
        panel.title = L10n.tr("layout.export.title")
        panel.nameFieldStringValue = "LightIsland-layout.json"
        panel.allowedContentTypes = [.json]
        panel.canCreateDirectories = true
        presentSettingsFilePanel(panel) { url, window in
            guard let url else { return }
            do {
                let data = try LaunchpadLayoutDocument.makeEncoder(pretty: true).encode(store.exportLayout())
                try data.write(to: url, options: .atomic)
            } catch {
                presentSettingsAlert(title: L10n.tr("error.layout.export"), message: layoutErrorMessage(error), in: window)
            }
        }
    }

    private func importLayoutFile() {
        guard !store.isLoading, !store.apps.isEmpty else { return }
        importStatusMessage = nil
        let panel = NSOpenPanel()
        panel.title = L10n.tr("layout.import.title")
        panel.prompt = L10n.tr("common.open")
        panel.allowedContentTypes = [.json]
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        presentSettingsFilePanel(panel) { url, window in
            guard let url else { return }

            let document: LaunchpadLayoutDocument
            do {
                let data = try Data(contentsOf: url)
                try LaunchpadLayoutImporter.validateJSONSize(data)
                document = try LaunchpadLayoutDocument.makeDecoder().decode(
                    LaunchpadLayoutDocument.self,
                    from: data
                )
                try LaunchpadLayoutImporter.validate(document)
            } catch {
                presentSettingsAlert(title: L10n.tr("error.layout.read"), message: layoutErrorMessage(error), in: window)
                return
            }

            let alert = NSAlert()
            alert.messageText = L10n.tr("layout.import.confirm.title")
            alert.informativeText = L10n.tr("layout.import.confirm.detail", store.layoutBackupDirectory.path)
            alert.addButton(withTitle: L10n.tr("common.importPlain"))
            alert.addButton(withTitle: L10n.tr("common.cancel"))
            presentSettingsAlert(alert, in: window) { response in
                guard response == .alertFirstButtonReturn else { return }
                self.applyImportedLayout(document, in: window)
            }
        }
    }

    private func applyImportedLayout(_ document: LaunchpadLayoutDocument, in window: NSWindow?) {
        do {
            let report = try store.applyLayout(document, mode: .merge)
            importStatusMessage = L10n.tr(
                "layout.import.result",
                report.importedRootItems,
                report.skippedUnknown.count,
                report.appendedLeftover.count
            )
        } catch {
            importStatusMessage = nil
            presentSettingsAlert(title: L10n.tr("error.layout.import"), message: layoutErrorMessage(error), in: window)
        }
    }

}

private struct ShortcutsSettingsView: View {
    @AppStorage(TrackpadGesturePreferences.enabledKey)
    private var trackpadPinchEnabled = TrackpadGesturePreferences.defaultEnabled

    var body: some View {
        Form {
            Section(L10n.tr("settings.section.keyboard")) {
                HotKeyRecorderRow()
                LabeledContent(L10n.tr("settings.keyboard.close"), value: "Esc")
                LabeledContent(L10n.tr("settings.keyboard.select"), value: L10n.tr("settings.keyboard.arrows"))
                LabeledContent(L10n.tr("settings.keyboard.open"), value: "Return")
            }

            Section(L10n.tr("settings.section.trackpad")) {
                Toggle(isOn: Binding(
                    get: { trackpadPinchEnabled },
                    set: { newValue in
                        trackpadPinchEnabled = newValue
                        NotificationCenter.default.post(name: .qlaunchpadTrackpadGestureChanged, object: nil)
                    }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L10n.tr("settings.trackpadPinch"))
                        Text(L10n.tr("settings.trackpadPinch.detail"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .toggleStyle(.switch)
            }
        }
        .formStyle(.grouped)
    }
}

private struct ApplicationSettingsView: View {
    @ObservedObject var store: AppStore
    @State private var selectedSource: String?

    var body: some View {
        Form {
            Section {
                LabeledContent(L10n.tr("settings.apps.count"), value: "\(store.apps.count)")
            }

            Section(L10n.tr("settings.apps.sources")) {
                ApplicationSourceList(
                    items: sourceItems,
                    selection: $selectedSource,
                    isLoading: store.isLoading,
                    onAdd: addSource,
                    onRemove: removeSelectedSource,
                    onRescan: { store.load() },
                    onReveal: revealSource
                )
                .frame(maxWidth: .infinity)
                .fixedSize(horizontal: false, vertical: true)
            }

            Section(L10n.tr("settings.apps.hidden")) {
                Toggle(L10n.tr("settings.apps.showHidden"), isOn: $store.showHiddenAppsInSearch)
                    .toggleStyle(.switch)
            }

            Section {
                if store.hiddenApps.isEmpty {
                    VStack(spacing: 5) {
                        Text(L10n.tr("settings.apps.empty"))
                            .font(.body.weight(.medium))
                        Text(L10n.tr("settings.apps.hideHint"))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, minHeight: 90)
                } else {
                    ForEach(store.hiddenApps) { app in
                        hiddenAppRow(app)
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private var sourceItems: [ApplicationSourceItem] {
        ApplicationSourceItem.systemDefaults() + ApplicationSourceItem.custom(
            paths: store.customApplicationSourcePaths
        )
    }

    private func hiddenAppRow(_ app: AppInfo) -> some View {
        HStack(spacing: 12) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: app.url.path))
                .resizable()
                .interpolation(.high)
                .frame(width: 32, height: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text(app.name).font(.body.weight(.medium))
                Text(app.url.path)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            Button(L10n.tr("settings.apps.unhide")) { store.unhide(app) }
                .buttonStyle(.borderless)
        }
        .frame(minHeight: 44)
    }

    private func addSource() {
        let panel = NSOpenPanel()
        panel.title = L10n.tr("panel.chooseAppFolder")
        panel.prompt = L10n.tr("common.add")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        presentSettingsFilePanel(panel) { url, _ in
            guard let url else { return }
            store.addApplicationSource(url)
            selectedSource = url.standardizedFileURL.path
        }
    }

    private func removeSelectedSource() {
        guard let selectedSource,
              sourceItems.first(where: { $0.id == selectedSource })?.isRemovable == true,
              let index = store.customApplicationSourcePaths.firstIndex(of: selectedSource) else { return }
        store.removeApplicationSource(at: IndexSet(integer: index))
        self.selectedSource = nil
    }

    private func revealSource(_ item: ApplicationSourceItem) {
        let url = URL(fileURLWithPath: item.iconPath)
        guard FileManager.default.fileExists(atPath: url.path) else {
            NSSound.beep()
            return
        }
        NotificationCenter.default.post(name: .qlaunchpadDismiss, object: nil)
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }
}

private func presentSettingsAlert(title: String, message: String, in window: NSWindow?) {
    let alert = NSAlert()
    alert.messageText = title
    if !message.isEmpty {
        alert.informativeText = message
    }
    alert.addButton(withTitle: L10n.tr("common.ok"))
    presentSettingsAlert(alert, in: window)
}

private func presentSettingsAlert(
    _ alert: NSAlert,
    in window: NSWindow?,
    completion: ((NSApplication.ModalResponse) -> Void)? = nil
) {
    if let window, window.isVisible {
        alert.beginSheetModal(for: window) { response in
            DispatchQueue.main.async { completion?(response) }
        }
    } else if let completion {
        completion(alert.runModal())
    } else {
        alert.runModal()
    }
}

private func presentSettingsFilePanel(_ panel: NSSavePanel, completion: @escaping (URL?, NSWindow?) -> Void) {
    if let window = NSApp.keyWindow ?? NSApp.mainWindow {
        panel.beginSheetModal(for: window) { response in
            let url = response == .OK ? panel.url : nil
            DispatchQueue.main.async { completion(url, window) }
        }
        return
    }
    panel.level = NSWindow.Level(rawValue: Int(NSWindow.Level.screenSaver.rawValue) + 3)
    completion(panel.runModal() == .OK ? panel.url : nil, nil)
}

private func layoutErrorMessage(_ error: Error) -> String {
    guard let error = error as? LaunchpadLayoutError else {
        return error.localizedDescription
    }
    switch error {
    case .invalidKind:
        return L10n.tr("error.layout.invalidKind")
    case .unsupportedSchemaVersion:
        return L10n.tr("error.layout.unsupportedVersion")
    case .malformed(let reason):
        if reason == "application catalog is empty" {
            return L10n.tr("error.layout.catalogEmpty")
        }
        return L10n.tr("error.layout.malformed")
    case .limitExceeded(let limit):
        return L10n.tr(limit == "json" ? "error.layout.tooLarge" : "error.layout.limitExceeded")
    case .duplicateID:
        return L10n.tr("error.layout.duplicate")
    case .nestedFolder:
        return L10n.tr("error.layout.nestedFolder")
    case .itemHiddenOverlap:
        return L10n.tr("error.layout.hiddenOverlap")
    case .strictUnresolved:
        return L10n.tr("error.layout.unresolved")
    }
}


private struct HotKeyRecorderRow: View {
    @ObservedObject private var hotKeys = LaunchpadHotKeyCenter.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(L10n.tr("settings.keyboard.toggle"))
                Spacer()
                HotKeyRecorder(shortcut: hotKeys.shortcut)
                    .frame(width: 118, height: 26)
                if hotKeys.shortcut != nil {
                    Button(L10n.tr("lightIsland.launchpad.clearShortcut")) {
                        hotKeys.setShortcut(nil)
                        if hotKeys.isSuspended {
                            NSApp.keyWindow?.makeFirstResponder(nil)
                        }
                    }
                }
            }
            if hotKeys.showsRegistrationError {
                Text(L10n.tr("settings.keyboard.registerFailed"))
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            } else if hotKeys.isRegistered {
                Text(L10n.tr("settings.keyboard.detail"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

private struct HotKeyRecorder: NSViewRepresentable {
    var shortcut: LaunchpadShortcut?

    func makeNSView(context: Context) -> HotKeyRecorderButton {
        HotKeyRecorderButton()
    }

    func updateNSView(_ button: HotKeyRecorderButton, context: Context) {
        button.shortcut = shortcut
    }

    static func dismantleNSView(_ button: HotKeyRecorderButton, coordinator: ()) {
        button.endRecording()
    }
}

private final class HotKeyRecorderButton: NSButton {
    var shortcut: LaunchpadShortcut? {
        didSet { updateTitle() }
    }

    private var keyMonitor: Any?
    private var isRecording = false

    init() {
        super.init(frame: .zero)
        bezelStyle = .rounded
        target = self
        action = #selector(beginRecording)
        setAccessibilityLabel(L10n.tr("settings.keyboard.toggle"))
        updateTitle()
    }

    required init?(coder: NSCoder) { nil }

    @objc private func beginRecording() {
        guard !isRecording, let window, window.makeFirstResponder(self) else { return }
        isRecording = true
        LaunchpadHotKeyCenter.shared.setSuspended(true)
        NotificationCenter.default.addObserver(
            self, selector: #selector(endRecording), name: NSWindow.didResignKeyNotification, object: window
        )
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === self.window else { return event }
            self.record(event)
            return nil
        }
        if keyMonitor == nil {
            endRecording()
        }
        updateTitle()
    }

    private func record(_ event: NSEvent) {
        guard !event.isARepeat else { return }
        let modifiers = event.modifierFlags.intersection(LaunchpadShortcut.modifierMask)
        switch event.keyCode {
        case 53 where modifiers.isEmpty: // Escape
            endRecording()
        case 51 where modifiers.isEmpty: // Delete
            LaunchpadHotKeyCenter.shared.setShortcut(nil)
            endRecording()
        default:
            guard !modifiers.isEmpty else { return }
            LaunchpadHotKeyCenter.shared.setShortcut(LaunchpadShortcut(keyCode: event.keyCode, modifiers: modifiers))
            endRecording()
        }
    }

    @objc func endRecording() {
        guard isRecording else { return }
        isRecording = false
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
        NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
        LaunchpadHotKeyCenter.shared.setSuspended(false)
        updateTitle()
    }

    override func resignFirstResponder() -> Bool {
        endRecording()
        return super.resignFirstResponder()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow !== window { endRecording() }
        super.viewWillMove(toWindow: newWindow)
    }

    private func updateTitle() {
        title = isRecording
            ? L10n.tr("settings.keyboard.record")
            : shortcut?.displayName ?? L10n.tr("settings.keyboard.unset")
        setAccessibilityValue(title)
    }
}
