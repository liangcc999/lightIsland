import AppKit
import SwiftUI
import Combine
import QuartzCore

private let islandResizeDuration = 0.32
private let adjustmentExtraHeight: CGFloat = 42
private let notificationExtraHeight: CGFloat = 64

struct PlaybackProgress {
    struct Sample: Equatable {
        let elapsed: Double
        let timestamp: Date?
    }

    private var sample: Sample?
    private var elapsed = 0.0
    private var anchor: Date?
    private var rate = 0.0

    func position(at now: Date) -> Double {
        elapsed + max(0, now.timeIntervalSince(anchor ?? now)) * rate
    }

    mutating func update(sample newSample: Sample?, playing: Bool, playbackRate: Double?, at now: Date) {
        let newRate = playing ? (playbackRate.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? 1) : 0
        if let newSample, newSample != sample,
           (newSample.timestamp ?? now) >= (sample?.timestamp ?? .distantPast) {
            // MediaRemote can report a play/pause change before refreshing the position sample.
            let resuming = rate == 0 && newRate > 0 && sample != nil
            let sampleTime = min(newSample.timestamp ?? now, now)
            elapsed = newSample.elapsed
            anchor = resuming ? now : max(anchor ?? sampleTime, sampleTime)
            sample = newSample
        } else if newRate != rate {
            elapsed = position(at: now)
            anchor = now
        }
        rate = newRate
    }
}

struct Track {
    var title = ""
    var artist = ""
    var album = ""
    var bundleID = ""
    var contentID: String?
    var playing = false
    var progress = PlaybackProgress()
    var duration: Double = 0
    var artwork: NSImage?
    var commands: Set<Int> = []
    var canSeek = false
    var hasTrack: Bool { !title.isEmpty }
    var position: Double { min(max(0, progress.position(at: .now)), max(duration, 0)) }
    func isSameItem(as other: Track) -> Bool {
        if let contentID, let otherID = other.contentID { return contentID == otherID }
        return title == other.title && artist == other.artist && album == other.album
    }
    var source: String {
        switch bundleID {
        case "com.apple.Music": return "Apple Music"
        case "com.spotify.client": return "Spotify"
        case "com.tencent.QQMusicMac": return "QQ 音乐"
        default: return "网易云音乐"
        }
    }
}

final class Player: ObservableObject {
    @Published var track = Track()
    private var process: Process?
    private var streamOutput: FileHandle?
    private var restartWork: DispatchWorkItem?
    private var buffer = Data()
    private let allowed = Set(["com.apple.Music", "com.spotify.client", "com.tencent.QQMusicMac", "com.netease.163music", "com.netease.cloudmusic", "com.netease.CloudMusic"])
    private var sourceApplication: NSRunningApplication?
    private var sourceTerminationObservation: NSKeyValueObservation?
    private let bridge = Bundle.main.resourceURL!.appendingPathComponent("mediaremote-adapter.pl").path
    private let framework = Bundle.main.privateFrameworksURL!.appendingPathComponent("MediaRemoteAdapter.framework").path
    private var monitoring = false

    func start() {
        guard !monitoring else { return }
        monitoring = true
        startStream()
    }

    private func startStream() {
        guard monitoring, process == nil else { return }
        let p = Process(); let pipe = Pipe()
        let output = pipe.fileHandleForReading
        p.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        p.arguments = [bridge, framework, "stream", "--no-diff", "--micros", "--debounce=100"]
        p.standardOutput = pipe; p.standardError = FileHandle.nullDevice
        output.readabilityHandler = { [weak self, weak p] handle in
            let data = handle.availableData
            guard !data.isEmpty else { handle.readabilityHandler = nil; return }
            DispatchQueue.main.async {
                guard let self, let p, self.process === p else { return }
                self.consume(data)
            }
        }
        p.terminationHandler = { [weak self] terminated in
            DispatchQueue.main.async {
                output.readabilityHandler = nil
                guard let self, self.process === terminated else { return }
                self.streamOutput = nil
                self.process = nil
                self.buffer.removeAll()
                var paused = self.track
                paused.playing = false
                paused.progress.update(sample: nil, playing: false, playbackRate: nil, at: .now)
                self.track = paused
                self.scheduleRestart()
            }
        }
        do {
            try p.run()
            process = p
            streamOutput = output
        } catch {
            output.readabilityHandler = nil
            scheduleRestart()
        }
    }

    private func scheduleRestart() {
        let work = DispatchWorkItem { [weak self] in self?.startStream() }
        restartWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: work)
    }

    func stop() {
        monitoring = false
        restartWork?.cancel()
        restartWork = nil
        streamOutput?.readabilityHandler = nil
        streamOutput = nil
        sourceTerminationObservation = nil
        sourceApplication = nil
        buffer.removeAll()
        let previous = process
        process = nil
        if let previous, previous.isRunning { previous.terminate() }
        track = Track()
    }
    private func observeSource(_ application: NSRunningApplication) {
        sourceApplication = application
        sourceTerminationObservation = application.observe(\.isTerminated, options: [.initial, .new]) { [weak self] application, change in
            guard change.newValue == true else { return }
            DispatchQueue.main.async {
                guard let self, self.monitoring, self.sourceApplication === application else { return }
                self.sourceTerminationObservation = nil
                self.sourceApplication = nil
                self.track = Track()
            }
        }
    }
    private func consume(_ data: Data) {
        buffer.append(data)
        while let newline = buffer.firstIndex(of: 10) {
            let line = Data(buffer[..<newline]); buffer.removeSubrange(...newline)
            guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let payload = object["payload"] as? [String: Any] else { continue }
            let id = payload["bundleIdentifier"] as? String ?? ""
            guard allowed.contains(id), let pid = payload["processIdentifier"] as? pid_t,
                  let title = payload["title"] as? String, !title.isEmpty else {
                track = Track(); continue
            }
            let sameSource = sourceApplication?.processIdentifier == pid
            if sameSource {
                guard sourceApplication?.isTerminated == false else { continue }
            } else {
                guard let application = NSRunningApplication(processIdentifier: pid), !application.isTerminated else { continue }
                observeSource(application)
            }
            var t = Track(); t.title = title; t.bundleID = id
            t.artist = payload["artist"] as? String ?? ""; t.album = payload["album"] as? String ?? ""
            t.contentID = payload["contentItemIdentifier"] as? String
            t.playing = payload["playing"] as? Bool ?? false
            t.duration = (payload["durationMicros"] as? Double ?? 0) / 1_000_000
            let timestamp = (payload["timestampEpochMicros"] as? Double).map {
                Date(timeIntervalSince1970: $0 / 1_000_000)
            }
            let sample = (payload["elapsedTimeMicros"] as? Double).map {
                PlaybackProgress.Sample(elapsed: $0 / 1_000_000, timestamp: timestamp)
            }
            if sameSource, t.isSameItem(as: track) { t.progress = track.progress }
            t.progress.update(sample: sample, playing: t.playing,
                              playbackRate: payload["playbackRate"] as? Double, at: .now)
            if let encoded = payload["artworkData"] as? String, let bytes = Data(base64Encoded: encoded) { t.artwork = NSImage(data: bytes) }
            if let commands = payload["supportedCommands"] as? [[String: Any]] {
                t.commands = Set(commands.compactMap { ($0["enabled"] as? Bool ?? false) ? ($0["id"] as? Int) : nil })
                if let seek = commands.first(where: { ($0["id"] as? Int) == 24 && ($0["enabled"] as? Bool ?? false) }) {
                    let options = seek["options"] as? [String: Any]
                    t.canSeek = options?["kMRMediaRemoteCommandInfoCanBeControlledByScrubbingKey"] as? Bool ?? true
                }
            }
            track = t
        }
        if buffer.count > 16_000_000 { buffer.removeAll() }
    }
    func openSource() {
        let id = track.bundleID
        guard !id.isEmpty else { return }
        let url = NSRunningApplication.runningApplications(withBundleIdentifier: id).first?.bundleURL
            ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: id)
        guard let url = url else { return }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.openApplication(at: url, configuration: configuration)
    }
    func send(_ command: Int) { run(["send", String(command)]) }
    func seek(_ value: Double) { guard value.isFinite, value >= 0 else { return }; run(["seek", String(Int64(value * 1_000_000))]) }
    private func run(_ arguments: [String]) {
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        p.arguments = [bridge, framework] + arguments
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        try? p.run()
    }
}

struct IslandShape: Shape {
    var topRadius: CGFloat
    var bottomRadius: CGFloat
    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(topRadius, bottomRadius) }
        set { topRadius = newValue.first; bottomRadius = newValue.second }
    }
    func path(in r: CGRect) -> Path {
        let top = min(topRadius, r.width / 4, r.height / 2)
        let bottom = min(bottomRadius, r.width / 4, r.height - top)
        var p = Path()
        p.move(to: CGPoint(x: 0, y: 0))
        p.addLine(to: CGPoint(x: r.width, y: 0))
        p.addCurve(to: CGPoint(x: r.width - top, y: top),
                   control1: CGPoint(x: r.width - top * 0.55, y: 0),
                   control2: CGPoint(x: r.width - top, y: top * 0.45))
        p.addLine(to: CGPoint(x: r.width - top, y: r.height - bottom))
        p.addQuadCurve(to: CGPoint(x: r.width - top - bottom, y: r.height),
                       control: CGPoint(x: r.width - top, y: r.height))
        p.addLine(to: CGPoint(x: top + bottom, y: r.height))
        p.addQuadCurve(to: CGPoint(x: top, y: r.height - bottom),
                       control: CGPoint(x: top, y: r.height))
        p.addLine(to: CGPoint(x: top, y: top))
        p.addCurve(to: .zero, control1: CGPoint(x: top, y: top * 0.45),
                   control2: CGPoint(x: top * 0.55, y: 0))
        p.closeSubpath(); return p
    }
}

struct MediaButton: View {
    let symbol: String
    let label: String
    let enabled: Bool
    let prominent: Bool
    let action: () -> Void
    @State private var hovering = false
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: prominent ? 16 : 14, weight: .semibold))
                .frame(width: 32, height: 32)
                .background(Color.white.opacity(hovering && enabled ? 0.23 : (prominent ? 0.14 : 0)), in: Circle())
                .scaleEffect(hovering && enabled ? 1.06 : 1)
                .animation(.easeOut(duration: 0.16), value: hovering)
        }
        .buttonStyle(.plain).disabled(!enabled).onHover { hovering = $0 }
        .pointingHandCursor(when: enabled)
        .help(label).accessibilityLabel(label)
    }
}

private extension View {
    @ViewBuilder
    func pointingHandCursor(when enabled: Bool = true) -> some View {
        if #available(macOS 15, *) {
            pointerStyle(enabled ? .link : nil)
        } else {
            overlay {
                if enabled { PointingHandCursorView().allowsHitTesting(false) }
            }
        }
    }
}

private struct PointingHandCursorView: NSViewRepresentable {
    final class CursorView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func resetCursorRects() {
            addCursorRect(visibleRect, cursor: .pointingHand)
        }
    }

    func makeNSView(context: Context) -> CursorView { CursorView() }
    func updateNSView(_ view: CursorView, context: Context) {}
}

final class IslandPresentation: ObservableObject {
    @Published var expanded = false
    @Published var idlePreview: IdleIslandTransition?
    @Published var showsAdjustment = false
    @Published var notification: IslandNotification?
}

struct IdleIslandTransition: Equatable {
    static let duration = 0.26
    let from: CGFloat
    let to: CGFloat
    let startedAt: TimeInterval
    let fadesMusicIcons: Bool

    func fraction(at time: TimeInterval) -> CGFloat {
        let progress = min(1, max(0, (time - startedAt) / Self.duration))
        let remaining = 1 - progress
        let eased = to == 0
            ? progress * progress * (3 - 2 * progress)
            : 1 - remaining * remaining * remaining
        return from + (to - from) * eased
    }
}

private struct IdleIslandPreview<Icons: View>: View {
    let transition: IdleIslandTransition
    let initialWidth: CGFloat
    let width: CGFloat
    let height: CGFloat
    @ViewBuilder let icons: () -> Icons

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var settledTransition: IdleIslandTransition?

    var body: some View {
        let settled = settledTransition == transition
        return TimelineView(.animation(paused: settled || reduceMotion)) { _ in
            let fraction = settled || reduceMotion ? transition.to : transition.fraction(at: ProcessInfo.processInfo.systemUptime)
            let opacityFraction = Double(fraction)
            let shape = IslandShape(topRadius: 0, bottomRadius: 10)
            shape.fill(Color.black)
                .frame(width: initialWidth + (width - initialWidth) * fraction, height: height)
                .overlay {
                    if transition.fadesMusicIcons {
                        icons()
                            .frame(width: width, height: height)
                            .opacity(max(0, 2 * opacityFraction - 1))
                    }
                }
                .foregroundStyle(.white)
                .clipShape(shape)
                .opacity(min(1, 8 * opacityFraction))
                .onTapGesture {}
                .accessibilityHidden(true)
        }
        .task(id: transition) {
            let remaining = transition.startedAt + IdleIslandTransition.duration - ProcessInfo.processInfo.systemUptime
            if remaining > 0 { try? await Task.sleep(for: .seconds(remaining)) }
            if !Task.isCancelled { settledTransition = transition }
        }
    }
}

struct IslandView: View {
    private enum Presentation: Equatable {
        case compact, music, adjustment, notification
    }

    @ObservedObject var player: Player
    @ObservedObject var presentationState: IslandPresentation
    @ObservedObject var adjustments: SystemAdjustments
    let notchHeight: CGFloat
    let idleInitialWidth: CGFloat
    let collapsedWidth: CGFloat
    let collapsedHeight: CGFloat
    let expandedWidth: CGFloat
    let expandedHeight: CGFloat
    let openNotification: (IslandNotification) -> Void
    let dismissNotification: () -> Void
    let openSourceAndCollapse: () -> Void
    @State private var hoveringProgress = false

    private var presentation: Presentation {
        if presentationState.showsAdjustment { return .adjustment }
        if presentationState.notification != nil { return .notification }
        return presentationState.expanded ? .music : .compact
    }

    var body: some View {
        Group {
            if presentation == .compact, let transition = presentationState.idlePreview {
                IdleIslandPreview(transition: transition, initialWidth: idleInitialWidth, width: collapsedWidth, height: collapsedHeight) {
                    collapsedContent
                }
            } else {
                islandContent
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private var islandContent: some View {
        let expanded = presentation != .compact
        let adjustmentHeight = collapsedHeight + adjustmentExtraHeight
        let notificationHeight = collapsedHeight + notificationExtraHeight
        let height = switch presentation {
        case .compact: collapsedHeight
        case .music: expandedHeight
        case .adjustment: adjustmentHeight
        case .notification: notificationHeight
        }
        let shape = IslandShape(topRadius: expanded ? 22 : 0, bottomRadius: expanded ? 22 : 10)
        return shape.fill(Color.black)
            .onTapGesture {}
            .accessibilityHidden(true)
            .frame(width: expanded ? expandedWidth : collapsedWidth, height: height)
            .overlay(alignment: .top) {
                if presentationState.showsAdjustment, let adjustment = adjustments.current {
                    AdjustmentView(adjustment: adjustment)
                        .frame(maxHeight: .infinity)
                        .padding(.horizontal, 40)
                        .padding(.top, notchHeight)
                        .frame(width: expandedWidth, height: adjustmentHeight)
                        .transition(.identity)
                } else if let notification = presentationState.notification {
                    Button { openNotification(notification) } label: {
                        IslandNotificationView(notification: notification)
                            .padding(.horizontal, 40)
                            .frame(height: notificationExtraHeight)
                            .padding(.top, collapsedHeight)
                            .frame(width: expandedWidth, height: notificationHeight, alignment: .top)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("打开来源应用")
                    .overlay(alignment: .trailing) {
                        Button(action: dismissNotification) {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                                .frame(width: 24, height: 28)
                        }
                        .buttonStyle(.plain)
                        .padding(.top, collapsedHeight)
                        .padding(.trailing, 35)
                        .help("收起通知")
                        .accessibilityLabel("收起通知")
                    }
                        .transition(.opacity)
                } else {
                    musicLayers
                }
            }
            .foregroundStyle(.white)
            .clipShape(shape)
            .animation(presentation == .adjustment ? nil : .timingCurve(0.42, 0, 0.58, 1, duration: islandResizeDuration),
                       value: presentation)
    }

    private var musicLayers: some View {
        ZStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 10) {
                if player.track.hasTrack {
                    trackContent.transition(.identity)
                } else {
                    emptyContent.transition(.identity)
                }
            }
            .padding(.horizontal, 43).padding(.top, notchHeight + 7).padding(.bottom, 12)
            .frame(width: expandedWidth, height: expandedHeight, alignment: .top)
            .opacity(presentationState.expanded ? 1 : 0)
            .animation(presentationState.expanded ? .easeInOut(duration: 0.29) : .easeOut(duration: 0.19), value: presentationState.expanded)
            .allowsHitTesting(presentationState.expanded)
            .accessibilityHidden(!presentationState.expanded)

            collapsedContent
                .frame(width: collapsedWidth, height: collapsedHeight)
                .opacity(presentationState.expanded ? 0 : 1)
                .animation(.easeInOut(duration: 0.24), value: presentationState.expanded)
                .allowsHitTesting(false)
                .accessibilityHidden(presentationState.expanded)
        }
        .transition(.identity)
    }
    var collapsedContent: some View {
        HStack(spacing: 0) {
            Group {
                if let image = player.track.artwork { Image(nsImage: image).resizable().aspectRatio(contentMode: .fill) }
                else { ZStack { Color.white.opacity(0.12); Image(systemName: "music.note").font(.system(size: 10)).foregroundStyle(.white.opacity(0.65)) } }
            }.frame(width: 21, height: 21).clipShape(RoundedRectangle(cornerRadius: 5)).offset(x: 2).frame(width: 24)
            Spacer(minLength: 0)
            TimelineView(.animation(minimumInterval: 0.18, paused: presentationState.expanded || !player.track.playing)) { context in
                HStack(alignment: .center, spacing: 2) {
                    ForEach(0..<4, id: \.self) { i in
                        let wave = player.track.playing ? (0.5 + 0.5 * sin(context.date.timeIntervalSinceReferenceDate * 5 + Double(i) * 1.2)) : 0.2
                        Capsule().fill(Color(red: 0.7, green: 0.83, blue: 0.94))
                            .frame(width: 2.5, height: 5 + 10 * wave)
                    }
                }.offset(x: -2).frame(width: 24, height: collapsedHeight)
            }
        }.frame(height: collapsedHeight).accessibilityLabel(player.track.hasTrack ? "\(player.track.title)，\(player.track.artist)" : "等待音乐播放")
    }
    var emptyContent: some View {
        VStack(spacing: 10) {
            Image(systemName: "music.note").font(.system(size: 25)).foregroundStyle(.white.opacity(0.5))
            Text("等待音乐播放").font(.system(size: 15, weight: .medium))
            Text("打开支持的音乐播放器").font(.system(size: 11)).foregroundStyle(.white.opacity(0.55))
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    var trackContent: some View {
        VStack(spacing: 0) {
            Button(action: openSourceAndCollapse) {
                HStack(spacing: 13) {
                    Group {
                        if let image = player.track.artwork {
                            Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
                        } else {
                            ZStack {
                                Color.white.opacity(0.12)
                                Image(systemName: "music.note")
                                    .font(.system(size: 20))
                                    .foregroundStyle(.white.opacity(0.5))
                            }
                        }
                    }
                    .frame(width: 47, height: 47)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 3) {
                        Text(player.track.title).font(.system(size: 15, weight: .semibold))
                        Text(player.track.artist.isEmpty ? "未知艺术家" : player.track.artist)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.white.opacity(0.65))
                    }
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)

                    if let icon = sourceIcon {
                        Image(nsImage: icon).resizable().aspectRatio(contentMode: .fit)
                            .frame(width: 16, height: 16)
                            .accessibilityHidden(true)
                    }
                }
                .frame(maxWidth: .infinity)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .pointingHandCursor(when: !player.track.bundleID.isEmpty)
            .help("打开\(player.track.source)")
            .accessibilityHint("打开\(player.track.source)")

            progress.padding(.top, 5)

            HStack(spacing: 24) {
                control("backward.end.fill", "上一首", 5)
                control(player.track.playing ? "pause.fill" : "play.fill", player.track.playing ? "暂停" : "播放", 2, prominent: true)
                control("forward.end.fill", "下一首", 4)
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 2)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    var sourceIcon: NSImage? {
        if let running = NSRunningApplication.runningApplications(withBundleIdentifier: player.track.bundleID).first,
           let icon = running.icon { return icon }
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: player.track.bundleID) {
            return NSWorkspace.shared.icon(forFile: url.path)
        }
        return nil
    }
    var progress: some View {
        TimelineView(.animation(minimumInterval: 1, paused: !presentationState.expanded || !player.track.playing)) { _ in
            let pos = player.track.position
            VStack(spacing: 0) {
                GeometryReader { proxy in
                    ZStack(alignment: .leading) {
                        Capsule().fill(.white.opacity(hoveringProgress ? 0.35 : 0.2)).frame(height: hoveringProgress ? 5 : 2.5)
                        Capsule().fill(.white.opacity(hoveringProgress ? 1 : 0.8))
                            .frame(width: player.track.duration > 0 ? max(0, min(proxy.size.width, proxy.size.width * pos / player.track.duration)) : 0, height: hoveringProgress ? 5 : 2.5)
                    }.frame(height: proxy.size.height).contentShape(Rectangle())
                    .animation(.easeOut(duration: 0.15), value: hoveringProgress)
                    .onHover { hoveringProgress = $0 }
                    .pointingHandCursor(when: player.track.duration > 0)
                    .gesture(DragGesture(minimumDistance: 0).onEnded { value in
                        guard player.track.duration > 0, proxy.size.width > 0 else { return }
                        player.seek(min(max(value.location.x / proxy.size.width, 0), 1) * player.track.duration)
                    })
                }.frame(height: 14)
                HStack {
                    Text(format(pos)); Spacer(minLength: 2); Text(format(player.track.duration))
                }
                .font(.system(size: 9, weight: .medium)).monospacedDigit().foregroundStyle(.white.opacity(0.60))
                .frame(height: 11)
            }
        }
    }
    func control(_ symbol: String, _ label: String, _ command: Int, prominent: Bool = false) -> some View {
        MediaButton(symbol: symbol, label: label, enabled: player.track.commands.isEmpty || player.track.commands.contains(command), prominent: prominent) { player.send(command) }
    }
    func format(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let n = Int(seconds); return String(format: "%d:%02d", n / 60, n % 60)
    }
}

final class IslandHostingView: NSHostingView<IslandView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var needsPanelToBecomeKey: Bool { true }
}

final class IslandPanel: NSPanel {
    enum Visibility {
        case hidden, idlePreview, music, temporary, notification
    }

    let contextMenu = NSMenu()
    let presentationState = IslandPresentation()
    var onOpenSettings: (() -> Void)?
    private(set) var trackingLeftClick = false
    private(set) var trackingContextMenu = false
    private var consumedDoubleClick = false
    private var pendingFrameShrink: DispatchWorkItem?
    private var pendingDismissal: DispatchWorkItem?
    private var visibility = Visibility.hidden

    func updateVisibility(_ target: Visibility) {
        guard visibility != target else { return }
        let previous = visibility
        visibility = target
        pendingDismissal?.cancel()
        pendingDismissal = nil
        let now = ProcessInfo.processInfo.systemUptime
        let preview = presentationState.idlePreview

        if target == .hidden {
            ignoresMouseEvents = true
            if previous == .notification && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                let dismissal = DispatchWorkItem { [weak self] in self?.dismiss() }
                pendingDismissal = dismissal
                DispatchQueue.main.asyncAfter(deadline: .now() + islandResizeDuration, execute: dismissal)
                return
            }
            guard (previous == .idlePreview || previous == .music), !presentationState.expanded,
                  !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
                dismiss()
                return
            }
            presentationState.idlePreview = IdleIslandTransition(from: preview?.fraction(at: now) ?? 1, to: 0,
                                                                 startedAt: now, fadesMusicIcons: previous == .music)
            let dismissal = DispatchWorkItem { [weak self] in self?.dismiss() }
            pendingDismissal = dismissal
            DispatchQueue.main.asyncAfter(deadline: .now() + IdleIslandTransition.duration, execute: dismissal)
            return
        }

        if target == .idlePreview {
            let from = preview?.fraction(at: now) ?? (previous == .music ? 1 : 0)
            presentationState.idlePreview = IdleIslandTransition(from: from, to: 1, startedAt: now, fadesMusicIcons: false)
        } else if preview != nil {
            presentationState.idlePreview = nil
        }
        ignoresMouseEvents = false
        if !isVisible { orderFrontRegardless() }
    }

    func fit(to target: NSRect, animated: Bool) {
        pendingFrameShrink?.cancel()
        pendingFrameShrink = nil
        let current = frame
        guard animated, isVisible, current.width > target.width || current.height > target.height else {
            if current != target { setFrame(target, display: true) }
            return
        }

        // Leave space for the outgoing animation before shrinking the mouse hit area.
        let width = max(current.width, target.width)
        let height = max(current.height, target.height)
        let envelope = NSRect(x: target.midX - width / 2, y: target.maxY - height, width: width, height: height)
        if envelope != current { setFrame(envelope, display: true) }
        let shrink = DispatchWorkItem { [weak self] in
            self?.pendingFrameShrink = nil
            self?.setFrame(target, display: true)
        }
        pendingFrameShrink = shrink
        DispatchQueue.main.asyncAfter(deadline: .now() + islandResizeDuration + 0.04, execute: shrink)
    }

    func dismiss() {
        pendingDismissal?.cancel()
        pendingDismissal = nil
        pendingFrameShrink?.cancel()
        pendingFrameShrink = nil
        contextMenu.cancelTracking()
        ignoresMouseEvents = true
        orderOut(nil)
        visibility = .hidden
        if presentationState.idlePreview != nil { presentationState.idlePreview = nil }
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown {
            trackingLeftClick = true
            consumedDoubleClick = false
            if event.clickCount == 2, let onOpenSettings {
                consumedDoubleClick = true
                onOpenSettings()
                return
            }
        } else if event.type == .leftMouseUp {
            trackingLeftClick = false
            if consumedDoubleClick {
                consumedDoubleClick = false
                return
            }
        }
        if event.type == .rightMouseDown, let contentView {
            trackingContextMenu = true
            defer { trackingContextMenu = false }
            NSMenu.popUpContextMenu(contextMenu, with: event, for: contentView)
        } else {
            super.sendEvent(event)
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSWindowDelegate {
    let player = Player()
    private let adjustments = SystemAdjustments()
    private let settings = IslandSettings()
    private let statusOverview = StatusOverviewController()
    private let keyboardCleaning = KeyboardCleaning()
    private let notificationInbox = NotificationInbox()
    private lazy var launchpad = LaunchpadController()
    private var panels: [CGDirectDisplayID: IslandPanel] = [:]
    private var panelScreens: [CGDirectDisplayID: NSScreen] = [:]
    private var expandedDisplay: CGDirectDisplayID?
    private var idleHoverDisplay: CGDirectDisplayID?
    private var adjustmentDisplay: CGDirectDisplayID?
    private var notificationDisplay: CGDirectDisplayID?
    private var notificationHovered = false
    private var notificationTimeout: DispatchWorkItem?
    private var currentNotification: IslandNotification?
    private var waitsForHoverExit: CGDirectDisplayID?
    var timer: Timer?
    var closeAfter: Date?
    private var visibilityObservation: AnyCancellable?
    private var settingsObservations = Set<AnyCancellable>()
    private var settingsWindow: NSWindow?
    private var statusItem: NSStatusItem?
    private var hudPermissionItem: NSMenuItem?
    private var stopKeyboardCleaningItem: NSMenuItem?
    private var cleaningSleepObserver: AnyCancellable?
    private var musicVisible = false
    private var pinned = false
    private var primaryScreen: NSScreen? {
        let screens = NSScreen.screens
        return screens.first(where: { $0.safeAreaInsets.top > 0 })
            ?? screens.first(where: { displayID(for: $0) == CGMainDisplayID() })
            ?? screens.first
    }
    private var primaryDisplay: CGDirectDisplayID { primaryScreen.flatMap(displayID(for:)) ?? CGMainDisplayID() }
    private func displayID(for screen: NSScreen) -> CGDirectDisplayID? {
        screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
    }
    private func metrics(for s: NSScreen) -> (width: CGFloat, height: CGFloat, notch: CGFloat, collapsedWidth: CGFloat) {
        if s.safeAreaInsets.top > 0, let left = s.auxiliaryTopLeftArea, let right = s.auxiliaryTopRightArea {
            let width = max(1, right.minX - left.maxX)
            let height = s.safeAreaInsets.top
            return (width, height, height, min(width + 52, s.frame.width))
        }
        return (200, 30, 12, min(180, s.frame.width))
    }
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        reconcilePanels(includeExternal: settings.externalDisplaysEnabled)
        settings.$showsMenuBarIcon.removeDuplicates().sink { [weak self] visible in
            self?.setMenuBarIconVisible(visible)
        }.store(in: &settingsObservations)
        statusOverview.onOpenSettings = { [weak self] in self?.showSettings() }
        statusOverview.onQuit = { [weak self] in self?.quit() }
        settings.$statusOverviewEnabled.removeDuplicates().sink { [weak self] enabled in
            self?.statusOverview.setVisible(enabled)
        }.store(in: &settingsObservations)
        let workspace = NSWorkspace.shared.notificationCenter
        cleaningSleepObserver = workspace.publisher(for: NSWorkspace.willSleepNotification)
            .merge(with: workspace.publisher(for: NSWorkspace.sessionDidResignActiveNotification))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.keyboardCleaning.stop() }
        workspace.publisher(for: NSWorkspace.screensDidSleepNotification)
            .merge(with: workspace.publisher(for: NSWorkspace.willSleepNotification))
            .merge(with: workspace.publisher(for: NSWorkspace.screensDidWakeNotification))
            .merge(with: workspace.publisher(for: NSWorkspace.didWakeNotification))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] note in
                let asleep = note.name == NSWorkspace.screensDidSleepNotification || note.name == NSWorkspace.willSleepNotification
                self?.adjustments.setScreensAsleep(asleep)
            }.store(in: &settingsObservations)
        keyboardCleaning.$isActive.removeDuplicates().dropFirst().sink { [weak self] active in
            self?.adjustments.setKeyboardCleaningActive(active)
            if active { self?.launchpad.hideImmediately() }
        }.store(in: &settingsObservations)
        NotificationCenter.default.addObserver(self, selector: #selector(screenChanged), name: NSApplication.didChangeScreenParametersNotification, object: nil)
        let hoverTimer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                let pointer = NSEvent.mouseLocation
                self?.statusOverview.checkHover(at: pointer)
                self?.checkHover(at: pointer)
            }
        }
        hoverTimer.tolerance = 0.01
        RunLoop.main.add(hoverTimer, forMode: .common)
        timer = hoverTimer

        let previewExpanded = CommandLine.arguments.contains("--preview-expanded")
        let animationTest = CommandLine.arguments.contains("--animation-test")
        if previewExpanded || animationTest {
            pinned = true
            setMusicVisible(true)
            if previewExpanded { expand(on: primaryDisplay) }
            if animationTest {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.expand(on: self.primaryDisplay) }
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self.expand(on: nil) }
            }
        } else {
            visibilityObservation = player.$track.map(\.hasTrack).removeDuplicates()
                // Published emits before assigning the track. Order the panel after SwiftUI can read the new metadata.
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    guard let self else { return }
                    if self.player.track.hasTrack { self.setMusicVisible(true) }
                    else { self.hidePanel() }
                }
        }
        adjustments.onPresentationChange = { [weak self] adjusting in
            guard let self else { return }
            let external = self.adjustments.current?.displayID
            let display = adjusting ? (external ?? self.activeDisplay()) : nil
            guard display != self.adjustmentDisplay else { return }
            let previous = self.adjustmentDisplay
            if adjusting { self.closeAfter = nil }
            self.adjustmentDisplay = display
            if !self.settings.externalDisplaysEnabled,
               (external.map { $0 != self.primaryDisplay } == true || previous.map { $0 != self.primaryDisplay } == true) {
                self.reconcilePanels(includeExternal: false)
                return
            }
            self.updatePresentations(animated: false)
            self.updatePanelVisibility()
        }
        settings.$musicEnabled.removeDuplicates().sink { [weak self] enabled in
            guard let self else { return }
            if enabled {
                self.player.start()
            } else {
                self.hidePanel()
                self.player.stop()
            }
        }.store(in: &settingsObservations)
        settings.$adjustmentsEnabled.removeDuplicates()
            .combineLatest(settings.$externalBrightnessEnabled.removeDuplicates())
            .sink { [weak self] systemHUD, brightness in
                self?.adjustments.configure(systemHUD: systemHUD, externalBrightness: brightness)
            }.store(in: &settingsObservations)
        settings.$externalDisplaysEnabled.removeDuplicates().dropFirst().sink { [weak self] enabled in
            self?.reconcilePanels(includeExternal: enabled)
        }.store(in: &settingsObservations)
        notificationInbox.onNotification = { [weak self] notification in
            self?.showNotification(notification)
        }
        settings.$notificationsEnabled.removeDuplicates().sink { [weak self] enabled in
            guard let self else { return }
            if enabled {
                self.notificationInbox.start()
            } else {
                self.notificationInbox.stop()
                self.clearNotification()
            }
        }.store(in: &settingsObservations)
        if CommandLine.arguments.contains("--smoke-test") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
                guard let self = self else { return }
                let m = self.primaryScreen.map(self.metrics(for:))
                print("SMOKE track=\(self.player.track.hasTrack) source=\(self.player.track.source) artwork=\(self.player.track.artwork != nil) notch=\(m?.width ?? 0)x\(m?.height ?? 0) displays=\(self.panels.count)")
                fflush(stdout)
                NSApp.terminate(nil)
            }
        } else {
            settings.configureDefaultLoginItem()
            launchpad.canShow = { [weak self] in self?.keyboardCleaning.isActive == false }
            launchpad.onOpenSettings = { [weak self] in
                guard let self else { return }
                self.settings.page = .launchpad
                self.showSettings()
            }
            launchpad.start()
        }
    }
    private func setMenuBarIconVisible(_ visible: Bool) {
        if visible {
            if statusItem == nil { installStatusMenu() }
        } else if let item = statusItem {
            item.menu?.cancelTracking()
            NSStatusBar.system.removeStatusItem(item)
            statusItem = nil
            stopKeyboardCleaningItem = nil
            hudPermissionItem = nil
        }
    }
    private func installStatusMenu() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "music.note", accessibilityDescription: "LightIsland")
        let menu = NSMenu()
        menu.delegate = self
        stopKeyboardCleaningItem = menu.addItem(withTitle: "停止清洁键盘", action: #selector(stopKeyboardCleaning), keyEquivalent: "")
        stopKeyboardCleaningItem?.target = self
        stopKeyboardCleaningItem?.isHidden = true
        menu.addItem(withTitle: "设置…", action: #selector(showSettings), keyEquivalent: ",").target = self
        let permission = menu.addItem(withTitle: "授予按键控制权限…", action: #selector(enableHUDReplacement), keyEquivalent: "")
        permission.target = self
        hudPermissionItem = permission
        menu.addItem(withTitle: "退出", action: #selector(quit), keyEquivalent: "q").target = self
        item.menu = menu
        statusItem = item
    }
    func menuNeedsUpdate(_ menu: NSMenu) {
        keyboardCleaning.refreshPermission()
        stopKeyboardCleaningItem?.isHidden = !keyboardCleaning.isActive
        adjustments.refreshKeyAuthorization()
        hudPermissionItem?.isHidden = !(settings.adjustmentsEnabled || settings.externalBrightnessEnabled) || adjustments.hasHUDReplacementPermission
    }
    @objc private func showSettings() {
        launchpad.hideImmediately()
        keyboardCleaning.refreshPermission()
        settings.refreshLoginItem()
        if settingsWindow == nil {
            let content = IslandSettingsView(settings: settings, adjustments: adjustments, keyboardCleaning: keyboardCleaning,
                                             notificationInbox: notificationInbox, launchpad: launchpad)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 470),
                                  styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
            window.title = "LightIsland 设置"
            window.delegate = self
            window.collectionBehavior = [.moveToActiveSpace]
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: content)
            window.center()
            settingsWindow = window
        }
        guard let window = settingsWindow else { return }
        window.level = .floating
        NSApp.activate()
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.orderFrontRegardless()
        window.makeKeyAndOrderFront(nil)
    }
    func windowDidResignKey(_ notification: Notification) { settingsWindow?.level = .normal }
    @objc private func stopKeyboardCleaning() { keyboardCleaning.stop() }
    func applicationDidBecomeActive(_ notification: Notification) {
        notificationInbox.refreshBannerAccess()
        adjustments.refreshKeyAuthorization()
        keyboardCleaning.refreshPermission()
        settings.refreshLoginItem()
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showSettings()
        return false
    }
    @objc private func enableHUDReplacement() { adjustments.requestHUDReplacement() }
    @objc func screenChanged() {
        if settings.externalBrightnessEnabled { adjustments.refreshExternalDisplays() }
        reconcilePanels(includeExternal: settings.externalDisplaysEnabled)
    }
    private func reconcilePanels(includeExternal: Bool) {
        let brightnessDisplay = adjustments.current?.displayID
        let screens = includeExternal ? NSScreen.screens : NSScreen.screens.filter { screen in
            guard let id = displayID(for: screen) else { return false }
            return id == primaryDisplay || id == brightnessDisplay
        }
        panelScreens = Dictionary(uniqueKeysWithValues: screens.compactMap { screen in
            guard let id = displayID(for: screen), CGDisplayMirrorsDisplay(id) == kCGNullDirectDisplay else { return nil }
            return (id, screen)
        })
        for id in Array(panels.keys) where panelScreens[id] == nil {
            panels.removeValue(forKey: id)?.dismiss()
        }
        if let id = idleHoverDisplay, panelScreens[id] == nil { idleHoverDisplay = nil }
        if let id = waitsForHoverExit, panelScreens[id] == nil { waitsForHoverExit = nil }
        if let id = expandedDisplay, panelScreens[id] == nil { expand(on: nil) }

        for (id, screen) in panelScreens {
            let panel = panels[id] ?? makePanel()
            panels[id] = panel
            panel.contentView = makeContentView(for: screen, presentation: panel.presentationState)
        }
        if let brightnessDisplay {
            adjustmentDisplay = panels[brightnessDisplay] == nil ? nil : brightnessDisplay
        } else if adjustments.current != nil, adjustmentDisplay.flatMap({ panels[$0] }) == nil {
            adjustmentDisplay = activeDisplay()
        }
        if currentNotification != nil, notificationDisplay.flatMap({ panels[$0] }) == nil {
            notificationDisplay = activeDisplay()
        }
        updatePresentations(animated: false)
        updatePanelVisibility()
    }
    private func makePanel() -> IslandPanel {
        let panel = IslandPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false; panel.backgroundColor = .clear; panel.hasShadow = true
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.statusWindow)) + 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.isReleasedWhenClosed = false; panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.acceptsMouseMovedEvents = true
        panel.ignoresMouseEvents = true
        panel.onOpenSettings = { [weak self] in self?.showSettings() }
        panel.contextMenu.addItem(withTitle: "设置…", action: #selector(showSettings), keyEquivalent: "").target = self
        panel.contextMenu.addItem(withTitle: "退出", action: #selector(quit), keyEquivalent: "").target = self
        return panel
    }
    @objc func quit() { NSApp.terminate(nil) }
    func applicationWillTerminate(_ notification: Notification) {
        timer?.invalidate()
        launchpad.stop()
        statusOverview.setVisible(false)
        notificationInbox.stop()
        notificationTimeout?.cancel()
        adjustments.stop()
        keyboardCleaning.stop()
        player.stop()
        for panel in panels.values { panel.dismiss() }
    }
    private func hidePanel() {
        for panel in panels.values { panel.contextMenu.cancelTracking() }
        setIdleHoverDisplay(nil)
        setMusicVisible(false)
        closeAfter = nil
        pinned = false
        waitsForHoverExit = nil
        expand(on: nil)
    }
    private func setMusicVisible(_ visible: Bool) {
        musicVisible = visible
        if visible, idleHoverDisplay != nil {
            setIdleHoverDisplay(nil)
        } else {
            updatePanelVisibility()
        }
    }
    private func setIdleHoverDisplay(_ display: CGDirectDisplayID?) {
        guard idleHoverDisplay != display else { return }
        idleHoverDisplay = display
        updatePanelVisibility()
    }
    private func updatePanelVisibility() {
        let temporaryDisplay = adjustmentDisplay ?? notificationDisplay
        for (id, panel) in panels {
            if id == temporaryDisplay {
                panel.updateVisibility(adjustmentDisplay == nil ? .notification : .temporary)
            }
            else if musicVisible { panel.updateVisibility(.music) }
            else if temporaryDisplay == nil && id == idleHoverDisplay { panel.updateVisibility(.idlePreview) }
            else { panel.updateVisibility(.hidden) }
        }
    }
    private func makeContentView(for screen: NSScreen, presentation: IslandPresentation) -> NSView {
        let metrics = metrics(for: screen)
        let idleInitialWidth = screen.safeAreaInsets.top > 0 ? min(metrics.width, metrics.collapsedWidth) : metrics.collapsedWidth * 0.75
        let root = IslandView(player: player, presentationState: presentation, adjustments: adjustments,
                              notchHeight: metrics.notch, idleInitialWidth: idleInitialWidth,
                              collapsedWidth: metrics.collapsedWidth, collapsedHeight: metrics.height,
                              expandedWidth: min(350, screen.frame.width), expandedHeight: metrics.notch + 130,
                              openNotification: { [weak self] notification in
                                  guard let self, self.currentNotification == notification,
                                        let id = notification.bundleID,
                                        let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else { return }
                                  NSWorkspace.shared.openApplication(at: url, configuration: .init())
                                  self.clearNotification()
                              },
                              dismissNotification: { [weak self] in self?.clearNotification() },
                              openSourceAndCollapse: { [weak self] in self?.openSourceAndCollapse() })
        let hosting = IslandHostingView(rootView: root)
        hosting.sizingOptions = []
        hosting.translatesAutoresizingMaskIntoConstraints = false
        let container = NSView()
        container.addSubview(hosting)
        NSLayoutConstraint.activate([
            hosting.topAnchor.constraint(equalTo: container.topAnchor),
            hosting.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            hosting.widthAnchor.constraint(equalToConstant: root.expandedWidth),
            hosting.heightAnchor.constraint(equalToConstant: root.expandedHeight)
        ])
        return container
    }
    private func panelFrame(on screen: NSScreen, expanded: Bool, adjusting: Bool = false, notifying: Bool = false) -> NSRect {
        let bounds = screen.frame
        let metrics = metrics(for: screen)
        let width = (expanded || adjusting || notifying) ? min(350, bounds.width) : metrics.collapsedWidth
        let height: CGFloat
        if adjusting { height = metrics.height + adjustmentExtraHeight }
        else if notifying { height = metrics.height + notificationExtraHeight }
        else { height = expanded ? metrics.notch + 130 : metrics.height }
        return NSRect(x: bounds.midX - width / 2, y: bounds.maxY - height, width: width, height: height)
    }
    private func activeDisplay() -> CGDirectDisplayID? {
        let pointer = NSEvent.mouseLocation
        return panelScreens.first(where: { id, screen in
            (settings.externalDisplaysEnabled || id == primaryDisplay) && screen.frame.contains(pointer)
        })?.key
            ?? (panelScreens[primaryDisplay] == nil ? nil : primaryDisplay)
            ?? panelScreens.keys.min()
    }
    private func updatePresentations(animated: Bool) {
        for (id, screen) in panelScreens {
            guard let panel = panels[id] else { continue }
            let expanded = adjustmentDisplay == nil && notificationDisplay == nil && id == expandedDisplay
            let adjusting = id == adjustmentDisplay
            let notification = adjustmentDisplay == nil && id == notificationDisplay ? currentNotification : nil
            let shouldAnimate = animated && (expandedDisplay == nil || expanded || panel.presentationState.notification != nil)
            panel.fit(to: panelFrame(on: screen, expanded: expanded, adjusting: adjusting, notifying: notification != nil),
                      animated: shouldAnimate)
            if panel.presentationState.expanded != expanded { panel.presentationState.expanded = expanded }
            if panel.presentationState.showsAdjustment != adjusting { panel.presentationState.showsAdjustment = adjusting }
            if panel.presentationState.notification != notification { panel.presentationState.notification = notification }
        }
    }
    private func showNotification(_ notification: IslandNotification) {
        guard let display = activeDisplay() else { return }
        notificationTimeout?.cancel()
        let opening = notificationDisplay != display
        notificationDisplay = display
        closeAfter = nil
        updatePanelVisibility()
        if opening {
            // Commit the compact layout before expanding a previously hidden panel.
            panels[display]?.displayIfNeeded()
        }
        currentNotification = notification
        updatePresentations(animated: true)
        notificationHovered = isPointerOverNotification(NSEvent.mouseLocation)
        scheduleNotificationTimeout()
    }
    private func isPointerOverNotification(_ point: NSPoint) -> Bool {
        guard adjustmentDisplay == nil, let id = notificationDisplay, let screen = panelScreens[id] else { return false }
        return panelFrame(on: screen, expanded: false, notifying: true).contains(point)
    }
    private func scheduleNotificationTimeout() {
        notificationTimeout?.cancel()
        notificationTimeout = nil
        guard !notificationHovered else { return }
        let timeout = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if self.isPointerOverNotification(NSEvent.mouseLocation) {
                self.notificationHovered = true
                return
            }
            self.clearNotification()
        }
        notificationTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.5, execute: timeout)
    }
    private func clearNotification() {
        notificationTimeout?.cancel()
        notificationTimeout = nil
        guard currentNotification != nil else { return }
        currentNotification = nil
        notificationDisplay = nil
        updatePresentations(animated: true)
        updatePanelVisibility()
    }
    private func expand(on display: CGDirectDisplayID?) {
        guard expandedDisplay != display else { return }
        if let display, panels[display] == nil { return }
        expandedDisplay = display
        updatePresentations(animated: true)
    }
    private func openSourceAndCollapse() {
        closeAfter = nil
        pinned = false
        waitsForHoverExit = expandedDisplay
        expand(on: nil)
        player.openSource()
    }
    func checkHover(at point: NSPoint = NSEvent.mouseLocation) {
        if currentNotification != nil {
            let inside = isPointerOverNotification(point)
            if inside != notificationHovered {
                notificationHovered = inside
                scheduleNotificationTimeout()
            }
        }
        guard adjustmentDisplay == nil, notificationDisplay == nil else {
            setIdleHoverDisplay(nil)
            return
        }
        guard musicVisible else {
            if let idleHoverDisplay, panels[idleHoverDisplay]?.trackingContextMenu == true { return }
            let hoveredNotch = settings.musicEnabled ? panelScreens.first { id, screen in
                let bounds = screen.frame
                let metrics = metrics(for: screen)
                let width = id == idleHoverDisplay ? metrics.collapsedWidth : min(metrics.width, metrics.collapsedWidth)
                let halfWidth = width / 2
                return abs(point.x - bounds.midX) <= halfWidth
                    && point.y <= bounds.maxY && point.y >= bounds.maxY - metrics.height
            }?.key : nil
            setIdleHoverDisplay(hoveredNotch)
            return
        }
        if let expandedDisplay, let panel = panels[expandedDisplay],
           panel.trackingContextMenu || (panel.trackingLeftClick && NSEvent.pressedMouseButtons & 1 != 0) {
            closeAfter = nil
            return
        }
        if let blocked = waitsForHoverExit, let screen = panelScreens[blocked] {
            if panelFrame(on: screen, expanded: false).insetBy(dx: 0, dy: -2).contains(point) { return }
            waitsForHoverExit = nil
        }
        if let (id, _) = panelScreens.first(where: { id, screen in
            let expanded = id == expandedDisplay
            let frame = panelFrame(on: screen, expanded: expanded)
            let bounds = screen.frame
            // AppKit can report the pointer on maxY, which CGRect.contains excludes.
            return point.x >= bounds.minX && point.x < bounds.maxX && point.y >= bounds.minY && point.y <= bounds.maxY
                && frame.insetBy(dx: expanded ? -3 : 0, dy: expanded ? -5 : -2).contains(point)
        }) {
            closeAfter = nil
            expand(on: id)
        } else if expandedDisplay != nil && !pinned {
            if closeAfter == nil { closeAfter = Date().addingTimeInterval(0.1) }
            if let deadline = closeAfter, Date() >= deadline { closeAfter = nil; expand(on: nil) }
        }
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.run()
}
