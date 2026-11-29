import XCTest
import AppKit
@testable import PtermApp

/// Operates every control of the Settings window, one per fresh profile, and checks what
/// the user would: the setting is written to the configuration, and the window shows it
/// again when reopened. The controls are discovered from the window itself, so a control
/// added to Settings is operated here without anyone remembering to add it.
final class SettingsOperationTests: XCTestCase {
    struct ControlKey: Hashable, CustomStringConvertible {
        let section: Int
        let action: String
        /// Position among the controls of the section that send the same action.
        let ordinal: Int
        var description: String { "section \(section) / \(action) #\(ordinal)" }
    }

    /// Every action a Settings control can send. A new action must be added here, which
    /// is where its expected effect is decided.
    static let expectedActions: Set<String> = [
        "termChanged:", "encodingChanged:", "outputConfirmedInputAnimationChanged:",
        "outputFrameThrottlingModeChanged:", "showFPSInStatusBarChanged:", "typewriterSoundChanged:",
        "scrollPersistenceChanged:", "mcpServerEnabledChanged:", "mcpServerPortChanged:",
        "aiRoomMCPServerEnabledChanged:", "aiRoomMCPServerPortChanged:", "aiRoomMCPProtocolFieldChanged:",
        "factoryResetClicked:", "chooseFontClicked:", "fontSizeFieldChanged:", "fontSizeStepperChanged:",
        "terminalForegroundColorChanged:", "terminalBackgroundColorChanged:", "terminalBackgroundOpacityChanged:",
        "memoryChanged:", "securityChanged:", "auditEnabledChanged:", "auditChanged:",
        "aiEnabledChanged:", "aiLanguageChanged:", "aiModelChanged:",
        "ioHooksEnabledChanged:", "ioHooksAddEntry:", "ioHooksResetClicked:", "ioHookFieldChanged:",
        "ioHooksRemoveByTag:",
        "addLaunchShellRow:", "removeLaunchShellRow:", "moveLaunchShellRowUp:", "moveLaunchShellRowDown:",
        "resetLaunchShellRows:"
    ]

    private func allViews(_ view: NSView?) -> [NSView] {
        guard let view else { return [] }
        return [view] + view.subviews.flatMap { allViews($0) }
    }

    private func controls(of controller: SettingsWindowController, section: Int) -> [(key: ControlKey, control: NSControl)] {
        var counts: [String: Int] = [:]
        var result: [(ControlKey, NSControl)] = []
        for case let control as NSControl in allViews(controller.window?.contentView) {
            guard let action = control.action, control.target === controller else { continue }
            let name = NSStringFromSelector(action)
            result.append((ControlKey(section: section, action: name, ordinal: counts[name, default: 0]), control))
            counts[name, default: 0] += 1
        }
        return result
    }

    private func isToggle(_ control: NSControl) -> Bool {
        guard control is NSButton, let action = control.action else { return false }
        return NSStringFromSelector(action).hasSuffix("Changed:")
    }

    private func send(_ control: NSControl) {
        XCTAssertTrue(NSApp.sendAction(control.action!, to: control.target, from: control))
    }

    /// Opens Settings on `section` with what the control needs in place: a hook row for
    /// the controls of a hook, and the switches that enable dependent controls turned on.
    private func openSettings(configURL: URL, for key: ControlKey) throws -> (SettingsWindowController, NSControl) {
        let controller = SettingsWindowController(configURL: configURL)
        controller.activeHookInstanceCount = { 1 }
        controller.debugShowSectionForTesting(index: key.section)
        func find() -> NSControl? { controls(of: controller, section: key.section).first { $0.key == key }?.control }

        if find() == nil, key.action.hasPrefix("ioHook") {
            let add = try XCTUnwrap(controls(of: controller, section: key.section).first { $0.key.action == "ioHooksAddEntry:" }?.control, "\(key)")
            if !add.isEnabled { try enableDependencies(of: add, in: controller, section: key.section) }
            let addAgain = try XCTUnwrap(controls(of: controller, section: key.section).first { $0.key.action == "ioHooksAddEntry:" }?.control, "\(key)")
            send(addAgain)
        }
        var control = try XCTUnwrap(find(), "Control not found: \(key)")
        if !control.isEnabled {
            try enableDependencies(of: control, in: controller, section: key.section)
            control = try XCTUnwrap(find(), "Control disappeared after enabling its section: \(key)")
        }
        XCTAssertTrue(control.isEnabled, "Control cannot be enabled: \(key)")
        return (controller, control)
    }

    private func enableDependencies(of control: NSControl, in controller: SettingsWindowController, section: Int) throws {
        guard let action = control.action else { return }
        let name = NSStringFromSelector(action)
        // Turn on the switches of the section one after another until the control wakes up.
        let switches = controls(of: controller, section: section).filter {
            $0.key.action.hasSuffix("EnabledChanged:") && $0.key.action != name
        }
        for candidate in switches {
            guard let toggle = controls(of: controller, section: section).first(where: { $0.key == candidate.key })?.control as? NSButton,
                  toggle.state == .off, toggle.isEnabled else { continue }
            toggle.state = .on
            send(toggle)
            let again = controls(of: controller, section: section).first { $0.control.action == action && $0.control.isEnabled }
            if again != nil { return }
        }
    }

    /// What the control shows, for comparing before and after reopening.
    private func shownValue(of control: NSControl) -> String {
        switch control {
        case let popup as NSPopUpButton: return "popup:\(popup.titleOfSelectedItem ?? "")"
        case let well as NSColorWell:
            let color = well.color.usingColorSpace(.sRGB) ?? well.color
            return String(format: "color:%.2f,%.2f,%.2f", color.redComponent, color.greenComponent, color.blueComponent)
        case let slider as NSSlider: return String(format: "slider:%.2f", slider.doubleValue)
        case let stepper as NSStepper: return "stepper:\(stepper.integerValue)"
        case let button as NSButton: return "button:\(button.state.rawValue)"
        case let field as NSTextField: return "field:\(field.stringValue)"
        default: return "unknown"
        }
    }

    /// Changes the control to a value that differs from the one it shows.
    private func change(_ control: NSControl, key: ControlKey) throws {
        switch control {
        case let popup as NSPopUpButton:
            XCTAssertGreaterThan(popup.numberOfItems, 1, "\(key)")
            popup.selectItem(at: (popup.indexOfSelectedItem + 1) % popup.numberOfItems)
        case let well as NSColorWell:
            well.color = NSColor(srgbRed: 0.25, green: 0.5, blue: 0.75, alpha: 1)
        case let slider as NSSlider:
            let middle = (slider.minValue + slider.maxValue) / 2
            slider.doubleValue = abs(slider.doubleValue - middle) < 0.01 ? slider.minValue + (slider.maxValue - slider.minValue) * 0.25 : middle
        case let stepper as NSStepper:
            stepper.doubleValue = stepper.doubleValue + stepper.increment <= stepper.maxValue
                ? stepper.doubleValue + stepper.increment : stepper.doubleValue - stepper.increment
        case let button as NSButton:
            button.state = button.state == .on ? .off : .on
        case let field as NSTextField:
            let current = field.stringValue
            if let number = Int(current) {
                field.stringValue = "\(number == 0 ? 7 : number + (key.action.contains("Port") ? 1 : number))"
            } else if key.action.contains("Port") {
                field.stringValue = "45678"
            } else if field.identifier?.rawValue == "ioHookForm_idleMs" || key.action == "memoryChanged:" || key.action == "auditChanged:" {
                field.stringValue = "64"
            } else {
                field.stringValue = current + " edited \u{65E5}\u{672C}"
            }
        default:
            XCTFail("Unhandled control type \(type(of: control)) for \(key)")
        }
    }

    // MARK: - Tests

    private func discoverKeys() throws -> [ControlKey] {
        try withTemporaryPtermConfig { configURL in
            var keys: [ControlKey] = []
            for section in 0..<SettingsWindowController.debugSectionCountForTesting {
                let controller = SettingsWindowController(configURL: configURL)
                controller.activeHookInstanceCount = { 1 }
                controller.debugShowSectionForTesting(index: section)
                var found = controls(of: controller, section: section).map(\.key)
                // The controls of a hook exist once a hook does.
                if let add = controls(of: controller, section: section).first(where: { $0.key.action == "ioHooksAddEntry:" })?.control {
                    if !add.isEnabled { try enableDependencies(of: add, in: controller, section: section) }
                    if let enabledAdd = controls(of: controller, section: section).first(where: { $0.key.action == "ioHooksAddEntry:" })?.control {
                        send(enabledAdd)
                    }
                    for key in controls(of: controller, section: section).map(\.key) where !found.contains(key) {
                        found.append(key)
                    }
                }
                keys += found
                controller.window?.close()
            }
            return keys
        }
    }

    func testSettingsOffersExactlyTheKnownOperations() throws {
        let keys = try discoverKeys()
        XCTAssertEqual(Set(keys.map(\.action)), Self.expectedActions.subtracting(["fontPanelChanged:"]),
                       "Settings sends actions this test does not know, or lost some it knows")
        XCTAssertGreaterThan(keys.count, Self.expectedActions.count)
    }

    func testEverySettingsControlPersistsAndIsShownAgain() throws {
        let pushButtons: Set<String> = [
            "factoryResetClicked:", "chooseFontClicked:", "ioHooksAddEntry:", "ioHooksResetClicked:",
            "ioHooksRemoveByTag:", "addLaunchShellRow:", "removeLaunchShellRow:", "moveLaunchShellRowUp:",
            "moveLaunchShellRowDown:", "resetLaunchShellRows:"
        ]
        for key in try discoverKeys() where !pushButtons.contains(key.action) {
            try withTemporaryPtermConfig { configURL in
                let modals = ModalScript()
                defer { modals.restore() }
                let (controller, control) = try openSettings(configURL: configURL, for: key)
                defer { controller.window?.close() }
                let configBefore = try Data(contentsOf: configURL)
                let shownBefore = shownValue(of: control)

                try change(control, key: key)
                let intended = shownValue(of: control)
                XCTAssertNotEqual(intended, shownBefore, "The test did not change the control: \(key)")
                send(control)

                let configAfter = try Data(contentsOf: configURL)
                XCTAssertNotEqual(configAfter, configBefore, "Nothing was written for \(key) (\(shownBefore) -> \(intended))")
                XCTAssertNotNil(try JSONSerialization.jsonObject(with: configAfter) as? [String: Any], "\(key)")
                XCTAssertEqual(try posixPermissions(of: configURL), 0o600, "\(key)")
                // The application reads what Settings wrote without falling over it.
                _ = PtermConfigStore.load(from: configURL)

                let (reopened, shownAgain) = try openSettings(configURL: configURL, for: key)
                defer { reopened.window?.close() }
                XCTAssertEqual(shownValue(of: shownAgain), intended, "Reopened Settings does not show what was set: \(key)")
            }
        }
    }

    func testFactoryResetAsksFirstAndRestoresDefaults() throws {
        for answer in ["Restore", "Cancel"] {
            try withTemporaryPtermConfig { configURL in
                try #"{"term":"vt100","workspaces":["Keep"],"unknown_key":1}"#.write(to: configURL, atomically: true, encoding: .utf8)
                let modals = ModalScript()
                defer { modals.restore() }
                let key = try XCTUnwrap(try discoverKeys().first { $0.action == "factoryResetClicked:" })
                let (controller, button) = try openSettings(configURL: configURL, for: key)
                defer { controller.window?.close() }
                modals.answerNextAlert(pressing: answer)
                send(button)
                XCTAssertEqual(modals.presentedAlerts, ["Restore factory defaults?"])
                let config = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: configURL)) as? [String: Any])
                XCTAssertEqual(config["term"] as? String, answer == "Restore" ? nil : "vt100", answer)
                XCTAssertEqual(config["unknown_key"] as? Int, 1, answer)
                XCTAssertEqual(config["workspaces"] as? [String], ["Keep"], answer)
            }
        }
    }

    func testChoosingAFontFromTheFontPanelPersistsIt() throws {
        try withTemporaryPtermConfig { configURL in
            let key = try XCTUnwrap(try discoverKeys().first { $0.action == "chooseFontClicked:" })
            let (controller, button) = try openSettings(configURL: configURL, for: key)
            defer {
                NSFontPanel.shared.orderOut(nil)
                controller.window?.close()
            }
            send(button)
            let manager = NSFontManager.shared
            XCTAssertTrue(manager.target === controller)
            XCTAssertEqual(NSStringFromSelector(manager.action), "fontPanelChanged:")

            // The panel reports the chosen font through the font manager.
            let chosen = try XCTUnwrap(NSFont(name: "Menlo-Regular", size: 15))
            manager.setSelectedFont(chosen, isMultiple: false)
            XCTAssertTrue(NSApp.sendAction(manager.action, to: manager.target, from: manager))
            let loaded = PtermConfigStore.load(from: configURL)
            XCTAssertNotNil(loaded.fontName)
            XCTAssertNotNil(NSFont(name: try XCTUnwrap(loaded.fontName), size: 13), "The saved font exists")
            XCTAssertNotNil(loaded.fontSize)
        }
    }

    func testLaunchShellListButtonsEditThePersistedOrder() throws {
        try withTemporaryPtermConfig { configURL in
            let defaults = PtermConfigStore.load(from: configURL).shellLaunch.launchOrder
            XCTAssertGreaterThanOrEqual(defaults.count, 2)
            let keys = try discoverKeys()
            func press(_ action: String, selectingRow row: Int? = nil) throws {
                let key = try XCTUnwrap(keys.first { $0.action == action }, action)
                let controller = SettingsWindowController(configURL: configURL)
                defer { controller.window?.close() }
                controller.debugShowSectionForTesting(index: key.section)
                if let row {
                    let table = try XCTUnwrap(allViews(controller.window?.contentView).compactMap { $0 as? NSTableView }
                        .first { $0.identifier?.rawValue == "launchShellsTable" })
                    table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
                }
                let button = try XCTUnwrap(controls(of: controller, section: key.section).first { $0.key == key }?.control, action)
                XCTAssertTrue(button.isEnabled, "\(action) with row \(String(describing: row))")
                send(button)
            }
            func order() -> [String] { PtermConfigStore.load(from: configURL).shellLaunch.launchOrder }

            try press("moveLaunchShellRowDown:", selectingRow: 0)
            XCTAssertEqual(order(), [defaults[1], defaults[0]] + defaults.dropFirst(2))
            try press("moveLaunchShellRowUp:", selectingRow: 1)
            XCTAssertEqual(order(), defaults)
            try press("removeLaunchShellRow:", selectingRow: 0)
            XCTAssertEqual(order(), Array(defaults.dropFirst()))
            try press("resetLaunchShellRows:")
            XCTAssertEqual(order(), defaults)
            let countBefore = order().count
            try press("addLaunchShellRow:")
            // A new row is an empty path until the user types one: it is not launched.
            XCTAssertEqual(order().filter { !$0.isEmpty }.count, countBefore)
        }
    }

    func testHookRowsCanBeAddedRemovedAndTheirProcessesReset() throws {
        try withTemporaryPtermConfig { configURL in
            let keys = try discoverKeys()
            let addKey = try XCTUnwrap(keys.first { $0.action == "ioHooksAddEntry:" })
            let removeKey = try XCTUnwrap(keys.first { $0.action == "ioHooksRemoveByTag:" })
            let resetKey = try XCTUnwrap(keys.first { $0.action == "ioHooksResetClicked:" })

            // openSettings adds the first hook for a control of a hook row.
            let (controller, remove) = try openSettings(configURL: configURL, for: removeKey)
            defer { controller.window?.close() }
            func rows() -> Int { controls(of: controller, section: removeKey.section).filter { $0.key.action == "ioHooksRemoveByTag:" }.count }
            XCTAssertEqual(rows(), 1)
            let add = try XCTUnwrap(controls(of: controller, section: addKey.section).first { $0.key == addKey }?.control)
            send(add)
            XCTAssertEqual(rows(), 2)
            _ = remove
            let firstRemove = try XCTUnwrap(controls(of: controller, section: removeKey.section).first { $0.key == removeKey }?.control)
            send(firstRemove)
            XCTAssertEqual(rows(), 1)

            // Resetting is offered while hooks are enabled and their processes run.
            let enableKey = try XCTUnwrap(keys.first { $0.action == "ioHooksEnabledChanged:" })
            let disabledReset = try XCTUnwrap(controls(of: controller, section: resetKey.section).first { $0.key == resetKey }?.control)
            XCTAssertFalse(disabledReset.isEnabled, "Hooks are disabled")
            let enable = try XCTUnwrap(controls(of: controller, section: enableKey.section).first { $0.key == enableKey }?.control as? NSButton)
            XCTAssertEqual(enable.state, .off)
            enable.state = .on
            send(enable)

            let resets = NSLock()
            var resetCount = 0
            controller.onResetHookProcesses = {
                resets.lock()
                resetCount += 1
                resets.unlock()
            }
            let reset = try XCTUnwrap(controls(of: controller, section: resetKey.section).first { $0.key == resetKey }?.control as? NSButton)
            XCTAssertTrue(reset.isEnabled, "Hook processes are running")
            send(reset)
            XCTAssertFalse(reset.isEnabled, "A reset under way cannot be started again")
            let deadline = Date().addingTimeInterval(5)
            while reset.title != "Reset Hook Processes" && Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
            resets.lock()
            XCTAssertEqual(resetCount, 1)
            resets.unlock()
            XCTAssertEqual(reset.title, "Reset Hook Processes")
            XCTAssertTrue(reset.isEnabled)
            _ = PtermConfigStore.load(from: configURL)
        }
    }
}
