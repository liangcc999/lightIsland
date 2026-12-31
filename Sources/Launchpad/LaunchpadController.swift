import AppKit
import Metal

final class LaunchpadPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            NotificationCenter.default.post(name: .qlaunchpadDismiss, object: nil)
            return
        }
        if event.modifierFlags.contains(.command), event.keyCode == 43 {
            NotificationCenter.default.post(name: .qlaunchpadOpenSettings, object: nil)
            return
        }
        super.keyDown(with: event)
    }

}

extension Notification.Name {
    static let qlaunchpadOpenSettings = Notification.Name("QLaunchpadOpenSettings")
}

@MainActor
final class LaunchpadController: NSObject, NSWindowDelegate {
    let store = AppStore()
    var onOpenSettings: (() -> Void)?
    var canShow: () -> Bool = { true }

    private var launchpadPanel: LaunchpadPanel!
    private var containerView: LaunchpadContainerView!
    private var localHotKeyMonitor: Any?
    private var isAnimating = false
    private var isInteractiveOpening = false
    private var isInteractiveDismissing = false
    private var isInteractiveFinishing = false
    private var interactiveTakeoverBaseProgress: CGFloat?
    private var presentationGeneration: UInt = 0
    private var activeAnimationStyle: LaunchpadAnimationStyle = .fly
    func start() {
        installHotKey()
        installTrackpadGesture()

        let notifications = NotificationCenter.default
        notifications.addObserver(self, selector: #selector(dismissRequested(_:)), name: .qlaunchpadDismiss, object: nil)
        notifications.addObserver(self, selector: #selector(openSettings), name: .qlaunchpadOpenSettings, object: nil)
        notifications.addObserver(self, selector: #selector(screensChanged), name: NSApplication.didChangeScreenParametersNotification, object: nil)
        notifications.addObserver(self, selector: #selector(backgroundChanged), name: .qlaunchpadBackgroundChanged, object: nil)
        notifications.addObserver(self, selector: #selector(gridLayoutChanged), name: .qlaunchpadGridLayoutChanged, object: nil)
        notifications.addObserver(self, selector: #selector(trackpadGestureChanged), name: .qlaunchpadTrackpadGestureChanged, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(systemDidWake), name: NSWorkspace.didWakeNotification, object: nil
        )
    }

    func stop() {
        LaunchpadHotKeyCenter.shared.uninstall()
        LaunchpadTrackpadGestureCenter.shared.uninstall()
        if let localHotKeyMonitor {
            NSEvent.removeMonitor(localHotKeyMonitor)
            self.localHotKeyMonitor = nil
        }
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        NotificationCenter.default.removeObserver(self)
    }

    func loadSettings() {
        store.loadIfNeeded()
    }

    func show() {
        guard launchpadPanel?.isVisible != true else { return }
        showLaunchpad()
    }

    func hideImmediately() {
        guard launchpadPanel?.isVisible == true else { return }
        presentationGeneration &+= 1
        completeDismissal(generation: presentationGeneration)
    }

    private var currentTargetScreen: NSScreen? {
        let mouseLocation = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(mouseLocation, $0.frame, false) }
            ?? NSScreen.main
            ?? NSScreen.screens.first
    }

    @objc private func screensChanged() {
        guard let panel = launchpadPanel, panel.isVisible,
              let screen = panel.screen ?? currentTargetScreen else { return }
        panel.setFrame(screen.frame, display: true)
    }

    private func preparePanel(on screen: NSScreen) -> Bool {
        guard canShow() else { return false }
        if launchpadPanel == nil {
            guard MTLCreateSystemDefaultDevice() != nil else { return false }
            buildLaunchpadPanel(on: screen)
            store.loadIfNeeded()
        }
        return true
    }

    private func buildLaunchpadPanel(on screen: NSScreen) {
        let panel = LaunchpadPanel(
            contentRect: screen.frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .screenSaver + 1
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.alphaValue = 0
        panel.animationBehavior = .utilityWindow
        panel.delegate = self

        let container = LaunchpadContainerView(store: store)
        panel.contentView = container
        containerView = container
        launchpadPanel = panel
        installContainerGestures()
    }

    func windowDidResignKey(_ notification: Notification) {
        guard notification.object as? NSWindow === launchpadPanel else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.launchpadPanel.isVisible, !self.launchpadPanel.isKeyWindow,
                  self.launchpadPanel.attachedSheet == nil,
                  NSApp.keyWindow?.sheetParent !== self.launchpadPanel else { return }
            self.hideImmediately()
        }
    }

    private func installHotKey() {
        let center = LaunchpadHotKeyCenter.shared
        center.onPressed = { [weak self] in
            self?.toggleLaunchpad()
        }
        center.install()
        installLaunchpadKeyMonitor()
    }

    private func installTrackpadGesture() {
        let center = LaunchpadTrackpadGestureCenter.shared
        center.onInteractiveEvent = { [weak self] event in
            guard let self else { return }
            switch event {
            case .began(let isOpening):
                if self.isInteractiveFinishing {
                    self.interruptInteractiveFinishing()
                } else if self.isAnimating {
                    return
                }

                if isOpening {
                    if self.store.presentation != .visible {
                        self.beginInteractiveOpen()
                    }
                } else {
                    if self.store.presentation == .visible || self.launchpadPanel?.isVisible == true {
                        self.beginInteractiveDismiss()
                    }
                }
            case .changed(let isOpening, let progress):
                if isOpening {
                    if !self.isInteractiveOpening && !self.isInteractiveDismissing && self.store.presentation != .visible {
                        if self.isInteractiveFinishing {
                            self.interruptInteractiveFinishing()
                        }
                        if !self.isAnimating {
                            self.beginInteractiveOpen()
                        }
                    }
                    if self.isInteractiveOpening {
                        let base = self.interactiveTakeoverBaseProgress ?? 0.0
                        let p = max(0, min(1, base + progress * (1.0 - base)))
                        self.containerView.setInteractivePresentationProgress(p)
                    }
                } else {
                    if !self.isInteractiveOpening && !self.isInteractiveDismissing && (self.store.presentation == .visible || self.launchpadPanel?.isVisible == true) {
                        if self.isInteractiveFinishing {
                            self.interruptInteractiveFinishing()
                        }
                        if !self.isAnimating {
                            self.beginInteractiveDismiss()
                        }
                    }
                    if self.isInteractiveDismissing {
                        let base = self.interactiveTakeoverBaseProgress ?? 1.0
                        let p = max(0, min(1, base * (1.0 - progress)))
                        self.containerView.setInteractivePresentationProgress(p)
                    }
                }
            case .ended(let isOpening, let completed):
                if isOpening {
                    if self.isInteractiveOpening {
                        self.finishInteractivePresentation(to: completed ? 1.0 : 0.0)
                    }
                } else {
                    if self.isInteractiveDismissing {
                        self.finishInteractivePresentation(to: completed ? 0.0 : 1.0)
                    }
                }
            case .cancelled(let isOpening):
                if isOpening {
                    if self.isInteractiveOpening {
                        self.finishInteractivePresentation(to: 0.0)
                    }
                } else {
                    if self.isInteractiveDismissing {
                        self.finishInteractivePresentation(to: 1.0)
                    }
                }
            }
        }
        center.onPinchIn = { [weak self] in
            guard let self else { return }
            if self.isInteractiveFinishing {
                self.interruptInteractiveFinishing()
            } else if self.isAnimating {
                return
            }
            if !self.store.isPresented && self.launchpadPanel?.isVisible != true {
                self.showLaunchpad()
            }
        }
        center.onPinchOut = { [weak self] in
            guard let self else { return }
            if self.store.presentation == .dismissing {
                return
            }
            if self.isInteractiveFinishing {
                self.interruptInteractiveFinishing()
            } else if self.isAnimating {
                return
            }
            if self.store.isPresented || self.launchpadPanel?.isVisible == true {
                self.dismissLaunchpad()
            }
        }
        center.install()
    }

    private func installContainerGestures() {
        containerView.onInteractiveDismissProgress = { [weak self] progress in
            guard let self else { return }
            guard !self.isAnimating else { return }
            if !self.isInteractiveDismissing {
                self.beginInteractiveDismiss()
            }
            self.containerView.setInteractivePresentationProgress(progress)
        }

        containerView.onInteractiveDismissEnd = { [weak self] completed in
            guard let self else { return }
            self.finishInteractivePresentation(to: completed ? 0.0 : 1.0)
        }
    }

    @objc private func trackpadGestureChanged() {
        if !TrackpadGesturePreferences.isEnabled {
            if isInteractiveOpening { finishInteractivePresentation(to: 0) }
            if isInteractiveDismissing { finishInteractivePresentation(to: 1) }
        }
        LaunchpadTrackpadGestureCenter.shared.reloadPreference()
    }

    @objc private func systemDidWake() {
        hideImmediately()
        LaunchpadTrackpadGestureCenter.shared.reloadPreference()
    }

    /// In-panel navigation only. The toggle shortcut is a Carbon system hotkey.
    private func installLaunchpadKeyMonitor() {
        localHotKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            guard self.launchpadPanel?.isVisible == true else { return event }
            // A sheet or Settings window may be key while Launchpad remains
            // visible. Let that window handle Return/arrows normally.
            guard self.launchpadPanel.isKeyWindow else { return event }

            // Do not steal arrows/Return while an IME candidate window is active.
            if let editor = self.launchpadPanel.firstResponder as? NSTextView,
               editor.hasMarkedText() {
                return event
            }
            if !modifiers.intersection([.command, .control, .option]).isEmpty {
                return event
            }

            // Typing an ASCII letter or number anywhere on the launchpad starts
            // a search. Commit the first character before requesting focus so it
            // cannot be lost while SwiftUI installs the native field editor.
            // A folder replaces the search field with its title — do not steal
            // those keys back into search.
            if self.store.openedFolderID == nil,
               !(self.launchpadPanel.firstResponder is NSTextView),
               let characters = self.searchCharacters(from: event) {
                self.store.updateSearch(self.store.searchText + characters)
                NotificationCenter.default.post(name: .qlaunchpadFocusSearch, object: nil)
                return nil
            }

            switch event.keyCode {
            case 53: // Escape
                if self.store.openedFolderID != nil {
                    self.store.exitFolder()
                    return nil
                }
                self.dismissLaunchpad()
                return nil
            case 123: // Left
                self.store.moveKeyboardFocus(.left)
                return nil
            case 124: // Right
                self.store.moveKeyboardFocus(.right)
                return nil
            case 125: // Down
                self.store.moveKeyboardFocus(.down)
                return nil
            case 126: // Up
                self.store.moveKeyboardFocus(.up)
                return nil
            case 36, 76: // Return / keypad Enter
                switch self.store.focusedItem {
                case .app(let app):
                    self.openAppFromLaunchpad(app)
                    return nil
                case .folder(let folder):
                    self.store.enterFolder(folder.id)
                    return nil
                case nil:
                    break
                }
            default:
                break
            }
            return event
        }
    }

    private func searchCharacters(from event: NSEvent) -> String? {
        guard let characters = event.characters, !characters.isEmpty else { return nil }
        let isASCIIAlphaNumeric = characters.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 48 && scalar.value <= 57)
                || (scalar.value >= 65 && scalar.value <= 90)
                || (scalar.value >= 97 && scalar.value <= 122)
        }
        return isASCIIAlphaNumeric ? characters : nil
    }

    private func openAppFromLaunchpad(_ app: AppInfo) {
        beginDismissal(openingAppID: app.id)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            QLaunchAppLauncher.open(app)
        }
    }

    @objc private func backgroundChanged() {
        containerView?.background.reloadForPreferenceChange()
    }

    @objc private func gridLayoutChanged() {
        store.applyGridLayoutChange()
    }

    @objc private func toggleLaunchpad() {
        guard canShow() else { return }
        if isInteractiveFinishing {
            interruptInteractiveFinishing()
        }
        if store.presentation == .dismissing {
            return
        }
        if isAnimating {
            return
        }
        if store.isPresented || launchpadPanel?.isVisible == true {
            dismissLaunchpad()
        } else {
            showLaunchpad()
        }
    }

    // MARK: - Interactive Trackpad Presentation

    private func interruptInteractiveFinishing() {
        guard isInteractiveFinishing else { return }
        interactiveTakeoverBaseProgress = store.presentationProgress
        presentationGeneration &+= 1
        containerView.cancelInteractiveFinishing()
        isInteractiveFinishing = false
        isAnimating = false
        isInteractiveOpening = false
        isInteractiveDismissing = false
    }

    private func beginInteractiveOpen() {
        guard !isAnimating, !isInteractiveOpening, !isInteractiveDismissing else { return }
        guard store.presentation != .visible else { return }
        guard let screen = currentTargetScreen, preparePanel(on: screen) else { return }

        let animationStyle = LaunchpadAnimationStyle.fly
        activeAnimationStyle = animationStyle
        isInteractiveOpening = true
        presentationGeneration &+= 1
        let baseProgress = interactiveTakeoverBaseProgress ?? 0.0
        store.beginPresenting()
        store.presentationProgress = baseProgress

        launchpadPanel.setFrame(screen.frame, display: false)
        launchpadPanel.animationBehavior = .none
        containerView.prepareForInteractiveShow(on: screen, style: animationStyle, initialProgress: baseProgress)

        launchpadPanel.alphaValue = 1
        NSApp.activate(ignoringOtherApps: true)
        launchpadPanel.orderFrontRegardless()
        launchpadPanel.makeKey()
        containerView.setInteractivePresentationProgress(baseProgress)
    }

    private func beginInteractiveDismiss() {
        guard !isAnimating, !isInteractiveOpening, !isInteractiveDismissing else { return }
        guard store.presentation == .visible || launchpadPanel?.isVisible == true else { return }

        let animationStyle = LaunchpadAnimationStyle.fly
        activeAnimationStyle = animationStyle
        containerView.prepareForInteractiveDismiss(style: animationStyle)

        isInteractiveDismissing = true
        presentationGeneration &+= 1
        store.beginDismissing()
    }

    private func finishInteractivePresentation(to target: CGFloat) {
        guard isInteractiveOpening || isInteractiveDismissing else { return }
        interactiveTakeoverBaseProgress = nil
        isInteractiveOpening = false
        isInteractiveDismissing = false
        isInteractiveFinishing = true
        isAnimating = true
        let generation = presentationGeneration
        let currentProgress = store.presentationProgress
        if target <= 0.001 {
            store.beginDismissing()
        } else {
            store.beginPresenting()
            store.presentationProgress = currentProgress
        }
        let distance = abs(target - currentProgress)
        let duration = max(0.12, min(0.30, CFTimeInterval(distance * 0.32)))

        containerView.animateInteractivePresentation(
            from: currentProgress,
            to: target,
            duration: duration
        ) { [weak self] in
            guard let self, self.presentationGeneration == generation else { return }
            self.isInteractiveFinishing = false
            self.isAnimating = false
            if target >= 0.999 {
                guard NSApp.isActive else {
                    self.completeDismissal(generation: generation)
                    return
                }
                self.store.markVisible()
                LaunchpadTrackpadGestureCenter.shared.isLaunchpadPresented = true
                self.containerView.showWallpaperImmediately()
                self.containerView.setInteractivePresentationProgress(1.0)
                NSApp.activate(ignoringOtherApps: true)
                self.launchpadPanel.makeKey()
            } else {
                self.completeDismissal(generation: generation)
            }
        }
    }

    // MARK: - Show / hide with correct fade

    private func showLaunchpad() {
        if isInteractiveFinishing {
            interruptInteractiveFinishing()
        }
        interactiveTakeoverBaseProgress = nil

        guard !isAnimating else { return }
        guard let screen = currentTargetScreen, preparePanel(on: screen) else { return }

        isAnimating = true
        presentationGeneration &+= 1
        let generation = presentationGeneration
        let animationStyle = LaunchpadAnimationStyle.fly
        activeAnimationStyle = animationStyle

        store.beginPresenting()
        LaunchpadTrackpadGestureCenter.shared.isLaunchpadPresented = true
        containerView.metal.beginPresentationHold()

        launchpadPanel.setFrame(screen.frame, display: false)
        launchpadPanel.animationBehavior = .none
        containerView.prepareForShow(on: screen, animationStyle: animationStyle)

        launchpadPanel.alphaValue = 1
        launchpadPanel.orderFrontRegardless()
        if animationStyle == .none {
            containerView.showWallpaperImmediately()
        }
        NSApp.activate(ignoringOtherApps: true)
        launchpadPanel.makeKey()

        containerView.metal.submitFirstPresentationFrame(style: animationStyle) { [weak self] in
            self?.beginContentPresentation(
                generation: generation,
                animationStyle: animationStyle
            )
        }
    }

    private func beginContentPresentation(
        generation: UInt,
        animationStyle: LaunchpadAnimationStyle
    ) {
        guard generation == presentationGeneration,
              store.presentation == .presenting,
              launchpadPanel.isVisible else { return }

        if animationStyle != .none {
            containerView.animateWallpaperIn(duration: animationStyle.duration)
        }

        // The GPU has replaced any retained drawable with this presentation's
        // transparent start frame, so revealing Metal cannot flash old icons.
        containerView.revealPrimedMetalContent()

        NotificationCenter.default.post(
            name: .qlaunchpadPresentationChanged,
            object: nil,
            userInfo: [
                "showing": true,
                "animationStyle": animationStyle.rawValue
            ]
        )
        // Refresh the catalog after the open animation if needed. The first-page bake
        // already waited for the initial scan so this pass does not block UI.
        DispatchQueue.main.asyncAfter(deadline: .now() + animationStyle.duration) { [weak self] in
            guard let self,
                  generation == self.presentationGeneration,
                  self.store.isPresented,
                  self.launchpadPanel.isVisible else { return }
            self.store.loadIfNeeded()
        }
        isAnimating = false
    }

    @objc private func dismissLaunchpad() {
        beginDismissal(openingAppID: nil)
    }

    @objc private func dismissRequested(_ note: Notification) {
        beginDismissal(openingAppID: note.userInfo?["openingAppID"] as? String)
    }

    private func beginDismissal(openingAppID: String?) {
        guard let launchpadPanel else { return }
        // Ignore when already dismissed or mid-dismiss.
        if store.presentation == .dismissing || store.presentation == .hidden {
            if !isAnimating && !isInteractiveFinishing && launchpadPanel.isVisible {
                completeDismissal(generation: presentationGeneration)
            }
            return
        }
        if isInteractiveFinishing {
            interruptInteractiveFinishing()
        }
        interactiveTakeoverBaseProgress = nil
        guard !isAnimating else { return }
        guard store.isPresented || launchpadPanel.isVisible else {
            return
        }

        isInteractiveFinishing = false
        isInteractiveOpening = false
        isInteractiveDismissing = false
        isAnimating = true
        presentationGeneration &+= 1
        let generation = presentationGeneration
        let animationStyle = activeAnimationStyle
        let dismissalDuration = animationStyle.dismissalDuration
            * CFTimeInterval(store.presentationProgress)
        store.beginDismissing()

        var presentationInfo: [String: Any] = [
            "showing": false,
            "animationStyle": animationStyle.rawValue,
            "effectiveDuration": dismissalDuration
        ]
        if let openingAppID {
            presentationInfo["openingAppID"] = openingAppID
        }
        NotificationCenter.default.post(
            name: .qlaunchpadPresentationChanged,
            object: nil,
            userInfo: presentationInfo
        )

        if dismissalDuration <= 0.0001 {
            completeDismissal(generation: generation)
        } else if animationStyle == .fade {
            // Fade the composited panel as one surface so wallpaper, Metal
            // icons, labels and SwiftUI chrome disappear in exact sync.
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = dismissalDuration
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                context.allowsImplicitAnimation = true
                launchpadPanel.animator().alphaValue = 0
            }, completionHandler: { [weak self] in
                Task { @MainActor in
                    self?.completeDismissal(generation: generation)
                }
            })
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + dismissalDuration + 0.02) {
                self.completeDismissal(generation: generation)
            }
        }
    }

    private func completeDismissal(generation: UInt) {
        guard generation == presentationGeneration else { return }
        interactiveTakeoverBaseProgress = nil
        containerView.hideImmediately()
        launchpadPanel.animationBehavior = .none
        launchpadPanel.alphaValue = 0
        launchpadPanel.orderOut(nil)
        containerView.metal.releaseDrawables()
        containerView.background.refreshAfterHide()
        store.markHidden()
        LaunchpadTrackpadGestureCenter.shared.isLaunchpadPresented = false
        isAnimating = false
        isInteractiveFinishing = false
        isInteractiveOpening = false
        isInteractiveDismissing = false
    }

    @objc private func openSettings() {
        hideImmediately()
        onOpenSettings?()
    }
}
