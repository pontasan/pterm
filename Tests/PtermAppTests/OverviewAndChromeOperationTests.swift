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
        let overview = try XCTUnwrap(h.allViews.compactMap { $0 as? IntegratedView }.first, label)
        let ids = h.manager.terminals.map(\.id)
        let controllers = h.manager.terminals
        func targets() -> IntegratedView.DebugHitTargets { overview.debugHitTargetsForTesting() }
        func terminal(_ index: Int) throws -> IntegratedView.DebugHitTargets.Terminal {
            try XCTUnwrap(targets().workspaces.flatMap(\.terminals).first { $0.id == ids[index] }, label)
        }
        func click(_ point: NSPoint, modifiers: NSEvent.ModifierFlags = [], clicks: Int = 1) {
            overview.mouseDown(with: mouse(.leftMouseDown, at: point, in: overview, window: h.window, modifiers: modifiers, clicks: clicks))
            overview.mouseUp(with: mouse(.leftMouseUp, at: point, in: overview, window: h.window, modifiers: modifiers, clicks: clicks))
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
}
