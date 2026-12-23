import AppKit
import Combine
import Carbon.HIToolbox

struct GlobalShortcut: Equatable {
    let code: UInt32
    let modifiers: UInt32

    init?(keyCode: UInt16, flags: NSEvent.ModifierFlags) {
        guard flags.isDisjoint(with: [.function, .numericPad, .help]) else { return nil }
        var modifiers = 0
        if flags.contains(.control) { modifiers |= controlKey }
        if flags.contains(.option) { modifiers |= optionKey }
        if flags.contains(.shift) { modifiers |= shiftKey }
        if flags.contains(.command) { modifiers |= cmdKey }
        self.init(code: Int(keyCode), modifiers: modifiers)
    }

    private init?(code: Int, modifiers: Int) {
        // Only the typing keys and Space. Don't turn a plain character, a menu
        // equivalent like ⌘Q, or a terminal control character into a global key.
        switch code {
        case kVK_ANSI_A..<kVK_Return, kVK_ANSI_L..<kVK_Tab, kVK_ANSI_Grave, kVK_Space: break
        default: return nil
        }
        guard modifiers & ~(controlKey | optionKey | shiftKey | cmdKey) == 0,
              modifiers & (controlKey | optionKey | cmdKey) != 0,
              code == kVK_Space || modifiers.nonzeroBitCount >= 2 else { return nil }
        if modifiers & cmdKey != 0 {
            if code == kVK_ANSI_Q { return nil } // Quit, lock, log out
            if modifiers == cmdKey | shiftKey, code == kVK_ANSI_Z || code == kVK_ANSI_H { return nil }
        }
        self.code = UInt32(code)
        self.modifiers = UInt32(modifiers)
    }

    var storedValue: String { "\(code):\(modifiers)" }

    init?(storedValue: String) {
        switch storedValue {
        case "optionSpace": self.init(code: kVK_Space, modifiers: optionKey)
        case "controlOptionR": self.init(code: kVK_ANSI_R, modifiers: controlKey | optionKey)
        case "commandShiftR": self.init(code: kVK_ANSI_R, modifiers: cmdKey | shiftKey)
        default:
            let parts = storedValue.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count == 2, let code = Int(parts[0]), let modifiers = Int(parts[1]) else { return nil }
            self.init(code: code, modifiers: modifiers)
        }
    }

    var label: String {
        var label = ""
        if modifiers & UInt32(controlKey) != 0 { label += "⌃" }
        if modifiers & UInt32(shiftKey) != 0 { label += "⇧" }
        if modifiers & UInt32(optionKey) != 0 { label += "⌥" }
        if modifiers & UInt32(cmdKey) != 0 { label += "⌘" }
        return label + (code == kVK_Space ? "Space" : keyName)
    }

    // Carbon registers physical keys. Display the unmodified key in the user's
    // keyboard layout rather than assuming the US layout or showing e.g. ®.
    private var keyName: String {
        guard let source = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
              let property = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return "Key \(code)" }
        let data = Unmanaged<CFData>.fromOpaque(property).takeUnretainedValue()
        guard let bytes = CFDataGetBytePtr(data) else { return "Key \(code)" }
        let layout = UnsafeRawPointer(bytes).assumingMemoryBound(to: UCKeyboardLayout.self)
        var state: UInt32 = 0, count = 0
        var chars = [UniChar](repeating: 0, count: 4)
        let status = withExtendedLifetime(data) {
            UCKeyTranslate(layout, UInt16(code), UInt16(kUCKeyActionDisplay), 0, UInt32(LMGetKbdType()),
                           OptionBits(kUCKeyTranslateNoDeadKeysMask), &state, chars.count, &count, &chars)
        }
        guard status == noErr, count > 0 else { return "Key \(code)" }
        return String(utf16CodeUnits: chars, count: count).uppercased()
    }

    func conflicts(with systemKeys: [[String: Any]]) -> Bool {
        systemKeys.contains { key in
            key[kHISymbolicHotKeyEnabled] as? Bool == true && key[kHISymbolicHotKeyCode] as? UInt32 == code &&
                key[kHISymbolicHotKeyModifiers] as? UInt32 == modifiers
        }
    }
}

@MainActor
final class GlobalHotkey: ObservableObject {
    enum Action: UInt32, CaseIterable {
        case quickAsk = 1, selection

        var title: String { self == .quickAsk ? "Quick Ask" : "Ask About Selection" }
        var defaultsKey: String { self == .quickAsk ? "globalSummonHotkey" : "globalSelectionHotkey" }
        var suggestion: GlobalShortcut {
            GlobalShortcut(keyCode: UInt16(kVK_Space), flags: self == .quickAsk ? .option : [.shift, .option])!
        }
    }

    static let shared = GlobalHotkey(defaults: .standard, register: registerGlobal)
    var onTrigger: (() -> Void)?
    var onSelection: (() -> Void)?
    private let defaults: UserDefaults
    private let register: (GlobalShortcut, Action) -> (() -> Void)?
    @Published private var active: [Action: (shortcut: GlobalShortcut, release: () -> Void)] = [:]
    @Published private(set) var failures: [Action: String] = [:]
    @Published private(set) var recording: Action?
    @Published private(set) var enabled = false
    private static let enabledKey = "globalShortcutsEnabled"
    private var monitor: Any?

    init(defaults: UserDefaults, register: @escaping (GlobalShortcut, Action) -> (() -> Void)?) {
        self.defaults = defaults
        self.register = register
    }

    func shortcut(for action: Action) -> GlobalShortcut? { active[action]?.shortcut }

    func savedShortcut(for action: Action) -> GlobalShortcut? {
        defaults.string(forKey: action.defaultsKey).flatMap(GlobalShortcut.init(storedValue:))
    }

    func setEnabled(_ value: Bool) {
        defaults.set(value, forKey: Self.enabledKey)
        applySaved()
    }

    func applySaved() {
        // Before the master switch, a saved binding was the opt-in.
        enabled = defaults.object(forKey: Self.enabledKey) as? Bool ?? Action.allCases.contains { savedShortcut(for: $0) != nil }
        guard enabled else {
            unregister()
            failures.removeAll()
            return
        }
        for action in Action.allCases {
            if let shortcut = savedShortcut(for: action) {
                apply(shortcut, to: action)
            }
        }
    }

    func apply(_ shortcut: GlobalShortcut?, to action: Action) {
        guard enabled else { return }
        cancelRecording()
        failures[action] = nil
        guard let shortcut else {
            active.removeValue(forKey: action)?.release()
            defaults.removeObject(forKey: action.defaultsKey)
            return
        }
        guard active[action]?.shortcut != shortcut else { return }
        if let other = active.first(where: { $0.value.shortcut == shortcut }) {
            failures[action] = "Already assigned to \(other.key.title). Clear it there first."
            return
        }
        // Reserve the new key before giving up the working key or its saved value.
        guard let release = register(shortcut, action) else {
            failures[action] = "Couldn’t register \(shortcut.label). Check System Settings → Keyboard → Keyboard Shortcuts and other apps."
            return
        }
        active[action]?.release()
        active[action] = (shortcut, release)
        defaults.set(shortcut.storedValue, forKey: action.defaultsKey)
    }

    func unregister() {
        cancelRecording()
        for entry in active.values { entry.release() }
        active.removeAll()
    }

    func startRecording(_ action: Action) {
        guard enabled else { return }
        cancelRecording()
        failures[action] = nil
        recording = action
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self else { return event }
            guard event.type == .keyDown, event.keyCode != kVK_Tab else {
                self.cancelRecording()
                return event
            }
            if event.isARepeat { return nil }
            self.cancelRecording()
            if event.keyCode == kVK_Escape { return nil }
            if let shortcut = GlobalShortcut(keyCode: event.keyCode, flags: event.modifierFlags) {
                self.apply(shortcut, to: action)
            } else {
                self.failures[action] = "Choose two modifiers and a typing key, or use Space with ⌃, ⌥ or ⌘. Avoid standard app shortcuts."
            }
            return nil
        }
    }

    func cancelRecording() {
        guard let monitor else { return }
        NSEvent.removeMonitor(monitor)
        self.monitor = nil
        recording = nil
    }

    func trigger(_ action: Action) {
        guard let shortcut = active[action]?.shortcut else { return }
        // Already-registered keys arrive here instead of the local keyDown monitor.
        if let recording { apply(shortcut, to: recording); return }
        switch action {
        case .quickAsk: onTrigger?()
        case .selection: onSelection?()
        }
    }

    private static let handler: EventHandlerRef? = {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let callback: EventHandlerUPP = { _, event, _ in
            var id = EventHotKeyID()
            guard GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                    nil, MemoryLayout<EventHotKeyID>.size, nil, &id) == noErr,
                  id.signature == 0x52535452, let action = Action(rawValue: id.id) else { return OSStatus(eventNotHandledErr) }
            Task { @MainActor in GlobalHotkey.shared.trigger(action) }
            return noErr
        }
        var ref: EventHandlerRef?
        InstallEventHandler(GetApplicationEventTarget(), callback, 1, &spec, nil, &ref)
        return ref
    }()

    private static func registerGlobal(_ shortcut: GlobalShortcut, action: Action) -> (() -> Void)? {
        var keys: Unmanaged<CFArray>?
        guard CopySymbolicHotKeys(&keys) == noErr, let systemKeys = keys?.takeRetainedValue() as? [[String: Any]],
              !shortcut.conflicts(with: systemKeys), handler != nil else { return nil }
        let id = EventHotKeyID(signature: 0x52535452, id: action.rawValue)
        var ref: EventHotKeyRef?
        guard RegisterEventHotKey(shortcut.code, shortcut.modifiers, id, GetApplicationEventTarget(),
                                  OptionBits(kEventHotKeyExclusive), &ref) == noErr, let ref else { return nil }
        return { UnregisterEventHotKey(ref) }
    }
}
