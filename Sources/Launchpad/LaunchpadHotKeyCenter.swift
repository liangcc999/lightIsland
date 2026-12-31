import AppKit
import Carbon
import Combine

struct LaunchpadShortcut: Equatable {
    static let defaultsKey = "LaunchpadShortcut"
    static let defaultValue = Self(keyCode: 49, modifiers: .command)
    static let modifierMask: NSEvent.ModifierFlags = [.command, .option, .control, .shift]

    let keyCode: UInt16
    let modifiers: NSEvent.ModifierFlags

    static func load() -> Self? {
        guard let fields = UserDefaults.standard.array(forKey: defaultsKey) else { return defaultValue }
        guard fields.count == 2, let key = fields[0] as? Int, let code = UInt16(exactly: key),
              let mask = fields[1] as? Int, let raw = UInt(exactly: mask) else { return nil }
        let modifiers = NSEvent.ModifierFlags(rawValue: raw).intersection(modifierMask)
        guard !modifiers.isEmpty else { return nil }
        return Self(keyCode: code, modifiers: modifiers)
    }

    var displayName: String {
        let modifierName = [
            (NSEvent.ModifierFlags.control, "⌃"),
            (NSEvent.ModifierFlags.option, "⌥"),
            (NSEvent.ModifierFlags.shift, "⇧"),
            (NSEvent.ModifierFlags.command, "⌘")
        ]
        .filter { modifiers.contains($0.0) }
        .map(\.1)
        .joined()

        let keyName: String
        switch keyCode {
        case 49: keyName = "Space"
        case 36: keyName = "Return"
        case 48: keyName = "Tab"
        case 51: keyName = "Delete"
        case 53: keyName = "Esc"
        case 123: keyName = "←"
        case 124: keyName = "→"
        case 125: keyName = "↓"
        case 126: keyName = "↑"
        case 122: keyName = "F1"
        case 120: keyName = "F2"
        case 99: keyName = "F3"
        case 118: keyName = "F4"
        case 96: keyName = "F5"
        case 97: keyName = "F6"
        case 98: keyName = "F7"
        case 100: keyName = "F8"
        case 101: keyName = "F9"
        case 109: keyName = "F10"
        case 103: keyName = "F11"
        case 111: keyName = "F12"
        default:
            keyName = [
                0: "A", 1: "S", 2: "D", 3: "F", 4: "H", 5: "G", 6: "Z", 7: "X",
                8: "C", 9: "V", 11: "B", 12: "Q", 13: "W", 14: "E", 15: "R", 16: "Y",
                17: "T", 18: "1", 19: "2", 20: "3", 21: "4", 22: "6", 23: "5",
                24: "=", 25: "9", 26: "7", 27: "-", 28: "8", 29: "0", 30: "]", 31: "O",
                32: "U", 33: "[", 34: "I", 35: "P", 37: "L", 38: "J", 39: "'", 40: "K",
                41: ";", 42: "\\", 43: ",", 44: "/", 45: "N", 46: "M", 47: ".", 50: "`"
            ][Int(keyCode)] ?? "Key \(keyCode)"
        }
        return modifierName + keyName
    }
}

/// System-level hotkey via Carbon `RegisterEventHotKey`.
///
/// Unlike `NSEvent` monitors, this registers with the OS event dispatcher:
/// it works while LightIsland is in the background, does not require Accessibility,
/// and the key press is delivered as a hotkey event instead of a leaked keyDown.
@MainActor
final class LaunchpadHotKeyCenter: ObservableObject {
    static let shared = LaunchpadHotKeyCenter()

    var onPressed: (() -> Void)?

    @Published private(set) var shortcut = LaunchpadShortcut.load()
    @Published private(set) var isRegistered = false
    @Published private(set) var isSuspended = false
    @Published private(set) var lastStatus: OSStatus = noErr

    var showsRegistrationError: Bool {
        !isSuspended && !isRegistered && lastStatus != noErr
    }

    private var hotKeyRef: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?

    private init() {}

    func install() {
        if !isSuspended {
            registerShortcut()
        }
    }

    func uninstall() {
        unregister()
        if let handlerRef {
            RemoveEventHandler(handlerRef)
            self.handlerRef = nil
        }
    }

    func setSuspended(_ suspended: Bool) {
        guard isSuspended != suspended else { return }
        isSuspended = suspended
        if suspended {
            unregister()
        } else {
            registerShortcut()
        }
    }

    func setShortcut(_ shortcut: LaunchpadShortcut?) {
        self.shortcut = shortcut
        let settings = shortcut.map { [Int($0.keyCode), Int($0.modifiers.rawValue)] } ?? []
        UserDefaults.standard.set(settings, forKey: LaunchpadShortcut.defaultsKey)
        if !isSuspended {
            registerShortcut()
        }
    }

    private func registerShortcut() {
        unregister()
        lastStatus = noErr
        guard let shortcut else { return }
        installHandlerIfNeeded()
        guard handlerRef != nil else { return }
        register(keyCode: UInt32(shortcut.keyCode), modifiers: shortcut.modifiers)
    }

    nonisolated static func handleCarbonEvent(_ event: EventRef?) -> OSStatus {
        guard let event else {
            return OSStatus(eventNotHandledErr)
        }

        var hotKeyID = EventHotKeyID()
        let parameterError = GetEventParameter(
            event,
            EventParamName(kEventParamDirectObject),
            EventParamType(typeEventHotKeyID),
            nil,
            MemoryLayout<EventHotKeyID>.size,
            nil,
            &hotKeyID
        )
        guard parameterError == noErr,
              hotKeyID.signature == launchpadHotKeySignature,
              hotKeyID.id == launchpadHotKeyID,
              GetEventKind(event) == UInt32(kEventHotKeyPressed)
        else {
            return OSStatus(eventNotHandledErr)
        }

        DispatchQueue.main.async {
            LaunchpadHotKeyCenter.shared.handlePressed()
        }
        return noErr
    }

    private func handlePressed() {
        guard !isSuspended, isRegistered else { return }
        onPressed?()
    }

    private func register(keyCode: UInt32, modifiers: NSEvent.ModifierFlags) {
        let carbonModifiers = modifiers.launchpadCarbonFlags
        guard carbonModifiers != 0 else {
            lastStatus = OSStatus(paramErr)
            isRegistered = false
            return
        }
        guard let target = GetEventDispatcherTarget() else {
            lastStatus = OSStatus(eventInternalErr)
            isRegistered = false
            return
        }

        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(
            keyCode,
            carbonModifiers,
            EventHotKeyID(signature: launchpadHotKeySignature, id: launchpadHotKeyID),
            target,
            0,
            &ref
        )
        lastStatus = status
        if status == noErr, let ref {
            hotKeyRef = ref
            isRegistered = true
        } else {
            isRegistered = false
        }
    }

    private func unregister() {
        if let hotKeyRef {
            UnregisterEventHotKey(hotKeyRef)
            self.hotKeyRef = nil
        }
        isRegistered = false
    }

    private func installHandlerIfNeeded() {
        guard handlerRef == nil else { return }
        guard let target = GetEventDispatcherTarget() else {
            lastStatus = OSStatus(eventInternalErr)
            return
        }

        var eventSpec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        var handler: EventHandlerRef?
        let status = InstallEventHandler(
            target,
            launchpadHotKeyEventHandler,
            1,
            &eventSpec,
            nil,
            &handler
        )
        if status == noErr {
            handlerRef = handler
        } else {
            lastStatus = status
        }
    }
}

private func launchpadHotKeyEventHandler(
    _ callRef: EventHandlerCallRef?,
    _ event: EventRef?,
    _ userData: UnsafeMutableRawPointer?
) -> OSStatus {
    LaunchpadHotKeyCenter.handleCarbonEvent(event)
}

private let launchpadHotKeySignature = fourCharCode("LIHK")
private let launchpadHotKeyID: UInt32 = 1

private func fourCharCode(_ string: String) -> FourCharCode {
    var result: FourCharCode = 0
    for char in string.utf16 {
        result = (result << 8) + FourCharCode(char)
    }
    return result
}

extension NSEvent.ModifierFlags {
    var launchpadCarbonFlags: UInt32 {
        var carbon: UInt32 = 0
        let flags = intersection(LaunchpadShortcut.modifierMask)
        if flags.contains(.command) { carbon |= UInt32(cmdKey) }
        if flags.contains(.option) { carbon |= UInt32(optionKey) }
        if flags.contains(.control) { carbon |= UInt32(controlKey) }
        if flags.contains(.shift) { carbon |= UInt32(shiftKey) }
        return carbon
    }
}
