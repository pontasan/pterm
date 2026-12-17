import Foundation

/// Manages multiple terminal sessions.
///
/// Provides thread-safe add/remove operations and tracks the active terminal.
/// The integrated view observes this manager to display thumbnails.
final class TerminalManager {
    private var config: PtermConfig
    private lazy var listChangeCallback = CoalescedCallback { [weak self] in
        self?.onListChanged?()
    }
    private let lifecycleQueue = DispatchQueue(label: "com.pterm.terminal-lifecycle", qos: .userInitiated)

    /// I/O hook manager.  Non-nil when the master switch is ON and at least
    /// one hook entry exists.  Shared across all terminals.
    private(set) var hookManager: IOHookManager?

    /// All active terminal controllers, in display order.
    private(set) var terminals: [TerminalController] = []

    /// Callback when the terminal list changes (add/remove).
    var onListChanged: (() -> Void)?

    /// Default terminal grid dimensions (full-size, used for PTY).
    /// These remain constant regardless of whether the terminal is
    /// displayed as a thumbnail or occupying the full window.
    private(set) var fullRows: Int
    private(set) var fullCols: Int

    init(rows: Int, cols: Int, config: PtermConfig) {
        self.fullRows = rows
        self.fullCols = cols
        self.config = config
        rebuildHookManagerIfNeeded()
    }

    func updateConfiguration(_ config: PtermConfig) {
        let oldEnabled = self.config.ioHooks.enabled
        self.config = config
        let newEnabled = config.ioHooks.enabled

        if oldEnabled != newEnabled || newEnabled {
            rebuildHookManagerIfNeeded()
        }
    }

    private func rebuildHookManagerIfNeeded() {
        let ioConfig = config.ioHooks
        if ioConfig.enabled && !ioConfig.hooks.isEmpty {
            // Shutdown old manager if config changed.
            hookManager?.shutdown()
            let manager = IOHookManager(config: ioConfig)
            hookManager = manager
            // Inject into all existing terminals and activate hooks.
            for terminal in terminals {
                terminal.hookManager = manager
                terminal.reactivateIOHooks()
            }
        } else {
            // Deactivate hooks on all existing terminals.
            for terminal in terminals {
                terminal.deactivateIOHooks()
                terminal.hookManager = nil
            }
            hookManager?.shutdown()
            hookManager = nil
        }
    }

    /// Force-reset all hook processes (SIGKILL) and respawn matching hooks.
    /// Returns true if there was an active hook manager to reset.
    @discardableResult
    func resetAllHookProcesses() -> Bool {
        guard let hookManager else { return false }
        hookManager.forceResetAllProcesses()
        return true
    }

    /// Returns the number of active hook instances, or 0 if hooks are disabled.
    var activeHookInstanceCount: Int {
        hookManager?.activeInstanceCount ?? 0
    }

    /// Update the full-size dimensions and resize all terminals.
    ///
    /// Per spec, all terminals maintain the same grid dimensions as when
    /// occupying the full window. This ensures no PTY resize or reflow
    /// occurs when switching between integrated and focused views.
    func updateFullSize(rows: Int, cols: Int, excluding excludedTerminalIDs: Set<UUID> = []) {
        guard rows != fullRows || cols != fullCols else { return }
        self.fullRows = rows
        self.fullCols = cols
        for terminal in terminals where !excludedTerminalIDs.contains(terminal.id) {
            terminal.resize(rows: rows, cols: cols)
        }
    }

    /// Create and add a new terminal session. Returns the new controller.
    @discardableResult
    func addTerminal(initialDirectory: String? = nil,
                     executablePath: String? = nil,
                     executableArguments: [String] = [],
                     isTransient: Bool = false,
                     customTitle: String? = nil,
                     workspaceName: String = "Uncategorized",
                     textEncoding: TerminalTextEncoding? = nil,
                     fontName: String,
                     fontSize: Double,
                     id: UUID = UUID(),
                     startAsynchronously: Bool = false,
                     onStartFailure: ((Error) -> Void)? = nil,
                     configure: ((TerminalController) -> Void)? = nil) throws -> TerminalController {
        let scrollbackPath = config.sessionScrollBufferPersistence && !isTransient
            ? Self.scrollbackPath(for: id).path
            : nil
        let controller = TerminalController(
            rows: fullRows,
            cols: fullCols,
            termEnv: config.term,
            textEncoding: textEncoding ?? config.textEncoding,
            shellLaunchOrder: config.shellLaunch.launchOrder,
            scrollbackInitialCapacity: config.memoryInitial,
            scrollbackMaxCapacity: config.memoryMax,
            fontName: fontName,
            fontSize: fontSize,
            initialDirectory: initialDirectory,
            executablePath: executablePath,
            executableArguments: executableArguments,
            isTransient: isTransient,
            customTitle: customTitle,
            workspaceName: workspaceName,
            id: id,
            scrollbackPersistencePath: scrollbackPath
        )

        // Inject I/O hook manager if active.
        controller.hookManager = hookManager

        // Auto-remove when the terminal exits
        controller.onExit = { [weak self, weak controller] in
            guard let self = self, let controller = controller else { return }
            DispatchQueue.main.async {
                self.removeTerminal(controller)
            }
        }

        configure?(controller)
        terminals.append(controller)

        if startAsynchronously {
            notifyListChanged()
            lifecycleQueue.async { [weak self, weak controller] in
                guard let self, let controller else { return }
                do {
                    try controller.start()
                } catch {
                    DispatchQueue.main.async {
                        self.removeTerminal(controller, preserveScrollback: true)
                        onStartFailure?(error)
                    }
                }
            }
            return controller
        }

        do {
            try controller.start()
        } catch {
            terminals.removeAll { $0 === controller }
            throw error
        }
        notifyListChanged()
        return controller
    }

    /// Remove a terminal session and stop its process.
    func removeTerminal(_ controller: TerminalController, preserveScrollback: Bool = false) {
        controller.onExit = nil
        let previousCount = terminals.count
        terminals.removeAll { $0 === controller }
        guard terminals.count != previousCount else { return }
        notifyListChanged()
        lifecycleQueue.async {
            controller.stop()
            if !preserveScrollback {
                controller.discardPersistentScrollback()
            }
        }
    }

    /// Remove multiple terminal sessions while notifying observers only once.
    func removeTerminals(_ controllers: [TerminalController], preserveScrollback: Bool = false) {
        guard !controllers.isEmpty else { return }
        let targetIDs = Set(controllers.map(\.id))
        listChangeCallback.performBatch {
            for controller in controllers {
                controller.onExit = nil
            }
            let previousCount = terminals.count
            terminals.removeAll { targetIDs.contains($0.id) }
            guard terminals.count != previousCount else { return }
            notifyListChanged()
        }
        lifecycleQueue.async {
            for controller in controllers {
                controller.stop()
                if !preserveScrollback {
                    controller.discardPersistentScrollback()
                }
            }
        }
    }

    /// Stop all terminals.
    func stopAll(preserveScrollback: Bool = false, waitForExit: Bool = false) {
        for t in terminals {
            if !preserveScrollback {
                t.discardPersistentScrollback()
            }
            t.onExit = nil
        }

        if waitForExit {
            // Phase 1: Send SIGTERM to all processes simultaneously.
            for t in terminals {
                t.initiateShutdown()
            }
            // Phase 2: Wait for all exits in parallel.
            // Total wait time = max(per-process time) instead of sum.
            let group = DispatchGroup()
            for t in terminals {
                group.enter()
                DispatchQueue.global().async {
                    t.awaitExit()
                    group.leave()
                }
            }
            group.wait()
        } else {
            for t in terminals {
                t.stop(waitForExit: false)
            }
        }

        terminals.removeAll()
    }

    /// Reorder a terminal within the global terminals array.
    func moveTerminal(_ controller: TerminalController, toIndex: Int) {
        guard let fromIndex = terminals.firstIndex(where: { $0 === controller }),
              toIndex != fromIndex else { return }
        terminals.remove(at: fromIndex)
        let clampedIndex = min(toIndex, terminals.count)
        terminals.insert(controller, at: clampedIndex)
        notifyListChanged()
    }

    /// Reorder a terminal to a specific position within a workspace.
    /// The `wsIndex` is the desired position among terminals of the target workspace.
    func reorderTerminal(_ controller: TerminalController, toWorkspace workspace: String, atIndex wsIndex: Int) {
        guard let fromIndex = terminals.firstIndex(where: { $0 === controller }) else { return }
        terminals.remove(at: fromIndex)

        // Find terminals in the target workspace (after removal)
        let wsTerminals = terminals.filter { $0.sessionSnapshot.workspaceName == workspace }

        let globalIndex: Int
        if wsIndex >= wsTerminals.count {
            // Insert after the last terminal of the workspace
            if let last = wsTerminals.last, let lastIdx = terminals.firstIndex(where: { $0 === last }) {
                globalIndex = lastIdx + 1
            } else {
                // Workspace is empty; find insertion point based on workspace ordering
                globalIndex = terminals.count
            }
        } else {
            // Insert before the terminal at wsIndex
            let anchor = wsTerminals[wsIndex]
            globalIndex = terminals.firstIndex(where: { $0 === anchor }) ?? terminals.count
        }

        terminals.insert(controller, at: min(globalIndex, terminals.count))
        notifyListChanged()
    }

    /// Number of active terminals.
    var count: Int { terminals.count }

    /// Compute grid layout dimensions for N terminals.
    /// Returns (columns, rows) for the grid layout.
    static func gridLayout(for count: Int) -> (cols: Int, rows: Int) {
        guard count > 0 else { return (1, 1) }
        let cols = Int(ceil(sqrt(Double(count))))
        let rows = Int(ceil(Double(count) / Double(cols)))
        return (cols, rows)
    }

    private static func scrollbackPath(for id: UUID) -> URL {
        PtermDirectories.sessionScrollback.appendingPathComponent("\(id.uuidString).bin")
    }

    private func notifyListChanged() {
        listChangeCallback.signal()
    }
}
