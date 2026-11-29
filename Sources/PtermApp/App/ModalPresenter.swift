import AppKit

/// Shows the dialogs that stop the application until the user answers.
///
/// Every modal dialog goes through here, so that the operations behind a dialog can be
/// driven without a person: a test replaces the handlers and answers in the user's place.
enum ModalPresenter {
    static var alertHandler: (NSAlert) -> NSApplication.ModalResponse = { alert in
        TestProcess.forbid("showing the dialog \"\(alert.messageText)\" without a scripted answer")
        return alert.runModal()
    }
    static var panelHandler: (NSSavePanel) -> URL? = { panel in
        TestProcess.forbid("showing a file panel without a scripted answer")
        return panel.runModal() == .OK ? panel.url : nil
    }
    static var contextMenuHandler: (NSMenu, NSEvent, NSView) -> Void = { menu, event, view in
        TestProcess.forbid("popping up a context menu, which waits for the user")
        NSMenu.popUpContextMenu(menu, with: event, for: view)
    }

    @discardableResult
    static func run(_ alert: NSAlert) -> NSApplication.ModalResponse {
        alertHandler(alert)
    }

    /// Runs a save panel or, being one, an open panel, and returns the file the user
    /// chose, or nil when the panel was cancelled.
    static func chooseFile(with panel: NSSavePanel) -> URL? {
        panelHandler(panel)
    }

    static func popUp(_ menu: NSMenu, with event: NSEvent, for view: NSView) {
        contextMenuHandler(menu, event, view)
    }
}

/// What the application asks of the system outside its own windows. Going through here
/// lets the operations that end in another application be driven without leaving pterm.
enum SystemActions {
    /// The clipboard that Copy buttons outside the terminal write to.
    static var pasteboard: NSPasteboard {
        get {
            if let replacement = replacementPasteboard { return replacement }
            TestProcess.forbid("using the user's clipboard")
            return .general
        }
        set { replacementPasteboard = newValue }
    }
    private static var replacementPasteboard: NSPasteboard?

    /// Returns to the user's clipboard.
    static func resetPasteboard() { replacementPasteboard = nil }
    static var openURL: (URL) -> Void = { url in
        TestProcess.forbid("opening \(url) in another application")
        NSWorkspace.shared.open(url)
    }
    /// Brings the application in front of the others.
    static var activate: () -> Void = {
        TestProcess.forbid("taking the foreground from the user")
        NSApp.activate(ignoringOtherApps: true)
    }
    /// Ends the application.
    static var terminate: () -> Void = {
        TestProcess.forbid("terminating the process")
        NSApp.terminate(nil)
    }
    static var relaunch: () -> Void = {
        TestProcess.forbid("relaunching the application")
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.arguments = Array(ProcessInfo.processInfo.arguments.dropFirst())
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration)
        NSApp.terminate(nil)
    }
}

/// Stops a test process at the point where it would wait for a person or reach outside
/// pterm: the test has to script that step instead. Outside tests this does nothing.
enum TestProcess {
    static let isRunningTests = NSClassFromString("XCTestCase") != nil

    static func forbid(_ what: @autoclosure () -> String) {
        guard isRunningTests else { return }
        preconditionFailure("A test reached the real system by \(what()). Replace the handler in the test.")
    }
}
