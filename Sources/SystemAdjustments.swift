import AppKit
import AudioToolbox
import CoreAudio
import SwiftUI

struct SystemAdjustment {
    enum Kind {
        case brightness, volume
    }

    let kind: Kind
    let level: Double
    var muted = false
    var displayID: CGDirectDisplayID?

    var visibleLevel: Double { muted ? 0 : min(1, max(0, level)) }
    var isExternalBrightness: Bool { displayID.map { CGDisplayIsBuiltin($0) == 0 } ?? false }

    var symbol: String {
        switch kind {
        case .brightness: return "sun.max.fill"
        case .volume:
            if muted || visibleLevel == 0 { return "speaker.slash.fill" }
            if visibleLevel <= 1.0 / 3 { return "speaker.wave.1.fill" }
            if visibleLevel <= 2.0 / 3 { return "speaker.wave.2.fill" }
            return "speaker.wave.3.fill"
        }
    }
}

final class SystemAdjustments: ObservableObject {
    @Published private(set) var current: SystemAdjustment? {
        didSet {
            if oldValue != nil || current != nil { onPresentationChange?(current != nil) }
        }
    }
    @Published private(set) var hasHUDReplacementPermission = false
    var onPresentationChange: ((Bool) -> Void)?

    private struct Volume: Equatable {
        let device: AudioDeviceID
        let level: Double
        let muted: Bool
    }

    private typealias ReadBrightness = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    private typealias WriteBrightness = @convention(c) (CGDirectDisplayID, Float) -> Int32
    private static let displayServices = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY)
    private static let readBrightness: ReadBrightness? = {
        guard let framework = displayServices,
              let symbol = dlsym(framework, "DisplayServicesGetBrightness") else { return nil }
        return unsafeBitCast(symbol, to: ReadBrightness.self)
    }()
    private static let writeBrightness: WriteBrightness? = {
        guard let framework = displayServices,
              let symbol = dlsym(framework, "DisplayServicesSetBrightness") else { return nil }
        return unsafeBitCast(symbol, to: WriteBrightness.self)
    }()

    private let externalBrightness = ExternalBrightness()
    private var systemHUDEnabled = false
    private var externalBrightnessEnabled = false
    private var screensAsleep = false
    private var lastVolume: Volume?
    private var timer: Timer?
    private var dismissal: DispatchWorkItem?
    private var nextAuthorizationCheck: TimeInterval = 0
    private var keyboardCleaningActive = false
    private lazy var keyTap = AdjustmentKeyTap { [weak self] key, step in
        self?.apply(key, step: step) ?? false
    }

    init() {
        externalBrightness.onAvailabilityChange = { [weak self] in self?.refreshKeyAuthorization() }
        externalBrightness.onUserAdjustment = { [weak self] display, level in
            self?.present(SystemAdjustment(kind: .brightness, level: level, displayID: display))
        }
    }

    func requestHUDReplacement() {
        guard timer != nil, !keyboardCleaningActive else { return }
        if !keyTap.isAuthorized { AccessibilityPermission.openSettings() }
        refreshKeyAuthorization()
    }

    func configure(systemHUD: Bool, externalBrightness enabled: Bool) {
        systemHUDEnabled = systemHUD
        if enabled != externalBrightnessEnabled {
            externalBrightnessEnabled = enabled
            refreshExternalDisplays(after: 0)
        }
        let interval: TimeInterval? = systemHUD ? 0.15 : (enabled ? 2 : nil)
        if timer?.timeInterval != interval {
            timer?.invalidate()
            timer = nil
            if let interval {
                let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in self?.sample() }
                timer.tolerance = interval / 5
                RunLoop.main.add(timer, forMode: .common)
                self.timer = timer
            }
        }
        if let current, current.isExternalBrightness ? !enabled : !systemHUD {
            dismissal?.cancel()
            self.current = nil
        }
        refreshKeyAuthorization()
        lastVolume = systemHUDEnabled && keyTap.isActive ? readVolume() : nil
    }

    func refreshExternalDisplays(after delay: Double = 0.45) {
        let ids = externalBrightnessEnabled && !screensAsleep ? NSScreen.screens.compactMap { screen -> CGDirectDisplayID? in
            guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID,
                  CGDisplayIsBuiltin(id) == 0, CGDisplayMirrorsDisplay(id) == kCGNullDirectDisplay else { return nil }
            return id
        } : []
        externalBrightness.refresh(displays: ids, after: delay)
    }

    func setScreensAsleep(_ asleep: Bool) {
        screensAsleep = asleep
        if externalBrightnessEnabled { refreshExternalDisplays(after: 0.65) }
    }

    func setKeyboardCleaningActive(_ active: Bool) {
        keyboardCleaningActive = active
        refreshKeyAuthorization()
        lastVolume = systemHUDEnabled && keyTap.isActive ? readVolume() : nil
    }

    func stop() {
        configure(systemHUD: false, externalBrightness: false)
    }

    private func sample() {
        if ProcessInfo.processInfo.systemUptime >= nextAuthorizationCheck { refreshKeyAuthorization() }
        guard systemHUDEnabled, keyTap.isActive else { lastVolume = nil; return }
        let volume = readVolume()
        defer { lastVolume = volume }

        if let volume, let lastVolume, volume.device == lastVolume.device, volume != lastVolume {
            present(SystemAdjustment(kind: .volume, level: volume.level, muted: volume.muted))
        }
    }

    func refreshKeyAuthorization() {
        nextAuthorizationCheck = ProcessInfo.processInfo.systemUptime + 2
        if !keyboardCleaningActive && (systemHUDEnabled || !externalBrightness.available.isEmpty) {
            keyTap.refreshAuthorization()
        } else {
            keyTap.stop()
        }
        let authorized = keyTap.isAuthorized
        if hasHUDReplacementPermission != authorized { hasHUDReplacementPermission = authorized }
    }

    private func apply(_ key: AdjustmentKey, step: Double) -> Bool {
        switch key {
        case .brightnessUp, .brightnessDown:
            let pointer = NSEvent.mouseLocation
            let screen = NSScreen.screens.first { $0.frame.contains(pointer) } ?? NSScreen.main
            guard let id = screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else { return false }
            if CGDisplayIsBuiltin(id) == 0 {
                return externalBrightnessEnabled && externalBrightness.step(on: id, direction: key.direction)
            }
            guard systemHUDEnabled, let current = builtInBrightness(on: id), let write = Self.writeBrightness else { return false }
            let target = min(1, max(0, current + key.direction * step))
            guard target == current || write(id, Float(target)) == 0 else { return false }
            present(SystemAdjustment(kind: .brightness, level: builtInBrightness(on: id) ?? target, displayID: id))
        case .volumeUp, .volumeDown, .mute:
            guard systemHUDEnabled, let volume = readVolume() else { return false }
            if key == .mute {
                guard writeAudioProperty(volume.device, kAudioDevicePropertyMute, volume.muted ? UInt32(0) : UInt32(1)) else { return false }
            } else {
                let target = min(1, max(0, volume.level + key.direction * step))
                guard writeAudioProperty(volume.device, kAudioHardwareServiceDeviceProperty_VirtualMainVolume, Float32(target))
                        || writeAudioProperty(volume.device, kAudioDevicePropertyVolumeScalar, Float32(target)) else { return false }
                if volume.muted && target > 0 { _ = writeAudioProperty(volume.device, kAudioDevicePropertyMute, UInt32(0)) }
            }
            let updated = readVolume() ?? volume
            lastVolume = updated
            present(SystemAdjustment(kind: .volume, level: updated.level, muted: updated.muted))
        }
        return true
    }

    private func present(_ adjustment: SystemAdjustment) {
        dismissal?.cancel()
        current = adjustment
        let dismissal = DispatchWorkItem { [weak self] in self?.current = nil }
        self.dismissal = dismissal
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: dismissal)
    }

    private func builtInBrightness(on id: CGDirectDisplayID) -> Double? {
        var value: Float = 0
        guard let read = Self.readBrightness, read(id, &value) == 0, value.isFinite else { return nil }
        return Double(value)
    }

    private func readVolume() -> Volume? {
        var device = AudioDeviceID(kAudioObjectUnknown)
        guard readAudioProperty(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice,
                                scope: kAudioObjectPropertyScopeGlobal, value: &device),
              device != kAudioObjectUnknown else { return nil }

        let scope = kAudioDevicePropertyScopeOutput
        var level: Float32 = 0
        guard readAudioProperty(device, kAudioHardwareServiceDeviceProperty_VirtualMainVolume, scope: scope, value: &level)
            || readAudioProperty(device, kAudioDevicePropertyVolumeScalar, scope: scope, value: &level),
              level.isFinite else { return nil }

        var mute: UInt32 = 0
        let hasMute = readAudioProperty(device, kAudioDevicePropertyMute, scope: scope, value: &mute)
        return Volume(device: device, level: Double(level), muted: hasMute && mute != 0)
    }

    private func readAudioProperty<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                                      scope: AudioObjectPropertyScope, value: inout T) -> Bool {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<T>.size)
        return withUnsafeMutableBytes(of: &value) { bytes in
            AudioObjectGetPropertyData(object, &address, 0, nil, &size, bytes.baseAddress!) == noErr
        }
    }

    private func writeAudioProperty<T>(_ device: AudioDeviceID, _ selector: AudioObjectPropertySelector, _ value: T) -> Bool {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioDevicePropertyScopeOutput,
                                                 mElement: kAudioObjectPropertyElementMain)
        return withUnsafeBytes(of: value) { bytes in
            AudioObjectSetPropertyData(device, &address, 0, nil, UInt32(bytes.count), bytes.baseAddress!) == noErr
        }
    }
}

struct AdjustmentView: View {
    let adjustment: SystemAdjustment
    private let segmentCount = 16

    var body: some View {
        HStack(spacing: 16) {
            Image(systemName: adjustment.symbol)
                .font(.system(size: 20, weight: .semibold))
                .frame(width: 28)
            HStack(spacing: 2) {
                ForEach(0..<segmentCount, id: \.self) { index in
                    let fill = min(1, max(0, adjustment.visibleLevel * Double(segmentCount) - Double(index)))
                    Capsule().fill(.white.opacity(0.25))
                        .overlay(alignment: .leading) {
                            Capsule().fill(.white.opacity(0.9))
                                .scaleEffect(x: fill, y: 1, anchor: .leading)
                        }
                }
            }
            .frame(height: 5)
            .animation(adjustment.isExternalBrightness ? .easeOut(duration: 0.2) : nil, value: adjustment.visibleLevel)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(adjustment.kind == .brightness ? "亮度" : "音量")
        .accessibilityValue(adjustment.muted ? "静音" : "\(Int((100 * adjustment.visibleLevel).rounded()))%")
    }
}
