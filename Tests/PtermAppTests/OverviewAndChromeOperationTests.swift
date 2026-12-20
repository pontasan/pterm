import XCTest
import AppKit
@testable import PtermApp

/// Answers the application's modal dialogs in the user's place and records them. A dialog
/// nobody scripted an answer for fails the test instead of waiting for a person.
final class ModalScript {
    private(set) var presentedAlerts: [String] = []
    private var alertAnswers: [(NSAlert) -> NSApplication.ModalResponse] = []
    private var panelAnswers: [(NSSavePanel) -> URL?] = []
    private let savedAlert = ModalPresenter.alertHandler
    private let savedPanel = ModalPresenter.panelHandler
    private let savedMenu = ModalPresenter.contextMenuHandler
    private(set) var presentedMenus: [NSMenu] = []
    private let savedOpenURL = SystemActions.openURL
    private let savedRelaunch = SystemActions.relaunch
    private let savedActivate = SystemActions.activate
    private let savedTerminate = SystemActions.terminate
    private(set) var terminationRequests = 0
    private let savedInvocation = AIService.invocationHandler
    private(set) var activationRequests = 0
    /// The prompts the application sent to the AI model, which this answers in its place.
    private(set) var aiPrompts: [String] = []
    var aiAnswer: (AIModelType) -> Result<String, AIService.AIError> = { _ in .success("scripted answer") }
    /// What the application asked the system to open instead of opening it.
    private(set) var openedURLs: [URL] = []
    private(set) var relaunchRequests = 0
    /// Stands in for the user's clipboard, which a test never touches.
    let pasteboard = NSPasteboard(name: NSPasteboard.Name("pterm.test.system.\(UUID().uuidString)"))

    init() {
        SystemActions.openURL = { [unowned self] in self.openedURLs.append($0) }
        SystemActions.relaunch = { [unowned self] in self.relaunchRequests += 1 }
        SystemActions.activate = { [unowned self] in self.activationRequests += 1 }
        SystemActions.terminate = { [unowned self] in self.terminationRequests += 1 }
        SystemActions.pasteboard = pasteboard
        AIService.invocationHandler = { [unowned self] model, prompt, completion in
            self.aiPrompts.append(prompt)
            completion(self.aiAnswer(model))
        }
        ModalPresenter.alertHandler = { [unowned self] alert in
            self.presentedAlerts.append(alert.messageText)
            guard !self.alertAnswers.isEmpty else {
                XCTFail("Unexpected dialog: \(alert.messageText) / \(alert.informativeText)")
                return .abort
            }
            return self.alertAnswers.removeFirst()(alert)
        }
        ModalPresenter.panelHandler = { [unowned self] panel in
            guard !self.panelAnswers.isEmpty else {
                XCTFail("Unexpected file panel: \(panel.title ?? "")")
                return nil
            }
            return self.panelAnswers.removeFirst()(panel)
        }
        ModalPresenter.contextMenuHandler = { [unowned self] menu, _, _ in
            self.presentedMenus.append(menu)
        }
    }

    func restore() {
        ModalPresenter.alertHandler = savedAlert
        ModalPresenter.panelHandler = savedPanel
        ModalPresenter.contextMenuHandler = savedMenu
        SystemActions.openURL = savedOpenURL
        SystemActions.relaunch = savedRelaunch
        SystemActions.activate = savedActivate
        SystemActions.terminate = savedTerminate
        AIService.invocationHandler = savedInvocation
        SystemActions.resetPasteboard()
        pasteboard.releaseGlobally()
    }

    /// Presses the button with this title; `fill` types into the dialog first.
    func answerNextAlert(pressing title: String, fill: ((NSAlert) -> Void)? = nil) {
        alertAnswers.append { alert in
            fill?(alert)
            guard let index = alert.buttons.firstIndex(where: { $0.title == title }) else {
                XCTFail("Dialog \(alert.messageText) has no button \(title): \(alert.buttons.map(\.title))")
                return .abort
            }
            return NSApplication.ModalResponse(rawValue: NSApplication.ModalResponse.alertFirstButtonReturn.rawValue + index)
        }
    }

    /// Chooses the returned file in the next file panel; nil cancels it.
    func answerNextPanel(_ answer: @escaping (NSSavePanel) -> URL?) {
        panelAnswers.append(answer)
    }

    var hasUnusedAnswers: Bool { !alertAnswers.isEmpty || !panelAnswers.isEmpty }
}

/// Every operation of the overview, the split view, the status bar and the search bar,
/// through the event and action methods AppKit calls.
final class OverviewAndChromeOperationTests: XCTestCase {
    typealias Harness = OperationMatrixTests.Harness
    typealias TerminalState = OperationMatrixTests.TerminalState

    enum OverviewOperation: CaseIterable {
        case clickThumbnail, clickTitleBar, shiftClickTwoAndRelease, shiftCommandClickTwoAndRelease
        case shiftSelectAllButton, shiftDeselectButton, shiftClickTwice
        case closeTerminalConfirmed, closeTerminalCancelled
        case addTerminalToWorkspace, addWorkspace, addWorkspaceEmptyNameThenCancel
        case removeWorkspaceConfirmed, removeWorkspaceCancelled
        case renameWorkspace, renameWorkspaceCancelled, renameTerminal, renameTerminalToEmpty
        case dropTerminalOnOtherWorkspace, dropTerminalToReorder, dropWorkspaceToReorder, dropForeignText
        case commandAKey, plainKey, wheel, hover
    }

    enum SplitOperation: CaseIterable {
        case backButton, clickOtherPane, commandClickPane, shiftCommandClickTwoAndRelease, typeIntoEachPane
    }

    enum ChromeOperation: CaseIterable {
        case statusBarBackButton, statusBarNoteButton
        case searchTypeQuery, searchNextButton, searchPreviousButton, searchReturnKey, searchEscape, searchNoMatch
        case windowBackShortcut, windowInterruptShortcut, windowOrdinaryKey
    }

    private final class Drop: NSObject, NSDraggingInfo {
        let pasteboard: NSPasteboard
        let location: NSPoint
        init(pasteboard: NSPasteboard, location: NSPoint) { self.pasteboard = pasteboard; self.location = location }
        var draggingDestinationWindow: NSWindow? { nil }
        var draggingSourceOperationMask: NSDragOperation { .move }
        var draggingLocation: NSPoint { location }
        var draggedImageLocation: NSPoint { location }
        var draggedImage: NSImage? { nil }
        var draggingPasteboard: NSPasteboard { pasteboard }
        var draggingSource: Any? { nil }
        var draggingSequenceNumber: Int { 0 }
        func slideDraggedImage(to screenPoint: NSPoint) {}
        var draggingFormation: NSDraggingFormation = .default
        var animatesToDestination = false
        var numberOfValidItemsForDrop = 1
        func enumerateDraggingItems(options enumOpts: NSDraggingItemEnumerationOptions = [], for view: NSView?,
                                    classes classArray: [AnyClass],
                                    searchOptions: [NSPasteboard.ReadingOptionKey: Any] = [:],
                                    using block: @escaping (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
        var springLoadingHighlight: NSSpringLoadingHighlight { .none }
        func resetSpringLoading() {}
    }

    private func spin(_ seconds: TimeInterval = 0.05) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    private func mouse(_ type: NSEvent.EventType, at point: NSPoint, in view: NSView, window: NSWindow,
                       modifiers: NSEvent.ModifierFlags = [], clicks: Int = 1) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: view.convert(point, to: nil), modifierFlags: modifiers,
                           timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                           context: nil, eventNumber: 0, clickCount: clicks, pressure: 1)!
    }

    private func flags(_ modifiers: NSEvent.ModifierFlags, window: NSWindow) -> NSEvent {
        NSEvent.keyEvent(with: .flagsChanged, location: .zero, modifierFlags: modifiers,
                         timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                         context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 56)!
    }

    private func key(_ characters: String, keyCode: UInt16, modifiers: NSEvent.ModifierFlags = [], window: NSWindow) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                         timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                         context: nil, characters: characters, charactersIgnoringModifiers: characters,
                         isARepeat: false, keyCode: keyCode)!
    }

    private func center(_ rect: NSRect) -> NSPoint { NSPoint(x: rect.midX, y: rect.midY) }

    private func workspaceName(of controller: TerminalController) -> String {
        controller.sessionSnapshot.workspaceName
    }

    // MARK: - Overview

    func testEveryOverviewOperation() throws {
        for state in [TerminalState.plainShell, .mouseTrackingApplication] {
            for operation in OverviewOperation.allCases {
                try withTemporaryPtermConfig { _ in
                    let modals = ModalScript()
                    defer { modals.restore() }
                    let harness = try Harness(presentation: .integrated, state: state)
                    defer { harness.tearDown() }
                    let label = "\(operation) / \(state)"
                    try XCTContext.runActivity(named: label) { _ in
                        try verify(operation, harness, modals, label)
                    }
                    XCTAssertFalse(modals.hasUnusedAnswers, "A scripted dialog never appeared: \(label)")
                }
            }
        }
    }

    private func verify(_ operation: OverviewOperation, _ h: Harness, _ modals: ModalScript, _ label: String) throws {
        h.window.makeKeyAndOrderFront(nil)
        let overview = try XCTUnwrap(h.allViews.compactMap { $0 as? IntegratedView }.first, label)
        let ids = h.manager.terminals.map(\.id)
        let controllers = h.manager.terminals
        func targets() -> IntegratedView.DebugHitTargets { overview.debugHitTargetsForTesting() }
        func terminal(_ index: Int) throws -> IntegratedView.DebugHitTargets.Terminal {
            try XCTUnwrap(targets().workspaces.flatMap(\.terminals).first { $0.id == ids[index] }, label)
        }
        func click(_ point: NSPoint, modifiers: NSEvent.ModifierFlags = [], clicks: Int = 1) {
            h.window.sendEvent(mouse(.leftMouseDown, at: point, in: overview, window: h.window, modifiers: modifiers, clicks: clicks))
            h.window.sendEvent(mouse(.leftMouseUp, at: point, in: overview, window: h.window, modifiers: modifiers, clicks: clicks))
        }
        func assertStillOverview() {
            XCTAssertTrue(h.delegate.debugIsIntegratedForTesting(), label)
            XCTAssertEqual(h.manager.terminals.map(\.id), ids, label)
            XCTAssertEqual(h.allSentInput, Data(), label)
        }
        /// A point on a terminal's title that is not on its close button.
        func titlePoint(_ index: Int) throws -> NSPoint {
            let target = try terminal(index)
            let closeArea = target.close.insetBy(dx: -4, dy: -4)
            let candidates = stride(from: target.title.minX + 4, to: target.title.maxX - 4, by: 4)
                .map { NSPoint(x: $0, y: target.title.midY) }
            return try XCTUnwrap(candidates.first { !closeArea.contains($0) }, label)
        }
        /// Positions in the original order, so that a failure reads as a permutation.
        func order(_ current: [UUID]) -> [Int] { current.map { ids.firstIndex(of: $0) ?? -1 } }
        let workspace = try XCTUnwrap(targets().workspaces.first, label)
        XCTAssertEqual(workspace.name, "Matrix", label)
        XCTAssertEqual(workspace.terminals.map(\.id), ids, label)

        switch operation {
        case .clickThumbnail:
            click(center(try terminal(1).thumbnail))
            XCTAssertEqual(h.delegate.debugCurrentFocusedControllerIDForTesting(), ids[1], label)
            XCTAssertEqual(h.allSentInput, Data(), label)

        case .clickTitleBar:
            // The title bar is for dragging and renaming: a single click on it goes nowhere.
            click(try titlePoint(1))
            assertStillOverview()

        case .shiftClickTwoAndRelease:
            overview.flagsChanged(with: flags([.shift], window: h.window))
            click(center(try terminal(0).thumbnail), modifiers: [.shift])
            click(center(try terminal(2).thumbnail), modifiers: [.shift])
            XCTAssertTrue(h.delegate.debugIsIntegratedForTesting(), "Nothing happens until Shift is released: \(label)")
            overview.flagsChanged(with: flags([], window: h.window))
            XCTAssertEqual(h.delegate.debugCurrentSplitControllerIDsForTesting(), [ids[0], ids[2]], label)

        case .shiftCommandClickTwoAndRelease:
            overview.flagsChanged(with: flags([.shift, .command], window: h.window))
            click(center(try terminal(0).thumbnail), modifiers: [.shift, .command])
            click(center(try terminal(1).thumbnail), modifiers: [.shift, .command])
            overview.flagsChanged(with: flags([.command], window: h.window))
            XCTAssertTrue(h.delegate.debugIsIntegratedForTesting(), "Command is still held: \(label)")
            overview.flagsChanged(with: flags([], window: h.window))
            XCTAssertEqual(h.delegate.debugCurrentSplitControllerIDsForTesting(), [ids[0], ids[1]], label)

        case .shiftSelectAllButton:
            overview.flagsChanged(with: flags([.shift], window: h.window))
            click(center(targets().workspaces[0].selectAll), modifiers: [.shift])
            overview.flagsChanged(with: flags([], window: h.window))
            XCTAssertEqual(h.delegate.debugCurrentSplitControllerIDsForTesting(), ids, label)

        case .shiftDeselectButton:
            overview.flagsChanged(with: flags([.shift], window: h.window))
            click(center(targets().workspaces[0].selectAll), modifiers: [.shift])
            click(center(targets().workspaces[0].deselect), modifiers: [.shift])
            overview.flagsChanged(with: flags([], window: h.window))
            assertStillOverview()

        case .shiftClickTwice:
            // The second Shift+click takes the terminal out of the selection again.
            overview.flagsChanged(with: flags([.shift], window: h.window))
            click(center(try terminal(1).thumbnail), modifiers: [.shift])
            click(center(try terminal(1).thumbnail), modifiers: [.shift])
            overview.flagsChanged(with: flags([], window: h.window))
            assertStillOverview()

        case .closeTerminalConfirmed:
            modals.answerNextAlert(pressing: "Remove Terminal")
            click(center(try terminal(1).close))
            XCTAssertEqual(modals.presentedAlerts.count, 1, label)
            XCTAssertEqual(h.manager.terminals.map(\.id), [ids[0], ids[2]], label)
            XCTAssertTrue(h.delegate.debugIsIntegratedForTesting(), label)
            XCTAssertEqual(targets().workspaces.flatMap(\.terminals).map(\.id), [ids[0], ids[2]], label)

        case .closeTerminalCancelled:
            modals.answerNextAlert(pressing: "Cancel")
            click(center(try terminal(1).close))
            XCTAssertEqual(modals.presentedAlerts.count, 1, label)
            assertStillOverview()

        case .addTerminalToWorkspace:
            click(center(workspace.add))
            XCTAssertEqual(h.manager.terminals.count, ids.count + 1, label)
            let added = try XCTUnwrap(h.manager.terminals.first { !ids.contains($0.id) }, label)
            XCTAssertEqual(workspaceName(of: added), "Matrix", label)
            XCTAssertTrue(h.delegate.debugIsIntegratedForTesting(), label)
            XCTAssertEqual(targets().workspaces[0].terminals.count, ids.count + 1, label)

        case .addWorkspace:
            modals.answerNextAlert(pressing: "Add") { alert in
                (alert.accessoryView as? NSTextField)?.stringValue = "  \u{958B}\u{767A} Second  "
            }
            click(center(targets().addWorkspace))
            XCTAssertEqual(modals.presentedAlerts, ["Add Workspace"], label)
            XCTAssertEqual(Set(targets().workspaces.map(\.name)), ["Matrix", "\u{958B}\u{767A} Second"], label)
            XCTAssertEqual(targets().workspaces.first { $0.name == "Matrix" }?.terminals.map(\.id), ids, label)
            XCTAssertEqual(targets().workspaces.first { $0.name != "Matrix" }?.terminals.count, 0, label)
            assertStillOverview()

        case .addWorkspaceEmptyNameThenCancel:
            modals.answerNextAlert(pressing: "Add") { ($0.accessoryView as? NSTextField)?.stringValue = "   " }
            modals.answerNextAlert(pressing: "OK")
            modals.answerNextAlert(pressing: "Cancel")
            click(center(targets().addWorkspace))
            XCTAssertEqual(modals.presentedAlerts, ["Add Workspace", "Workspace name cannot be empty.", "Add Workspace"], label)
            XCTAssertEqual(targets().workspaces.map(\.name), ["Matrix"], label)
            assertStillOverview()

        case .removeWorkspaceConfirmed:
            modals.answerNextAlert(pressing: "Add") { ($0.accessoryView as? NSTextField)?.stringValue = "Keep" }
            click(center(targets().addWorkspace))
            let matrix = try XCTUnwrap(targets().workspaces.first { $0.name == "Matrix" }, label)
            modals.answerNextAlert(pressing: "Remove Workspace")
            click(center(matrix.close))
            XCTAssertEqual(h.manager.terminals.count, 0, label)
            XCTAssertEqual(targets().workspaces.map(\.name), ["Keep"], label)
            XCTAssertTrue(h.delegate.debugIsIntegratedForTesting(), label)

        case .removeWorkspaceCancelled:
            modals.answerNextAlert(pressing: "Cancel")
            click(center(workspace.close))
            XCTAssertEqual(modals.presentedAlerts.count, 1, label)
            XCTAssertEqual(targets().workspaces.map(\.name), ["Matrix"], label)
            assertStillOverview()

        case .renameWorkspace:
            modals.answerNextAlert(pressing: "Rename") { alert in
                let field = alert.accessoryView as? NSTextField
                XCTAssertEqual(field?.stringValue, "Matrix", label)
                field?.stringValue = "\u{672C}\u{756A}"
            }
            let header = workspace.header
            click(NSPoint(x: header.minX + 30, y: header.midY), clicks: 2)
            XCTAssertEqual(controllers.map(workspaceName(of:)), Array(repeating: "\u{672C}\u{756A}", count: ids.count), label)
            XCTAssertEqual(targets().workspaces.map(\.name), ["\u{672C}\u{756A}"], label)
            assertStillOverview()

        case .renameWorkspaceCancelled:
            modals.answerNextAlert(pressing: "Cancel") { ($0.accessoryView as? NSTextField)?.stringValue = "Other" }
            let header = workspace.header
            click(NSPoint(x: header.minX + 30, y: header.midY), clicks: 2)
            XCTAssertEqual(targets().workspaces.map(\.name), ["Matrix"], label)
            assertStillOverview()

        case .renameTerminal:
            modals.answerNextAlert(pressing: "Save") { ($0.accessoryView as? NSTextField)?.stringValue = " \u{30D3}\u{30EB}\u{30C9} build " }
            click(try titlePoint(2), clicks: 2)
            XCTAssertEqual(controllers[2].customTitle, "\u{30D3}\u{30EB}\u{30C9} build", label)
            XCTAssertNil(controllers[0].customTitle, label)
            assertStillOverview()

        case .renameTerminalToEmpty:
            modals.answerNextAlert(pressing: "Save") { ($0.accessoryView as? NSTextField)?.stringValue = "Named" }
            click(try titlePoint(0), clicks: 2)
            XCTAssertEqual(controllers[0].customTitle, "Named", label)
            modals.answerNextAlert(pressing: "Save") { alert in
                let field = alert.accessoryView as? NSTextField
                XCTAssertEqual(field?.stringValue, "Named", label)
                field?.stringValue = "  "
            }
            click(try titlePoint(0), clicks: 2)
            XCTAssertNil(controllers[0].customTitle, "An empty name returns to the directory name: \(label)")
            assertStillOverview()

        case .dropTerminalOnOtherWorkspace:
            modals.answerNextAlert(pressing: "Add") { ($0.accessoryView as? NSTextField)?.stringValue = "Other" }
            click(center(targets().addWorkspace))
            let other = try XCTUnwrap(targets().workspaces.first { $0.name == "Other" }, label)
            let pasteboard = NSPasteboard(name: NSPasteboard.Name("pterm.test.drag.\(UUID().uuidString)"))
            defer { pasteboard.releaseGlobally() }
            pasteboard.clearContents()
            pasteboard.setString(ids[1].uuidString, forType: .string)
            let location = overview.convert(NSPoint(x: other.header.minX + 30, y: other.header.midY), to: nil)
            XCTAssertTrue(overview.performDragOperation(Drop(pasteboard: pasteboard, location: location)), label)
            XCTAssertEqual(controllers.map(workspaceName(of:)), ["Matrix", "Other", "Matrix"], label)
            XCTAssertEqual(targets().workspaces.first { $0.name == "Other" }?.terminals.map(\.id), [ids[1]], label)
            assertStillOverview()

        case .dropTerminalToReorder:
            let pasteboard = NSPasteboard(name: NSPasteboard.Name("pterm.test.drag.\(UUID().uuidString)"))
            defer { pasteboard.releaseGlobally() }
            pasteboard.clearContents()
            pasteboard.setString(ids[2].uuidString, forType: .string)
            // Dropped on the left half of the first thumbnail: it becomes the first terminal.
            let first = try terminal(0).thumbnail
            let location = overview.convert(NSPoint(x: first.minX + first.width * 0.2, y: first.midY), to: nil)
            XCTAssertTrue(overview.performDragOperation(Drop(pasteboard: pasteboard, location: location)), label)
            XCTAssertEqual(order(h.manager.terminals.map(\.id)), [2, 0, 1], label)
            XCTAssertEqual(order(targets().workspaces[0].terminals.map(\.id)), [2, 0, 1], label)
            XCTAssertTrue(h.delegate.debugIsIntegratedForTesting(), label)

        case .dropWorkspaceToReorder:
            modals.answerNextAlert(pressing: "Add") { ($0.accessoryView as? NSTextField)?.stringValue = "Other" }
            click(center(targets().addWorkspace))
            let before = targets().workspaces.map(\.name)
            XCTAssertEqual(Set(before), ["Matrix", "Other"], label)
            let pasteboard = NSPasteboard(name: NSPasteboard.Name("pterm.test.drag.\(UUID().uuidString)"))
            defer { pasteboard.releaseGlobally() }
            pasteboard.clearContents()
            // The last workspace is dropped above the first one and becomes the first.
            pasteboard.setString(before[1], forType: IntegratedView.debugWorkspacePasteboardTypeForTesting)
            let first = targets().workspaces[0]
            let location = overview.convert(NSPoint(x: first.header.midX, y: first.header.minY - 2), to: nil)
            XCTAssertTrue(overview.performDragOperation(Drop(pasteboard: pasteboard, location: location)), label)
            XCTAssertEqual(targets().workspaces.map(\.name), [before[1], before[0]], label)
            assertStillOverview()

        case .dropForeignText:
            let pasteboard = NSPasteboard(name: NSPasteboard.Name("pterm.test.drag.\(UUID().uuidString)"))
            defer { pasteboard.releaseGlobally() }
            pasteboard.clearContents()
            pasteboard.setString("not a terminal", forType: .string)
            let location = overview.convert(center(try terminal(0).thumbnail), to: nil)
            XCTAssertFalse(overview.performDragOperation(Drop(pasteboard: pasteboard, location: location)), label)
            assertStillOverview()

        case .commandAKey:
            XCTAssertTrue(overview.performKeyEquivalent(with: key("a", keyCode: 0, modifiers: [.command], window: h.window)), label)
            XCTAssertEqual(h.delegate.debugCurrentSplitControllerIDsForTesting(), ids, label)

        case .plainKey:
            overview.keyDown(with: key("x", keyCode: 7, window: h.window))
            overview.keyDown(with: key("\r", keyCode: 36, window: h.window))
            assertStillOverview()

        case .wheel:
            let event = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: -3, wheel2: 0, wheel3: 0)!
            event.flags = []
            overview.scrollWheel(with: NSEvent(cgEvent: event)!)
            assertStillOverview()

        case .hover:
            overview.mouseMoved(with: mouse(.mouseMoved, at: center(try terminal(0).thumbnail), in: overview, window: h.window))
            overview.mouseMoved(with: mouse(.mouseMoved, at: center(try terminal(1).close), in: overview, window: h.window))
            overview.mouseExited(with: mouse(.mouseMoved, at: center(try terminal(1).close), in: overview, window: h.window))
            assertStillOverview()
        }
    }

    // MARK: - Split view

    func testEverySplitViewOperation() throws {
        for state in TerminalState.allCases {
            for operation in SplitOperation.allCases {
                try withTemporaryPtermConfig { _ in
                    let modals = ModalScript()
                    defer { modals.restore() }
                    let harness = try Harness(presentation: .split, state: state)
                    defer { harness.tearDown() }
                    let label = "\(operation) / \(state)"
                    try XCTContext.runActivity(named: label) { _ in
                        try verify(operation, harness, state, label)
                    }
                }
            }
        }
    }

    private func verify(_ operation: SplitOperation, _ h: Harness, _ state: TerminalState, _ label: String) throws {
        let split = try XCTUnwrap(h.splitContainer, label)
        let ids = h.manager.terminals.map(\.id)
        let panes = h.allViews.compactMap { $0 as? TerminalView }
        func pane(_ index: Int) throws -> TerminalView {
            try XCTUnwrap(panes.first { $0.terminalController?.id == ids[index] }, label)
        }
        func click(_ view: TerminalView, modifiers: NSEvent.ModifierFlags = []) {
            let point = NSPoint(x: view.bounds.midX, y: view.bounds.midY)
            view.mouseDown(with: mouse(.leftMouseDown, at: point, in: view, window: h.window, modifiers: modifiers))
            view.mouseUp(with: mouse(.leftMouseUp, at: point, in: view, window: h.window, modifiers: modifiers))
        }
        XCTAssertEqual(panes.count, ids.count, label)

        switch operation {
        case .backButton:
            let button = try XCTUnwrap(h.delegate.debugTitlebarBackButtonForTesting, label)
            XCTAssertFalse(button.isHidden, "The title bar offers the way back while terminals fill the window: \(label)")
            button.performClick(nil)
            XCTAssertTrue(h.delegate.debugIsIntegratedForTesting(), label)
            XCTAssertTrue(button.isHidden, "There is nowhere to go back to from the overview: \(label)")
            XCTAssertEqual(h.manager.terminals.map(\.id), ids, label)
            XCTAssertEqual(h.allSentInput, Data(), label)

        case .clickOtherPane:
            let before = try XCTUnwrap(split.activeController?.id, label)
            let otherIndex = try XCTUnwrap(ids.firstIndex { $0 != before }, label)
            click(try pane(otherIndex))
            XCTAssertEqual(split.activeController?.id, ids[otherIndex], label)
            XCTAssertTrue(h.window.firstResponder === (try pane(otherIndex)), label)
            // The operations of the menu bar now reach the pane that was clicked.
            let sentByClick = h.allSentInput
            h.pasteboard.clearContents()
            h.pasteboard.setString("to clicked pane", forType: .string)
            XCTAssertTrue(h.perform(.paste), label)
            let received = String(decoding: h.input(sentTo: h.manager.terminals[otherIndex]), as: UTF8.self)
            XCTAssertTrue(received.contains("to clicked pane"), "\(label): \(received.debugDescription)")
            XCTAssertEqual(h.input(sentTo: h.manager.terminals.first { $0.id == before }!),
                           Data(), "The pane that lost focus receives nothing: \(label)")
            if state != .mouseTrackingApplication { XCTAssertEqual(sentByClick, Data(), label) }

        case .commandClickPane:
            click(try pane(1), modifiers: [.command])
            XCTAssertEqual(h.delegate.debugCurrentFocusedControllerIDForTesting(), ids[1], label)
            XCTAssertEqual(h.allSentInput, Data(), "A Command+click belongs to pterm, not to the application: \(label)")
            // The same click in the maximized terminal returns to the split it came from.
            let maximized = try XCTUnwrap(h.allViews.compactMap { $0 as? TerminalView }.first, label)
            click(maximized, modifiers: [.command])
            XCTAssertEqual(h.delegate.debugCurrentSplitControllerIDsForTesting(), ids, label)

        case .shiftCommandClickTwoAndRelease:
            h.holdModifiers([.shift, .command])
            click(try pane(0), modifiers: [.shift, .command])
            click(try pane(2), modifiers: [.shift, .command])
            XCTAssertEqual(h.delegate.debugCurrentSplitControllerIDsForTesting(), ids, "Nothing happens until Command is released: \(label)")
            h.holdModifiers([])
            XCTAssertEqual(h.delegate.debugCurrentSplitControllerIDsForTesting(), [ids[0], ids[2]], label)
            XCTAssertEqual(h.allSentInput, Data(), label)

        case .typeIntoEachPane:
            for index in ids.indices {
                let view = try pane(index)
                XCTAssertTrue(h.window.makeFirstResponder(view), label)
                view.keyDown(with: key("\(index)", keyCode: 18, window: h.window))
            }
            for (index, controller) in h.manager.terminals.enumerated() {
                XCTAssertEqual(String(decoding: h.input(sentTo: controller), as: UTF8.self), "\(index)", label)
            }
        }
    }

    // MARK: - Status bar and search bar

    func testEveryStatusBarAndSearchBarOperation() throws {
        for presentation in [OperationMatrixTests.Presentation.focused, .split] {
            for state in TerminalState.allCases {
                for operation in ChromeOperation.allCases {
                    try withTemporaryPtermConfig { _ in
                        let modals = ModalScript()
                        defer { modals.restore() }
                        let harness = try Harness(presentation: presentation, state: state)
                        defer { harness.tearDown() }
                        let label = "\(operation) / \(presentation) / \(state)"
                        try XCTContext.runActivity(named: label) { _ in
                            try verify(operation, harness, label)
                        }
                    }
                }
            }
        }
    }

    private func verify(_ operation: ChromeOperation, _ h: Harness, _ label: String) throws {
        let view = try XCTUnwrap(h.activeView, label)
        let controller = try XCTUnwrap(h.activeController, label)
        let statusBar = h.delegate.debugStatusBarViewForTesting
        func statusButton(_ identifier: String) throws -> NSButton {
            try XCTUnwrap(statusBar.subviews.compactMap { $0 as? NSButton }.first { $0.identifier?.rawValue == identifier }, label)
        }
        func openSearch() throws -> (bar: SearchBarView, field: NSSearchField) {
            XCTAssertTrue(h.perform(.find), label)
            let bar = try XCTUnwrap(h.searchBar, label)
            let field = try XCTUnwrap(bar.subviews.compactMap { $0 as? NSSearchField }.first, label)
            return (bar, field)
        }
        func type(_ query: String, into field: NSSearchField) {
            field.stringValue = query
            NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: field)
        }
        func selectedText() -> String? { view.selection.flatMap { controller.selectedText(for: $0) } }
        func countLabel(in bar: SearchBarView) -> String? {
            bar.subviews.compactMap { $0 as? NSTextField }.first { !($0 is NSSearchField) }?.stringValue
        }

        switch operation {
        case .statusBarBackButton:
            let button = try statusButton("statusbar.backButton")
            XCTAssertFalse(button.isHidden, "The way back is offered while a terminal fills the window: \(label)")
            button.performClick(nil)
            XCTAssertTrue(h.delegate.debugIsIntegratedForTesting(), label)
            XCTAssertEqual(h.allSentInput, Data(), label)

        case .statusBarNoteButton:
            let before = Set(NSApp.windows.map(ObjectIdentifier.init))
            try statusButton("statusbar.noteButton").performClick(nil)
            let opened = NSApp.windows.filter { !before.contains(ObjectIdentifier($0)) && $0.isVisible }
            XCTAssertEqual(opened.count, 1, label)
            // Asking again brings the same editor forward instead of opening a second one.
            try statusButton("statusbar.noteButton").performClick(nil)
            XCTAssertEqual(NSApp.windows.filter { !before.contains(ObjectIdentifier($0)) && $0.isVisible }.count, 1, label)
            opened.forEach { $0.close() }
            spin()
            XCTAssertEqual(h.allSentInput, Data(), label)

        case .searchTypeQuery:
            let (bar, field) = try openSearch()
            XCTAssertTrue(h.window.firstResponder === field || h.window.firstResponder === field.currentEditor(), label)
            type("bravo", into: field)
            XCTAssertEqual(selectedText(), "bravo", label)
            XCTAssertEqual(countLabel(in: bar), "1/2", label)
            // Clearing the query drops the highlight of the last match.
            type("", into: field)
            XCTAssertNil(view.selection, label)
            XCTAssertEqual(h.allSentInput, Data(), "Searching types nothing into the terminal: \(label)")

        case .searchNextButton, .searchPreviousButton, .searchReturnKey:
            let (bar, field) = try openSearch()
            type("bravo", into: field)
            let first = try XCTUnwrap(view.selection?.anchor, label)
            let buttons = bar.subviews.compactMap { $0 as? NSButton }
            XCTAssertEqual(buttons.count, 2, label)
            switch operation {
            case .searchNextButton: buttons[1].performClick(nil)
            case .searchPreviousButton: buttons[0].performClick(nil)
            default: XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(field.action), to: field.target, from: field), label)
            }
            XCTAssertEqual(countLabel(in: bar), "2/2", label)
            XCTAssertEqual(selectedText(), "bravo", label)
            XCTAssertNotEqual(view.selection?.anchor, first, label)
            XCTAssertEqual(h.allSentInput, Data(), label)

        case .searchEscape:
            let (bar, field) = try openSearch()
            type("bravo", into: field)
            bar.cancelOperation(nil)
            XCTAssertNil(h.searchBar, label)
            XCTAssertNil(view.selection, label)
            XCTAssertEqual(h.allSentInput, Data(), label)
            // The bar opens again, empty, for the next search.
            let (again, againField) = try openSearch()
            XCTAssertEqual(againField.stringValue, "", label)
            XCTAssertFalse(again === bar, label)

        case .windowBackShortcut:
            // Command+` is taken by the window before any view sees it.
            let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command],
                                         timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: h.window.windowNumber,
                                         context: nil, characters: "`", charactersIgnoringModifiers: "`",
                                         isARepeat: false, keyCode: 50)!
            h.window.sendEvent(event)
            XCTAssertTrue(h.delegate.debugIsIntegratedForTesting(), label)
            XCTAssertEqual(h.allSentInput, Data(), label)

        case .windowInterruptShortcut:
            // Control+C interrupts at once, ahead of everything queued for the terminal.
            XCTAssertTrue(h.window.firstResponder === view, label)
            let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.control],
                                         timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: h.window.windowNumber,
                                         context: nil, characters: "\u{03}", charactersIgnoringModifiers: "c",
                                         isARepeat: false, keyCode: 8)!
            h.window.sendEvent(event)
            XCTAssertEqual(h.input(sentTo: controller), Data([0x03]), label)
            XCTAssertEqual(h.allSentInput, Data([0x03]), label)
            // In the search field the same key is not an interrupt.
            let (_, field) = try openSearch()
            XCTAssertFalse(h.window.firstResponder === view, label)
            _ = field
            h.window.sendEvent(event)
            XCTAssertEqual(h.allSentInput, Data([0x03]), label)

        case .windowOrdinaryKey:
            let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                         timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: h.window.windowNumber,
                                         context: nil, characters: "q", charactersIgnoringModifiers: "q",
                                         isARepeat: false, keyCode: 12)!
            h.window.sendEvent(event)
            XCTAssertEqual(String(decoding: h.input(sentTo: controller), as: UTF8.self), "q", label)
            XCTAssertEqual(h.allSentInput, h.input(sentTo: controller), label)
            XCTAssertFalse(h.delegate.debugIsIntegratedForTesting(), label)

        case .searchNoMatch:
            let (bar, field) = try openSearch()
            view.selectAll()
            type("no such text anywhere", into: field)
            XCTAssertNil(view.selection, label)
            XCTAssertEqual(countLabel(in: bar), "0", label)
            XCTAssertTrue(h.perform(.findNext), label)
            XCTAssertTrue(h.perform(.findPrevious), label)
            XCTAssertNil(view.selection, label)
            XCTAssertEqual(h.allSentInput, Data(), label)
        }
    }

    func testOverviewPreservesScrollPositionAcrossFocusedAndSplitTransitions() throws {
        try withTemporaryPtermConfig { _ in
            let modals = ModalScript()
            defer { modals.restore() }
            let h = try Harness(presentation: .integrated, state: .plainShell)
            defer { h.tearDown() }

            // Add enough workspaces and terminals so Overview vertically overflows the window.
            let initialCount = h.manager.terminals.count
            for wsIndex in 1...4 {
                let workspaceName = "ScrollWS-\(wsIndex)"
                for _ in 0..<2 {
                    _ = try h.manager.addTerminal(
                        initialDirectory: NSTemporaryDirectory(),
                        executablePath: "/bin/sleep",
                        executableArguments: ["60"],
                        workspaceName: workspaceName,
                        fontName: h.renderer.glyphAtlas.fontName,
                        fontSize: Double(h.renderer.glyphAtlas.fontSize)
                    )
                }
            }
            XCTAssertGreaterThan(h.manager.terminals.count, initialCount)

            func currentOverview() throws -> IntegratedView {
                try XCTUnwrap(h.allViews.compactMap { $0 as? IntegratedView }.first)
            }
            func currentOverlay() throws -> ScrollbarOverlayView {
                try XCTUnwrap(h.allViews.compactMap { $0 as? ScrollbarOverlayView }.first)
            }
            func returnToOverviewViaShortcut() {
                let backEvent = key("`", keyCode: 50, modifiers: [.command], window: h.window)
                h.window.sendEvent(backEvent)
                XCTAssertTrue(h.delegate.debugIsIntegratedForTesting())
            }

            let initialOverview = try currentOverview()
            initialOverview.terminalListDidChange()
            _ = initialOverview.debugHitTargetsForTesting()

            let initialOverlay = try currentOverlay()
            initialOverlay.layoutSubtreeIfNeeded()
            let docHeight = initialOverlay.documentView?.frame.height ?? 0
            let clipHeight = initialOverlay.contentView.bounds.height
            let maxScroll = docHeight - clipHeight
            XCTAssertGreaterThan(maxScroll, 120, "Overview content must overflow vertically to test scrolling")

            // Scroll down partway through the Overview.
            let targetScroll = min(maxScroll, max(120, floor(maxScroll * 0.6)))
            initialOverlay.contentView.scroll(to: NSPoint(x: 0, y: targetScroll))
            initialOverlay.reflectScrolledClipView(initialOverlay.contentView)
            let beforeTargets = initialOverview.debugHitTargetsForTesting()
            let savedOffset = initialOverview.currentScrollOffset
            XCTAssertEqual(savedOffset, targetScroll, accuracy: 1.0)

            // Pick a terminal visible in the scrolled viewport.
            let visibleTerminals = beforeTargets.workspaces
                .flatMap(\.terminals)
                .filter { initialOverview.bounds.contains(center($0.thumbnail)) }
            XCTAssertGreaterThanOrEqual(visibleTerminals.count, 2)
            let firstVisible = visibleTerminals[0]
            let secondVisible = visibleTerminals[1]

            // 1. Click a thumbnail to enter Focused view, then return to Overview.
            let clickPoint = center(firstVisible.thumbnail)
            initialOverview.mouseDown(with: mouse(.leftMouseDown, at: clickPoint, in: initialOverview, window: h.window))
            initialOverview.mouseUp(with: mouse(.leftMouseUp, at: clickPoint, in: initialOverview, window: h.window))
            XCTAssertEqual(h.delegate.debugCurrentFocusedControllerIDForTesting(), firstVisible.id)

            returnToOverviewViaShortcut()
            let afterFocusedOverview = try currentOverview()
            let afterFocusedOverlay = try currentOverlay()
            XCTAssertEqual(afterFocusedOverview.currentScrollOffset, savedOffset, accuracy: 1.0)
            XCTAssertEqual(afterFocusedOverlay.contentView.bounds.origin.y, savedOffset, accuracy: 1.0)

            let afterFocusedTargets = afterFocusedOverview.debugHitTargetsForTesting()
            let restoredFirst = try XCTUnwrap(
                afterFocusedTargets.workspaces.flatMap(\.terminals).first { $0.id == firstVisible.id }
            )
            XCTAssertEqual(restoredFirst.thumbnail.origin.y, firstVisible.thumbnail.origin.y, accuracy: 1.0)

            // 2. Shift-click two visible terminals to enter Split view, then return to Overview.
            let restoredSecond = try XCTUnwrap(
                afterFocusedTargets.workspaces.flatMap(\.terminals).first { $0.id == secondVisible.id }
            )
            afterFocusedOverview.flagsChanged(with: flags([.shift], window: h.window))
            for terminal in [restoredFirst, restoredSecond] {
                let pt = center(terminal.thumbnail)
                afterFocusedOverview.mouseDown(with: mouse(.leftMouseDown, at: pt, in: afterFocusedOverview, window: h.window, modifiers: [.shift]))
                afterFocusedOverview.mouseUp(with: mouse(.leftMouseUp, at: pt, in: afterFocusedOverview, window: h.window, modifiers: [.shift]))
            }
            afterFocusedOverview.flagsChanged(with: flags([], window: h.window))
            XCTAssertEqual(Set(try XCTUnwrap(h.delegate.debugCurrentSplitControllerIDsForTesting())), Set([firstVisible.id, secondVisible.id]))

            returnToOverviewViaShortcut()
            let afterSplitOverview = try currentOverview()
            let afterSplitOverlay = try currentOverlay()
            XCTAssertEqual(afterSplitOverview.currentScrollOffset, savedOffset, accuracy: 1.0)
            XCTAssertEqual(afterSplitOverlay.contentView.bounds.origin.y, savedOffset, accuracy: 1.0)

            // 3. Enter Focused view, remove extra terminals so Overview shrinks, and verify
            //    scroll offset clamps cleanly to the new valid range upon return.
            let splitTargets = afterSplitOverview.debugHitTargetsForTesting()
            let clickAgain = try XCTUnwrap(
                splitTargets.workspaces.flatMap(\.terminals).first { $0.id == firstVisible.id }
            )
            let ptAgain = center(clickAgain.thumbnail)
            afterSplitOverview.mouseDown(with: mouse(.leftMouseDown, at: ptAgain, in: afterSplitOverview, window: h.window))
            afterSplitOverview.mouseUp(with: mouse(.leftMouseUp, at: ptAgain, in: afterSplitOverview, window: h.window))
            XCTAssertEqual(h.delegate.debugCurrentFocusedControllerIDForTesting(), firstVisible.id)

            for controller in h.manager.terminals where controller.id != firstVisible.id {
                h.manager.removeTerminal(controller)
            }
            returnToOverviewViaShortcut()
            let clampedOverview = try currentOverview()
            let clampedOverlay = try currentOverlay()
            let clampedMax = max(0, (clampedOverlay.documentView?.frame.height ?? 0) - clampedOverlay.contentView.bounds.height)
            XCTAssertEqual(clampedOverview.currentScrollOffset, min(savedOffset, clampedMax), accuracy: 1.0)
            XCTAssertEqual(clampedOverlay.contentView.bounds.origin.y, min(savedOffset, clampedMax), accuracy: 1.0)
            XCTAssertFalse(modals.hasUnusedAnswers)
        }
    }

    // MARK: - Overview Click Reliability Regressions

    func testOverviewViewsDisableWindowBackgroundDraggingAndRouteClicksThroughWindow() throws {
        try withTemporaryPtermConfig { _ in
            let modals = ModalScript()
            defer { modals.restore() }
            let h = try Harness(presentation: .integrated, state: .plainShell)
            defer { h.tearDown() }

            h.window.makeKeyAndOrderFront(nil)
            let overview = try XCTUnwrap(h.allViews.compactMap { $0 as? IntegratedView }.first)
            XCTAssertFalse(
                overview.mouseDownCanMoveWindow,
                "Overview is non-opaque for glass material, so mouseDownCanMoveWindow must be false to prevent WindowServer from hijacking clicks as window drags"
            )

            // Verify every thumbnail hit-tests directly to IntegratedView through the real window hierarchy
            // (including ScrollbarOverlayView and NSGlassEffectView) and opens via window.sendEvent.
            let rootSuperview = try XCTUnwrap(h.window.contentView?.superview)
            let targets = overview.debugHitTargetsForTesting()
            let terminals = targets.workspaces.flatMap(\.terminals)
            XCTAssertEqual(terminals.count, h.manager.terminals.count)
            for terminal in terminals {
                let windowPoint = overview.convert(center(terminal.thumbnail), to: nil)
                let superviewPoint = rootSuperview.convert(windowPoint, from: nil)
                XCTAssertTrue(
                    rootSuperview.hitTest(superviewPoint) === overview,
                    "Window hitTest at thumbnail center must resolve to IntegratedView"
                )
            }

            let target = terminals[1]
            let clickPoint = center(target.thumbnail)
            h.window.sendEvent(mouse(.leftMouseDown, at: clickPoint, in: overview, window: h.window))
            h.window.sendEvent(mouse(.leftMouseUp, at: clickPoint, in: overview, window: h.window))
            XCTAssertEqual(h.delegate.debugCurrentFocusedControllerIDForTesting(), target.id)
        }
    }

    func testOverviewAcceptsFirstMouseWhenAnotherWindowIsKey() throws {
        try withTemporaryPtermConfig { _ in
            let modals = ModalScript()
            defer { modals.restore() }
            let h = try Harness(presentation: .integrated, state: .plainShell)
            defer { h.tearDown() }

            // Put Overview on screen, then make an auxiliary window key so Overview's window is NOT key.
            h.window.orderFront(nil)
            let otherWindow = NSWindow(
                contentRect: NSRect(x: 40, y: 40, width: 200, height: 120),
                styleMask: [.titled, .closable],
                backing: .buffered,
                defer: false
            )
            otherWindow.isReleasedWhenClosed = false
            otherWindow.makeKeyAndOrderFront(nil)
            defer { otherWindow.close() }

            let overview = try XCTUnwrap(h.allViews.compactMap { $0 as? IntegratedView }.first)
            let target = try XCTUnwrap(overview.debugHitTargetsForTesting().workspaces.flatMap(\.terminals).first)
            let clickPoint = center(target.thumbnail)
            let downEvent = mouse(.leftMouseDown, at: clickPoint, in: overview, window: h.window)
            let upEvent = mouse(.leftMouseUp, at: clickPoint, in: overview, window: h.window)
            XCTAssertTrue(
                overview.acceptsFirstMouse(for: downEvent),
                "Clicking a terminal thumbnail in an inactive/non-key Overview window must respond on the first click"
            )
            h.window.sendEvent(downEvent)
            h.window.sendEvent(upEvent)
            XCTAssertEqual(h.delegate.debugCurrentFocusedControllerIDForTesting(), target.id)
        }
    }

    func testOverviewTooltipWindowIgnoresMouseEventsAndHidesOnMouseDown() throws {
        try withTemporaryPtermConfig { _ in
            let modals = ModalScript()
            defer { modals.restore() }
            let h = try Harness(presentation: .integrated, state: .plainShell)
            defer { h.tearDown() }

            h.window.makeKeyAndOrderFront(nil)
            let overview = try XCTUnwrap(h.allViews.compactMap { $0 as? IntegratedView }.first)
            let targets = overview.debugHitTargetsForTesting()
            let terminal = try XCTUnwrap(targets.workspaces.first?.terminals.first)

            // Hover over the terminal's close button / title bar to pop up the floating tooltip window.
            let hoverPoint = center(terminal.close)
            overview.mouseMoved(with: mouse(.mouseMoved, at: hoverPoint, in: overview, window: h.window))
            XCTAssertTrue(overview.hasTooltipWindow, "Hovering an overview control should show the tooltip window")

            let floatingTooltipWindows = NSApp.windows.filter {
                $0 !== h.window && $0.isVisible && $0.level == .floating && $0.styleMask == [.borderless]
            }
            let tipWindow = try XCTUnwrap(floatingTooltipWindows.first)
            XCTAssertTrue(
                tipWindow.ignoresMouseEvents,
                "Overview tooltip window must ignore mouse events so it can never intercept clicks over nearby thumbnails"
            )

            // Clicking the thumbnail must immediately dismiss the tooltip and open the terminal.
            let thumbCenter = center(terminal.thumbnail)
            h.window.sendEvent(mouse(.leftMouseDown, at: thumbCenter, in: overview, window: h.window))
            XCTAssertFalse(overview.hasTooltipWindow, "Tooltip must hide on mouseDown")
            h.window.sendEvent(mouse(.leftMouseUp, at: thumbCenter, in: overview, window: h.window))
            XCTAssertEqual(h.delegate.debugCurrentFocusedControllerIDForTesting(), terminal.id)
        }
    }

    func testOverviewThumbnailClickToleratesPointerDriftWithoutHijackingIntoDrag() throws {
        try withTemporaryPtermConfig { _ in
            let modals = ModalScript()
            defer { modals.restore() }
            let h = try Harness(presentation: .integrated, state: .plainShell)
            defer { h.tearDown() }

            h.window.makeKeyAndOrderFront(nil)
            // 1. Clicking on the title bar and drifting 4pt down into the thumbnail must NOT navigate.
            let overview = try XCTUnwrap(h.allViews.compactMap { $0 as? IntegratedView }.first)
            let first = try XCTUnwrap(overview.debugHitTargetsForTesting().workspaces.first?.terminals.first)
            let titleStart = NSPoint(x: first.title.midX, y: first.title.maxY - 2)
            let driftedIntoThumb = NSPoint(x: first.title.midX, y: first.thumbnail.minY + 2)
            h.window.sendEvent(mouse(.leftMouseDown, at: titleStart, in: overview, window: h.window))
            h.window.sendEvent(mouse(.leftMouseDragged, at: driftedIntoThumb, in: overview, window: h.window))
            h.window.sendEvent(mouse(.leftMouseUp, at: driftedIntoThumb, in: overview, window: h.window))
            XCTAssertTrue(h.delegate.debugIsIntegratedForTesting(), "A click that started on the title bar must not navigate when mouseUp drifts into the thumbnail")

            // 2. Clicking near the top of the thumbnail and drifting 4pt up onto the title bar MUST navigate.
            let thumbNearTop = NSPoint(x: first.thumbnail.midX, y: first.thumbnail.minY + 2)
            let driftedIntoTitle = NSPoint(x: first.thumbnail.midX, y: first.title.maxY - 2)
            h.window.sendEvent(mouse(.leftMouseDown, at: thumbNearTop, in: overview, window: h.window))
            h.window.sendEvent(mouse(.leftMouseDragged, at: driftedIntoTitle, in: overview, window: h.window))
            h.window.sendEvent(mouse(.leftMouseUp, at: driftedIntoTitle, in: overview, window: h.window))
            XCTAssertEqual(h.delegate.debugCurrentFocusedControllerIDForTesting(), first.id)

            // Return to Overview for test 3.
            h.window.sendEvent(key("`", keyCode: 50, modifiers: [.command], window: h.window))
            XCTAssertTrue(h.delegate.debugIsIntegratedForTesting())

            // 3. Clicking a thumbnail while the cursor is decelerating (10pt movement inside the thumbnail)
            //    must open the terminal rather than starting a drag session that drops as a no-op reorder.
            let overview2 = try XCTUnwrap(h.allViews.compactMap { $0 as? IntegratedView }.first)
            let second = try XCTUnwrap(overview2.debugHitTargetsForTesting().workspaces.first?.terminals.dropFirst().first)
            let start = center(second.thumbnail)
            let movedInside = NSPoint(x: start.x + 10, y: start.y + 3)
            XCTAssertTrue(second.thumbnail.contains(movedInside))
            h.window.sendEvent(mouse(.leftMouseDown, at: start, in: overview2, window: h.window))
            h.window.sendEvent(mouse(.leftMouseDragged, at: movedInside, in: overview2, window: h.window))
            h.window.sendEvent(mouse(.leftMouseUp, at: movedInside, in: overview2, window: h.window))
            XCTAssertEqual(
                h.delegate.debugCurrentFocusedControllerIDForTesting(),
                second.id,
                "A click with minor pointer movement inside the same thumbnail must open the terminal"
            )
        }
    }

    func testOverviewClickMatchesRenderedThumbnailAfterWindowEnlargesWhileScrolled() throws {
        try withTemporaryPtermConfig { _ in
            let modals = ModalScript()
            defer { modals.restore() }
            let h = try Harness(presentation: .integrated, state: .plainShell)
            defer { h.tearDown() }

            h.window.setFrame(NSRect(x: 0, y: 0, width: 520, height: 360), display: true)
            h.window.makeKeyAndOrderFront(nil)
            let extra = try h.manager.addTerminal(
                initialDirectory: NSTemporaryDirectory(),
                executablePath: "/bin/sleep",
                executableArguments: ["60"],
                workspaceName: "ResizeScrollWS-1",
                fontName: h.renderer.glyphAtlas.fontName,
                fontSize: Double(h.renderer.glyphAtlas.fontSize)
            )
            _ = extra

            let overview = try XCTUnwrap(h.allViews.compactMap { $0 as? IntegratedView }.first)
            let overlay = try XCTUnwrap(h.allViews.compactMap { $0 as? ScrollbarOverlayView }.first)
            overview.terminalListDidChange()
            _ = overview.debugHitTargetsForTesting()
            overlay.layoutSubtreeIfNeeded()

            let maxScroll = (overlay.documentView?.frame.height ?? 0) - overlay.contentView.bounds.height
            XCTAssertGreaterThan(maxScroll, 150)

            // Scroll down in Overview.
            let targetScroll = min(maxScroll, 150)
            overlay.contentView.scroll(to: NSPoint(x: 0, y: targetScroll))
            overlay.reflectScrolledClipView(overlay.contentView)
            XCTAssertEqual(overview.currentScrollOffset, targetScroll, accuracy: 1.0)

            // 1. Moderately resize while content still overflows by more than targetScroll:
            //    transient NSClipView resize must NOT clobber scrollOffset before documentView resizes.
            h.window.setFrame(NSRect(x: 0, y: 0, width: 540, height: 400), display: true)
            _ = overview.debugRenderedOverviewPixelStats(in: NSRect(x: 0, y: 0, width: 64, height: 64))
            let midMaxScroll = max(0, (overlay.documentView?.frame.height ?? 0) - overlay.contentView.bounds.height)
            XCTAssertEqual(overview.currentScrollOffset, min(targetScroll, midMaxScroll), accuracy: 1.0)

            // 2. Enlarge the window so both workspaces sit side-by-side in one row without scrolling
            //    (maxScroll == 0), then render one Overview frame (as Metal does on resize).
            h.window.setFrame(NSRect(x: 0, y: 0, width: 1280, height: 800), display: true)
            _ = overview.debugRenderedOverviewPixelStats(in: NSRect(x: 0, y: 0, width: 64, height: 64))

            let newMaxScroll = max(0, (overlay.documentView?.frame.height ?? 0) - overlay.contentView.bounds.height)
            XCTAssertEqual(newMaxScroll, 0, accuracy: 0.5)
            XCTAssertEqual(overview.currentScrollOffset, 0, accuracy: 0.5)
            XCTAssertEqual(overlay.contentView.bounds.origin.y, 0, accuracy: 0.5)
            let firstAfterResize = try XCTUnwrap(overview.debugHitTargetsForTesting().workspaces.first?.terminals.first)
            XCTAssertGreaterThan(firstAfterResize.thumbnail.minY, 0, "First terminal must not be shifted off-screen by stale clipView scroll offset")

            let clickPoint = center(firstAfterResize.thumbnail)
            h.window.sendEvent(mouse(.leftMouseDown, at: clickPoint, in: overview, window: h.window))
            h.window.sendEvent(mouse(.leftMouseUp, at: clickPoint, in: overview, window: h.window))
            XCTAssertEqual(h.delegate.debugCurrentFocusedControllerIDForTesting(), firstAfterResize.id)
        }
    }

    func testOverviewRecoversFromStaleShiftStateAndWindowLevelModifierRelease() throws {
        try withTemporaryPtermConfig { _ in
            let modals = ModalScript()
            defer { modals.restore() }
            let h = try Harness(presentation: .integrated, state: .plainShell)
            defer { h.tearDown() }

            h.window.makeKeyAndOrderFront(nil)
            let overview = try XCTUnwrap(h.allViews.compactMap { $0 as? IntegratedView }.first)
            let ids = h.manager.terminals.map(\.id)

            // 1. Even if IntegratedView is not firstResponder before Shift is pressed,
            //    Shift+clicking two thumbnails and releasing Shift through the window must commit split view.
            h.window.makeFirstResponder(nil)
            h.window.sendEvent(flags([.shift], window: h.window))
            let t0 = try XCTUnwrap(overview.debugHitTargetsForTesting().workspaces.first?.terminals.first { $0.id == ids[0] })
            let t1 = try XCTUnwrap(overview.debugHitTargetsForTesting().workspaces.first?.terminals.first { $0.id == ids[1] })
            h.window.sendEvent(mouse(.leftMouseDown, at: center(t0.thumbnail), in: overview, window: h.window, modifiers: [.shift]))
            h.window.sendEvent(mouse(.leftMouseUp, at: center(t0.thumbnail), in: overview, window: h.window, modifiers: [.shift]))
            h.window.sendEvent(mouse(.leftMouseDown, at: center(t1.thumbnail), in: overview, window: h.window, modifiers: [.shift]))
            h.window.sendEvent(mouse(.leftMouseUp, at: center(t1.thumbnail), in: overview, window: h.window, modifiers: [.shift]))
            h.window.sendEvent(flags([], window: h.window))
            XCTAssertEqual(h.delegate.debugCurrentSplitControllerIDsForTesting(), [ids[0], ids[1]])

            // Return to Overview for test 2.
            h.window.sendEvent(key("`", keyCode: 50, modifiers: [.command], window: h.window))
            XCTAssertTrue(h.delegate.debugIsIntegratedForTesting())

            // 2. Simulate Shift being pressed in Overview and then released while another app was active
            //    (so no Shift-up flagsChanged ever arrived). A subsequent plain click overlapping the
            //    workspace's bottom-right "Select All" overlap zone on the last thumbnail must open that
            //    terminal instead of triggering the hidden/stuck "Select All" button.
            let overview2 = try XCTUnwrap(h.allViews.compactMap { $0 as? IntegratedView }.first)
            overview2.flagsChanged(with: flags([.shift], window: h.window))
            let ws = try XCTUnwrap(overview2.debugHitTargetsForTesting().workspaces.first)
            let lastTerminal = try XCTUnwrap(ws.terminals.last)
            let overlapRect = lastTerminal.thumbnail.intersection(ws.selectAll)
            let clickPoint = overlapRect.isNull ? center(lastTerminal.thumbnail) : center(overlapRect)
            h.window.sendEvent(mouse(.leftMouseDown, at: clickPoint, in: overview2, window: h.window, modifiers: []))
            h.window.sendEvent(mouse(.leftMouseUp, at: clickPoint, in: overview2, window: h.window, modifiers: []))
            XCTAssertEqual(
                h.delegate.debugCurrentFocusedControllerIDForTesting(),
                lastTerminal.id,
                "Plain click without Shift must never be intercepted by a stuck Select All button"
            )
        }
    }

    func testOverviewAddWorkspaceButtonFrameTracksResizeBeforeNextDraw() throws {
        try withTemporaryPtermConfig { _ in
            let modals = ModalScript()
            defer { modals.restore() }
            let h = try Harness(presentation: .integrated, state: .plainShell, terminalCount: 6)
            defer { h.tearDown() }

            h.window.setFrame(NSRect(x: 0, y: 0, width: 520, height: 360), display: false)
            let overview = try XCTUnwrap(h.allViews.compactMap { $0 as? IntegratedView }.first)
            // Prime a render at the small window size so the floating "+" button was drawn near ~(460, 276).
            _ = overview.debugRenderedOverviewPixelStats(in: NSRect(x: 0, y: 0, width: 32, height: 32))
            let smallAddRect = overview.debugHitTargetsForTesting().addWorkspace

            // Enlarge the window WITHOUT rendering a new Metal frame yet.
            h.window.setFrame(NSRect(x: 0, y: 0, width: 1200, height: 800), display: false)
            let enlargedAddRect = overview.debugHitTargetsForTesting().addWorkspace
            XCTAssertNotEqual(
                enlargedAddRect,
                smallAddRect,
                "Add Workspace floating button hit rect must update immediately with bounds, not wait for the next Metal draw"
            )
            XCTAssertEqual(enlargedAddRect.maxX, overview.bounds.width - 20, accuracy: 0.5)
            XCTAssertEqual(enlargedAddRect.maxY, overview.bounds.height - 20, accuracy: 0.5)
        }
    }

    func testOverviewClickSucceedsAfterTerminalsExitWhileScrolledAndMidMomentumScroll() throws {
        try withTemporaryPtermConfig { _ in
            let modals = ModalScript()
            defer { modals.restore() }
            let h = try Harness(presentation: .integrated, state: .plainShell)
            defer { h.tearDown() }

            h.window.makeKeyAndOrderFront(nil)
            var extraControllers: [TerminalController] = []
            for wsIndex in 1...4 {
                let workspaceName = "ScrollExitWS-\(wsIndex)"
                for _ in 0..<2 {
                    let added = try h.manager.addTerminal(
                        initialDirectory: NSTemporaryDirectory(),
                        executablePath: "/bin/sleep",
                        executableArguments: ["60"],
                        workspaceName: workspaceName,
                        fontName: h.renderer.glyphAtlas.fontName,
                        fontSize: Double(h.renderer.glyphAtlas.fontSize)
                    )
                    extraControllers.append(added)
                }
            }

            let overview = try XCTUnwrap(h.allViews.compactMap { $0 as? IntegratedView }.first)
            let overlay = try XCTUnwrap(h.allViews.compactMap { $0 as? ScrollbarOverlayView }.first)
            overview.terminalListDidChange()
            _ = overview.debugHitTargetsForTesting()

            // 1. Send continuous trackpad gesture + momentum scrollWheel events and immediately click
            //    a visible thumbnail mid-momentum through window.sendEvent.
            func sendPreciseWheel(deltaY: Int32, phase: Int64, momentumPhase: Int64) throws {
                let cg = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                               wheel1: deltaY, wheel2: 0, wheel3: 0))
                cg.flags = []
                cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
                cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
                cg.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentumPhase)
                let mid = NSPoint(x: overview.bounds.midX, y: overview.bounds.midY)
                cg.location = h.window.convertPoint(toScreen: overview.convert(mid, to: nil))
                overlay.scrollWheel(with: try XCTUnwrap(NSEvent(cgEvent: cg)))
            }

            try sendPreciseWheel(deltaY: -60, phase: 1, momentumPhase: 0) // began
            try sendPreciseWheel(deltaY: -80, phase: 2, momentumPhase: 0) // changed
            try sendPreciseWheel(deltaY: 0, phase: 4, momentumPhase: 0)   // ended
            try sendPreciseWheel(deltaY: -40, phase: 0, momentumPhase: 1) // momentum began
            try sendPreciseWheel(deltaY: -30, phase: 0, momentumPhase: 2) // momentum changed
            XCTAssertGreaterThan(overview.currentScrollOffset, 150)

            let midMomentumVisible = try XCTUnwrap(
                overview.debugHitTargetsForTesting().workspaces
                    .flatMap(\.terminals)
                    .first { overview.bounds.contains(center($0.thumbnail)) }
            )
            let midClick = center(midMomentumVisible.thumbnail)
            h.window.sendEvent(mouse(.leftMouseDown, at: midClick, in: overview, window: h.window))
            h.window.sendEvent(mouse(.leftMouseUp, at: midClick, in: overview, window: h.window))
            XCTAssertEqual(h.delegate.debugCurrentFocusedControllerIDForTesting(), midMomentumVisible.id)

            // Return to Overview, preserving the scrolled offset.
            h.window.sendEvent(key("`", keyCode: 50, modifiers: [.command], window: h.window))
            XCTAssertTrue(h.delegate.debugIsIntegratedForTesting())

            let overview2 = try XCTUnwrap(h.allViews.compactMap { $0 as? IntegratedView }.first)
            let overlay2 = try XCTUnwrap(h.allViews.compactMap { $0 as? ScrollbarOverlayView }.first)
            XCTAssertGreaterThan(overview2.currentScrollOffset, 150)

            // 2. Remove all overflow terminals WHILE ALREADY IN OVERVIEW (without resizing the window).
            for extra in extraControllers {
                h.manager.removeTerminal(extra)
            }
            _ = overview2.debugRenderedOverviewPixelStats(in: NSRect(x: 0, y: 0, width: 64, height: 64))

            XCTAssertEqual(overview2.currentScrollOffset, 0, accuracy: 0.5)
            XCTAssertEqual(overlay2.contentView.bounds.origin.y, 0, accuracy: 0.5)

            let remainingTarget = try XCTUnwrap(overview2.debugHitTargetsForTesting().workspaces.first?.terminals.first)
            let remainingClick = center(remainingTarget.thumbnail)
            XCTAssertTrue(overview2.bounds.contains(remainingClick))
            h.window.sendEvent(mouse(.leftMouseDown, at: remainingClick, in: overview2, window: h.window))
            h.window.sendEvent(mouse(.leftMouseUp, at: remainingClick, in: overview2, window: h.window))
            XCTAssertEqual(h.delegate.debugCurrentFocusedControllerIDForTesting(), remainingTarget.id)
            _ = overlay
        }
    }

    func testOverviewSameWorkspaceForwardDropMatchesInsertionPosition() throws {
        try withTemporaryPtermConfig { _ in
            let modals = ModalScript()
            defer { modals.restore() }
            let h = try Harness(presentation: .integrated, state: .plainShell)
            defer { h.tearDown() }

            let overview = try XCTUnwrap(h.allViews.compactMap { $0 as? IntegratedView }.first)
            let ids = h.manager.terminals.map(\.id)
            XCTAssertEqual(ids.count, 3)

            let pasteboard = NSPasteboard(name: NSPasteboard.Name("pterm.test.drag.forward.\(UUID().uuidString)"))
            defer { pasteboard.releaseGlobally() }
            pasteboard.clearContents()
            pasteboard.setString(ids[0].uuidString, forType: .string)

            // Dropping T0 onto the left half of T1 (the insertion slot between T0 and T1) is a no-op.
            let t1Thumb = try XCTUnwrap(overview.debugHitTargetsForTesting().workspaces[0].terminals.first { $0.id == ids[1] })
                .thumbnail
            let betweenT0AndT1 = overview.convert(NSPoint(x: t1Thumb.minX + t1Thumb.width * 0.2, y: t1Thumb.midY), to: nil)
            XCTAssertTrue(overview.performDragOperation(Drop(pasteboard: pasteboard, location: betweenT0AndT1)))
            XCTAssertEqual(h.manager.terminals.map(\.id), [ids[0], ids[1], ids[2]])

            // Dropping T0 onto the left half of T2 (the insertion slot between T1 and T2) places T0 between T1 and T2.
            let t2Thumb = try XCTUnwrap(overview.debugHitTargetsForTesting().workspaces[0].terminals.first { $0.id == ids[2] })
                .thumbnail
            let betweenT1AndT2 = overview.convert(NSPoint(x: t2Thumb.minX + t2Thumb.width * 0.2, y: t2Thumb.midY), to: nil)
            XCTAssertTrue(overview.performDragOperation(Drop(pasteboard: pasteboard, location: betweenT1AndT2)))
            XCTAssertEqual(h.manager.terminals.map(\.id), [ids[1], ids[0], ids[2]])
        }
    }

    func testOverviewIgnoresMouseUpIfClickedTerminalExitedBeforeReleaseAndForcesOverlayScroller() throws {
        try withTemporaryPtermConfig { _ in
            let modals = ModalScript()
            defer { modals.restore() }
            let h = try Harness(presentation: .integrated, state: .plainShell)
            defer { h.tearDown() }

            h.window.makeKeyAndOrderFront(nil)
            let overview = try XCTUnwrap(h.allViews.compactMap { $0 as? IntegratedView }.first)
            let overlay = try XCTUnwrap(h.allViews.compactMap { $0 as? ScrollbarOverlayView }.first)
            XCTAssertEqual(overlay.scrollerStyle, .overlay)
            XCTAssertTrue(overlay.verticalScroller is OverviewScroller)

            let doomedController = h.manager.terminals[1]
            let doomedTarget = try XCTUnwrap(
                overview.debugHitTargetsForTesting().workspaces.flatMap(\.terminals).first { $0.id == doomedController.id }
            )
            let clickPoint = center(doomedTarget.thumbnail)

            // Press mouseDown on the terminal, then remove it (simulating process exit) before mouseUp.
            h.window.sendEvent(mouse(.leftMouseDown, at: clickPoint, in: overview, window: h.window))
            h.manager.removeTerminal(doomedController)
            h.window.sendEvent(mouse(.leftMouseUp, at: clickPoint, in: overview, window: h.window))

            XCTAssertTrue(
                h.delegate.debugIsIntegratedForTesting(),
                "Releasing the mouse after the pressed terminal exited must stay in Overview rather than focusing a dead controller"
            )
            XCTAssertNil(h.delegate.debugCurrentFocusedControllerIDForTesting())
        }
    }

    // MARK: - Overview Minimum Card Width and Title/CPU Truncation Regressions

    func testOverviewTruncateTextAndTypographyMetricsHandleASCIIWideCJKNFDAndZoomedFonts() {
        let cellAdvance: Float = 14.0 // e.g. 7pt * 2x scale

        // Exact fit: no ellipsis added.
        XCTAssertEqual(
            IntegratedView.truncateOverviewText(
                "panopticon-inspector",
                availableWidth: 20 * cellAdvance,
                singleCellAdvance: cellAdvance
            ),
            "panopticon-inspector"
        )

        // Overflow by 2 chars in 21-column budget: 20 ASCII chars + "…" (1 col) = 21 cols.
        XCTAssertEqual(
            IntegratedView.truncateOverviewText(
                "panopticon-inspector-ai",
                availableWidth: 21 * cellAdvance,
                singleCellAdvance: cellAdvance
            ),
            "panopticon-inspector…"
        )

        // Full-width Japanese CJK characters (2 columns each): 17-column budget holds 8 CJK chars ("かつて自由にソフ" = 16 cols) + "…" (1 col) = 17 cols.
        let longJapanese = "かつて自由にソフトウェアを開発していた頃の記録"
        let truncatedJapanese = IntegratedView.truncateOverviewText(
            longJapanese,
            availableWidth: 17 * cellAdvance,
            singleCellAdvance: cellAdvance
        )
        XCTAssertEqual(truncatedJapanese, "かつて自由にソフ…")
        let truncatedJapaneseCols = truncatedJapanese.reduce(0) { $0 + IntegratedView.characterDisplayColumns($1) }
        XCTAssertLessThanOrEqual(truncatedJapaneseCols, 17)

        // Odd column budget where next CJK char (width 2) would exceed budget: never overflows maxColumns.
        let tightJapanese = IntegratedView.truncateOverviewText(
            "かつて",
            availableWidth: 4 * cellAdvance,
            singleCellAdvance: cellAdvance
        )
        XCTAssertEqual(tightJapanese, "か…")
        XCTAssertLessThanOrEqual(
            tightJapanese.reduce(0) { $0 + IntegratedView.characterDisplayColumns($1) },
            4
        )

        // macOS APFS NFD decomposed dakuten/handakuten normalizes to NFC precomposed characters.
        let nfdFolderName = "フ\u{309A}ロタ\u{3099}クト開発テ\u{3099}ハ\u{3099}ック\u{3099}"
        let fittedNFD = IntegratedView.truncateOverviewText(
            nfdFolderName,
            availableWidth: 22 * cellAdvance,
            singleCellAdvance: cellAdvance
        )
        XCTAssertEqual(fittedNFD, "プロダクト開発デバッグ")
        XCTAssertEqual(fittedNFD.unicodeScalars.count, 11)

        // Multi-scalar ZWJ emoji grapheme cluster never splits mid-cluster leaving a dangling ZWJ.
        let zwjTitle = "👨‍👩‍👧‍👦family-project"
        let truncatedZWJ = IntegratedView.truncateOverviewText(
            zwjTitle,
            availableWidth: 6 * cellAdvance,
            singleCellAdvance: cellAdvance
        )
        XCTAssertEqual(truncatedZWJ, "…")
        XCTAssertFalse(truncatedZWJ.unicodeScalars.contains { $0.value == 0x200D })

        // Zoomed terminal font sizes (e.g. 8pt .. 72pt) keep Overview UI chrome glyph heights bounded inside the 24pt title bar.
        for fontSize: CGFloat in [8, 11, 14, 24, 48, 72] {
            let simulatedCellHeight = ceil(fontSize * 1.35)
            let primaryScale = IntegratedView.uiPrimaryGlyphScale(
                forAtlasFontSize: fontSize,
                cellHeight: simulatedCellHeight
            )
            let secondaryScale = IntegratedView.uiSecondaryGlyphScale(
                forAtlasFontSize: fontSize,
                cellHeight: simulatedCellHeight
            )
            XCTAssertLessThanOrEqual(simulatedCellHeight * CGFloat(primaryScale), 18.0 + 0.01)
            XCTAssertLessThanOrEqual(simulatedCellHeight * CGFloat(secondaryScale), 18.0 + 0.01)
            let minWidth = IntegratedView.effectiveThumbnailMinWidth(
                primaryCellWidth: ceil(fontSize * 0.6) * CGFloat(primaryScale),
                secondaryCellWidth: ceil(fontSize * 0.6) * CGFloat(secondaryScale)
            )
            XCTAssertGreaterThanOrEqual(minWidth, 200.0)
            XCTAssertLessThanOrEqual(minWidth, 320.0)
        }
    }

    func testOverviewEnforcesMinimumCardWidthWrapsDenseWorkspacesAndRendersCollisionFreeTitlesAndCPULabelsAcrossScales() throws {
        try withTemporaryPtermConfig { _ in
            try withTemporaryDirectory { tempDir in
                let modals = ModalScript()
                defer { modals.restore() }

                // Create an APFS directory using NFD decomposed Japanese characters to verify end-to-end directory title normalization.
                let nfdDirURL = tempDir.appendingPathComponent("フ\u{309A}ロタ\u{3099}クト自由開発ソフトウェア記録環境", isDirectory: true)
                try FileManager.default.createDirectory(at: nfdDirURL, withIntermediateDirectories: true)

                let renderer = try XCTUnwrap(MetalRenderer(scaleFactor: 2.0))
                let shaderURL = projectRootURL()
                    .appendingPathComponent("Sources/PtermApp/Rendering/Shaders/terminal.metal")
                let shaderSource = try String(contentsOf: shaderURL, encoding: .utf8)
                let library = try renderer.device.makeLibrary(source: shaderSource, options: nil)
                renderer.setupPipelines(library: library)
                renderer.updateFontSize(14.0)

                let manager = TerminalManager(rows: 24, cols: 80, config: .default)
                defer { manager.stopAll(waitForExit: true) }

                let denseTitles: [(title: String?, dir: String, fontSize: Double)] = [
                    ("wk", tempDir.path, 14.0),
                    ("tsreport", tempDir.path, 14.0),
                    ("mehanaweb", tempDir.path, 14.0),
                    ("oc_pod", tempDir.path, 14.0),
                    ("statum-1", tempDir.path, 14.0),
                    ("oc_pod", tempDir.path, 14.0),
                    ("kessankun", tempDir.path, 14.0),
                    ("general-1", tempDir.path, 14.0),
                    ("cashflow", tempDir.path, 14.0),
                    ("tabify-ai", tempDir.path, 14.0),
                    ("general-1", tempDir.path, 14.0),
                    ("general-1", tempDir.path, 36.0), // Zoomed-in terminal must not blow up title bar chrome
                    ("かつて自由にソフトウェアを開発していた頃の記録", tempDir.path, 14.0),
                    (nil, nfdDirURL.path, 14.0) // Directory-derived NFD Japanese title
                ]

                var denseControllers: [TerminalController] = []
                for spec in denseTitles {
                    let controller = try manager.addTerminal(
                        initialDirectory: spec.dir,
                        executablePath: "/bin/sleep",
                        executableArguments: ["60"],
                        customTitle: spec.title,
                        workspaceName: "Workspace",
                        fontName: renderer.glyphAtlas.fontName,
                        fontSize: spec.fontSize
                    )
                    controller.withModel { model in
                        for (col, scalar) in "LIVE_PREVIEW_OK".unicodeScalars.enumerated() where col < model.cols {
                            model.grid.setCell(
                                Cell(codepoint: scalar.value, attributes: .default, width: 1, isWideContinuation: false),
                                at: 0,
                                col: col
                            )
                        }
                    }
                    denseControllers.append(controller)
                }

                // Verify NFD directory name was normalized to NFC on TerminalController.
                XCTAssertEqual(denseControllers.last?.title, "プロダクト自由開発ソフトウェア記録環境")

                let sojitzTitles = [
                    "panopticon-inspector",
                    "chemical-trading-web",
                    "panopticon-inspector-ai"
                ]
                for title in sojitzTitles {
                    _ = try manager.addTerminal(
                        initialDirectory: tempDir.path,
                        executablePath: "/bin/sleep",
                        executableArguments: ["60"],
                        customTitle: title,
                        workspaceName: "sojitz",
                        fontName: renderer.glyphAtlas.fontName,
                        fontSize: 14.0
                    )
                }

                let longHeaderWorkspace = "非常に長いワークスペース名_LongWorkspaceHeader_OverflowVerification_ExtraLongProjectNamespace_BeforeAddButton_test2"
                let test2Titles = ["pterm-ai", "switch-ai", "~"]
                var mcpWaitingID: UUID?
                for (idx, title) in test2Titles.enumerated() {
                    let controller = try manager.addTerminal(
                        initialDirectory: tempDir.path,
                        executablePath: "/bin/sleep",
                        executableArguments: ["60"],
                        customTitle: title,
                        workspaceName: longHeaderWorkspace,
                        fontName: renderer.glyphAtlas.fontName,
                        fontSize: 14.0
                    )
                    if idx == 0 {
                        mcpWaitingID = controller.id
                    }
                }

                final class AdjustableScaleWindow: NSWindow {
                    var simulatedScale: CGFloat = 2.0
                    override var backingScaleFactor: CGFloat { simulatedScale }
                }

                let frame = NSRect(x: 0, y: 0, width: 1699, height: 1120)
                let hostWindow = AdjustableScaleWindow(
                    contentRect: frame,
                    styleMask: [.titled, .resizable],
                    backing: .buffered,
                    defer: false
                )
                let hostView = NSView(frame: frame)
                hostWindow.contentView = hostView

                let overview = IntegratedView(frame: frame, renderer: renderer, manager: manager)
                overview.explicitWorkspaceNames = ["Workspace", "sojitz", longHeaderWorkspace]
                if let mcpWaitingID {
                    overview.setAIRoomWaitingTerminalIDs([mcpWaitingID])
                }
                overview.cpuUsageProvider = { pid in
                    // Include 3-digit 100.0% as well as 0.0% to test worst-case CPU label width.
                    pid % 2 == 0 ? 100.0 : 0.0
                }
                hostView.addSubview(overview)

                for scale: CGFloat in [2.0, 1.0, 2.0] {
                    hostWindow.simulatedScale = scale
                    overview.viewDidChangeBackingProperties()
                    let minCardWidth = overview.effectiveThumbnailMinWidth()
                    XCTAssertGreaterThanOrEqual(minCardWidth, 200.0)

                    let targets = overview.debugHitTargetsForTesting()
                    XCTAssertEqual(targets.workspaces.count, 3)

                    // 1. Dense 14-terminal workspace must wrap to >= 2 rows and never shrink any card below minCardWidth.
                    let denseWS = try XCTUnwrap(targets.workspaces.first { $0.name == "Workspace" })
                    XCTAssertEqual(denseWS.terminals.count, 14)
                    let distinctRowYs = Set(denseWS.terminals.map { Int(round($0.title.minY)) })
                    XCTAssertGreaterThanOrEqual(
                        distinctRowYs.count,
                        2,
                        "14 terminals in 1699pt window must wrap into multiple readable rows instead of cramming into 1 tiny row"
                    )

                    let allTerminals = targets.workspaces.flatMap(\.terminals)
                    XCTAssertEqual(allTerminals.count, 20)

                    struct PixelCheck {
                        let rect: NSRect
                        let expectBrightPixels: Bool
                        let message: String
                    }
                    var pixelChecks: [PixelCheck] = []

                    for terminal in allTerminals {
                        XCTAssertGreaterThanOrEqual(
                            terminal.thumbnail.width,
                            minCardWidth - 0.01,
                            "Every terminal card must satisfy minimum readable width at scale \(scale)"
                        )
                        let plan = try XCTUnwrap(overview.debugTitleBarRenderPlan(for: terminal.id))
                        XCTAssertFalse(plan.displayTitle.isEmpty)
                        let cpuRect = try XCTUnwrap(plan.cpuRect)
                        let gapRect = try XCTUnwrap(plan.separatorGapRect)

                        // Geometric non-overlap invariants:
                        XCTAssertGreaterThanOrEqual(plan.titleRect.minX, terminal.close.maxX + 3.5)
                        XCTAssertLessThanOrEqual(plan.titleRect.maxX, cpuRect.minX - 7.5)
                        XCTAssertGreaterThanOrEqual(gapRect.width, 7.5)
                        XCTAssertLessThanOrEqual(cpuRect.maxX, terminal.title.maxX - 7.5)

                        pixelChecks.append(PixelCheck(
                            rect: NSRect(
                                x: plan.titleRect.minX,
                                y: terminal.title.minY + 3,
                                width: max(2, plan.titleRect.width),
                                height: terminal.title.height - 6
                            ),
                            expectBrightPixels: true,
                            message: "Title '\(plan.displayTitle)' must produce visible glyph pixels at scale \(scale)"
                        ))
                        pixelChecks.append(PixelCheck(
                            rect: NSRect(
                                x: cpuRect.minX,
                                y: terminal.title.minY + 3,
                                width: max(2, cpuRect.width),
                                height: terminal.title.height - 6
                            ),
                            expectBrightPixels: true,
                            message: "CPU badge '\(plan.cpuText ?? "")' must produce visible glyph pixels at scale \(scale)"
                        ))

                        let safeGapStart = plan.titleRect.maxX + 2.0
                        let safeGapEnd = cpuRect.minX - 2.0
                        XCTAssertGreaterThan(safeGapEnd - safeGapStart, 2.5)
                        pixelChecks.append(PixelCheck(
                            rect: NSRect(
                                x: safeGapStart,
                                y: terminal.title.minY + 3,
                                width: safeGapEnd - safeGapStart,
                                height: terminal.title.height - 6
                            ),
                            expectBrightPixels: false,
                            message: "Zero glyph pixels may bleed into the title-to-CPU separator gap for '\(plan.displayTitle)' at scale \(scale)"
                        ))
                    }

                    // 2. Verify inter-card horizontal padding corridors have ZERO leaked glyph pixels (no title overflow across cards).
                    for workspace in targets.workspaces {
                        let byRow = Dictionary(grouping: workspace.terminals) { Int(round($0.title.minY)) }
                        for (_, rowCards) in byRow {
                            let sorted = rowCards.sorted { $0.title.minX < $1.title.minX }
                            for pairIndex in 0..<(sorted.count - 1) {
                                let leftCard = sorted[pairIndex]
                                let rightCard = sorted[pairIndex + 1]
                                let corridorMinX = leftCard.title.maxX + 2.5
                                let corridorMaxX = rightCard.title.minX - 2.5
                                XCTAssertGreaterThan(corridorMaxX - corridorMinX, 4.0)
                                pixelChecks.append(PixelCheck(
                                    rect: NSRect(
                                        x: corridorMinX,
                                        y: leftCard.title.minY + 2,
                                        width: corridorMaxX - corridorMinX,
                                        height: leftCard.title.height - 4
                                    ),
                                    expectBrightPixels: false,
                                    message: "Zero glyph pixels may overflow outside card border into inter-card gap in workspace '\(workspace.name)' at scale \(scale)"
                                ))
                            }
                        }
                    }

                    // 3. Verify long workspace header truncates cleanly before the '+' add button.
                    let longHeaderDisplay = try XCTUnwrap(overview.debugWorkspaceHeaderDisplayText(for: longHeaderWorkspace))
                    XCTAssertTrue(longHeaderDisplay.hasSuffix("…"))
                    let longWS = try XCTUnwrap(targets.workspaces.first { $0.name == longHeaderWorkspace })
                    pixelChecks.append(PixelCheck(
                        rect: NSRect(
                            x: longWS.add.minX - 5.5,
                            y: longWS.header.minY + 3,
                            width: 3.5,
                            height: longWS.header.height - 6
                        ),
                        expectBrightPixels: false,
                        message: "Long workspace header must truncate before reaching the '+' button at scale \(scale)"
                    ))

                    // Render once at this scale and assert every pixel check against the GPU output.
                    let statsList = try XCTUnwrap(overview.debugRenderedOverviewPixelStats(in: pixelChecks.map(\.rect)))
                    XCTAssertEqual(statsList.count, pixelChecks.count)
                    for (check, stats) in zip(pixelChecks, statsList) {
                        if check.expectBrightPixels {
                            XCTAssertGreaterThan(stats.brightPixelCount, 0, check.message)
                        } else {
                            XCTAssertEqual(stats.brightPixelCount, 0, check.message)
                        }
                    }
                }

                // 4. Multi-row wrapped drag-and-drop: verify there is no dead zone in the vertical padding gap
                //    between row 0 and row 1, and dragging on the right edge of row 0's last card shows the
                //    drop indicator on row 0's right edge rather than jumping to row 1's left edge.
                let wrappedTargets = overview.debugHitTargetsForTesting()
                let wrappedDense = try XCTUnwrap(wrappedTargets.workspaces.first { $0.name == "Workspace" })
                let row0Y = wrappedDense.terminals[0].title.minY
                let row0Cards = wrappedDense.terminals.filter { abs($0.title.minY - row0Y) <= 1.0 }
                XCTAssertGreaterThanOrEqual(row0Cards.count, 2)
                XCTAssertLessThan(row0Cards.count, wrappedDense.terminals.count)
                let row1FirstCard = wrappedDense.terminals[row0Cards.count]
                let row0FirstFull = row0Cards[0].title.union(row0Cards[0].thumbnail)
                let row1FirstFull = row1FirstCard.title.union(row1FirstCard.thumbnail)

                // Point just below row 0's bottom border (inside the upper half of the inter-row padding gap):
                // must target row 0's first slot (index 0), NOT fall through to index 14 at the end of row 2.
                let upperInterRowGapPoint = NSPoint(
                    x: row0FirstFull.minX + 8,
                    y: row0FirstFull.maxY + (row1FirstFull.minY - row0FirstFull.maxY) * 0.25
                )
                let upperGapDrop = try XCTUnwrap(overview.debugComputeTerminalDropPositionForTesting(at: upperInterRowGapPoint))
                XCTAssertEqual(upperGapDrop.workspace, "Workspace")
                XCTAssertEqual(upperGapDrop.index, 0)

                // Point on the right half of row 0's rightmost card: must target index == row0Cards.count AND
                // position the visual blue indicator on row 0's right edge (same Y as row 0).
                let row0LastCard = try XCTUnwrap(row0Cards.last)
                let row0LastFull = row0LastCard.title.union(row0LastCard.thumbnail)
                let row0RightEdgePoint = NSPoint(x: row0LastFull.maxX - 4, y: row0LastFull.midY)
                let row0EndDrop = try XCTUnwrap(overview.debugComputeTerminalDropPositionForTesting(at: row0RightEdgePoint))
                let row0EndIndicator = try XCTUnwrap(overview.debugComputeTerminalDropIndicatorForTesting(at: row0RightEdgePoint))
                XCTAssertEqual(row0EndDrop.index, row0Cards.count)
                XCTAssertEqual(row0EndIndicator.minY, row0LastFull.minY, accuracy: 0.5)
                XCTAssertGreaterThan(row0EndIndicator.minX, row0LastFull.midX)

                // 5. Extreme renderer zoom (64pt) before Overview layout/render must normalize Overview's UI atlas
                //    into the native 11..14pt window so UI text never suffers unmipmapped downsampling aliasing.
                renderer.updateFontSize(64.0)
                let postZoomStats = try XCTUnwrap(overview.debugRenderedOverviewPixelStats(in: row0Cards[0].title.insetBy(dx: 2, dy: 3)))
                XCTAssertGreaterThan(postZoomStats.brightPixelCount, 0)
                XCTAssertLessThanOrEqual(renderer.glyphAtlas.fontSize, 14.0)
                XCTAssertGreaterThanOrEqual(renderer.glyphAtlas.fontSize, 11.0)

                // 6. Resize the view wider so thumbnail cards grow, and verify cached offscreen thumbnail textures
                //    regenerate to match the new dimensions and keep rendering terminal body glyphs cleanly.
                overview.setFrameSize(NSSize(width: 2240, height: 1120))
                let resizedBodyRect = try XCTUnwrap(overview.debugHitTargetsForTesting().workspaces.first?.terminals.first?.thumbnail)
                let bodyStats = try XCTUnwrap(overview.debugRenderedOverviewPixelStats(in: resizedBodyRect.insetBy(dx: 6, dy: 6)))
                XCTAssertGreaterThan(bodyStats.brightPixelCount, 0)

                if let snapshotPath = ProcessInfo.processInfo.environment["PTERM_DEBUG_OVERVIEW_SNAPSHOT_PATH"],
                   !snapshotPath.isEmpty {
                    overview.setFrameSize(frame.size)
                    XCTAssertTrue(overview.debugWriteRenderedOverviewPNGForTesting(to: URL(fileURLWithPath: snapshotPath)))
                }
            }
        }
    }
}
