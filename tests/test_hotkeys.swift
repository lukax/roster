import AppKit
import Carbon.HIToolbox

@main enum HotkeyChecks {
    @MainActor static func main() {
        let space = UInt16(kVK_Space), r = UInt16(kVK_ANSI_R)
        let quick = GlobalHotkey.Action.quickAsk.suggestion
        let selection = GlobalHotkey.Action.selection.suggestion
        precondition(quick == GlobalShortcut(keyCode: space, flags: .option))
        precondition(selection == GlobalShortcut(keyCode: space, flags: [.option, .shift, .capsLock]))
        precondition(GlobalShortcut(storedValue: "optionSpace") == quick)
        precondition(GlobalShortcut(storedValue: "commandShiftR") == GlobalShortcut(keyCode: r, flags: [.command, .shift]))
        precondition(GlobalShortcut(storedValue: "controlOptionR") == GlobalShortcut(keyCode: r, flags: [.control, .option]))
        for raw in ["", "off", "bad", "-1:256", "49:0", "49:1", "49:512", "49:2048:", "49:2048:512"] {
            precondition(GlobalShortcut(storedValue: raw) == nil, "Unsafe or invalid saved shortcut: \(raw)")
        }
        for flags: NSEvent.ModifierFlags in [[], .capsLock, .shift, [.function, .control, .option]] {
            precondition(GlobalShortcut(keyCode: space, flags: flags) == nil)
        }
        for code in [kVK_ANSI_Q, kVK_ANSI_V, kVK_ANSI_K, kVK_ANSI_F] {
            precondition(GlobalShortcut(keyCode: UInt16(code), flags: .command) == nil)
        }
        for code in [kVK_Escape, kVK_Tab, kVK_Delete, kVK_Return, kVK_Option] {
            precondition(GlobalShortcut(keyCode: UInt16(code), flags: [.option, .control]) == nil)
        }
        let spotlight = GlobalShortcut(keyCode: space, flags: .command)!
        var systemKey: [String: Any] = [kHISymbolicHotKeyCode: NSNumber(value: kVK_Space),
                                        kHISymbolicHotKeyModifiers: NSNumber(value: cmdKey), kHISymbolicHotKeyEnabled: true]
        precondition(spotlight.conflicts(with: [systemKey]) && !quick.conflicts(with: [systemKey]))
        systemKey[kHISymbolicHotKeyEnabled] = false
        precondition(!spotlight.conflicts(with: [systemKey]), "Disabled Spotlight shortcut should be assignable")

        let suite = "RosterHotkeyChecks.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var reserved: Set<String> = [spotlight.storedValue]
        let hotkeys = GlobalHotkey(defaults: defaults) { key, _ in
            guard reserved.insert(key.storedValue).inserted else { return nil }
            return { reserved.remove(key.storedValue) }
        }
        var calls: [GlobalHotkey.Action] = []
        hotkeys.onTrigger = { calls.append(.quickAsk) }
        hotkeys.onSelection = { calls.append(.selection) }
        hotkeys.applySaved()
        precondition(hotkeys.shortcut(for: .quickAsk) == nil && hotkeys.shortcut(for: .selection) == nil)
        precondition(!hotkeys.enabled)
        defaults.set("optionSpace", forKey: "globalSummonHotkey")
        hotkeys.applySaved()
        precondition(hotkeys.shortcut(for: .quickAsk) == quick && hotkeys.shortcut(for: .selection) == nil)
        hotkeys.apply(selection, to: .selection)
        hotkeys.startRecording(.quickAsk)
        hotkeys.setEnabled(false)
        hotkeys.applySaved()
        precondition(hotkeys.savedShortcut(for: .quickAsk) == quick && hotkeys.savedShortcut(for: .selection) == selection)
        precondition(hotkeys.shortcut(for: .quickAsk) == nil && hotkeys.shortcut(for: .selection) == nil,
                     "Inspecting saved assignments must not activate disabled shortcuts")
        hotkeys.trigger(.quickAsk)
        hotkeys.trigger(.selection)
        precondition(!hotkeys.enabled && hotkeys.recording == nil && calls.isEmpty && reserved == [spotlight.storedValue])
        hotkeys.setEnabled(true)
        precondition(hotkeys.shortcut(for: .quickAsk) == quick && hotkeys.shortcut(for: .selection) == selection)
        hotkeys.startRecording(.selection)
        hotkeys.trigger(.quickAsk)
        precondition(calls.isEmpty && hotkeys.recording == nil && hotkeys.failures[.selection] != nil,
                     "Recording an active shortcut must report a conflict instead of opening Quick Ask")
        hotkeys.apply(selection, to: .quickAsk)
        precondition(hotkeys.failures[.quickAsk] != nil && hotkeys.shortcut(for: .quickAsk) == quick)
        hotkeys.apply(spotlight, to: .selection)
        precondition(hotkeys.failures[.selection] != nil && hotkeys.shortcut(for: .selection) == selection)
        hotkeys.trigger(.selection)
        hotkeys.trigger(.quickAsk)
        precondition(calls == [.selection, .quickAsk])
        hotkeys.unregister()
        precondition(reserved == [spotlight.storedValue])
        hotkeys.applySaved()
        precondition(hotkeys.shortcut(for: .quickAsk) == quick && hotkeys.shortcut(for: .selection) == selection,
                     "Failed changes must preserve both saved shortcuts")
        let custom = GlobalShortcut(keyCode: UInt16(kVK_ANSI_J), flags: [.control, .shift, .command])!
        hotkeys.apply(custom, to: .quickAsk)
        precondition(!reserved.contains(quick.storedValue))
        hotkeys.apply(nil, to: .selection)
        hotkeys.unregister()
        hotkeys.applySaved()
        precondition(hotkeys.shortcut(for: .quickAsk) == custom && hotkeys.shortcut(for: .selection) == nil)
        hotkeys.trigger(.selection)
        precondition(calls == [.selection, .quickAsk], "A cleared shortcut must not invoke its action")
        hotkeys.unregister()
        reserved.insert(custom.storedValue)
        hotkeys.applySaved()
        precondition(hotkeys.failures[.quickAsk] != nil && hotkeys.shortcut(for: .quickAsk) == nil &&
                     hotkeys.savedShortcut(for: .quickAsk) == custom, "A startup conflict must keep the saved shortcut inspectable")
        print("Global shortcut checks passed")
    }
}
