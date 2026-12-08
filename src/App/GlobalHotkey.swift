import AppKit
import Combine
import Carbon.HIToolbox

enum HotkeyPreset: String, CaseIterable, Identifiable {
    case off = "off"
    case optionSpace = "optionSpace"
    case controlOptionR = "controlOptionR"
    case commandShiftR = "commandShiftR"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .off: return "Off"
        case .optionSpace: return "⌥Space"
        case .controlOptionR: return "⌃⌥R"
        case .commandShiftR: return "⌘⇧R"
        }
    }

    fileprivate var keyCode: UInt32? {
        switch self {
        case .off: return nil
        case .optionSpace: return UInt32(kVK_Space)
        case .controlOptionR, .commandShiftR: return UInt32(kVK_ANSI_R)
        }
    }

    fileprivate var modifiers: UInt32 {
        switch self {
        case .off: return 0
        case .optionSpace: return UInt32(optionKey)
        case .controlOptionR: return UInt32(controlKey | optionKey)
        case .commandShiftR: return UInt32(cmdKey | shiftKey)
        }
    }
}

@MainActor
final class GlobalHotkey: ObservableObject {
    static let shared = GlobalHotkey()
    static let defaultsKey = "globalSummonHotkey"

    var onTrigger: (() -> Void)?
    private var hotKeyRef: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?
    @Published private(set) var current = HotkeyPreset.off
    @Published private(set) var failure: String?

    func applySaved() {
        let raw = UserDefaults.standard.string(forKey: Self.defaultsKey) ?? HotkeyPreset.off.rawValue
        apply(HotkeyPreset(rawValue: raw) ?? .off)
    }

    func apply(_ preset: HotkeyPreset) {
        failure = nil
        if preset == current { return }
        if let code = preset.keyCode {
            installHandlerIfNeeded()
            var ref: EventHotKeyRef?
            let id = EventHotKeyID(signature: 0x52535452, id: UInt32(HotkeyPreset.allCases.firstIndex(of: preset)!))
            guard handlerRef != nil, RegisterEventHotKey(code, preset.modifiers, id, GetApplicationEventTarget(), 0, &ref) == noErr,
                  let ref else {
                failure = "Could not register \(preset.label). It may already be in use."
                return
            }
            unregister()
            hotKeyRef = ref
        } else { unregister() }
        current = preset
        UserDefaults.standard.set(preset.rawValue, forKey: Self.defaultsKey)
    }

    func unregister() {
        if let ref = hotKeyRef {
            UnregisterEventHotKey(ref)
            current = .off
            hotKeyRef = nil
        }
    }

    private func installHandlerIfNeeded() {
        guard handlerRef == nil else { return }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let callback: EventHandlerUPP = { _, _, _ in
            Task { @MainActor in GlobalHotkey.shared.onTrigger?() }
            return noErr
        }
        InstallEventHandler(GetApplicationEventTarget(), callback, 1, &spec, nil, &handlerRef)
    }
}
