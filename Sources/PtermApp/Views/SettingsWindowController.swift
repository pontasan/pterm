import AppKit

// MARK: - Flipped container for top-left origin layout

private class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

private final class SettingsContentView: FlippedView {
    var sidebarWidth: CGFloat = 160
    var sidebarScroll: NSScrollView?
    var separator: NSBox?
    var contentScroll: NSScrollView?

    override func resizeSubviews(withOldSize oldSize: NSSize) {
        super.resizeSubviews(withOldSize: oldSize)
        let b = bounds
        sidebarScroll?.frame = NSRect(x: 0, y: 0, width: sidebarWidth, height: b.height)
        separator?.frame = NSRect(x: sidebarWidth, y: 0, width: 1, height: b.height)
        contentScroll?.frame = NSRect(x: sidebarWidth + 1, y: 0, width: b.width - sidebarWidth - 1, height: b.height)
    }
}

// MARK: - Settings Window Controller

final class SettingsWindowController: NSWindowController, NSWindowDelegate, NSTextFieldDelegate {
    private let settingsLabelColumnWidth: CGFloat = 160
    private let settingsControlSpacing: CGFloat = 8
    private enum Section: Int, CaseIterable {
        case general = 0
        case appearance
        case memory
        case security
        case audit
        case ai

        var title: String {
            switch self {
            case .general: return "General"
            case .appearance: return "Appearance"
            case .memory: return "Memory"
            case .security: return "Security"
            case .audit: return "Audit"
            case .ai: return "AI"
            }
        }

        var iconName: String {
            switch self {
            case .general: return "gearshape"
            case .appearance: return "textformat"
            case .memory: return "memorychip"
            case .security: return "lock.shield"
            case .audit: return "doc.text.magnifyingglass"
            case .ai: return "brain"
            }
        }
    }

    private let sidebarWidth: CGFloat = 160
    private let contentPadding: CGFloat = 24
    private var sidebarTableView: NSTableView!
    private var contentScroll: NSScrollView!
    private var currentSection: Section = .general
    private var configData: [String: Any] = [:]
    private let configURL: URL
    var onClose: (() -> Void)?

    // Control references
    private var termPopup: NSPopUpButton?
    private var launchShellsTableView: NSTableView?
    private var launchShellsValues: [String] = []
    private var encodingPopup: NSPopUpButton?
    private var outputConfirmedInputAnimationCheck: NSButton?
    private var outputFrameThrottlingPopup: NSPopUpButton?
    private var showFPSInStatusBarCheck: NSButton?
    private var typewriterSoundCheck: NSButton?
    private var scrollPersistenceCheck: NSButton?
    private var mcpServerEnabledCheck: NSButton?
    private var mcpServerPortField: NSTextField?
    private var aiRoomMCPServerEnabledCheck: NSButton?
    private var aiRoomMCPServerPortField: NSTextField?
    private var aiRoomMCPResponseInstructionField: NSTextField?
    private var aiRoomMCPBeginMarkerField: NSTextField?
    private var aiRoomMCPEndMarkerField: NSTextField?
    private var aiRoomMCPReturnPrefixField: NSTextField?
    private var fontNameLabel: NSTextField?
    private var fontSizeStepper: NSStepper?
    private var fontSizeField: NSTextField?
    private var selectedFontName: String?
    private var selectedFontSize: Double?
    private var terminalForegroundWell: NSColorWell?
    private var terminalForegroundHexLabel: NSTextField?
    private var terminalBackgroundWell: NSColorWell?
    private var terminalBackgroundHexLabel: NSTextField?
    private var terminalBackgroundOpacitySlider: NSSlider?
    private var terminalBackgroundOpacityValueLabel: NSTextField?
    private var memoryMaxField: NSTextField?
    private var memoryInitialField: NSTextField?
    private var osc52Check: NSButton?
    private var pasteConfirmCheck: NSButton?
    private var mouseRestrictCheck: NSButton?
    private var windowResizeCheck: NSButton?
    private var auditEnabledCheck: NSButton?
    private var retentionField: NSTextField?
    private var encryptCheck: NSButton?
    private var factoryResetButton: NSButton?
    private var aiEnabledCheck: NSButton?
    private var aiLanguagePopup: NSPopUpButton?
    private var aiModelPopup: NSPopUpButton?

    // I/O Hooks controls
    private var ioHooksEnabledCheck: NSButton?
    private var ioHooksEntries: [[String: Any]] = []
    private var ioHooksResetButton: NSButton?

    /// Called when the user clicks "Reset Hook Processes".
    /// The AppDelegate sets this to call TerminalManager.resetAllHookProcesses().
    var onResetHookProcesses: (() -> Void)?

    /// Returns the number of active hook instances (for enabling/disabling the reset button).
    var activeHookInstanceCount: (() -> Int)?

    init(configURL: URL = PtermDirectories.config) {
        self.configURL = configURL
        let contentRect = NSRect(x: 0, y: 0, width: 640, height: 480)
        let styleMask: NSWindow.StyleMask = [.titled, .closable, .resizable, .miniaturizable]
        let window = NSWindow(contentRect: contentRect, styleMask: styleMask,
                              backing: .buffered, defer: false)
        window.title = "Settings"
        window.minSize = NSSize(width: 540, height: 400)
        window.isReleasedWhenClosed = false
        window.center()
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = NSColor(calibratedWhite: 0.13, alpha: 1)

        super.init(window: window)
        window.delegate = self

        loadConfigData()
        setupUI()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) not implemented")
    }

    static var debugSectionCountForTesting: Int { Section.allCases.count }

    /// Shows a section as selecting it in the sidebar does.
    func debugShowSectionForTesting(index: Int) {
        guard let section = Section(rawValue: index) else {
            preconditionFailure("No settings section \(index)")
        }
        currentSection = section
        showContentForSection(section)
    }

    func showWindow() {
        loadConfigData()
        showContentForSection(currentSection)
        window?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        onClose?()
    }

    // MARK: - Config I/O

    private func loadConfigData() {
        guard let data = try? Data(contentsOf: configURL),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            configData = [:]
            return
        }
        configData = json
    }

    private func saveConfigData() throws {
        let data = try JSONSerialization.data(withJSONObject: configData,
                                              options: [.prettyPrinted, .sortedKeys])
        try AtomicFileWriter.write(data, to: configURL, permissions: 0o600)
    }

    private func commitConfigChange() {
        do {
            try saveConfigData()
        } catch {
            loadConfigData()
            showContentForSection(currentSection)
            ModalPresenter.run(NSAlert(error: error))
        }
    }

    func resetToFactoryDefaults() {
        configData = Self.factoryResetConfigData(configData)
        commitConfigChange()
        showContentForSection(currentSection)
    }

    private static func factoryResetConfigData(_ configData: [String: Any]) -> [String: Any] {
        var reset = configData
        reset.removeValue(forKey: "term")
        reset.removeValue(forKey: "text_encoding")
        reset.removeValue(forKey: "memory_max")
        reset.removeValue(forKey: "memory_initial")
        reset.removeValue(forKey: "font")
        reset.removeValue(forKey: "font_name")
        reset.removeValue(forKey: "font_size")

        func resetSection(_ key: String, removing managedKeys: Set<String>) {
            guard var section = reset[key] as? [String: Any] else { return }
            for managedKey in managedKeys {
                section.removeValue(forKey: managedKey)
            }
            if section.isEmpty {
                reset.removeValue(forKey: key)
            } else {
                reset[key] = section
            }
        }

        resetSection("session", removing: ["scroll_buffer_persistence"])
        resetSection("shells", removing: ["launch_order"])
        resetSection("text_interaction", removing: ["output_confirmed_input_animation", "output_frame_throttling_mode", "output_frame_throttling_enabled", "show_fps_in_status_bar", "typewriter_sound_enabled"])
        resetSection("appearance", removing: [
            "terminal_foreground_color",
            "terminal_background_color",
            "terminal_background_opacity"
        ])
        resetSection("security", removing: [
            "osc52_clipboard_read",
            "paste_confirmation",
            "mouse_report_restrict_alternate_screen",
            "allow_window_resize_sequence"
        ])
        resetSection("mcp_server", removing: [
            "enabled",
            "port"
        ])
        resetSection("audit", removing: [
            "enabled",
            "retention_days",
            "encryption"
        ])
        resetSection("ai", removing: [
            "enabled",
            "language",
            "model"
        ])

        reset.removeValue(forKey: "io_hooks_enabled")
        reset.removeValue(forKey: "io_hooks")

        return reset
    }

    // MARK: - UI Setup

    private func setupUI() {
        guard let window else { return }
        let bounds = window.contentView!.bounds

        let root = SettingsContentView(frame: bounds)
        root.autoresizingMask = [.width, .height]
        root.sidebarWidth = sidebarWidth
        window.contentView = root

        // Sidebar
        let sidebarScroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: sidebarWidth, height: bounds.height))
        sidebarScroll.autoresizingMask = [.height]
        sidebarScroll.hasVerticalScroller = true
        sidebarScroll.drawsBackground = false
        sidebarScroll.borderType = .noBorder

        let tableView = NSTableView()
        tableView.headerView = nil
        tableView.backgroundColor = .clear
        tableView.rowHeight = 32
        tableView.intercellSpacing = NSSize(width: 0, height: 2)
        tableView.selectionHighlightStyle = .regular
        tableView.style = .plain

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("section"))
        column.width = sidebarWidth - 4
        tableView.addTableColumn(column)
        tableView.dataSource = self

        sidebarScroll.documentView = tableView
        sidebarTableView = tableView
        root.addSubview(sidebarScroll)
        root.sidebarScroll = sidebarScroll

        // Separator
        let separator = NSBox(frame: NSRect(x: sidebarWidth, y: 0, width: 1, height: bounds.height))
        separator.autoresizingMask = [.height]
        separator.boxType = .separator
        root.addSubview(separator)
        root.separator = separator

        // Content scroll view
        let contentX = sidebarWidth + 1
        let scrollView = NSScrollView(frame: NSRect(x: contentX, y: 0,
                                                     width: bounds.width - contentX, height: bounds.height))
        scrollView.autoresizingMask = [.width, .height]
        scrollView.hasVerticalScroller = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.autohidesScrollers = true
        root.addSubview(scrollView)
        contentScroll = scrollView
        root.contentScroll = scrollView

        sidebarTableView.reloadData()
        sidebarTableView.selectRowIndexes(IndexSet(integer: currentSection.rawValue), byExtendingSelection: false)
        sidebarTableView.delegate = self
        showContentForSection(currentSection)
    }

    private func endActiveEditingIfNeeded() {
        guard let window else { return }
        window.endEditing(for: nil)
        if let textView = window.firstResponder as? NSTextView, textView.isFieldEditor {
            window.makeFirstResponder(nil)
        }
    }

    private func showContentForSection(_ section: Section) {
        endActiveEditingIfNeeded()
        currentSection = section

        let documentView = FlippedView()
        let contentWidth: CGFloat = 400
        var y: CGFloat = contentPadding

        func addView(_ view: NSView, height: CGFloat) {
            view.frame = NSRect(x: contentPadding, y: y, width: contentWidth, height: height)
            documentView.addSubview(view)
            y += height
        }

        func addSpacing(_ h: CGFloat) {
            y += h
        }

        switch section {
        case .general: buildGeneral(addView: addView, addSpacing: addSpacing, width: contentWidth)
        case .appearance: buildAppearance(addView: addView, addSpacing: addSpacing, width: contentWidth)
        case .memory: buildMemory(addView: addView, addSpacing: addSpacing, width: contentWidth)
        case .security: buildSecurity(addView: addView, addSpacing: addSpacing, width: contentWidth)
        case .audit: buildAudit(addView: addView, addSpacing: addSpacing, width: contentWidth)
        case .ai: buildAI(addView: addView, addSpacing: addSpacing, width: contentWidth)
        }

        y += contentPadding
        let scrollWidth = contentScroll.bounds.width
        documentView.frame = NSRect(x: 0, y: 0,
                                     width: max(scrollWidth, contentWidth + contentPadding * 2),
                                     height: y)
        contentScroll.documentView = documentView
    }

    // MARK: - Section: General

    private func buildGeneral(addView: (NSView, CGFloat) -> Void, addSpacing: (CGFloat) -> Void, width: CGFloat) {
        addView(makeSectionTitle("General"), 28)
        addSpacing(12)

        let termValues = ["xterm-256color", "xterm", "vt100"]
        let currentTerm = stringValue("term") ?? "xterm-256color"
        let (termRow, popup) = makePopupRow(label: "TERM:", values: termValues,
                                             current: currentTerm, width: width)
        popup.target = self
        popup.action = #selector(termChanged(_:))
        termPopup = popup
        addView(termRow, 28)
        addSpacing(12)

        let currentShells = configuredLaunchShells()
        launchShellsValues = currentShells
        let shellRow = makeLaunchShellsEditor(width: width)
        addView(shellRow, 148)
        addSpacing(4)
        addView(
            makeDescriptionLabel(
                "New terminals try shells in this order. Edit paths directly, then move rows up or down.",
                width: width
            ),
            28
        )
        addSpacing(12)

        let encDisplay = ["UTF-8", "UTF-16", "UTF-16LE", "UTF-16BE"]
        let encConfig = ["utf-8", "utf-16", "utf-16le", "utf-16be"]
        let currentEnc = stringValue("text_encoding") ?? "utf-8"
        let encIndex = encConfig.firstIndex(of: currentEnc) ?? 0
        let (encRow, encPopup) = makePopupRow(label: "Text Encoding:", values: encDisplay,
                                               current: encDisplay[encIndex], width: width)
        encPopup.target = self
        encPopup.action = #selector(encodingChanged(_:))
        encodingPopup = encPopup
        addView(encRow, 28)
        addSpacing(12)

        let textInteraction = configData["text_interaction"] as? [String: Any]
        let outputConfirmedInputAnimation = (textInteraction?["output_confirmed_input_animation"] as? Bool) ?? TextInteractionConfiguration.default.outputConfirmedInputAnimation
        let outputConfirmedCheck = makeCheckbox(
            "Output-confirm input animations",
            checked: outputConfirmedInputAnimation
        )
        outputConfirmedCheck.target = self
        outputConfirmedCheck.action = #selector(outputConfirmedInputAnimationChanged(_:))
        outputConfirmedInputAnimationCheck = outputConfirmedCheck
        addView(outputConfirmedCheck, 22)
        addSpacing(2)
        addView(
            makeDescriptionLabel(
                "When enabled, input and delete animations start only after matching PTY output confirms the visible result.",
                width: width
            ),
            28
        )
        addSpacing(12)

        let throttlingDisplayValues = ["Aggressive", "Balanced", "Continuous"]
        let throttlingConfigValues = ["aggressive", "balanced", "continuous"]
        let configuredThrottlingMode = ((textInteraction?["output_frame_throttling_mode"] as? String).flatMap(OutputFrameThrottlingMode.init(configuredValue:)))
            ?? (((textInteraction?["output_frame_throttling_enabled"] as? Bool) == false) ? .continuous : TextInteractionConfiguration.default.outputFrameThrottlingMode)
        let throttlingIndex = throttlingConfigValues.firstIndex(of: configuredThrottlingMode.configuredValue) ?? 1
        let (throttlingRow, throttlingPopup) = makePopupRow(
            label: "Heavy Output Redraw:",
            values: throttlingDisplayValues,
            current: throttlingDisplayValues[throttlingIndex],
            width: width
        )
        throttlingPopup.target = self
        throttlingPopup.action = #selector(outputFrameThrottlingModeChanged(_:))
        outputFrameThrottlingPopup = throttlingPopup
        addView(throttlingRow, 28)
        addView(
            makeDescriptionLabel(
                "Aggressive visibly batches heavy output, Balanced keeps throughput-friendly coalescing, and Continuous favors smoother scrolling.",
                width: width
            ),
            28
        )
        addSpacing(12)

        let showFPSInStatusBar = (textInteraction?["show_fps_in_status_bar"] as? Bool) ?? TextInteractionConfiguration.default.showFPSInStatusBar
        let showFPSCheckbox = makeCheckbox(
            "Show FPS in status bar",
            checked: showFPSInStatusBar
        )
        showFPSCheckbox.target = self
        showFPSCheckbox.action = #selector(showFPSInStatusBarChanged(_:))
        showFPSInStatusBarCheck = showFPSCheckbox
        addView(showFPSCheckbox, 22)
        addSpacing(2)
        addView(
            makeDescriptionLabel(
                "Display the current app render FPS in the bottom-right status bar for visual verification.",
                width: width
            ),
            28
        )
        addSpacing(12)

        let typewriterSoundEnabled = (textInteraction?["typewriter_sound_enabled"] as? Bool) ?? TextInteractionConfiguration.default.typewriterSoundEnabled
        let typewriterSoundCheckbox = makeCheckbox(
            "Simulate typewriter keystroke sounds",
            checked: typewriterSoundEnabled
        )
        typewriterSoundCheckbox.target = self
        typewriterSoundCheckbox.action = #selector(typewriterSoundChanged(_:))
        typewriterSoundCheck = typewriterSoundCheckbox
        addView(typewriterSoundCheckbox, 22)
        addSpacing(2)
        addView(
            makeDescriptionLabel(
                "Simulate mechanical typewriter keystroke sounds whenever terminal input is committed.",
                width: width
            ),
            28
        )
        addSpacing(16)

        let session = configData["session"] as? [String: Any]
        let persistence = (session?["scroll_buffer_persistence"] as? Bool) ?? false
        let check = makeCheckbox("Persist scroll buffer across sessions", checked: persistence)
        check.target = self
        check.action = #selector(scrollPersistenceChanged(_:))
        scrollPersistenceCheck = check
        addView(check, 22)
        addSpacing(16)

        let mcpSection = (configData["mcp_server"] as? [String: Any]) ?? [:]
        let mcpEnabled = (mcpSection["enabled"] as? Bool) ?? MCPServerConfiguration.default.enabled
        let mcpEnabledCheck = makeCheckbox("Enable local MCP server", checked: mcpEnabled)
        mcpEnabledCheck.target = self
        mcpEnabledCheck.action = #selector(mcpServerEnabledChanged(_:))
        mcpServerEnabledCheck = mcpEnabledCheck
        addView(mcpEnabledCheck, 22)
        addSpacing(12)

        let mcpPort = MCPServerConfiguration.normalizedPort(intVal(mcpSection["port"]) ?? MCPServerConfiguration.default.port)
        let (mcpPortRow, mcpPortField) = makeTextFieldRow(
            label: "MCP Port:",
            value: "\(mcpPort)",
            width: width
        )
        mcpPortField.identifier = NSUserInterfaceItemIdentifier("mcpServerPortField")
        mcpPortField.target = self
        mcpPortField.action = #selector(mcpServerPortChanged(_:))
        mcpPortField.isEnabled = mcpEnabled
        self.mcpServerPortField = mcpPortField
        addView(mcpPortRow, 28)
        addSpacing(4)
        addView(
            makeDescriptionLabel(
                "Local-only TCP MCP endpoint for LLM automation. Default: \(MCPServerConfiguration.defaultPort).",
                width: width
            ),
            28
        )
        addSpacing(20)

        let aiRoomMCPSection = (configData["ai_room_mcp_server"] as? [String: Any]) ?? [:]
        let aiRoomMCPEnabled = (aiRoomMCPSection["enabled"] as? Bool)
            ?? AIRoomMCPServerConfiguration.default.enabled
        let aiRoomMCPEnabledCheck = makeCheckbox("Enable AI Room MCP server", checked: aiRoomMCPEnabled)
        aiRoomMCPEnabledCheck.target = self
        aiRoomMCPEnabledCheck.action = #selector(aiRoomMCPServerEnabledChanged(_:))
        aiRoomMCPServerEnabledCheck = aiRoomMCPEnabledCheck
        addView(aiRoomMCPEnabledCheck, 22)
        addSpacing(12)

        let aiRoomMCPPort = MCPServerConfiguration.normalizedPort(
            intVal(aiRoomMCPSection["port"]) ?? AIRoomMCPServerConfiguration.default.port
        )
        let (aiRoomMCPPortRow, aiRoomMCPPortField) = makeTextFieldRow(
            label: "AI Room MCP Port:",
            value: "\(aiRoomMCPPort)",
            width: width
        )
        aiRoomMCPPortField.target = self
        aiRoomMCPPortField.action = #selector(aiRoomMCPServerPortChanged(_:))
        aiRoomMCPPortField.isEnabled = aiRoomMCPEnabled
        aiRoomMCPServerPortField = aiRoomMCPPortField
        addView(aiRoomMCPPortRow, 28)
        addSpacing(4)
        addView(
            makeDescriptionLabel(
                "Room-scoped MCP endpoint for AI-to-AI terminal requests. Default: \(AIRoomMCPServerConfiguration.defaultPort).",
                width: width
            ),
            28
        )
        addSpacing(8)

        let defaults = AIRoomMCPProtocolConfiguration.default
        let (instructionRow, instructionField) = makeTextFieldRow(
            label: "AI Response Instruction:",
            value: (aiRoomMCPSection["response_instruction_prompt"] as? String)
                ?? defaults.responseInstructionPrompt,
            width: width
        )
        instructionField.target = self
        instructionField.action = #selector(aiRoomMCPProtocolFieldChanged(_:))
        instructionField.isEnabled = aiRoomMCPEnabled
        aiRoomMCPResponseInstructionField = instructionField
        addView(instructionRow, 28)
        addSpacing(8)

        let (beginMarkerRow, beginMarkerField) = makeTextFieldRow(
            label: "Begin Marker:",
            value: (aiRoomMCPSection["begin_marker"] as? String) ?? defaults.beginMarker,
            width: width
        )
        beginMarkerField.target = self
        beginMarkerField.action = #selector(aiRoomMCPProtocolFieldChanged(_:))
        beginMarkerField.isEnabled = aiRoomMCPEnabled
        aiRoomMCPBeginMarkerField = beginMarkerField
        addView(beginMarkerRow, 28)
        addSpacing(8)

        let (endMarkerRow, endMarkerField) = makeTextFieldRow(
            label: "End Marker:",
            value: (aiRoomMCPSection["end_marker"] as? String) ?? defaults.endMarker,
            width: width
        )
        endMarkerField.target = self
        endMarkerField.action = #selector(aiRoomMCPProtocolFieldChanged(_:))
        endMarkerField.isEnabled = aiRoomMCPEnabled
        aiRoomMCPEndMarkerField = endMarkerField
        addView(endMarkerRow, 28)
        addSpacing(8)

        let (returnPrefixRow, returnPrefixField) = makeTextFieldRow(
            label: "Return Prefix:",
            value: (aiRoomMCPSection["return_prefix_prompt"] as? String)
                ?? defaults.returnPrefixPrompt,
            width: width
        )
        returnPrefixField.target = self
        returnPrefixField.action = #selector(aiRoomMCPProtocolFieldChanged(_:))
        returnPrefixField.isEnabled = aiRoomMCPEnabled
        aiRoomMCPReturnPrefixField = returnPrefixField
        addView(returnPrefixRow, 28)
        addSpacing(20)

        let resetButton = NSButton(title: "Restore Defaults…", target: self, action: #selector(factoryResetClicked(_:)))
        resetButton.bezelStyle = .rounded
        resetButton.contentTintColor = NSColor.systemRed
        resetButton.identifier = NSUserInterfaceItemIdentifier("factoryResetButton")
        resetButton.frame = NSRect(x: 0, y: 0, width: 140, height: 28)
        factoryResetButton = resetButton
        addView(resetButton, 28)
        addSpacing(6)
        addView(
            makeDescriptionLabel(
                "Resets Settings-managed values to factory defaults while preserving workspaces and unknown config keys.",
                width: width
            ),
            32
        )
    }

    // MARK: - Section: Appearance

    private func buildAppearance(addView: (NSView, CGFloat) -> Void, addSpacing: (CGFloat) -> Void, width: CGFloat) {
        let font = configData["font"] as? [String: Any]
        let currentName = (font?["name"] as? String)
            ?? (configData["font_name"] as? String)
            ?? NSFont.monospacedSystemFont(ofSize: 11, weight: .regular).fontName
        let currentSize = doubleVal(font?["size"])
            ?? doubleVal(configData["font_size"])
            ?? 11.0
        selectedFontName = currentName
        selectedFontSize = currentSize

        addView(makeSectionTitle("Appearance"), 28)
        addSpacing(12)

        // Font row
        let fontRow = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 28))
        let fLabel = makeLabel("Font:")
        fLabel.frame = NSRect(x: 0, y: 4, width: 120, height: 20)
        fontRow.addSubview(fLabel)

        let nameLabel = makeLabel("\(currentName) — \(Int(currentSize))pt")
        nameLabel.frame = NSRect(x: 124, y: 4, width: width - 204, height: 20)
        nameLabel.lineBreakMode = .byTruncatingTail
        fontRow.addSubview(nameLabel)
        fontNameLabel = nameLabel

        let chooseBtn = NSButton(title: "Select\u{2026}", target: self, action: #selector(chooseFontClicked(_:)))
        chooseBtn.bezelStyle = .rounded
        chooseBtn.frame = NSRect(x: width - 76, y: 0, width: 76, height: 28)
        fontRow.addSubview(chooseBtn)
        addView(fontRow, 28)
        addSpacing(12)

        // Font size row
        let sizeRow = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 28))
        let sLabel = makeLabel("Font Size:")
        sLabel.frame = NSRect(x: 0, y: 4, width: 120, height: 20)
        sizeRow.addSubview(sLabel)

        let sizeField = NSTextField()
        sizeField.stringValue = "\(Int(currentSize))"
        sizeField.isEditable = true
        sizeField.isBordered = true
        sizeField.backgroundColor = NSColor(calibratedWhite: 0.2, alpha: 1)
        sizeField.textColor = .white
        sizeField.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        sizeField.frame = NSRect(x: 124, y: 2, width: 50, height: 24)
        sizeField.target = self
        sizeField.action = #selector(fontSizeFieldChanged(_:))
        sizeRow.addSubview(sizeField)
        fontSizeField = sizeField

        let stepper = NSStepper()
        stepper.minValue = 8
        stepper.maxValue = 72
        stepper.increment = 1
        stepper.integerValue = Int(currentSize)
        stepper.target = self
        stepper.action = #selector(fontSizeStepperChanged(_:))
        stepper.frame = NSRect(x: 180, y: 2, width: 19, height: 24)
        sizeRow.addSubview(stepper)
        fontSizeStepper = stepper

        let ptHint = makeLabel("pt (8–72)")
        ptHint.textColor = NSColor(calibratedWhite: 0.5, alpha: 1)
        ptHint.frame = NSRect(x: 206, y: 4, width: 80, height: 20)
        sizeRow.addSubview(ptHint)
        addView(sizeRow, 28)
        addSpacing(16)

        let appearance = (configData["appearance"] as? [String: Any]) ?? [:]
        let foreground = RGBColor(
            hexString: (appearance["terminal_foreground_color"] as? String) ?? RGBColor.defaultTerminalForeground.hexString
        ) ?? .defaultTerminalForeground
        let background = RGBColor(
            hexString: (appearance["terminal_background_color"] as? String) ?? RGBColor.defaultTerminalBackground.hexString
        ) ?? .defaultTerminalBackground
        let opacity = min(
            1.0,
            max(0.0, doubleVal(appearance["terminal_background_opacity"]) ?? TerminalAppearanceConfiguration.default.backgroundOpacity)
        )

        let (foregroundRow, foregroundWell, foregroundHexLabel) = makeColorWellRow(
            label: "Terminal Foreground:",
            color: nsColor(for: foreground),
            hexValue: foreground.hexString,
            width: width
        )
        foregroundWell.identifier = NSUserInterfaceItemIdentifier("terminalForegroundColorWell")
        foregroundWell.target = self
        foregroundWell.action = #selector(terminalForegroundColorChanged(_:))
        terminalForegroundWell = foregroundWell
        terminalForegroundHexLabel = foregroundHexLabel
        addView(foregroundRow, 28)
        addSpacing(12)

        let (backgroundRow, backgroundWell, backgroundHexLabel) = makeColorWellRow(
            label: "Terminal Background:",
            color: nsColor(for: background),
            hexValue: background.hexString,
            width: width
        )
        backgroundWell.identifier = NSUserInterfaceItemIdentifier("terminalBackgroundColorWell")
        backgroundWell.target = self
        backgroundWell.action = #selector(terminalBackgroundColorChanged(_:))
        terminalBackgroundWell = backgroundWell
        terminalBackgroundHexLabel = backgroundHexLabel
        addView(backgroundRow, 28)
        addSpacing(12)

        let (opacityRow, opacitySlider, opacityValueLabel) = makeSliderRow(
            label: "Background Opacity:",
            value: opacity,
            width: width
        )
        opacitySlider.identifier = NSUserInterfaceItemIdentifier("terminalBackgroundOpacitySlider")
        opacitySlider.target = self
        opacitySlider.action = #selector(terminalBackgroundOpacityChanged(_:))
        terminalBackgroundOpacitySlider = opacitySlider
        terminalBackgroundOpacityValueLabel = opacityValueLabel
        terminalBackgroundOpacityValueLabel?.stringValue = opacityPercentString(opacity)
        addView(opacityRow, 28)
        addSpacing(8)
        addView(
            makeDescriptionLabel(
                "Lower opacity softens the terminal background. Integrated view may still use the macOS window material.",
                width: width
            ),
            18
        )
    }

    // MARK: - Section: Memory

    private func buildMemory(addView: (NSView, CGFloat) -> Void, addSpacing: (CGFloat) -> Void, width: CGFloat) {
        addView(makeSectionTitle("Memory"), 28)
        addSpacing(8)
        addView(makeDescriptionLabel("Memory settings apply to newly created terminals only.", width: width), 18)
        addSpacing(12)

        let currentMax = intVal(configData["memory_max"]) ?? (64 * 1024 * 1024)
        let currentInitial = intVal(configData["memory_initial"]) ?? (4 * 1024 * 1024)

        let (maxRow, maxField) = makeTextFieldRow(label: "Max Scrollback (MB):",
                                                   value: "\(currentMax / (1024 * 1024))", width: width)
        maxField.target = self
        maxField.action = #selector(memoryChanged(_:))
        memoryMaxField = maxField
        addView(maxRow, 28)
        addSpacing(12)

        let (initRow, initField) = makeTextFieldRow(label: "Initial Scrollback (MB):",
                                                     value: "\(currentInitial / (1024 * 1024))", width: width)
        initField.target = self
        initField.action = #selector(memoryChanged(_:))
        memoryInitialField = initField
        addView(initRow, 28)
        addSpacing(8)
        addView(makeDescriptionLabel("Minimum: 1 MB. Initial must not exceed max.", width: width), 18)
    }

    // MARK: - Section: Security

    private func buildSecurity(addView: (NSView, CGFloat) -> Void, addSpacing: (CGFloat) -> Void, width: CGFloat) {
        addView(makeSectionTitle("Security"), 28)
        addSpacing(12)

        let sec = configData["security"] as? [String: Any]

        let osc52 = makeCheckbox("Allow OSC 52 clipboard read",
                                 checked: (sec?["osc52_clipboard_read"] as? Bool) ?? false)
        osc52.target = self
        osc52.action = #selector(securityChanged(_:))
        osc52Check = osc52
        addView(osc52, 22)
        addSpacing(2)
        addView(makeDescriptionLabel("Allow terminal programs to read clipboard contents via escape sequences.", width: width), 16)
        addSpacing(12)

        let paste = makeCheckbox("Paste confirmation for multiline text",
                                 checked: (sec?["paste_confirmation"] as? Bool) ?? true)
        paste.target = self
        paste.action = #selector(securityChanged(_:))
        pasteConfirmCheck = paste
        addView(paste, 22)
        addSpacing(2)
        addView(makeDescriptionLabel("Show a confirmation dialog before pasting multiline content.", width: width), 16)
        addSpacing(12)

        let mouse = makeCheckbox("Restrict mouse reporting to alternate screen",
                                 checked: (sec?["mouse_report_restrict_alternate_screen"] as? Bool) ?? true)
        mouse.target = self
        mouse.action = #selector(securityChanged(_:))
        mouseRestrictCheck = mouse
        addView(mouse, 22)
        addSpacing(2)
        addView(makeDescriptionLabel("Only report mouse events when the terminal is in alternate screen mode.", width: width), 16)
        addSpacing(12)

        let winResize = makeCheckbox("Allow window resize sequences",
                                     checked: (sec?["allow_window_resize_sequence"] as? Bool) ?? false)
        winResize.target = self
        winResize.action = #selector(securityChanged(_:))
        windowResizeCheck = winResize
        addView(winResize, 22)
        addSpacing(2)
        addView(makeDescriptionLabel("Allow terminal programs to resize the window via escape sequences.", width: width), 16)
    }

    // MARK: - Section: Audit

    private func buildAudit(addView: (NSView, CGFloat) -> Void, addSpacing: (CGFloat) -> Void, width: CGFloat) {
        addView(makeSectionTitle("Audit"), 28)
        addSpacing(12)

        let audit = configData["audit"] as? [String: Any]
        let enabled = (audit?["enabled"] as? Bool) ?? false

        let enableCheck = makeCheckbox("Enable audit logging", checked: enabled)
        enableCheck.target = self
        enableCheck.action = #selector(auditEnabledChanged(_:))
        auditEnabledCheck = enableCheck
        addView(enableCheck, 22)
        addSpacing(12)

        let retentionDays = audit?["retention_days"] as? Int
        let (retRow, retField) = makeTextFieldRow(label: "Retention (days):",
                                                   value: retentionDays.map { "\($0)" } ?? "30", width: width)
        retField.isEnabled = enabled
        retField.target = self
        retField.action = #selector(auditChanged(_:))
        retentionField = retField
        addView(retRow, 28)
        addSpacing(2)
        addView(makeDescriptionLabel("Leave empty to keep logs indefinitely.", width: width), 16)
        addSpacing(12)

        let encrypt = makeCheckbox("Encrypt audit logs",
                                   checked: (audit?["encryption"] as? Bool) ?? false)
        encrypt.isEnabled = enabled
        encrypt.target = self
        encrypt.action = #selector(auditChanged(_:))
        encryptCheck = encrypt
        addView(encrypt, 22)
    }

    // MARK: - Section: AI

    private static let sortedLocaleIdentifiers: [(identifier: String, displayName: String)] = {
        // Matches the exact language list from macOS System Settings
        // (derived from System Settings.app/Contents/Resources/*.lproj).
        let languages = [
            "ar", "ca", "cs", "da", "de", "el",
            "en", "en_AU", "en_GB",
            "es", "es_419", "fi", "fr", "fr_CA",
            "he", "hi", "hr", "hu", "id", "it", "ja", "ko", "ms",
            "nl", "no", "pl", "pt_BR", "pt_PT",
            "ro", "ru", "sk", "sl", "sv", "th", "tr", "uk", "vi",
            "zh_CN", "zh_HK", "zh_TW"
        ]
        let englishLocale = NSLocale(localeIdentifier: "en_US")
        var entries: [(identifier: String, displayName: String)] = languages.map { id in
            let selfLocale = NSLocale(localeIdentifier: id)
            let selfName = selfLocale.displayName(forKey: .identifier, value: id) ?? id
            let engName = englishLocale.displayName(forKey: .identifier, value: id) ?? id
            let display = (selfName == engName) ? engName : "\(selfName) (\(engName))"
            return (identifier: id, displayName: display)
        }
        entries.sort { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
        return entries
    }()

    private func buildAI(addView: (NSView, CGFloat) -> Void, addSpacing: (CGFloat) -> Void, width: CGFloat) {
        addView(makeSectionTitle("AI"), 28)
        addSpacing(12)

        let aiSection = (configData["ai"] as? [String: Any]) ?? [:]
        let enabled = (aiSection["enabled"] as? Bool) ?? AIConfiguration.default.enabled

        let enabledCheck = makeCheckbox("Enable AI features", checked: enabled)
        enabledCheck.target = self
        enabledCheck.action = #selector(aiEnabledChanged(_:))
        aiEnabledCheck = enabledCheck
        addView(enabledCheck, 22)
        addSpacing(2)
        addView(
            makeDescriptionLabel(
                "Enable AI-powered features such as text summarization and chat assistance via CLI tools.",
                width: width
            ),
            28
        )
        addSpacing(4)
        addView(
            makeDescriptionLabel(
                "AI features require a pre-installed CLI tool (e.g. claude, codex, or gemini). Install the CLI for your chosen model before enabling.",
                width: width
            ),
            32
        )
        addSpacing(16)

        // Language selection
        let locales = Self.sortedLocaleIdentifiers
        let configuredLanguage = (aiSection["language"] as? String) ?? AIConfiguration.defaultLanguage
        let languageDisplayNames = locales.map(\.displayName)

        let languageRow = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 28))
        let langLabel = makeLabel("Language:")
        langLabel.frame = NSRect(x: 0, y: 4, width: settingsLabelColumnWidth, height: 20)
        languageRow.addSubview(langLabel)

        let popupX = settingsLabelColumnWidth + settingsControlSpacing
        let popupWidth = max(200, min(260, width - popupX))
        let langPopup = NSPopUpButton(frame: NSRect(x: popupX, y: 0, width: popupWidth, height: 28))
        langPopup.addItems(withTitles: languageDisplayNames)

        // Select the configured language — try exact match, then base language code
        if let index = locales.firstIndex(where: { $0.identifier == configuredLanguage }) {
            langPopup.selectItem(at: index)
        } else {
            let baseCode = configuredLanguage
                .replacingOccurrences(of: "_", with: "-")
                .components(separatedBy: "-").first ?? configuredLanguage
            if let index = locales.firstIndex(where: { $0.identifier == baseCode }) {
                langPopup.selectItem(at: index)
            }
        }
        langPopup.target = self
        langPopup.action = #selector(aiLanguageChanged(_:))
        langPopup.isEnabled = enabled
        aiLanguagePopup = langPopup
        languageRow.addSubview(langPopup)
        addView(languageRow, 28)
        addSpacing(2)
        addView(
            makeDescriptionLabel(
                "AI responses will be in this language. Defaults to your system language.",
                width: width
            ),
            16
        )
        addSpacing(16)

        // AI Model selection
        let modelDisplayNames = AIModelType.allCases.map(\.displayName)
        let configuredModel = (aiSection["model"] as? String)
            .flatMap(AIModelType.init(configuredValue:)) ?? AIConfiguration.default.model
        let (modelRow, modelPopup) = makePopupRow(
            label: "AI Model:",
            values: modelDisplayNames,
            current: configuredModel.displayName,
            width: width
        )
        modelPopup.target = self
        modelPopup.action = #selector(aiModelChanged(_:))
        modelPopup.isEnabled = enabled
        aiModelPopup = modelPopup
        addView(modelRow, 28)
        addSpacing(2)
        addView(
            makeDescriptionLabel(
                "Select the AI CLI tool to use. The corresponding CLI must be installed on your system.",
                width: width
            ),
            28
        )

        // ── I/O Hooks Section ──
        addSpacing(24)
        addView(makeSectionTitle("I/O Hooks"), 28)
        addSpacing(12)

        let hooksEnabled = (configData["io_hooks_enabled"] as? Bool) ?? false
        ioHooksEntries = (configData["io_hooks"] as? [[String: Any]]) ?? []

        let hooksCheck = makeCheckbox("Enable I/O Hooks", checked: hooksEnabled)
        hooksCheck.target = self
        hooksCheck.action = #selector(ioHooksEnabledChanged(_:))
        ioHooksEnabledCheck = hooksCheck
        addView(hooksCheck, 22)
        addSpacing(2)
        addView(
            makeDescriptionLabel(
                "Tap into terminal I/O streams by piping data to external processes. " +
                "When disabled, no hook infrastructure is loaded and the PTY path is unmodified.",
                width: width
            ),
            32
        )
        addSpacing(12)

        // Per-hook entry forms
        for (index, entry) in ioHooksEntries.enumerated() {
            buildIOHookEntryForm(entry: entry, index: index, addView: addView,
                                 addSpacing: addSpacing, width: width)
        }

        // Add hook button
        let addBtn = NSButton(title: "+ Add Hook", target: self, action: #selector(ioHooksAddEntry(_:)))
        addBtn.bezelStyle = .rounded
        addBtn.sizeToFit()
        addView(addBtn, 28)
        addSpacing(12)

        // Buffering mode help text
        addView(
            makeDescriptionLabel(
                "Buffering modes:\n" +
                "  immediate — Raw terminal data including escape sequences. Best for custom parsers.\n" +
                "  line — Clean text, line by line. Best for log files. Not recommended for TUI apps.\n" +
                "  idle — Screen content on output pause. Eliminates TUI duplicates. Recommended for AI CLI tools.",
                width: width
            ),
            64
        )

        // Reset Hook Processes button
        addSpacing(12)
        let resetBtn = NSButton(title: "Reset Hook Processes", target: self,
                                action: #selector(ioHooksResetClicked(_:)))
        resetBtn.bezelStyle = .rounded
        resetBtn.sizeToFit()
        ioHooksResetButton = resetBtn
        addView(resetBtn, 28)
        addSpacing(2)
        addView(
            makeDescriptionLabel(
                "Force-kill all running hook processes and respawn them. Useful during development.",
                width: width
            ),
            28
        )

        updateIOHooksControlStates()
    }

    private func buildIOHookEntryForm(entry: [String: Any], index: Int,
                                       addView: (NSView, CGFloat) -> Void,
                                       addSpacing: (CGFloat) -> Void,
                                       width: CGFloat) {
        let entryEnabled = (entry["enabled"] as? Bool) ?? true
        let name = (entry["name"] as? String) ?? ""
        let target = (entry["target"] as? String) ?? "output"
        let buffering = (entry["buffering"] as? String) ?? "line"
        let diffOnly = (entry["diff_only"] as? Bool) ?? true
        let idleMs = (entry["idle_ms"] as? Int) ?? IOHookEntry.defaultIdleMs
        let command = (entry["command"] as? String) ?? ""
        let processMatch = (entry["process_match"] as? String) ?? ""

        // ── Layout constants ──
        let pad: CGFloat = 14
        let rowH: CGFloat = 26
        let rowGap: CGFloat = 6
        let labelW: CGFloat = 100
        let controlX = pad + labelW
        let contentRight = width - pad
        let fieldBg = NSColor(calibratedWhite: 0.2, alpha: 1)
        let dimText = NSColor(calibratedWhite: 0.5, alpha: 1)
        let closeSize: CGFloat = 20

        // Calculate card height dynamically.
        var rowCount = 4  // header, target+buffering, command, process match
        if buffering == "idle" { rowCount += 2 }  // idle_ms row + diff_only row
        let cardHeight = pad + CGFloat(rowCount) * rowH + CGFloat(rowCount - 1) * rowGap + pad

        // ── Card container ──
        let card = NSView(frame: NSRect(x: 0, y: 0, width: width, height: cardHeight))
        card.wantsLayer = true
        card.layer?.backgroundColor = NSColor(calibratedWhite: 0.12, alpha: 1).cgColor
        card.layer?.cornerRadius = 8
        card.layer?.borderWidth = 1
        card.layer?.borderColor = NSColor(calibratedWhite: 0.22, alpha: 1).cgColor

        var y = cardHeight - pad - rowH

        // ── Row 1: [enabled] Name ──────────────────────── [×] ──
        let enabledCheck = NSButton(checkboxWithTitle: "", target: self,
                                     action: #selector(ioHookFieldChanged(_:)))
        enabledCheck.state = entryEnabled ? .on : .off
        enabledCheck.frame = NSRect(x: pad, y: y + 4, width: 18, height: 18)
        enabledCheck.tag = index * 100 + 0
        card.addSubview(enabledCheck)

        let nameField = NSTextField()
        nameField.stringValue = name
        nameField.placeholderString = "Hook name"
        nameField.isEditable = true
        nameField.isBordered = true
        nameField.backgroundColor = fieldBg
        nameField.textColor = .white
        nameField.font = .systemFont(ofSize: 13, weight: .medium)
        nameField.frame = NSRect(x: pad + 24, y: y, width: contentRight - pad - 24 - closeSize - 8, height: 22)
        nameField.tag = index * 100 + 1
        nameField.delegate = self
        nameField.identifier = NSUserInterfaceItemIdentifier("ioHookForm_name")
        card.addSubview(nameField)

        // × close button (SF Symbol)
        let closeBtn = NSButton(frame: NSRect(x: contentRight - closeSize, y: y + 1, width: closeSize, height: closeSize))
        closeBtn.bezelStyle = .inline
        closeBtn.isBordered = false
        if let img = NSImage(systemSymbolName: "xmark.circle.fill",
                             accessibilityDescription: "Remove hook") {
            let config = NSImage.SymbolConfiguration(pointSize: 14, weight: .regular)
            closeBtn.image = img.withSymbolConfiguration(config)
        } else {
            closeBtn.title = "\u{2715}"
        }
        closeBtn.contentTintColor = NSColor(calibratedWhite: 0.45, alpha: 1)
        closeBtn.target = self
        closeBtn.action = #selector(ioHooksRemoveByTag(_:))
        closeBtn.tag = index
        card.addSubview(closeBtn)

        // ── Row 2: Target + Buffering ──
        y -= (rowH + rowGap)

        let targetLabel = makeLabel("Target")
        targetLabel.textColor = dimText
        targetLabel.font = .systemFont(ofSize: 11)
        targetLabel.frame = NSRect(x: pad, y: y + 3, width: 48, height: 16)
        card.addSubview(targetLabel)

        let targetPopup = NSPopUpButton(frame: NSRect(x: pad + 50, y: y, width: 90, height: 22))
        targetPopup.addItems(withTitles: ["output", "stdin"])
        targetPopup.selectItem(withTitle: target)
        targetPopup.tag = index * 100 + 2
        targetPopup.target = self
        targetPopup.action = #selector(ioHookFieldChanged(_:))
        card.addSubview(targetPopup)

        let bufLabel = makeLabel("Buffering")
        bufLabel.textColor = dimText
        bufLabel.font = .systemFont(ofSize: 11)
        bufLabel.frame = NSRect(x: pad + 152, y: y + 3, width: 60, height: 16)
        card.addSubview(bufLabel)

        let bufPopup = NSPopUpButton(frame: NSRect(x: pad + 214, y: y, width: 100, height: 22))
        bufPopup.addItems(withTitles: ["immediate", "line", "idle"])
        bufPopup.selectItem(withTitle: buffering)
        bufPopup.tag = index * 100 + 3
        bufPopup.target = self
        bufPopup.action = #selector(ioHookFieldChanged(_:))
        card.addSubview(bufPopup)

        // ── Idle-mode options (visible only when buffering == idle) ──
        if buffering == "idle" {
            // Idle timeout
            y -= (rowH + rowGap)

            let idleLabel = makeLabel("Idle timeout")
            idleLabel.textColor = dimText
            idleLabel.font = .systemFont(ofSize: 11)
            idleLabel.frame = NSRect(x: pad, y: y + 3, width: labelW - 4, height: 16)
            card.addSubview(idleLabel)

            let idleMsField = NSTextField()
            idleMsField.stringValue = "\(idleMs)"
            idleMsField.isEditable = true
            idleMsField.isBordered = true
            idleMsField.backgroundColor = fieldBg
            idleMsField.textColor = .white
            idleMsField.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
            idleMsField.alignment = .right
            idleMsField.frame = NSRect(x: controlX, y: y, width: 60, height: 22)
            idleMsField.tag = index * 100 + 7
            idleMsField.delegate = self
            idleMsField.identifier = NSUserInterfaceItemIdentifier("ioHookForm_idleMs")
            card.addSubview(idleMsField)

            let msLabel = makeLabel("ms")
            msLabel.textColor = dimText
            msLabel.font = .systemFont(ofSize: 11)
            msLabel.frame = NSRect(x: controlX + 64, y: y + 3, width: 24, height: 16)
            card.addSubview(msLabel)

            // Diff only
            y -= (rowH + rowGap)
            let diffCheck = NSButton(checkboxWithTitle: "Diff only — send only changed lines",
                                     target: self, action: #selector(ioHookFieldChanged(_:)))
            diffCheck.state = diffOnly ? .on : .off
            diffCheck.tag = index * 100 + 6
            let diffW = min(contentRight - controlX, 300)
            diffCheck.frame = NSRect(x: controlX, y: y + 3, width: diffW, height: 18)
            card.addSubview(diffCheck)
        }

        // ── Row 3: Command ──
        y -= (rowH + rowGap)

        let cmdLabel = makeLabel("Command")
        cmdLabel.textColor = dimText
        cmdLabel.font = .systemFont(ofSize: 11)
        cmdLabel.frame = NSRect(x: pad, y: y + 3, width: labelW - 4, height: 16)
        card.addSubview(cmdLabel)

        let cmdField = NSTextField()
        cmdField.stringValue = command
        cmdField.placeholderString = "/path/to/command or shell pipeline"
        cmdField.isEditable = true
        cmdField.isBordered = true
        cmdField.backgroundColor = fieldBg
        cmdField.textColor = .white
        cmdField.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        cmdField.frame = NSRect(x: controlX, y: y, width: contentRight - controlX, height: 22)
        cmdField.tag = index * 100 + 4
        cmdField.delegate = self
        cmdField.identifier = NSUserInterfaceItemIdentifier("ioHookForm_command")
        card.addSubview(cmdField)

        // ── Row 4: Process match ──
        y -= (rowH + rowGap)

        let matchLabel = makeLabel("Process match")
        matchLabel.textColor = dimText
        matchLabel.font = .systemFont(ofSize: 11)
        matchLabel.frame = NSRect(x: pad, y: y + 3, width: labelW - 4, height: 16)
        card.addSubview(matchLabel)

        let matchField = NSTextField()
        matchField.stringValue = processMatch
        matchField.placeholderString = "regex (empty = all)"
        matchField.isEditable = true
        matchField.isBordered = true
        matchField.backgroundColor = fieldBg
        matchField.textColor = .white
        matchField.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        matchField.frame = NSRect(x: controlX, y: y, width: contentRight - controlX, height: 22)
        matchField.tag = index * 100 + 5
        matchField.delegate = self
        matchField.identifier = NSUserInterfaceItemIdentifier("ioHookForm_processMatch")
        card.addSubview(matchField)

        addView(card, cardHeight)
        addSpacing(8)
    }

    // MARK: - Actions

    @objc private func termChanged(_ sender: NSPopUpButton) {
        configData["term"] = sender.titleOfSelectedItem
        commitConfigChange()
    }

    @objc private func encodingChanged(_ sender: NSPopUpButton) {
        let map = ["UTF-8": "utf-8", "UTF-16": "utf-16", "UTF-16LE": "utf-16le", "UTF-16BE": "utf-16be"]
        configData["text_encoding"] = map[sender.titleOfSelectedItem ?? "UTF-8"] ?? "utf-8"
        commitConfigChange()
    }

    @objc private func outputConfirmedInputAnimationChanged(_ sender: NSButton) {
        var textInteraction = (configData["text_interaction"] as? [String: Any]) ?? [:]
        textInteraction["output_confirmed_input_animation"] = (sender.state == .on)
        configData["text_interaction"] = textInteraction
        commitConfigChange()
    }

    @objc private func outputFrameThrottlingModeChanged(_ sender: NSPopUpButton) {
        let map = [
            "Aggressive": OutputFrameThrottlingMode.aggressive.configuredValue,
            "Balanced": OutputFrameThrottlingMode.balanced.configuredValue,
            "Continuous": OutputFrameThrottlingMode.continuous.configuredValue
        ]
        var textInteraction = (configData["text_interaction"] as? [String: Any]) ?? [:]
        textInteraction.removeValue(forKey: "output_frame_throttling_enabled")
        textInteraction["output_frame_throttling_mode"] = map[sender.titleOfSelectedItem ?? "Balanced"] ?? OutputFrameThrottlingMode.balanced.configuredValue
        configData["text_interaction"] = textInteraction
        commitConfigChange()
    }

    @objc private func showFPSInStatusBarChanged(_ sender: NSButton) {
        var textInteraction = (configData["text_interaction"] as? [String: Any]) ?? [:]
        textInteraction["show_fps_in_status_bar"] = (sender.state == .on)
        configData["text_interaction"] = textInteraction
        commitConfigChange()
    }

    @objc private func typewriterSoundChanged(_ sender: NSButton) {
        var textInteraction = (configData["text_interaction"] as? [String: Any]) ?? [:]
        textInteraction["typewriter_sound_enabled"] = (sender.state == .on)
        configData["text_interaction"] = textInteraction
        commitConfigChange()
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        guard let field = notification.object as? NSTextField else { return }

        // I/O Hooks form field editing
        if let fieldID = field.identifier?.rawValue, fieldID.hasPrefix("ioHookForm_") {
            let index = field.tag / 100
            guard ioHooksEntries.indices.contains(index) else { return }
            let key = String(fieldID.dropFirst("ioHookForm_".count))
            let value = field.stringValue.trimmingCharacters(in: .whitespaces)
            switch key {
            case "name":
                ioHooksEntries[index]["name"] = value
            case "command":
                ioHooksEntries[index]["command"] = value
            case "processMatch":
                if value.isEmpty {
                    ioHooksEntries[index].removeValue(forKey: "process_match")
                } else {
                    ioHooksEntries[index]["process_match"] = value
                }
            case "idleMs":
                let raw = Int(value) ?? IOHookEntry.defaultIdleMs
                let clamped = max(IOHookEntry.minIdleMs, min(IOHookEntry.maxIdleMs, raw))
                ioHooksEntries[index]["idle_ms"] = clamped
                // Update displayed value to clamped result.
                field.stringValue = "\(clamped)"
            default:
                break
            }
            saveIOHooksEntries()
            return
        }

        // Launch shells table cell editing
        guard field.identifier?.rawValue == "launchShellPathField" else { return }
        let row = field.tag
        guard launchShellsValues.indices.contains(row) else { return }
        let value = field.stringValue.trimmingCharacters(in: .whitespaces)
        if value.isEmpty {
            launchShellsValues.remove(at: row)
        } else {
            launchShellsValues[row] = value
        }
        persistLaunchShells()
        DispatchQueue.main.async { [weak self] in
            self?.launchShellsTableView?.reloadData()
        }
    }

    @objc private func scrollPersistenceChanged(_ sender: NSButton) {
        var session = (configData["session"] as? [String: Any]) ?? [:]
        session["scroll_buffer_persistence"] = (sender.state == .on)
        configData["session"] = session
        commitConfigChange()
    }

    @objc private func mcpServerEnabledChanged(_ sender: NSButton) {
        var mcpServer = (configData["mcp_server"] as? [String: Any]) ?? [:]
        let enabled = (sender.state == .on)
        mcpServer["enabled"] = enabled
        mcpServer["port"] = MCPServerConfiguration.normalizedPort(
            Int(mcpServerPortField?.stringValue ?? "") ?? intVal(mcpServer["port"]) ?? MCPServerConfiguration.default.port
        )
        configData["mcp_server"] = mcpServer
        mcpServerPortField?.isEnabled = enabled
        commitConfigChange()
    }

    @objc private func mcpServerPortChanged(_ sender: NSTextField) {
        let normalizedPort = MCPServerConfiguration.normalizedPort(Int(sender.stringValue))
        sender.stringValue = "\(normalizedPort)"
        var mcpServer = (configData["mcp_server"] as? [String: Any]) ?? [:]
        mcpServer["enabled"] = (mcpServerEnabledCheck?.state == .on)
        mcpServer["port"] = normalizedPort
        configData["mcp_server"] = mcpServer
        commitConfigChange()
    }

    @objc private func aiRoomMCPServerEnabledChanged(_ sender: NSButton) {
        var section = (configData["ai_room_mcp_server"] as? [String: Any]) ?? [:]
        let enabled = (sender.state == .on)
        section["enabled"] = enabled
        section["port"] = MCPServerConfiguration.normalizedPort(
            Int(aiRoomMCPServerPortField?.stringValue ?? "")
                ?? intVal(section["port"])
                ?? AIRoomMCPServerConfiguration.default.port
        )
        applyAIRoomMCPProtocolFields(to: &section)
        configData["ai_room_mcp_server"] = section
        aiRoomMCPServerPortField?.isEnabled = enabled
        aiRoomMCPResponseInstructionField?.isEnabled = enabled
        aiRoomMCPBeginMarkerField?.isEnabled = enabled
        aiRoomMCPEndMarkerField?.isEnabled = enabled
        aiRoomMCPReturnPrefixField?.isEnabled = enabled
        commitConfigChange()
    }

    @objc private func aiRoomMCPServerPortChanged(_ sender: NSTextField) {
        let normalizedPort = MCPServerConfiguration.normalizedPort(Int(sender.stringValue))
        sender.stringValue = "\(normalizedPort)"
        var section = (configData["ai_room_mcp_server"] as? [String: Any]) ?? [:]
        section["enabled"] = (aiRoomMCPServerEnabledCheck?.state == .on)
        section["port"] = normalizedPort
        applyAIRoomMCPProtocolFields(to: &section)
        configData["ai_room_mcp_server"] = section
        commitConfigChange()
    }

    @objc private func aiRoomMCPProtocolFieldChanged(_ sender: NSTextField) {
        var section = (configData["ai_room_mcp_server"] as? [String: Any]) ?? [:]
        section["enabled"] = (aiRoomMCPServerEnabledCheck?.state == .on)
        section["port"] = MCPServerConfiguration.normalizedPort(
            Int(aiRoomMCPServerPortField?.stringValue ?? "")
                ?? intVal(section["port"])
                ?? AIRoomMCPServerConfiguration.default.port
        )
        applyAIRoomMCPProtocolFields(to: &section)
        configData["ai_room_mcp_server"] = section
        commitConfigChange()
    }

    private func applyAIRoomMCPProtocolFields(to section: inout [String: Any]) {
        let protocolConfig = AIRoomMCPProtocolConfiguration(
            responseInstructionPrompt: aiRoomMCPResponseInstructionField?.stringValue
                ?? AIRoomMCPProtocolConfiguration.default.responseInstructionPrompt,
            beginMarker: aiRoomMCPBeginMarkerField?.stringValue
                ?? AIRoomMCPProtocolConfiguration.default.beginMarker,
            endMarker: aiRoomMCPEndMarkerField?.stringValue
                ?? AIRoomMCPProtocolConfiguration.default.endMarker,
            returnPrefixPrompt: aiRoomMCPReturnPrefixField?.stringValue
                ?? AIRoomMCPProtocolConfiguration.default.returnPrefixPrompt
        )
        section["response_instruction_prompt"] = protocolConfig.responseInstructionPrompt
        section["begin_marker"] = protocolConfig.beginMarker
        section["end_marker"] = protocolConfig.endMarker
        section["return_prefix_prompt"] = protocolConfig.returnPrefixPrompt
    }

    @objc private func chooseFontClicked(_ sender: NSButton) {
        let fontManager = NSFontManager.shared
        fontManager.target = self
        fontManager.action = #selector(fontPanelChanged(_:))
        let currentFont = NSFont(name: selectedFontName ?? "", size: CGFloat(selectedFontSize ?? 11))
            ?? NSFont.monospacedSystemFont(ofSize: CGFloat(selectedFontSize ?? 11), weight: .regular)
        fontManager.setSelectedFont(currentFont, isMultiple: false)
        fontManager.orderFrontFontPanel(self)
    }

    @objc private func fontPanelChanged(_ sender: NSFontManager) {
        let currentFont = NSFont(name: selectedFontName ?? "", size: CGFloat(selectedFontSize ?? 11))
            ?? NSFont.monospacedSystemFont(ofSize: CGFloat(selectedFontSize ?? 11), weight: .regular)
        let newFont = sender.convert(currentFont)
        selectedFontName = newFont.fontName
        selectedFontSize = Double(newFont.pointSize)
        fontNameLabel?.stringValue = "\(newFont.fontName) — \(Int(newFont.pointSize))pt"
        fontSizeField?.stringValue = "\(Int(newFont.pointSize))"
        fontSizeStepper?.integerValue = Int(newFont.pointSize)
        saveFontSettings()
    }

    @objc private func fontSizeStepperChanged(_ sender: NSStepper) {
        let size = sender.integerValue
        fontSizeField?.stringValue = "\(size)"
        selectedFontSize = Double(size)
        fontNameLabel?.stringValue = "\(selectedFontName ?? "System") — \(size)pt"
        saveFontSettings()
    }

    @objc private func fontSizeFieldChanged(_ sender: NSTextField) {
        guard let size = Int(sender.stringValue), size >= 8, size <= 72 else { return }
        fontSizeStepper?.integerValue = size
        selectedFontSize = Double(size)
        fontNameLabel?.stringValue = "\(selectedFontName ?? "System") — \(size)pt"
        saveFontSettings()
    }

    private func saveFontSettings() {
        var font = (configData["font"] as? [String: Any]) ?? [:]
        font["name"] = selectedFontName
        font["size"] = selectedFontSize.map { Int($0) }
        configData["font"] = font
        configData.removeValue(forKey: "font_name")
        configData.removeValue(forKey: "font_size")
        commitConfigChange()
    }

    @objc private func terminalForegroundColorChanged(_ sender: NSColorWell) {
        saveTerminalAppearance(
            foreground: rgbColor(from: sender.color),
            background: nil,
            opacity: nil
        )
    }

    @objc private func terminalBackgroundColorChanged(_ sender: NSColorWell) {
        saveTerminalAppearance(
            foreground: nil,
            background: rgbColor(from: sender.color),
            opacity: nil
        )
    }

    @objc private func terminalBackgroundOpacityChanged(_ sender: NSSlider) {
        let opacity = min(1.0, max(0.0, sender.doubleValue))
        terminalBackgroundOpacityValueLabel?.stringValue = opacityPercentString(opacity)
        saveTerminalAppearance(
            foreground: nil,
            background: nil,
            opacity: opacity
        )
    }

    private func saveTerminalAppearance(
        foreground: RGBColor?,
        background: RGBColor?,
        opacity: Double?
    ) {
        var appearance = (configData["appearance"] as? [String: Any]) ?? [:]
        let effectiveForeground = foreground ??
            RGBColor(hexString: appearance["terminal_foreground_color"] as? String ?? "") ??
            .defaultTerminalForeground
        let effectiveBackground = background ??
            RGBColor(hexString: appearance["terminal_background_color"] as? String ?? "") ??
            .defaultTerminalBackground
        let effectiveOpacity = min(
            1.0,
            max(
                0.0,
                opacity ?? doubleVal(appearance["terminal_background_opacity"]) ?? TerminalAppearanceConfiguration.default.backgroundOpacity
            )
        )

        appearance["terminal_foreground_color"] = effectiveForeground.hexString
        appearance["terminal_background_color"] = effectiveBackground.hexString
        appearance["terminal_background_opacity"] = effectiveOpacity
        configData["appearance"] = appearance

        terminalForegroundHexLabel?.stringValue = effectiveForeground.hexString
        terminalBackgroundHexLabel?.stringValue = effectiveBackground.hexString
        terminalBackgroundOpacityValueLabel?.stringValue = opacityPercentString(effectiveOpacity)

        commitConfigChange()
    }

    @objc private func memoryChanged(_ sender: NSTextField) {
        guard let maxMB = Int(memoryMaxField?.stringValue ?? ""),
              let initMB = Int(memoryInitialField?.stringValue ?? "") else { return }
        let maxBytes = max(1, maxMB) * 1024 * 1024
        let initBytes = min(maxBytes, max(1, initMB) * 1024 * 1024)
        configData["memory_max"] = maxBytes
        configData["memory_initial"] = initBytes
        commitConfigChange()
    }

    @objc private func securityChanged(_ sender: NSButton) {
        var sec = (configData["security"] as? [String: Any]) ?? [:]
        sec["osc52_clipboard_read"] = (osc52Check?.state == .on)
        sec["paste_confirmation"] = (pasteConfirmCheck?.state == .on)
        sec["mouse_report_restrict_alternate_screen"] = (mouseRestrictCheck?.state == .on)
       sec["allow_window_resize_sequence"] = (windowResizeCheck?.state == .on)
        configData["security"] = sec
        commitConfigChange()
    }

    @objc private func auditEnabledChanged(_ sender: NSButton) {
        let enabled = (sender.state == .on)
        retentionField?.isEnabled = enabled
        encryptCheck?.isEnabled = enabled
        auditChanged(sender)
    }

    @objc private func auditChanged(_ sender: Any) {
        var audit = (configData["audit"] as? [String: Any]) ?? [:]
        audit["enabled"] = (auditEnabledCheck?.state == .on)
        if let days = Int(retentionField?.stringValue ?? "") {
            audit["retention_days"] = days
        } else {
            audit.removeValue(forKey: "retention_days")
        }
        audit["encryption"] = (encryptCheck?.state == .on)
        configData["audit"] = audit
        commitConfigChange()
    }

    @objc private func aiEnabledChanged(_ sender: NSButton) {
        let enabled = (sender.state == .on)
        var ai = (configData["ai"] as? [String: Any]) ?? [:]
        ai["enabled"] = enabled
        configData["ai"] = ai
        aiLanguagePopup?.isEnabled = enabled
        aiModelPopup?.isEnabled = enabled
        commitConfigChange()
    }

    @objc private func aiLanguageChanged(_ sender: NSPopUpButton) {
        let locales = Self.sortedLocaleIdentifiers
        let index = sender.indexOfSelectedItem
        guard locales.indices.contains(index) else { return }
        var ai = (configData["ai"] as? [String: Any]) ?? [:]
        ai["language"] = locales[index].identifier
        configData["ai"] = ai
        commitConfigChange()
    }

    @objc private func aiModelChanged(_ sender: NSPopUpButton) {
        let allModels = AIModelType.allCases
        let index = sender.indexOfSelectedItem
        guard allModels.indices.contains(index) else { return }
        var ai = (configData["ai"] as? [String: Any]) ?? [:]
        ai["model"] = allModels[index].configuredValue
        configData["ai"] = ai
        commitConfigChange()
    }

    // MARK: - I/O Hooks Actions

    @objc private func ioHooksEnabledChanged(_ sender: NSButton) {
        let turningOff = sender.state == .off
        configData["io_hooks_enabled"] = (sender.state == .on)
        if turningOff {
            onResetHookProcesses?()
        }
        updateIOHooksControlStates()
        commitConfigChange()
    }

    @objc private func ioHooksAddEntry(_ sender: Any) {
        let newEntry: [String: Any] = [
            "enabled": true,
            "name": "New Hook",
            "target": "output",
            "buffering": "line",
            "idle_ms": IOHookEntry.defaultIdleMs,
            "buffer_size": IOHookEntry.defaultBufferSize,
            "command": ""
        ]
        ioHooksEntries.append(newEntry)
        saveIOHooksEntries()
        showContentForSection(.ai)
    }

    @objc private func ioHooksRemoveByTag(_ sender: NSButton) {
        let index = sender.tag
        guard ioHooksEntries.indices.contains(index) else { return }
        ioHooksEntries.remove(at: index)
        saveIOHooksEntries()
        showContentForSection(.ai)
    }

    @objc private func ioHookFieldChanged(_ sender: Any) {
        let tag: Int
        if let button = sender as? NSButton { tag = button.tag }
        else if let popup = sender as? NSPopUpButton { tag = popup.tag }
        else { return }

        let index = tag / 100
        let field = tag % 100
        guard ioHooksEntries.indices.contains(index) else { return }

        switch field {
        case 0:  // enabled checkbox
            ioHooksEntries[index]["enabled"] = ((sender as? NSButton)?.state == .on)
        case 2:  // target popup
            ioHooksEntries[index]["target"] = (sender as? NSPopUpButton)?.titleOfSelectedItem ?? "output"
        case 3:  // buffering popup
            let newBuffering = (sender as? NSPopUpButton)?.titleOfSelectedItem ?? "line"
            ioHooksEntries[index]["buffering"] = newBuffering
            if newBuffering == "idle" {
                if ioHooksEntries[index]["diff_only"] == nil {
                    ioHooksEntries[index]["diff_only"] = true
                }
            }
            saveIOHooksEntries()
            showContentForSection(.ai)
            return
        case 6:  // diff_only checkbox (idle mode only)
            ioHooksEntries[index]["diff_only"] = ((sender as? NSButton)?.state == .on)
        default:
            break
        }
        saveIOHooksEntries()
    }

    private func saveIOHooksEntries() {
        configData["io_hooks"] = ioHooksEntries
        commitConfigChange()
    }

    @objc private func ioHooksResetClicked(_ sender: NSButton) {
        sender.isEnabled = false
        sender.title = "Resetting…"
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.onResetHookProcesses?()
            DispatchQueue.main.async {
                guard let self else { return }
                sender.title = "Reset Hook Processes"
                self.updateIOHooksControlStates()
            }
        }
    }

    private func updateIOHooksControlStates() {
        let hooksEnabled = (configData["io_hooks_enabled"] as? Bool) ?? false
        let activeCount = activeHookInstanceCount?() ?? 0
        ioHooksResetButton?.isEnabled = hooksEnabled && activeCount > 0
    }

    @objc private func factoryResetClicked(_ sender: NSButton) {
        let alert = NSAlert()
        alert.messageText = "Restore factory defaults?"
        alert.informativeText = "This resets Settings-managed values to their defaults and keeps workspaces and unknown config keys."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Restore")
        alert.addButton(withTitle: "Cancel")
        alert.buttons.first?.hasDestructiveAction = true

        if ModalPresenter.run(alert) == .alertFirstButtonReturn {
            resetToFactoryDefaults()
        }
    }

    // MARK: - UI Factories

    private func makeLabel(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.textColor = NSColor(calibratedWhite: 0.85, alpha: 1)
        label.font = .systemFont(ofSize: 13)
        label.sizeToFit()
        return label
    }

    private func makeSectionTitle(_ title: String) -> NSTextField {
        let label = NSTextField(labelWithString: title)
        label.font = .boldSystemFont(ofSize: 18)
        label.textColor = .white
        label.sizeToFit()
        return label
    }

    private func makeDescriptionLabel(_ text: String, width: CGFloat) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.textColor = NSColor(calibratedWhite: 0.5, alpha: 1)
        label.font = .systemFont(ofSize: 11)
        label.frame.size.width = width
        label.sizeToFit()
        return label
    }

    private func makeCheckbox(_ title: String, checked: Bool) -> NSButton {
        let check = NSButton(checkboxWithTitle: title, target: nil, action: nil)
        check.state = checked ? .on : .off
        check.font = .systemFont(ofSize: 13)
        check.sizeToFit()
        return check
    }

    private func makePopupRow(label: String, values: [String], current: String,
                               width: CGFloat) -> (NSView, NSPopUpButton) {
        let row = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 28))
        let l = makeLabel(label)
        l.frame = NSRect(x: 0, y: 4, width: settingsLabelColumnWidth, height: 20)
        row.addSubview(l)

        let popupX = settingsLabelColumnWidth + settingsControlSpacing
        let popupWidth = max(160, min(220, width - popupX))
        let popup = NSPopUpButton(frame: NSRect(x: popupX, y: 0, width: popupWidth, height: 28))
        popup.addItems(withTitles: values)
        popup.selectItem(withTitle: current)
        row.addSubview(popup)
        return (row, popup)
    }

    private func makeLaunchShellsEditor(width: CGFloat) -> NSView {
        let buttonSize = NSSize(width: 28, height: 28)
        let buttonSpacing: CGFloat = 4
        let buttonRowHeight = buttonSize.height
        let listHeight: CGFloat = 100
        let gapBetweenTableAndButtons: CGFloat = 6
        let containerHeight = listHeight + gapBetweenTableAndButtons + buttonRowHeight
        let container = NSView(frame: NSRect(x: 0, y: 0, width: width, height: containerHeight))

        // Label aligned to the top of the table
        let label = makeLabel("Launch Shells:")
        let labelY = containerHeight - 20
        label.frame = NSRect(x: 0, y: labelY, width: settingsLabelColumnWidth, height: 20)
        container.addSubview(label)

        let tableX = settingsLabelColumnWidth + settingsControlSpacing
        let tableWidth = width - tableX
        let tableY = buttonRowHeight + gapBetweenTableAndButtons

        let scrollView = NSScrollView(frame: NSRect(x: tableX, y: tableY, width: tableWidth, height: listHeight))
        scrollView.borderType = .bezelBorder
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false

        let tableView = NSTableView(frame: scrollView.bounds)
        tableView.identifier = NSUserInterfaceItemIdentifier("launchShellsTable")
        tableView.headerView = nil
        tableView.rowHeight = 24
        tableView.intercellSpacing = NSSize(width: 0, height: 2)
        tableView.selectionHighlightStyle = .regular
        tableView.dataSource = self
        tableView.delegate = self
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("path"))
        column.width = tableWidth - 4
        tableView.addTableColumn(column)
        scrollView.documentView = tableView
        launchShellsTableView = tableView
        container.addSubview(scrollView)

        // Buttons in a horizontal row below the table
        let buttonConfigs: [(tooltip: String, symbol: String, action: Selector, identifier: String)] = [
            ("Add shell", "plus", #selector(addLaunchShellRow(_:)), "launchShellAddButton"),
            ("Remove selected shell", "minus", #selector(removeLaunchShellRow(_:)), "launchShellRemoveButton"),
            ("Move selected shell up", "arrow.up", #selector(moveLaunchShellRowUp(_:)), "launchShellUpButton"),
            ("Move selected shell down", "arrow.down", #selector(moveLaunchShellRowDown(_:)), "launchShellDownButton"),
        ]

        var currentX = tableX
        for buttonConfig in buttonConfigs {
            let button = NSButton(title: "", target: self, action: buttonConfig.action)
            button.identifier = NSUserInterfaceItemIdentifier(buttonConfig.identifier)
            button.bezelStyle = .rounded
            button.toolTip = buttonConfig.tooltip
            button.frame = NSRect(x: currentX, y: 0, width: buttonSize.width, height: buttonSize.height)
            configureLaunchShellButton(button, symbolName: buttonConfig.symbol)
            container.addSubview(button)
            currentX += buttonSize.width + buttonSpacing
        }

        // Reset button as a text button
        let resetButton = NSButton(title: "Reset to Default", target: self, action: #selector(resetLaunchShellRows(_:)))
        resetButton.identifier = NSUserInterfaceItemIdentifier("launchShellResetButton")
        resetButton.bezelStyle = .rounded
        resetButton.toolTip = "Restore default shell order"
        resetButton.font = NSFont.systemFont(ofSize: 11)
        resetButton.sizeToFit()
        resetButton.frame = NSRect(x: currentX + buttonSpacing, y: 0, width: resetButton.frame.width, height: buttonSize.height)
        container.addSubview(resetButton)

        tableView.reloadData()
        if !launchShellsValues.isEmpty {
            tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        }
        return container
    }

    private func configureLaunchShellButton(_ button: NSButton, symbolName: String) {
        if #available(macOS 11.0, *) {
            button.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: button.title)
            button.imagePosition = .imageOnly
        }
    }

    private func makeColorWellRow(
        label: String,
        color: NSColor,
        hexValue: String,
        width: CGFloat
    ) -> (NSView, NSColorWell, NSTextField) {
        let row = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 28))
        let labelView = makeLabel(label)
        labelView.frame = NSRect(x: 0, y: 4, width: settingsLabelColumnWidth, height: 20)
        row.addSubview(labelView)

        let controlX = settingsLabelColumnWidth + settingsControlSpacing
        let well = NSColorWell(frame: NSRect(x: controlX, y: 2, width: 44, height: 24))
        well.color = color
        row.addSubview(well)

        let hexLabel = makeLabel(hexValue)
        hexLabel.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        hexLabel.textColor = NSColor(calibratedWhite: 0.7, alpha: 1)
        let hexX = controlX + 44 + settingsControlSpacing
        hexLabel.frame = NSRect(x: hexX, y: 4, width: max(80, width - hexX), height: 20)
        row.addSubview(hexLabel)

        return (row, well, hexLabel)
    }

    private func makeSliderRow(
        label: String,
        value: Double,
        width: CGFloat
    ) -> (NSView, NSSlider, NSTextField) {
        let row = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 28))
        let labelView = makeLabel(label)
        labelView.frame = NSRect(x: 0, y: 4, width: settingsLabelColumnWidth, height: 20)
        row.addSubview(labelView)

        let valueLabelWidth: CGFloat = 50
        let sliderX = settingsLabelColumnWidth + settingsControlSpacing
        let valueLabelX = width - valueLabelWidth
        let sliderWidth = max(120, valueLabelX - sliderX - settingsControlSpacing)
        let slider = NSSlider(value: value, minValue: 0.0, maxValue: 1.0, target: nil, action: nil)
        slider.numberOfTickMarks = 11
        slider.allowsTickMarkValuesOnly = false
        slider.frame = NSRect(x: sliderX, y: 2, width: sliderWidth, height: 24)
        row.addSubview(slider)

        let valueLabel = makeLabel(opacityPercentString(value))
        valueLabel.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        valueLabel.textColor = NSColor(calibratedWhite: 0.7, alpha: 1)
        valueLabel.alignment = .right
        valueLabel.frame = NSRect(x: valueLabelX, y: 4, width: valueLabelWidth, height: 20)
        row.addSubview(valueLabel)

        return (row, slider, valueLabel)
    }

    private func makeTextFieldRow(label: String, value: String, width: CGFloat) -> (NSView, NSTextField) {
        let row = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 28))
        let l = makeLabel(label)
        l.frame = NSRect(x: 0, y: 4, width: settingsLabelColumnWidth, height: 20)
        row.addSubview(l)

        let field = NSTextField()
        field.stringValue = value
        field.isEditable = true
        field.isBordered = true
        field.backgroundColor = NSColor(calibratedWhite: 0.2, alpha: 1)
        field.textColor = .white
        field.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        field.frame = NSRect(x: settingsLabelColumnWidth + settingsControlSpacing, y: 2, width: 80, height: 24)
        row.addSubview(field)
        return (row, field)
    }

    // MARK: - Config value helpers

    private func stringValue(_ key: String) -> String? {
        configData[key] as? String
    }

    private func configuredLaunchShells() -> [String] {
        let shells = configData["shells"] as? [String: Any]
        let rawValues = shells?["launch_order"] as? [String] ?? ShellLaunchConfiguration.default.launchOrder
        return ShellLaunchConfiguration.normalizedLaunchOrder(rawValues)
    }

    private func persistLaunchShells() {
        let normalized = ShellLaunchConfiguration.normalizedLaunchOrder(launchShellsValues)
        launchShellsValues = normalized
        var shells = (configData["shells"] as? [String: Any]) ?? [:]
        shells["launch_order"] = normalized
        configData["shells"] = shells
        commitConfigChange()
    }

    @objc private func addLaunchShellRow(_ sender: NSButton) {
        launchShellsValues.append("")
        let newRow = launchShellsValues.count - 1
        launchShellsTableView?.reloadData()
        launchShellsTableView?.selectRowIndexes(IndexSet(integer: newRow), byExtendingSelection: false)
        launchShellsTableView?.editColumn(0, row: newRow, with: nil, select: true)
    }

    @objc private func removeLaunchShellRow(_ sender: NSButton) {
        guard let tableView = launchShellsTableView else { return }
        let row = tableView.selectedRow
        guard launchShellsValues.indices.contains(row) else { return }
        launchShellsValues.remove(at: row)
        persistLaunchShells()
        tableView.reloadData()
        let nextRow = min(row, max(launchShellsValues.count - 1, 0))
        if !launchShellsValues.isEmpty {
            tableView.selectRowIndexes(IndexSet(integer: nextRow), byExtendingSelection: false)
        }
    }

    @objc private func moveLaunchShellRowUp(_ sender: NSButton) {
        guard let tableView = launchShellsTableView else { return }
        let row = tableView.selectedRow
        guard row > 0, launchShellsValues.indices.contains(row) else { return }
        launchShellsValues.swapAt(row, row - 1)
        persistLaunchShells()
        tableView.reloadData()
        tableView.selectRowIndexes(IndexSet(integer: row - 1), byExtendingSelection: false)
    }

    @objc private func moveLaunchShellRowDown(_ sender: NSButton) {
        guard let tableView = launchShellsTableView else { return }
        let row = tableView.selectedRow
        guard row >= 0, row < launchShellsValues.count - 1 else { return }
        launchShellsValues.swapAt(row, row + 1)
        persistLaunchShells()
        tableView.reloadData()
        tableView.selectRowIndexes(IndexSet(integer: row + 1), byExtendingSelection: false)
    }

    @objc private func resetLaunchShellRows(_ sender: NSButton) {
        launchShellsValues = ShellLaunchConfiguration.default.launchOrder
        persistLaunchShells()
        launchShellsTableView?.reloadData()
        launchShellsTableView?.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
    }

    private func doubleVal(_ value: Any?) -> Double? {
        if let n = value as? NSNumber { return n.doubleValue }
        return value as? Double
    }

    private func intVal(_ value: Any?) -> Int? {
        if let n = value as? NSNumber { return n.intValue }
        return value as? Int
    }

    /// Stored colors are sRGB, in both directions: the well shows the color that was picked.
    private func nsColor(for color: RGBColor) -> NSColor {
        NSColor(
            srgbRed: CGFloat(color.red) / 255.0,
            green: CGFloat(color.green) / 255.0,
            blue: CGFloat(color.blue) / 255.0,
            alpha: 1.0
        )
    }

    private func rgbColor(from color: NSColor) -> RGBColor {
        guard let converted = color.usingColorSpace(.sRGB) else {
            preconditionFailure("Color well produced a color without an sRGB representation: \(color)")
        }
        return RGBColor(
            red: UInt8((max(0.0, min(1.0, converted.redComponent)) * 255.0).rounded()),
            green: UInt8((max(0.0, min(1.0, converted.greenComponent)) * 255.0).rounded()),
            blue: UInt8((max(0.0, min(1.0, converted.blueComponent)) * 255.0).rounded())
        )
    }

    private func opacityPercentString(_ value: Double) -> String {
        "\(Int((value * 100.0).rounded()))%"
    }
}

// MARK: - NSTableViewDataSource & Delegate

extension SettingsWindowController: NSTableViewDataSource, NSTableViewDelegate {
    func numberOfRows(in tableView: NSTableView) -> Int {
        if tableView.identifier?.rawValue == "launchShellsTable" {
            return launchShellsValues.count
        }
        // ioHooksTable is no longer used (replaced by form-based UI).
        return Section.allCases.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        // ioHooksTable is no longer used (replaced by form-based UI).
        if tableView.identifier?.rawValue == "launchShellsTable" {
            let cellIdentifier = NSUserInterfaceItemIdentifier("LaunchShellCell")
            let cell: NSTableCellView
            if let reused = tableView.makeView(withIdentifier: cellIdentifier, owner: nil) as? NSTableCellView {
                cell = reused
            } else {
                cell = NSTableCellView(frame: NSRect(x: 0, y: 0, width: tableView.bounds.width, height: 24))
                cell.identifier = cellIdentifier

                let textField = NSTextField(frame: NSRect(x: 0, y: 0, width: tableView.bounds.width, height: 24))
                textField.identifier = NSUserInterfaceItemIdentifier("launchShellPathField")
                textField.isEditable = true
                textField.isBordered = false
                textField.drawsBackground = false
                textField.backgroundColor = .clear
                textField.textColor = .white
                textField.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
                textField.delegate = self
                cell.addSubview(textField)
                cell.textField = textField
            }

            cell.textField?.tag = row
            cell.textField?.stringValue = launchShellsValues[row]
            return cell
        }

        guard let section = Section(rawValue: row) else { return nil }

        let cellIdentifier = NSUserInterfaceItemIdentifier("SectionCell")
        let cell: NSTableCellView
        if let reused = tableView.makeView(withIdentifier: cellIdentifier, owner: nil) as? NSTableCellView {
            cell = reused
        } else {
            cell = NSTableCellView(frame: NSRect(x: 0, y: 0, width: sidebarWidth, height: 32))
            cell.identifier = cellIdentifier

            let imageView = NSImageView(frame: NSRect(x: 12, y: 7, width: 18, height: 18))
            cell.addSubview(imageView)
            cell.imageView = imageView

            let textField = NSTextField(labelWithString: "")
            textField.frame = NSRect(x: 38, y: 7, width: sidebarWidth - 50, height: 18)
            textField.font = .systemFont(ofSize: 13)
            textField.textColor = NSColor(calibratedWhite: 0.85, alpha: 1)
            cell.addSubview(textField)
            cell.textField = textField
        }

        cell.textField?.stringValue = section.title
        if #available(macOS 11.0, *) {
            cell.imageView?.image = NSImage(systemSymbolName: section.iconName,
                                            accessibilityDescription: section.title)
            cell.imageView?.contentTintColor = NSColor(calibratedWhite: 0.7, alpha: 1)
        }

        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        if let tableView = notification.object as? NSTableView,
           tableView.identifier?.rawValue == "launchShellsTable" {
            return
        }
        // ioHooksTable is no longer used (replaced by form-based UI).
        let row = sidebarTableView.selectedRow
        guard row >= 0, let section = Section(rawValue: row) else { return }
        showContentForSection(section)
    }
}
