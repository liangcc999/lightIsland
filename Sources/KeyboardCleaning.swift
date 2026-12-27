import AppKit
import ApplicationServices
import IOKit

final class KeyboardCleaning: ObservableObject {
    @Published private(set) var isActive = false
    @Published private(set) var hasPermission = AccessibilityPermission.isGranted
    @Published private(set) var couldNotStart = false

    private var eventTap: CFMachPort?
    private var eventSource: CFRunLoopSource?
    private var commandHold: DispatchWorkItem?

    func refreshPermission() {
        let granted = AccessibilityPermission.isGranted
        if hasPermission != granted { hasPermission = granted }
        if !granted && isActive { stop() }
    }

    func start() {
        guard !isActive else { return }
        refreshPermission()
        couldNotStart = false
        guard hasPermission else {
            AccessibilityPermission.openSettings()
            return
        }

        let systemDefined = UInt32(NSEvent.EventType.systemDefined.rawValue)
        let mask = [CGEventType.keyDown.rawValue, CGEventType.keyUp.rawValue, CGEventType.flagsChanged.rawValue, systemDefined]
            .reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1) }
        let callback: CGEventTapCallBack = { _, type, event, context in
            guard let context else { return Unmanaged.passUnretained(event) }
            let cleaning = Unmanaged<KeyboardCleaning>.fromOpaque(context).takeUnretainedValue()
            return cleaning.shouldSuppress(type, event) ? nil : Unmanaged.passUnretained(event)
        }

        let context = Unmanaged.passUnretained(self).toOpaque()
        let tap = CGEvent.tapCreate(tap: .cghidEventTap, place: .headInsertEventTap, options: .defaultTap,
                                    eventsOfInterest: mask, callback: callback, userInfo: context)
            ?? CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                 eventsOfInterest: mask, callback: callback, userInfo: context)
        guard let tap, let source = CFMachPortCreateRunLoopSource(nil, tap, 0) else {
            couldNotStart = true
            return
        }

        eventTap = tap
        eventSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        guard CGEvent.tapIsEnabled(tap: tap) else {
            stop()
            couldNotStart = true
            return
        }
        isActive = true
    }

    func stop() {
        commandHold?.cancel()
        commandHold = nil
        if let eventTap {
            CGEvent.tapEnable(tap: eventTap, enable: false)
            CFMachPortInvalidate(eventTap)
        }
        if let eventSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), eventSource, .commonModes) }
        eventTap = nil
        eventSource = nil
        if isActive { isActive = false }
    }

    private func shouldSuppress(_ type: CGEventType, _ event: CGEvent) -> Bool {
        guard isActive else { return false }
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            if let eventTap {
                DispatchQueue.main.async { [weak self] in
                    if self?.eventTap === eventTap { self?.stop() }
                }
            }
            return false
        case .flagsChanged:
            updateCommandHold(flags: event.flags.rawValue)
            return true
        case .keyDown, .keyUp:
            return true
        default:
            guard type.rawValue == NSEvent.EventType.systemDefined.rawValue,
                  let event = NSEvent(cgEvent: event) else { return false }
            return event.subtype.rawValue == NX_SUBTYPE_AUX_CONTROL_BUTTONS || event.subtype.rawValue == NX_SUBTYPE_POWER_KEY
        }
    }

    private func updateCommandHold(flags: UInt64) {
        let commands = UInt64(NX_DEVICELCMDKEYMASK | NX_DEVICERCMDKEYMASK)
        guard flags & commands == commands else {
            commandHold?.cancel()
            commandHold = nil
            return
        }
        guard commandHold == nil else { return }
        let hold = DispatchWorkItem { [weak self] in self?.stop() }
        commandHold = hold
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: hold)
    }
}
