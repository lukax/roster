import AppKit

let app = NSApplication.shared, controls = MainActor.assumeIsolated {
    #if PANEL_TEST
    Controls(pasteboard: panelTestPasteboard)
    #else
    Controls(pasteboard: .general)
    #endif
}
app.delegate = controls; app.setActivationPolicy(.accessory)
// This accessory app never shows a menu bar, but SwiftUI text fields only honor
// the standard edit key equivalents (⌘Z ⌘X ⌘C ⌘V ⌘A) when the equivalent exists
// in a real menu, so install an App + Edit menu bar for text entry.
let mainMenu = NSMenu()
let appItem = NSMenuItem()
let appMenu = NSMenu(title: "Roster")
appMenu.addItem(withTitle: "Quit Roster", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
appItem.submenu = appMenu
mainMenu.addItem(appItem)
let editItem = NSMenuItem()
let editMenu = NSMenu(title: "Edit")
editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
editMenu.addItem(.separator())
editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
editItem.submenu = editMenu
mainMenu.addItem(editItem)
NSApp.mainMenu = mainMenu
app.run()
