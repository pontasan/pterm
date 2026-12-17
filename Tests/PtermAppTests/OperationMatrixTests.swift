import XCTest
import AppKit
@testable import PtermApp

/// Runs every operation the user can invoke from the menu bar or a shortcut, through the
/// same selector the menu sends, in every presentation of the window and in every state a
/// terminal can be in when the user reaches for it. An operation that hangs, crashes or
/// does the wrong thing in one combination fails here instead of in the user's hands.
///
/// `verify` switches over `ShortcutAction` without a default: an operation added to the
/// application does not compile until it is given a check here.
final class OperationMatrixTests: XCTestCase {
    enum Presentation: CaseIterable {
        case focused, split, integrated
    }

    /// What the terminal is showing when the operation arrives.
    enum TerminalState: CaseIterable {
        /// A shell prompt with a few lines of output.
        case plainShell
        /// A full-screen application that tracks the mouse, as Claude Code or vim do.
        case mouseTrackingApplication
        /// Output longer than the screen, scrolled back by the user.
        case scrolledBack
    }

    static let screenText = ["alpha bravo", "charlie", "delta bravo"]

    /// One application window with real terminals behind it. The terminals run a process
    /// that never prints, on a line that neither echoes nor turns keys into signals, so the
    /// screen holds exactly what the test wrote and the process outlives an interrupt key.
    final class Harness {
        let delegate = AppDelegate()
        let window: PtermWindow
        /// The modifier keys held on the keyboard the test plays, instead of the real one.
        private(set) var heldModifiers: NSEvent.ModifierFlags = []
        var hosted: NSView { delegate.debugHostedContentViewForTesting }
        let manager: TerminalManager
        let renderer: MetalRenderer
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("pterm.test.\(UUID().uuidString)"))
        let presentation: Presentation
        private(set) var sentInput: [UUID: Data] = [:]
        private let inputLock = NSLock()

        init(presentation: Presentation, state: TerminalState, terminalCount: Int = 3) throws {
            guard let renderer = MetalRenderer(scaleFactor: 2.0) else { throw XCTSkip("Metal unavailable") }
            self.renderer = renderer
            self.presentation = presentation
            manager = TerminalManager(rows: 12, cols: 40, config: .default)
            window = PtermWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600),
                                 styleMask: WindowChrome.requiredStyleMask.union([.closable, .miniaturizable, .resizable]),
                                 backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false

            for _ in 0..<terminalCount {
                let controller = try manager.addTerminal(
                    initialDirectory: NSTemporaryDirectory(),
                    executablePath: "/bin/sh",
                    executableArguments: ["-c", "stty -echo -isig; printf READY; exec sleep 86400"],
                    isTransient: true,
                    workspaceName: "Matrix",
                    fontName: "Menlo",
                    fontSize: 13
                )
                observeInput(of: controller)
            }
            delegate.terminalPasteboard = pasteboard
            delegate.commandModifierStateProvider = { [unowned self] in self.heldModifiers.contains(.command) }
            delegate.installProductionWindowForTesting(window: window, renderer: renderer, manager: manager)

            switch presentation {
            case .focused: delegate.switchToSplit([manager.terminals[0]])
            case .split: delegate.switchToSplit(manager.terminals)
            case .integrated: break
            }
            // The screen is written once the line is configured and the grid has the size of
            // its view: until then the kernel would echo, and a resize would reflow the text.
            let deadline = Date().addingTimeInterval(10)
            var settledGrids: [[Int]] = []
            while true {
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
                let ready = manager.terminals.allSatisfy { $0.allText().contains("READY") }
                let grids = manager.terminals.map { c in c.withModel { [$0.rows, $0.cols] } }
                if ready, grids == settledGrids { break }
                settledGrids = grids
                guard Date() < deadline else {
                    throw NSError(domain: "OperationMatrixTests", code: 1, userInfo: [
                        NSLocalizedDescriptionKey: "Terminals did not become ready: \(manager.terminals.map { $0.allText() })"
                    ])
                }
            }
            for controller in manager.terminals { Self.put(state, on: controller) }
            if let view = activeView { window.makeFirstResponder(view) }
        }

        func observeInput(of controller: TerminalController) {
            let id = controller.id
            controller.debugInputObserverForTesting = { [weak self] data in
                guard let self else { return }
                self.inputLock.lock()
                self.sentInput[id, default: Data()].append(data)
                self.inputLock.unlock()
            }
        }

        func tearDown() {
            manager.stopAll(waitForExit: false)
            delegate.debugEndSessionPersistenceForTesting()
            window.delegate = nil
            window.close()
            pasteboard.releaseGlobally()
        }

        static func put(_ state: TerminalState, on controller: TerminalController) {
            let text = OperationMatrixTests.screenText.joined(separator: "\r\n")
            switch state {
            case .plainShell:
                controller.debugProcessPTYOutputForTesting(Data(("\u{1B}[H\u{1B}[2J" + text).utf8))
            case .mouseTrackingApplication:
                controller.debugProcessPTYOutputForTesting(
                    Data(("\u{1B}[?1049h\u{1B}[H\u{1B}[2J" + text + "\u{1B}[?1002h\u{1B}[?1006h").utf8))
            case .scrolledBack:
                let history = (0..<120).map { "history \($0)" }.joined(separator: "\r\n")
                controller.debugProcessPTYOutputForTesting(
                    Data(("\u{1B}[H\u{1B}[2J" + history + "\r\n" + text).utf8))
                controller.setScrollOffset(7)
            }
        }

        var allViews: [NSView] {
            func walk(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(walk) }
            return walk(hosted)
        }

        var splitContainer: SplitTerminalContainerView? {
            allViews.compactMap { $0 as? SplitTerminalContainerView }.first
        }

        /// The terminal that keyboard operations reach, or nil in the overview.
        var activeView: TerminalView? {
            switch presentation {
            case .focused: return allViews.compactMap { $0 as? TerminalView }.first
            case .split: return splitContainer?.activeTerminalView
            case .integrated: return nil
            }
        }

        var activeController: TerminalController? { activeView?.terminalController }

        var searchBar: SearchBarView? { allViews.compactMap { $0 as? SearchBarView }.first }

        func input(sentTo controller: TerminalController) -> Data {
            inputLock.lock()
            defer { inputLock.unlock() }
            return sentInput[controller.id] ?? Data()
        }

        var allSentInput: Data {
            inputLock.lock()
            defer { inputLock.unlock() }
            return sentInput.values.reduce(Data(), +)
        }

        /// Presses or releases modifier keys, through the window as the keyboard does.
        func holdModifiers(_ modifiers: NSEvent.ModifierFlags) {
            heldModifiers = modifiers
            window.sendEvent(NSEvent.keyEvent(
                with: .flagsChanged, location: .zero, modifierFlags: modifiers,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 55)!)
        }

        /// Sends the operation the way its menu item does.
        @discardableResult
        func perform(_ action: ShortcutAction) -> Bool {
            guard let selector = action.appDelegateSelector else { return false }
            return NSApp.sendAction(selector, to: delegate, from: nil)
        }
    }

    private func spin(_ seconds: TimeInterval = 0.05) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    private func keyEvent(for action: ShortcutAction, in window: NSWindow) throws -> NSEvent {
        let binding = ShortcutConfiguration.default.binding(for: action).primary
        let characters: String
        let keyCode: UInt16
        switch binding.trigger {
        case .character(let value): characters = value; keyCode = 0
        case .keyCode(let code): characters = ""; keyCode = code
        }
        return try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: binding.modifiers,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, characters: characters, charactersIgnoringModifiers: characters,
            isARepeat: false, keyCode: keyCode))
    }

    // MARK: - The matrix

    func testEveryShortcutOperationInEveryPresentationAndTerminalState() throws {
        for presentation in Presentation.allCases {
            for state in TerminalState.allCases {
                for action in ShortcutAction.allCases {
                    // Each application instance owns a profile of its own, as in production.
                    try withTemporaryPtermConfig { _ in
                        let harness = try Harness(presentation: presentation, state: state)
                        defer { harness.tearDown() }
                        try XCTContext.runActivity(named: "\(action.rawValue) / \(presentation) / \(state)") { _ in
                            try verify(action, harness, state, "\(action.rawValue) / \(presentation) / \(state)")
                        }
                    }
                }
            }
        }
    }

    private func verify(_ action: ShortcutAction, _ h: Harness, _ state: TerminalState, _ label: String) throws {
        let terminalsBefore = h.manager.terminals.map(\.id)
        let active = h.activeController
        let view = h.activeView
        let inOverview = h.presentation == .integrated

        func assertNothingChanged() {
            XCTAssertEqual(h.manager.terminals.map(\.id), terminalsBefore, label)
            XCTAssertEqual(h.delegate.debugIsIntegratedForTesting(), inOverview, label)
            XCTAssertEqual(h.allSentInput, Data(), label)
        }

        switch action {
        case .selectAll:
            XCTAssertTrue(h.perform(action), label)
            guard let view, let active else {
                // The overview selects all of its terminals, which shows them side by side.
                XCTAssertEqual(h.delegate.debugCurrentSplitControllerIDsForTesting().map(Set.init),
                               Set(terminalsBefore), label)
                XCTAssertEqual(h.manager.terminals.map(\.id), terminalsBefore, label)
                XCTAssertEqual(h.allSentInput, Data(), label)
                return
            }
            // Everything the terminal holds is selected, also what is scrolled out of view.
            let scrollbackRows = active.withViewport { _, scrollback, _ in scrollback.rowCount }
            let (rows, cols) = active.withModel { ($0.rows, $0.cols) }
            let bottom = active.viewportRowToGlobalRow(rows - 1) + active.scrollOffset
            let selection = try XCTUnwrap(view.selection, label)
            XCTAssertEqual(selection.anchor, GridPosition(row: bottom - rows + 1 - scrollbackRows, col: 0), label)
            XCTAssertEqual(selection.active, GridPosition(row: bottom, col: cols - 1), label)
            if state == .scrolledBack { XCTAssertGreaterThan(scrollbackRows, 0, label) }
            let text = try XCTUnwrap(view.selectedText(), label)
            XCTAssertEqual(text, active.allText(), label)
            for line in Self.screenText { XCTAssertTrue(text.contains(line), label) }
            XCTAssertEqual(h.allSentInput, Data(), label)

        case .copy:
            h.pasteboard.clearContents()
            if let view, let active {
                // Without a selection the key is the interrupt key of the terminal.
                XCTAssertTrue(h.perform(action), label)
                XCTAssertEqual(h.input(sentTo: active), Data([0x03]), label)
                XCTAssertNil(h.pasteboard.string(forType: .string), label)

                view.selectAll()
                XCTAssertTrue(h.perform(action), label)
                XCTAssertEqual(h.pasteboard.string(forType: .string), active.allText(), label)
                XCTAssertEqual(h.input(sentTo: active), Data([0x03]), label)
                XCTAssertNotNil(view.selection, "Copying must keep the selection: \(label)")
            } else {
                XCTAssertTrue(h.perform(action), label)
                XCTAssertNil(h.pasteboard.string(forType: .string), label)
                assertNothingChanged()
            }

        case .paste:
            h.pasteboard.clearContents()
            h.pasteboard.setString("pasted \u{65E5}\u{672C}\u{8A9E}", forType: .string)
            XCTAssertTrue(h.perform(action), label)
            guard let active else {
                assertNothingChanged()
                return
            }
            let sent = String(decoding: h.input(sentTo: active), as: UTF8.self)
            XCTAssertTrue(sent.contains("pasted \u{65E5}\u{672C}\u{8A9E}"), "\(label): \(sent.debugDescription)")
            XCTAssertEqual(h.allSentInput, h.input(sentTo: active), "Only the active terminal receives the paste: \(label)")

        case .cut:
            h.pasteboard.clearContents()
            guard let view else {
                XCTAssertTrue(h.perform(action), label)
                assertNothingChanged()
                return
            }
            // Nothing is being composed: nothing to cut, and the terminal is left alone.
            XCTAssertTrue(h.perform(action), label)
            XCTAssertNil(h.pasteboard.string(forType: .string), label)
            XCTAssertEqual(h.allSentInput, Data(), label)

            view.setMarkedText("\u{304B}\u{306A}", selectedRange: NSRange(location: 2, length: 0),
                               replacementRange: NSRange(location: NSNotFound, length: 0))
            XCTAssertTrue(view.hasMarkedText(), label)
            XCTAssertTrue(h.perform(action), label)
            XCTAssertEqual(h.pasteboard.string(forType: .string), "\u{304B}\u{306A}", label)
            XCTAssertFalse(view.hasMarkedText(), label)
            XCTAssertEqual(h.allSentInput, Data(), label)

        case .undo:
            guard let view else {
                XCTAssertTrue(h.perform(action), label)
                assertNothingChanged()
                return
            }
            XCTAssertTrue(h.perform(action), label)
            XCTAssertEqual(h.allSentInput, Data(), label)
            view.setMarkedText("\u{304B}\u{306A}", selectedRange: NSRange(location: 2, length: 0),
                               replacementRange: NSRange(location: NSNotFound, length: 0))
            XCTAssertTrue(h.perform(action), label)
            XCTAssertFalse(view.hasMarkedText(), label)
            XCTAssertEqual(h.allSentInput, Data(), label)

        case .find, .findNext, .findPrevious:
            // Before the search bar exists, stepping through matches has nothing to step through.
            if action != .find {
                XCTAssertTrue(h.perform(action), label)
                XCTAssertNil(h.searchBar, label)
                assertNothingChanged()
            }
            XCTAssertTrue(h.perform(.find), label)
            guard let view, let active else {
                XCTAssertNil(h.searchBar, "The overview has nothing to search: \(label)")
                assertNothingChanged()
                return
            }
            let bar = try XCTUnwrap(h.searchBar, label)
            bar.onQueryChange?("bravo")
            let matches = active.findMatches(for: "bravo")
            XCTAssertEqual(matches.count, 2, label)
            func selectedMatchText() -> String? { view.selection.flatMap { active.selectedText(for: $0) } }
            XCTAssertEqual(selectedMatchText(), "bravo", label)
            let firstSelection = try XCTUnwrap(view.selection, label)

            XCTAssertTrue(h.perform(action == .findPrevious ? .findPrevious : .findNext), label)
            let secondSelection = try XCTUnwrap(view.selection, label)
            XCTAssertEqual(selectedMatchText(), "bravo", label)
            XCTAssertNotEqual(secondSelection.anchor, firstSelection.anchor, label)

            // Two matches: stepping again in either direction returns to the first.
            XCTAssertTrue(h.perform(action == .findPrevious ? .findPrevious : .findNext), label)
            XCTAssertEqual(view.selection?.anchor, firstSelection.anchor, label)

            bar.onClose?()
            XCTAssertNil(h.searchBar, label)
            XCTAssertNil(view.selection, label)
            XCTAssertEqual(h.allSentInput, Data(), label)

        case .clearScreen:
            view?.selectAll()
            XCTAssertTrue(h.perform(action), label)
            guard let view, let active else {
                assertNothingChanged()
                return
            }
            XCTAssertEqual(h.input(sentTo: active), Data([0x0C]), label)
            XCTAssertEqual(h.allSentInput, Data([0x0C]), label)
            XCTAssertEqual(active.withViewport { _, scrollback, _ in scrollback.rowCount }, 0, label)
            XCTAssertEqual(active.scrollOffset, 0, label)
            XCTAssertNil(view.selection, label)
            XCTAssertNil(view.selectedText(), label)

        case .scrollToTop:
            view?.selectAll()
            XCTAssertTrue(h.perform(action), label)
            guard let view, let active else {
                assertNothingChanged()
                return
            }
            let scrollbackRows = active.withViewport { _, scrollback, _ in scrollback.rowCount }
            XCTAssertEqual(active.scrollOffset, scrollbackRows, label)
            if state == .scrolledBack { XCTAssertGreaterThan(scrollbackRows, 7, label) }
            XCTAssertNil(view.selection, label)
            XCTAssertEqual(h.allSentInput, Data(), label)

        case .zoomIn, .zoomOut, .zoomReset:
            let before = h.renderer.glyphAtlas.fontSize
            let windowFrameBefore = h.window.frame
            XCTAssertTrue(h.perform(action), label)
            switch action {
            case .zoomIn:
                XCTAssertEqual(h.renderer.glyphAtlas.fontSize, before + MetalRenderer.fontSizeStep, label)
            case .zoomOut:
                XCTAssertEqual(h.renderer.glyphAtlas.fontSize, before - MetalRenderer.fontSizeStep, label)
            default:
                XCTAssertTrue(h.perform(.zoomIn), label)
                XCTAssertTrue(h.perform(.zoomReset), label)
                XCTAssertEqual(h.renderer.glyphAtlas.fontSize, CGFloat(MetalRenderer.defaultFontSize), label)
            }
            // Zooming keeps the window size fixed and recalculates grid dimensions to fit it.
            XCTAssertEqual(h.window.frame, windowFrameBefore, label)
            let pad = h.renderer.gridPadding * 2
            let statusBarHeight = h.allViews.compactMap { $0 as? StatusBarView }.first?.frame.height ?? 0
            let contentWidth = h.hosted.bounds.width
            let contentHeight = max(0, h.hosted.bounds.height - statusBarHeight)
            let expectedFullCols = max(1, Int((contentWidth - pad) / h.renderer.glyphAtlas.cellWidth))
            let expectedFullRows = max(1, Int((contentHeight - pad) / h.renderer.glyphAtlas.cellHeight))
            XCTAssertEqual([h.manager.fullRows, h.manager.fullCols], [expectedFullRows, expectedFullCols], label)
            if let view, let active {
                let expectedViewCols = max(1, Int((view.bounds.width - pad) / h.renderer.glyphAtlas.cellWidth))
                let expectedViewRows = max(1, Int((view.bounds.height - pad) / h.renderer.glyphAtlas.cellHeight))
                XCTAssertEqual(active.withModel { [$0.rows, $0.cols] }, [expectedViewRows, expectedViewCols], label)
            }
            assertNothingChanged()

        case .newTerminal:
            XCTAssertTrue(h.perform(action), label)
            if inOverview {
                assertNothingChanged()
                return
            }
            XCTAssertEqual(h.manager.terminals.count, terminalsBefore.count + 1, label)
            let added = try XCTUnwrap(h.manager.terminals.first { !terminalsBefore.contains($0.id) }, label)
            let shown = try XCTUnwrap(h.delegate.debugCurrentSplitControllerIDsForTesting(), label)
            XCTAssertTrue(shown.contains(added.id), label)
            XCTAssertEqual(shown.count, (h.presentation == .focused ? 1 : terminalsBefore.count) + 1, label)
            XCTAssertEqual(h.allSentInput, Data(), label)

        case .closeTerminal:
            XCTAssertTrue(h.perform(action), label)
            guard let active else {
                assertNothingChanged()
                return
            }
            XCTAssertEqual(h.manager.terminals.map(\.id), terminalsBefore.filter { $0 != active.id }, label)
            spin()
            if h.presentation == .focused {
                XCTAssertTrue(h.delegate.debugIsIntegratedForTesting(), label)
            } else {
                XCTAssertEqual(h.delegate.debugCurrentSplitControllerIDsForTesting().map(Set.init),
                               Set(terminalsBefore.filter { $0 != active.id }), label)
            }

        case .backToIntegrated:
            XCTAssertTrue(h.perform(action), label)
            XCTAssertTrue(h.delegate.debugIsIntegratedForTesting(), label)
            XCTAssertEqual(h.manager.terminals.map(\.id), terminalsBefore, label)
            XCTAssertEqual(h.allSentInput, Data(), label)
            XCTAssertTrue(h.allViews.contains { $0 is IntegratedView }, label)

        case .focusTerminal1, .focusTerminal2, .focusTerminal3, .focusTerminal4, .focusTerminal5,
             .focusTerminal6, .focusTerminal7, .focusTerminal8, .focusTerminal9:
            let index = try XCTUnwrap(ShortcutAction.focusActions.firstIndex(of: action), label)
            let focusedBefore = h.delegate.debugCurrentFocusedControllerIDForTesting()
            let splitBefore = h.delegate.debugCurrentSplitControllerIDsForTesting()
            h.delegate.focusTerminal(matchingShortcutEvent: try keyEvent(for: action, in: h.window))
            if index < terminalsBefore.count {
                XCTAssertEqual(h.delegate.debugCurrentFocusedControllerIDForTesting(), terminalsBefore[index], label)
            } else {
                // No such terminal: the window stays as it was.
                XCTAssertEqual(h.delegate.debugCurrentFocusedControllerIDForTesting(), focusedBefore, label)
                XCTAssertEqual(h.delegate.debugCurrentSplitControllerIDsForTesting(), splitBefore, label)
                XCTAssertEqual(h.delegate.debugIsIntegratedForTesting(), inOverview, label)
            }
            XCTAssertEqual(h.manager.terminals.map(\.id), terminalsBefore, label)
            XCTAssertEqual(h.allSentInput, Data(), label)

        case .focusPreviousTerminal, .focusNextTerminal:
            let offset = action == .focusNextTerminal ? 1 : -1
            let start = h.delegate.debugCurrentFocusedControllerIDForTesting()
                .flatMap { terminalsBefore.firstIndex(of: $0) } ?? 0
            XCTAssertTrue(h.perform(action), label)
            let expected = terminalsBefore[(start + offset + terminalsBefore.count) % terminalsBefore.count]
            XCTAssertEqual(h.delegate.debugCurrentFocusedControllerIDForTesting(), expected, label)
            XCTAssertTrue(h.perform(action == .focusNextTerminal ? .focusPreviousTerminal : .focusNextTerminal), label)
            XCTAssertEqual(h.delegate.debugCurrentFocusedControllerIDForTesting(), terminalsBefore[start], label)
            XCTAssertEqual(h.manager.terminals.map(\.id), terminalsBefore, label)
            XCTAssertEqual(h.allSentInput, Data(), label)

        case .newWindow:
            // pterm has one window by specification: the shortcut is taken and does nothing.
            let windows = NSApp.windows.count
            XCTAssertTrue(h.perform(action), label)
            XCTAssertEqual(NSApp.windows.count, windows, label)
            assertNothingChanged()

        case .openSettings:
            let before = Set(NSApp.windows.map(ObjectIdentifier.init))
            XCTAssertTrue(h.perform(action), label)
            let opened = NSApp.windows.filter { !before.contains(ObjectIdentifier($0)) }
            XCTAssertEqual(opened.count, 1, label)
            // Asking again shows the same window instead of a second one.
            XCTAssertTrue(h.perform(action), label)
            XCTAssertEqual(NSApp.windows.filter { !before.contains(ObjectIdentifier($0)) }.count, 1, label)
            opened.forEach { $0.close() }
            spin()
            assertNothingChanged()

        case .quit:
            // Terminating ends the test process, so this checks what the menu item sends.
            XCTAssertEqual(action.appDelegateSelector, #selector(NSApplication.terminate(_:)), label)
            XCTAssertTrue(NSApp.responds(to: #selector(NSApplication.terminate(_:))), label)
        }
    }

    /// Every operation has a shortcut and something to send, so none is unreachable.
    func testEveryShortcutOperationIsBoundAndDispatchable() {
        let delegate = AppDelegate()
        for action in ShortcutAction.allCases {
            let selector = action.appDelegateSelector
            XCTAssertNotNil(selector, action.rawValue)
            guard let selector else { continue }
            if action == .quit {
                XCTAssertTrue(NSApp.responds(to: selector), action.rawValue)
            } else {
                XCTAssertTrue(delegate.responds(to: selector), action.rawValue)
            }
            let binding = ShortcutConfiguration.default.binding(for: action).primary
            XCTAssertFalse(binding.modifiers.isEmpty, action.rawValue)
        }
    }
}
