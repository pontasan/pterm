import XCTest
import AppKit
@testable import PtermApp

/// Every operation an external agent can perform through the MCP servers, called the way
/// the servers call them. The list of tools comes from the application, and a tool
/// without a check here fails the test: an added tool cannot go untested.
final class MCPToolOperationTests: XCTestCase {
    typealias Harness = OperationMatrixTests.Harness

    private func spin(_ seconds: TimeInterval = 0.05) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    private func allViews(_ view: NSView?) -> [NSView] {
        guard let view else { return [] }
        return [view] + view.subviews.flatMap { allViews($0) }
    }

    private func call(_ tool: String, _ arguments: [String: Any] = [:], on h: Harness,
                      file: StaticString = #filePath, line: UInt = #line) throws -> [String: Any] {
        let text = try h.delegate.callTool(named: tool, arguments: arguments)
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any], tool, file: file, line: line)
    }

    private func callRoom(_ tool: String, _ arguments: [String: Any] = [:], caller: UUID?, on h: Harness) throws -> [String: Any] {
        var arguments = arguments
        if let caller { arguments["__request_headers"] = ["x-pterm-terminal-id": caller.uuidString] }
        let text = try h.delegate.debugCallAIRoomMCPToolForTesting(named: tool, arguments: arguments)
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any], tool)
    }

    private func workspaces(_ h: Harness) throws -> [String: [String]] {
        let list = try XCTUnwrap(try call("list_workspaces", on: h)["workspaces"] as? [[String: Any]])
        var result: [String: [String]] = [:]
        for workspace in list {
            result[try XCTUnwrap(workspace["name"] as? String)] = try XCTUnwrap(workspace["terminal_ids"] as? [String])
        }
        return result
    }

    func testEveryMCPToolInEveryPresentation() throws {
        for presentation in OperationMatrixTests.Presentation.allCases {
            // The tools are listed by an application of their own, so that the list is the
            // one the application offers and not one written down here.
            let tools: [String] = try withTemporaryPtermConfig { _ in
                let modals = ModalScript()
                defer { modals.restore() }
                let harness = try Harness(presentation: presentation, state: .plainShell)
                defer { harness.tearDown() }
                return harness.delegate.toolDefinitions().map(\.name)
            }
            XCTAssertGreaterThanOrEqual(tools.count, 22)
            XCTAssertEqual(Set(tools).count, tools.count, "Tool names are unique")
            for tool in tools {
                try withTemporaryPtermConfig { _ in
                    let modals = ModalScript()
                    defer { modals.restore() }
                    let harness = try Harness(presentation: presentation, state: .scrolledBack)
                    defer { harness.tearDown() }
                    let label = "\(tool) / \(presentation)"
                    try XCTContext.runActivity(named: label) { _ in
                        try verify(tool, harness, modals, label)
                    }
                    XCTAssertEqual(modals.presentedAlerts, [], "An agent's request never stops at a dialog: \(label)")
                }
            }
        }
    }

    private func verify(_ tool: String, _ h: Harness, _ modals: ModalScript, _ label: String) throws {
        let controllers = h.manager.terminals
        let ids = controllers.map(\.id)
        let first = controllers[0]
        let target: [String: Any] = ["terminal_id": first.id.uuidString]
        let integrated = h.delegate.debugIsIntegratedForTesting()
        func assertRejectsUnknownTerminal() {
            XCTAssertThrowsError(try h.delegate.callTool(named: tool, arguments: ["terminal_id": UUID().uuidString]), label)
            XCTAssertThrowsError(try h.delegate.callTool(named: tool, arguments: [:]), label)
            XCTAssertThrowsError(try h.delegate.callTool(named: tool, arguments: ["terminal_id": "not-a-uuid"]), label)
        }
        func assertNothingTyped() { XCTAssertEqual(h.allSentInput, Data(), label) }

        switch tool {
        case "describe_pterm_model":
            XCTAssertFalse(try call(tool, on: h).isEmpty, label)
            assertNothingTyped()

        case "list_state":
            let state = try call(tool, on: h)
            XCTAssertNotNil(state["mcp_server"], label)
            let text = try h.delegate.callTool(named: tool, arguments: [:])
            for id in ids { XCTAssertTrue(text.contains(id.uuidString), label) }
            assertNothingTyped()

        case "list_workspaces":
            XCTAssertEqual(try workspaces(h), ["Matrix": ids.map(\.uuidString)], label)
            assertNothingTyped()

        case "list_terminals":
            let result = try call(tool, on: h)
            let terminals = try XCTUnwrap(result["terminals"] as? [[String: Any]], label)
            XCTAssertEqual(terminals.compactMap { $0["id"] as? String }, ids.map(\.uuidString), label)
            XCTAssertNotNil(result["presentation"], label)
            assertNothingTyped()

        case "get_terminal":
            let details = try call(tool, target, on: h)
            XCTAssertEqual((details["terminal"] as? [String: Any])?["id"] as? String, first.id.uuidString, label)
            // What is on the screen, which is scrolled back in this state.
            let visible = try XCTUnwrap(details["visible_text_raw"] as? String, label)
            XCTAssertTrue(visible.contains("history"), "\(label): \(visible.debugDescription)")
            XCTAssertFalse(visible.contains(OperationMatrixTests.screenText[2]), "\(label): \(visible.debugDescription)")
            assertRejectsUnknownTerminal()
            assertNothingTyped()

        case "create_workspace":
            _ = try call(tool, ["name": "\u{691C}\u{8A3C} Lab"], on: h)
            XCTAssertEqual(try workspaces(h)["\u{691C}\u{8A3C} Lab"], [], label)
            XCTAssertEqual(try workspaces(h)["Matrix"], ids.map(\.uuidString), label)
            XCTAssertThrowsError(try h.delegate.callTool(named: tool, arguments: ["name": "   "]), label)
            XCTAssertThrowsError(try h.delegate.callTool(named: tool, arguments: [:]), label)
            assertNothingTyped()

        case "rename_workspace":
            _ = try call(tool, ["old_name": "Matrix", "new_name": "Renamed"], on: h)
            XCTAssertEqual(try workspaces(h), ["Renamed": ids.map(\.uuidString)], label)
            XCTAssertEqual(controllers.map { $0.sessionSnapshot.workspaceName }, ["Renamed", "Renamed", "Renamed"], label)
            XCTAssertThrowsError(try h.delegate.callTool(named: tool, arguments: ["old_name": "Renamed"]), label)
            assertNothingTyped()

        case "remove_workspace":
            _ = try call("create_workspace", ["name": "Keep"], on: h)
            _ = try call(tool, ["name": "Matrix"], on: h)
            XCTAssertEqual(h.manager.terminals.count, 0, label)
            XCTAssertEqual(try workspaces(h), ["Keep": []], label)
            XCTAssertThrowsError(try h.delegate.callTool(named: tool, arguments: [:]), label)
            spin()
            XCTAssertTrue(h.delegate.debugIsIntegratedForTesting(), "Nothing is left to show but the overview: \(label)")

        case "create_terminal":
            // A command of its own runs in a workspace of its own and takes the window.
            let result = try call(tool, ["command": "/bin/sleep", "arguments": ["86400"], "title": "Sleeper",
                                         "initial_directory": NSTemporaryDirectory()], on: h)
            let created = try XCTUnwrap((result["terminal"] as? [String: Any])?["id"] as? String, label)
            let controller = try XCTUnwrap(h.manager.terminals.first { $0.id.uuidString == created }, label)
            XCTAssertEqual(h.manager.terminals.count, ids.count + 1, label)
            XCTAssertEqual(controller.customTitle, "Sleeper", label)
            XCTAssertNotEqual(controller.sessionSnapshot.workspaceName, "Matrix", label)
            XCTAssertEqual(h.delegate.debugCurrentFocusedControllerIDForTesting(), controller.id, label)
            // Something that cannot be run is refused before anything is created.
            for bad in ["sleep", "/no/such/program", NSTemporaryDirectory()] {
                XCTAssertThrowsError(try h.delegate.callTool(named: tool, arguments: ["command": bad]), "\(label): \(bad)")
            }
            XCTAssertEqual(h.manager.terminals.count, ids.count + 1, label)
            assertNothingTyped()

        case "move_terminal":
            _ = try call(tool, ["terminal_id": ids[1].uuidString, "workspace_name": "Other"], on: h)
            XCTAssertEqual(try workspaces(h)["Other"], [ids[1].uuidString], label)
            XCTAssertEqual(try workspaces(h)["Matrix"], [ids[0].uuidString, ids[2].uuidString], label)
            XCTAssertThrowsError(try h.delegate.callTool(named: tool, arguments: target), label)
            assertRejectsUnknownTerminal()
            assertNothingTyped()

        case "rename_terminal":
            var arguments = target
            arguments["title"] = "\u{30B5}\u{30FC}\u{30D0} server"
            XCTAssertEqual((try call(tool, arguments, on: h)["terminal"] as? [String: Any])?["custom_title"] as? String,
                           "\u{30B5}\u{30FC}\u{30D0} server", label)
            XCTAssertEqual(first.customTitle, "\u{30B5}\u{30FC}\u{30D0} server", label)
            _ = try call(tool, target, on: h)
            XCTAssertNil(first.customTitle, "Without a title the terminal is named by its directory again: \(label)")
            assertRejectsUnknownTerminal()
            assertNothingTyped()

        case "focus_terminal":
            let result = try call(tool, ["terminal_id": ids[2].uuidString], on: h)
            XCTAssertEqual(result["focused_terminal_id"] as? String, ids[2].uuidString, label)
            XCTAssertEqual(h.delegate.debugCurrentFocusedControllerIDForTesting(), ids[2], label)
            assertRejectsUnknownTerminal()
            assertNothingTyped()

        case "show_integrated":
            _ = try call(tool, on: h)
            XCTAssertTrue(h.delegate.debugIsIntegratedForTesting(), label)
            XCTAssertEqual(h.manager.terminals.map(\.id), ids, label)
            assertNothingTyped()

        case "send_input":
            var arguments = target
            arguments["text"] = "echo \u{3053}\u{3093}\u{306B}\u{3061}\u{306F}\r"
            XCTAssertEqual(try call(tool, arguments, on: h)["sent"] as? String, "echo \u{3053}\u{3093}\u{306B}\u{3061}\u{306F}\r", label)
            XCTAssertEqual(String(decoding: h.input(sentTo: first), as: UTF8.self), "echo \u{3053}\u{3093}\u{306B}\u{3061}\u{306F}\r", label)
            XCTAssertEqual(h.allSentInput, h.input(sentTo: first), "Only the named terminal is typed into: \(label)")
            XCTAssertThrowsError(try h.delegate.callTool(named: tool, arguments: target), label)
            assertRejectsUnknownTerminal()

        case "send_key":
            let keys: [(String, String)] = [
                ("enter", "\r"), ("Escape", "\u{1B}"), ("tab", "\t"), ("shift-tab", "\u{1B}[Z"), ("backspace", "\u{7F}"),
                ("insert", "\u{1B}[2~"), ("delete", "\u{1B}[3~"), ("up", "\u{1B}[A"), ("down", "\u{1B}[B"),
                ("right", "\u{1B}[C"), ("left", "\u{1B}[D"), ("home", "\u{1B}[H"), ("end", "\u{1B}[F"),
                ("page up", "\u{1B}[5~"), ("page_down", "\u{1B}[6~"), ("f1", "\u{1B}[11~"), ("f12", "\u{1B}[24~"),
                ("kp_pf1", "\u{1B}OP")
            ]
            var expected = ""
            for (key, sequence) in keys {
                var arguments = target
                arguments["key"] = key
                XCTAssertEqual(try call(tool, arguments, on: h)["key"] as? String, key, label)
                expected += sequence
                XCTAssertEqual(String(decoding: h.input(sentTo: first), as: UTF8.self), expected, "\(label): \(key)")
            }
            var unknown = target
            unknown["key"] = "no_such_key"
            XCTAssertThrowsError(try h.delegate.callTool(named: tool, arguments: unknown), label)
            XCTAssertThrowsError(try h.delegate.callTool(named: tool, arguments: target), label)
            XCTAssertEqual(h.allSentInput, h.input(sentTo: first), label)
            assertRejectsUnknownTerminal()

        case "interrupt_terminal":
            XCTAssertEqual(try call(tool, target, on: h)["action"] as? String, "interrupt_sent", label)
            XCTAssertEqual(h.allSentInput, Data([0x03]), label)
            XCTAssertEqual(h.input(sentTo: first), Data([0x03]), label)
            assertRejectsUnknownTerminal()

        case "clear_scrollback":
            XCTAssertGreaterThan(first.withViewport { _, scrollback, _ in scrollback.rowCount }, 0, label)
            _ = try call(tool, target, on: h)
            XCTAssertEqual(first.withViewport { _, scrollback, _ in scrollback.rowCount }, 0, label)
            XCTAssertGreaterThan(controllers[1].withViewport { _, scrollback, _ in scrollback.rowCount }, 0,
                                 "The other terminals keep their history: \(label)")
            assertRejectsUnknownTerminal()
            assertNothingTyped()

        case "refresh_terminal_directory":
            let result = try call(tool, target, on: h)
            XCTAssertNotNil(result["refreshed"] as? Bool, label)
            XCTAssertEqual((result["terminal"] as? [String: Any])?["id"] as? String, first.id.uuidString, label)
            assertRejectsUnknownTerminal()
            assertNothingTyped()

        case "capture_terminal":
            let captured = try call(tool, target, on: h)
            let visible = try XCTUnwrap(captured["visible_text_raw"] as? String, label)
            // The capture is what is on the screen, which is scrolled back in this state.
            XCTAssertTrue(visible.contains("history"), "\(label): \(visible.debugDescription)")
            XCTAssertNil(captured["render_png_path"], "A picture is produced only on request: \(label)")
            var withPicture = target
            withPicture["include_render_png_path"] = true
            let pictured = try call(tool, withPicture, on: h)
            if let active = h.activeController, active.id == first.id {
                let path = try XCTUnwrap(pictured["render_png_path"] as? String, label)
                defer { try? FileManager.default.removeItem(atPath: path) }
                let image = try XCTUnwrap(NSImage(contentsOfFile: path), label)
                XCTAssertGreaterThan(image.size.width, 0, label)
            } else {
                XCTAssertNil(pictured["render_png_path"], "Only a terminal on screen has a picture: \(label)")
            }
            assertRejectsUnknownTerminal()
            assertNothingTyped()

        case "wait_for_terminal":
            var idle = target
            idle["idle_for_ms"] = 50
            idle["timeout_ms"] = 3000
            let matched = try call(tool, idle, on: h)
            XCTAssertEqual(matched["matched"] as? Bool, true, label)
            XCTAssertEqual(matched["timed_out"] as? Bool, false, label)
            // A program that never becomes the foreground one: the wait gives up in time.
            var never = target
            never["foreground_process_name"] = "no-such-program"
            never["timeout_ms"] = 200
            let started = Date()
            let timedOut = try call(tool, never, on: h)
            XCTAssertEqual(timedOut["matched"] as? Bool, false, label)
            XCTAssertEqual(timedOut["timed_out"] as? Bool, true, label)
            XCTAssertLessThan(Date().timeIntervalSince(started), 2, label)
            XCTAssertThrowsError(try h.delegate.callTool(named: tool, arguments: [:]), label)
            XCTAssertThrowsError(try h.delegate.callTool(named: tool, arguments: ["terminal_id": UUID().uuidString, "timeout_ms": 100]), label)
            assertNothingTyped()

        case "close_terminal":
            let result = try call(tool, ["terminal_id": ids[1].uuidString], on: h)
            XCTAssertEqual(result["closed_terminal_id"] as? String, ids[1].uuidString, label)
            XCTAssertEqual(h.manager.terminals.map(\.id), [ids[0], ids[2]], label)
            XCTAssertThrowsError(try h.delegate.callTool(named: tool, arguments: ["terminal_id": ids[1].uuidString]),
                                 "A closed terminal cannot be closed again: \(label)")
            assertRejectsUnknownTerminal()
            assertNothingTyped()

        case "terminate_app":
            XCTAssertEqual(try call(tool, on: h)["terminating"] as? Bool, true, label)
            XCTAssertEqual(modals.terminationRequests, 0, "The answer is sent before the application ends: \(label)")
            let deadline = Date().addingTimeInterval(5)
            while modals.terminationRequests == 0 && Date() < deadline { spin() }
            XCTAssertEqual(modals.terminationRequests, 1, label)

        default:
            XCTFail("The tool \(tool) has no check in this test")
        }

        if !["remove_workspace", "create_terminal", "focus_terminal", "show_integrated", "close_terminal", "terminate_app"].contains(tool) {
            XCTAssertEqual(h.delegate.debugIsIntegratedForTesting(), integrated, "The tool leaves the window as it was: \(label)")
        }
    }

    func testUnknownToolsAreRefused() throws {
        try withTemporaryPtermConfig { _ in
            let modals = ModalScript()
            defer { modals.restore() }
            let harness = try Harness(presentation: .integrated, state: .plainShell)
            defer { harness.tearDown() }
            XCTAssertThrowsError(try harness.delegate.callTool(named: "no_such_tool", arguments: [:]))
            XCTAssertThrowsError(try harness.delegate.debugCallAIRoomMCPToolForTesting(named: "no_such_tool", arguments: [:]))
            XCTAssertEqual(harness.allSentInput, Data())
        }
    }

    // MARK: - AI room tools

    /// Puts the first two terminals into a room through the room manager, as the user does.
    private func joinFirstTwoTerminals(_ h: Harness) throws {
        let before = Set(NSApp.windows.map(ObjectIdentifier.init))
        XCTAssertTrue(NSApp.sendAction(Selector(("openAIRoomManager:")), to: h.delegate, from: nil))
        let window = try XCTUnwrap(NSApp.windows.first { !before.contains(ObjectIdentifier($0)) && $0.isVisible })
        func button(_ title: String) throws -> NSButton {
            try XCTUnwrap(allViews(window.contentView).compactMap { $0 as? NSButton }.first { $0.title == title })
        }
        try button("Add Room").performClick(nil)
        let terminals = try XCTUnwrap(allViews(window.contentView).compactMap { $0 as? NSTableView }
            .first { $0.numberOfRows == h.manager.terminals.count })
        for row in 0..<2 {
            let cells = (0..<terminals.numberOfColumns).compactMap { terminals.view(atColumn: $0, row: row, makeIfNecessary: true) }
            try XCTUnwrap(cells.flatMap { allViews($0) }.compactMap { $0 as? NSButton }.first).performClick(nil)
        }
        try button("Save").performClick(nil)
        window.close()
        spin()
    }

    func testEveryAIRoomToolAndCancellingAWaitFromEachPresentation() throws {
        for presentation in OperationMatrixTests.Presentation.allCases {
            try withTemporaryPtermConfig { _ in
                let modals = ModalScript()
                defer { modals.restore() }
                let h = try Harness(presentation: presentation, state: .plainShell)
                defer { h.tearDown() }
                let ids = h.manager.terminals.map(\.id)
                let label = "\(presentation)"
                let tools = Set(h.delegate.debugAIRoomMCPToolDefinitionsForTesting().map(\.name))
                XCTAssertEqual(tools, ["describe_ai_terminal_protocol", "identify_self", "list_visible_terminals", "send_room_message"],
                               "A room tool was added or removed: check it here")

                XCTAssertFalse(try callRoom("describe_ai_terminal_protocol", caller: nil, on: h).isEmpty, label)

                // A caller has to say which terminal it is, and that terminal has to exist.
                XCTAssertThrowsError(try h.delegate.debugCallAIRoomMCPToolForTesting(named: "identify_self", arguments: [:]), label)
                XCTAssertThrowsError(try callRoom("identify_self", caller: UUID(), on: h), label)

                // Outside any room a terminal sees nobody and can reach nobody.
                let alone = try callRoom("identify_self", caller: ids[0], on: h)
                XCTAssertEqual((alone["terminal"] as? [String: Any])?["pterm_terminal_id"] as? String, ids[0].uuidString, label)
                XCTAssertEqual(alone["joined_rooms"] as? [String], [], label)
                XCTAssertEqual((try callRoom("list_visible_terminals", caller: ids[0], on: h)["visible_terminals"] as? [[String: Any]])?.count, 0, label)
                XCTAssertThrowsError(try callRoom("send_room_message", ["target_terminal_id": ids[1].uuidString, "message": "hi"], caller: ids[0], on: h), label)
                XCTAssertEqual(h.allSentInput, Data(), label)

                try joinFirstTwoTerminals(h)
                XCTAssertEqual(try callRoom("identify_self", caller: ids[0], on: h)["joined_rooms"] as? [String], ["Room 1"], label)
                let visible = try XCTUnwrap(try callRoom("list_visible_terminals", caller: ids[0], on: h)["visible_terminals"] as? [[String: Any]], label)
                XCTAssertEqual(visible.compactMap { $0["pterm_terminal_id"] as? String }, [ids[0].uuidString, ids[1].uuidString],
                               "The members of the caller's room, and nobody else: \(label)")
                // The third terminal is in no room: it stays out of reach.
                XCTAssertThrowsError(try callRoom("send_room_message", ["target_terminal_id": ids[2].uuidString, "message": "hi"], caller: ids[0], on: h), label)
                XCTAssertThrowsError(try callRoom("send_room_message", ["target_terminal_id": ids[1].uuidString], caller: ids[0], on: h), label)
                XCTAssertEqual(h.allSentInput, Data(), label)

                let sent = try callRoom("send_room_message", ["target_terminal_id": ids[1].uuidString, "message": "ping \u{304A}\u{306F}\u{3088}\u{3046}"], caller: ids[0], on: h)
                XCTAssertEqual(sent["status"] as? String, "sent", label)
                let typed = String(decoding: h.input(sentTo: h.manager.terminals[1]), as: UTF8.self)
                XCTAssertTrue(typed.contains("ping \u{304A}\u{306F}\u{3088}\u{3046}"), "\(label): \(typed.debugDescription)")
                XCTAssertEqual(h.input(sentTo: h.manager.terminals[0]), Data(), "The caller is not typed into: \(label)")
                XCTAssertEqual(h.input(sentTo: h.manager.terminals[2]), Data(), label)

                // While the caller waits for the answer, its terminal offers to stop waiting.
                func waitingButtons() -> [NSButton] {
                    allViews(h.hosted).compactMap { $0 as? NSButton }.filter {
                        !$0.isHidden && $0.action.map { NSStringFromSelector($0) } == "cancelAIRoomWaitClicked:"
                    }
                }
                switch presentation {
                case .focused, .split:
                    XCTAssertEqual(waitingButtons().count, 1, "The waiting terminal shows that it waits: \(label)")
                    waitingButtons()[0].performClick(nil)
                    XCTAssertEqual(waitingButtons().count, 0, "Cancelled: \(label)")
                case .integrated:
                    let overview = try XCTUnwrap(h.allViews.compactMap { $0 as? IntegratedView }.first, label)
                    let title = try XCTUnwrap(overview.debugHitTargetsForTesting().workspaces.flatMap(\.terminals).first { $0.id == ids[0] }, label).title
                    // In the overview the waiting title is the button.
                    let point = NSPoint(x: title.midX, y: title.midY)
                    let event = NSEvent.mouseEvent(with: .leftMouseDown, location: overview.convert(point, to: nil), modifierFlags: [],
                                                   timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: h.window.windowNumber,
                                                   context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
                    overview.mouseDown(with: event)
                    XCTAssertTrue(h.delegate.debugIsIntegratedForTesting(), label)
                }
                // The wait is over: the same caller can send again at once.
                XCTAssertEqual(try callRoom("send_room_message", ["target_terminal_id": ids[1].uuidString, "message": "again"], caller: ids[0], on: h)["status"] as? String, "sent", label)
                XCTAssertEqual(modals.presentedAlerts, [], label)
            }
        }
    }
}
