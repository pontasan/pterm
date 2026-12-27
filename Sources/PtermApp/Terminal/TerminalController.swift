import AppKit
import Foundation
import PtermCore
import Dispatch

/// Coordinates PTY, VT parser, terminal model, and ring buffer.
///
/// This is the central controller for a single terminal session.
/// The PTY read thread writes to the ring buffer and feeds the VT parser.
/// The main thread reads the model for rendering.
///
/// Thread safety: All access to model, parser, decoder, and scrollback
/// is synchronized through `lock`. The PTY read thread acquires a write
/// lock for the entire decode+parse operation, while rendering and search
/// paths take shared read locks.
final class TerminalController {
    struct TextBaseline {
        let absoluteLastRow: Int?
        let lastRowCharacterCount: Int
    }

    private static let kittyImageProcessingConcurrency = min(
        max(ProcessInfo.processInfo.activeProcessorCount / 2, 2),
        8
    )
    private static let kittyImageProcessingQueue = DispatchQueue(
        label: "com.tranworks.pterm.kitty-image-processing",
        qos: .userInitiated,
        attributes: .concurrent
    )
    private static let kittyImageProcessingSemaphore = DispatchSemaphore(
        value: kittyImageProcessingConcurrency
    )
    /// Matches a single-quoted absolute path with an image file extension.
    /// Group 1 captures the unquoted path.
    private static let quotedImagePathRegex: NSRegularExpression = {
        let pattern = #"'(/[^']+\.(?:png|jpg|jpeg|gif|bmp|tiff|tif|webp|heic|heif|svg|ico))'"#
        return try! NSRegularExpression(pattern: pattern, options: .caseInsensitive)
    }()

    /// Matches `[Image #N]` text placeholders emitted by CLI tools (e.g. Claude Code).
    /// Group 1 captures the numeric index.
    private static let textImagePlaceholderRegex: NSRegularExpression = {
        let pattern = #"\[Image #(\d+)\]"#
        return try! NSRegularExpression(pattern: pattern)
    }()

    private struct ViewportRow {
        let cells: [Cell]
        let isWrapped: Bool
        let lineAttribute: TerminalLineAttribute
    }

    struct DetectedLink {
        let url: URL
        let originalText: String
        let startCol: Int
        let endCol: Int
    }

    struct DetectedImagePlaceholder: Equatable {
        let ownerID: UUID?
        let index: Int
        let originalText: String
        let startCol: Int
        let endCol: Int
    }

    struct DetectedManagedImageFile: Equatable {
        let url: URL
        let originalText: String
        let startCol: Int
        let endCol: Int
    }

    struct DetectedTextImagePlaceholder: Equatable {
        let index: Int
        let originalText: String
        let startCol: Int
        let endCol: Int
    }

    struct SearchMatch: Equatable {
        let absoluteRow: Int
        let startCol: Int
        let endCol: Int
    }

    /// A frozen copy of the current viewport state for benchmarks and diagnostics.
    ///
    /// This snapshot is intentionally broad and includes enough data for
    /// diagnostics that need to inspect the whole viewport source state.
    struct ViewportSnapshot {
        let rows: Int
        let cols: Int
        let cursor: CursorState
        let scrollOffset: Int
        let scrollbackRowCount: Int
        let grid: TerminalGrid
        let scrollbackRows: [[Cell]]
        let scrollbackRowHasData: [Bool]
    }

    struct RenderRowSnapshot {
        let cells: [Cell]
        let lineAttribute: TerminalLineAttribute
        let isWrapped: Bool
    }

    /// The minimum self-contained state required to render one frame safely.
    ///
    /// The lock protects consistency while we read shared terminal state. Once
    /// this snapshot has been assembled, rendering must not touch `model`,
    /// `scrollback`, or `scrollOffset` again. That lets us release the read lock
    /// before the expensive vertex-building and Metal work starts, while still
    /// guaranteeing that every field below comes from the same logical instant.
    ///
    /// Included on purpose:
    /// - `rows` / `cols`: geometry and selection bounds
    /// - `cursor`: cursor visibility, shape, and position for the same frame
    /// - `scrollOffset`: cursor suppression and viewport mode
    /// - `firstVisibleAbsoluteRow`: maps search matches onto the frozen rows
    /// - `visibleRows`: the exact cells the renderer may inspect
    ///
    /// Omitted on purpose:
    /// - non-visible scrollback/grid rows, because the renderer should not read
    ///   data it cannot draw for the current frame
    struct RenderSnapshot {
        let contentVersion: UInt64
        let rows: Int
        let cols: Int
        let cursor: CursorState
        let reverseVideo: Bool
        let scrollOffset: Int
        let scrollbackRowCount: Int
        let firstVisibleAbsoluteRow: Int
        /// Global row index of the first visible row, accounting for evicted rows.
        /// This value is monotonically increasing and stable across buffer evictions.
        let firstVisibleGlobalRow: Int
        let ownerID: UUID
        let hasInlineImages: Bool
        let inlineImagePlacements: [TerminalInlineImagePlacement]
        let visibleRows: [RenderRowSnapshot]
        var appScrollSelectionShift: Int = 0
    }

    /// Terminal model (grid + cursor + state)
    let model: TerminalModel

    /// PTY connection
    let pty: PTY

    /// Scrollback buffer (ring buffer for terminal history)
    let scrollback: ScrollbackBuffer

    /// Scroll offset: number of lines scrolled back from the bottom.
    /// 0 = at the bottom (normal operation), >0 = viewing history.
    private(set) var scrollOffset: Int = 0

    /// VT parser (C struct)
    private var parser: VtParser = VtParser()

    /// Configured terminal text decoder
    private var textDecoder: TerminalTextDecoder

    /// Unique identifier
    let id: UUID

    /// Terminal title for UI/persistence purposes.
    /// By specification, the default title is always the current directory name
    /// unless the user explicitly overrides it.
    var title: String {
        lock.withReadLock {
            customTitle ?? currentDirectory
        }
    }

    /// User-set custom title (overrides OSC title)
    var customTitle: String?

    /// Workspace grouping name for persistence/audit.
    private(set) var workspaceName: String

    /// Whether this terminal is transient and must never be restored from session persistence.
    let isTransient: Bool

    /// Current working directory display name
    private(set) var currentDirectory: String = "~"
    private var currentDirectoryPath: String

    /// Full path to the current working directory
    var workingDirectoryPath: String {
        lock.withReadLock { currentDirectoryPath }
    }

    /// Whether this terminal is still alive
    var isAlive: Bool { pty.isRunning }

    var processID: pid_t { pty.childPID }
    var foregroundProcessID: pid_t? { pty.foregroundProcessGroupID() }

    /// Allocated scrollback buffer capacity in bytes
    var scrollbackCapacity: UInt64 {
        lock.withReadLock { UInt64(scrollback.capacity) }
    }

    /// Lock for thread-safe model/parser/decoder/scrollback access
    private let lock = ReadWriteLock()

    /// Callback when terminal needs redraw
    var onNeedsDisplay: (() -> Void)?
    var onOutputActivity: (() -> Void)?
    var onRenderingSuppressedChange: ((Bool) -> Void)?

    /// Callback when terminal exits
    var onExit: (() -> Void)?

    /// Callback when title changes
    var onTitleChange: ((String) -> Void)?
    var onWorkspaceNameChange: ((String) -> Void)?
    var onStateChange: (() -> Void)?
    var onInlineImageReachabilityChange: ((UUID, Set<Int>) -> Void)?
    private var semanticContentSink: ((String) -> Void)?
    private var semanticScrolledTextSink: ((String) -> Void)?
    private struct PendingSemanticScrolledRow {
        let text: String
    }
    private var pendingSemanticScrolledRow: PendingSemanticScrolledRow?
    private var pendingSemanticScrolledTextChunks: [String] = []

    /// Coalesces bursty PTY-driven callbacks onto a single main-queue hop.
    private let callbackLock = NSLock()
    private let renderSnapshotCacheLock = NSLock()
    private let extractionScratchLock = NSLock()
    private var mainCallbacksScheduled = false
    private var pendingNeedsDisplay = false
    private var pendingOutputActivity = false
    private var pendingStateChange = false
    private var inlineImageReachabilityReconcileScheduled = false
    private var lastKnownInlineImageReachabilityWasNonEmpty = false
    private var terminalRenderingSuppressed = false
    var debugInputObserverForTesting: ((Data) -> Void)?
    private var appScrollSelectionTracker: AppScrollSelectionTracker?
    private var appScrollSelectionGeneration: UInt64 = 0
    private var appScrollTrackedAlternateScreen = false
    private var appScrollCursorWasVisible = true
    private var appScrollUpdateWasSuppressed = false
    private var appScrollSettleToken: UInt64 = 0
    private var appScrollWheelPacer = AppScrollWheelPacer()
    private var appScrollWheelReport: Data?
    private var appScrollWheelSent: (shift: Int, uptime: TimeInterval, token: UInt64)?
    private var appScrollWheelToken: UInt64 = 0
    private var appScrollWheelScrollingUp: (isUp: Bool, uptime: TimeInterval)?
    private var appScrollWheelToSend: Data?
    /// When the oldest step the application has not answered yet was sent.
    private var appScrollWheelOldestUnanswered: TimeInterval?
    private var appScrollOutputPace = AppScrollOutputPace()
    /// How long after a wheel step a repaint is at least attributed to it, for applications
    /// not measured yet. Slower ones get what their measured response time asks for.
    private static let appScrollWheelMinimumAttributionInterval: TimeInterval = 0.5
    private var pendingRenderingSuppressedChanges: [Bool] = []
    private var renderContentVersion: UInt64 = 0
    private var cachedRenderSnapshot: RenderSnapshot?
    private var cachedRenderSnapshotVersion: UInt64 = 0
    private var lastOutputDate: Date?
    private var outputActivitySuppressedUntilUptime: TimeInterval = 0
    private let scrollbackCompactionLock = NSLock()
    private var pendingScrollbackCompaction: DispatchSourceTimer?
    private var scrollbackCompactionArmed = false
    private var lastScrollbackActivityUptime: TimeInterval = 0
    private let ptyResizeLock = NSLock()
    private var pendingPTYResizeWorkItem: DispatchWorkItem?
    private var appliedPTYSize: (rows: Int, cols: Int)?
    private var pendingPTYResizeForceNotify = false
    private var isBatchingParserScrollOut = false
    private var pendingParserScrollOutRows: [ScrollbackBuffer.BufferedRow] = []
    private var pendingParserScrollOffsetDelta = 0
    /// Number of trailing rows currently in `scrollback` that were trimmed from the
    /// live primary viewport by resize operations (as opposed to normal output scrolling).
    /// Enables lossless shrink->grow restoration without pulling pre-existing history
    /// onto an inline TUI viewport.
    private var resizeTrimmedScrollbackRowCount = 0

    /// Short-lived pre-resize checkpoint held ONLY while a coalesced PTY resize is pending
    /// (<= 50ms) and no PTY output has mutated the display. If a transient resize round-trip
    /// returns to the exact `appliedPTYSize` before the PTY is notified, rolling back to this
    /// checkpoint keeps the grid 100% consistent with child TUIs (Claude Code / Codex) that
    /// ignore same-size SIGWINCH.
    private struct CoalescedResizeCheckpoint {
        let baselineRows: Int
        let baselineCols: Int
        let modelSnapshot: TerminalModel.CoalescedResizeSnapshot
        let initialResizeTrimmedScrollbackRowCount: Int
        var windowAddedScrollbackRowCount: Int
        var didExtractBoundaryLine: Bool
        var savedOriginalBoundaryRows: [TerminalGrid.TrimmedRow]
    }
    private var coalescedResizeCheckpoint: CoalescedResizeCheckpoint?
    private var pendingGroundBytes: [UInt8] = []
    private var pendingKittyGraphicsBytes: [UInt8] = []
    private var pendingKittyGraphicsSearchStart = 0
    private struct KittyGraphicsConsumeResult {
        let consumed: Int
        let deferredJob: TerminalModel.DeferredKittyImagePayloadJob?
    }

    /// Decode buffer for UTF-8 -> codepoints.
    /// Starts empty and grows on demand so idle terminals do not pay a
    /// per-controller fixed 64KB tax.
    private var codepointBuffer: [UInt32] = []
    private var textExtractionGridRowBuffer: [Cell] = []
    private var textExtractionScrollbackRowBuffer: [Cell] = []
    private var searchColumnBuffer: [Int] = []
    private let termEnv: String
    private let textEncoding: TerminalTextEncoding
    private let shellLaunchOrder: [String]
    private var persistedFontName: String
    private var persistedFontSize: Double
    private let initialDirectory: String
    private let executablePath: String?
    private let executableArguments: [String]
    private let scrollbackPersistenceEnabled: Bool
    private let currentDirectoryProvider: (pid_t) -> String?
    private var parserRequestedScrollbackClear = false
    private var suppressScrollbackClear = false
    private var isShuttingDown = false
    var auditLogger: TerminalAuditLogger?

    /// I/O hook manager.  Set externally when the master switch is ON.
    /// When nil, hook-related code paths are never reached.
    var hookManager: IOHookManager?

    private static let minimumCodepointBufferCapacity = 1024
    private static let maxAllTextReserveCapacity = 64 * 1024
    private static let maxSearchReserveCapacity = 4 * 1024
    private static let inputEchoSuppressionInterval: TimeInterval = 0.35
    private static let ptyResizeCoalescingDelay: TimeInterval = 0.05
    private static let scrollbackCompactionDelay: TimeInterval = 1.0
    private static let scrollbackCompactionQueue = DispatchQueue(
        label: "com.pterm.scrollback.compaction",
        qos: .utility
    )

    var persistedSettings: PersistedTerminalSettings {
        PersistedTerminalSettings(
            textEncoding: textEncoding.rawValue,
            fontName: persistedFontName,
            fontSize: persistedFontSize
        )
    }

    var persistedFontSettings: (name: String, size: Double) {
        lock.withReadLock {
            (persistedFontName, persistedFontSize)
        }
    }

    var thumbnailContentVersion: UInt64 {
        callbackLock.withLock {
            renderContentVersion
        }
    }

    var currentRenderContentVersion: UInt64 {
        callbackLock.withLock {
            renderContentVersion
        }
    }

    func setSemanticContentSink(_ sink: ((String) -> Void)?) {
        callbackLock.withLock {
            semanticContentSink = sink
        }
    }

    func setSemanticScrolledTextSink(_ sink: ((String) -> Void)?) {
        callbackLock.withLock {
            semanticScrolledTextSink = sink
            if sink == nil {
                pendingSemanticScrolledRow = nil
                pendingSemanticScrolledTextChunks.removeAll(keepingCapacity: false)
            }
        }
    }

    var screenRevision: UInt64 {
        callbackLock.withLock {
            renderContentVersion
        }
    }

    var lastOutputAt: Date? {
        callbackLock.withLock {
            lastOutputDate
        }
    }

    var foregroundProcessName: String? {
        let pid = foregroundProcessID ?? processID
        guard pid > 0 else { return nil }
        return ProcessInspection.processName(pid: pid)
    }

    var isRenderingSuppressed: Bool {
        lock.withReadLock { terminalRenderingSuppressed }
    }

    var isInInterruptCatchUpMode: Bool {
        false
    }

    var debugCodepointBufferCapacity: Int {
        lock.withReadLock { codepointBuffer.count }
    }

    var debugTextExtractionScratchCapacity: Int {
        extractionScratchLock.withLock {
            textExtractionGridRowBuffer.count + textExtractionScrollbackRowBuffer.count
        }
    }

    var debugSearchScratchCapacity: Int {
        extractionScratchLock.withLock {
            searchColumnBuffer.count
        }
    }

    init(rows: Int, cols: Int, termEnv: String, textEncoding: TerminalTextEncoding,
         shellLaunchOrder: [String] = ShellLaunchConfiguration.default.launchOrder,
         scrollbackInitialCapacity: Int,
         scrollbackMaxCapacity: Int,
         fontName: String,
         fontSize: Double,
         initialDirectory: String? = nil,
         executablePath: String? = nil,
         executableArguments: [String] = [],
         isTransient: Bool = false,
         customTitle: String? = nil,
         workspaceName: String = "Uncategorized", id: UUID = UUID(),
         scrollbackPersistencePath: String? = nil,
         currentDirectoryProvider: @escaping (pid_t) -> String? = { ProcessInspection.currentDirectory(pid: $0) }) {
        self.model = TerminalModel(rows: rows, cols: cols)
        self.pty = PTY()
        self.scrollback = ScrollbackBuffer(
            initialCapacity: scrollbackInitialCapacity,
            maxCapacity: scrollbackMaxCapacity,
            persistentPath: scrollbackPersistencePath
        )
        self.termEnv = termEnv
        self.textEncoding = textEncoding
        self.shellLaunchOrder = ShellLaunchConfiguration.normalizedLaunchOrder(shellLaunchOrder)
        self.textDecoder = TerminalTextDecoder(encoding: textEncoding)
        self.persistedFontName = fontName
        self.persistedFontSize = fontSize
        self.initialDirectory = (initialDirectory as NSString?)?.expandingTildeInPath
            ?? FileManager.default.homeDirectoryForCurrentUser.path
        self.executablePath = executablePath
        self.executableArguments = executableArguments
        self.isTransient = isTransient
        self.scrollbackPersistenceEnabled = scrollbackPersistencePath != nil
        self.currentDirectoryProvider = currentDirectoryProvider
        self.customTitle = customTitle
        self.workspaceName = FileNameSanitizer.sanitize(workspaceName, fallback: "Uncategorized")
        self.id = id
        self.currentDirectoryPath = self.initialDirectory
        self.currentDirectory = Self.displayDirectoryName(for: self.initialDirectory)

        // If mmap-backed scrollback already contains data from a previous session,
        // protect it from shell startup clear sequences (e.g. zsh sends \e[3J).
        // This must be set before start() is called so the PTY output handler
        // respects the flag from the very first byte.
        if scrollbackPersistenceEnabled && scrollback.rowCount > 0 {
            suppressScrollbackClear = true
        }

        setupParser()
        setupModelCallbacks()
    }

    deinit {
        cancelPendingPTYResize()
        invalidateScrollbackCompactionTimer()
        pty.stop()
        vt_parser_destroy(&parser)
    }

    // MARK: - Setup

    private func setupParser() {
        vt_parser_init(&parser, { parserPtr, action, codepoint, userData in
            guard let userData = userData else { return }
            let controller = Unmanaged<TerminalController>.fromOpaque(userData)
                .takeUnretainedValue()
            guard let parserPtr = parserPtr else { return }
            controller.model.handleAction(action, codepoint: codepoint,
                                          parser: parserPtr)
        }, Unmanaged.passUnretained(self).toOpaque())
    }

    private func setupModelCallbacks() {
        model.onTitleChange = { [weak self] title in
            DispatchQueue.main.async {
                self?.onTitleChange?(title)
            }
        }

        model.onWorkingDirectoryChange = { [weak self] path in
            self?.updateCurrentDirectory(path: path)
        }

        model.onResponse = { [weak self] response in
            guard let self = self else { return }
            guard let data = self.textEncoding.encode(response) else { return }
            self.pty.writeResponse(data)
        }

        model.onResponseData = { [weak self] data in
            guard let self = self else { return }
            self.pty.writeResponse(data)
        }

        model.encodeText = { [textEncoding] string in
            textEncoding.encode(string)
        }
        model.decodeText = { [textEncoding] data in
            textEncoding.decode(data)
        }

        model.onBell = {
            DispatchQueue.main.async {
                NSSound.beep()
            }
        }

        model.onClearScrollback = { [weak self] in
            // This callback is invoked while the controller write lock is held
            // during VT parsing, so only record intent here and clear after parsing.
            self?.parserRequestedScrollbackClear = true
        }

        model.onPendingUpdateModeChange = { [weak self] suppressed in
            guard let self = self else { return }
            if self.terminalRenderingSuppressed != suppressed {
                self.terminalRenderingSuppressed = suppressed
                self.pendingRenderingSuppressedChanges.append(suppressed)
            }
        }

        model.onKittyImagePayload = { [weak self] index, data, format, pixelWidth, pixelHeight, columns, rows in
            Self.kittyImageProcessingSemaphore.wait()
            Self.kittyImageProcessingQueue.async {
                defer { Self.kittyImageProcessingSemaphore.signal() }
                autoreleasepool {
                    guard let self else { return }
                    try? PastedImageRegistry.shared.registerTransient(
                        imageData: data,
                        format: format,
                        placeholderIndex: index,
                        ownerID: self.id,
                        pixelWidth: pixelWidth,
                        pixelHeight: pixelHeight,
                        columns: columns,
                        rows: rows
                    )
                    self.scheduleInlineImageReachabilityReconcile(force: true)
                    self.scheduleMainCallbacks(needsDisplay: true)
                }
            }
        }

        // Wire scrollback: when a line scrolls off the top, store it
        model.onScrollOut = { [weak self] row in
            guard let self = self else { return }
            if self.model.isAlternateScreen {
                return
            }
            self.resizeTrimmedScrollbackRowCount = 0
            self.recordSemanticScrolledRow(row)
            if self.isBatchingParserScrollOut {
                self.pendingParserScrollOutRows.append(row)
                if self.scrollOffset > 0 {
                    self.pendingParserScrollOffsetDelta += 1
                }
            } else {
                self.scrollback.appendRow(row)

                // If user is scrolled back, increment offset to keep viewport stable
                if self.scrollOffset > 0 {
                    self.scrollOffset += 1
                }
            }
        }

        model.onPrimaryResizeScrollOut = { [weak self] row in
            guard let self = self else { return }
            self.recordSemanticScrolledRow(row)
            self.scrollback.appendRow(row)
        }

        model.onPrimaryScreenClear = { [weak self] in
            self?.resizeTrimmedScrollbackRowCount = 0
        }
    }

    private func liveInlineImagePlaceholderIndicesLocked() -> Set<Int> {
        var ids = model.grid.liveInlineImageIDs()
        ids.formUnion(scrollback.liveInlineImageIDs())
        return ids
    }

    private func reconcileInlineImageReachability() {
        let liveIndices = lock.withReadLock {
            liveInlineImagePlaceholderIndicesLocked()
        }
        callbackLock.withLock {
            lastKnownInlineImageReachabilityWasNonEmpty = !liveIndices.isEmpty
        }
        onInlineImageReachabilityChange?(id, liveIndices)
    }

    private func scheduleInlineImageReachabilityReconcile(force: Bool = false) {
        if force {
            reconcileInlineImageReachability()
            return
        }

        let gridCurrentlyContainsInlineImages: Bool = {
            return lock.withReadLock {
                !model.grid.liveInlineImageIDs().isEmpty
            }
        }()
        let shouldSchedule = callbackLock.withLock { () -> Bool in
            if !force && !lastKnownInlineImageReachabilityWasNonEmpty && !gridCurrentlyContainsInlineImages {
                return false
            }
            if inlineImageReachabilityReconcileScheduled {
                return false
            }
            inlineImageReachabilityReconcileScheduled = true
            return true
        }
        guard shouldSchedule else { return }

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.callbackLock.withLock {
                self.inlineImageReachabilityReconcileScheduled = false
            }
            self.reconcileInlineImageReachability()
        }
    }

    // MARK: - Start / Stop

    func start() throws {
        // Install initial closure (may be upgraded after hooks activate).
        installPTYOutputClosure()

        pty.onExit = { [weak self] in
            self?.auditLogger?.flush()
            self?.reconcileInlineImageReachability()
            self?.onExit?()
        }

        let (r, c) = lock.withReadLock {
            (model.rows, model.cols)
        }

        try pty.start(
            rows: UInt16(r),
            cols: UInt16(c),
            termEnv: termEnv,
            initialDirectory: initialDirectory,
            shellLaunchOrder: shellLaunchOrder,
            executablePath: executablePath,
            arguments: executableArguments,
            ptermTerminalID: id.uuidString
        )
        ptyResizeLock.withLock {
            appliedPTYSize = (r, c)
        }

        // Activate I/O hooks after the PTY is started (childPID is valid).
        activateIOHooksIfNeeded()
    }

    func stop(waitForExit: Bool = false) {
        hookManager?.deactivateTerminal(id: id)
        cancelPendingPTYResize()
        cancelPendingScrollbackCompaction()
        lock.withWriteLock {
            isShuttingDown = true
            coalescedResizeCheckpoint = nil
            scrollback.flushPendingRows()
            releaseScratchStorageNow()
        }
        pty.stop(waitForExit: waitForExit)
    }

    /// Send SIGTERM and close PTY without blocking. Call awaitExit() later.
    func initiateShutdown() {
        hookManager?.deactivateTerminal(id: id)
        lock.withWriteLock {
            isShuttingDown = true
            coalescedResizeCheckpoint = nil
            scrollback.flushPendingRows()
            releaseScratchStorageNow()
        }
        pty.initiateShutdown()
    }

    /// Block until the child process exits (with SIGKILL escalation).
    func awaitExit() {
        pty.awaitExit()
    }

    func discardPersistentScrollback() {
        lock.withWriteLock {
            scrollback.discardPersistentBackingStore()
        }
    }

    func restorePersistedScrollbackToViewport() {
        lock.withWriteLock {
            if scrollbackPersistenceEnabled && scrollback.rowCount > 0 {
                scrollOffset = min(scrollback.rowCount, model.rows)
            }
        }
        scheduleMainCallbacks(needsDisplay: true)
    }

    func clearScrollback() {
        cancelPendingScrollbackCompaction()
        lock.withWriteLock {
            scrollback.clear()
            resizeTrimmedScrollbackRowCount = 0
            coalescedResizeCheckpoint = nil
            scrollOffset = 0
        }
        reconcileInlineImageReachability()
        scheduleMainCallbacks(needsDisplay: true, stateChange: true)
    }

    func updateCurrentDirectory(path: String) {
        let normalized = Self.displayDirectoryName(for: path)
        let expandedPath = (path as NSString).expandingTildeInPath

        let updateResult = lock.withWriteLock { () -> (titleOverridden: Bool, changed: Bool) in
            let overridden = customTitle != nil
            let changed = currentDirectoryPath != expandedPath || currentDirectory != normalized
            guard changed else {
                return (overridden, false)
            }
            currentDirectoryPath = expandedPath
            currentDirectory = normalized
            return (overridden, true)
        }
        guard updateResult.changed else { return }

        DispatchQueue.main.async { [weak self] in
            self?.onStateChange?()
            if !updateResult.titleOverridden {
                self?.onTitleChange?(normalized)
            }
        }
    }

    @discardableResult
    func refreshCurrentDirectoryFromShellProcess() -> Bool {
        refreshCurrentDirectory(fromProcessID: processID)
    }

    @discardableResult
    func refreshCurrentDirectory(fromProcessID pid: pid_t?) -> Bool {
        guard let pid, pid > 0, let path = currentDirectoryProvider(pid) else {
            return false
        }
        updateCurrentDirectory(path: path)
        return true
    }

    func setCustomTitle(_ title: String?) {
        let effectiveTitle = lock.withWriteLock { () -> String in
            customTitle = title?.isEmpty == true ? nil : title
            return customTitle ?? currentDirectory
        }

        DispatchQueue.main.async { [weak self] in
            self?.onStateChange?()
            self?.onTitleChange?(effectiveTitle)
        }
    }

    func setWorkspaceName(_ name: String) {
        let effectiveWorkspaceName = lock.withWriteLock { () -> String in
            workspaceName = FileNameSanitizer.sanitize(name, fallback: "Uncategorized")
            return workspaceName
        }
        DispatchQueue.main.async { [weak self] in
            self?.onWorkspaceNameChange?(effectiveWorkspaceName)
            self?.onStateChange?()
        }
    }

    func updateFontSettings(name: String, size: Double, notify: Bool = true) {
        lock.withWriteLock {
            persistedFontName = name
            persistedFontSize = size
        }

        guard notify else { return }
        DispatchQueue.main.async { [weak self] in
            self?.onStateChange?()
        }
    }

    var sessionSnapshot: PersistedTerminalState {
        lock.withReadLock {
            PersistedTerminalState(
                id: id,
                workspaceName: workspaceName,
                titleOverride: customTitle,
                currentDirectory: currentDirectoryPath,
                settings: persistedSettings
            )
        }
    }

    // MARK: - Input

    /// Send user keyboard input to the PTY.
    func sendInput(_ data: Data) {
        suppressScrollbackClear = false
        let now = ProcessInfo.processInfo.systemUptime
        callbackLock.withLock {
            if Self.shouldSuppressOutputActivity(forInput: data) {
                outputActivitySuppressedUntilUptime = now + Self.inputEchoSuppressionInterval
            } else {
                outputActivitySuppressedUntilUptime = 0
            }
        }
        debugInputObserverForTesting?(data)
        auditLogger?.recordInput(data)
        hookManager?.dispatchRawInput(data, terminalID: id)
        pty.write(data)
    }

    /// Send a string as input to the PTY.
    func sendInput(_ string: String) {
        guard let data = textEncoding.encode(string) else { return }
        sendInput(data)
    }

    func inputSequenceForPastedText(_ text: String) -> String {
        guard withModel({ $0.bracketedPasteMode }) else {
            return text
        }
        let sanitized = text.replacingOccurrences(of: "\u{1B}[201~", with: "")
        return "\u{1B}[200~" + sanitized + "\u{1B}[201~"
    }

    func sendPastedText(_ text: String) {
        sendInput(inputSequenceForPastedText(text))
    }

    /// Sequence emitted for an Enter/Return keypress, honoring ANSI newline mode.
    func newlineKeyInput() -> String {
        withModel { $0.newLineMode ? "\r\n" : "\r" }
    }

    /// Send an interrupt equivalent to Ctrl+C by injecting the PTY's VINTR byte.
    /// This preserves normal terminal semantics across local shells, SSH, and
    /// other intermediate clients that expect to receive the control character
    /// on stdin rather than a locally-generated Unix signal.
    func performInterrupt() {
        performInterrupt(controlCharacter: 0x03)
    }

    /// PTY output produced after the interrupt is never discarded: it carries
    /// the foreground program's terminal-state restoration (alternate screen
    /// exit, mouse tracking reset, etc.), and dropping it would desynchronize
    /// the emulator from the program. Flushing stale output on SIGINT is the
    /// kernel line discipline's job (ISIG without NOFLSH), not the emulator's.
    func performInterrupt(controlCharacter: UInt8) {
        callbackLock.withLock {
            outputActivitySuppressedUntilUptime = 0
        }
        sendControlCharacter(controlCharacter)
    }

    private func sendControlCharacter(_ controlCharacter: UInt8) {
        let data = Data([controlCharacter])
        suppressScrollbackClear = false
        debugInputObserverForTesting?(data)
        auditLogger?.recordInput(data)
        pty.writeControlCharacter(controlCharacter)
    }

    // MARK: - I/O Hook Integration

    /// Install the appropriate PTY output closure based on whether hooks are
    /// active.  When hookManager is nil (master switch OFF), this installs the
    /// standard closure — identical to a build without hooks.
    private func installPTYOutputClosure() {
        if let hookManager, hookManager.needsIdleMode(for: id) {
            // Hook-aware closure with idle mode: after processing output,
            // mark all rows as potentially dirty.  The VT parser's batch
            // write paths bypass handlePrint() (and thus hookTextSink),
            // so per-character dirty tracking is incomplete.  Marking all
            // rows dirty is safe because the grid diff filters unchanged
            // rows via previousSnapshot comparison.  Cost: scanning ~24
            // rows of text every 500ms — negligible.
            let termID = id
            pty.onOutputBytes = { [weak self] bytes in
                guard let self else { return }
                self.hookManager?.dispatchRawOutput(bytes, terminalID: self.id)
                self.handlePTYOutput(bytes)
                let rowCount = self.lock.withReadLock { self.model.rows }
                for row in 0..<rowCount {
                    self.hookManager?.notifyDirtyRow(row, terminalID: termID)
                }
            }
        } else if hookManager != nil {
            // Hook-aware closure without idle mode: dispatch raw bytes only.
            pty.onOutputBytes = { [weak self] bytes in
                guard let self else { return }
                self.hookManager?.dispatchRawOutput(bytes, terminalID: self.id)
                self.handlePTYOutput(bytes)
            }
        } else {
            // Standard closure: zero hook overhead.
            pty.onOutputBytes = { [weak self] bytes in
                self?.handlePTYOutput(bytes)
            }
        }
    }

    /// Activate I/O hooks for this terminal after the PTY has started.
    /// Sets up ProcessMonitor, text sink, and alternate screen callback.
    private func activateIOHooksIfNeeded() {
        guard let hookManager else { return }

        // Activate this terminal in the hook manager (spawns matching hooks,
        // starts kqueue process monitor if needed).
        hookManager.activateTerminal(
            id: id,
            masterFD: pty.testMasterFD,
            shellPID: pty.childPID,
            ptyQueue: PTY.readQueue
        )

        let termID = id
        let needsText = hookManager.needsTextCapture(for: id)
        let needsIdle = hookManager.needsIdleMode(for: id)
        let hasActive = hookManager.hasActiveHooks(for: id)
        try? "activateIOHooksIfNeeded: termID=\(termID) hasActive=\(hasActive) needsText=\(needsText) needsIdle=\(needsIdle)\n".write(toFile: "/tmp/pterm_hook_debug.log", atomically: false, encoding: .utf8)

        // Register grid reader for idle mode (reads row text under read lock).
        if needsIdle {
            let (gridRows, gridCols) = lock.withReadLock {
                (model.rows, model.cols)
            }
            hookManager.registerGridReader(terminalID: termID, rows: gridRows, cols: gridCols) {
                [weak self] row, cols in
                guard let self else { return nil }
                return self.lock.withReadLock {
                    self.extractRowText(row: row, cols: cols)
                }
            }
        }

        // Wire up text capture for line/idle mode hooks.
        if needsText {
            lock.withWriteLock {
                if needsIdle {
                    // For idle mode: dispatch character AND track dirty rows.
                    // This closure is called from handlePrint() which runs under
                    // the write lock, so model.cursor.row is safe to read directly.
                    model.hookTextSink = { [weak hookManager, weak self] codepoint in
                        hookManager?.dispatchTextCharacter(codepoint, terminalID: termID)
                        if let row = self?.model.cursor.row {
                            hookManager?.notifyDirtyRow(row, terminalID: termID)
                        }
                    }
                } else {
                    // Line mode only: just dispatch characters.
                    model.hookTextSink = { [weak hookManager] codepoint in
                        hookManager?.dispatchTextCharacter(codepoint, terminalID: termID)
                    }
                }
                model.onAlternateScreenChange = { [weak hookManager] _ in
                    hookManager?.notifyAlternateScreenChange(terminalID: termID)
                }
            }
        }

        // Reinstall PTY output closure now that hooks are activated.
        // The initial install in start() ran before activateTerminal(), so
        // needsIdleMode was false.  Now that instances exist, the closure
        // must be upgraded to include idle-mode dirty row tracking.
        installPTYOutputClosure()
    }

    /// Extract text content from a single grid row (for idle mode grid diff).
    /// Must be called under the read lock.
    private func extractRowText(row: Int, cols: Int) -> String? {
        guard row >= 0 && row < model.rows else { return nil }
        var text = ""
        for col in 0..<cols {
            let cell = model.grid.cell(at: row, col: col)
            if cell.isWideContinuation || cell.isWideWrapSpacer { continue }
            if cell.hasInlineImage { continue }
            text.append(cell.renderedString())
        }
        return text
    }

    /// Activate hooks on an already-running terminal (e.g. after Settings change).
    /// Reinstalls the PTY output closure and activates the hook manager.
    func reactivateIOHooks() {
        guard hookManager != nil, pty.isRunning else { return }
        installPTYOutputClosure()
        activateIOHooksIfNeeded()
    }

    /// Deactivate hooks on an already-running terminal.
    /// Reverts to the standard PTY output closure and clears text sinks.
    func deactivateIOHooks() {
        hookManager?.deactivateTerminal(id: id)
        hookManager = nil
        // Revert to standard closure.
        pty.onOutputBytes = { [weak self] bytes in
            self?.handlePTYOutput(bytes)
        }
        lock.withWriteLock {
            model.hookTextSink = nil
            model.onAlternateScreenChange = nil
        }
    }

    /// Re-evaluate hook activation after a foreground process change.
    /// Called from the hook manager's process change callback.
    func refreshIOHookClosures() {
        guard let hookManager else { return }

        if hookManager.needsTextCapture(for: id) {
            let termID = id
            lock.withWriteLock {
                model.hookTextSink = { [weak hookManager] codepoint in
                    hookManager?.dispatchTextCharacter(codepoint, terminalID: termID)
                }
            }
        } else {
            lock.withWriteLock {
                model.hookTextSink = nil
            }
        }
    }

    // MARK: - PTY Output Processing

    /// Handle raw bytes from PTY output.
    /// Called on the PTY read thread - must be thread-safe.
    /// The entire decode + parse pipeline runs under lock to ensure
    /// decoder and parser state are never accessed concurrently.
    private func handlePTYOutput(_ data: Data) {
        data.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                return
            }
            handlePTYOutput(UnsafeBufferPointer(start: baseAddress, count: rawBuffer.count))
        }
    }

    private func handlePTYOutput(_ data: UnsafeBufferPointer<UInt8>) {
        processPTYOutput(data, recordAudit: true)
    }

    private func processPTYOutput(_ data: Data, recordAudit: Bool) {
        data.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                return
            }
            processPTYOutput(
                UnsafeBufferPointer(start: baseAddress, count: rawBuffer.count),
                recordAudit: recordAudit
            )
        }
    }

    private func processPTYOutput(_ data: UnsafeBufferPointer<UInt8>, recordAudit: Bool) {
        guard !data.isEmpty else { return }
        callbackLock.withLock {
            lastOutputDate = Date()
        }
        if recordAudit, let auditLogger {
            auditLogger.recordOutput(Data(bytes: data.baseAddress!, count: data.count))
        }
        var clearedScrollback = false
        var didMutateDisplay = false
        var renderingSuppressed = false
        var renderingSuppressedChanges: [Bool] = []
        var startedRenderingSuppressed = false
        var shouldScheduleScrollbackCompaction = true
        var deferredKittyImageJobs: [TerminalModel.DeferredKittyImagePayloadJob] = []
        var wheelToSend: Data?
        let ptr = data.baseAddress!
        let count = data.count

        lock.withWriteLock {
            startedRenderingSuppressed = terminalRenderingSuppressed
            beginParserScrollOutBatch()
            defer { endParserScrollOutBatch() }

            let workingBufferStorage: [UInt8]?
            if pendingGroundBytes.isEmpty {
                workingBufferStorage = nil
            } else {
                var combined = pendingGroundBytes
                combined.reserveCapacity(combined.count + count)
                combined.append(contentsOf: data)
                pendingGroundBytes.removeAll(keepingCapacity: true)
                workingBufferStorage = combined
            }

            let processInput: (UnsafeBufferPointer<UInt8>) -> Void = { [self] workingInput in
                var fastPathPointer = workingInput.baseAddress!
                var fastPathRemainingCount = workingInput.count

                while fastPathRemainingCount > 0 {
                    let input = UnsafeBufferPointer(start: fastPathPointer, count: fastPathRemainingCount)

                    if let kittyGraphics = self.consumeKittyGraphicsPayloadPrefix(input),
                       kittyGraphics.consumed > 0 {
                        if let deferredJob = kittyGraphics.deferredJob {
                            deferredKittyImageJobs.append(deferredJob)
                        }
                        didMutateDisplay = true
                        fastPathPointer = fastPathPointer.advanced(by: kittyGraphics.consumed)
                        fastPathRemainingCount -= kittyGraphics.consumed
                        continue
                    }

                    if self.canUseDirectASCIIGroundFastPath(input) {
                        let consumed = self.model.consumeGroundASCIIBytesFastPathPrefix(input)
                        if consumed > 0 {
                            didMutateDisplay = true
                            fastPathPointer = fastPathPointer.advanced(by: consumed)
                            fastPathRemainingCount -= consumed
                            continue
                        }
                    }

                    if self.canUseDirectUTF8WideGroundFastPath(input) {
                        let consumed = self.consumeDirectUTF8WideGroundFastPath(input)
                        if consumed > 0 {
                            didMutateDisplay = true
                            fastPathPointer = fastPathPointer.advanced(by: consumed)
                            fastPathRemainingCount -= consumed
                            continue
                        }
                    }

                    let ignoredStringBytes = vt_parser_consume_ascii_ignored_string_fast_path(
                        &self.parser,
                        fastPathPointer,
                        fastPathRemainingCount
                    )
                    if ignoredStringBytes > 0 {
                        fastPathPointer = fastPathPointer.advanced(by: ignoredStringBytes)
                        fastPathRemainingCount -= ignoredStringBytes
                        continue
                    }

                    break
                }

                let remainingInput = UnsafeBufferPointer(start: fastPathPointer, count: fastPathRemainingCount)
                if self.parser.state == VT_STATE_GROUND,
                   self.shouldDeferIncompleteGroundSequence(remainingInput) {
                    self.pendingGroundBytes = Array(remainingInput)
                    return
                }

                if !remainingInput.isEmpty {
                    self.ensureCodepointBufferCapacity(requiredCount: remainingInput.count)
                    let cpCount = self.textDecoder.decode(remainingInput, into: &self.codepointBuffer)

                    if cpCount > 0 {
                        self.codepointBuffer.withUnsafeBufferPointer { buffer in
                            let decoded = UnsafeBufferPointer(start: buffer.baseAddress, count: cpCount)
                            if self.parser.state == VT_STATE_GROUND {
                                let consumed = self.model.consumeGroundFastPathPrefix(decoded)
                                if consumed < cpCount {
                                    vt_parser_feed(&self.parser, buffer.baseAddress!.advanced(by: consumed), cpCount - consumed)
                                }
                            } else {
                                vt_parser_feed(&self.parser, self.codepointBuffer, cpCount)
                            }
                        }
                        didMutateDisplay = true
                    }
                }
            }

            if let workingBufferStorage {
                workingBufferStorage.withUnsafeBufferPointer(processInput)
            } else {
                processInput(UnsafeBufferPointer(start: ptr, count: count))
            }

            if parserRequestedScrollbackClear {
                if suppressScrollbackClear ||
                   (scrollbackPersistenceEnabled && isShuttingDown) {
                    parserRequestedScrollbackClear = false
                } else {
                    discardPendingParserScrollOutBatch()
                    scrollback.clear()
                    resizeTrimmedScrollbackRowCount = 0
                    coalescedResizeCheckpoint = nil
                    scrollOffset = 0
                    parserRequestedScrollbackClear = false
                    clearedScrollback = true
                    didMutateDisplay = true
                }
            }

            if didMutateDisplay {
                coalescedResizeCheckpoint = nil
            }

            flushPendingParserScrollOutBatch()
            flushPendingSemanticScrolledRowAgainstCurrentGridLocked()
            if appScrollSelectionTracker != nil {
                followAppScrollFrameLocked(output: data)
                wheelToSend = takeAppScrollWheelToSendLocked()
            }
            renderingSuppressed = terminalRenderingSuppressed
            renderingSuppressedChanges = pendingRenderingSuppressedChanges
            pendingRenderingSuppressedChanges.removeAll(keepingCapacity: true)
            shouldScheduleScrollbackCompaction = !model.isAlternateScreen || scrollback.rowCount > 0
                if didMutateDisplay {
                    renderSnapshotCacheLock.withLock {
                        cachedRenderSnapshotVersion = 0
                    }
                }
        }

        if let wheelToSend {
            sendInput(wheelToSend)
        }

        if !deferredKittyImageJobs.isEmpty {
            for job in deferredKittyImageJobs {
                model.executeDeferredKittyImagePayload(job)
            }
        }

        if !renderingSuppressedChanges.isEmpty {
            let pendingUpdateAnalysis = Self.analyzePendingUpdateSequences(in: data)
            let now = ProcessInfo.processInfo.systemUptime
            let shouldReportOutputActivity = callbackLock.withLock {
                now >= outputActivitySuppressedUntilUptime
            }

            if renderingSuppressedChanges == [false, true],
               startedRenderingSuppressed,
               (didMutateDisplay || clearedScrollback),
               pendingUpdateAnalysis.hasRenderableContentBeforeDisable {
                scheduleInterleavedRenderingSuppressionDisplay(
                    outputActivity: shouldReportOutputActivity,
                    stateChange: clearedScrollback,
                    endingSuppressed: true
                )
                emitSemanticScrolledTextIfNeeded()
                emitSemanticContentIfNeeded()
                if shouldScheduleScrollbackCompaction {
                    scheduleScrollbackCompaction()
                }
                return
            }

            if renderingSuppressedChanges == [true],
               (didMutateDisplay || clearedScrollback),
               pendingUpdateAnalysis.hasRenderableContentBeforeEnable {
                scheduleMainCallbacks(
                    needsDisplay: true,
                    outputActivity: shouldReportOutputActivity,
                    stateChange: clearedScrollback
                )
                dispatchRenderingSuppressionChanges(renderingSuppressedChanges)
                emitSemanticScrolledTextIfNeeded()
                emitSemanticContentIfNeeded()
                if shouldScheduleScrollbackCompaction {
                    scheduleScrollbackCompaction()
                }
                return
            }

            dispatchRenderingSuppressionChanges(renderingSuppressedChanges)
        }

        guard didMutateDisplay || clearedScrollback else {
            if shouldScheduleScrollbackCompaction {
                scheduleScrollbackCompaction()
            }
            return
        }

        if didMutateDisplay || clearedScrollback {
            scheduleInlineImageReachabilityReconcile(force: clearedScrollback)
        }

        let now = ProcessInfo.processInfo.systemUptime
        let shouldReportOutputActivity = callbackLock.withLock {
            now >= outputActivitySuppressedUntilUptime
        }
        let shouldRequestDisplay = !renderingSuppressed
        let shouldReportOutputActivityNow = shouldRequestDisplay && shouldReportOutputActivity

        scheduleMainCallbacks(
            needsDisplay: shouldRequestDisplay,
            outputActivity: shouldReportOutputActivityNow,
            stateChange: clearedScrollback
        )
        emitSemanticScrolledTextIfNeeded()
        emitSemanticContentIfNeeded()
        if shouldScheduleScrollbackCompaction {
            scheduleScrollbackCompaction()
        }
    }

    private func shouldDeferIncompleteGroundSequence(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        guard !bytes.isEmpty,
              bytes.count <= 64,
              bytes[0] == 0x1B
        else {
            return false
        }

        guard bytes.count >= 2 else { return true }
        let introducer = bytes[1]
        switch introducer {
        case UInt8(ascii: "["):
            guard bytes.count >= 3 else { return true }
            for index in 2..<bytes.count where bytes[index] >= 0x40 && bytes[index] <= 0x7E {
                return false
            }
            return true

        case UInt8(ascii: "]"), UInt8(ascii: "P"), UInt8(ascii: "X"), UInt8(ascii: "^"), UInt8(ascii: "_"):
            var index = 2
            while index < bytes.count {
                let byte = bytes[index]
                if byte == 0x07 {
                    return false
                }
                if byte == 0x1B {
                    guard index + 1 < bytes.count else { return true }
                    if bytes[index + 1] == UInt8(ascii: "\\") {
                        return false
                    }
                }
                index += 1
            }
            return true

        case 0x37, 0x38, 0x44, 0x45, 0x48, 0x4D, 0x3D, 0x3E, 0x63:
            return false

        default:
            return bytes.count == 1
        }
    }

    private struct PendingUpdateSequenceAnalysis {
        var hasRenderableContentBeforeEnable = false
        var hasRenderableContentBeforeDisable = false
    }

    private static func analyzePendingUpdateSequences(
        in data: UnsafeBufferPointer<UInt8>
    ) -> PendingUpdateSequenceAnalysis {
        guard let bytes = data.baseAddress, data.count >= 8 else {
            return PendingUpdateSequenceAnalysis()
        }
        var result = PendingUpdateSequenceAnalysis()
        var segmentHasRenderableContent = false
        var index = 0

        while index < data.count {
            if bytes[index] == 0x1B, index <= data.count - 8,
               bytes[index + 1] == 0x5B,
               bytes[index + 2] == 0x3F,
               bytes[index + 3] == 0x32,
               bytes[index + 4] == 0x30,
               bytes[index + 5] == 0x32,
               bytes[index + 6] == 0x36 {
                if bytes[index + 7] == 0x68 {
                    if segmentHasRenderableContent {
                        result.hasRenderableContentBeforeEnable = true
                    }
                    segmentHasRenderableContent = false
                    index += 8
                    continue
                }
                if bytes[index + 7] == 0x6C {
                    if segmentHasRenderableContent {
                        result.hasRenderableContentBeforeDisable = true
                    }
                    segmentHasRenderableContent = false
                    index += 8
                    continue
                }
            }

            if !segmentHasRenderableContent, Self.isRenderableByte(bytes[index]) {
                segmentHasRenderableContent = true
                if result.hasRenderableContentBeforeEnable && result.hasRenderableContentBeforeDisable {
                    return result
                }
            }
            index += 1
        }

        return result
    }

    private static func isRenderableByte(_ byte: UInt8) -> Bool {
        switch byte {
        case 0x08, 0x09, 0x0A, 0x0B, 0x0C, 0x0D:
            return true
        case 0x20...0x7E, 0x80...0xFF:
            return true
        default:
            return false
        }
    }

    private func dispatchRenderingSuppressionChanges(_ changes: [Bool]) {
        guard !changes.isEmpty else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            for change in changes {
                self.onRenderingSuppressedChange?(change)
            }
        }
    }

    private func scheduleInterleavedRenderingSuppressionDisplay(
        outputActivity: Bool,
        stateChange: Bool,
        endingSuppressed: Bool
    ) {
        callbackLock.withLock {
            renderContentVersion &+= 1
        }

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.onRenderingSuppressedChange?(false)
            if outputActivity {
                self.onOutputActivity?()
            }
            self.onNeedsDisplay?()
            if stateChange {
                self.onStateChange?()
            }
            if endingSuppressed {
                self.onRenderingSuppressedChange?(true)
            }
        }
    }

    private func canUseDirectASCIIGroundFastPath(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        guard textEncoding == .utf8,
              textDecoder.canDecodeDirectASCII,
              parser.state == VT_STATE_GROUND,
              model.canUseASCIIGroundFastPath
        else {
            return false
        }

        return true
    }

    private func canUseDirectUTF8WideGroundFastPath(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        guard !bytes.isEmpty,
              textEncoding == .utf8,
              textDecoder.canDecodeDirectASCII,
              parser.state == VT_STATE_GROUND,
              model.canUseKnownWideUTF8GroundFastPath
        else {
            return false
        }

        return true
    }

    private func consumeKittyGraphicsPayloadPrefix(_ bytes: UnsafeBufferPointer<UInt8>) -> KittyGraphicsConsumeResult? {
        guard textEncoding == .utf8,
              parser.state == VT_STATE_GROUND
        else {
            return nil
        }

        if pendingKittyGraphicsBytes.isEmpty {
            if bytes.count == 2,
               bytes[0] == 0x1B,
               bytes[1] == UInt8(ascii: "_") {
                pendingKittyGraphicsBytes.append(contentsOf: bytes)
                pendingKittyGraphicsSearchStart = max(pendingKittyGraphicsBytes.count - 1, 0)
                return KittyGraphicsConsumeResult(consumed: bytes.count, deferredJob: nil)
            }
            guard bytes.count >= 3,
                  bytes[0] == 0x1B,
                  bytes[1] == UInt8(ascii: "_"),
                  bytes[2] == UInt8(ascii: "G")
            else {
                return nil
            }
        }

        if pendingKittyGraphicsBytes.isEmpty {
            if let terminatorOffset = asciiSTTerminatorOffset(in: bytes) {
                let payloadBytes = UnsafeBufferPointer(start: bytes.baseAddress!.advanced(by: 2), count: terminatorOffset - 2)
                let deferredJob = model.handleKittyGraphicsAPCPayload(payloadBytes)
                return KittyGraphicsConsumeResult(consumed: terminatorOffset + 2, deferredJob: deferredJob)
            }
            pendingKittyGraphicsBytes.append(contentsOf: bytes)
            pendingKittyGraphicsSearchStart = max(pendingKittyGraphicsBytes.count - 1, 0)
            return KittyGraphicsConsumeResult(consumed: bytes.count, deferredJob: nil)
        }

        let existingCount = pendingKittyGraphicsBytes.count
        pendingKittyGraphicsBytes.append(contentsOf: bytes)
        let searchStart = max(0, min(pendingKittyGraphicsSearchStart, max(pendingKittyGraphicsBytes.count - 1, 0)))
        if let relativeTerminatorOffset = pendingKittyGraphicsBytes.withUnsafeBufferPointer({ buffer -> Int? in
            guard searchStart < buffer.count else { return nil }
            let slice = UnsafeBufferPointer(
                start: buffer.baseAddress!.advanced(by: searchStart),
                count: buffer.count - searchStart
            )
            return asciiSTTerminatorOffset(in: slice)
        }) {
            let terminatorOffset = searchStart + relativeTerminatorOffset
            let payloadStart = 2
            let payloadCount = terminatorOffset - payloadStart
            var deferredJob: TerminalModel.DeferredKittyImagePayloadJob?
            if payloadCount > 0 {
                let payloadSlice = pendingKittyGraphicsBytes[payloadStart..<(payloadStart + payloadCount)]
                payloadSlice.withUnsafeBufferPointer { buffer in
                    deferredJob = model.handleKittyGraphicsAPCPayload(buffer)
                }
            }
            let consumedFromPendingChunk = max(0, min(bytes.count, terminatorOffset + 2 - existingCount))
            pendingKittyGraphicsBytes.removeAll(keepingCapacity: true)
            pendingKittyGraphicsSearchStart = 0
            return KittyGraphicsConsumeResult(consumed: consumedFromPendingChunk, deferredJob: deferredJob)
        }
        pendingKittyGraphicsSearchStart = max(pendingKittyGraphicsBytes.count - 1, 0)
        return KittyGraphicsConsumeResult(consumed: bytes.count, deferredJob: nil)
    }

    private func asciiSTTerminatorOffset(in bytes: UnsafeBufferPointer<UInt8>) -> Int? {
        guard let base = bytes.baseAddress, bytes.count >= 2 else { return nil }
        let terminatorByte = Int32(0x1B)
        var searchPointer: UnsafePointer<UInt8>? = base
        var bytesRemaining = bytes.count

        while let currentPointer = searchPointer, bytesRemaining >= 2 {
            guard let foundPointer = memchr(currentPointer, terminatorByte, bytesRemaining - 1)
                .map({ UnsafePointer<UInt8>($0.assumingMemoryBound(to: UInt8.self)) }) else {
                return nil
            }
            let offset = base.distance(to: foundPointer)
            if foundPointer[1] == UInt8(ascii: "\\") {
                return offset
            }
            let nextPointer = foundPointer.advanced(by: 1)
            searchPointer = nextPointer
            bytesRemaining = bytes.count - base.distance(to: nextPointer)
        }
        return nil
    }

    private func asciiSTTerminatorOffset(in bytes: [UInt8]) -> Int? {
        bytes.withUnsafeBufferPointer(asciiSTTerminatorOffset)
    }

    private func consumeDirectUTF8WideGroundFastPath(_ bytes: UnsafeBufferPointer<UInt8>) -> Int {
        guard let baseAddress = bytes.baseAddress, !bytes.isEmpty else { return 0 }

        var index = 0
        while index < bytes.count {
            let asciiInput = UnsafeBufferPointer(start: baseAddress.advanced(by: index), count: bytes.count - index)
            let asciiConsumed = model.consumeGroundASCIIBytesFastPathPrefix(asciiInput)
            if asciiConsumed > 0 {
                index += asciiConsumed
                continue
            }

            let remainingCount = bytes.count - index
            ensureCodepointBufferCapacity(requiredCount: remainingCount / 3)

            var bytesConsumed = 0
            let decodedCount = codepointBuffer.withUnsafeMutableBufferPointer { buffer -> Int in
                guard let outputBase = buffer.baseAddress else { return 0 }
                return Int(
                    utf8_decoder_decode_common_wide_three_byte_prefix(
                        baseAddress.advanced(by: index),
                        remainingCount,
                        outputBase,
                        buffer.count,
                        &bytesConsumed
                    )
                )
            }

            if decodedCount > 0 {
                codepointBuffer.withUnsafeBufferPointer { buffer in
                    model.handleKnownDoubleWidthCodepointRun(
                        UnsafeBufferPointer(start: buffer.baseAddress, count: decodedCount)
                    )
                }
                index += bytesConsumed
                continue
            }

            if model.consumeGroundExecuteFastPath(UInt32(baseAddress[index])) {
                index += 1
                continue
            }

            break
        }

        return index
    }

    private func beginParserScrollOutBatch() {
        precondition(!isBatchingParserScrollOut, "Parser scroll-out batching must not be nested")
        isBatchingParserScrollOut = true
        pendingParserScrollOutRows.removeAll(keepingCapacity: true)
        pendingParserScrollOffsetDelta = 0
    }

    private func endParserScrollOutBatch() {
        isBatchingParserScrollOut = false
        pendingParserScrollOutRows.removeAll(keepingCapacity: true)
        pendingParserScrollOffsetDelta = 0
    }

    private func discardPendingParserScrollOutBatch() {
        pendingParserScrollOutRows.removeAll(keepingCapacity: true)
        pendingParserScrollOffsetDelta = 0
    }

    private func flushPendingParserScrollOutBatch() {
        guard !pendingParserScrollOutRows.isEmpty else { return }
        scrollback.appendRows(pendingParserScrollOutRows)
        if scrollOffset > 0 {
            scrollOffset += pendingParserScrollOffsetDelta
        }
        pendingParserScrollOutRows.removeAll(keepingCapacity: true)
        pendingParserScrollOffsetDelta = 0
    }

    private func recordSemanticScrolledRow(_ row: ScrollbackBuffer.BufferedRow) {
        let rowText = Self.semanticText(forScrolledRow: row)
        callbackLock.withLock {
            guard semanticScrolledTextSink != nil else { return }
            if let pending = pendingSemanticScrolledRow {
                var completed = pending.text
                if !row.isWrapped {
                    completed.append("\n")
                }
                pendingSemanticScrolledTextChunks.append(completed)
            }
            pendingSemanticScrolledRow = PendingSemanticScrolledRow(text: rowText)
        }
    }

    private func flushPendingSemanticScrolledRowAgainstCurrentGridLocked() {
        let nextIsWrapped = model.rows > 0 && model.grid.isWrapped(0)
        callbackLock.withLock {
            guard semanticScrolledTextSink != nil,
                  let pending = pendingSemanticScrolledRow else { return }
            var completed = pending.text
            if !nextIsWrapped {
                completed.append("\n")
            }
            pendingSemanticScrolledTextChunks.append(completed)
            pendingSemanticScrolledRow = nil
        }
    }

    // MARK: - Resize

    func resize(rows: Int, cols: Int) {
        let appliedBeforeResize = ptyResizeLock.withLock { appliedPTYSize }
        var rolledBackToBaseline = false

        let (oldRows, oldCols) = lock.withWriteLock { () -> (Int, Int) in
            let oldRows = model.rows
            let oldCols = model.cols
            if rows != oldRows || cols != oldCols {
                // Presentation transitions can trigger multiple resizes while the
                // same completed output is being reflowed across views. Commit any
                // pending recent scrollback rows before mutating the grid so the
                // resize operates on a stable history boundary instead of mixing
                // transient recent rows with newly trimmed rows from the resize.
                scrollback.flushPendingRows()

                // If a coalesced transient resize round-trip returns to the exact PTY size
                // before the child was notified and before any PTY output arrived, restore
                // the pre-coalesce grid atomically so TUIs ignoring same-size SIGWINCH never
                // suffer cropped rows/columns or row-index drift.
                if let checkpoint = coalescedResizeCheckpoint,
                   checkpoint.baselineRows == rows,
                   checkpoint.baselineCols == cols,
                   appliedBeforeResize?.rows == rows,
                   appliedBeforeResize?.cols == cols {
                    if checkpoint.windowAddedScrollbackRowCount > 0 {
                        _ = scrollback.popLastRows(count: checkpoint.windowAddedScrollbackRowCount)
                    }
                    if oldCols != cols {
                        _ = scrollback.reflow(oldCols: oldCols, newCols: cols)
                    }
                    if !checkpoint.savedOriginalBoundaryRows.isEmpty {
                        for row in checkpoint.savedOriginalBoundaryRows {
                            scrollback.appendRow(
                                ScrollbackBuffer.BufferedRow(
                                    cells: row.cells,
                                    cellCount: row.cells.count,
                                    isWrapped: row.isWrapped,
                                    encodingHint: .unknown
                                )
                            )
                        }
                        scrollback.flushPendingRows()
                    }
                    model.restoreCoalescedResizeSnapshot(checkpoint.modelSnapshot)
                    resizeTrimmedScrollbackRowCount = min(
                        checkpoint.initialResizeTrimmedScrollbackRowCount,
                        scrollback.rowCount
                    )
                    coalescedResizeCheckpoint = nil
                    if appScrollSelectionTracker != nil {
                        dropAppScrollSelectionLocked()
                    }
                    scrollOffset = 0
                    rolledBackToBaseline = true
                    return (oldRows, oldCols)
                }

                // Open a short-lived pre-coalesce checkpoint when stepping away from the
                // currently applied PTY geometry.
                if coalescedResizeCheckpoint == nil,
                   let applied = appliedBeforeResize,
                   applied.rows == oldRows,
                   applied.cols == oldCols {
                    coalescedResizeCheckpoint = CoalescedResizeCheckpoint(
                        baselineRows: oldRows,
                        baselineCols: oldCols,
                        modelSnapshot: model.captureCoalescedResizeSnapshot(),
                        initialResizeTrimmedScrollbackRowCount: resizeTrimmedScrollbackRowCount,
                        windowAddedScrollbackRowCount: 0,
                        didExtractBoundaryLine: false,
                        savedOriginalBoundaryRows: []
                    )
                }

                // Re-wrap scrollback content when column width changes so that
                // previously soft-wrapped lines are joined and re-wrapped at the
                // new width instead of being displayed at the old width.
                // When the top row of the primary grid is itself a soft-wrapped
                // continuation of scrollback's last row, extract that trailing
                // logical line from scrollback so it reflows seamlessly with the grid.
                var leadingScrolledPrefix: [Cell] = []
                var leadingPrefixFromResizeTrim = false
                var leadingPrefixFromWindowAdded = false
                if cols != oldCols {
                    let joinsAcrossBoundary = model.primaryGridStartsSoftWrapped && scrollback.rowCount > 0
                    if joinsAcrossBoundary,
                       var checkpoint = coalescedResizeCheckpoint,
                       !checkpoint.didExtractBoundaryLine,
                       oldCols == checkpoint.baselineCols,
                       checkpoint.windowAddedScrollbackRowCount == 0 {
                        checkpoint.savedOriginalBoundaryRows = scrollback.trailingLogicalLineRows()
                        checkpoint.didExtractBoundaryLine = true
                        coalescedResizeCheckpoint = checkpoint
                    }
                    let trackedWindowInput = coalescedResizeCheckpoint?.windowAddedScrollbackRowCount ?? 0
                    let resizeTrimmedBeforeReflow = resizeTrimmedScrollbackRowCount
                    let reflowResult = scrollback.reflow(
                        oldCols: oldCols,
                        newCols: cols,
                        extractingTrailingLogicalLine: joinsAcrossBoundary,
                        trackedTrailingRowCount: resizeTrimmedBeforeReflow
                    )
                    resizeTrimmedScrollbackRowCount = reflowResult.trackedTrailingOutputRowCount
                    if var checkpoint = coalescedResizeCheckpoint {
                        // Track how many trailing rows added during this coalescing window
                        // survived the reflow. When trackedWindowInput matches resizeTrimmedBeforeReflow
                        // exactly (and no pre-window boundary rows diverged), reuse reflowResult directly;
                        // otherwise invalidate the checkpoint conservatively so rollback can never duplicate
                        // or lose scrollback rows.
                        if trackedWindowInput == 0 {
                            checkpoint.windowAddedScrollbackRowCount = 0
                            leadingPrefixFromWindowAdded = checkpoint.didExtractBoundaryLine && joinsAcrossBoundary
                        } else if trackedWindowInput == resizeTrimmedBeforeReflow &&
                                  checkpoint.initialResizeTrimmedScrollbackRowCount == 0 {
                            checkpoint.windowAddedScrollbackRowCount = reflowResult.trackedTrailingOutputRowCount
                            leadingPrefixFromWindowAdded = reflowResult.extractedTrailingFromTrackedSuffix
                        } else {
                            coalescedResizeCheckpoint = nil
                        }
                        if coalescedResizeCheckpoint != nil {
                            coalescedResizeCheckpoint = checkpoint
                        }
                    }
                    if let extracted = reflowResult.extractedTrailingCells {
                        leadingScrolledPrefix = extracted
                        leadingPrefixFromResizeTrim = reflowResult.extractedTrailingFromTrackedSuffix
                    }
                }
                let accounting = model.resize(
                    newRows: rows,
                    newCols: cols,
                    leadingScrolledPrefix: leadingScrolledPrefix,
                    leadingPrefixFromResizeTrim: leadingPrefixFromResizeTrim,
                    pullScrollbackRows: { [self] requestedCount in
                        let maxPull = min(requestedCount, self.resizeTrimmedScrollbackRowCount)
                        guard maxPull > 0 else { return [] }
                        let popped = self.scrollback.popLastRows(count: maxPull)
                        self.resizeTrimmedScrollbackRowCount = max(0, self.resizeTrimmedScrollbackRowCount - popped.count)
                        if var checkpoint = self.coalescedResizeCheckpoint {
                            if popped.count <= checkpoint.windowAddedScrollbackRowCount {
                                checkpoint.windowAddedScrollbackRowCount -= popped.count
                                self.coalescedResizeCheckpoint = checkpoint
                            } else {
                                self.coalescedResizeCheckpoint = nil
                            }
                        }
                        return popped
                    }
                )
                if leadingPrefixFromResizeTrim {
                    resizeTrimmedScrollbackRowCount += accounting.leadingTrimmedRowCount
                }
                resizeTrimmedScrollbackRowCount += accounting.viewportTrimmedRowCount
                resizeTrimmedScrollbackRowCount = min(resizeTrimmedScrollbackRowCount, scrollback.rowCount)
                if var checkpoint = coalescedResizeCheckpoint {
                    if leadingPrefixFromWindowAdded {
                        checkpoint.windowAddedScrollbackRowCount += accounting.leadingTrimmedRowCount
                    }
                    checkpoint.windowAddedScrollbackRowCount += accounting.viewportTrimmedRowCount
                    if checkpoint.windowAddedScrollbackRowCount > scrollback.rowCount {
                        // Scrollback capacity evicted window rows; cannot roll back losslessly.
                        coalescedResizeCheckpoint = nil
                    } else {
                        coalescedResizeCheckpoint = checkpoint
                    }
                }
                // Reflow changes what every tracked row means.
                if appScrollSelectionTracker != nil {
                    dropAppScrollSelectionLocked()
                }
                // After resize, snap to the latest content so the user sees
                // the current terminal output, not stale scrollback.
                scrollOffset = 0
            }
            return (oldRows, oldCols)
        }

        if rows != oldRows || cols != oldCols {
            hookManager?.notifyResize(terminalID: id)
            hookManager?.updateGridDimensions(terminalID: id, rows: rows, cols: cols)
            if rolledBackToBaseline {
                cancelPendingPTYResize(clearForceNotify: true)
            } else {
                scheduleCoalescedPTYResize(rows: rows, cols: cols)
            }
            scheduleMainCallbacks(needsDisplay: true, stateChange: true)
        }
    }

    func notifyCurrentSizeChanged() {
        cancelPendingPTYResize(clearForceNotify: true)
        lock.withWriteLock {
            coalescedResizeCheckpoint = nil
        }
        let currentSize = lock.withReadLock {
            (rows: model.rows, cols: model.cols)
        }
        guard currentSize.rows > 0, currentSize.cols > 0 else { return }
        pty.resize(rows: UInt16(currentSize.rows), cols: UInt16(currentSize.cols))
        ptyResizeLock.withLock {
            appliedPTYSize = currentSize
        }
        scheduleMainCallbacks(needsDisplay: true)
    }

    func notifyFocusChanged(_ isFocused: Bool) {
        lock.withWriteLock {
            model.notifyFocusChanged(isFocused)
        }
    }

    // MARK: - Scrollback Navigation

    /// Scroll up (view older content). Returns true if the offset changed.
    @discardableResult
    func scrollUp(lines: Int) -> Bool {
        let changed = lock.withWriteLock {
            let maxOffset = scrollback.rowCount
            let newOffset = min(maxOffset, scrollOffset + lines)
            if newOffset != scrollOffset {
                scrollOffset = newOffset
                return true
            }
            return false
        }
        if changed {
            scheduleMainCallbacks(needsDisplay: true)
        }
        return changed
    }

    /// Scroll down (view newer content). Returns true if the offset changed.
    @discardableResult
    func scrollDown(lines: Int) -> Bool {
        let changed = lock.withWriteLock {
            let newOffset = max(0, scrollOffset - lines)
            if newOffset != scrollOffset {
                scrollOffset = newOffset
                return true
            }
            return false
        }
        if changed {
            scheduleMainCallbacks(needsDisplay: true)
        }
        return changed
    }

    /// Where the viewport sits in the history, read in one piece.
    struct ScrollPosition: Equatable {
        let scrollOffset: Int
        let scrollbackRowCount: Int
        let viewRows: Int
    }

    /// Move the viewport by whole lines, towards older rows for a positive count, and report
    /// where it ended. The move is measured from the rows on screen now, so output that
    /// arrived since the last frame cannot displace it.
    func scroll(byLines lines: Int) -> (position: ScrollPosition, changed: Bool) {
        let result = lock.withWriteLock { () -> (position: ScrollPosition, changed: Bool) in
            let scrollbackRowCount = scrollback.rowCount
            let (sum, overflow) = scrollOffset.addingReportingOverflow(lines)
            let unclamped = overflow ? (lines > 0 ? Int.max : 0) : sum
            let newOffset = max(0, min(scrollbackRowCount, unclamped))
            let changed = newOffset != scrollOffset
            scrollOffset = newOffset
            return (ScrollPosition(scrollOffset: newOffset,
                                   scrollbackRowCount: scrollbackRowCount,
                                   viewRows: model.rows),
                    changed)
        }
        if result.changed {
            scheduleMainCallbacks(needsDisplay: true)
        }
        return result
    }

    /// Set the scroll offset to an absolute value (used by NSScroller drag).
    func setScrollOffset(_ offset: Int) {
        let changed = lock.withWriteLock {
            let maxOffset = scrollback.rowCount
            let newOffset = max(0, min(maxOffset, offset))
            guard newOffset != scrollOffset else { return false }
            scrollOffset = newOffset
            return true
        }
        if changed {
            scheduleMainCallbacks(needsDisplay: true)
        }
    }

    /// Scroll to the very bottom (resume normal operation).
    func scrollToBottom() {
        let changed = lock.withWriteLock {
            guard scrollOffset != 0 else { return false }
            scrollOffset = 0
            return true
        }
        if changed {
            scheduleMainCallbacks(needsDisplay: true)
        }
    }

    func scrollToTop() {
        let changed = lock.withWriteLock {
            let target = scrollback.rowCount
            guard scrollOffset != target else { return false }
            scrollOffset = target
            return true
        }
        if changed {
            scheduleMainCallbacks(needsDisplay: true)
        }
    }

    // MARK: - Selection Attached to Application-Scrolled Text

    struct AppScrollSelectionState: Equatable {
        let generation: UInt64
        let globalShift: Int
        let movingBand: Range<Int>?
        let joinCount: Int
    }

    /// True when the application, not pterm's scrollback, decides what the screen shows.
    var applicationOwnsScrolling: Bool {
        lock.withReadLock { model.isAlternateScreen || model.mouseReporting != .none }
    }

    /// Starts following text for a selection. Selection rows are global rows at this moment.
    func beginAppScrollSelectionTracking() -> AppScrollSelectionState {
        lock.withWriteLock {
            let rows = model.rows
            let frame = (0..<rows).map { AppScrollRowHash.hash(cells: model.grid.rowCells($0)) }
            let rowBytes = max(model.cols, 1) * MemoryLayout<Cell>.stride
            appScrollSelectionTracker = AppScrollSelectionTracker(
                frame: frame,
                baseGlobalRow: scrollback.totalEvictedRows + scrollback.rowCount,
                maximumCapturedRows: max(rows, scrollback.maximumCapacityBytes / rowBytes),
                row: capturedRowLocked
            )
            appScrollTrackedAlternateScreen = model.isAlternateScreen
            appScrollCursorWasVisible = model.cursor.visible
            appScrollUpdateWasSuppressed = terminalRenderingSuppressed
            appScrollSelectionGeneration &+= 1
            appScrollWheelPacer = AppScrollWheelPacer()
            appScrollWheelSent = nil
            appScrollWheelScrollingUp = nil
            appScrollWheelOldestUnanswered = nil
            appScrollOutputPace = AppScrollOutputPace()
            return appScrollSelectionStateLocked()
        }
    }

    func endAppScrollSelectionTracking() {
        let wheel = lock.withWriteLock { () -> Data? in
            dropAppScrollSelectionLocked()
            return takeAppScrollWheelToSendLocked()
        }
        if let wheel { sendInput(wheel) }
    }

    /// Sends wheel notches to the application. While a selection follows its text, they go in
    /// steps that keep consecutive frames overlapping.
    func sendApplicationWheel(report: Data, button: Int, count: Int) {
        let wheel = lock.withWriteLock { () -> Data? in
            guard appScrollSelectionTracker != nil else {
                return Self.repeated(report, count: count)
            }
            appScrollWheelReport = report
            appScrollWheelScrollingUp = (button == MouseReportEncoder.wheelUpButton, ProcessInfo.processInfo.systemUptime)
            prepareAppScrollWheelLocked(notches: appScrollWheelPacer.add(button: button, count: count))
            return takeAppScrollWheelToSendLocked()
        }
        if let wheel { sendInput(wheel) }
    }

    private static func repeated(_ report: Data, count: Int) -> Data {
        var data = Data(capacity: report.count * count)
        for _ in 0..<count { data.append(report) }
        return data
    }

    private func takeAppScrollWheelToSendLocked() -> Data? {
        defer { appScrollWheelToSend = nil }
        return appScrollWheelToSend
    }

    private func prepareAppScrollWheelLocked(notches: Int) {
        guard notches > 0, let report = appScrollWheelReport else { return }
        appScrollOutputPace.noteRepaintBoundary()
        appScrollWheelToSend = (appScrollWheelToSend ?? Data()) + Self.repeated(report, count: notches)
        appScrollWheelToken &+= 1
        let token = appScrollWheelToken
        let now = ProcessInfo.processInfo.systemUptime
        appScrollWheelSent = (appScrollSelectionTracker?.globalShift ?? 0, now, token)
        appScrollWheelOldestUnanswered = appScrollWheelOldestUnanswered ?? now
        if let direction = appScrollWheelScrollingUp {
            appScrollWheelScrollingUp = (direction.isUp, now)
        }
        DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + appScrollWheelPacer.responseTimeout) { [weak self] in
            guard let self else { return }
            let wheel = self.lock.withWriteLock { () -> Data? in
                guard token == self.appScrollWheelToken, self.appScrollSelectionTracker != nil else { return nil }
                self.prepareAppScrollWheelLocked(notches: self.appScrollWheelPacer.responseTimedOut())
                return self.takeAppScrollWheelToSendLocked()
            }
            if let wheel { self.sendInput(wheel) }
        }
    }

    /// One wheel event can take an application several repaints, so the next step waits until
    /// the output pauses. Going on after the first one would stack the steps into one jump.
    private func appScrollFrameSettledLocked(tracker: AppScrollSelectionTracker) {
        guard appScrollWheelPacer.isAwaitingRepaint, let sent = appScrollWheelSent,
              tracker.globalShift != sent.shift else { return }
        appScrollWheelToken &+= 1
        let token = appScrollWheelToken
        // Steps sent after a timeout have not been answered either, so the time an application
        // takes is measured from the oldest one. From the latest it would look far too short.
        let latency = ProcessInfo.processInfo.systemUptime - (appScrollWheelOldestUnanswered ?? sent.uptime)
        appScrollWheelOldestUnanswered = nil
        DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + appScrollOutputPace.settlePause) { [weak self] in
            guard let self else { return }
            let wheel = self.lock.withWriteLock { () -> Data? in
                guard token == self.appScrollWheelToken, let tracker = self.appScrollSelectionTracker else { return nil }
                self.prepareAppScrollWheelLocked(notches: self.appScrollWheelPacer.repaintSettled(
                    rowsMoved: abs(tracker.globalShift - sent.shift),
                    movingRows: tracker.movingBand?.count ?? self.model.rows,
                    latency: latency
                ))
                return self.takeAppScrollWheelToSendLocked()
            }
            if let wheel { self.sendInput(wheel) }
        }
    }

    /// Where a row last known at `shift` and `joinCount` is in `state`.
    func appScrollGlobalRow(ofRow row: Int, atShift shift: Int, joinCount: Int, in state: AppScrollSelectionState) -> Int {
        lock.withReadLock {
            appScrollSelectionTracker?.globalRow(ofRow: row, atShift: shift, joinCount: joinCount,
                                                 toShift: state.globalShift, toJoinCount: state.joinCount) ?? row
        }
    }

    func appScrollSelectionState() -> AppScrollSelectionState {
        lock.withReadLock { appScrollSelectionStateLocked() }
    }

    private func appScrollSelectionStateLocked() -> AppScrollSelectionState {
        AppScrollSelectionState(
            generation: appScrollSelectionGeneration,
            globalShift: appScrollSelectionTracker?.globalShift ?? 0,
            movingBand: appScrollSelectionTracker?.movingBand,
            joinCount: appScrollSelectionTracker?.joinCount ?? 0
        )
    }

    private func capturedRowLocked(_ gridRow: Int) -> AppScrollSelectionTracker.CapturedRow {
        AppScrollSelectionTracker.CapturedRow(
            cells: Array(model.grid.rowCells(gridRow)),
            isWrapped: model.grid.isWrapped(gridRow)
        )
    }

    /// Called after each read. A repaint is known to be finished where the application
    /// shows the cursor again after hiding it. Applications that never hide it are settled
    /// by a pause in their output instead: the reads of one repaint arrive back to back.
    private func followAppScrollFrameLocked(output: UnsafeBufferPointer<UInt8>) {
        guard var tracker = appScrollSelectionTracker else { return }
        appScrollOutputPace.noteRead(atUptime: ProcessInfo.processInfo.systemUptime)
        // Moving between the primary and alternate screens swaps the whole text.
        guard model.isAlternateScreen == appScrollTrackedAlternateScreen else {
            dropAppScrollSelectionLocked()
            return
        }
        let cursorVisible = model.cursor.visible
        // One read can hold a whole repaint, hiding and showing the cursor within it.
        let repaintFinished = cursorVisible && (!appScrollCursorWasVisible || Self.contains(Self.showCursorSequence, in: output))
        appScrollCursorWasVisible = cursorVisible
        let updateEnded = (appScrollUpdateWasSuppressed && !terminalRenderingSuppressed)
            || Self.contains(Self.endSynchronizedUpdateSequence, in: output)
        appScrollUpdateWasSuppressed = terminalRenderingSuppressed
        if repaintFinished || updateEnded {
            appScrollOutputPace.noteRepaintBoundary()
        }
        // A hidden cursor or a synchronized update marks a repaint in progress.
        guard cursorVisible, !terminalRenderingSuppressed else {
            scheduleAppScrollSettleLocked()
            return
        }
        let frame = appScrollFrameLocked()
        let base = scrollback.totalEvictedRows + scrollback.rowCount
        tracker.follow(frame: frame, baseGlobalRow: base, activeRow: repaintFinished ? nil : model.cursor.row)
        appScrollSelectionTracker = tracker
        if repaintFinished {
            settleAppScrollFrameLocked()
        } else {
            scheduleAppScrollSettleLocked()
        }
    }

    private static let showCursorSequence = Array("\u{1B}[?25h".utf8)
    private static let endSynchronizedUpdateSequence = Array("\u{1B}[?2026l".utf8)

    private static func contains(_ sequence: [UInt8], in output: UnsafeBufferPointer<UInt8>) -> Bool {
        guard let base = output.baseAddress else { return false }
        return memmem(base, output.count, sequence, sequence.count) != nil
    }

    private func appScrollFrameLocked() -> [UInt64] {
        (0..<model.rows).map { AppScrollRowHash.hash(cells: model.grid.rowCells($0)) }
    }

    private func settleAppScrollFrameLocked() {
        guard var tracker = appScrollSelectionTracker else { return }
        let frame = appScrollFrameLocked()
        let base = scrollback.totalEvictedRows + scrollback.rowCount
        tracker.follow(frame: frame, baseGlobalRow: base, activeRow: nil)
        var scrollingUp: Bool?
        if let wheel = appScrollWheelScrollingUp,
           ProcessInfo.processInfo.systemUptime - wheel.uptime <= max(Self.appScrollWheelMinimumAttributionInterval, appScrollWheelPacer.responseTimeout) {
            scrollingUp = wheel.isUp
        }
        guard tracker.settle(frame: frame, baseGlobalRow: base, scrollingUp: scrollingUp, row: capturedRowLocked) else {
            dropAppScrollSelectionLocked()
            return
        }
        appScrollSelectionTracker = tracker
        appScrollFrameSettledLocked(tracker: tracker)
    }

    /// Notches still queued go out at once: the scrolling continues without a selection.
    private func dropAppScrollSelectionLocked() {
        appScrollSelectionTracker = nil
        appScrollSelectionGeneration &+= 1
        appScrollWheelToken &+= 1
        if let report = appScrollWheelReport {
            let remaining = appScrollWheelPacer.takeAll()
            if remaining > 0 {
                appScrollWheelToSend = (appScrollWheelToSend ?? Data()) + Self.repeated(report, count: remaining)
            }
        }
    }

    private func scheduleAppScrollSettleLocked() {
        appScrollSettleToken &+= 1
        let token = appScrollSettleToken
        DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + appScrollOutputPace.settlePause) { [weak self] in
            guard let self else { return }
            var wheel: Data?
            let settled = self.lock.withWriteLock { () -> Bool in
                guard token == self.appScrollSettleToken, self.appScrollSelectionTracker != nil else { return false }
                self.settleAppScrollFrameLocked()
                wheel = self.takeAppScrollWheelToSendLocked()
                return true
            }
            if let wheel { self.sendInput(wheel) }
            if settled {
                self.renderSnapshotCacheLock.withLock { self.cachedRenderSnapshotVersion = 0 }
                self.scheduleMainCallbacks(needsDisplay: true)
            }
        }
    }

    /// True if an application's own selection highlight still shows on `selection`. Rows off
    /// the screen cannot be checked, so only visible rows can disprove it.
    func applicationHighlights(_ selection: TerminalSelection, paintedWith looks: Set<CellLook>) -> Bool {
        lock.withReadLock {
            let base = scrollback.totalEvictedRows + scrollback.rowCount
            guard selection.start.row - base < model.rows, selection.end.row - base >= 0 else { return true }
            let rows = max(selection.start.row - base, 0)...min(selection.end.row - base, model.rows - 1)
            for gridRow in rows {
                let first = gridRow == selection.start.row - base ? selection.start.col : 0
                let last = gridRow == selection.end.row - base ? selection.end.col : model.cols - 1
                guard first <= last else { continue }
                for col in first...min(last, model.cols - 1)
                where looks.contains(CellLook(model.grid.cell(at: gridRow, col: col).attributes)) {
                    return true
                }
            }
            return false
        }
    }

    /// How a cell is painted behind its text, which is what a selection highlight changes.
    struct CellLook: Hashable {
        let background: TerminalColor
        let inverse: Bool

        init(_ attributes: CellAttributes) {
            background = attributes.background
            inverse = attributes.inverse
        }

        var isPlain: Bool { background == .default && !inverse }
    }

    /// What the screen looks like before a click, to tell what the click highlighted.
    struct ScreenBackgrounds {
        fileprivate let cols: Int
        fileprivate let cells: [(look: CellLook, codepoint: UInt32)]
        var firstGlobalRow: Int

        /// A highlight paints over text and leaves it alone. Anything else that changes a
        /// background, such as an overlay or new output, brings text of its own.
        fileprivate func wasHighlighted(_ cell: Cell, gridRow: Int, col: Int) -> Bool {
            let index = gridRow * cols + col
            guard cells.indices.contains(index) else { return false }
            let look = CellLook(cell.attributes)
            return !look.isPlain && look != cells[index].look
                && Self.text(cell.codepoint) == Self.text(cells[index].codepoint)
        }

        /// A cell that was never written and a space read the same.
        private static func text(_ codepoint: UInt32) -> UInt32 {
            codepoint == 0 ? 0x20 : codepoint
        }
    }

    func screenBackgrounds() -> ScreenBackgrounds {
        lock.withReadLock {
            var cells: [(look: CellLook, codepoint: UInt32)] = []
            cells.reserveCapacity(model.rows * model.cols)
            for row in 0..<model.rows {
                for col in 0..<model.cols {
                    let cell = model.grid.cell(at: row, col: col)
                    cells.append((CellLook(cell.attributes), cell.codepoint))
                }
            }
            return ScreenBackgrounds(cols: model.cols, cells: cells,
                                     firstGlobalRow: scrollback.totalEvictedRows + scrollback.rowCount)
        }
    }

    /// How an application painted the highlight on `selection` since `before`. Applications choose
    /// their own highlight, and also color cells for other reasons, such as a logo or a diff,
    /// so a background says nothing until a selection is seen to have put it there.
    func applicationHighlightLooks(in selection: TerminalSelection, since before: ScreenBackgrounds) -> Set<CellLook> {
        lock.withReadLock {
            let base = scrollback.totalEvictedRows + scrollback.rowCount
            let offset = base - before.firstGlobalRow
            guard selection.start.row - base < model.rows, selection.end.row - base >= 0 else { return [] }
            var looks = Set<CellLook>()
            for gridRow in max(selection.start.row - base, 0)...min(selection.end.row - base, model.rows - 1) {
                let first = gridRow == selection.start.row - base ? selection.start.col : 0
                let last = min(gridRow == selection.end.row - base ? selection.end.col : model.cols - 1, model.cols - 1)
                guard first <= last else { continue }
                for col in first...last {
                    let cell = model.grid.cell(at: gridRow, col: col)
                    if before.wasHighlighted(cell, gridRow: gridRow + offset, col: col) {
                        looks.insert(CellLook(cell.attributes))
                    }
                }
            }
            return looks
        }
    }

    /// What an application highlighted around a row since `before`. How a double or triple click
    /// expands is the application's choice, so the cells it repainted say what it selected.
    /// Their color alone would not: a line of a colored block looks like its neighbors. A cell
    /// painted with a highlight seen earlier counts too, as it may have been selected already.
    func applicationHighlightSelection(atGlobalRow globalRow: Int,
                                       since before: ScreenBackgrounds,
                                       paintedWith looks: Set<CellLook>) -> TerminalSelection? {
        lock.withReadLock {
            let base = scrollback.totalEvictedRows + scrollback.rowCount
            let offset = base - before.firstGlobalRow
            func changedColumns(_ row: Int) -> [Int] {
                (0..<model.cols).filter { col in
                    let cell = model.grid.cell(at: row, col: col)
                    return looks.contains(CellLook(cell.attributes))
                        || before.wasHighlighted(cell, gridRow: row + offset, col: col)
                }
            }
            let gridRow = globalRow - base
            guard (0..<model.rows).contains(gridRow), !changedColumns(gridRow).isEmpty else { return nil }
            var top = gridRow
            while top > 0, !changedColumns(top - 1).isEmpty { top -= 1 }
            var bottom = gridRow
            while bottom < model.rows - 1, !changedColumns(bottom + 1).isEmpty { bottom += 1 }
            guard let firstCol = changedColumns(top).first, let lastCol = changedColumns(bottom).last else { return nil }
            return TerminalSelection(anchor: GridPosition(row: base + top, col: firstCol),
                                     active: GridPosition(row: base + bottom, col: lastCol),
                                     mode: .normal)
        }
    }

    /// The text of an application's selection. Where its rows are in sight, only the cells it
    /// highlighted count: applications leave out what is not meant to be copied, such as the
    /// line numbers of a code listing, and the highlight is what says so.
    func applicationSelectedText(for selection: TerminalSelection, paintedWith looks: Set<CellLook>) -> String {
        lock.withReadLock {
            let base = scrollback.totalEvictedRows + scrollback.rowCount
            let cols = model.cols
            let start = selection.start
            let end = selection.end
            var result = ""
            for globalRow in start.row...end.row {
                let gridRow = globalRow - base
                let row: AppScrollSelectionTracker.CapturedRow?
                if (0..<model.rows).contains(gridRow) {
                    let visible = capturedRowLocked(gridRow)
                    row = appScrollSelectionTracker?.capturedRow(atGlobalRow: globalRow, ifCovers: visible, gridRow: gridRow) ?? visible
                } else {
                    row = appScrollSelectionTracker?.capturedRow(atGlobalRow: globalRow)
                }
                guard let row else { continue }
                let first = globalRow == start.row ? start.col : 0
                let last = globalRow == end.row ? end.col : cols - 1
                guard first <= last else { continue }
                let cells = Array(row.cells[min(first, row.cells.count)..<min(last + 1, row.cells.count)])
                let highlighted = cells.filter { looks.contains(CellLook($0.attributes)) }
                let rowCells = highlighted.isEmpty ? cells : highlighted
                Self.appendCells(in: rowCells, from: 0, through: max(rowCells.count - 1, 0), to: &result)
                if globalRow < end.row {
                    Self.trimTrailingSpaces(from: &result)
                    let next = globalRow + 1 - base
                    let nextIsWrapped = (0..<model.rows).contains(next)
                        ? model.grid.isWrapped(next)
                        : appScrollSelectionTracker?.capturedRow(atGlobalRow: globalRow + 1)?.isWrapped ?? false
                    if !nextIsWrapped { result.append("\n") }
                }
            }
            return result
        }
    }

    func debugAppScrollSettlePauseForTesting() -> TimeInterval {
        lock.withReadLock { appScrollOutputPace.settlePause }
    }

    /// Settles what is on the screen now, without waiting for the output to pause.
    func debugSettleAppScrollFrameForTesting() {
        lock.withWriteLock { settleAppScrollFrameLocked() }
    }

    private func extractTextLocked(selection: TerminalSelection,
                                   tracker: AppScrollSelectionTracker) -> String {
        guard !selection.isEmpty, let band = tracker.movingBand else { return "" }
        let cols = model.cols
        let baseGlobalRow = scrollback.totalEvictedRows + scrollback.rowCount
        // Visible rows of the moving band are always read from the screen, the only copy
        // that cannot be stale. The rest comes from what was stored on the way past.
        func capturedRow(atGlobalRow globalRow: Int) -> AppScrollSelectionTracker.CapturedRow? {
            let gridRow = globalRow - baseGlobalRow
            guard band.contains(gridRow) else { return tracker.capturedRow(atGlobalRow: globalRow) }
            return tracker.capturedRow(atGlobalRow: globalRow, ifCovers: capturedRowLocked(gridRow), gridRow: gridRow)
        }
        // Rows beyond the scrolled text are fixed rows, which are not part of the selection.
        let visible = (baseGlobalRow + band.lowerBound)...(baseGlobalRow + band.upperBound - 1)
        let extent = tracker.scrolledTextGlobalRowExtent ?? visible
        let start = selection.start
        let end = selection.end
        let firstRow = max(start.row, min(extent.lowerBound, visible.lowerBound))
        let lastRow = min(end.row, max(extent.upperBound, visible.upperBound))
        guard firstRow <= lastRow else { return "" }

        var result = ""
        var rowIndex = firstRow
        while rowIndex <= lastRow {
            guard let row = capturedRow(atGlobalRow: rowIndex) else {
                var missing = 0
                while rowIndex <= lastRow, capturedRow(atGlobalRow: rowIndex) == nil {
                    missing += 1
                    rowIndex += 1
                }
                if tracker.isUndisplayed(globalRow: rowIndex - 1) {
                    result.append("[pterm: rows passed by a fast scroll were never displayed]")
                } else {
                    result.append("[pterm: \(missing) rows are no longer held]")
                }
                if rowIndex <= lastRow { result.append("\n") }
                continue
            }
            let columnStart: Int
            let columnEnd: Int
            switch selection.mode {
            case .normal:
                columnStart = rowIndex == start.row ? start.col : 0
                columnEnd = rowIndex == end.row ? end.col : max(cols - 1, 0)
            case .rectangular:
                columnStart = start.col
                columnEnd = min(end.col, cols - 1)
            }
            Self.appendCells(in: row.cells, from: columnStart, through: columnEnd, to: &result)
            if rowIndex < lastRow {
                Self.trimTrailingSpaces(from: &result)
                let nextIsWrapped = capturedRow(atGlobalRow: rowIndex + 1)?.isWrapped ?? false
                if selection.mode == .rectangular || !nextIsWrapped {
                    result.append("\n")
                }
            }
            rowIndex += 1
        }
        return result
    }

    // MARK: - Selection Coordinate Conversion

    /// Create a word selection at the given viewport position, returning global absolute rows.
    /// Works correctly for both scrollback and live grid rows.
    func wordSelectionAtViewportPosition(_ pos: GridPosition) -> TerminalSelection? {
        lock.withReadLock {
            let scrollbackCount = scrollback.rowCount
            let evicted = scrollback.totalEvictedRows
            let dimensions = visibleGridDimensionsLocked()
            let firstVisibleAbsoluteRow = scrollOffset > 0
                ? max(0, scrollbackCount - scrollOffset)
                : scrollbackCount
            let absoluteRow = firstVisibleAbsoluteRow + pos.row

            // Get the cells for this row
            let cells: [Cell]
            if absoluteRow < scrollbackCount {
                cells = scrollback.getRow(at: absoluteRow) ?? []
            } else {
                let gridRow = absoluteRow - scrollbackCount
                guard gridRow >= 0, gridRow < dimensions.rows else { return nil }
                var rowCells: [Cell] = []
                rowCells.reserveCapacity(dimensions.cols)
                for col in 0..<dimensions.cols {
                    rowCells.append(model.grid.cell(at: gridRow, col: col))
                }
                cells = rowCells
            }
            guard !cells.isEmpty else { return nil }

            // Find word boundaries
            var colStart = pos.col
            while colStart > 0, colStart - 1 < cells.count {
                if TerminalSelection.isWordDelimiter(cells[colStart - 1].codepoint) { break }
                colStart -= 1
            }
            var colEnd = pos.col
            while colEnd < cells.count - 1 {
                if TerminalSelection.isWordDelimiter(cells[colEnd + 1].codepoint) { break }
                colEnd += 1
            }

            let globalRow = evicted + absoluteRow
            return TerminalSelection(
                anchor: GridPosition(row: globalRow, col: colStart),
                active: GridPosition(row: globalRow, col: colEnd),
                mode: .normal
            )
        }
    }

    /// Convert a viewport row to a global absolute row that is stable across scrolling and buffer eviction.
    func viewportRowToGlobalRow(_ viewportRow: Int) -> Int {
        lock.withReadLock {
            let scrollbackCount = scrollback.rowCount
            let evicted = scrollback.totalEvictedRows
            let firstVisibleAbsoluteRow = scrollOffset > 0
                ? max(0, scrollbackCount - scrollOffset)
                : scrollbackCount
            return evicted + firstVisibleAbsoluteRow + viewportRow
        }
    }

    /// The global rows of the first and the last row the terminal holds, scrollback included.
    func entireBufferExtent() -> (firstGlobalRow: Int, lastGlobalRow: Int, cols: Int) {
        lock.withReadLock {
            let dimensions = visibleGridDimensionsLocked()
            let first = scrollback.totalEvictedRows
            return (first, first + scrollback.rowCount + dimensions.rows - 1, dimensions.cols)
        }
    }

    /// Convert a global absolute row back to a viewport row, or nil if not visible.
    func globalRowToViewportRow(_ globalRow: Int) -> Int? {
        lock.withReadLock {
            let scrollbackCount = scrollback.rowCount
            let evicted = scrollback.totalEvictedRows
            let dimensions = visibleGridDimensionsLocked()
            let firstVisibleAbsoluteRow = scrollOffset > 0
                ? max(0, scrollbackCount - scrollOffset)
                : scrollbackCount
            let firstVisibleGlobal = evicted + firstVisibleAbsoluteRow
            let viewportRow = globalRow - firstVisibleGlobal
            guard viewportRow >= 0, viewportRow < dimensions.rows else { return nil }
            return viewportRow
        }
    }

    // MARK: - Thread-Safe Model Access

    /// Execute a block with read access to the terminal model.
    func withModel<T>(_ block: (TerminalModel) -> T) -> T {
        lock.withReadLock {
            block(model)
        }
    }

    /// Execute a block with read access to model, scrollback, and scroll state.
    func withViewport<T>(_ block: (TerminalModel, ScrollbackBuffer, Int) -> T) -> T {
        lock.withReadLock {
            block(model, scrollback, scrollOffset)
        }
    }

    func snapshotViewport() -> ViewportSnapshot {
        lock.withReadLock {
            let dimensions = visibleGridDimensionsLocked()
            let rows = dimensions.rows
            let cols = dimensions.cols
            let scrollbackRowCount = scrollback.rowCount
            let offset = scrollOffset
            let grid = model.grid.snapshot()

            var scrollbackRows: [[Cell]] = []
            var scrollbackRowHasData: [Bool] = []
            if offset > 0 {
                scrollbackRows = Array(repeating: [], count: rows)
                scrollbackRowHasData = Array(repeating: false, count: rows)
                let firstAbsolute = max(0, scrollbackRowCount - offset)
                for row in 0..<rows {
                    let absoluteRow = firstAbsolute + row
                    guard absoluteRow >= 0, absoluteRow < scrollbackRowCount else { continue }
                    var rowBuffer: [Cell] = []
                    scrollbackRowHasData[row] = scrollback.getRow(at: absoluteRow, into: &rowBuffer)
                    scrollbackRows[row] = rowBuffer
                }
            }

            return ViewportSnapshot(
                rows: rows,
                cols: cols,
                cursor: model.cursor,
                scrollOffset: offset,
                scrollbackRowCount: scrollbackRowCount,
                grid: grid,
                scrollbackRows: scrollbackRows,
                scrollbackRowHasData: scrollbackRowHasData
            )
        }
    }

    func captureRenderSnapshot() -> RenderSnapshot {
        let expectedVersion = currentRenderContentVersion
        if let cached = renderSnapshotCacheLock.withLock({
            cachedRenderSnapshotVersion == expectedVersion ? cachedRenderSnapshot : nil
        }) {
            return cached
        }
        let snapshot = lock.withReadLock {
            buildRenderSnapshotLocked()
        }
        renderSnapshotCacheLock.withLock {
            cachedRenderSnapshot = snapshot
            cachedRenderSnapshotVersion = snapshot.contentVersion
        }
        return snapshot
    }

    private func buildRenderSnapshotLocked() -> RenderSnapshot {
        let dimensions = visibleGridDimensionsLocked()
        let rows = dimensions.rows
        let cols = dimensions.cols
        var cursor = model.cursor
        if rows > 0, cols > 0 {
            cursor.clamp(rows: rows, cols: cols)
        } else {
            cursor.row = 0
            cursor.col = 0
            cursor.visible = false
        }
        let reverseVideo = model.reverseVideoEnabled
        let offset = scrollOffset
        let scrollbackCount = scrollback.rowCount
        let evicted = scrollback.totalEvictedRows
        let firstVisibleAbsoluteRow = offset > 0
            ? max(0, scrollbackCount - offset)
            : scrollbackCount
        let firstVisibleGlobalRow = evicted + firstVisibleAbsoluteRow

        var renderRows: [RenderRowSnapshot] = []
        renderRows.reserveCapacity(rows)
        var scrollbackRowBuffer: [Cell] = []
        scrollbackRowBuffer.reserveCapacity(cols)
        for row in 0..<rows {
            let absoluteRow = firstVisibleAbsoluteRow + row
            if absoluteRow < scrollbackCount {
                scrollbackRowBuffer.removeAll(keepingCapacity: true)
                _ = scrollback.getRow(at: absoluteRow, into: &scrollbackRowBuffer)
                // Pad scrollback rows to the current column count.
                // Scrollback rows may have fewer cells than the current viewport
                // if the terminal was resized wider after the row was stored
                // (e.g., transitioning from split view to focused view).
                if scrollbackRowBuffer.count < cols {
                    scrollbackRowBuffer.append(contentsOf:
                        repeatElement(.empty, count: cols - scrollbackRowBuffer.count))
                }
                renderRows.append(
                    RenderRowSnapshot(
                        cells: scrollbackRowBuffer,
                        lineAttribute: .singleWidth,
                        isWrapped: scrollback.isRowWrapped(at: absoluteRow)
                    )
                )
                continue
            }

            let gridRow = absoluteRow - scrollbackCount
            var cells = Array(model.grid.rowCells(gridRow))
            if cells.isEmpty {
                cells = Array(repeating: .empty, count: cols)
            } else if cells.count < cols {
                cells.append(contentsOf: repeatElement(.empty, count: cols - cells.count))
            }
            renderRows.append(
                RenderRowSnapshot(
                    cells: cells,
                    lineAttribute: model.grid.lineAttribute(at: gridRow),
                    isWrapped: model.grid.isWrapped(gridRow)
                )
            )
        }
        let hasInlineImages = renderRows.contains { row in
            row.cells.contains { $0.hasInlineImage }
        }
        let inlineImagePlacements = hasInlineImages
            ? TerminalInlineImageSupport.detectPlacements(in: renderRows, ownerID: id)
            : []

        let contentVersion = currentRenderContentVersion
        return RenderSnapshot(
            contentVersion: contentVersion,
            rows: rows,
            cols: cols,
            cursor: cursor,
            reverseVideo: reverseVideo,
            scrollOffset: offset,
            scrollbackRowCount: scrollbackCount,
            firstVisibleAbsoluteRow: firstVisibleAbsoluteRow,
            firstVisibleGlobalRow: firstVisibleGlobalRow,
            ownerID: id,
            hasInlineImages: hasInlineImages,
            inlineImagePlacements: inlineImagePlacements,
            visibleRows: renderRows,
            appScrollSelectionShift: appScrollSelectionTracker?.globalShift ?? 0
        )
    }

    func captureRenderSnapshotIfAvailable() -> RenderSnapshot? {
        let expectedVersion = currentRenderContentVersion
        let cachedState = renderSnapshotCacheLock.withLock {
            (cachedRenderSnapshot, cachedRenderSnapshotVersion)
        }
        if let cached = cachedState.0, cachedState.1 == expectedVersion {
            return cached
        }
        let snapshot = lock.tryWithReadLock {
            buildRenderSnapshotLocked()
        }
        if let snapshot {
            renderSnapshotCacheLock.withLock {
                cachedRenderSnapshot = snapshot
                cachedRenderSnapshotVersion = snapshot.contentVersion
            }
            return snapshot
        }
        return cachedState.0
    }

    func selectedText(for selection: TerminalSelection) -> String {
        lock.withReadLock {
            // Once the text has moved, the rows may be anywhere, also back where they began.
            if let tracker = appScrollSelectionTracker, tracker.movingBand != nil {
                return extractTextLocked(selection: selection, tracker: tracker)
            }
            let dimensions = visibleGridDimensionsLocked()
            let scrollbackCount = scrollback.rowCount
            let evicted = scrollback.totalEvictedRows
            let totalBufferRows = scrollbackCount + dimensions.rows
            // Convert global absolute selection to buffer-relative for text extraction
            let bufferSelection = selection.offsetRows(by: -evicted)
                .clampedToRowRange(0..<totalBufferRows)
            guard !bufferSelection.isEmpty else { return "" }
            return Self.extractTextFromBuffer(
                selection: bufferSelection,
                scrollback: scrollback,
                scrollbackCount: scrollbackCount,
                gridRows: dimensions.rows,
                cols: dimensions.cols,
                grid: model.grid
            )
        }
    }

    func allText() -> String {
        lock.withReadLock {
            let dimensions = visibleGridDimensionsLocked()
            let totalRows = scrollback.rowCount + dimensions.rows
            guard totalRows > 0 else { return "" }

            return extractionScratchLock.withLock {
                var result = ""
                result.reserveCapacity(Self.suggestedAllTextReserveCapacity(totalRows: totalRows, cols: dimensions.cols))
                textExtractionGridRowBuffer.reserveCapacity(dimensions.cols)
                textExtractionScrollbackRowBuffer.reserveCapacity(dimensions.cols)

                for absoluteRow in 0..<totalRows {
                    let isScrollbackRow = absoluteRow < scrollback.rowCount
                    let cells: [Cell]
                    if isScrollbackRow {
                        _ = scrollback.getRow(at: absoluteRow, into: &textExtractionScrollbackRowBuffer)
                        cells = textExtractionScrollbackRowBuffer
                    } else {
                        let gridRow = absoluteRow - scrollback.rowCount
                        textExtractionGridRowBuffer.removeAll(keepingCapacity: true)
                        textExtractionGridRowBuffer.append(contentsOf: model.grid.rowCells(gridRow))
                        cells = textExtractionGridRowBuffer
                    }

                    let maxColumn = max(dimensions.cols - 1, 0)
                    if absoluteRow < totalRows - 1 {
                        let nextIsWrapped: Bool
                        if absoluteRow + 1 < scrollback.rowCount {
                            nextIsWrapped = scrollback.isRowWrapped(at: absoluteRow + 1)
                        } else if absoluteRow + 1 < totalRows {
                            let nextGridRow = absoluteRow + 1 - scrollback.rowCount
                            nextIsWrapped = model.grid.isWrapped(nextGridRow)
                        } else {
                            nextIsWrapped = false
                        }
                        if let textEndColumn = Self.lastNonSpaceColumn(in: cells, through: maxColumn) {
                            Self.appendCells(in: cells, from: 0, through: textEndColumn, to: &result)
                        }
                        if !nextIsWrapped {
                            result.append("\n")
                        }
                    } else {
                        Self.appendCells(in: cells, from: 0, through: maxColumn, to: &result)
                    }
                }

                return result
            }
        }
    }

    func textBaseline() -> TextBaseline {
        lock.withReadLock {
            let dimensions = visibleGridDimensionsLocked()
            let totalRows = scrollback.rowCount + dimensions.rows
            guard totalRows > 0 else {
                return TextBaseline(absoluteLastRow: nil, lastRowCharacterCount: 0)
            }
            let absoluteLastRow = scrollback.totalEvictedRows + totalRows - 1

            return extractionScratchLock.withLock {
                textExtractionGridRowBuffer.reserveCapacity(dimensions.cols)
                textExtractionScrollbackRowBuffer.reserveCapacity(dimensions.cols)
                var lastRowText = textForAbsoluteRowLocked(
                    totalRows - 1,
                    totalRows: totalRows,
                    cols: dimensions.cols,
                    includeLineEnding: false
                )
                Self.trimTrailingSpaces(from: &lastRowText)
                return TextBaseline(absoluteLastRow: absoluteLastRow, lastRowCharacterCount: lastRowText.count)
            }
        }
    }

    func textSinceBaseline(_ baseline: TextBaseline, maxCharacters: Int) -> String {
        guard maxCharacters > 0 else { return "" }
        return lock.withReadLock {
            let dimensions = visibleGridDimensionsLocked()
            let totalRows = scrollback.rowCount + dimensions.rows
            guard totalRows > 0 else { return "" }

            return extractionScratchLock.withLock {
                var result = ""
                result.reserveCapacity(min(maxCharacters, max(dimensions.cols, 1) * min(totalRows, 128)))
                textExtractionGridRowBuffer.reserveCapacity(dimensions.cols)
                textExtractionScrollbackRowBuffer.reserveCapacity(dimensions.cols)

                let currentFirstAbsoluteRow = scrollback.totalEvictedRows
                let firstRow = {
                    guard let baselineAbsoluteLastRow = baseline.absoluteLastRow else {
                        return 0
                    }
                    return min(max(baselineAbsoluteLastRow - currentFirstAbsoluteRow, 0), totalRows - 1)
                }()
                for absoluteRow in firstRow..<totalRows {
                    var rowText = textForAbsoluteRowLocked(
                        absoluteRow,
                        totalRows: totalRows,
                        cols: dimensions.cols,
                        includeLineEnding: absoluteRow < totalRows - 1
                    )
                    if absoluteRow == firstRow,
                       let baselineAbsoluteLastRow = baseline.absoluteLastRow,
                       baselineAbsoluteLastRow >= currentFirstAbsoluteRow,
                       baseline.lastRowCharacterCount > 0,
                       baseline.lastRowCharacterCount < rowText.count {
                        let start = rowText.index(rowText.startIndex, offsetBy: baseline.lastRowCharacterCount)
                        rowText = String(rowText[start...])
                    } else if absoluteRow == firstRow,
                              let baselineAbsoluteLastRow = baseline.absoluteLastRow,
                              baselineAbsoluteLastRow >= currentFirstAbsoluteRow,
                              baseline.lastRowCharacterCount >= rowText.count {
                        rowText = ""
                    }

                    guard !rowText.isEmpty else { continue }
                    result.append(rowText)
                    if result.count > maxCharacters {
                        let start = result.index(result.endIndex, offsetBy: -maxCharacters)
                        result = String(result[start...])
                    }
                }

                return result
            }
        }
    }

    private func textForAbsoluteRowLocked(
        _ absoluteRow: Int,
        totalRows: Int,
        cols: Int,
        includeLineEnding: Bool
    ) -> String {
        let cells: [Cell]
        if absoluteRow < scrollback.rowCount {
            _ = scrollback.getRow(at: absoluteRow, into: &textExtractionScrollbackRowBuffer)
            cells = textExtractionScrollbackRowBuffer
        } else {
            let gridRow = absoluteRow - scrollback.rowCount
            textExtractionGridRowBuffer.removeAll(keepingCapacity: true)
            textExtractionGridRowBuffer.append(contentsOf: model.grid.rowCells(gridRow))
            cells = textExtractionGridRowBuffer
        }

        let maxColumn = max(cols - 1, 0)
        var result = ""
        result.reserveCapacity(cols + 1)
        if includeLineEnding {
            if let textEndColumn = Self.lastNonSpaceColumn(in: cells, through: maxColumn) {
                Self.appendCells(in: cells, from: 0, through: textEndColumn, to: &result)
            }
            let nextIsWrapped: Bool
            if absoluteRow + 1 < scrollback.rowCount {
                nextIsWrapped = scrollback.isRowWrapped(at: absoluteRow + 1)
            } else if absoluteRow + 1 < totalRows {
                let nextGridRow = absoluteRow + 1 - scrollback.rowCount
                nextIsWrapped = model.grid.isWrapped(nextGridRow)
            } else {
                nextIsWrapped = false
            }
            if !nextIsWrapped {
                result.append("\n")
            }
        } else {
            Self.appendCells(in: cells, from: 0, through: maxColumn, to: &result)
        }
        return result
    }

    /// Extract visible viewport text, limited to the specified maximum number of lines.
    func viewportText(maxLines: Int = 100) -> String {
        lock.withReadLock {
            let dimensions = visibleGridDimensionsLocked()
            let rows = dimensions.rows
            let cols = dimensions.cols
            guard rows > 0, cols > 0 else { return "" }

            let linesToExtract = min(maxLines, rows)
            let scrollbackCount = scrollback.rowCount
            let offset = scrollOffset
            let firstVisibleAbsoluteRow = offset > 0
                ? max(0, scrollbackCount - offset)
                : scrollbackCount

            return extractionScratchLock.withLock {
                var result = ""
                result.reserveCapacity(linesToExtract * cols)
                textExtractionGridRowBuffer.reserveCapacity(cols)
                textExtractionScrollbackRowBuffer.reserveCapacity(cols)

                for i in 0..<linesToExtract {
                    let absoluteRow = firstVisibleAbsoluteRow + i
                    let cells: [Cell]
                    if absoluteRow < scrollbackCount {
                        _ = scrollback.getRow(at: absoluteRow, into: &textExtractionScrollbackRowBuffer)
                        cells = textExtractionScrollbackRowBuffer
                    } else {
                        let gridRow = absoluteRow - scrollbackCount
                        textExtractionGridRowBuffer.removeAll(keepingCapacity: true)
                        textExtractionGridRowBuffer.append(contentsOf: model.grid.rowCells(gridRow))
                        cells = textExtractionGridRowBuffer
                    }

                    let maxColumn = max(cols - 1, 0)
                    if let textEndColumn = Self.lastNonSpaceColumn(in: cells, through: maxColumn) {
                        Self.appendCells(in: cells, from: 0, through: textEndColumn, to: &result)
                    }
                    if i < linesToExtract - 1 {
                        result.append("\n")
                    }
                }

                return result
            }
        }
    }

    func findMatches(for query: String) -> [SearchMatch] {
        let needle = query.lowercased()
        guard !needle.isEmpty else { return [] }

        return lock.withReadLock {
            let dimensions = visibleGridDimensionsLocked()
            return extractionScratchLock.withLock {
                var matches: [SearchMatch] = []
                matches.reserveCapacity(Self.suggestedSearchReserveCapacity(scrollbackRows: scrollback.rowCount))
                textExtractionScrollbackRowBuffer.reserveCapacity(dimensions.cols)
                searchColumnBuffer.reserveCapacity(dimensions.cols)
                for row in 0..<scrollback.rowCount {
                    if scrollback.getRow(at: row, into: &textExtractionScrollbackRowBuffer) {
                        Self.appendMatches(
                            in: textExtractionScrollbackRowBuffer,
                            row: row,
                            query: needle,
                            columnsBuffer: &searchColumnBuffer,
                            to: &matches
                        )
                    }
                }

                textExtractionGridRowBuffer.reserveCapacity(dimensions.cols)
                for row in 0..<dimensions.rows {
                    textExtractionGridRowBuffer.removeAll(keepingCapacity: true)
                    for col in 0..<dimensions.cols {
                        textExtractionGridRowBuffer.append(model.grid.cell(at: row, col: col))
                    }
                    Self.appendMatches(
                        in: textExtractionGridRowBuffer,
                        row: scrollback.rowCount + row,
                        query: needle,
                        columnsBuffer: &searchColumnBuffer,
                        to: &matches
                    )
                }

                return matches
            }
        }
    }

    func revealSearchMatch(_ match: SearchMatch) -> TerminalSelection {
        let globalRow = lock.withWriteLock { () -> Int in
            let scrollbackCount = scrollback.rowCount
            let evicted = scrollback.totalEvictedRows
            let visibleRows = visibleGridDimensionsLocked().rows

            // Calculate scroll offset to center the match in the viewport
            if match.absoluteRow < scrollbackCount {
                let idealOffset = scrollbackCount - match.absoluteRow + visibleRows / 2
                scrollOffset = max(0, min(scrollbackCount, idealOffset))
            } else {
                // Match is in the live grid area
                let gridRow = match.absoluteRow - scrollbackCount
                if gridRow < visibleRows {
                    // Already visible when scrolled to bottom
                    scrollOffset = 0
                } else {
                    scrollOffset = 0
                }
            }
            return evicted + match.absoluteRow
        }

        scheduleMainCallbacks(needsDisplay: true)

        return TerminalSelection(
            anchor: GridPosition(row: globalRow, col: match.startCol),
            active: GridPosition(row: globalRow, col: match.endCol),
            mode: .normal
        )
    }

    func detectedLink(at position: GridPosition) -> DetectedLink? {
        lock.withReadLock {
            let rows = visibleRowsLocked()
            guard position.row >= 0, position.row < rows.count else { return nil }

            let row = rows[position.row]
            let projection = Self.projectVisibleText(from: row.cells)
            guard !projection.text.isEmpty,
                  position.col >= 0,
                  let characterIndex = projection.characterIndexByColumn[position.col],
                  let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else {
                return nil
            }

            let nsText = projection.text as NSString
            let searchRange = NSRange(location: 0, length: nsText.length)
            for match in detector.matches(in: projection.text, options: [], range: searchRange) {
                guard let url = match.url,
                      NSLocationInRange(characterIndex, match.range) else {
                    continue
                }
                let originalText = nsText.substring(with: match.range)

                // Reverse-map NSRange character indices to column positions
                let matchStart = match.range.location
                let matchEnd = matchStart + match.range.length - 1
                guard let startCol = projection.columnByCharacterIndex[matchStart],
                      let endCol = projection.columnByCharacterIndex[matchEnd] else {
                    continue
                }
                return DetectedLink(url: url, originalText: originalText,
                                    startCol: startCol, endCol: endCol)
            }
            return nil
        }
    }

    func detectedImagePlaceholder(at position: GridPosition) -> DetectedImagePlaceholder? {
        lock.withReadLock {
            let visibleRows = visibleRowsLocked().map { row in
                RenderRowSnapshot(
                    cells: row.cells,
                    lineAttribute: row.lineAttribute,
                    isWrapped: row.isWrapped
                )
            }
            for placement in TerminalInlineImageSupport.detectPlacements(in: visibleRows, ownerID: id)
            where placement.row == position.row && position.col >= placement.startCol && position.col <= placement.endCol {
                return DetectedImagePlaceholder(
                    ownerID: placement.ownerID,
                    index: placement.index,
                    originalText: placement.originalText,
                    startCol: placement.startCol,
                    endCol: placement.endCol
                )
            }
            return nil
        }
    }

    func detectedManagedImageFile(at position: GridPosition) -> DetectedManagedImageFile? {
        lock.withReadLock {
            let rows = visibleRowsLocked()
            guard position.row >= 0, position.row < rows.count else { return nil }

            // Find the logical line spanning wrapped rows that contains position.row.
            // isWrapped means "this row is a continuation of the previous row".
            var lineStartRow = position.row
            while lineStartRow > 0 && rows[lineStartRow].isWrapped {
                lineStartRow -= 1
            }
            var lineEndRow = position.row
            while lineEndRow < rows.count - 1 && rows[lineEndRow + 1].isWrapped {
                lineEndRow += 1
            }

            // Concatenate cells across wrapped rows and build a unified projection.
            let cols = rows[position.row].cells.count
            var allCells: [Cell] = []
            allCells.reserveCapacity((lineEndRow - lineStartRow + 1) * cols)
            for r in lineStartRow...lineEndRow {
                allCells.append(contentsOf: rows[r].cells)
            }
            let projection = Self.projectVisibleText(from: allCells)
            guard !projection.text.isEmpty else { return nil }

            // The hovered column in the unified cell array.
            let unifiedCol = (position.row - lineStartRow) * cols + position.col
            guard unifiedCol >= 0,
                  let characterIndex = projection.characterIndexByColumn[unifiedCol] else {
                return nil
            }

            let text = projection.text as NSString
            let searchRange = NSRange(location: 0, length: text.length)
            for match in Self.quotedImagePathRegex.matches(in: projection.text, options: [], range: searchRange) {
                guard match.numberOfRanges >= 2,
                      NSLocationInRange(characterIndex, match.range),
                      let pathRange = Range(match.range(at: 1), in: projection.text) else {
                    continue
                }

                let candidatePath = String(projection.text[pathRange])
                let url = URL(fileURLWithPath: candidatePath).standardizedFileURL
                guard FileManager.default.fileExists(atPath: url.path) else {
                    continue
                }

                let matchStart = match.range.location
                let matchEnd = matchStart + match.range.length - 1
                guard let startCol = projection.columnByCharacterIndex[matchStart],
                      let endCol = projection.columnByCharacterIndex[matchEnd] else {
                    continue
                }

                return DetectedManagedImageFile(
                    url: url,
                    originalText: text.substring(with: match.range),
                    startCol: startCol,
                    endCol: endCol
                )
            }
            return nil
        }
    }

    /// Detect `[Image #N]` text placeholders in visible terminal output.
    func detectedTextImagePlaceholder(at position: GridPosition) -> DetectedTextImagePlaceholder? {
        lock.withReadLock {
            let rows = visibleRowsLocked()
            guard position.row >= 0, position.row < rows.count else { return nil }

            let row = rows[position.row]
            let projection = Self.projectVisibleText(from: row.cells)
            guard !projection.text.isEmpty,
                  position.col >= 0,
                  let characterIndex = projection.characterIndexByColumn[position.col] else {
                return nil
            }

            let text = projection.text as NSString
            let searchRange = NSRange(location: 0, length: text.length)
            for match in Self.textImagePlaceholderRegex.matches(in: projection.text, options: [], range: searchRange) {
                guard match.numberOfRanges >= 2,
                      NSLocationInRange(characterIndex, match.range),
                      let indexRange = Range(match.range(at: 1), in: projection.text) else {
                    continue
                }

                guard let index = Int(projection.text[indexRange]), index > 0 else {
                    continue
                }

                let matchStart = match.range.location
                let matchEnd = matchStart + match.range.length - 1
                guard let startCol = projection.columnByCharacterIndex[matchStart],
                      let endCol = projection.columnByCharacterIndex[matchEnd] else {
                    continue
                }

                return DetectedTextImagePlaceholder(
                    index: index,
                    originalText: text.substring(with: match.range),
                    startCol: startCol,
                    endCol: endCol
                )
            }
            return nil
        }
    }

    private func visibleRowsLocked() -> [ViewportRow] {
        let dimensions = visibleGridDimensionsLocked()
        let scrollbackCount = scrollback.rowCount
        let firstAbsolute = scrollOffset > 0 ? max(0, scrollbackCount - scrollOffset) : scrollbackCount

        var rows: [ViewportRow] = []
        rows.reserveCapacity(dimensions.rows)
        for row in 0..<dimensions.rows {
            let absoluteRow = firstAbsolute + row
            if absoluteRow < scrollbackCount {
                rows.append(ViewportRow(
                    cells: scrollback.getRow(at: absoluteRow) ?? [],
                    isWrapped: scrollback.isRowWrapped(at: absoluteRow),
                    lineAttribute: .singleWidth
                ))
                continue
            }
            let gridRow = absoluteRow - scrollbackCount
            var cells: [Cell] = []
            cells.reserveCapacity(dimensions.cols)
            for col in 0..<dimensions.cols {
                cells.append(model.grid.cell(at: gridRow, col: col))
            }
            rows.append(
                ViewportRow(
                    cells: cells,
                    isWrapped: model.grid.isWrapped(gridRow),
                    lineAttribute: model.grid.lineAttribute(at: gridRow)
                )
            )
        }
        return rows
    }

    private func visibleGridDimensionsLocked() -> (rows: Int, cols: Int) {
        let dimensions = model.grid.readableDimensions()
        if model.rows != dimensions.rows || model.cols != dimensions.cols {
            model.reconcileCachedDimensionsWithActiveGrid()
        }
        return dimensions
    }

    private func scheduleMainCallbacks(
        needsDisplay: Bool = false,
        outputActivity: Bool = false,
        stateChange: Bool = false
    ) {
        let shouldSchedule = callbackLock.withLock {
            let wantsNeedsDisplay = needsDisplay && onNeedsDisplay != nil
            let wantsOutputActivity = outputActivity && onOutputActivity != nil
            let wantsStateChange = stateChange && onStateChange != nil
            if needsDisplay {
                renderContentVersion &+= 1
            }
            guard wantsNeedsDisplay || wantsOutputActivity || wantsStateChange else {
                return false
            }
            pendingNeedsDisplay = pendingNeedsDisplay || wantsNeedsDisplay
            pendingOutputActivity = pendingOutputActivity || wantsOutputActivity
            pendingStateChange = pendingStateChange || wantsStateChange
            if mainCallbacksScheduled {
                return false
            }
            mainCallbacksScheduled = true
            return true
        }

        guard shouldSchedule else { return }

        DispatchQueue.main.async { [weak self] in
            self?.flushScheduledCallbacks()
        }
    }

    private func flushScheduledCallbacks() {
        let callbacks = callbackLock.withLock { () -> (Bool, Bool, Bool) in
            let callbacks = (pendingOutputActivity, pendingNeedsDisplay, pendingStateChange)
            pendingOutputActivity = false
            pendingNeedsDisplay = false
            pendingStateChange = false
            mainCallbacksScheduled = false
            return callbacks
        }

        if callbacks.0 {
            onOutputActivity?()
        }
        if callbacks.1 {
            onNeedsDisplay?()
        }
        if callbacks.2 {
            onStateChange?()
        }
    }

    private func emitSemanticContentIfNeeded() {
        guard let sink = callbackLock.withLock({ semanticContentSink }) else { return }
        sink(allText())
    }

    private func emitSemanticScrolledTextIfNeeded() {
        let emission = callbackLock.withLock { () -> (sink: ((String) -> Void)?, text: String?) in
            guard let sink = semanticScrolledTextSink,
                  !pendingSemanticScrolledTextChunks.isEmpty else {
                return (nil, nil)
            }
            let text = pendingSemanticScrolledTextChunks.joined()
            pendingSemanticScrolledTextChunks.removeAll(keepingCapacity: true)
            return (sink, text)
        }
        guard let sink = emission.sink, let text = emission.text, !text.isEmpty else { return }
        sink(text)
    }

    static func shouldSuppressOutputActivity(forInput data: Data) -> Bool {
        guard !data.isEmpty else { return false }
        return !data.contains(0x0A) && !data.contains(0x0D)
    }

    private func scheduleScrollbackCompaction() {
        let now = ProcessInfo.processInfo.systemUptime
        let timerToSchedule = scrollbackCompactionLock.withLock { () -> DispatchSourceTimer? in
            lastScrollbackActivityUptime = now
            let timer: DispatchSourceTimer
            if let pendingScrollbackCompaction {
                timer = pendingScrollbackCompaction
            } else {
                let created = DispatchSource.makeTimerSource(queue: Self.scrollbackCompactionQueue)
                created.setEventHandler { [weak self] in
                    self?.handleScrollbackCompactionTimerFired()
                }
                pendingScrollbackCompaction = created
                created.resume()
                timer = created
            }
            guard !scrollbackCompactionArmed else {
                return nil
            }
            scrollbackCompactionArmed = true
            return timer
        }
        timerToSchedule?.schedule(
            deadline: .now() + Self.scrollbackCompactionDelay,
            leeway: .milliseconds(50)
        )
    }

    private func cancelPendingScrollbackCompaction() {
        let timer = scrollbackCompactionLock.withLock { () -> DispatchSourceTimer? in
            scrollbackCompactionArmed = false
            return pendingScrollbackCompaction
        }
        timer?.schedule(deadline: .distantFuture)
    }

    private func invalidateScrollbackCompactionTimer() {
        let timer = scrollbackCompactionLock.withLock { () -> DispatchSourceTimer? in
            let timer = pendingScrollbackCompaction
            pendingScrollbackCompaction = nil
            return timer
        }
        timer?.setEventHandler {}
        timer?.cancel()
    }

    @discardableResult
    private func performIdleScrollbackCompaction() -> Bool {
        let didCompact = lock.withWriteLock {
            let didCompact = scrollback.compactIfUnderutilized()
            shrinkIdleCodepointBufferIfNeeded()
            shrinkIdleExtractionScratchIfNeeded()
            return didCompact
        }
        reconcileInlineImageReachability()
        return didCompact
    }

    private func handleScrollbackCompactionTimerFired() {
        enum TimerAction {
            case reschedule(TimeInterval, DispatchSourceTimer)
            case compact
            case none
        }

        let action = scrollbackCompactionLock.withLock { () -> TimerAction in
            guard let timer = pendingScrollbackCompaction, scrollbackCompactionArmed else {
                return .none
            }
            let elapsed = ProcessInfo.processInfo.systemUptime - lastScrollbackActivityUptime
            let remaining = Self.scrollbackCompactionDelay - elapsed
            if remaining > 0 {
                return .reschedule(remaining, timer)
            }
            scrollbackCompactionArmed = false
            return .compact
        }

        switch action {
        case .reschedule(let delay, let timer):
            timer.schedule(deadline: .now() + delay, leeway: .milliseconds(50))
        case .compact:
            _ = performIdleScrollbackCompaction()
        case .none:
            break
        }
    }

    @discardableResult
    func debugCompactScrollbackNow() -> Bool {
        cancelPendingScrollbackCompaction()
        return performIdleScrollbackCompaction()
    }

    func debugPrimeCodepointBufferCapacity(_ requiredCount: Int) {
        lock.withWriteLock {
            ensureCodepointBufferCapacity(requiredCount: requiredCount)
        }
    }

    func debugAppendScrollbackRowForTesting(
        _ cells: ArraySlice<Cell>,
        isWrapped: Bool,
        encodingHint: ScrollbackBuffer.RowEncodingHint = .unknown
    ) {
        lock.withWriteLock {
            scrollback.appendRow(cells, isWrapped: isWrapped, encodingHint: encodingHint)
        }
    }

    func debugReconcileInlineImageReachabilityForTesting() {
        reconcileInlineImageReachability()
    }

    func debugSimulateProcessExitForTesting() {
        auditLogger?.flush()
        reconcileInlineImageReachability()
        onExit?()
    }

    func debugProcessPTYOutputForTesting(_ data: Data, recordAudit: Bool = false) {
        processPTYOutput(data, recordAudit: recordAudit)
    }

    func debugMeasureWriteLockContentionForTesting(readHoldNanoseconds: UInt64) -> UInt64 {
        let writerReady = DispatchSemaphore(value: 0)
        let writerFinished = DispatchSemaphore(value: 0)
        let resultLock = NSLock()
        var waitNanoseconds: UInt64 = 0

        lock.withReadLock {
            DispatchQueue.global(qos: .userInitiated).async {
                writerReady.signal()
                let start = ContinuousClock.now
                self.lock.withWriteLock { }
                let duration = start.duration(to: .now)
                resultLock.lock()
                waitNanoseconds = Self.nanoseconds(for: duration)
                resultLock.unlock()
                writerFinished.signal()
            }

            writerReady.wait()
            if readHoldNanoseconds > 0 {
                let seconds = Double(readHoldNanoseconds) / 1_000_000_000
                Thread.sleep(forTimeInterval: seconds)
            }
        }

        writerFinished.wait()
        resultLock.lock()
        let measured = waitNanoseconds
        resultLock.unlock()
        return measured
    }

    private func ensureCodepointBufferCapacity(requiredCount: Int) {
        guard requiredCount > codepointBuffer.count else { return }
        let minimum = max(Self.minimumCodepointBufferCapacity, requiredCount)
        var newCapacity = max(1, codepointBuffer.count)
        while newCapacity < minimum {
            newCapacity <<= 1
        }
        codepointBuffer = [UInt32](repeating: 0, count: newCapacity)
    }

    private func shrinkIdleCodepointBufferIfNeeded() {
        guard !codepointBuffer.isEmpty else { return }
        codepointBuffer.removeAll(keepingCapacity: false)
    }

    private func scheduleCoalescedPTYResize(rows: Int, cols: Int) {
        cancelPendingPTYResize(clearForceNotify: false)
        var workItem: DispatchWorkItem?
        workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.ptyResizeLock.withLock {
                let shouldNotify = self.pendingPTYResizeForceNotify ||
                    self.appliedPTYSize?.rows != rows ||
                    self.appliedPTYSize?.cols != cols
                self.pendingPTYResizeForceNotify = false
                if shouldNotify {
                    self.pty.resize(rows: UInt16(rows), cols: UInt16(cols))
                    self.appliedPTYSize = (rows, cols)
                }
                if self.pendingPTYResizeWorkItem === workItem {
                    self.pendingPTYResizeWorkItem = nil
                }
            }
            self.lock.withWriteLock {
                self.coalescedResizeCheckpoint = nil
            }
        }
        guard let workItem else { return }
        ptyResizeLock.withLock {
            pendingPTYResizeForceNotify = true
            pendingPTYResizeWorkItem = workItem
        }
        DispatchQueue.main.asyncAfter(
            deadline: .now() + Self.ptyResizeCoalescingDelay,
            execute: workItem
        )
    }

    private func cancelPendingPTYResize(clearForceNotify: Bool = true) {
        let pending = ptyResizeLock.withLock { () -> DispatchWorkItem? in
            if clearForceNotify {
                pendingPTYResizeForceNotify = false
            }
            let workItem = pendingPTYResizeWorkItem
            pendingPTYResizeWorkItem = nil
            return workItem
        }
        pending?.cancel()
    }

    private func shrinkIdleExtractionScratchIfNeeded() {
        extractionScratchLock.withLock {
            textExtractionGridRowBuffer.removeAll(keepingCapacity: false)
            textExtractionScrollbackRowBuffer.removeAll(keepingCapacity: false)
            searchColumnBuffer.removeAll(keepingCapacity: false)
        }
    }

    private func releaseScratchStorageNow() {
        codepointBuffer.removeAll(keepingCapacity: false)
        shrinkIdleExtractionScratchIfNeeded()
    }

    /// Extract text from scrollback + grid using buffer-relative absolute row indices.
    private static func extractTextFromBuffer(
        selection: TerminalSelection,
        scrollback: ScrollbackBuffer,
        scrollbackCount: Int,
        gridRows: Int,
        cols: Int,
        grid: TerminalGrid
    ) -> String {
        guard !selection.isEmpty else { return "" }
        let start = selection.start
        let end = selection.end
        let totalRows = scrollbackCount + gridRows
        guard start.row < totalRows else { return "" }

        var result = ""
        var rowBuffer: [Cell] = []
        rowBuffer.reserveCapacity(cols)

        func getCells(at absoluteRow: Int) -> [Cell] {
            if absoluteRow < scrollbackCount {
                rowBuffer.removeAll(keepingCapacity: true)
                _ = scrollback.getRow(at: absoluteRow, into: &rowBuffer)
                return rowBuffer
            } else {
                let gridRow = absoluteRow - scrollbackCount
                var cells: [Cell] = []
                cells.reserveCapacity(cols)
                for col in 0..<cols {
                    cells.append(grid.cell(at: gridRow, col: col))
                }
                return cells
            }
        }

        func isNextRowWrapped(at absoluteRow: Int) -> Bool {
            let next = absoluteRow + 1
            if next < scrollbackCount {
                return scrollback.isRowWrapped(at: next)
            } else if next < totalRows {
                return grid.isWrapped(next - scrollbackCount)
            }
            return false
        }

        let lastRow = min(end.row, totalRows - 1)
        switch selection.mode {
        case .normal:
            for rowIndex in start.row...lastRow {
                let cells = getCells(at: rowIndex)
                let columnStart = rowIndex == start.row ? start.col : 0
                let columnEnd = rowIndex == end.row ? end.col : max(cols - 1, 0)
                appendCells(in: cells, from: columnStart, through: columnEnd, to: &result)
                if rowIndex < lastRow {
                    trimTrailingSpaces(from: &result)
                    if !isNextRowWrapped(at: rowIndex) {
                        result.append("\n")
                    }
                }
            }
        case .rectangular:
            for rowIndex in start.row...lastRow {
                let cells = getCells(at: rowIndex)
                appendCells(in: cells, from: start.col, through: min(end.col, cols - 1), to: &result)
                if rowIndex < lastRow {
                    trimTrailingSpaces(from: &result)
                    result.append("\n")
                }
            }
        }
        return result
    }

    private static func extractText(selection: TerminalSelection, rows: [ViewportRow], cols: Int) -> String {
        guard !selection.isEmpty, !rows.isEmpty else { return "" }
        let start = selection.start
        let end = selection.end
        guard start.row < rows.count else { return "" }

        var result = ""
        switch selection.mode {
        case .normal:
            for rowIndex in start.row...min(end.row, rows.count - 1) {
                let row = rows[rowIndex]
                let columnStart = rowIndex == start.row ? start.col : 0
                let columnEnd = rowIndex == end.row ? end.col : max(cols - 1, 0)
                appendCells(in: row.cells, from: columnStart, through: columnEnd, to: &result)
                if rowIndex < min(end.row, rows.count - 1) {
                    trimTrailingSpaces(from: &result)
                    if !rows[rowIndex + 1].isWrapped {
                        result.append("\n")
                    }
                }
            }
        case .rectangular:
            for rowIndex in start.row...min(end.row, rows.count - 1) {
                let row = rows[rowIndex]
                appendCells(in: row.cells, from: start.col, through: min(end.col, cols - 1), to: &result)
                if rowIndex < min(end.row, rows.count - 1) {
                    trimTrailingSpaces(from: &result)
                    result.append("\n")
                }
            }
        }
        return result
    }

    private static func extractAllText(rows: [ViewportRow], cols: Int) -> String {
        guard !rows.isEmpty else { return "" }
        var result = ""
        for (index, row) in rows.enumerated() {
            appendCells(in: row.cells, from: 0, through: max(cols - 1, 0), to: &result)
            if index < rows.count - 1 {
                trimTrailingSpaces(from: &result)
                if !rows[index + 1].isWrapped {
                    result.append("\n")
                }
            }
        }
        return result
    }

    private static func lastNonSpaceColumn(in row: [Cell], through end: Int) -> Int? {
        guard !row.isEmpty, end >= 0 else { return nil }
        var column = min(end, row.count - 1)
        while column >= 0 {
            let cell = row[column]
            if cell.isWideContinuation || cell.isWideWrapSpacer || cell.codepoint == 0x20 {
                column -= 1
                continue
            }
            return column
        }
        return nil
    }

    private static func appendCells(in row: [Cell], from start: Int, through end: Int, to output: inout String) {
        guard start <= end else { return }
        for column in start...end {
            guard column >= 0, column < row.count else { continue }
            let cell = row[column]
            if cell.isWideContinuation || cell.isWideWrapSpacer || cell.hasInlineImage { continue }
            output.append(cell.renderedString())
        }
    }

    private static func semanticText(forScrolledRow row: ScrollbackBuffer.BufferedRow) -> String {
        let cells = row.cells
        guard !cells.isEmpty else { return "" }
        let maxColumn = max(min(row.cellCount, cells.count) - 1, 0)
        guard let textEndColumn = lastNonSpaceColumn(in: cells, through: maxColumn) else {
            return ""
        }
        var result = ""
        result.reserveCapacity(textEndColumn + 1)
        appendCells(in: cells, from: 0, through: textEndColumn, to: &result)
        return result
    }

    private static func trimTrailingSpaces(from string: inout String) {
        while string.hasSuffix(" ") {
            string.removeLast()
        }
    }

    private static func suggestedAllTextReserveCapacity(totalRows: Int, cols: Int) -> Int {
        let estimated = max(totalRows * max(cols, 1), cols)
        return min(maxAllTextReserveCapacity, estimated)
    }

    private static func suggestedSearchReserveCapacity(scrollbackRows: Int) -> Int {
        min(maxSearchReserveCapacity, max(16, scrollbackRows / 4))
    }

    private static func nanoseconds(for duration: Duration) -> UInt64 {
        let components = duration.components
        let seconds = UInt64(max(components.seconds, 0))
        let attoseconds = UInt64(max(components.attoseconds, 0))
        return seconds * 1_000_000_000 + attoseconds / 1_000_000_000
    }

    private static func displayDirectoryName(for path: String) -> String {
        let expanded = (path as NSString).expandingTildeInPath
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if expanded == home {
            return "~"
        }
        return URL(fileURLWithPath: expanded).lastPathComponent.precomposedStringWithCanonicalMapping
    }

    private static func findMatches(in cells: [Cell], row: Int, query: String) -> [SearchMatch] {
        var results: [SearchMatch] = []
        var columnsBuffer: [Int] = []
        appendMatches(in: cells, row: row, query: query, columnsBuffer: &columnsBuffer, to: &results)
        return results
    }

    private static func appendMatches(
        in cells: [Cell],
        row: Int,
        query: String,
        columnsBuffer: inout [Int],
        to results: inout [SearchMatch]
    ) {
        var text = ""
        text.reserveCapacity(cells.count)
        columnsBuffer.removeAll(keepingCapacity: true)
        columnsBuffer.reserveCapacity(cells.count)
        for (index, cell) in cells.enumerated() {
            if cell.isWideContinuation || cell.isWideWrapSpacer || cell.hasInlineImage { continue }
            let rendered = cell.renderedString()
            if !rendered.isEmpty {
                text.append(rendered)
                columnsBuffer.append(index)
            }
        }

        let haystack = text.lowercased()
        guard !haystack.isEmpty else { return }

        var start = haystack.startIndex
        while let range = haystack.range(of: query, range: start..<haystack.endIndex) {
            let startOffset = haystack.distance(from: haystack.startIndex, to: range.lowerBound)
            let endOffset = haystack.distance(from: haystack.startIndex, to: range.upperBound) - 1
            if startOffset < columnsBuffer.count, endOffset < columnsBuffer.count {
                results.append(SearchMatch(absoluteRow: row,
                                           startCol: columnsBuffer[startOffset],
                                           endCol: columnsBuffer[endOffset]))
            }
            start = range.upperBound
        }
    }

    private static func projectVisibleText(from cells: [Cell]) -> (text: String, characterIndexByColumn: [Int: Int], columnByCharacterIndex: [Int: Int]) {
        var text = ""
        var colToChar: [Int: Int] = [:]
        var charToCol: [Int: Int] = [:]

        for (column, cell) in cells.enumerated() {
            if cell.isWideContinuation || cell.isWideWrapSpacer || cell.hasInlineImage { continue }
            let rendered = cell.renderedString()
            guard !rendered.isEmpty else { continue }
            // Use UTF-16 offset for NSRange compatibility with NSDataDetector
            let utf16Offset = text.utf16.count
            text.append(rendered)
            colToChar[column] = utf16Offset
            charToCol[utf16Offset] = column
        }

        return (text, colToChar, charToCol)
    }

    static func debugSuggestedAllTextReserveCapacity(totalRows: Int, cols: Int) -> Int {
        suggestedAllTextReserveCapacity(totalRows: totalRows, cols: cols)
    }

    static func debugSuggestedSearchReserveCapacity(scrollbackRows: Int) -> Int {
        suggestedSearchReserveCapacity(scrollbackRows: scrollbackRows)
    }
}

private extension NSLock {
    func withLock<T>(_ body: () -> T) -> T {
        lock()
        defer { unlock() }
        return body()
    }
}
