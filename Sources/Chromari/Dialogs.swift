import WebKit

/// Sheets for JavaScript dialogs, HTTP auth and permission prompts.
@MainActor
enum Dialogs {
    private static func originName(_ o: WKSecurityOrigin) -> String {
        if o.host.isEmpty { return "This page" }
        return o.host
    }

    private static func present(_ alert: NSAlert, on window: NSWindow?, completion: @escaping (NSApplication.ModalResponse) -> Void) {
        if let window, window.isVisible, window.attachedSheet == nil {
            alert.beginSheetModal(for: window, completionHandler: completion)
        } else {
            completion(alert.runModal())
        }
    }

    static func jsAlert(message: String, origin: WKSecurityOrigin, window: NSWindow?, completion: @escaping () -> Void) {
        let a = NSAlert()
        a.messageText = "\(originName(origin)) says"
        a.informativeText = message
        a.addButton(withTitle: "OK")
        a.icon = NSApp.applicationIconImage
        present(a, on: window) { _ in completion() }
    }

    static func jsConfirm(message: String, origin: WKSecurityOrigin, window: NSWindow?, completion: @escaping (Bool) -> Void) {
        let a = NSAlert()
        a.messageText = "\(originName(origin)) says"
        a.informativeText = message
        a.addButton(withTitle: "OK")
        a.addButton(withTitle: "Cancel")
        present(a, on: window) { r in completion(r == .alertFirstButtonReturn) }
    }

    static func jsPrompt(message: String, defaultText: String?, origin: WKSecurityOrigin, window: NSWindow?, completion: @escaping (String?) -> Void) {
        let a = NSAlert()
        a.messageText = "\(originName(origin)) says"
        a.informativeText = message
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
        field.stringValue = defaultText ?? ""
        a.accessoryView = field
        a.addButton(withTitle: "OK")
        a.addButton(withTitle: "Cancel")
        a.window.initialFirstResponder = field
        present(a, on: window) { r in completion(r == .alertFirstButtonReturn ? field.stringValue : nil) }
    }

    static func authenticate(host: String, realm: String?, window: NSWindow?, completion: @escaping (URLCredential?) -> Void) {
        let a = NSAlert()
        a.messageText = "Sign in"
        a.informativeText = "https://\(host) requires a username and password." + (realm.map { "\nYour connection to this site is private. (\($0))" } ?? "")
        let stack = NSStackView(frame: NSRect(x: 0, y: 0, width: 300, height: 58))
        stack.orientation = .vertical
        stack.spacing = 8
        let user = NSTextField()
        user.placeholderString = "Username"
        let pass = NSSecureTextField()
        pass.placeholderString = "Password"
        for f in [user, pass] {
            f.translatesAutoresizingMaskIntoConstraints = false
            f.widthAnchor.constraint(equalToConstant: 300).isActive = true
            stack.addArrangedSubview(f)
        }
        a.accessoryView = stack
        a.addButton(withTitle: "Sign in")
        a.addButton(withTitle: "Cancel")
        a.window.initialFirstResponder = user
        present(a, on: window) { r in
            completion(r == .alertFirstButtonReturn ? URLCredential(user: user.stringValue, password: pass.stringValue, persistence: .forSession) : nil)
        }
    }

    static func permission(origin: String, kind: String, window: NSWindow?, completion: @escaping (_ allow: Bool, _ remember: Bool) -> Void) {
        let a = NSAlert()
        a.messageText = "\(origin) wants to"
        switch kind {
        case "camera": a.informativeText = "Use your camera"
        case "microphone": a.informativeText = "Use your microphone"
        default: a.informativeText = "Use your camera and microphone"
        }
        a.addButton(withTitle: "Allow while visiting the site")
        a.addButton(withTitle: "Allow this time")
        a.addButton(withTitle: "Never allow")
        present(a, on: window) { r in
            switch r {
            case .alertFirstButtonReturn: completion(true, true)
            case .alertSecondButtonReturn: completion(true, false)
            default: completion(false, true)
            }
        }
    }

    static func openExternal(appName: String, origin: String, window: NSWindow?, completion: @escaping (Bool) -> Void) {
        let a = NSAlert()
        a.messageText = "Open \(appName)?"
        a.informativeText = origin.isEmpty ? "A website wants to open this application." : "\(origin) wants to open this application."
        a.addButton(withTitle: "Open \(appName)")
        a.addButton(withTitle: "Cancel")
        present(a, on: window) { r in completion(r == .alertFirstButtonReturn) }
    }

    static func info(_ title: String, _ text: String, window: NSWindow? = nil) {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        a.addButton(withTitle: "OK")
        present(a, on: window ?? NSApp.keyWindow) { _ in }
    }

    static func confirm(_ title: String, _ text: String, ok: String, window: NSWindow? = nil, completion: @escaping (Bool) -> Void) {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        a.addButton(withTitle: ok)
        a.addButton(withTitle: "Cancel")
        present(a, on: window ?? NSApp.keyWindow) { r in completion(r == .alertFirstButtonReturn) }
    }
}
