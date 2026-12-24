import AppKit
import ApplicationServices
import ScreenCaptureKit

enum ComputerPermission: String, CaseIterable {
    case accessibility = "Accessibility"
    case screen = "Screen Recording"

    var granted: Bool {
        switch self {
        case .accessibility: return AXIsProcessTrusted()
        case .screen: return CGPreflightScreenCaptureAccess()
        }
    }

    @MainActor func request() {
        switch self {
        case .accessibility:
            let prompt = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
            _ = AXIsProcessTrustedWithOptions([prompt: true] as CFDictionary)
        case .screen: _ = CGRequestScreenCaptureAccess()
        }
    }

    @MainActor func openSettings() -> Bool {
        let pane = self == .accessibility ? "Privacy_Accessibility" : "Privacy_ScreenCapture"
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?" + pane) else { return false }
        return NSWorkspace.shared.open(url)
    }
}

// Only display data crosses the model boundary. The executor retains the actual
// AX references; a completion can never supply a process, selector or coordinate.
struct ComputerWindow {
    struct Control: Equatable {
        enum Action: String { case press, fill }
        let role: String, label: String
        let action: Action?
        var selectedValue: String?
        var description: String { "\(role) · \(label)" + (selectedValue.map { ": \($0)" } ?? "") }

        // Never read a field's contents for display. Only fixed-choice menus expose
        // their selection, and a menu button isn't a new executable action.
        static func read(role: String, allowActions: Bool, value: (String) -> Any?, writable: () -> Bool) -> Self? {
            let field = role == kAXTextFieldRole
            let menu = role == kAXPopUpButtonRole || role == kAXMenuButtonRole
            let pressable = role == kAXButtonRole || role == kAXCheckBoxRole || role == kAXRadioButtonRole || role == kAXPopUpButtonRole
            guard field || pressable || menu || role == kAXStaticTextRole || role == "AXLink" else { return nil }
            func text(_ key: String) -> String? {
                guard let string = value(key) as? String, !string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
                return string
            }
            let selection = menu ? text(kAXValueAttribute) : nil
            let title = text(kAXTitleAttribute)
            let name = (menu ? text(kAXDescriptionAttribute) ?? title : title ?? text(kAXDescriptionAttribute))
                ?? text(kAXPlaceholderValueAttribute)
            guard var label = name ?? (role == kAXStaticTextRole ? text(kAXValueAttribute) : selection) else { return nil }
            if role == kAXCheckBoxRole || role == kAXRadioButtonRole {
                guard let state = value(kAXValueAttribute) as? NSNumber else { return nil }
                label += state.intValue == 0 ? " (off)" : state.intValue == 1 ? " (on)" : " (mixed)"
            }
            var action: Action?
            if allowActions, name != nil, (pressable || field), label.utf8.count <= 160, label.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil,
               value(kAXEnabledAttribute) as? Bool == true {
                if pressable { action = .press }
                else if field, value(kAXValueAttribute) as? String == "", writable() { action = .fill }
            }
            let selected = menu ? selection ?? title : nil
            return Self(role: String(role.dropFirst(2)), label: String(label.prefix(160)), action: action,
                        selectedValue: selected == label ? nil : selected.map { String($0.prefix(160)) })
        }
    }
    let title: String
    let controls: [Control]
    let jpeg: Data?
    let perform: (Int, String?) async throws -> Void

    static func inspect(_ app: NSRunningApplication, screenshot: Bool) async throws -> ComputerWindow {
        let target = try Target(app)
        let nodes = try target.scan()
        let image = screenshot ? try await target.capture() : nil
        let controls = nodes.map(\.control)
        try Task.checkCancellation()
        guard !nodes.isEmpty || image != nil else {
            throw ChatFailure("No labeled controls found. Try another window or use a screenshot with a vision model.")
        }
        try target.validate()
        return ComputerWindow(title: target.title, controls: controls, jpeg: image) { index, text in
            let node = nodes[index]
            try target.validate()
            // Re-read the window, not just the old element. A live AX reference can
            // survive removal from the window or reuse in a different row.
            let current = try target.scan()
            guard current.indices.contains(index), current[index].element == node.element,
                  current.elementsEqual(controls, by: { $0.control == $1 }), current[index].frame == node.frame else {
                throw Target.changed
            }
            try target.validate()
            try Task.checkCancellation()
            let result: AXError
            switch (node.control.action, text) {
            case (.press, nil): result = AXUIElementPerformAction(node.element, kAXPressAction as CFString)
            case (.fill, let text?): result = AXUIElementSetAttributeValue(node.element, kAXValueAttribute as CFString, text as CFString)
            default: throw Target.changed
            }
            guard result == .success else { throw ChatFailure("The app didn’t confirm this action. Check its window before trying again.") }
        }
    }

    private struct Node {
        let element: AXUIElement, control: Control, frame: CGRect
    }

    private struct Target {
        static let changed = ChatFailure("The window or its controls changed. Inspect it again before continuing.")
        let app: NSRunningApplication, root: AXUIElement, window: AXUIElement
        let title: String, frame: CGRect

        init(_ app: NSRunningApplication) throws {
            guard ComputerPermission.accessibility.granted, !app.isTerminated, !app.isHidden,
                  app.activationPolicy == .regular, app.processIdentifier != getpid() else {
                throw ChatFailure("Check Accessibility and choose a visible app other than Roster.")
            }
            let root = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(root, 0.4)
            guard let window = root.mainWindow, let frame = window.bounds,
                  window.value(kAXMinimizedAttribute) as? Bool == false else {
                throw ChatFailure("Open a normal window in the app and unminimize it. If it’s already visible, check Roster’s access to this app in Privacy & Security.")
            }
            self.app = app; self.root = root; self.window = window; self.frame = frame
            title = window.value(kAXTitleAttribute) as? String ?? ""
        }

        func validate() throws {
            guard ComputerPermission.accessibility.granted, !app.isTerminated, !app.isHidden,
                  root.mainWindow == window, window.bounds == frame,
                  (window.value(kAXTitleAttribute) as? String ?? "") == title,
                  window.value(kAXMinimizedAttribute) as? Bool == false else { throw Self.changed }
        }

        func scan() throws -> [Node] {
            var queue = [window], nodes = [Node](), cursor = 0
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while cursor < queue.count && nodes.count < 64 {
                try Task.checkCancellation()
                guard ContinuousClock.now < deadline else { throw ChatFailure("This app is slow to respond. Try a simpler window.") }
                let element = queue[cursor]; cursor += 1
                var pid: pid_t = 0
                guard AXUIElementGetPid(element, &pid) == .success, pid == app.processIdentifier,
                      let role = element.value(kAXRoleAttribute) as? String,
                      element.value(kAXSubroleAttribute) as? String != kAXSecureTextFieldSubrole,
                      role != kAXSheetRole, role != kAXTextAreaRole else { continue }
                if let control = control(element, role: role), let rect = element.bounds, frame.intersects(rect) {
                    nodes.append(Node(element: element, control: control, frame: rect))
                }
                if role != kAXTextFieldRole && queue.count < 320 {
                    var children: CFArray?
                    if AXUIElementCopyAttributeValues(element, kAXChildrenAttribute as CFString, 0, 320 - queue.count, &children) == .success,
                       let elements = children as? [AXUIElement] { queue.append(contentsOf: elements) }
                }
            }
            return nodes
        }

        private func control(_ element: AXUIElement, role: String) -> Control? {
            Control.read(role: role, allowActions: app.bundleIdentifier != "com.apple.systempreferences",
                         value: { element.value($0) }) {
                var settable = DarwinBoolean(false)
                return AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &settable) == .success && settable.boolValue
            }
        }

        func capture() async throws -> Data {
            guard ComputerPermission.screen.granted else { throw ChatFailure("Allow Screen Recording or turn off screenshots.") }
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            let matches = content.windows.filter {
                $0.owningApplication?.processID == app.processIdentifier && $0.windowLayer == 0 &&
                    $0.frame == frame && ($0.title ?? "") == title
            }
            guard matches.count == 1, let match = matches.first else {
                throw ChatFailure("Couldn’t identify one matching window. Move or resize it, or turn off screenshots.")
            }
            try Task.checkCancellation()
            try validate()
            let configuration = SCStreamConfiguration()
            let scale = min(2, 1440 / max(frame.width, frame.height))
            configuration.width = max(1, Int(frame.width * scale))
            configuration.height = max(1, Int(frame.height * scale))
            configuration.showsCursor = false
            configuration.ignoreShadowsSingleWindow = true
            let image = try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: match), configuration: configuration)
            guard let jpeg = NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.8]) else {
                throw ChatFailure("Couldn’t prepare the window image. Try again without screenshots.")
            }
            return jpeg
        }
    }
}

private extension AXUIElement {
    func value(_ key: String) -> CFTypeRef? {
        var result: CFTypeRef?
        return AXUIElementCopyAttributeValue(self, key as CFString, &result) == .success ? result : nil
    }

    var mainWindow: AXUIElement? {
        guard let result = value(kAXMainWindowAttribute), CFGetTypeID(result) == AXUIElementGetTypeID() else { return nil }
        return (result as! AXUIElement)
    }

    var bounds: CGRect? {
        var point = CGPoint.zero, size = CGSize.zero
        guard let position = value(kAXPositionAttribute), CFGetTypeID(position) == AXValueGetTypeID(),
              let dimensions = value(kAXSizeAttribute), CFGetTypeID(dimensions) == AXValueGetTypeID(),
              AXValueGetValue(position as! AXValue, .cgPoint, &point), AXValueGetValue(dimensions as! AXValue, .cgSize, &size),
              size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else { return nil }
        return CGRect(origin: point, size: size)
    }
}
