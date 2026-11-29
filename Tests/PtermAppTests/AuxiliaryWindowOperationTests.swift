import XCTest
import AppKit
@testable import PtermApp

/// The operations that lead outside the terminal: the windows opened from the menu bar,
/// the dialogs behind them, files, links and the application's own life cycle. Each runs
/// against a fresh profile; dialogs are answered and system requests recorded by
/// `ModalScript`, so nothing reaches the user's clipboard, files, Finder or browser.
final class AuxiliaryWindowOperationTests: XCTestCase {
    typealias Harness = OperationMatrixTests.Harness

    private func spin(_ seconds: TimeInterval = 0.05) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    private func allViews(_ view: NSView?) -> [NSView] {
        guard let view else { return [] }
        return [view] + view.subviews.flatMap { allViews($0) }
    }

    /// Runs `body` in a fresh profile with one application window showing a terminal.
    private func withApplication(_ presentation: OperationMatrixTests.Presentation = .focused,
                                 _ state: OperationMatrixTests.TerminalState = .plainShell,
                                 _ body: (Harness, ModalScript) throws -> Void) throws {
        try withTemporaryPtermConfig { _ in
            let modals = ModalScript()
            defer { modals.restore() }
            let harness = try Harness(presentation: presentation, state: state)
            defer { harness.tearDown() }
            let windowsBefore = Set(NSApp.windows.map(ObjectIdentifier.init))
            defer {
                // Whatever the operation opened is closed without asking anything.
                for window in NSApp.windows where !windowsBefore.contains(ObjectIdentifier(window)) {
                    window.delegate = nil
                    window.close()
                }
            }
            try body(harness, modals)
            XCTAssertFalse(modals.hasUnusedAnswers, "A scripted dialog never appeared")
        }
    }

    /// Sends a menu action that has no shortcut, as its menu item does.
    private func send(_ selectorName: String, to harness: Harness) {
        XCTAssertTrue(NSApp.sendAction(Selector((selectorName)), to: harness.delegate, from: nil), selectorName)
    }

    private func windowsOpened(since before: Set<ObjectIdentifier>) -> [NSWindow] {
        NSApp.windows.filter { !before.contains(ObjectIdentifier($0)) && $0.isVisible }
    }

    private func button(_ title: String, in window: NSWindow) throws -> NSButton {
        try XCTUnwrap(allViews(window.contentView).compactMap { $0 as? NSButton }.first { $0.title == title },
                      "No button \(title) in \(window.title)")
    }

    // MARK: - About

    func testAboutWindowOpensOnceAndShowsTheVersion() throws {
        try withApplication { h, _ in
            let before = Set(NSApp.windows.map(ObjectIdentifier.init))
            send("showAboutPanel", to: h)
            let opened = windowsOpened(since: before)
            XCTAssertEqual(opened.count, 1)
            send("showAboutPanel", to: h)
            XCTAssertEqual(windowsOpened(since: before).count, 1, "The same window comes forward again")
            let texts = allViews(opened.first?.contentView).compactMap { ($0 as? NSTextField)?.stringValue }
            XCTAssertTrue(texts.contains { $0.localizedCaseInsensitiveContains("pterm") }, "\(texts)")
            XCTAssertEqual(h.allSentInput, Data())
        }
    }

    // MARK: - Notes

    private func openNoteEditor(_ h: Harness) throws -> (window: NSWindow, text: NSTextView) {
        let before = Set(NSApp.windows.map(ObjectIdentifier.init))
        send("editAppNote:", to: h)
        let window = try XCTUnwrap(windowsOpened(since: before).first)
        let text = try XCTUnwrap(allViews(window.contentView).compactMap { $0 as? NSTextView }.first)
        return (window, text)
    }

    func testNoteEditorSavesOnCommandSAndShowsTheNoteAgain() throws {
        try withApplication { h, _ in
            let (window, text) = try openNoteEditor(h)
            XCTAssertEqual(text.string, "", "A fresh profile has no note")
            XCTAssertFalse(window.title.hasPrefix("*"))

            text.insertText("# \u{30E1}\u{30E2}\nline two", replacementRange: NSRange(location: 0, length: 0))
            XCTAssertTrue(window.title.hasPrefix("*"), "Unsaved changes are marked in the title: \(window.title)")
            XCTAssertNil(try AppNoteStore().loadNote(), "Nothing is written before saving")

            let save = try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [.command],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, characters: "s", charactersIgnoringModifiers: "s", isARepeat: false, keyCode: 1))
            NSApp.sendEvent(save)
            XCTAssertFalse(window.title.hasPrefix("*"), window.title)
            XCTAssertEqual(try AppNoteStore().loadNote(), "# \u{30E1}\u{30E2}\nline two")
            XCTAssertTrue(FileManager.default.fileExists(atPath: PtermDirectories.base.appendingPathComponent("note.enc").path))
            let stored = try Data(contentsOf: PtermDirectories.base.appendingPathComponent("note.enc"))
            XCTAssertNil(stored.range(of: Data("line two".utf8)), "The note is stored encrypted")

            // Nothing unsaved: closing asks nothing, and the note is there when reopened.
            window.performClose(nil)
            spin()
            XCTAssertFalse(window.isVisible)
            let (reopened, reopenedText) = try openNoteEditor(h)
            XCTAssertFalse(reopened === window)
            XCTAssertEqual(reopenedText.string, "# \u{30E1}\u{30E2}\nline two")
            XCTAssertEqual(h.allSentInput, Data(), "Editing a note types nothing into the terminal")
        }
    }

    func testClosingNoteEditorWithUnsavedChangesAsksWhatToDo() throws {
        for (answer, staysOpen, saved) in [("Save", false, "kept"), ("Don't Save", false, nil), ("Cancel", true, nil)] as [(String, Bool, String?)] {
            try withApplication { h, modals in
                let (window, text) = try openNoteEditor(h)
                text.insertText("kept", replacementRange: NSRange(location: 0, length: 0))
                modals.answerNextAlert(pressing: answer)
                window.performClose(nil)
                spin()
                XCTAssertEqual(modals.presentedAlerts, ["Unsaved Changes"], answer)
                XCTAssertEqual(window.isVisible, staysOpen, answer)
                XCTAssertEqual(try AppNoteStore().loadNote(), saved, answer)
                if staysOpen {
                    XCTAssertEqual(text.string, "kept", "The text is still there to go on with: \(answer)")
                }
            }
        }
    }

    // MARK: - Export and import

    func testExportWritesAnArchiveAndImportRestoresItAfterConfirmation() throws {
        let archive = FileManager.default.temporaryDirectory.appendingPathComponent("pterm-export-\(UUID().uuidString).zip")
        defer { try? FileManager.default.removeItem(at: archive) }

        try withApplication { h, modals in
            try AppNoteStore().saveNote("exported note")
            // Declining the plaintext warning exports nothing.
            modals.answerNextAlert(pressing: "Cancel")
            send("exportData:", to: h)
            XCTAssertEqual(modals.presentedAlerts, ["Export Data"])
            XCTAssertFalse(FileManager.default.fileExists(atPath: archive.path))

            // Confirming and then cancelling the file panel exports nothing either.
            modals.answerNextAlert(pressing: "Export")
            modals.answerNextPanel { _ in nil }
            send("exportData:", to: h)
            XCTAssertFalse(FileManager.default.fileExists(atPath: archive.path))

            modals.answerNextAlert(pressing: "Export")
            modals.answerNextPanel { panel in
                XCTAssertTrue(panel.nameFieldStringValue.hasSuffix(".zip"), panel.nameFieldStringValue)
                return archive
            }
            modals.answerNextAlert(pressing: "OK")
            send("exportData:", to: h)
            XCTAssertEqual(modals.presentedAlerts.last, "Export Complete")
            XCTAssertGreaterThan(try Data(contentsOf: archive).count, 0)
            XCTAssertEqual(h.allSentInput, Data())
        }

        // Another profile imports the archive: it asks first, then restarts into the data.
        try withApplication { h, modals in
            XCTAssertNil(try AppNoteStore().loadNote())
            modals.answerNextPanel { _ in nil }
            send("importData:", to: h)
            XCTAssertEqual(modals.presentedAlerts, [], "Cancelling the file panel asks nothing")

            modals.answerNextPanel { panel in
                XCTAssertEqual((panel as? NSOpenPanel)?.canChooseDirectories, false)
                return archive
            }
            modals.answerNextAlert(pressing: "Cancel")
            send("importData:", to: h)
            XCTAssertEqual(modals.presentedAlerts, ["Proceed with import?"])
            XCTAssertEqual(modals.relaunchRequests, 0)
            XCTAssertNil(try AppNoteStore().loadNote(), "Declined: nothing is imported")

            modals.answerNextPanel { _ in archive }
            modals.answerNextAlert(pressing: "Import")
            send("importData:", to: h)
            XCTAssertEqual(modals.relaunchRequests, 1, "The application restarts into the imported data")
            XCTAssertEqual(try AppNoteStore().loadNote(), "exported note")

            // Something that is not an archive is refused with an explanation.
            let bogus = FileManager.default.temporaryDirectory.appendingPathComponent("pterm-bogus-\(UUID().uuidString).zip")
            try Data("not a zip".utf8).write(to: bogus)
            defer { try? FileManager.default.removeItem(at: bogus) }
            modals.answerNextPanel { _ in bogus }
            modals.answerNextAlert(pressing: "OK")
            send("importData:", to: h)
            XCTAssertEqual(modals.relaunchRequests, 1)
            XCTAssertEqual(try AppNoteStore().loadNote(), "exported note")
            XCTAssertEqual(h.allSentInput, Data())
        }
    }

    // MARK: - Clipboard files

    func testClipboardFilesFolderOpensAndDeletingAsksFirst() throws {
        try withApplication { h, modals in
            PtermDirectories.ensureDirectories()
            let stored = PtermDirectories.files.appendingPathComponent("pasted.bin")
            try Data("x".utf8).write(to: stored)

            send("openClipboardFilesFolder:", to: h)
            XCTAssertEqual(modals.openedURLs, [PtermDirectories.files])

            modals.answerNextAlert(pressing: "Cancel")
            send("clearClipboardFiles:", to: h)
            XCTAssertTrue(FileManager.default.fileExists(atPath: stored.path))

            modals.answerNextAlert(pressing: "Delete")
            send("clearClipboardFiles:", to: h)
            XCTAssertEqual(modals.presentedAlerts, ["Delete clipboard files?", "Delete clipboard files?"])
            XCTAssertFalse(FileManager.default.fileExists(atPath: stored.path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: PtermDirectories.files.path), "The folder itself stays")
            XCTAssertEqual(h.allSentInput, Data())
        }
    }

    // MARK: - Links

    func testCommandClickOnLinksOpensWebLinksAndAsksForOthers() throws {
        for presentation in [OperationMatrixTests.Presentation.focused, .split] {
            try withApplication(presentation) { h, modals in
                let view = try XCTUnwrap(h.activeView)
                let controller = try XCTUnwrap(h.activeController)
                controller.debugProcessPTYOutputForTesting(Data("\u{1B}[H\u{1B}[2Jsee https://example.com/a?b=1 now\r\nfile:///tmp/x.txt".utf8))
                func commandClick(row: Int, col: Int) {
                    let cellWidth = h.renderer.glyphAtlas.cellWidth
                    let cellHeight = h.renderer.glyphAtlas.cellHeight
                    let padding = h.renderer.gridPadding
                    let point = NSPoint(x: padding + CGFloat(col) * cellWidth + cellWidth / 2,
                                        y: view.bounds.height - padding - CGFloat(row) * cellHeight - cellHeight / 2)
                    for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                        let event = NSEvent.mouseEvent(with: type, location: view.convert(point, to: nil), modifierFlags: [.command],
                                                       timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: h.window.windowNumber,
                                                       context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
                        if type == .leftMouseDown { view.mouseDown(with: event) } else { view.mouseUp(with: event) }
                    }
                }

                commandClick(row: 0, col: 8)
                XCTAssertEqual(modals.openedURLs.map(\.absoluteString), ["https://example.com/a?b=1"], "\(presentation)")
                XCTAssertEqual(modals.presentedAlerts, [], "A web link opens without asking: \(presentation)")

                modals.answerNextAlert(pressing: "Cancel")
                commandClick(row: 1, col: 3)
                XCTAssertEqual(modals.presentedAlerts, ["Open this URL?"], "\(presentation)")
                XCTAssertEqual(modals.openedURLs.count, 1, "Declined: \(presentation)")

                modals.answerNextAlert(pressing: "Open")
                commandClick(row: 1, col: 3)
                XCTAssertEqual(modals.openedURLs.map(\.absoluteString), ["https://example.com/a?b=1", "file:///tmp/x.txt"], "\(presentation)")
                XCTAssertEqual(h.allSentInput, Data(), "\(presentation)")
                XCTAssertFalse(h.delegate.debugIsIntegratedForTesting(), "\(presentation)")
            }
        }
    }

    // MARK: - AI rooms

    private func openRoomManager(_ h: Harness) throws -> NSWindow {
        let before = Set(NSApp.windows.map(ObjectIdentifier.init))
        send("openAIRoomManager:", to: h)
        return try XCTUnwrap(windowsOpened(since: before).first)
    }

    private func tables(in window: NSWindow) -> [NSTableView] {
        allViews(window.contentView).compactMap { $0 as? NSTableView }
    }

    func testRoomManagerAddsRenamesFillsSavesAndDeletesRooms() throws {
        try withApplication(.split) { h, modals in
            let window = try openRoomManager(h)
            send("openAIRoomManager:", to: h)
            XCTAssertEqual(NSApp.windows.filter { $0.isVisible && $0.title == window.title }.count, 1, "Opened once")
            let found = tables(in: window)
            XCTAssertEqual(found.count, 2)
            let rooms = try XCTUnwrap(found.first { $0.numberOfRows == 0 }, "A fresh profile has no rooms")
            let terminals = try XCTUnwrap(found.first { $0 !== rooms })
            XCTAssertFalse(try button("Delete Room", in: window).isEnabled, "No room is selected")

            try button("Add Room", in: window).performClick(nil)
            XCTAssertEqual(rooms.numberOfRows, 1)
            XCTAssertEqual(rooms.selectedRow, 0)
            XCTAssertTrue(try button("Delete Room", in: window).isEnabled)
            XCTAssertEqual(terminals.numberOfRows, h.manager.terminals.count)

            // Name the room and put the first two terminals into it.
            let nameCell = try XCTUnwrap(rooms.view(atColumn: 0, row: 0, makeIfNecessary: true))
            let nameField = try XCTUnwrap(allViews(nameCell).compactMap { $0 as? NSTextField }.first { $0.isEditable })
            XCTAssertEqual(nameField.stringValue, "Room 1")
            nameField.stringValue = "\u{958B}\u{767A} Room"
            XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(nameField.action), to: nameField.target, from: nameField))
            for row in 0..<2 {
                let cells = (0..<terminals.numberOfColumns).compactMap { terminals.view(atColumn: $0, row: row, makeIfNecessary: true) }
                let check = try XCTUnwrap(cells.flatMap { allViews($0) }.compactMap { $0 as? NSButton }.first)
                XCTAssertEqual(check.state, .off)
                check.performClick(nil)
                XCTAssertEqual(check.state, .on)
            }
            try button("Save", in: window).performClick(nil)

            // What was saved is what a newly opened manager shows.
            window.close()
            spin()
            let reopened = try openRoomManager(h)
            let reopenedRooms = try XCTUnwrap(tables(in: reopened).first { $0.numberOfRows == 1 })
            let reopenedTerminals = try XCTUnwrap(tables(in: reopened).first { $0 !== reopenedRooms })
            let reopenedName = try XCTUnwrap(reopenedRooms.view(atColumn: 0, row: 0, makeIfNecessary: true))
            XCTAssertEqual(allViews(reopenedName).compactMap { $0 as? NSTextField }.first { $0.isEditable }?.stringValue, "\u{958B}\u{767A} Room")
            reopenedRooms.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
            reopened.contentView?.layoutSubtreeIfNeeded()
            let states = try (0..<reopenedTerminals.numberOfRows).map { row -> NSControl.StateValue in
                let cells = (0..<reopenedTerminals.numberOfColumns).compactMap { reopenedTerminals.view(atColumn: $0, row: row, makeIfNecessary: true) }
                return try XCTUnwrap(cells.flatMap { allViews($0) }.compactMap { $0 as? NSButton }.first).state
            }
            XCTAssertEqual(states, [.on, .on, .off])

            try button("Refresh", in: reopened).performClick(nil)
            XCTAssertEqual(reopenedRooms.numberOfRows, 1)

            try button("Delete Room", in: reopened).performClick(nil)
            XCTAssertEqual(reopenedRooms.numberOfRows, 0)
            reopened.close()
            spin()
            let afterDelete = try openRoomManager(h)
            XCTAssertTrue(tables(in: afterDelete).contains { $0.numberOfRows == 0 }, "Deleting a room saves at once")
            XCTAssertEqual(modals.presentedAlerts, [])
            XCTAssertEqual(h.allSentInput, Data())
        }
    }

    func testRoomManagerCopiesAndRegeneratesThePassword() throws {
        try withApplication { h, modals in
            let window = try openRoomManager(h)
            func labels() -> [String] { allViews(window.contentView).compactMap { ($0 as? NSTextField)?.stringValue } }
            try button("Copy Password", in: window).performClick(nil)
            let password = try XCTUnwrap(modals.pasteboard.string(forType: .string))
            XCTAssertGreaterThanOrEqual(password.count, 16)
            XCTAssertTrue(labels().contains(password), "The copied password is the one shown")

            try button("Regenerate Password", in: window).performClick(nil)
            try button("Copy Password", in: window).performClick(nil)
            let regenerated = try XCTUnwrap(modals.pasteboard.string(forType: .string))
            XCTAssertNotEqual(regenerated, password)
            XCTAssertTrue(labels().contains(regenerated))
            XCTAssertFalse(labels().contains(password))
            XCTAssertEqual(h.allSentInput, Data())
        }
    }

    func testRoomChatPromptSendsToTheChosenTerminalOrCancels() throws {
        try withApplication(.split) { h, _ in
            let chat = try XCTUnwrap(h.delegate.debugTitlebarAIRoomChatButtonForTesting)
            XCTAssertTrue(chat.isHidden, "The chat button appears while Command is held")

            // Put every terminal into one room.
            let manager = try openRoomManager(h)
            try button("Add Room", in: manager).performClick(nil)
            let terminals = try XCTUnwrap(tables(in: manager).first { $0.numberOfRows == h.manager.terminals.count })
            for row in 0..<terminals.numberOfRows {
                let cells = (0..<terminals.numberOfColumns).compactMap { terminals.view(atColumn: $0, row: row, makeIfNecessary: true) }
                try XCTUnwrap(cells.flatMap { allViews($0) }.compactMap { $0 as? NSButton }.first).performClick(nil)
            }
            try button("Save", in: manager).performClick(nil)
            manager.close()
            spin()
            h.holdModifiers([.command])
            XCTAssertFalse(chat.isHidden, "Command is held over a terminal")

            let source = try XCTUnwrap(h.activeController)
            for cancel in [true, false] {
                let before = Set(NSApp.windows.map(ObjectIdentifier.init))
                chat.performClick(nil)
                let prompt = try XCTUnwrap(windowsOpened(since: before).first)
                let send = try button("Send", in: prompt)
                XCTAssertFalse(send.isEnabled, "Nothing to send yet")
                let popups = allViews(prompt.contentView).compactMap { $0 as? NSPopUpButton }
                XCTAssertEqual(popups.count, 2)
                for popup in popups {
                    // Choosing again, as the user does, keeps a valid target.
                    popup.selectItem(at: max(0, popup.numberOfItems - 1))
                    XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(popup.action), to: popup.target, from: popup))
                }
                let text = try XCTUnwrap(allViews(prompt.contentView).compactMap { $0 as? NSTextView }.first { $0.isEditable })
                text.insertText("please \u{78BA}\u{8A8D}", replacementRange: NSRange(location: 0, length: 0))
                XCTAssertTrue(send.isEnabled)

                if cancel {
                    try button("Cancel", in: prompt).performClick(nil)
                    spin(0.3)
                    XCTAssertFalse(prompt.isVisible)
                    XCTAssertEqual(h.allSentInput, Data(), "Cancelled: nothing is typed anywhere")
                } else {
                    send.performClick(nil)
                    XCTAssertFalse(prompt.isVisible)
                    let deadline = Date().addingTimeInterval(5)
                    while !String(decoding: h.input(sentTo: source), as: UTF8.self).hasSuffix("\r") && Date() < deadline { spin() }
                    let typed = String(decoding: h.input(sentTo: source), as: UTF8.self)
                    XCTAssertTrue(typed.contains("please \u{78BA}\u{8A8D}"), typed.debugDescription)
                    XCTAssertTrue(typed.hasSuffix("\r"), "The instruction is submitted: \(typed.debugDescription)")
                    XCTAssertEqual(h.allSentInput, h.input(sentTo: source), "Only the terminal the chat was opened from is typed into")
                }
            }
        }
    }

    // MARK: - AI chat

    private func openAskAI(_ h: Harness) throws -> (window: NSWindow, field: NSTextField, send: NSButton) {
        let view = try XCTUnwrap(h.activeView)
        let item = try XCTUnwrap(view.buildContextMenu().items.first { $0.title == "Ask AI" })
        let before = Set(NSApp.windows.map(ObjectIdentifier.init))
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: item.target, from: item))
        let window = try XCTUnwrap(windowsOpened(since: before).first)
        let field = try XCTUnwrap(allViews(window.contentView).compactMap { $0 as? NSTextField }.first { $0.isEditable })
        return (window, field, try button("Send", in: window))
    }

    private func bubbleTexts(in window: NSWindow) -> [String] {
        allViews(window.contentView).compactMap { ($0 as? NSTextView)?.string }
    }

    private func bubbles(in window: NSWindow) -> [String] {
        bubbleTexts(in: window).filter { !$0.isEmpty }
    }

    /// Flips the AI switch the way the user does, in Settings.
    private func setAIEnabled(_ enabled: Bool) throws {
        let settings = SettingsWindowController()
        defer { settings.window?.close() }
        settings.debugShowSectionForTesting(index: SettingsWindowController.debugSectionCountForTesting - 1)
        let toggle = try XCTUnwrap(allViews(settings.window?.contentView).compactMap { $0 as? NSButton }
            .first { $0.action.map { NSStringFromSelector($0) } == "aiEnabledChanged:" })
        XCTAssertNotEqual(toggle.state == .on, enabled, "The switch already is where the test wants it")
        toggle.state = enabled ? .on : .off
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(toggle.action), to: toggle.target, from: toggle))
    }

    func testAskAIWindowShowsTheAnswerAndCopiesIt() throws {
        try withApplication { h, modals in
            modals.aiAnswer = { _ in .success("the \u{7B54}\u{3048} is 42") }
            let (window, field, send) = try openAskAI(h)

            // An empty question is not sent.
            send.performClick(nil)
            XCTAssertEqual(bubbles(in: window), [])
            XCTAssertEqual(modals.aiPrompts, [])

            field.stringValue = "what is this?"
            send.performClick(nil)
            XCTAssertEqual(field.stringValue, "", "The question leaves the field")
            XCTAssertEqual(modals.aiPrompts.count, 1)
            XCTAssertTrue(modals.aiPrompts[0].contains("what is this?"))
            XCTAssertEqual(bubbles(in: window), ["what is this?", "the \u{7B54}\u{3048} is 42"])

            let copy = try XCTUnwrap(allViews(window.contentView).compactMap { $0 as? NSButton }.first { $0.title.isEmpty && $0.action != nil })
            copy.performClick(nil)
            XCTAssertEqual(modals.pasteboard.string(forType: .string), "the \u{7B54}\u{3048} is 42")

            // A failing model is reported in the conversation, and has nothing to copy.
            modals.aiAnswer = { .failure(.cliNotFound($0)) }
            field.stringValue = "again?"
            send.performClick(nil)
            XCTAssertEqual(bubbles(in: window).count, 4)
            XCTAssertEqual(bubbles(in: window).last, AIService.AIError.cliNotFound(.claudeCode).description)
            XCTAssertEqual(allViews(window.contentView).compactMap { $0 as? NSButton }.filter { $0.title.isEmpty && $0.action != nil }.count, 1)
            XCTAssertEqual(h.allSentInput, Data(), "The conversation types nothing into the terminal")
        }
    }

    func testAskAIWindowSaysSoWhenAIIsTurnedOffAndCallsNothing() throws {
        try withApplication { h, modals in
            try setAIEnabled(false)
            let (window, field, send) = try openAskAI(h)
            field.stringValue = "what is this?"
            send.performClick(nil)
            XCTAssertEqual(bubbles(in: window), [AIService.AIError.aiDisabled.description])
            XCTAssertEqual(modals.aiPrompts, [], "A disabled AI is never called")
            XCTAssertEqual(modals.presentedAlerts, [])
            XCTAssertEqual(h.allSentInput, Data())
        }
    }

    // MARK: - Application life cycle

    func testApplicationLifeCycleNotificationsLeaveTerminalsAlone() throws {
        for presentation in OperationMatrixTests.Presentation.allCases {
            try withApplication(presentation) { h, modals in
                let ids = h.manager.terminals.map(\.id)
                let integrated = h.delegate.debugIsIntegratedForTesting()
                let center = NotificationCenter.default
                for name in [NSApplication.didResignActiveNotification, NSApplication.didBecomeActiveNotification,
                             NSApplication.didHideNotification, NSApplication.didUnhideNotification] {
                    let selector: Selector
                    switch name {
                    case NSApplication.didResignActiveNotification: selector = Selector(("applicationDidResignActive:"))
                    case NSApplication.didBecomeActiveNotification: selector = Selector(("applicationDidBecomeActive:"))
                    case NSApplication.didHideNotification: selector = Selector(("applicationDidHide:"))
                    default: selector = Selector(("applicationDidUnhide:"))
                    }
                    XCTAssertTrue(h.delegate.responds(to: selector), "\(selector)")
                    h.delegate.perform(selector, with: Notification(name: name, object: NSApp))
                }
                XCTAssertTrue(h.delegate.responds(to: Selector(("workspaceDidWake:"))))
                h.delegate.perform(Selector(("workspaceDidWake:")), with: Notification(name: NSWorkspace.didWakeNotification))
                _ = center
                spin()
                XCTAssertEqual(h.manager.terminals.map(\.id), ids, "\(presentation)")
                XCTAssertEqual(h.delegate.debugIsIntegratedForTesting(), integrated, "\(presentation)")
                XCTAssertEqual(h.allSentInput, Data(), "\(presentation)")
                XCTAssertEqual(modals.presentedAlerts, [], "\(presentation)")
                XCTAssertTrue(h.manager.terminals.allSatisfy(\.isAlive), "\(presentation)")

                // A second launch hands over to this instance, which comes forward.
                h.window.orderOut(nil)
                XCTAssertFalse(h.window.isVisible)
                h.delegate.perform(Selector(("activateFromSecondaryInstance:")), with: Notification(name: Notification.Name("pterm.test.activate")))
                XCTAssertTrue(h.window.isVisible, "\(presentation)")
                XCTAssertEqual(modals.activationRequests, 1, "\(presentation)")
            }
        }
    }
}
