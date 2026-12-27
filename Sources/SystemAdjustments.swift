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

    var visibleLevel: Double { muted ? 0 : min(1, max(0, level)) }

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

    private var displayID: CGDirectDisplayID?
    private var lastVolume: Volume?
    private var timer: Timer?
    private var dismissal: DispatchWorkItem?
    private var nextAuthorizationCheck: TimeInterval = 0
    private var keyboardCleaningActive = false
    private lazy var keyTap = AdjustmentKeyTap { [weak self] key, step in
        self?.apply(key, step: step) ?? false
    }

    func requestHUDReplacement() {
        guard timer != nil, !keyboardCleaningActive else { return }
        keyTap.requestAuthorization()
        refreshKeyAuthorization()
    }

    func start(displayID: CGDirectDisplayID) {
        setDisplay(displayID)
        guard timer == nil else { return }
        let timer = Timer(timeInterval: 0.15, repeats: true) { [weak self] _ in self?.sample() }
        timer.tolerance = 0.03
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        refreshKeyAuthorization()
        lastVolume = keyTap.isActive ? readVolume() : nil
    }

    func setDisplay(_ id: CGDirectDisplayID) {
        displayID = id
    }

    func setKeyboardCleaningActive(_ active: Bool) {
        keyboardCleaningActive = active
        refreshKeyAuthorization()
        lastVolume = keyTap.isActive ? readVolume() : nil
    }

    func stop() {
        keyTap.stop()
        timer?.invalidate()
        timer = nil
        dismissal?.cancel()
        dismissal = nil
        lastVolume = nil
        current = nil
    }

    private func sample() {
        if ProcessInfo.processInfo.systemUptime >= nextAuthorizationCheck { refreshKeyAuthorization() }
        guard keyTap.isActive else { lastVolume = nil; return }
        let volume = readVolume()
        defer { lastVolume = volume }

        if let volume, let lastVolume, volume.device == lastVolume.device, volume != lastVolume {
            present(SystemAdjustment(kind: .volume, level: volume.level, muted: volume.muted))
        }
    }

    func refreshKeyAuthorization() {
        guard timer != nil else { return }
        nextAuthorizationCheck = ProcessInfo.processInfo.systemUptime + 2
        if keyboardCleaningActive { keyTap.stop() } else { keyTap.refreshAuthorization() }
        let authorized = keyTap.isAuthorized
        if hasHUDReplacementPermission != authorized { hasHUDReplacementPermission = authorized }
    }

    private func apply(_ key: AdjustmentKey, step: Double) -> Bool {
        switch key {
        case .brightnessUp, .brightnessDown:
            guard let displayID, let current = readBrightness(), let write = Self.writeBrightness else { return false }
            let target = min(1, max(0, current + key.direction * step))
            guard target == current || write(displayID, Float(target)) == 0 else { return false }
            let level = readBrightness() ?? target
            present(SystemAdjustment(kind: .brightness, level: level))
        case .volumeUp, .volumeDown, .mute:
            guard let volume = readVolume() else { return false }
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

    private func readBrightness() -> Double? {
        guard let displayID, let read = Self.readBrightness else { return nil }
        var value: Float = 0
        guard read(displayID, &value) == 0, value.isFinite else { return nil }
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
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(adjustment.kind == .brightness ? "亮度" : "音量")
        .accessibilityValue(adjustment.muted ? "静音" : "\(Int((100 * adjustment.visibleLevel).rounded()))%")
    }
}
