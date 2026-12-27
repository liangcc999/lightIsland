import AppKit
import ApplicationServices
import IOKit

enum AccessibilityPermission {
    static var isGranted: Bool { AXIsProcessTrusted() }

    static func openSettings() {
        if let settings = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"),
           NSWorkspace.shared.open(settings) { return }

        let prompt = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([prompt: true] as CFDictionary)
    }
}

enum AdjustmentKey: Int {
    case volumeUp = 0
    case volumeDown = 1
    case brightnessUp = 2
    case brightnessDown = 3
    case mute = 7

    var direction: Double { self == .volumeDown || self == .brightnessDown ? -1 : 1 }
}

final class AdjustmentKeyTap {
    private let handle: (AdjustmentKey, Double) -> Bool
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?

    init(handle: @escaping (AdjustmentKey, Double) -> Bool) {
        self.handle = handle
    }

    var isAuthorized: Bool { AccessibilityPermission.isGranted }
    var isActive: Bool { tap.map { CGEvent.tapIsEnabled(tap: $0) } ?? false }

    func refreshAuthorization() {
        guard isAuthorized else { stop(); return }
        guard tap == nil else { return }

        let events = CGEventMask(1) << NSEvent.EventType.systemDefined.rawValue
        let callback: CGEventTapCallBack = { _, type, event, context in
            guard let context else { return Unmanaged.passUnretained(event) }
            let monitor = Unmanaged<AdjustmentKeyTap>.fromOpaque(context).takeUnretainedValue()
            return monitor.process(type, event) ? nil : Unmanaged.passUnretained(event)
        }
        let context = Unmanaged.passUnretained(self).toOpaque()
        let tap = CGEvent.tapCreate(tap: .cghidEventTap, place: .headInsertEventTap, options: .defaultTap,
                                    eventsOfInterest: events, callback: callback, userInfo: context)
            ?? CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                 eventsOfInterest: events, callback: callback, userInfo: context)
        guard let tap, let source = CFMachPortCreateRunLoopSource(nil, tap, 0) else { return }
        self.tap = tap
        self.source = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
    }

    func requestAuthorization() {
        refreshAuthorization()
        guard !isActive else { return }
        AccessibilityPermission.openSettings()
    }

    func stop() {
        guard let tap else { return }
        CGEvent.tapEnable(tap: tap, enable: false)
        CFMachPortInvalidate(tap)
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        source = nil
        self.tap = nil
    }

    private func process(_ type: CGEventType, _ event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout, let tap {
            CGEvent.tapEnable(tap: tap, enable: true)
            return false
        }
        guard type.rawValue == NSEvent.EventType.systemDefined.rawValue,
              let event = NSEvent(cgEvent: event), event.subtype.rawValue == NX_SUBTYPE_AUX_CONTROL_BUTTONS,
              (event.data1 >> 8) & 0xff == 0x0a,
              let key = AdjustmentKey(rawValue: (event.data1 >> 16) & 0xffff) else { return false }

        let flags = event.modifierFlags
        guard flags.intersection([.command, .control]).isEmpty,
              !flags.contains(.option) || flags.contains(.shift) else { return false }
        if key == .mute && event.data1 & 1 != 0 { return true }
        let step = flags.contains([.option, .shift]) ? 1.0 / 64 : 1.0 / 16
        return handle(key, step)
    }
}
