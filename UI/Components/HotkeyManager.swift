import AppKit
import Carbon.HIToolbox
import Shared

enum HotkeyHoldReleasePolicy {
    static let shortTriggerTapGraceSeconds: TimeInterval = 0.45

    static func shouldReleaseActiveHoldOnKeyUp(
        eventType: CGEventType,
        keyMatches: Bool,
        isActiveHold: Bool,
        requiredModifiersStillPressed: Bool,
        elapsedSeconds: TimeInterval
    ) -> Bool {
        guard eventType == .keyUp && keyMatches && isActiveHold else {
            return false
        }

        if requiredModifiersStillPressed && elapsedSeconds < shortTriggerTapGraceSeconds {
            return false
        }

        return true
    }

    static func shouldReleaseActiveHoldOnModifierChange(
        eventType: CGEventType,
        isActiveHold: Bool,
        requiredModifiersStillPressed: Bool
    ) -> Bool {
        eventType == .flagsChanged && isActiveHold && !requiredModifiersStillPressed
    }
}

/// One hold shortcut from press to release. Times are event times, so a busy main thread
/// that handles a press late does not make a long hold look like a tap.
struct HotkeyHold {
    let requiredModifiers: NSEvent.ModifierFlags
    private(set) var startedAt: TimeInterval?

    var isActive: Bool { startedAt != nil }

    init(requiredModifiers: NSEvent.ModifierFlags) {
        self.requiredModifiers = requiredModifiers.intersection([.command, .shift, .option, .control])
    }

    mutating func press(at time: TimeInterval) {
        startedAt = time
    }

    /// Returns true when the hold ends. A quick tap of the key keeps the hold going until a
    /// modifier is let go, unless nothing is watching the modifiers.
    mutating func keyReleased(at time: TimeInterval, modifiers: NSEvent.ModifierFlags, modifiersAreWatched: Bool) -> Bool {
        guard let startedAt else { return false }
        let ends = !modifiersAreWatched || HotkeyHoldReleasePolicy.shouldReleaseActiveHoldOnKeyUp(
            eventType: .keyUp,
            keyMatches: true,
            isActiveHold: true,
            requiredModifiersStillPressed: modifiers.isSuperset(of: requiredModifiers),
            elapsedSeconds: time - startedAt
        )
        if ends { self.startedAt = nil }
        return ends
    }

    /// Returns true when the hold ends.
    mutating func modifiersChanged(to modifiers: NSEvent.ModifierFlags) -> Bool {
        guard HotkeyHoldReleasePolicy.shouldReleaseActiveHoldOnModifierChange(
            eventType: .flagsChanged,
            isActiveHold: isActive,
            requiredModifiersStillPressed: modifiers.isSuperset(of: requiredModifiers)
        ) else { return false }
        startedAt = nil
        return true
    }
}

/// How a saved shortcut maps to what macOS registers.
enum HotkeyMapping {
    /// Every key that types `key` on the current layout, so number-pad digits keep working.
    static func keyCodes(for key: String, nameOf: (UInt16) -> String) -> [UInt16] {
        (UInt16(0)..<128).filter { nameOf($0).lowercased() == key.lowercased() }
    }

    static func carbonModifiers(_ modifiers: NSEvent.ModifierFlags) -> UInt32 {
        var result = 0
        if modifiers.contains(.command) { result |= cmdKey }
        if modifiers.contains(.shift) { result |= shiftKey }
        if modifiers.contains(.option) { result |= optionKey }
        if modifiers.contains(.control) { result |= controlKey }
        return UInt32(result)
    }
}

/// Manages global keyboard shortcuts for the application. macOS matches them and tells
/// Retrace, so no key press waits for this process. Use on the main thread only.
/// Allows timeline to be triggered even when app is not in focus
public class HotkeyManager: NSObject {

    // MARK: - Singleton

    public static let shared = HotkeyManager()

    // MARK: - Properties

    private enum HotkeyRegistrationKind {
        case press(callback: () -> Void)
        case hold(onKeyDown: () -> Void, onKeyUp: () -> Void)
    }

    private struct HotkeyRegistration {
        let key: String
        let modifiers: NSEvent.ModifierFlags
        let kind: HotkeyRegistrationKind
    }

    private static let signature: OSType = 0x5254_5243 // "RTRC"

    /// Registered hotkeys by the number macOS reports back.
    /// Uses character-based lookup to support non-QWERTY keyboard layouts (DVORAK, Colemak, etc.)
    private var hotkeys: [UInt32: HotkeyRegistration] = [:]
    private var nextHotkeyID: UInt32 = 1
    private var systemReferences: [EventHotKeyRef] = []
    private var eventHandler: EventHandlerRef?
    private var holds: [UInt32: HotkeyHold] = [:]

    /// Listens for modifier changes only, and exists only while a hold shortcut is down.
    private var modifierTap: CFMachPort?
    private var modifierTapSource: CFRunLoopSource?

    /// Cached keyboard layout data. The CFData must be retained while using
    /// the UCKeyboardLayout pointer derived from its bytes.
    private var cachedLayoutData: CFData?

    // MARK: - Initialization

    private override init() {
        super.init()

        // Cache keyboard layout on init (main thread)
        refreshKeyboardLayoutCache()

        // Listen for keyboard layout changes
        setupKeyboardLayoutObserver()
    }

    deinit {
        DistributedNotificationCenter.default().removeObserver(self)
    }

    // MARK: - Public API

    /// Register a global hotkey using key code (deprecated - use string-based registration)
    /// - Parameters:
    ///   - keyCode: The virtual key code
    ///   - modifiers: Modifier flags (command, shift, option, control)
    ///   - callback: Action to perform when hotkey is pressed
    @available(*, deprecated, message: "Use registerHotkey(key:modifiers:callback:) for keyboard layout compatibility")
    public func registerHotkey(
        keyCode: UInt16,
        modifiers: NSEvent.ModifierFlags,
        callback: @escaping () -> Void
    ) {
        // Convert key code to character string for layout-independent matching
        let key = stringForKeyCode(keyCode)
        registerHotkey(key: key, modifiers: modifiers, callback: callback)
    }

    /// Register hotkey using string key representation
    /// - Parameters:
    ///   - key: Key string (e.g., "Space", "T", "D")
    ///   - modifiers: Modifier flags
    ///   - callback: Action to perform
    /// - Note: Uses character-based matching to support all keyboard layouts (DVORAK, Colemak, etc.)
    public func registerHotkey(
        key: String,
        modifiers: NSEvent.ModifierFlags,
        callback: @escaping () -> Void
    ) {
        Log.info("[HotkeyManager] Registering hotkey: key='\(key)' modifiers=\(modifierDescription(modifiers))", category: .ui)
        add(HotkeyRegistration(key: key, modifiers: modifiers, kind: .press(callback: callback)))
    }

    /// Register a hold hotkey with separate key-down and key-up callbacks.
    public func registerHoldHotkey(
        key: String,
        modifiers: NSEvent.ModifierFlags,
        onKeyDown: @escaping () -> Void,
        onKeyUp: @escaping () -> Void
    ) {
        Log.info("[HotkeyManager] Registering hold hotkey: key='\(key)' modifiers=\(modifierDescription(modifiers))", category: .ui)
        add(HotkeyRegistration(key: key, modifiers: modifiers, kind: .hold(onKeyDown: onKeyDown, onKeyUp: onKeyUp)))
    }

    /// Unregister all hotkeys
    public func unregisterAll() {
        dispatchPrecondition(condition: .onQueue(.main))
        Log.info("[HotkeyManager] Unregistering all hotkeys (count: \(hotkeys.count))", category: .ui)
        unregisterFromSystem()
        hotkeys.removeAll()
        holds.removeAll()
        stopWatchingModifiers()
    }

    /// Helper to describe modifiers for logging
    private func modifierDescription(_ modifiers: NSEvent.ModifierFlags) -> String {
        var parts: [String] = []
        if modifiers.contains(.command) { parts.append("Cmd") }
        if modifiers.contains(.shift) { parts.append("Shift") }
        if modifiers.contains(.option) { parts.append("Option") }
        if modifiers.contains(.control) { parts.append("Ctrl") }
        return parts.isEmpty ? "none" : parts.joined(separator: "+")
    }

    // MARK: - Keyboard Layout Cache

    /// Refresh the cached keyboard layout (MUST be called on main thread)
    private func refreshKeyboardLayoutCache() {
        dispatchPrecondition(condition: .onQueue(.main))

        guard let inputSource = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
              let layoutDataPtr = TISGetInputSourceProperty(inputSource, kTISPropertyUnicodeKeyLayoutData) else {
            Log.warning("[HotkeyManager] Failed to get keyboard layout data", category: .ui)
            return
        }

        let layoutData = unsafeBitCast(layoutDataPtr, to: CFData.self)
        cachedLayoutData = layoutData

        Log.debug("[HotkeyManager] Keyboard layout cache refreshed", category: .ui)
    }

    /// Set up observer for keyboard layout changes
    private func setupKeyboardLayoutObserver() {
        DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String),
            object: nil,
            queue: .main // Receive on main thread
        ) { [weak self] _ in
            Log.debug("[HotkeyManager] Keyboard layout changed, refreshing cache", category: .ui)
            self?.refreshKeyboardLayoutCache()
            self?.registerAllWithSystem()
        }
    }

    // MARK: - System Registration

    private func add(_ hotkey: HotkeyRegistration) {
        dispatchPrecondition(condition: .onQueue(.main))
        let id = nextHotkeyID
        nextHotkeyID += 1
        hotkeys[id] = hotkey
        if case .hold = hotkey.kind { holds[id] = HotkeyHold(requiredModifiers: hotkey.modifiers) }
        installEventHandlerIfNeeded()
        registerWithSystem(id: id, hotkey)
    }

    /// Key positions depend on the layout, so a layout change registers every shortcut again.
    private func registerAllWithSystem() {
        unregisterFromSystem()
        for (id, hotkey) in hotkeys.sorted(by: { $0.key < $1.key }) { registerWithSystem(id: id, hotkey) }
    }

    private func unregisterFromSystem() {
        systemReferences.forEach { UnregisterEventHotKey($0) }
        systemReferences.removeAll()
    }

    private func registerWithSystem(id: UInt32, _ hotkey: HotkeyRegistration) {
        let name = "key='\(hotkey.key)' modifiers=\(modifierDescription(hotkey.modifiers))"
        let keyCodes = HotkeyMapping.keyCodes(for: hotkey.key, nameOf: keyName)
        if keyCodes.isEmpty {
            Log.error("[HotkeyManager] No key on this keyboard layout types this hotkey: \(name)", category: .ui)
        }
        for keyCode in keyCodes {
            var status = register(keyCode, hotkey.modifiers, id: id, options: OptionBits(kEventHotKeyExclusive))
            if status == OSStatus(eventHotKeyExistsErr) {
                // macOS only admits to a clash when asked for exclusive use. Share it rather than lose it.
                Log.error("[HotkeyManager] Hotkey is already in use, probably by another app: \(name)", category: .ui)
                status = register(keyCode, hotkey.modifiers, id: id, options: OptionBits(kEventHotKeyNoOptions))
            }
            if status != noErr {
                Log.error("[HotkeyManager] Failed to register hotkey (\(status)): \(name)", category: .ui)
            }
        }
    }

    private func register(_ keyCode: UInt16, _ modifiers: NSEvent.ModifierFlags, id: UInt32, options: OptionBits) -> OSStatus {
        var reference: EventHotKeyRef?
        let status = RegisterEventHotKey(UInt32(keyCode), HotkeyMapping.carbonModifiers(modifiers),
                                         EventHotKeyID(signature: Self.signature, id: id),
                                         GetEventDispatcherTarget(), options, &reference)
        if let reference { systemReferences.append(reference) }
        return status
    }

    private func installEventHandlerIfNeeded() {
        guard eventHandler == nil else { return }
        let events = [kEventHotKeyPressed, kEventHotKeyReleased].map {
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32($0))
        }
        let status = InstallEventHandler(GetEventDispatcherTarget(), { _, event, context in
            guard let event, let context else { return OSStatus(eventNotHandledErr) }
            var id = EventHotKeyID()
            guard GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                    nil, MemoryLayout<EventHotKeyID>.size, nil, &id) == noErr,
                  id.signature == HotkeyManager.signature else { return OSStatus(eventNotHandledErr) }
            Unmanaged<HotkeyManager>.fromOpaque(context).takeUnretainedValue()
                .handleHotkey(id: id.id, isPressed: GetEventKind(event) == UInt32(kEventHotKeyPressed), at: GetEventTime(event))
            return noErr
        }, events.count, events, Unmanaged.passUnretained(self).toOpaque(), &eventHandler)
        if status != noErr {
            Log.error("[HotkeyManager] Failed to install the hotkey handler (\(status))", category: .ui)
        }
    }

    private func handleHotkey(id: UInt32, isPressed: Bool, at time: TimeInterval) {
        guard let hotkey = hotkeys[id] else { return }
        switch hotkey.kind {
        case .press(let callback):
            if isPressed { callback() }
        case .hold(let onKeyDown, let onKeyUp):
            if isPressed {
                holds[id]?.press(at: time)
                watchModifiers()
                Log.debug("[HotkeyManager] Hold hotkey pressed: key='\(hotkey.key)'", category: .ui)
                onKeyDown()
            } else if holds[id]?.keyReleased(
                at: time,
                modifiers: modifierFlags(from: CGEventSource.flagsState(.combinedSessionState)),
                modifiersAreWatched: modifierTap != nil
            ) == true {
                stopWatchingModifiers()
                Log.debug("[HotkeyManager] Hold hotkey released: key='\(hotkey.key)'", category: .ui)
                onKeyUp()
            }
        }
    }

    // MARK: - Modifier Release

    /// macOS reports the key of a shortcut going up, not a modifier. This tap cannot delay or
    /// change an event, and never sees which keys are typed.
    private func watchModifiers() {
        guard modifierTap == nil else { return }
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .tailAppendEventTap,
            options: .listenOnly,
            eventsOfInterest: CGEventMask(1 << CGEventType.flagsChanged.rawValue),
            callback: { _, type, event, context in
                if let context {
                    Unmanaged<HotkeyManager>.fromOpaque(context).takeUnretainedValue().modifierEvent(type, event)
                }
                return Unmanaged.passUnretained(event)
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            Log.error("[HotkeyManager] Cannot watch modifier keys; a hold ends when its key is released. Check accessibility permissions.", category: .ui)
            return
        }
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        modifierTap = tap
        modifierTapSource = source
    }

    private func stopWatchingModifiers() {
        guard let modifierTap, !holds.values.contains(where: \.isActive) else { return }
        CFMachPortInvalidate(modifierTap)
        if let modifierTapSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), modifierTapSource, .commonModes) }
        self.modifierTap = nil
        modifierTapSource = nil
    }

    private func modifierEvent(_ type: CGEventType, _ event: CGEvent) {
        var flags = event.flags
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let modifierTap { CGEvent.tapEnable(tap: modifierTap, enable: true) }
            // A change may have been missed while the tap was off.
            flags = CGEventSource.flagsState(.combinedSessionState)
        }
        for (id, hotkey) in hotkeys {
            guard case .hold(_, let onKeyUp) = hotkey.kind,
                  holds[id]?.modifiersChanged(to: modifierFlags(from: flags)) == true else { continue }
            Log.debug("[HotkeyManager] Hold hotkey released by modifier change: key='\(hotkey.key)'", category: .ui)
            onKeyUp()
        }
        stopWatchingModifiers()
    }

    private func modifierFlags(from flags: CGEventFlags) -> NSEvent.ModifierFlags {
        var modifiers: NSEvent.ModifierFlags = []
        if flags.contains(.maskCommand) { modifiers.insert(.command) }
        if flags.contains(.maskShift) { modifiers.insert(.shift) }
        if flags.contains(.maskAlternate) { modifiers.insert(.option) }
        if flags.contains(.maskControl) { modifiers.insert(.control) }
        return modifiers
    }

    /// Name of a key on the current keyboard layout, as saved in a shortcut.
    private func keyName(_ keyCode: UInt16) -> String {
        // Handle special keys that don't have character representations
        switch keyCode {
        case 49: return "Space"
        case 36: return "Return"
        case 48: return "Tab"
        case 53: return "Escape"
        case 51: return "Delete"
        case 123: return "Left"
        case 124: return "Right"
        case 125: return "Down"
        case 126: return "Up"
        // Function keys
        case 122: return "F1"
        case 120: return "F2"
        case 99: return "F3"
        case 118: return "F4"
        case 96: return "F5"
        case 97: return "F6"
        case 98: return "F7"
        case 100: return "F8"
        case 101: return "F9"
        case 109: return "F10"
        case 103: return "F11"
        case 111: return "F12"
        default:
            break
        }

        // Use UCKeyTranslate to get the keyboard-layout-aware base character
        // without any modifier influence.
        // UCKeyTranslate with modifierKeyState=0 gives us the true base character,
        // respecting Dvorak/Colemak/etc. layouts.
        //
        // IMPORTANT: Derive the pointer from a local reference so memory stays valid
        // for the full translate call.
        if let layoutData = cachedLayoutData {
            let keyboardLayout = unsafeBitCast(
                CFDataGetBytePtr(layoutData),
                to: UnsafePointer<UCKeyboardLayout>.self
            )
            var deadKeyState: UInt32 = 0
            var length: Int = 0
            var chars = [UniChar](repeating: 0, count: 4)
            let status = UCKeyTranslate(
                keyboardLayout,
                keyCode,
                UInt16(kUCKeyActionDown),
                0, // No modifiers
                UInt32(LMGetKbdType()),
                UInt32(kUCKeyTranslateNoDeadKeysMask),
                &deadKeyState,
                4,
                &length,
                &chars
            )
            if status == noErr, length > 0 {
                return String(utf16CodeUnits: chars, count: length).uppercased()
            }
        }

        // Fallback: use positional key code mapping
        return stringForKeyCode(keyCode)
    }

    // MARK: - Key Code Mapping

    /// Convert a key code to its string representation (for special keys and fallback)
    /// - Note: This uses QWERTY positions for letter keys as a fallback only.
    ///         The primary lookup is character-based, via keyName(_:).
    private func stringForKeyCode(_ keyCode: UInt16) -> String {
        switch keyCode {
        case 49: return "Space"
        case 36: return "Return"
        case 48: return "Tab"
        case 53: return "Escape"
        case 51: return "Delete"
        case 123: return "Left"
        case 124: return "Right"
        case 125: return "Down"
        case 126: return "Up"
        // Function keys
        case 122: return "F1"
        case 120: return "F2"
        case 99: return "F3"
        case 118: return "F4"
        case 96: return "F5"
        case 97: return "F6"
        case 98: return "F7"
        case 100: return "F8"
        case 101: return "F9"
        case 109: return "F10"
        case 103: return "F11"
        case 111: return "F12"
        // Numbers
        case 18: return "1"
        case 19: return "2"
        case 20: return "3"
        case 21: return "4"
        case 23: return "5"
        case 22: return "6"
        case 26: return "7"
        case 28: return "8"
        case 25: return "9"
        case 29: return "0"
        // Letters (QWERTY positions - fallback only)
        case 0: return "A"
        case 11: return "B"
        case 8: return "C"
        case 2: return "D"
        case 14: return "E"
        case 3: return "F"
        case 5: return "G"
        case 4: return "H"
        case 34: return "I"
        case 38: return "J"
        case 40: return "K"
        case 37: return "L"
        case 46: return "M"
        case 45: return "N"
        case 31: return "O"
        case 35: return "P"
        case 12: return "Q"
        case 15: return "R"
        case 1: return "S"
        case 17: return "T"
        case 32: return "U"
        case 9: return "V"
        case 13: return "W"
        case 7: return "X"
        case 16: return "Y"
        case 6: return "Z"
        default:
            return "Key\(keyCode)"
        }
    }

    private func keyCodeForString(_ key: String) -> UInt16 {
        switch key.lowercased() {
        case "space": return 49
        case "return", "enter": return 36
        case "tab": return 48
        case "escape", "esc": return 53
        case "delete", "backspace": return 51
        case "left", "leftarrow": return 123
        case "right", "rightarrow": return 124
        case "down", "downarrow": return 125
        case "up", "uparrow": return 126

        // Letters
        case "a": return 0
        case "b": return 11
        case "c": return 8
        case "d": return 2
        case "e": return 14
        case "f": return 3
        case "g": return 5
        case "h": return 4
        case "i": return 34
        case "j": return 38
        case "k": return 40
        case "l": return 37
        case "m": return 46
        case "n": return 45
        case "o": return 31
        case "p": return 35
        case "q": return 12
        case "r": return 15
        case "s": return 1
        case "t": return 17
        case "u": return 32
        case "v": return 9
        case "w": return 13
        case "x": return 7
        case "y": return 16
        case "z": return 6

        // Numbers
        case "0": return 29
        case "1": return 18
        case "2": return 19
        case "3": return 20
        case "4": return 21
        case "5": return 23
        case "6": return 22
        case "7": return 26
        case "8": return 28
        case "9": return 25

        // Function keys
        case "f1": return 122
        case "f2": return 120
        case "f3": return 99
        case "f4": return 118
        case "f5": return 96
        case "f6": return 97
        case "f7": return 98
        case "f8": return 100
        case "f9": return 101
        case "f10": return 109
        case "f11": return 103
        case "f12": return 111

        default:
            // Try to get key code from first character
            if let char = key.lowercased().first {
                return keyCodeForCharacter(char)
            }
            return 0
        }
    }

    private func keyCodeForCharacter(_ char: Character) -> UInt16 {
        let keyMap: [Character: UInt16] = [
            "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7,
            "c": 8, "v": 9, "b": 11, "q": 12, "w": 13, "e": 14, "r": 15,
            "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22,
            "5": 23, "=": 24, "9": 25, "7": 26, "-": 27, "8": 28, "0": 29,
            "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "l": 37,
            "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44,
            "n": 45, "m": 46, ".": 47
        ]
        return keyMap[char] ?? 0
    }
}
