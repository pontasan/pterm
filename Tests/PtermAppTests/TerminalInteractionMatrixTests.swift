import XCTest
import AppKit
@testable import PtermApp

/// Every pointer, key and context-menu operation on a terminal, sent through the event
/// methods AppKit calls, in each presentation that shows a terminal and in each state the
/// terminal can be in. Companion of `OperationMatrixTests`, which covers the menu bar.
final class TerminalInteractionMatrixTests: XCTestCase {
    typealias Harness = OperationMatrixTests.Harness
    typealias TerminalState = OperationMatrixTests.TerminalState

    enum Operation: CaseIterable {
        case click, drag, doubleClick, tripleClick, shiftClick, optionDrag
        case rightButton, middleButton, wheel, hover
        case typeText, typeComposedText, returnKey, arrowKeys, escapeKey, controlKey, deleteKey, tabKey
        case contextMenuCopy, contextMenuPaste, contextMenuToggleView, contextMenuAskAI, contextMenuSummarize
        case dropFiles
    }

    private struct Pointer {
        let view: TerminalView
        let window: NSWindow
        let renderer: MetalRenderer

        func point(_ row: Int, _ col: Int) -> NSPoint {
            let cellWidth = renderer.glyphAtlas.cellWidth
            let cellHeight = renderer.glyphAtlas.cellHeight
            let padding = renderer.gridPadding
            return NSPoint(x: padding + CGFloat(col) * cellWidth + cellWidth / 2,
                           y: view.bounds.height - padding - CGFloat(row) * cellHeight - cellHeight / 2)
        }

        func event(_ type: NSEvent.EventType, _ row: Int, _ col: Int,
                   modifiers: NSEvent.ModifierFlags = [], clicks: Int = 1) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: view.convert(point(row, col), to: nil),
                               modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
                               windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                               clickCount: clicks, pressure: 1)!
        }

        func wheel(_ deltaY: Int32, at row: Int, _ col: Int) -> NSEvent {
            let event = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1,
                                wheel1: deltaY, wheel2: 0, wheel3: 0)!
            // A synthesized event takes on the keys held on the real keyboard.
            event.flags = []
            event.location = window.convertPoint(toScreen: view.convert(point(row, col), to: nil))
            return NSEvent(cgEvent: event)!
        }

        func key(_ characters: String, keyCode: UInt16, modifiers: NSEvent.ModifierFlags = [],
                 unmodified: String? = nil) -> NSEvent {
            NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                             timestamp: ProcessInfo.processInfo.systemUptime,
                             windowNumber: window.windowNumber, context: nil, characters: characters,
                             charactersIgnoringModifiers: unmodified ?? characters,
                             isARepeat: false, keyCode: keyCode)!
        }
    }

    private final class FileDrop: NSObject, NSDraggingInfo {
        let pasteboard: NSPasteboard
        init(pasteboard: NSPasteboard) { self.pasteboard = pasteboard }
        var draggingDestinationWindow: NSWindow? { nil }
        var draggingSourceOperationMask: NSDragOperation { .copy }
        var draggingLocation: NSPoint { .zero }
        var draggedImageLocation: NSPoint { .zero }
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

    func testEveryTerminalInteractionInEveryPresentationAndTerminalState() throws {
        for presentation in [OperationMatrixTests.Presentation.focused, .split] {
            for state in TerminalState.allCases {
                for operation in Operation.allCases {
                    try withTemporaryPtermConfig { _ in
                        let modals = ModalScript()
                        defer { modals.restore() }
                        let harness = try Harness(presentation: presentation, state: state)
                        defer { harness.tearDown() }
                        let label = "\(operation) / \(presentation) / \(state)"
                        try XCTContext.runActivity(named: label) { _ in
                            try verify(operation, harness, state, modals, label)
                        }
                    }
                }
            }
        }
    }

    /// The text on a row of the screen as the user sees it now.
    private func visibleLine(_ row: Int, of controller: TerminalController) -> String {
        let (scrollbackRows, offset) = controller.withViewport { _, scrollback, offset in (scrollback.rowCount, offset) }
        let lines = controller.allText().components(separatedBy: "\n")
        return lines[scrollbackRows - offset + row]
    }

    private func verify(_ operation: Operation, _ h: Harness, _ state: TerminalState, _ modals: ModalScript, _ label: String) throws {
        let view = try XCTUnwrap(h.activeView, label)
        let controller = try XCTUnwrap(h.activeController, label)
        let pointer = Pointer(view: view, window: h.window, renderer: h.renderer)
        let tracksMouse = state == .mouseTrackingApplication
        let terminalsBefore = h.manager.terminals.map(\.id)
        func sent() -> String { String(decoding: h.input(sentTo: controller), as: UTF8.self) }
        func assertOnlyActiveTerminalReceived() {
            XCTAssertEqual(h.allSentInput, h.input(sentTo: controller), label)
            XCTAssertEqual(h.manager.terminals.map(\.id), terminalsBefore, label)
        }
        // A row holding text in every state, and a word on it.
        let row = (0..<controller.withModel { $0.rows }).first { visibleLine($0, of: controller).count >= 9 } ?? 0
        let line = visibleLine(row, of: controller)
        XCTAssertGreaterThanOrEqual(line.count, 9, label)

        switch operation {
        case .click:
            view.selectAll()
            view.mouseDown(with: pointer.event(.leftMouseDown, row, 3))
            view.mouseUp(with: pointer.event(.leftMouseUp, row, 3))
            XCTAssertNil(view.selectedText(), "A click drops the selection: \(label)")
            XCTAssertEqual(sent(), tracksMouse ? "\u{1B}[<0;4;\(row + 1)M\u{1B}[<0;4;\(row + 1)m" : "", label)
            assertOnlyActiveTerminalReceived()

        case .drag:
            // What is dragged replaces an earlier Select All instead of copying everything.
            view.selectAll()
            view.mouseDown(with: pointer.event(.leftMouseDown, row, 0))
            view.mouseDragged(with: pointer.event(.leftMouseDragged, row, 4))
            view.mouseUp(with: pointer.event(.leftMouseUp, row, 4))
            if tracksMouse {
                XCTAssertEqual(sent(), "\u{1B}[<0;1;\(row + 1)M\u{1B}[<32;5;\(row + 1)M\u{1B}[<0;5;\(row + 1)m", label)
            } else {
                XCTAssertEqual(view.selectedText(), String(line.prefix(5)), label)
                XCTAssertEqual(sent(), "", label)
            }
            assertOnlyActiveTerminalReceived()

        case .doubleClick:
            view.mouseDown(with: pointer.event(.leftMouseDown, row, 1))
            view.mouseUp(with: pointer.event(.leftMouseUp, row, 1))
            view.mouseDown(with: pointer.event(.leftMouseDown, row, 1, clicks: 2))
            view.mouseUp(with: pointer.event(.leftMouseUp, row, 1, clicks: 2))
            if tracksMouse {
                let press = "\u{1B}[<0;2;\(row + 1)M\u{1B}[<0;2;\(row + 1)m"
                XCTAssertEqual(sent(), press + press, label)
            } else {
                let word = String(line.prefix { $0 != " " })
                XCTAssertEqual(view.selectedText(), word, label)
                XCTAssertEqual(sent(), "", label)
            }
            assertOnlyActiveTerminalReceived()

        case .tripleClick:
            for clicks in 1...3 {
                view.mouseDown(with: pointer.event(.leftMouseDown, row, 1, clicks: clicks))
                view.mouseUp(with: pointer.event(.leftMouseUp, row, 1, clicks: clicks))
            }
            if tracksMouse {
                let press = "\u{1B}[<0;2;\(row + 1)M\u{1B}[<0;2;\(row + 1)m"
                XCTAssertEqual(sent(), press + press + press, label)
            } else {
                XCTAssertEqual(view.selectedText()?.trimmingCharacters(in: .whitespacesAndNewlines), line, label)
                XCTAssertEqual(sent(), "", label)
            }
            assertOnlyActiveTerminalReceived()

        case .shiftClick:
            view.mouseDown(with: pointer.event(.leftMouseDown, row, 0))
            view.mouseUp(with: pointer.event(.leftMouseUp, row, 0))
            view.mouseDown(with: pointer.event(.leftMouseDown, row, 4, modifiers: [.shift]))
            view.mouseUp(with: pointer.event(.leftMouseUp, row, 4, modifiers: [.shift]))
            // Shift+click selects from the last click to here, also over an application
            // that tracks the mouse: the application sees only the first click.
            XCTAssertEqual(view.selectedText(), String(line.prefix(5)), label)
            XCTAssertEqual(sent(), tracksMouse ? "\u{1B}[<0;1;\(row + 1)M\u{1B}[<0;1;\(row + 1)m" : "", label)
            assertOnlyActiveTerminalReceived()

        case .optionDrag:
            // Option takes the pointer away from the application and selects in pterm.
            view.mouseDown(with: pointer.event(.leftMouseDown, row, 0, modifiers: [.option]))
            view.mouseDragged(with: pointer.event(.leftMouseDragged, row, 4, modifiers: [.option]))
            view.mouseUp(with: pointer.event(.leftMouseUp, row, 4, modifiers: [.option]))
            XCTAssertEqual(view.selectedText(), String(line.prefix(5)), label)
            XCTAssertEqual(sent(), "", label)
            assertOnlyActiveTerminalReceived()

        case .rightButton:
            // Without mouse tracking the press opens the context menu; what its items do is
            // covered by the contextMenu operations.
            guard tracksMouse else {
                view.rightMouseDown(with: pointer.event(.rightMouseDown, row, 2))
                view.rightMouseUp(with: pointer.event(.rightMouseUp, row, 2))
                XCTAssertEqual(modals.presentedMenus.count, 1, label)
                XCTAssertEqual(modals.presentedMenus.first?.items.filter { !$0.isSeparatorItem }.map(\.title).prefix(2),
                               ["Copy", "Paste"], label)
                XCTAssertEqual(sent(), "", label)
                assertOnlyActiveTerminalReceived()
                return
            }
            view.rightMouseDown(with: pointer.event(.rightMouseDown, row, 2))
            view.rightMouseDragged(with: pointer.event(.rightMouseDragged, row, 3))
            view.rightMouseUp(with: pointer.event(.rightMouseUp, row, 3))
            XCTAssertEqual(sent(), "\u{1B}[<2;3;\(row + 1)M\u{1B}[<34;4;\(row + 1)M\u{1B}[<2;4;\(row + 1)m", label)
            assertOnlyActiveTerminalReceived()

        case .middleButton:
            view.otherMouseDown(with: pointer.event(.otherMouseDown, row, 2))
            view.otherMouseDragged(with: pointer.event(.otherMouseDragged, row, 3))
            view.otherMouseUp(with: pointer.event(.otherMouseUp, row, 3))
            XCTAssertEqual(sent(), tracksMouse
                ? "\u{1B}[<1;3;\(row + 1)M\u{1B}[<33;4;\(row + 1)M\u{1B}[<1;4;\(row + 1)m" : "", label)
            XCTAssertNil(view.selectedText(), label)
            assertOnlyActiveTerminalReceived()

        case .wheel:
            let offsetBefore = controller.scrollOffset
            let scrollbackRows = controller.withViewport { _, scrollback, _ in scrollback.rowCount }
            view.scrollWheel(with: pointer.wheel(3, at: row, 2))
            if tracksMouse {
                XCTAssertTrue(sent().hasPrefix("\u{1B}[<64;3;\(row + 1)M"), "\(label): \(sent().debugDescription)")
                XCTAssertEqual(controller.scrollOffset, offsetBefore, label)
            } else {
                XCTAssertEqual(sent(), "", label)
                if scrollbackRows > offsetBefore {
                    XCTAssertGreaterThan(controller.scrollOffset, offsetBefore, label)
                } else {
                    XCTAssertEqual(controller.scrollOffset, offsetBefore, label)
                }
                view.scrollWheel(with: pointer.wheel(-100, at: row, 2))
                XCTAssertEqual(controller.scrollOffset, 0, label)
            }
            assertOnlyActiveTerminalReceived()

        case .hover:
            view.mouseMoved(with: pointer.event(.mouseMoved, row, 2))
            view.mouseMoved(with: pointer.event(.mouseMoved, row, 6))
            view.mouseExited(with: pointer.event(.mouseMoved, row, 6))
            // Button-event tracking does not report motion without a button held.
            XCTAssertEqual(sent(), "", label)
            XCTAssertNil(view.selectedText(), label)
            assertOnlyActiveTerminalReceived()

        case .typeText:
            view.keyDown(with: pointer.key("a", keyCode: 0))
            view.keyDown(with: pointer.key("B", keyCode: 11, modifiers: [.shift], unmodified: "b"))
            XCTAssertEqual(sent(), "aB", label)
            if state == .scrolledBack {
                XCTAssertEqual(controller.scrollOffset, 0, "Typing returns to the prompt: \(label)")
            }
            assertOnlyActiveTerminalReceived()

        case .typeComposedText:
            let none = NSRange(location: NSNotFound, length: 0)
            view.setMarkedText("\u{306B}\u{307B}\u{3093}", selectedRange: NSRange(location: 3, length: 0), replacementRange: none)
            XCTAssertTrue(view.hasMarkedText(), label)
            XCTAssertEqual(sent(), "", "Composition stays in pterm until committed: \(label)")
            view.insertText("\u{65E5}\u{672C}", replacementRange: none)
            XCTAssertFalse(view.hasMarkedText(), label)
            XCTAssertEqual(sent(), "\u{65E5}\u{672C}", label)
            assertOnlyActiveTerminalReceived()

        case .returnKey:
            view.keyDown(with: pointer.key("\r", keyCode: 36))
            XCTAssertEqual(sent(), "\r", label)
            assertOnlyActiveTerminalReceived()

        case .arrowKeys:
            let arrows: [(UInt16, Int, String)] = [(126, NSUpArrowFunctionKey, "A"), (125, NSDownArrowFunctionKey, "B"),
                                                   (124, NSRightArrowFunctionKey, "C"), (123, NSLeftArrowFunctionKey, "D")]
            for (keyCode, function, _) in arrows {
                view.keyDown(with: pointer.key(String(UnicodeScalar(function)!), keyCode: keyCode, modifiers: [.function, .numericPad]))
            }
            XCTAssertEqual(sent(), arrows.map { "\u{1B}[\($0.2)" }.joined(), label)
            assertOnlyActiveTerminalReceived()

        case .escapeKey:
            view.keyDown(with: pointer.key("\u{1B}", keyCode: 53))
            XCTAssertEqual(sent(), "\u{1B}", label)
            assertOnlyActiveTerminalReceived()

        case .controlKey:
            view.keyDown(with: pointer.key("\u{04}", keyCode: 2, modifiers: [.control], unmodified: "d"))
            view.keyDown(with: pointer.key("\u{03}", keyCode: 8, modifiers: [.control], unmodified: "c"))
            XCTAssertEqual(sent(), "\u{04}\u{03}", label)
            assertOnlyActiveTerminalReceived()

        case .deleteKey:
            view.keyDown(with: pointer.key("\u{7F}", keyCode: 51))
            XCTAssertEqual(sent(), "\u{7F}", label)
            assertOnlyActiveTerminalReceived()

        case .tabKey:
            view.keyDown(with: pointer.key("\t", keyCode: 48))
            XCTAssertEqual(sent(), "\t", label)
            assertOnlyActiveTerminalReceived()

        case .contextMenuCopy:
            let disabled = try XCTUnwrap(view.buildContextMenu().items.first { $0.title == "Copy" }, label)
            XCTAssertFalse(disabled.isEnabled, "Nothing is selected: \(label)")
            view.selectAll()
            let item = try XCTUnwrap(view.buildContextMenu().items.first { $0.title == "Copy" }, label)
            XCTAssertTrue(item.isEnabled, label)
            h.pasteboard.clearContents()
            NSApp.delegate = h.delegate
            XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: item.target, from: item), label)
            XCTAssertEqual(h.pasteboard.string(forType: .string), controller.allText(), label)
            XCTAssertEqual(sent(), "", label)
            assertOnlyActiveTerminalReceived()

        case .contextMenuPaste:
            let item = try XCTUnwrap(view.buildContextMenu().items.first { $0.title == "Paste" }, label)
            XCTAssertTrue(item.isEnabled, label)
            h.pasteboard.clearContents()
            h.pasteboard.setString("from menu", forType: .string)
            NSApp.delegate = h.delegate
            XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: item.target, from: item), label)
            XCTAssertTrue(sent().contains("from menu"), "\(label): \(sent().debugDescription)")
            assertOnlyActiveTerminalReceived()

        case .contextMenuToggleView:
            let label2 = try XCTUnwrap(view.cmdClickMenuLabel, label)
            let item = try XCTUnwrap(view.buildContextMenu().items.first { $0.title == label2 }, label)
            XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: item.target, from: item), label)
            if h.presentation == .split {
                // In a split the item maximizes the terminal under the pointer.
                XCTAssertEqual(h.delegate.debugCurrentFocusedControllerIDForTesting(), controller.id, label)
            } else {
                XCTAssertNotEqual(h.delegate.debugCurrentFocusedControllerIDForTesting(), nil, label)
            }
            XCTAssertEqual(h.allSentInput, Data(), label)

        case .contextMenuAskAI, .contextMenuSummarize:
            let title = operation == .contextMenuAskAI ? "Ask AI" : "Summarize Selection with AI"
            if operation == .contextMenuSummarize {
                let disabled = try XCTUnwrap(view.buildContextMenu().items.first { $0.title == title }, label)
                XCTAssertFalse(disabled.isEnabled, "Nothing is selected: \(label)")
                view.selectAll()
            }
            let item = try XCTUnwrap(view.buildContextMenu().items.first { $0.title == title }, label)
            XCTAssertTrue(item.isEnabled, label)
            let before = Set(NSApp.windows.map(ObjectIdentifier.init))
            XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: item.target, from: item), label)
            let opened = NSApp.windows.filter { !before.contains(ObjectIdentifier($0)) && $0.title == "AI Assistant" }
            XCTAssertEqual(opened.count, 1, label)
            XCTAssertTrue(opened.allSatisfy(\.isVisible), label)
            if operation == .contextMenuSummarize {
                // The selected text, which is all of it, is what the model is asked about.
                XCTAssertEqual(modals.aiPrompts.count, 1, label)
                for text in OperationMatrixTests.screenText {
                    XCTAssertTrue(modals.aiPrompts.first?.contains(text) == true, label)
                }
            } else {
                XCTAssertEqual(modals.aiPrompts, [], "Opening the window asks nothing yet: \(label)")
            }
            opened.forEach { $0.close() }
            XCTAssertEqual(sent(), "", "Asking the AI types nothing into the terminal: \(label)")
            assertOnlyActiveTerminalReceived()

        case .dropFiles:
            let pasteboard = NSPasteboard(name: NSPasteboard.Name("pterm.test.drop.\(UUID().uuidString)"))
            defer { pasteboard.releaseGlobally() }
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("pterm drop \(UUID().uuidString).txt")
            try Data("x".utf8).write(to: file)
            defer { try? FileManager.default.removeItem(at: file) }
            pasteboard.clearContents()
            XCTAssertTrue(pasteboard.writeObjects([file as NSURL]), label)
            let drop = FileDrop(pasteboard: pasteboard)
            XCTAssertEqual(view.draggingEntered(drop), .copy, label)
            XCTAssertTrue(view.performDragOperation(drop), label)
            // The file is copied into the profile under a unique name, and that copy's path
            // is typed, quoted so that the shell takes it as one argument.
            let copies = try FileManager.default.contentsOfDirectory(at: PtermDirectories.files, includingPropertiesForKeys: nil)
            XCTAssertEqual(copies.count, 1, label)
            let copy = try XCTUnwrap(copies.first, label)
            XCTAssertEqual(try Data(contentsOf: copy), Data("x".utf8), label)
            XCTAssertNotEqual(copy.lastPathComponent, file.lastPathComponent, label)
            XCTAssertTrue(sent().contains("'\(copy.resolvingSymlinksInPath().path)'")
                          || sent().contains("'\(copy.path)'"), "\(label): \(sent().debugDescription)")
            assertOnlyActiveTerminalReceived()

            let text = NSPasteboard(name: NSPasteboard.Name("pterm.test.drop.\(UUID().uuidString)"))
            defer { text.releaseGlobally() }
            text.clearContents()
            text.setString("not a file", forType: .string)
            XCTAssertEqual(view.draggingEntered(FileDrop(pasteboard: text)), [], label)
        }
    }
}
