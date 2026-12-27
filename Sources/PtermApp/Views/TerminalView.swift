import AppKit
import Foundation
import ImageIO
import MetalKit
import QuartzCore

/// NSView subclass that hosts a Metal layer for terminal rendering.
///
/// Handles keyboard input, mouse events (text selection), scroll wheel
/// for scrollback navigation, and delegates rendering to the MetalRenderer.
/// Wrapped inside a TerminalScrollView for native macOS scrollbar behavior.
final class TerminalView: MTKView, NSTextInputClient {
    private struct PendingScrollSyncState {
        let scrollbackRowCount: Int
        let viewRows: Int
        let scrollOffset: Int
        let cellHeight: CGFloat
        let wheelScrollSerial: UInt64
    }

    private enum PreviewPolicy {
        static let maxCommittedTextPreviewCount = 30
        static let pendingIntentTimeout: CFTimeInterval = 0.60
    }

    private enum ResizeNotificationMode {
        case immediateOnly
        case immediateAndDeferred
    }

    private struct MouseReportingState {
        let mode: TerminalModel.MouseReportingMode
        let protocolMode: TerminalModel.MouseProtocol
    }

    private struct CommittedTextPreview {
        enum Kind {
            case fadeIn
            case fadeOut
            /// Hold at full alpha — bridges marked-text-to-grid transition.
            case hold
        }

        let text: String
        let row: Int
        let col: Int
        let columnWidth: Int
        let cursorRow: Int?
        let cursorCol: Int?
        let startedAt: CFTimeInterval
        let duration: CFTimeInterval
        let kind: Kind
    }

    private struct RecentCommittedInsertion {
        let text: String
        let row: Int
        let col: Int
        let columnWidth: Int
    }

    private static let quotedImagePathRegex: NSRegularExpression = {
        let pattern = #"'(/[^']+\.(?:png|jpg|jpeg|gif|bmp|tiff|tif|webp|heic|heif|svg|ico))'"#
        return try! NSRegularExpression(pattern: pattern, options: .caseInsensitive)
    }()

    /// Terminal controller for this view
    var terminalController: TerminalController? {
        willSet {
            guard terminalController !== newValue else { return }
            stopFollowingAppScrolledText()
            teardownController()
        }
        didSet {
            guard terminalController !== oldValue else { return }
            setupController()
        }
    }

    /// Metal renderer
    var renderer: MetalRenderer?
    var shortcutConfiguration: ShortcutConfiguration = .default
    var outputConfirmedInputAnimationsEnabled: Bool = TextInteractionConfiguration.default.outputConfirmedInputAnimation {
        didSet {
            guard !outputConfirmedInputAnimationsEnabled else { return }
            pendingCommittedTextIntents.removeAll(keepingCapacity: false)
        }
    }

    /// Keyboard handler
    private var keyboardHandler: KeyboardHandler?
    var inputFeedbackPlayer: TypewriterKeyClicking = TypewriterKeyClickPlayerFactory.defaultPlayer {
        didSet {
            keyboardHandler = nil
        }
    }
    var typewriterSoundEnabled: Bool = TextInteractionConfiguration.default.typewriterSoundEnabled {
        didSet {
            keyboardHandler = nil
        }
    }
    var outputFrameThrottlingMode: OutputFrameThrottlingMode = TextInteractionConfiguration.default.outputFrameThrottlingMode {
        didSet {
            guard outputFrameThrottlingMode != oldValue else { return }
            requestDisplayUpdate()
            updateOutputPulseTimer()
        }
    }

    /// Callback when user requests to go back to integrated view
    var onBackToIntegrated: (() -> Void)?
    var onBecameFirstResponder: (() -> Void)?
    /// Callback when user Cmd+clicks (maximize/restore in split view)
    var onCmdClick: (() -> Void)?
    /// Label for the Cmd+Click action shown in the context menu.
    /// Mirrors the status bar hint (e.g. "Maximize terminal", "Return to split").
    var cmdClickMenuLabel: String?
    /// Callback when user Shift+Cmd+clicks in split view to stage terminals for reselection.
    var onShiftCommandClick: (() -> Void)?
    /// Tooltip shown when hovering over this terminal (e.g., Cmd+click hint).
    var cmdClickTooltip: String? {
        didSet { toolTip = cmdClickTooltip }
    }
    /// Resolves Kitty graphics protocol `[Image #x]` placeholders to locally stored images.
    var imagePreviewURLProvider: ((UUID, Int) -> URL?)?
    /// Resolves text-based `[Image #N]` placeholders to pasted image URLs.
    var textImagePlaceholderURLProvider: ((UUID, Int) -> URL?)?
    /// Routes dropped files through the same managed-file pipeline as paste.
    var onFileDropURLs: ((TerminalController, [URL]) -> Bool)?
    /// Cancels an active AI Room MCP response wait for this terminal.
    var onCancelAIRoomWait: (() -> Void)?

    /// When true, rendering is demand-driven (only on model changes) instead of 60fps continuous.
    /// Used in split view to avoid overwhelming GPU with many independent display links.
    var demandDrivenRendering: Bool = false {
        didSet {
            isPaused = demandDrivenRendering
            enableSetNeedsDisplay = demandDrivenRendering
            updateCursorBlinkTimer()
            if demandDrivenRendering {
                requestDisplayUpdate()
            }
        }
    }

    /// When true, this view's own draw() does nothing. An external SplitRenderView
    /// handles all rendering into a single MTKView to avoid macOS CAMetalLayer
    /// compositing issues with multiple Metal layers in one window.
    private var splitRenderingSuppressed = false {
        didSet {
            guard splitRenderingSuppressed != oldValue else { return }
            refreshEffectiveRenderingSuppression()
        }
    }
    private var terminalRenderingSuppressed = false {
        didSet {
            guard terminalRenderingSuppressed != oldValue else { return }
            refreshEffectiveRenderingSuppression()
        }
    }
    private(set) var renderingSuppressed: Bool = false {
        didSet {
            guard renderingSuppressed != oldValue else { return }
            updateSuppressedRenderingState()
        }
    }

    /// Border configuration for split-view focus indication (drawn within Metal pipeline).
    var borderConfig: MetalRenderer.BorderConfig?
    var isOutputActive: Bool = false {
        didSet {
            guard isOutputActive != oldValue else { return }
            updateOutputPulseTimer()
            requestDisplayUpdate()
        }
    }
    private var commandModifierActive = false {
        didSet {
            guard commandModifierActive != oldValue else { return }
            requestDisplayUpdate()
        }
    }
    private var commandIdentityHeaderVisible = false {
        didSet {
            guard commandIdentityHeaderVisible != oldValue else { return }
            requestDisplayUpdate()
        }
    }
    private var suppressCommandIdentityHeaderUntilCommandRelease = false {
        didSet {
            guard suppressCommandIdentityHeaderUntilCommandRelease != oldValue else { return }
            requestDisplayUpdate()
        }
    }

    /// Current text selection (nil = no selection)
    private(set) var selection: TerminalSelection? {
        get {
            reconcileSelectionWithAppScroll()
            return selectionStorage
        }
        set {
            selectionStorage = newValue
            updateAppScrollFollowing()
            requestDisplayUpdate()
        }
    }
    private var selectionStorage: TerminalSelection?
    private struct ShiftClickSelectionAnchor {
        var position: GridPosition
    }
    private var pendingShiftClickSelectionAnchor: ShiftClickSelectionAnchor? {
        didSet { updateAppScrollFollowing() }
    }
    private var applicationHoldsDragSelection = false
    /// What a drag made the application select. The application paints it, and pterm only keeps
    /// it attached to the text, so that copying does not have to go through the application.
    private var applicationSelection: TerminalSelection? {
        didSet { updateAppScrollFollowing() }
    }
    /// Where a double or triple click reached the application.
    private var applicationMultiClickPosition: GridPosition?
    /// The screen before the first click of a double or triple click reached the application.
    private var applicationClickBackgrounds: TerminalController.ScreenBackgrounds?
    /// How the application has been seen to paint its selection.
    private var applicationHighlightLooks = Set<TerminalController.CellLook>()
    /// Generation and shift already applied to the selection while an application scrolls.
    private var appScrollFollowing: (generation: UInt64, appliedShift: Int, joinCount: Int)?

    /// Click count tracker for double/triple click detection
    private var clickCount: Int = 0
    private var lastClickTime: TimeInterval = 0
    private var lastClickPosition: GridPosition?
    private static let multiClickInterval: TimeInterval = 0.3

    /// Accumulated scroll delta for smooth (trackpad) scrolling.
    /// We accumulate fractional lines until a full line is reached.
    private var scrollAccumulator: CGFloat = 0
    /// Counts the wheel events that moved the view, to tell a frame captured before one.
    private var wheelScrollSerial: UInt64 = 0
    private var mouseReportDirectScrollAccumulator: CGFloat = 0
    private var mouseReportMomentumScrollAccumulator: CGFloat = 0
    private var mouseReportDirectScrollGestureActive = false
    private var searchMatches: [TerminalController.SearchMatch] = []
    private var currentSearchIndex: Int?
    private var selectionBeforeSearch: TerminalSelection?
    private var trackingArea: NSTrackingArea?
    private var pressedMouseButton: Int?
    private var windowObservers: [NSObjectProtocol] = []
    private var cursorBlinkTimer: Timer?
    private var outputPulseTimer: Timer?
    private var committedTextPreviewTimer: Timer?
    private var pendingIntentResolutionTimer: Timer?
    private var idleBufferReleaseTimer: Timer?
    private var deferredResizeNotificationWorkItems: [DispatchWorkItem] = []
    private var markedTextLayer: CATextLayer?
    private var markedTextGlyphFrames: [CGRect] = []
    private var markedTextStorage: NSMutableAttributedString?
    private var markedTextSelection = NSRange(location: NSNotFound, length: 0)
    private var deferredMarkedTextOverlayStorage: NSMutableAttributedString?
    private var deferredMarkedTextOverlaySelection = NSRange(location: NSNotFound, length: 0)
    private var deferredMarkedTextOverlayClearWorkItem: DispatchWorkItem?
    private var markedTextPreviewStartedAt: CFTimeInterval?
    private var lastMarkedTextForAnimation: String?
    private var pendingMarkedTextContinuation: String?
    private var markedTextAnimatedSegment: (text: String, colOffset: Int, startedAt: CFTimeInterval)?
    private var committedTextPreviews: [CommittedTextPreview] = []
    private var recentCommittedInsertions: [RecentCommittedInsertion] = []
    private var pendingCommittedTextIntents: [CommittedTextAnimationIntent] = []
    private var aiRoomWaitingButton: NSButton?
    private var pendingTextInputHandled = false
    private var viewIsOpaque = false
    private var debugSuppressInterpretKeyEvents = false

    /// URL hover state for Cmd+mouseover visual feedback
    private var hoveredLinkRange: (row: Int, startCol: Int, endCol: Int)?
    private var hoveredImagePlaceholder: TerminalController.DetectedImagePlaceholder?
    private var hoveredManagedImageFile: TerminalController.DetectedManagedImageFile?
    private var imagePreviewWindow: NSWindow?
    private var imagePreviewView: NSImageView?
    private var inlineImageLayers: [Int: CALayer] = [:]
    private var lastDrawnRenderContentVersion: UInt64 = 0
    private var displayUpdateScheduled = false
    private var scrollerSyncScheduled = false
    private var pendingScrollSyncState: PendingScrollSyncState?
    private var deferredDisplayUpdateWorkItem: DispatchWorkItem?
    private var lastDisplaySubmissionTime: CFTimeInterval = 0

    var hasActiveImagePreviewWindow: Bool { imagePreviewWindow != nil }
    var debugInlineImageLayerCount: Int { inlineImageLayers.count }
    func debugInlineImageLayerFrames() -> [CGRect] {
        inlineImageLayers.values.map(\.frame).sorted { lhs, rhs in
            if lhs.minY == rhs.minY { return lhs.minX < rhs.minX }
            return lhs.minY < rhs.minY
        }
    }
    var debugHasKeyboardHandler: Bool { keyboardHandler != nil }
    var debugHasMarkedTextStorage: Bool { markedTextStorage != nil }
    var debugMarkedTextLayerForTesting: CATextLayer? { markedTextLayer }
    var debugMarkedTextGlyphFramesForTesting: [CGRect] {
        markedTextGlyphFrames.sorted { lhs, rhs in
            if lhs.minY == rhs.minY { return lhs.minX < rhs.minX }
            return lhs.minY < rhs.minY
        }
    }
    var debugHasOutputPulseTimer: Bool { outputPulseTimer != nil }
    var debugEffectiveDisplayUpdateFPSForTesting: Int { effectiveDisplayUpdateFPS() }
    var debugHasCommittedTextPreview: Bool { !activeCommittedTextPreviewOverlays().isEmpty }
    var debugCommittedTextPreviewCount: Int { committedTextPreviews.count }
    var debugCommittedTextPreviewAlphas: [Float] { activeCommittedTextPreviewOverlays().map(\.alpha) }
    var debugCommittedTextPreviewKinds: [String] {
        committedTextPreviews.map {
            switch $0.kind {
            case .fadeIn: return "fadeIn"
            case .fadeOut: return "fadeOut"
            case .hold: return "hold"
            }
        }
    }
    var debugCommittedTextPreviewTexts: [String] { committedTextPreviews.map(\.text) }
    var debugPendingCommittedTextIntentCount: Int { pendingCommittedTextIntents.count }
    var debugHasPendingIntentResolutionTimer: Bool { pendingIntentResolutionTimer != nil }
    var debugLastPendingCommittedTextIntentText: String? { pendingCommittedTextIntents.last?.text }
    var debugMarkedTextTransientOverlayCount: Int { activeMarkedTextTransientOverlays().count }
    var debugMarkedTextTransientOverlayAlphas: [Float] { activeMarkedTextTransientOverlays().map(\.alpha) }
    var debugMarkedTextTransientOverlayTexts: [String] { activeMarkedTextTransientOverlays().map(\.text) }
    var debugDeferredResizeNotificationCount: Int { deferredResizeNotificationWorkItems.count }
    var debugIsDisplayUpdateScheduledForTesting: Bool { displayUpdateScheduled }

    func setSplitRenderingSuppressed(_ suppressed: Bool) {
        splitRenderingSuppressed = suppressed
    }

    func setTerminalRenderingSuppressed(_ suppressed: Bool) {
        terminalRenderingSuppressed = suppressed
    }

    func setAIRoomWaitingMessage(_ message: String?) {
        guard let message, !message.isEmpty else {
            aiRoomWaitingButton?.removeFromSuperview()
            aiRoomWaitingButton = nil
            return
        }

        let button = aiRoomWaitingButton ?? {
            let button = NSButton(title: "", target: self, action: #selector(cancelAIRoomWaitClicked(_:)))
            button.bezelStyle = .regularSquare
            button.isBordered = false
            button.font = .systemFont(ofSize: 12, weight: .semibold)
            button.contentTintColor = .white
            button.wantsLayer = true
            button.layer?.cornerRadius = 6
            button.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.58).cgColor
            addSubview(button)
            aiRoomWaitingButton = button
            return button
        }()
        button.title = message
        button.toolTip = "Click to cancel AI Room MCP wait"
        layoutAIRoomWaitingButton()
    }

    @objc private func cancelAIRoomWaitClicked(_ sender: Any?) {
        onCancelAIRoomWait?()
    }

    private func refreshEffectiveRenderingSuppression() {
        renderingSuppressed = splitRenderingSuppressed || terminalRenderingSuppressed
    }

    private func queueInputFeedbackIfEnabled() {
        guard typewriterSoundEnabled else { return }
        let player = inputFeedbackPlayer
        DispatchQueue.main.async {
            player.playKeystroke()
        }
    }

    func debugSetSelectionForTesting(_ sel: TerminalSelection?) {
        reconcileSelectionWithAppScroll()
        pendingShiftClickSelectionAnchor = nil
        selection = sel
    }

    func debugGetSelectionForTesting() -> TerminalSelection? {
        selection
    }

    func debugSetSuppressInterpretKeyEvents(_ suppressed: Bool) {
        debugSuppressInterpretKeyEvents = suppressed
    }

    func debugInstallImagePreviewWindowForTesting() {
        guard imagePreviewWindow == nil else { return }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 32, height: 32),
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        let imageView = NSImageView(frame: window.frame)
        imagePreviewWindow = window
        imagePreviewView = imageView
    }

    func debugReleaseImagePreviewWindowNow() {
        hideImagePreview()
    }

    func debugRefreshInlineImagesForTesting() {
        guard let controller = terminalController else {
            clearInlineImageLayers()
            return
        }
        updateInlineImageLayers(with: controller.captureRenderSnapshot())
    }

    func debugRenderFrameToTextureForTesting(_ texture: MTLTexture) {
        guard let controller = terminalController,
              let renderer else { return }
        let transientTextOverlays = activeTransientTextOverlaysForRendering()
        let suppressCursorBlink =
            !transientTextOverlays.isEmpty || !pendingCommittedTextIntents.isEmpty || hasMarkedText()
        let snapshot = controller.captureRenderSnapshot()

        renderer.debugRenderToTextureForTesting(
            snapshot: snapshot,
            texture: texture,
            selection: selection(alignedWith: snapshot),
            transientTextOverlays: transientTextOverlays,
            suppressCursorBlink: suppressCursorBlink
        )
    }

    func debugRenderedPNGDataForTesting() -> Data? {
        guard let renderer else { return nil }
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        let expectedSize = expectedDrawableSize(for: scale)
        let pixelWidth = max(Int(expectedSize.width.rounded(.up)), 1)
        let pixelHeight = max(Int(expectedSize.height.rounded(.up)), 1)

        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: MetalRenderer.renderTargetPixelFormat,
            width: pixelWidth,
            height: pixelHeight,
            mipmapped: false
        )
        descriptor.storageMode = .shared
        descriptor.usage = [.renderTarget, .shaderRead]
        guard let texture = renderer.device.makeTexture(descriptor: descriptor) else { return nil }

        debugRenderFrameToTextureForTesting(texture)

        let bytesPerRow = pixelWidth * 4
        var bgraBytes = [UInt8](repeating: 0, count: bytesPerRow * pixelHeight)
        texture.getBytes(
            &bgraBytes,
            bytesPerRow: bytesPerRow,
            from: MTLRegionMake2D(0, 0, pixelWidth, pixelHeight),
            mipmapLevel: 0
        )

        var rgbaBytes = bgraBytes
        var index = 0
        while index < bgraBytes.count {
            rgbaBytes[index] = bgraBytes[index + 2]
            rgbaBytes[index + 1] = bgraBytes[index + 1]
            rgbaBytes[index + 2] = bgraBytes[index]
            // The render target is visually composited over the terminal's black
            // background in the app. Flatten the exported debug image the same way
            // so screenshot parity compares the actual visible result instead of
            // alpha-channel implementation details.
            rgbaBytes[index + 3] = 0xFF
            index += 4
        }

        let data = Data(rgbaBytes)
        guard let provider = CGDataProvider(data: data as CFData),
              let image = CGImage(
                width: pixelWidth,
                height: pixelHeight,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: bytesPerRow,
                space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
              ) else {
            return nil
        }

        let bitmap = NSBitmapImageRep(cgImage: image)
        return bitmap.representation(using: .png, properties: [:])
    }

    @discardableResult
    func handlePriorityInterruptShortcut() -> Bool {
        guard let controller = terminalController else { return false }
        if controller.withModel({ $0.kittyKeyboardProtocolEnabled }) {
            controller.sendInput("\u{1B}[99;5u")
            queueInputFeedbackIfEnabled()
            return true
        }
        controller.performInterrupt()
        queueInputFeedbackIfEnabled()
        return true
    }

    // MARK: - Initialization

    init(frame: NSRect, renderer: MetalRenderer) {
        self.renderer = renderer

        super.init(frame: frame, device: renderer.device)

        self.delegate = self
        self.preferredFramesPerSecond = 30
        self.colorPixelFormat = MetalRenderer.renderTargetPixelFormat
        self.clearColor = renderer.terminalClearColor
        self.framebufferOnly = true
        self.autoResizeDrawable = false
        self.isPaused = true
        self.enableSetNeedsDisplay = true
        self.registerForDraggedTypes([.fileURL])
        self.wantsLayer = true
        self.layer?.contentsScale = currentBackingScaleFactor()
        applyRenderTargetColorSpace()
        demandDrivenRendering = true
        updateOpacityMode()
        syncScaleFactor()

        _ = self.becomeFirstResponder()
    }

    @available(*, unavailable)
    required init(coder: NSCoder) {
        fatalError("init(coder:) not implemented")
    }

    override var isOpaque: Bool { viewIsOpaque }
    override var mouseDownCanMoveWindow: Bool { false }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted {
            onBecameFirstResponder?()
            updateCursorBlinkTimer()
        }
        return accepted
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.activeInKeyWindow, .inVisibleRect, .mouseMoved, .mouseEnteredAndExited],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        for action in ShortcutAction.allCases {
            guard shortcutConfiguration.matches(action, event: event),
                  let selector = action.appDelegateSelector else {
                continue
            }
            if action == .backToIntegrated {
                onBackToIntegrated?()
                return true
            }
            return NSApp.sendAction(selector, to: nil, from: self)
        }
        return super.performKeyEquivalent(with: event)
    }

    // MARK: - Multi-Display Support

    /// Detect backing scale factor changes (moving between Retina/non-Retina displays).
    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        syncScaleFactor()
    }

    /// Also sync when the view moves to a new window.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        syncScaleFactor()
        updateWindowObservers()
    }

    override func layout() {
        super.layout()
        layoutAIRoomWaitingButton()
    }

    private func layoutAIRoomWaitingButton() {
        guard let button = aiRoomWaitingButton else { return }
        let fittingSize = button.fittingSize
        let width = min(max(fittingSize.width + 28, 220), max(bounds.width - 32, 160))
        let height: CGFloat = 30
        button.frame = NSRect(
            x: bounds.midX - width / 2,
            y: bounds.height - height - 12,
            width: width,
            height: height
        )
    }

    /// Public entry point for NSWindowDelegate to trigger scale sync.
    func syncScaleFactorIfNeeded() {
        syncScaleFactor()
    }

    func applyAppearanceSettings() {
        clearColor = renderer?.terminalClearColor ?? clearColor
        updateOpacityMode()
        requestDisplayUpdate()
        updateMarkedTextOverlay()
    }

    private func updateOpacityMode() {
        viewIsOpaque = clearColor.alpha >= 0.999
        layer?.isOpaque = viewIsOpaque
        applyRenderTargetColorSpace()
    }

    private func applyRenderTargetColorSpace() {
        guard let metalLayer = layer as? CAMetalLayer else { return }
        metalLayer.colorspace = MetalRenderer.renderTargetColorSpace
        metalLayer.pixelFormat = MetalRenderer.renderTargetPixelFormat
        metalLayer.isOpaque = viewIsOpaque
        if #available(macOS 10.13.2, *) {
            metalLayer.maximumDrawableCount = 3
        }
        metalLayer.displaySyncEnabled = false
    }

    private func currentBackingScaleFactor() -> CGFloat {
        if let windowScale = window?.backingScaleFactor, windowScale > 0 {
            return windowScale
        }
        if let screenScale = NSScreen.main?.backingScaleFactor, screenScale > 0 {
            return screenScale
        }
        return 2.0
    }

    private func expectedDrawableSize(for scale: CGFloat) -> CGSize {
        guard !renderingSuppressed, bounds.width > 0, bounds.height > 0 else { return .zero }
        return CGSize(
            width: max(1, (bounds.width * scale).rounded()),
            height: max(1, (bounds.height * scale).rounded())
        )
    }

    @discardableResult
    private func syncDrawableSizeToBoundsIfNeeded() -> Bool {
        guard !renderingSuppressed else { return false }
        let scale = currentBackingScaleFactor()
        if layer?.contentsScale != scale {
            layer?.contentsScale = scale
        }
        let expectedSize = expectedDrawableSize(for: scale)
        guard expectedSize.width > 0, expectedSize.height > 0 else { return false }
        guard abs(drawableSize.width - expectedSize.width) > 0.5 ||
                abs(drawableSize.height - expectedSize.height) > 0.5 else {
            return false
        }
        drawableSize = expectedSize
        return true
    }

    private func ensureDrawableStorageAllocatedIfNeeded() {
        _ = syncDrawableSizeToBoundsIfNeeded()
    }

    private func updateSuppressedRenderingState() {
        guard let renderer else { return }
        idleBufferReleaseTimer?.invalidate()
        idleBufferReleaseTimer = nil
        if renderingSuppressed {
            cursorBlinkTimer?.invalidate()
            cursorBlinkTimer = nil
            outputPulseTimer?.invalidate()
            outputPulseTimer = nil
            pendingIntentResolutionTimer?.invalidate()
            pendingIntentResolutionTimer = nil
            cancelDeferredResizeNotifications()
            cancelDeferredDisplayUpdate()
            clearCommittedTextPreview()
            isPaused = true
            enableSetNeedsDisplay = false
            drawableSize = .zero
            renderer.removeBuffers(for: self)
            return
        }

        isPaused = demandDrivenRendering
        enableSetNeedsDisplay = demandDrivenRendering
        let scale = currentBackingScaleFactor()
        let expectedSize = expectedDrawableSize(for: scale)
        if abs(drawableSize.width - expectedSize.width) > 0.5 || abs(drawableSize.height - expectedSize.height) > 0.5 {
            drawableSize = expectedSize
        }
        syncScaleFactor()
        requestDisplayUpdate()
        updateCursorBlinkTimer()
        updateOutputPulseTimer()
    }

    /// Synchronize the glyph atlas scale factor with the current display.
    private func syncScaleFactor() {
        guard let renderer = renderer else { return }
        let newScale = currentBackingScaleFactor()
        let scaleChanged = (layer?.contentsScale != newScale) || (newScale != renderer.glyphAtlas.scaleFactor)
        layer?.contentsScale = newScale
        for imageLayer in inlineImageLayers.values {
            imageLayer.contentsScale = newScale
        }
        applyRenderTargetColorSpace()
        if newScale != renderer.glyphAtlas.scaleFactor {
            renderer.glyphAtlas.updateScaleFactor(newScale)
            updateTerminalSize(notificationMode: .immediateAndDeferred)
        }
        let expectedSize = expectedDrawableSize(for: newScale)
        var sizeChanged = false
        if abs(drawableSize.width - expectedSize.width) > 0.5 || abs(drawableSize.height - expectedSize.height) > 0.5 {
            drawableSize = expectedSize
            sizeChanged = true
        }
        updateMarkedTextOverlay()
        if hasMarkedText() {
            inputContext?.invalidateCharacterCoordinates()
        }
        if !renderingSuppressed {
            if scaleChanged || sizeChanged {
                requestInteractiveDisplayUpdate()
            } else {
                requestDisplayUpdate()
            }
        }
    }

    private func scheduleIdleBufferRelease() {
        guard demandDrivenRendering, !renderingSuppressed else { return }
        guard !isOutputActive else { return }
        guard idleBufferReleaseTimer == nil else { return }
        let timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: false) { [weak self] _ in
            guard let self else { return }
            self.idleBufferReleaseTimer = nil
            self.releaseIdleReusableBuffersNow()
        }
        RunLoop.main.add(timer, forMode: .common)
        idleBufferReleaseTimer = timer
    }

    private func releaseIdleReusableBuffersNow() {
        guard demandDrivenRendering, !renderingSuppressed else { return }
        let isTransientTerminal = terminalController?.isTransient == true
        if isOutputActive || (!isTransientTerminal && window?.isKeyWindow == true && window?.firstResponder === self) {
            scheduleIdleBufferRelease()
            return
        }
        renderer?.releaseTerminalBuffers(for: self)
        _ = renderer?.compactIdleGlyphAtlas()
        keyboardHandler = nil
        guard cursorBlinkTimer == nil else { return }
        drawableSize = .zero
    }

    func debugReleaseIdleBuffersNow() {
        releaseIdleReusableBuffersNow()
    }

    func scrubPresentedDrawableForRemoval() {
        guard let renderer else { return }
        ensureDrawableStorageAllocatedIfNeeded()
        guard let metalLayer = layer as? CAMetalLayer,
              let drawable = metalLayer.nextDrawable() else {
            return
        }

        let descriptor = MTLRenderPassDescriptor()
        descriptor.colorAttachments[0].texture = drawable.texture
        descriptor.colorAttachments[0].loadAction = .clear
        descriptor.colorAttachments[0].storeAction = .store
        descriptor.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)

        guard let commandBuffer = renderer.commandQueue.makeCommandBuffer() else { return }
        commandBuffer.label = "TerminalViewScrubDrawable"
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: descriptor) else {
            return
        }
        encoder.label = "TerminalViewScrubDrawableEncoder"
        encoder.endEncoding()
        commandBuffer.present(drawable)
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
    }

    func releaseInactiveRenderingResourcesNow() {
        idleBufferReleaseTimer?.invalidate()
        idleBufferReleaseTimer = nil
        committedTextPreviewTimer?.invalidate()
        committedTextPreviewTimer = nil
        pendingIntentResolutionTimer?.invalidate()
        pendingIntentResolutionTimer = nil
        cancelDeferredResizeNotifications()
        cancelDeferredDisplayUpdate()
        renderer?.releaseTerminalBuffers(for: self)
        _ = renderer?.compactIdleGlyphAtlas(maximumInactiveGenerations: 0)
        keyboardHandler = nil
        cursorBlinkTimer?.invalidate()
        cursorBlinkTimer = nil
        outputPulseTimer?.invalidate()
        outputPulseTimer = nil
        clearCommittedTextPreview()
        drawableSize = .zero
    }

    func detachControllerForPresentationTransition() {
        onBecameFirstResponder = nil
        onBackToIntegrated = nil
        onCmdClick = nil
        onShiftCommandClick = nil
        terminalController = nil
    }

    func compactForMemoryPressureNow() {
        idleBufferReleaseTimer?.invalidate()
        idleBufferReleaseTimer = nil
        renderer?.releaseTerminalBuffers(for: self)
        _ = renderer?.compactIdleGlyphAtlas(maximumInactiveGenerations: 0)
        keyboardHandler = nil
        clearCommittedTextPreview()
    }

    // MARK: - Setup

    private func teardownController() {
        cancelDeferredResizeNotifications()
        cancelDeferredDisplayUpdate()
        terminalController?.onNeedsDisplay = nil
        terminalController?.onRenderingSuppressedChange = nil
        keyboardHandler = nil
        clearInlineImageLayers()
    }

    private func setupController() {
        guard let controller = terminalController else { return }
        keyboardHandler = nil

        controller.onNeedsDisplay = { [weak self] in
            self?.resolvePendingCommittedTextIntentsIfNeeded()
            self?.requestDisplayUpdate()
            self?.updateMarkedTextOverlay()
        }
        controller.onRenderingSuppressedChange = { [weak self] suppressed in
            self?.setTerminalRenderingSuppressed(suppressed)
        }
        controller.notifyFocusChanged(window?.isKeyWindow == true)
        updateTerminalSize(notificationMode: .immediateOnly)
        updateCursorBlinkTimer()
        updateOutputPulseTimer()
        setTerminalRenderingSuppressed(controller.isRenderingSuppressed)
        // When a controller is assigned to a new view (e.g., returning to split view),
        // ensure we show the latest output, not stale scrollback position.
        controller.scrollToBottom()
    }

    deinit {
        cursorBlinkTimer?.invalidate()
        outputPulseTimer?.invalidate()
        committedTextPreviewTimer?.invalidate()
        pendingIntentResolutionTimer?.invalidate()
        idleBufferReleaseTimer?.invalidate()
        cancelDeferredResizeNotifications()
        cancelDeferredDisplayUpdate()
        removeWindowObservers()
        hideImagePreview()
        clearInlineImageLayers()
        renderer?.removeBuffers(for: self)
    }

    private func updateWindowObservers() {
        removeWindowObservers()
        guard let window else { return }
        let center = NotificationCenter.default
        windowObservers = [
            center.addObserver(
                forName: NSWindow.didBecomeKeyNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                self?.terminalController?.notifyFocusChanged(true)
                self?.updateCursorBlinkTimer()
            },
            center.addObserver(
                forName: NSWindow.didResignKeyNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                self?.terminalController?.notifyFocusChanged(false)
                self?.updateCursorBlinkTimer()
            }
        ]
    }

    private func removeWindowObservers() {
        let center = NotificationCenter.default
        for observer in windowObservers {
            center.removeObserver(observer)
        }
        windowObservers.removeAll(keepingCapacity: true)
    }

    private func ensureKeyboardHandler() -> KeyboardHandler? {
        if let keyboardHandler {
            return keyboardHandler
        }
        guard let controller = terminalController else { return nil }
        let handler = KeyboardHandler(
            controller: controller,
            inputFeedbackPlayer: inputFeedbackPlayer,
            inputFeedbackEnabled: { [weak self] in self?.typewriterSoundEnabled ?? false }
        )
        keyboardHandler = handler
        return handler
    }

    private func configureMarkedTextLayer() {
        guard markedTextLayer == nil else { return }
        let textLayer = CATextLayer()
        textLayer.isHidden = true
        textLayer.alignmentMode = .left
        textLayer.contentsScale = currentBackingScaleFactor()
        layer?.addSublayer(textLayer)
        markedTextLayer = textLayer
    }

    private func destroyMarkedTextLayer() {
        markedTextGlyphFrames.removeAll(keepingCapacity: false)
        markedTextLayer?.removeFromSuperlayer()
        markedTextLayer = nil
    }

    private func cancelDeferredMarkedTextOverlayClear() {
        deferredMarkedTextOverlayClearWorkItem?.cancel()
        deferredMarkedTextOverlayClearWorkItem = nil
    }

    private func clearDeferredMarkedTextOverlay() {
        cancelDeferredMarkedTextOverlayClear()
        deferredMarkedTextOverlayStorage = nil
        deferredMarkedTextOverlaySelection = NSRange(location: NSNotFound, length: 0)
    }

    private func visibleMarkedTextStorage() -> NSMutableAttributedString? {
        if let markedTextStorage, !markedTextStorage.string.isEmpty {
            return markedTextStorage
        }
        if let deferredMarkedTextOverlayStorage, !deferredMarkedTextOverlayStorage.string.isEmpty {
            return deferredMarkedTextOverlayStorage
        }
        return nil
    }

    private func visibleMarkedTextSelection() -> NSRange {
        if let markedTextStorage, !markedTextStorage.string.isEmpty {
            return markedTextSelection
        }
        return deferredMarkedTextOverlaySelection
    }

    private func clearCommittedTextPreview() {
        committedTextPreviewTimer?.invalidate()
        committedTextPreviewTimer = nil
        pendingIntentResolutionTimer?.invalidate()
        pendingIntentResolutionTimer = nil
        committedTextPreviews.removeAll(keepingCapacity: false)
        recentCommittedInsertions.removeAll(keepingCapacity: false)
        pendingCommittedTextIntents.removeAll(keepingCapacity: false)
        clearDeferredMarkedTextOverlay()
        markedTextPreviewStartedAt = nil
        lastMarkedTextForAnimation = nil
        pendingMarkedTextContinuation = nil
        markedTextAnimatedSegment = nil
    }

    private func clearCommittedInputAnimationState() {
        committedTextPreviewTimer?.invalidate()
        committedTextPreviewTimer = nil
        pendingIntentResolutionTimer?.invalidate()
        pendingIntentResolutionTimer = nil
        committedTextPreviews.removeAll(keepingCapacity: false)
        pendingCommittedTextIntents.removeAll(keepingCapacity: false)
    }

    private func clearInlineImageLayers() {
        inlineImageLayers.values.forEach { $0.removeFromSuperlayer() }
        inlineImageLayers.removeAll(keepingCapacity: false)
    }

    func pruneInlineImageResources(ownerID: UUID, retaining liveIndices: Set<Int>) {
        guard terminalController?.id == ownerID else { return }

        if let hoveredImagePlaceholder,
           hoveredImagePlaceholder.ownerID == ownerID,
           !liveIndices.contains(hoveredImagePlaceholder.index) {
            hideImagePreview()
        }

        let staleIndices = inlineImageLayers.keys.filter { !liveIndices.contains($0) }
        guard !staleIndices.isEmpty else { return }
        for index in staleIndices {
            guard let layer = inlineImageLayers[index] else { continue }
            layer.removeFromSuperlayer()
            inlineImageLayers.removeValue(forKey: index)
        }
    }

    private func updateInlineImageLayers(with snapshot: TerminalController.RenderSnapshot) {
        guard imagePreviewURLProvider != nil,
              let renderer,
              let hostLayer = layer else {
            clearInlineImageLayers()
            return
        }

        let placements = TerminalInlineImageSupport.detectPlacements(in: snapshot)
        guard !placements.isEmpty else {
            clearInlineImageLayers()
            return
        }

        var activeIndices = Set<Int>()
        for placement in placements {
            guard let ownerID = placement.ownerID,
                  let registeredImage = PastedImageRegistry.shared.registeredImage(ownerID: ownerID, forPlaceholderIndex: placement.index),
                  let cgImage = TerminalInlineImageSupport.cgImage(for: registeredImage) else {
                continue
            }

            activeIndices.insert(placement.index)
            let frame = TerminalInlineImageSupport.frame(
                for: placement,
                registeredImage: registeredImage,
                gridPadding: renderer.gridPadding,
                cellWidth: renderer.glyphAtlas.cellWidth,
                cellHeight: renderer.glyphAtlas.cellHeight,
                viewHeight: bounds.height
            )
            let imageLayer = inlineImageLayers[placement.index] ?? {
                let layer = CALayer()
                layer.contentsGravity = .resizeAspect
                layer.masksToBounds = true
                layer.backgroundColor = NSColor.black.cgColor
                hostLayer.addSublayer(layer)
                inlineImageLayers[placement.index] = layer
                return layer
            }()
            imageLayer.contentsScale = currentBackingScaleFactor()
            imageLayer.frame = frame
            imageLayer.contents = cgImage
            imageLayer.isHidden = false
        }

        let staleIndices = inlineImageLayers.keys.filter { !activeIndices.contains($0) }
        for index in staleIndices {
            guard let layer = inlineImageLayers[index] else { continue }
            layer.removeFromSuperlayer()
            inlineImageLayers.removeValue(forKey: index)
        }
    }

    private func requestDisplayUpdate() {
        idleBufferReleaseTimer?.invalidate()
        idleBufferReleaseTimer = nil
        if renderingSuppressed,
           let splitContainer = enclosingScrollView?.superview as? SplitTerminalContainerView {
            splitContainer.requestRender()
            return
        }
        guard !displayUpdateScheduled else { return }
        let now = CACurrentMediaTime()
        let targetFPS = max(effectiveDisplayUpdateFPS(), 1)
        let minimumInterval = 1.0 / Double(targetFPS)
        let targetTime = max(now, lastDisplaySubmissionTime + minimumInterval)
        displayUpdateScheduled = true

        let scheduleDisplay = { [weak self] in
            guard let self else { return }
            self.deferredDisplayUpdateWorkItem = nil
            self.displayUpdateScheduled = false
            self.ensureDrawableStorageAllocatedIfNeeded()
            self.setNeedsDisplay(self.bounds)
        }

        if targetTime <= now + 0.0005 {
            cancelDeferredDisplayUpdate()
            scheduleDisplay()
            return
        }

        let workItem = DispatchWorkItem(block: scheduleDisplay)
        deferredDisplayUpdateWorkItem?.cancel()
        deferredDisplayUpdateWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + (targetTime - now), execute: workItem)
    }

    private func cancelDeferredDisplayUpdate() {
        deferredDisplayUpdateWorkItem?.cancel()
        deferredDisplayUpdateWorkItem = nil
        displayUpdateScheduled = false
    }

    private func effectiveDisplayUpdateFPS() -> Int {
        guard isOutputActive,
              pendingCommittedTextIntents.isEmpty,
              !hasMarkedText() else {
            return preferredFramesPerSecond
        }
        let baseFPS = terminalController?.isTransient == true ? 2.0 : 15.0
        return scaledOutputFPS(baseFPS: baseFPS)
    }

    private func scaledOutputFPS(baseFPS: Double) -> Int {
        let adjusted = baseFPS * outputFrameThrottlingMode.redrawCadenceCoefficient
        let capped = min(adjusted, Double(displayAwareOutputFPSCap()))
        return max(1, Int(capped.rounded()))
    }

    private func scaledOutputPulseInterval(baseInterval: TimeInterval) -> TimeInterval {
        let floorInterval = 1.0 / Double(max(displayAwareOutputFPSCap(), 1))
        return max(floorInterval, baseInterval / outputFrameThrottlingMode.redrawCadenceCoefficient)
    }

    private func displayAwareOutputFPSCap() -> Int {
        let configuredCap = max(outputFrameThrottlingMode.preferredOutputFPSCap, 1)
        let screenCap = window?.screen?.maximumFramesPerSecond ?? NSScreen.main?.maximumFramesPerSecond ?? 0
        guard screenCap > 0 else { return configuredCap }
        return min(configuredCap, screenCap)
    }

    private func scheduleScrollerSyncIfNeeded() {
        guard pendingScrollSyncState != nil, !scrollerSyncScheduled else { return }
        scrollerSyncScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.scrollerSyncScheduled = false
            guard let state = self.pendingScrollSyncState else { return }
            self.pendingScrollSyncState = nil
            // A frame reports what it drew a turn after it was captured. If the wheel has
            // scrolled since, that report is history: the wheel already showed its own
            // position and asked for the frame that will report next.
            guard state.wheelScrollSerial == self.wheelScrollSerial else { return }
            (self.enclosingScrollView as? TerminalScrollView)?.syncScroller(
                scrollbackRowCount: state.scrollbackRowCount,
                viewRows: state.viewRows,
                scrollOffset: state.scrollOffset,
                cellHeight: state.cellHeight
            )
        }
    }

    override func setNeedsDisplay(_ invalidRect: NSRect) {
        ensureDrawableStorageAllocatedIfNeeded()
        super.setNeedsDisplay(invalidRect)
    }

    private func ensurePendingIntentResolutionTimer() {
        guard outputConfirmedInputAnimationsEnabled,
              !pendingCommittedTextIntents.isEmpty,
              pendingIntentResolutionTimer == nil else {
            return
        }
        let timer = Timer.scheduledTimer(withTimeInterval: committedTextPreviewFrameInterval(), repeats: true) { [weak self] _ in
            guard let self else { return }
            self.resolvePendingCommittedTextIntentsIfNeeded()
            if self.pendingCommittedTextIntents.isEmpty {
                self.pendingIntentResolutionTimer?.invalidate()
                self.pendingIntentResolutionTimer = nil
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        pendingIntentResolutionTimer = timer
    }

    private func updateCursorBlinkTimer() {
        cursorBlinkTimer?.invalidate()
        cursorBlinkTimer = nil
        guard demandDrivenRendering,
              !renderingSuppressed,
              !isOutputActive,
              window?.isKeyWindow == true,
              let controller = terminalController else {
            return
        }
        let shouldBlink = controller.withModel { $0.cursor.visible && $0.cursor.blinking }
        guard shouldBlink else { return }
        cursorBlinkTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.requestDisplayUpdate()
        }
    }

    private func updateOutputPulseTimer() {
        outputPulseTimer?.invalidate()
        outputPulseTimer = nil
        guard demandDrivenRendering,
              !renderingSuppressed,
              isOutputActive else {
            return
        }
        let interval = scaledOutputPulseInterval(baseInterval: 0.25)
        let timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            self?.requestDisplayUpdate()
        }
        RunLoop.main.add(timer, forMode: .common)
        outputPulseTimer = timer
    }

    private func effectiveBorderConfig() -> MetalRenderer.BorderConfig? {
        if isOutputActive {
            let pulse = Float(0.475 + 0.325 * sin(CACurrentMediaTime() * 3.0))
            return MetalRenderer.BorderConfig(
                color: (0.9, 0.2, 0.15, pulse),
                width: 1.5
            )
        }
        return borderConfig
    }

    private func commandIdentityHeaderConfig() -> MetalRenderer.HeaderOverlayConfig? {
        guard commandIdentityHeaderVisible && !suppressCommandIdentityHeaderUntilCommandRelease,
              let controller = terminalController else {
            return nil
        }
        let workspace = controller.sessionSnapshot.workspaceName.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = controller.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let identity = workspace.isEmpty ? title : "\(workspace) - \(title)"
        guard !identity.isEmpty else { return nil }

        let style = WorkspaceIdentityColor.headerStyle(for: workspace.isEmpty ? title : workspace)
        return MetalRenderer.HeaderOverlayConfig(
            text: identity,
            backgroundColor: style.background,
            accentColor: style.accent,
            textColor: style.text,
            usesBoldText: true
        )
    }

    func setCommandModifierActive(_ active: Bool) {
        commandModifierActive = active
    }

    func setCommandIdentityHeaderVisible(_ visible: Bool) {
        commandIdentityHeaderVisible = visible
    }

    func debugSetCommandModifierActive(_ active: Bool) {
        setCommandModifierActive(active)
        setCommandIdentityHeaderVisible(active)
    }

    func debugCommandIdentityHeaderText() -> String? {
        commandIdentityHeaderConfig()?.text
    }

    private func shouldSuppressCommandIdentityHeader(for event: NSEvent) -> Bool {
        event.modifierFlags.contains(.command) &&
        event.modifierFlags.contains(.shift) &&
        event.charactersIgnoringModifiers == "4"
    }

    // MARK: - Grid Position from Mouse

    /// Convert a mouse event location (in view coordinates) to a grid position.
    private func gridPosition(from event: NSEvent) -> GridPosition? {
        guard let renderer = renderer else { return nil }

        let cellW = renderer.glyphAtlas.cellWidth
        let cellH = renderer.glyphAtlas.cellHeight
        guard cellW > 0, cellH > 0 else { return nil }

        let pad = renderer.gridPadding
        let locationInView = convert(event.locationInWindow, from: nil)
        // Flip Y: NSView origin is bottom-left, terminal origin is top-left
        let flippedY = bounds.height - locationInView.y

        let col = max(0, Int((locationInView.x - pad) / cellW))
        let row = max(0, Int((flippedY - pad) / cellH))

        return GridPosition(row: row, col: col)
    }

    // MARK: - Keyboard Input

    override func keyDown(with event: NSEvent) {
        hideImagePreview()
        if shouldSuppressCommandIdentityHeader(for: event) {
            suppressCommandIdentityHeaderUntilCommandRelease = true
        }
        if shortcutConfiguration.matches(.backToIntegrated, event: event) {
            onBackToIntegrated?()
            return
        }
        if event.modifierFlags.contains(.command) {
            super.keyDown(with: event)
            return
        }

        if event.modifierFlags.contains(.control) {
            let handled = ensureKeyboardHandler()?.handleKeyDown(event: event) ?? false
            terminalController?.scrollToBottom()
            clearSelection()
            if handled {
                return
            }
            return
        }

        // Any key press scrolls to bottom and clears selection
        terminalController?.scrollToBottom()
        clearSelection()
        pendingTextInputHandled = false
        if !debugSuppressInterpretKeyEvents {
            interpretKeyEvents([event])
        }
        if !pendingTextInputHandled && !hasMarkedText() {
            if let fallbackText = fallbackDirectTextInput(for: event) {
                enqueueCommittedInsertIntentIfNeeded(for: fallbackText)
            } else {
                enqueueFallbackDeletionIntentIfNeeded(for: event)
            }
            ensureKeyboardHandler()?.handleKeyDown(event: event)
        }
    }

    override func flagsChanged(with event: NSEvent) {
        let commandHeld = event.modifierFlags.contains(.command)
        if !commandHeld {
            suppressCommandIdentityHeaderUntilCommandRelease = false
        }
        commandModifierActive = commandHeld
        updateActiveSelectionMode(for: event.modifierFlags)
        // Split container identity header visibility is managed exclusively
        // by AppDelegate via AppWindow.sendEvent → onCommandModifierChange.
        // Do NOT set it here — commandIdentityHeaderVisible is not updated
        // for split-view TerminalViews, so the value would always be false,
        // overwriting the correct state set by AppDelegate.
        updateLinkHover(with: event)
    }

    override func mouseMoved(with event: NSEvent) {
        if !sendMouseEventIfNeeded(event, phase: .moved) {
            updateImagePreviewHover(with: event)
            updateLinkHover(with: event)
        }
    }

    override func mouseExited(with event: NSEvent) {
        hideImagePreview()
        if hoveredLinkRange != nil {
            hoveredLinkRange = nil
            NSCursor.arrow.set()
        }
    }

    private func updateImagePreviewHover(with event: NSEvent) {
        guard let controller = terminalController,
              let position = gridPosition(from: event) else {
            hideImagePreview()
            return
        }

        if let placeholder = controller.detectedImagePlaceholder(at: position),
           let ownerID = placeholder.ownerID,
           let imageURL = imagePreviewURLProvider?(ownerID, placeholder.index) {
            let hoverChanged = hoveredImagePlaceholder != placeholder || hoveredManagedImageFile != nil
            hoveredManagedImageFile = nil
            hoveredImagePlaceholder = placeholder
            if hoverChanged || imagePreviewWindow == nil {
                guard let image = NSImage(contentsOf: imageURL) else {
                    hideImagePreview()
                    return
                }
                showImagePreview(image, for: event)
            } else {
                positionImagePreview(near: event)
            }
            return
        }

        if let managedImageFile = controller.detectedManagedImageFile(at: position) {
            let hoverChanged = hoveredManagedImageFile != managedImageFile || hoveredImagePlaceholder != nil
            hoveredImagePlaceholder = nil
            hoveredManagedImageFile = managedImageFile
            if hoverChanged || imagePreviewWindow == nil {
                guard let image = NSImage(contentsOf: managedImageFile.url) else {
                    hideImagePreview()
                    return
                }
                showImagePreview(image, for: event)
            } else {
                positionImagePreview(near: event)
            }
            return
        }

        if let managedImageFile = detectedManagedImageFileInTransientOverlays(at: position) {
            let hoverChanged = hoveredManagedImageFile != managedImageFile || hoveredImagePlaceholder != nil
            hoveredImagePlaceholder = nil
            hoveredManagedImageFile = managedImageFile
            if hoverChanged || imagePreviewWindow == nil {
                guard let image = NSImage(contentsOf: managedImageFile.url) else {
                    hideImagePreview()
                    return
                }
                showImagePreview(image, for: event)
            } else {
                positionImagePreview(near: event)
            }
            return
        }

        // Detect [Image #N] text placeholders (e.g. from Claude Code CLI).
        if let textPlaceholder = controller.detectedTextImagePlaceholder(at: position),
           let imageURL = textImagePlaceholderURLProvider?(controller.id, textPlaceholder.index) {
            let equivalent = TerminalController.DetectedImagePlaceholder(
                ownerID: controller.id,
                index: textPlaceholder.index,
                originalText: textPlaceholder.originalText,
                startCol: textPlaceholder.startCol,
                endCol: textPlaceholder.endCol
            )
            let hoverChanged = hoveredImagePlaceholder != equivalent || hoveredManagedImageFile != nil
            hoveredManagedImageFile = nil
            hoveredImagePlaceholder = equivalent
            if hoverChanged || imagePreviewWindow == nil {
                guard let image = NSImage(contentsOf: imageURL) else {
                    hideImagePreview()
                    return
                }
                showImagePreview(image, for: event)
            } else {
                positionImagePreview(near: event)
            }
            return
        }

        hideImagePreview()
    }

    private func detectedManagedImageFileInTransientOverlays(at position: GridPosition) -> TerminalController.DetectedManagedImageFile? {
        for overlay in activeTransientTextOverlaysForRendering() where overlay.row == position.row {
            if let detected = detectedManagedImageFile(
                in: overlay.text,
                row: overlay.row,
                baseCol: overlay.col,
                hoveredCol: position.col
            ) {
                return detected
            }
        }
        return nil
    }

    private func detectedManagedImageFile(
        in text: String,
        row: Int,
        baseCol: Int,
        hoveredCol: Int
    ) -> TerminalController.DetectedManagedImageFile? {
        let nsText = text as NSString
        let searchRange = NSRange(location: 0, length: nsText.length)
        for match in Self.quotedImagePathRegex.matches(in: text, options: [], range: searchRange) {
            guard match.numberOfRanges >= 2,
                  let pathRange = Range(match.range(at: 1), in: text),
                  let fullRange = Range(match.range, in: text) else {
                continue
            }

            let candidatePath = String(text[pathRange])
            let url = URL(fileURLWithPath: candidatePath).standardizedFileURL
            guard FileManager.default.fileExists(atPath: url.path) else {
                continue
            }

            let prefix = String(text[..<fullRange.lowerBound])
            let matched = String(text[fullRange])
            let startCol = baseCol + columnWidth(for: prefix)
            let endCol = startCol + columnWidth(for: matched) - 1
            guard hoveredCol >= startCol, hoveredCol <= endCol else { continue }

            return TerminalController.DetectedManagedImageFile(
                url: url,
                originalText: matched,
                startCol: startCol,
                endCol: endCol
            )
        }
        return nil
    }

    private func updateLinkHover(with event: NSEvent) {
        let commandHeld = event.modifierFlags.contains(.command)
        guard commandHeld,
              let controller = terminalController,
              let position = gridPosition(from: event),
              let link = controller.detectedLink(at: position) else {
            if hoveredLinkRange != nil {
                hoveredLinkRange = nil
                NSCursor.arrow.set()
            }
            return
        }

        let newRange = (row: position.row, startCol: link.startCol, endCol: link.endCol)
        if hoveredLinkRange?.row != newRange.row ||
           hoveredLinkRange?.startCol != newRange.startCol ||
           hoveredLinkRange?.endCol != newRange.endCol {
            hoveredLinkRange = newRange
            NSCursor.pointingHand.set()
        }
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard sender.draggingPasteboard.canReadObject(forClasses: [NSURL.self],
                                                      options: [.urlReadingFileURLsOnly: true]) else {
            return []
        }
        return .copy
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let controller = terminalController,
              let urls = sender.draggingPasteboard.readObjects(
                forClasses: [NSURL.self],
                options: [.urlReadingFileURLsOnly: true]
              ) as? [URL],
              !urls.isEmpty else {
            return false
        }

        if let onFileDropURLs {
            return onFileDropURLs(controller, urls)
        }

        let quotedPaths = urls.map { "'" + $0.path.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        controller.sendInput(quotedPaths.joined(separator: " "))
        return true
    }

    // MARK: - Mouse Events

    override func mouseDown(with event: NSEvent) {
        hideImagePreview()
        reconcileSelectionWithAppScroll()

        if event.modifierFlags.contains(.command) {
            if handleDetectedLinkClick(event) {
                return
            }
            if event.modifierFlags.contains(.shift),
               let onShiftCommandClick {
                onShiftCommandClick()
                return
            }
            window?.makeFirstResponder(self)
            if let onCmdClick {
                onCmdClick()
                return
            }
        }

        window?.makeFirstResponder(self)

        guard let pos = gridPosition(from: event) else { return }

        guard let controller = terminalController else { return }
        let globalRow = controller.viewportRowToGlobalRow(pos.row)
        let globalPos = GridPosition(row: globalRow, col: pos.col)

        if event.modifierFlags.contains(.shift),
           var sel = selectionForShiftClickExtension() {
            dismissApplicationDragSelection(at: pos)
            applicationSelection = nil
            applicationMultiClickPosition = nil
            sel.active = globalPos
            sel.mode = selectionMode(for: event)
            // Dragging on from a Shift press keeps moving the same end, as in text editors.
            sel.isDragging = true
            // Set the selection first: clearing the only anchor would stop following the text.
            selection = sel
            pendingShiftClickSelectionAnchor = nil
            return
        }

        // Detect multi-click (double/triple)
        let now = event.timestamp
        if let lastPos = lastClickPosition,
           lastPos == pos,
           now - lastClickTime < Self.multiClickInterval {
            clickCount += 1
        } else {
            clickCount = 1
        }
        lastClickTime = now
        lastClickPosition = pos

        learnApplicationHighlight()
        let backgroundsBeforeClick = clickCount == 1 && controller.applicationOwnsScrolling ? controller.screenBackgrounds() : nil
        if sendMouseEventIfNeeded(event, phase: .down, buttonOverride: 0) {
            if let backgroundsBeforeClick { applicationClickBackgrounds = backgroundsBeforeClick }
            applicationHoldsDragSelection = false
            applicationSelection = nil
            // A plain click drops the selection and becomes the next Shift+click anchor.
            pendingShiftClickSelectionAnchor = ShiftClickSelectionAnchor(position: globalPos)
            applicationMultiClickPosition = clickCount >= 2 ? globalPos : nil
            selection = nil
            return
        }

        if clickCount == 2 {
            // Double-click: word selection
            if let sel = controller.wordSelectionAtViewportPosition(pos) {
                pendingShiftClickSelectionAnchor = nil
                selection = sel
            }
            return
        }

        if clickCount >= 3 {
            // Triple-click: line selection
            // Setting the selection may take the controller's write lock.
            let cols = controller.withModel { $0.cols }
            pendingShiftClickSelectionAnchor = nil
            selection = TerminalSelection.lineSelection(row: globalRow, cols: cols)
            clickCount = 3 // cap
            return
        }

        // Start new selection
        var newSelection = TerminalSelection(anchor: globalPos, active: globalPos, mode: selectionMode(for: event))
        newSelection.isDragging = true
        pendingShiftClickSelectionAnchor = nil
        selection = newSelection
    }

    private func selectionMode(for event: NSEvent) -> SelectionMode {
        selectionMode(for: event.modifierFlags)
    }

    private func selectionMode(for modifiers: NSEvent.ModifierFlags) -> SelectionMode {
        modifiers.contains(.option) ? .rectangular : .normal
    }

    private func updateActiveSelectionMode(for modifiers: NSEvent.ModifierFlags) {
        guard var sel = selection, sel.isDragging else { return }
        let mode = selectionMode(for: modifiers)
        guard sel.mode != mode else { return }
        sel.mode = mode
        selection = sel
    }

    private func selectionForShiftClickExtension() -> TerminalSelection? {
        if var sel = selection {
            sel.isDragging = false
            return sel
        }
        guard let anchor = pendingShiftClickSelectionAnchor else { return nil }
        return TerminalSelection(anchor: anchor.position, active: anchor.position, mode: .normal)
    }

    private func handleDetectedLinkClick(_ event: NSEvent) -> Bool {
        guard let controller = terminalController,
              let position = gridPosition(from: event),
              let detectedLink = controller.detectedLink(at: position) else {
            return false
        }

        hoveredLinkRange = nil
        NSCursor.arrow.set()

        let scheme = detectedLink.url.scheme?.lowercased()
        if scheme == "http" || scheme == "https" {
            SystemActions.openURL(detectedLink.url)
            return true
        }

        let alert = NSAlert.pterm()
        alert.messageText = "Open this URL?"
        alert.informativeText = detectedLink.originalText
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Open")
        alert.addButton(withTitle: "Cancel")
        guard ModalPresenter.run(alert) == .alertFirstButtonReturn else {
            return true
        }

        SystemActions.openURL(detectedLink.url)
        return true
    }

    override func rightMouseDown(with event: NSEvent) {
        hideImagePreview()
        window?.makeFirstResponder(self)
        if !sendMouseEventIfNeeded(event, phase: .down, buttonOverride: 2) {
            showContextMenu(with: event)
        }
    }

    private func showContextMenu(with event: NSEvent) {
        ModalPresenter.popUp(buildContextMenu(), with: event, for: self)
    }

    private var aiChatWindowController: AIChatWindowController?

    func buildContextMenu() -> NSMenu {
        let menu = NSMenu()

        let copyItem = NSMenuItem(title: "Copy", action: #selector(performContextCopy(_:)), keyEquivalent: "")
        copyItem.target = self
        if selection == nil || selection?.isEmpty == true {
            copyItem.isEnabled = false
        }
        menu.addItem(copyItem)

        let pasteItem = NSMenuItem(title: "Paste", action: #selector(performContextPaste(_:)), keyEquivalent: "")
        pasteItem.target = self
        menu.addItem(pasteItem)

        menu.addItem(.separator())

        if onCmdClick != nil, let label = cmdClickMenuLabel, !label.isEmpty {
            let item = NSMenuItem(title: label, action: #selector(performContextToggleView(_:)), keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }

        menu.addItem(.separator())

        let summarizeItem = NSMenuItem(title: "Summarize Selection with AI", action: #selector(performAISummarize(_:)), keyEquivalent: "")
        summarizeItem.target = self
        summarizeItem.isEnabled = selection != nil && selection?.isEmpty == false
        menu.addItem(summarizeItem)

        let askItem = NSMenuItem(title: "Ask AI", action: #selector(performAIAsk(_:)), keyEquivalent: "")
        askItem.target = self
        menu.addItem(askItem)

        return menu
    }

    @objc private func performContextCopy(_ sender: Any?) {
        NSApp.sendAction(Selector(("copy:")), to: nil, from: self)
    }

    @objc private func performContextPaste(_ sender: Any?) {
        NSApp.sendAction(Selector(("paste:")), to: nil, from: self)
    }

    @objc private func performContextToggleView(_ sender: Any?) {
        onCmdClick?()
    }

    private func buildTerminalContext() -> AIService.TerminalContext? {
        guard let controller = terminalController else { return nil }
        return AIService.TerminalContext(
            workingDirectory: controller.workingDirectoryPath,
            foregroundProcess: controller.foregroundProcessName,
            viewportText: controller.viewportText(maxLines: 100)
        )
    }

    @objc private func performAISummarize(_ sender: Any?) {
        guard let text = selectedText(), !text.isEmpty else { return }
        let context = buildTerminalContext()
        let chatController = AIChatWindowController(terminalContext: context)
        chatController.showWindow()
        chatController.sendSummarizeRequest(text)
        aiChatWindowController = chatController
    }

    @objc private func performAIAsk(_ sender: Any?) {
        let context = buildTerminalContext()
        let chatController = AIChatWindowController(terminalContext: context)
        chatController.showWindow()
        aiChatWindowController = chatController
    }

    override func otherMouseDown(with event: NSEvent) {
        hideImagePreview()
        window?.makeFirstResponder(self)
        if !sendMouseEventIfNeeded(event, phase: .down, buttonOverride: 1) {
            super.otherMouseDown(with: event)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        reconcileSelectionWithAppScroll()
        if var sel = selection, sel.isDragging,
           let controller = terminalController {
            autoScrollSelectionIfNeeded(for: event)
            guard let pos = clampedGridPosition(from: event) else { return }

            let globalRow = controller.viewportRowToGlobalRow(pos.row)
            sel.active = GridPosition(row: globalRow, col: pos.col)
            sel.mode = selectionMode(for: event)
            selection = sel
            return
        }

        if sendMouseEventIfNeeded(event, phase: .dragged) {
            applicationHoldsDragSelection = true
            updateApplicationSelection(endingAt: event)
            return
        }
    }

    /// The application selects from the press to the mouse, in its own text.
    private func updateApplicationSelection(endingAt event: NSEvent) {
        guard let anchor = pendingShiftClickSelectionAnchor?.position,
              let controller = terminalController,
              let position = clampedGridPosition(from: event) else { return }
        applicationMultiClickPosition = nil
        applicationSelection = TerminalSelection(
            anchor: anchor,
            active: GridPosition(row: controller.viewportRowToGlobalRow(position.row), col: position.col),
            mode: .normal
        )
    }

    /// A drag that went to the application may have left its own highlight. pterm takes over
    /// the selection from here, so remove that highlight the way the user would, with a
    /// click, or shrinking the selection would leave the old extent painted.
    private func dismissApplicationDragSelection(at position: GridPosition) {
        guard applicationHoldsDragSelection, let controller = terminalController else { return }
        applicationHoldsDragSelection = false
        guard let state = controller.withModel({ model -> MouseReportingState? in
            guard model.mouseReporting != .none else { return nil }
            return MouseReportingState(mode: model.mouseReporting, protocolMode: model.mouseProtocol)
        }) else { return }
        sendMouseReport(button: 0, position: position, phase: .press, protocolMode: state.protocolMode, to: controller)
        sendMouseReport(button: 0, position: position, phase: .release, protocolMode: state.protocolMode, to: controller)
    }

    override func rightMouseDragged(with event: NSEvent) {
        if !sendMouseEventIfNeeded(event, phase: .dragged) {
            super.rightMouseDragged(with: event)
        }
    }

    override func otherMouseDragged(with event: NSEvent) {
        if !sendMouseEventIfNeeded(event, phase: .dragged) {
            super.otherMouseDragged(with: event)
        }
    }

    private func autoScrollSelectionIfNeeded(for event: NSEvent) {
        guard let controller = terminalController,
              let renderer = renderer else { return }

        let location = convert(event.locationInWindow, from: nil)
        let margin = renderer.glyphAtlas.cellHeight
        guard margin > 0 else { return }

        if controller.applicationOwnsScrolling {
            let distance = location.y < 0 ? -location.y : location.y - bounds.height
            guard distance > 0, let position = clampedGridPosition(from: event),
                  let state = controller.withModel({ model -> MouseReportingState? in
                      guard model.mouseReporting != .none else { return nil }
                      return MouseReportingState(mode: model.mouseReporting, protocolMode: model.mouseProtocol)
                  }) else { return }
            let button = location.y < 0 ? MouseReportEncoder.wheelDownButton : MouseReportEncoder.wheelUpButton
            sendWheelReports(button: button, count: max(1, Int(ceil(distance / margin))), position: position,
                             protocolMode: state.protocolMode, to: controller)
            return
        }

        if location.y < 0 {
            let lines = max(1, Int(ceil(abs(location.y) / margin)))
            if controller.scrollDown(lines: lines) {
                (enclosingScrollView as? TerminalScrollView)?.syncScroller()
            }
        } else if location.y > bounds.height {
            let lines = max(1, Int(ceil((location.y - bounds.height) / margin)))
            if controller.scrollUp(lines: lines) {
                (enclosingScrollView as? TerminalScrollView)?.syncScroller()
            }
        }
    }

    override func mouseUp(with event: NSEvent) {
        defer { pressedMouseButton = nil }
        reconcileSelectionWithAppScroll()
        if var sel = selection, sel.isDragging {
            if let pos = gridPosition(from: event),
               let controller = terminalController {
                let globalRow = controller.viewportRowToGlobalRow(pos.row)
                sel.active = GridPosition(row: globalRow, col: pos.col)
            }
            sel.mode = selectionMode(for: event)
            sel.isDragging = false

            // If the selection is empty (click without drag), clear it
            if sel.isEmpty {
                pendingShiftClickSelectionAnchor = ShiftClickSelectionAnchor(position: sel.anchor)
                selection = nil
            } else {
                pendingShiftClickSelectionAnchor = nil
                selection = sel
            }
            return
        }

        if sendMouseEventIfNeeded(event, phase: .up) {
            if applicationHoldsDragSelection {
                updateApplicationSelection(endingAt: event)
            }
            return
        }
    }

    override func rightMouseUp(with event: NSEvent) {
        defer { pressedMouseButton = nil }
        if !sendMouseEventIfNeeded(event, phase: .up) {
            super.rightMouseUp(with: event)
        }
    }

    override func otherMouseUp(with event: NSEvent) {
        defer { pressedMouseButton = nil }
        if !sendMouseEventIfNeeded(event, phase: .up) {
            super.otherMouseUp(with: event)
        }
    }

    override func scrollWheel(with event: NSEvent) {
        hideImagePreview()
        if sendMouseEventIfNeeded(event, phase: .scroll) {
            return
        }
        // The wheel moves the terminal's own scroll position, line by line, straight from the
        // event. The view never moves inside its scroll view, so handing the event to
        // NSScrollView would only start AppKit's gesture tracking of a clip view that has
        // nothing to scroll, and leave the position to be guessed back from where that clip
        // view ended up. The scroll view shows the result; it does not decide it.
        guard let controller = terminalController,
              let renderer = renderer else { return }

        let cellH = renderer.glyphAtlas.cellHeight
        guard cellH > 0 else { return }

        if event.phase.contains(.began) {
            scrollAccumulator = 0
        }
        let step = Self.wheelScrollLines(
            delta: event.scrollingDeltaY,
            precise: event.hasPreciseScrollingDeltas,
            cellHeight: cellH,
            accumulator: scrollAccumulator
        )
        scrollAccumulator = step.accumulator
        guard step.lines != 0 else { return }

        let result = controller.scroll(byLines: step.lines)
        guard result.changed else { return }
        wheelScrollSerial &+= 1
        (enclosingScrollView as? TerminalScrollView)?.showWheelScroll(to: result.position, cellHeight: cellH)
        requestInteractiveDisplayUpdate()
    }

    /// Whole lines a wheel event scrolls, and what is left over for the next event.
    ///
    /// A trackpad reports points, which add up until they fill a line. A wheel mouse reports
    /// notches already scaled by the system's acceleration, and every notch moves at least a line.
    static func wheelScrollLines(
        delta: CGFloat,
        precise: Bool,
        cellHeight: CGFloat,
        accumulator: CGFloat
    ) -> (accumulator: CGFloat, lines: Int) {
        guard delta != 0 else { return (accumulator, 0) }
        guard precise else {
            return (0, Int(delta.rounded(.awayFromZero)))
        }
        return accumulatedMouseWheelSteps(delta: delta, cellHeight: cellHeight, accumulator: accumulator)
    }

    /// Redraw on the next display refresh. What the user moves with their own hand is not
    /// paced like output: it has to follow the fingers at the rate the display can show.
    private func requestInteractiveDisplayUpdate() {
        idleBufferReleaseTimer?.invalidate()
        idleBufferReleaseTimer = nil
        if renderingSuppressed,
           let splitContainer = enclosingScrollView?.superview as? SplitTerminalContainerView {
            splitContainer.requestRender()
            return
        }
        cancelDeferredDisplayUpdate()
        setNeedsDisplay(bounds)
    }

    private enum MousePhase {
        case down
        case up
        case dragged
        case moved
        case scroll
    }

    private func sendMouseEventIfNeeded(_ event: NSEvent,
                                        phase: MousePhase,
                                        buttonOverride: Int? = nil) -> Bool {
        guard !event.modifierFlags.contains(.option),
              let controller = terminalController,
              let position = clampedGridPosition(from: event),
              let state = controller.withModel({ model -> MouseReportingState? in
                  guard model.mouseReporting != .none else { return nil }
                  return MouseReportingState(mode: model.mouseReporting, protocolMode: model.mouseProtocol)
              }) else {
            return false
        }

        switch phase {
        case .down:
            pressedMouseButton = buttonOverride ?? mouseButtonCode(for: event)
            guard let button = pressedMouseButton else { return false }
            sendMouseReport(button: button, position: position, phase: .press,
                            protocolMode: state.protocolMode, to: controller)
            return true
        case .up:
            // A release belongs to the press the application was told about. A press that
            // pterm took for itself (a selection, a Command+click) has none to report.
            guard let button = pressedMouseButton else { return false }
            guard state.mode != .x10 else { return true }
            sendMouseReport(button: button,
                            position: position, phase: .release,
                            protocolMode: state.protocolMode, to: controller)
            return true
        case .dragged:
            guard state.mode == .buttonEvent || state.mode == .anyEvent,
                  let button = pressedMouseButton else { return false }
            sendMouseReport(button: button, position: position, phase: .drag,
                            protocolMode: state.protocolMode, to: controller)
            return true
        case .moved:
            guard state.mode == .anyEvent else { return false }
            sendMouseReport(button: MouseReportEncoder.noButton, position: position, phase: .motion,
                            protocolMode: state.protocolMode, to: controller)
            return true
        case .scroll:
            if event.hasPreciseScrollingDeltas {
                guard let renderer else { return true }
                let cellH = renderer.glyphAtlas.cellHeight
                guard cellH > 0 else { return true }

                if !event.momentumPhase.isEmpty {
                    if event.momentumPhase.contains(.began) {
                        mouseReportMomentumScrollAccumulator = 0
                    }
                    if event.momentumPhase.contains(.ended) || event.momentumPhase.contains(.cancelled) {
                        mouseReportMomentumScrollAccumulator = 0
                    }
                    if mouseReportDirectScrollGestureActive {
                        return true
                    }
                    guard event.scrollingDeltaY != 0 else { return true }
                    let result = Self.accumulatedMouseWheelSteps(
                        delta: event.scrollingDeltaY,
                        cellHeight: cellH,
                        accumulator: mouseReportMomentumScrollAccumulator
                    )
                    mouseReportMomentumScrollAccumulator = result.accumulator
                    guard result.lines != 0 else { return true }
                    let button = result.lines > 0 ? MouseReportEncoder.wheelUpButton : MouseReportEncoder.wheelDownButton
                    sendWheelReports(button: button, count: abs(result.lines), position: position,
                                     protocolMode: state.protocolMode, to: controller)
                    return true
                }

                if event.phase.contains(.began) {
                    mouseReportDirectScrollAccumulator = 0
                    mouseReportMomentumScrollAccumulator = 0
                    mouseReportDirectScrollGestureActive = true
                }
                if event.phase.contains(.ended) || event.phase.contains(.cancelled) {
                    mouseReportDirectScrollAccumulator = 0
                    mouseReportDirectScrollGestureActive = false
                }
                guard event.scrollingDeltaY != 0 else { return true }

                let result = Self.accumulatedMouseWheelSteps(
                    delta: event.scrollingDeltaY,
                    cellHeight: cellH,
                    accumulator: mouseReportDirectScrollAccumulator
                )
                mouseReportDirectScrollAccumulator = result.accumulator
                guard result.lines != 0 else { return true }

                let button = result.lines > 0 ? MouseReportEncoder.wheelUpButton : MouseReportEncoder.wheelDownButton
                sendWheelReports(button: button, count: abs(result.lines), position: position,
                                 protocolMode: state.protocolMode, to: controller)
                return true
            }

            mouseReportDirectScrollAccumulator = 0
            mouseReportMomentumScrollAccumulator = 0
            mouseReportDirectScrollGestureActive = false
            guard event.scrollingDeltaY != 0 else { return true }
            let button = event.scrollingDeltaY > 0 ? MouseReportEncoder.wheelUpButton : MouseReportEncoder.wheelDownButton
            sendWheelReports(button: button, count: 1, position: position,
                             protocolMode: state.protocolMode, to: controller)
            return true
        }
    }

    private static func accumulatedMouseWheelSteps(
        delta: CGFloat,
        cellHeight: CGFloat,
        accumulator: CGFloat
    ) -> (accumulator: CGFloat, lines: Int) {
        var nextAccumulator = accumulator
        if nextAccumulator != 0, (nextAccumulator > 0) != (delta > 0) {
            nextAccumulator = 0
        }
        nextAccumulator += delta
        let lines = Int(nextAccumulator / cellHeight)
        if lines == 0 {
            return (nextAccumulator, 0)
        }
        nextAccumulator -= CGFloat(lines) * cellHeight
        return (nextAccumulator, lines)
    }

    private func clampedGridPosition(from event: NSEvent) -> GridPosition? {
        guard let controller = terminalController,
              let position = gridPosition(from: event) else { return nil }
        let size = controller.withModel { ($0.rows, $0.cols) }
        return GridPosition(
            row: min(max(position.row, 0), max(0, size.0 - 1)),
            col: min(max(position.col, 0), max(0, size.1 - 1))
        )
    }

    private func mouseButtonCode(for event: NSEvent) -> Int? {
        switch event.type {
        case .leftMouseDown, .leftMouseDragged, .leftMouseUp:
            return 0
        case .rightMouseDown, .rightMouseDragged, .rightMouseUp:
            return 2
        case .otherMouseDown, .otherMouseDragged, .otherMouseUp:
            return 1
        default:
            return 0
        }
    }

    private func sendWheelReports(button: Int,
                                  count: Int,
                                  position: GridPosition,
                                  protocolMode: TerminalModel.MouseProtocol,
                                  to controller: TerminalController) {
        learnApplicationHighlight()
        guard let report = MouseReportEncoder.encode(button: button,
                                                     column: position.col,
                                                     row: position.row,
                                                     phase: .wheel,
                                                     protocolMode: protocolMode) else { return }
        controller.sendApplicationWheel(report: report, button: button, count: count)
    }

    private func sendMouseReport(button: Int,
                                 position: GridPosition,
                                 phase: MouseReportEncoder.Phase,
                                 protocolMode: TerminalModel.MouseProtocol,
                                 to controller: TerminalController) {
        guard let report = MouseReportEncoder.encode(button: button,
                                                     column: position.col,
                                                     row: position.row,
                                                     phase: phase,
                                                     protocolMode: protocolMode) else { return }
        controller.sendInput(report)
    }

    // MARK: - Selection Attached to Application-Scrolled Text

    private func updateAppScrollFollowing() {
        guard let controller = terminalController else { return }
        let needsFollowing = selectionStorage != nil || pendingShiftClickSelectionAnchor != nil
            || applicationSelection != nil
        if needsFollowing, appScrollFollowing == nil, controller.applicationOwnsScrolling {
            let state = controller.beginAppScrollSelectionTracking()
            appScrollFollowing = (state.generation, state.globalShift, state.joinCount)
        } else if !needsFollowing, appScrollFollowing != nil {
            stopFollowingAppScrolledText()
        }
    }

    private func stopFollowingAppScrolledText() {
        guard appScrollFollowing != nil else { return }
        appScrollFollowing = nil
        terminalController?.endAppScrollSelectionTracking()
    }

    /// Moves the selection by whatever the application has scrolled since the last call.
    private func reconcileSelectionWithAppScroll() {
        guard let following = appScrollFollowing, let controller = terminalController else { return }
        let state = controller.appScrollSelectionState()
        guard state.generation == following.generation else {
            // The text cannot be located anymore, so there is nothing left to select.
            appScrollFollowing = nil
            selectionStorage = nil
            pendingShiftClickSelectionAnchor = nil
            applicationSelection = nil
            applicationMultiClickPosition = nil
            return
        }
        appScrollFollowing = (following.generation, state.globalShift, state.joinCount)
        guard state.globalShift != following.appliedShift || state.joinCount != following.joinCount else {
            if var moved = selectionStorage, moved.paintableViewportRows != state.movingBand {
                moved.paintableViewportRows = state.movingBand
                selectionStorage = moved
            }
            return
        }
        func moved(_ position: GridPosition) -> GridPosition {
            GridPosition(row: controller.appScrollGlobalRow(ofRow: position.row,
                                                            atShift: following.appliedShift,
                                                            joinCount: following.joinCount,
                                                            in: state),
                         col: position.col)
        }
        func moved(_ selection: TerminalSelection) -> TerminalSelection {
            var result = selection
            result.anchor = moved(selection.anchor)
            result.active = moved(selection.active)
            return result
        }
        if let anchor = pendingShiftClickSelectionAnchor {
            pendingShiftClickSelectionAnchor = ShiftClickSelectionAnchor(position: moved(anchor.position))
        }
        applicationSelection = applicationSelection.map(moved)
        applicationMultiClickPosition = applicationMultiClickPosition.map(moved)
        if let before = applicationClickBackgrounds {
            applicationClickBackgrounds?.firstGlobalRow = moved(GridPosition(row: before.firstGlobalRow, col: 0)).row
        }
        if let current = selectionStorage {
            var result = moved(current)
            result.paintableViewportRows = state.movingBand
            selectionStorage = result
        }
    }

    /// The selection aligned with the frame in `snapshot`, which may be older than the
    /// shift already applied to the selection.
    func selection(alignedWith snapshot: TerminalController.RenderSnapshot) -> TerminalSelection? {
        guard let current = selection else { return nil }
        guard let following = appScrollFollowing else { return current }
        return current.offsetRows(by: snapshot.appScrollSelectionShift - following.appliedShift)
    }

    // MARK: - Selection API

    /// Clear the current selection.
    func clearSelection() {
        pendingShiftClickSelectionAnchor = nil
        applicationSelection = nil
        applicationMultiClickPosition = nil
        selection = nil
    }

    func beginSearch() {
        if selectionBeforeSearch == nil {
            selectionBeforeSearch = selection
        }
        (enclosingScrollView as? TerminalScrollView)?.showSearchMatchMap()
    }

    func updateSearch(query: String) -> (current: Int?, total: Int) {
        guard let controller = terminalController else {
            searchMatches = []
            currentSearchIndex = nil
            selection = nil
            syncSearchMatchMap()
            return (nil, 0)
        }
        if query.isEmpty {
            searchMatches = []
            currentSearchIndex = nil
            selection = selectionBeforeSearch
            syncSearchMatchMap()
            return (nil, 0)
        }

        searchMatches = controller.findMatches(for: query)
        if searchMatches.isEmpty {
            currentSearchIndex = nil
            selection = nil
            syncSearchMatchMap()
            return (nil, 0)
        }

        currentSearchIndex = 0
        selection = controller.revealSearchMatch(searchMatches[0])
        syncSearchMatchMap()
        return (1, searchMatches.count)
    }

    func navigateSearch(forward: Bool) -> (current: Int?, total: Int) {
        guard let controller = terminalController, !searchMatches.isEmpty else {
            return (nil, 0)
        }
        let nextIndex: Int
        if let currentSearchIndex {
            let delta = forward ? 1 : -1
            nextIndex = (currentSearchIndex + delta + searchMatches.count) % searchMatches.count
        } else {
            nextIndex = 0
        }
        currentSearchIndex = nextIndex
        selection = controller.revealSearchMatch(searchMatches[nextIndex])
        syncSearchMatchMap()
        return (nextIndex + 1, searchMatches.count)
    }

    func endSearch() {
        searchMatches = []
        currentSearchIndex = nil
        // Clear search selection but preserve current scroll position.
        // Do NOT restore selectionBeforeSearch — the user expects to stay
        // at the scroll position where they last navigated.
        selection = nil
        selectionBeforeSearch = nil
        (enclosingScrollView as? TerminalScrollView)?.hideSearchMatchMap()
    }

    private func syncSearchMatchMap() {
        guard let scrollView = enclosingScrollView as? TerminalScrollView,
              let controller = terminalController else { return }

        let (sbCount, viewRows, offset) = controller.withViewport { model, scrollback, scrollOffset in
            (scrollback.rowCount, model.rows, scrollOffset)
        }

        let state = SearchMatchMapView.State(
            totalRows: sbCount + viewRows,
            viewportRows: viewRows,
            scrollOffset: offset,
            matches: searchMatches.map { .init(absoluteRow: $0.absoluteRow) },
            currentMatchIndex: currentSearchIndex
        )
        scrollView.updateSearchMatchMap(state: state)
    }

    /// Select all text in the terminal.
    func selectAll() {
        guard let controller = terminalController else { return }
        // Setting the selection may take the controller's write lock, so it happens after
        // the read of the buffer has ended.
        let extent = controller.entireBufferExtent()
        var everything = TerminalSelection(
            anchor: GridPosition(row: extent.firstGlobalRow, col: 0),
            active: GridPosition(row: extent.lastGlobalRow, col: extent.cols - 1),
            mode: .normal
        )
        everything.coversEntireBuffer = true
        pendingShiftClickSelectionAnchor = nil
        selection = everything
    }

    /// Get the selected text, or nil if no selection.
    func selectedText() -> String? {
        guard let controller = terminalController else { return nil }
        if let sel = selection, !sel.isEmpty {
            if sel.coversEntireBuffer { return controller.allText() }
            return controller.selectedText(for: sel)
        }
        return selectionHeldByApplication().map {
            controller.applicationSelectedText(for: $0, paintedWith: applicationHighlightLooks)
        }
    }

    /// What the application shows as selected. pterm has no selection of its own then, yet
    /// copying must not reach the application: it takes that key for an interrupt.
    private func selectionHeldByApplication() -> TerminalSelection? {
        guard let controller = terminalController else { return nil }
        learnApplicationHighlight()
        if let dragged = applicationSelection, !dragged.isEmpty,
           controller.applicationHighlights(dragged, paintedWith: applicationHighlightLooks) {
            return dragged
        }
        if let position = applicationMultiClickPosition, let before = applicationClickBackgrounds {
            return controller.applicationHighlightSelection(atGlobalRow: position.row, since: before,
                                                            paintedWith: applicationHighlightLooks)
        }
        return nil
    }

    /// Notes how the application painted the current selection while the screen before it is
    /// still comparable, including before the press that replaces it: a new selection inside
    /// the old one changes nothing, and could not tell by itself that it is highlighted.
    private func learnApplicationHighlight() {
        guard let controller = terminalController else { return }
        reconcileSelectionWithAppScroll()
        guard let before = applicationClickBackgrounds,
              let current = applicationSelection ?? applicationMultiClickPosition.flatMap({
                  controller.applicationHighlightSelection(atGlobalRow: $0.row, since: before,
                                                           paintedWith: applicationHighlightLooks)
              }) else { return }
        applicationHighlightLooks.formUnion(controller.applicationHighlightLooks(in: current, since: before))
    }

    func cutMarkedText() -> String? {
        guard let text = markedTextStorage?.string, !text.isEmpty else { return nil }
        unmarkText()
        pendingTextInputHandled = true
        return text
    }

    @discardableResult
    func undoMarkedText() -> Bool {
        guard hasMarkedText() else { return false }
        unmarkText()
        pendingTextInputHandled = true
        return true
    }

    // MARK: - Resize

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        hideImagePreview()
        _ = syncDrawableSizeToBoundsIfNeeded()
        updateTerminalSize(notificationMode: .immediateOnly)
        updateMarkedTextOverlay()
        requestDisplayUpdate()
    }

    override func setBoundsSize(_ newSize: NSSize) {
        super.setBoundsSize(newSize)
        hideImagePreview()
        _ = syncDrawableSizeToBoundsIfNeeded()
        updateTerminalSize(notificationMode: .immediateOnly)
        updateMarkedTextOverlay()
        requestDisplayUpdate()
    }

    @discardableResult
    private func updateTerminalSize() -> Bool {
        guard let renderer = renderer,
              let controller = terminalController else { return false }

        let cellW = renderer.glyphAtlas.cellWidth
        let cellH = renderer.glyphAtlas.cellHeight

        guard cellW > 0, cellH > 0 else { return false }

        let pad = renderer.gridPadding * 2  // padding on both sides
        let cols = max(1, Int((bounds.width - pad) / cellW))
        let rows = max(1, Int((bounds.height - pad) / cellH))

        let currentSize = controller.withModel { model in
            (rows: model.rows, cols: model.cols)
        }
        guard currentSize.rows != rows || currentSize.cols != cols else {
            return false
        }

        controller.resize(rows: rows, cols: cols)

        // Clear selection on resize (grid coordinates change)
        clearSelection()
        return true
    }

    @discardableResult
    private func updateTerminalSize(notificationMode: ResizeNotificationMode) -> Bool {
        let changed = updateTerminalSize()
        guard changed else { return false }
        switch notificationMode {
        case .immediateOnly:
            cancelDeferredResizeNotifications()
        case .immediateAndDeferred:
            scheduleDeferredResizeNotification()
        }
        return true
    }

    private func cancelDeferredResizeNotifications() {
        deferredResizeNotificationWorkItems.forEach { $0.cancel() }
        deferredResizeNotificationWorkItems.removeAll()
    }

    private func scheduleDeferredResizeNotification() {
        cancelDeferredResizeNotifications()
        guard let controller = terminalController else { return }
        let delays: [TimeInterval] = [0.05, 0.20]
        deferredResizeNotificationWorkItems = delays.map { delay in
            let workItem = DispatchWorkItem { [weak self, weak controller] in
                guard let self, let controller, self.terminalController === controller else { return }
                controller.notifyCurrentSizeChanged()
                self.requestDisplayUpdate()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
            return workItem
        }
    }

    /// Called when font size changes. Recalculates terminal grid dimensions.
    func fontSizeDidChange() {
        updateTerminalSize(notificationMode: .immediateAndDeferred)
        updateMarkedTextOverlay()
        requestDisplayUpdate()
    }

    /// Update only the IME overlay without triggering a terminal resize.
    func updateMarkedTextOverlayPublic() {
        updateMarkedTextOverlay()
    }

    /// Force a resize pass using the current viewport immediately.
    /// Split/focused transitions can change width before the next output arrives,
    /// and we want the PTY rows/cols to match right away.
    func refreshTerminalLayoutForCurrentBounds() {
        _ = syncDrawableSizeToBoundsIfNeeded()
        updateTerminalSize(notificationMode: .immediateOnly)
        updateMarkedTextOverlay()
        requestDisplayUpdate()
    }

    static func clampedImagePreviewSize(
        for imageSize: NSSize,
        maxSize: NSSize = NSSize(width: 640, height: 480)
    ) -> NSSize {
        guard imageSize.width > 0, imageSize.height > 0 else { return .zero }
        let widthScale = maxSize.width / imageSize.width
        let heightScale = maxSize.height / imageSize.height
        let scale = min(1.0, widthScale, heightScale)
        return NSSize(width: floor(imageSize.width * scale), height: floor(imageSize.height * scale))
    }

    private func showImagePreview(_ image: NSImage, for event: NSEvent) {
        let clampedSize = Self.clampedImagePreviewSize(for: image.size)
        guard clampedSize.width > 0, clampedSize.height > 0 else {
            hideImagePreview()
            return
        }

        let previewWindow: NSWindow
        let previewView: NSImageView
        if let existingWindow = imagePreviewWindow, let existingView = imagePreviewView {
            previewWindow = existingWindow
            previewView = existingView
        } else {
            let window = NSWindow(
                contentRect: NSRect(origin: .zero, size: NSSize(width: clampedSize.width + 16, height: clampedSize.height + 16)),
                styleMask: .borderless,
                backing: .buffered,
                defer: false
            )
            window.isOpaque = false
            window.backgroundColor = .clear
            window.level = .statusBar
            window.hasShadow = true
            window.ignoresMouseEvents = true
            window.collectionBehavior = [.transient, .ignoresCycle, .moveToActiveSpace]

            let root = NSVisualEffectView(frame: NSRect(origin: .zero, size: window.frame.size))
            root.material = .hudWindow
            root.blendingMode = .withinWindow
            root.state = .active
            root.wantsLayer = true
            root.layer?.cornerRadius = 10
            root.layer?.masksToBounds = true

            let imageView = NSImageView(frame: root.bounds.insetBy(dx: 8, dy: 8))
            imageView.imageScaling = .scaleProportionallyUpOrDown
            imageView.imageAlignment = .alignCenter
            root.addSubview(imageView)
            window.contentView = root

            imagePreviewWindow = window
            imagePreviewView = imageView
            previewWindow = window
            previewView = imageView
        }

        previewView.image = image
        previewWindow.setContentSize(NSSize(width: clampedSize.width + 16, height: clampedSize.height + 16))
        if let root = previewWindow.contentView {
            root.frame = NSRect(origin: .zero, size: previewWindow.frame.size)
            previewView.frame = root.bounds.insetBy(dx: 8, dy: 8)
        }
        positionImagePreview(near: event)
        previewWindow.orderFront(nil)
    }

    private func positionImagePreview(near event: NSEvent) {
        guard let previewWindow = imagePreviewWindow,
              let hostWindow = window else { return }

        // Use window coordinates directly — view-local coords are offset
        // in split view and must not be passed to convertToScreen.
        var screenPoint = hostWindow.convertToScreen(NSRect(
            x: event.locationInWindow.x + 16,
            y: event.locationInWindow.y - 16,
            width: 0,
            height: 0
        )).origin
        let previewSize = previewWindow.frame.size

        if let visibleFrame = hostWindow.screen?.visibleFrame ?? NSScreen.main?.visibleFrame {
            if screenPoint.x + previewSize.width > visibleFrame.maxX {
                screenPoint.x = max(visibleFrame.minX, visibleFrame.maxX - previewSize.width - 12)
            }
            if screenPoint.y - previewSize.height < visibleFrame.minY {
                screenPoint.y = min(visibleFrame.maxY - previewSize.height, screenPoint.y + 32)
            } else {
                screenPoint.y -= previewSize.height
            }
        }

        previewWindow.setFrameOrigin(screenPoint)
    }

    private func hideImagePreview() {
        hoveredImagePlaceholder = nil
        hoveredManagedImageFile = nil
        imagePreviewWindow?.orderOut(nil)
        imagePreviewView = nil
        imagePreviewWindow = nil
    }

    private func currentCursorRect() -> NSRect {
        guard let controller = terminalController,
              let renderer = renderer else {
            return .zero
        }
        let cursor = controller.withModel { $0.cursor }
        return NSRect(
            x: renderer.gridPadding + CGFloat(cursor.col) * renderer.glyphAtlas.cellWidth,
            y: bounds.height - renderer.gridPadding - CGFloat(cursor.row + 1) * renderer.glyphAtlas.cellHeight,
            width: renderer.glyphAtlas.cellWidth,
            height: renderer.glyphAtlas.cellHeight
        )
    }

    private func updateMarkedTextOverlay() {
        // Only create/maintain the CATextLayer for active composition
        // (markedTextStorage). Deferred overlay storage is handled
        // exclusively by the Metal TransientTextOverlay pipeline.
        guard let markedTextStorage,
              !markedTextStorage.string.isEmpty,
              let renderer = renderer else {
            destroyMarkedTextLayer()
            return
        }
        configureMarkedTextLayer()
        guard let markedTextLayer else { return }

        let font = NSFont(name: renderer.glyphAtlas.fontName, size: renderer.glyphAtlas.fontSize)
            ?? NSFont.monospacedSystemFont(ofSize: renderer.glyphAtlas.fontSize, weight: .regular)
        let cursorRect = currentCursorRect()
        markedTextLayer.contentsScale = currentBackingScaleFactor()
        markedTextLayer.string = nil
        markedTextLayer.frame = bounds
        rebuildMarkedTextGlyphLayers(
            for: markedTextStorage.string,
            font: font,
            cursorRect: cursorRect,
            contentsScale: markedTextLayer.contentsScale
        )
        // Hidden: Metal TransientTextOverlay handles visible rendering.
        // The layer is kept for layout data (glyph frames, contentsScale).
        markedTextLayer.isHidden = true
    }

    private func rebuildMarkedTextGlyphLayers(
        for text: String,
        font: NSFont,
        cursorRect: CGRect,
        contentsScale: CGFloat
    ) {
        guard let renderer else { return }

        markedTextGlyphFrames.removeAll(keepingCapacity: false)

        let scale = renderer.glyphAtlas.scaleFactor
        let baseY = cursorRect.minY
        let textHeight = max(font.boundingRectForFont.height, cursorRect.height)
        var columnOffsetPoints: CGFloat = 0

        for character in text {
            let grapheme = String(character)
            let columnWidth = max(self.columnWidth(for: grapheme), 1)
            defer { columnOffsetPoints += CGFloat(columnWidth) * renderer.glyphAtlas.cellWidth }

            guard let firstScalar = grapheme.unicodeScalars.first,
                  firstScalar.value > 0x20,
                  let glyph = renderer.glyphAtlas.glyphInfo(for: firstScalar.value),
                  glyph.pixelWidth > 0 else {
                continue
            }

            let glyphX: CGFloat
            if columnWidth == 1 {
                glyphX = cursorRect.minX + columnOffsetPoints + (CGFloat(glyph.cellOffsetX) / scale)
            } else {
                let spanWidth = CGFloat(columnWidth) * renderer.glyphAtlas.cellWidth
                glyphX = cursorRect.minX +
                    columnOffsetPoints +
                    (CGFloat(glyph.cellOffsetX) / scale) +
                    ((spanWidth - renderer.glyphAtlas.cellWidth) * 0.5)
            }

            let glyphFrame = NSRect(
                x: glyphX,
                y: baseY,
                width: max(CGFloat(glyph.pixelWidth) / scale, 1),
                height: textHeight
            )
            markedTextGlyphFrames.append(glyphFrame)
        }
    }

    private func shouldAnimateCommittedTextPreview(for text: String) -> Bool {
        guard !text.isEmpty,
              !hasMarkedText(),
              !text.contains("\n"),
              !text.contains("\r") else {
            return false
        }
        return text.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) }
    }

    private func previewAlpha(for committedTextPreview: CommittedTextPreview, progress: Double) -> Float {
        let easedProgress = progress * progress * (3.0 - 2.0 * progress)
        switch committedTextPreview.kind {
        case .fadeIn:
            let delayedProgress = pow(progress, 2.1)
            let smoothedProgress = delayedProgress * delayedProgress * (3.0 - 2.0 * delayedProgress)
            return Float(0.02 + 0.98 * smoothedProgress)
        case .fadeOut:
            return Float(0.4 * (1.0 - easedProgress))
        case .hold:
            return 1.0
        }
    }

    private func overlay(for committedTextPreview: CommittedTextPreview, at now: CFTimeInterval) -> MetalRenderer.TransientTextOverlay? {
        let elapsed = now - committedTextPreview.startedAt
        guard elapsed < committedTextPreview.duration else { return nil }
        let progress = max(0.0, min(1.0, elapsed / committedTextPreview.duration))
        let alpha = previewAlpha(for: committedTextPreview, progress: progress)
        return MetalRenderer.TransientTextOverlay(
            text: committedTextPreview.text,
            row: committedTextPreview.row,
            col: committedTextPreview.col,
            columnWidth: committedTextPreview.columnWidth,
            cursorRow: committedTextPreview.cursorRow,
            cursorCol: committedTextPreview.cursorCol,
            masksGridGlyphs: committedTextPreview.kind == .fadeIn || committedTextPreview.kind == .hold,
            verticalOffset: committedTextPreview.kind == .fadeOut ? Float(20.0 * easedFall(progress)) : 0,
            alpha: alpha
        )
    }

    func activeCommittedTextPreviewOverlays() -> [MetalRenderer.TransientTextOverlay] {
        guard !committedTextPreviews.isEmpty else { return [] }
        let now = CACurrentMediaTime()
        committedTextPreviews = committedTextPreviews.filter { now - $0.startedAt < $0.duration }
        if committedTextPreviews.isEmpty {
            committedTextPreviewTimer?.invalidate()
            committedTextPreviewTimer = nil
            return []
        }
        return committedTextPreviews.compactMap { overlay(for: $0, at: now) }
    }

    private func easedFall(_ progress: Double) -> Double {
        progress * progress * (3.0 - 2.0 * progress)
    }

    private func activeMarkedTextTransientOverlays() -> [MetalRenderer.TransientTextOverlay] {
        let now = CACurrentMediaTime()
        guard let controller = terminalController,
              let visibleMarkedTextStorage = visibleMarkedTextStorage() else {
            return []
        }

        if let segment = markedTextAnimatedSegment,
           now - segment.startedAt >= 0.20 {
            markedTextAnimatedSegment = nil
        }

        let cursor = controller.withModel { $0.cursor }
        let visibleString = visibleMarkedTextStorage.string
        let visibleSelection = visibleMarkedTextSelection()
        let nsString = visibleString as NSString
        let selectionLocation = visibleSelection.location == NSNotFound
            ? nsString.length
            : min(max(0, visibleSelection.location), nsString.length)
        let prefix = nsString.substring(to: selectionLocation)
        let cursorCol = cursor.col + (prefix.isEmpty ? 0 : columnWidth(for: prefix))
        let markedTextAlpha: Float = 0.4

        guard let segment = markedTextAnimatedSegment,
              !segment.text.isEmpty else {
            return [
                MetalRenderer.TransientTextOverlay(
                    text: visibleString,
                    row: cursor.row,
                    col: cursor.col,
                    columnWidth: columnWidth(for: visibleString),
                    cursorRow: cursor.row,
                    cursorCol: cursorCol,
                    masksGridGlyphs: true,
                    verticalOffset: 0,
                    alpha: markedTextAlpha,
                    underline: true
                )
            ]
        }

        let characters = Array(visibleString)
        let prefixCharacters = characters.prefix(segment.colOffset)
        let animatedCharacters = Array(segment.text)
        let suffixCharacters = characters.dropFirst(segment.colOffset + animatedCharacters.count)
        let stablePrefix = String(prefixCharacters)
        let stableSuffix = String(suffixCharacters)
        let animatedCol = cursor.col + (stablePrefix.isEmpty ? 0 : columnWidth(for: stablePrefix))
        let suffixCol = animatedCol + columnWidth(for: segment.text)

        var overlays: [MetalRenderer.TransientTextOverlay] = []
        if !stablePrefix.isEmpty {
            overlays.append(
                MetalRenderer.TransientTextOverlay(
                    text: stablePrefix,
                    row: cursor.row,
                    col: cursor.col,
                    columnWidth: columnWidth(for: stablePrefix),
                    cursorRow: nil,
                    cursorCol: nil,
                    masksGridGlyphs: true,
                    verticalOffset: 0,
                    alpha: markedTextAlpha,
                    underline: true
                )
            )
        }

        let animatedPreview = CommittedTextPreview(
            text: segment.text,
            row: cursor.row,
            col: animatedCol,
            columnWidth: columnWidth(for: segment.text),
            cursorRow: cursor.row,
            cursorCol: cursorCol,
            startedAt: segment.startedAt,
            duration: 0.20,
            kind: .fadeIn
        )
        if var animatedOverlay = overlay(for: animatedPreview, at: now) {
            animatedOverlay.alpha = min(animatedOverlay.alpha, markedTextAlpha)
            animatedOverlay.underline = true
            overlays.append(animatedOverlay)
        }

        if !stableSuffix.isEmpty {
            overlays.append(
                MetalRenderer.TransientTextOverlay(
                    text: stableSuffix,
                    row: cursor.row,
                    col: suffixCol,
                    columnWidth: columnWidth(for: stableSuffix),
                    cursorRow: nil,
                    cursorCol: nil,
                    masksGridGlyphs: true,
                    verticalOffset: 0,
                    alpha: markedTextAlpha,
                    underline: true
                )
            )
        }
        return overlays
    }

    func activeTransientTextOverlaysForRendering() -> [MetalRenderer.TransientTextOverlay] {
        activeCommittedTextPreviewOverlays() + activeMarkedTextTransientOverlays()
    }

    private func columnWidth(for text: String) -> Int {
        max(1, text.unicodeScalars.reduce(0) { partial, scalar in
            max(partial + max(CharacterWidth.width(of: scalar.value), 0), 1)
        })
    }

    private func animatedMarkedTextSegment(
        previous previousText: String?,
        current currentText: String
    ) -> (text: String, colOffset: Int)? {
        let currentCharacters = Array(currentText)
        guard !currentCharacters.isEmpty else { return nil }
        guard let previousText, !previousText.isEmpty else {
            let lastIndex = max(currentCharacters.count - 1, 0)
            return (String(currentCharacters[lastIndex]), lastIndex)
        }

        let previousCharacters = Array(previousText)
        var prefixCount = 0
        let prefixLimit = min(previousCharacters.count, currentCharacters.count)
        while prefixCount < prefixLimit && previousCharacters[prefixCount] == currentCharacters[prefixCount] {
            prefixCount += 1
        }

        if prefixCount == currentCharacters.count {
            return nil
        }
        let lastIndex = currentCharacters.count - 1
        let segmentStart = max(prefixCount, lastIndex)
        return (String(currentCharacters[lastIndex]), segmentStart)
    }

    /// Create fade-out animations for characters removed or replaced during IME
    /// composition, so that the visual behavior matches non-IME deletion.
    private func showMarkedTextDeletionPreviews(previous previousText: String?, current currentText: String) {
        guard let previousText, !previousText.isEmpty,
              let controller = terminalController else { return }
        let previousCharacters = Array(previousText)
        let currentCharacters = Array(currentText)

        // Find the common prefix that is unchanged.
        var prefixCount = 0
        let prefixLimit = min(previousCharacters.count, currentCharacters.count)
        while prefixCount < prefixLimit && previousCharacters[prefixCount] == currentCharacters[prefixCount] {
            prefixCount += 1
        }

        // Nothing was removed or replaced.
        guard prefixCount < previousCharacters.count else { return }

        let cursor = controller.withModel { $0.cursor }

        // Compute the column offset of the first changed character.
        var colOffset = 0
        for i in 0..<prefixCount {
            colOffset += columnWidth(for: String(previousCharacters[i]))
        }

        // Fade out every previous character beyond the common prefix.
        // No shouldAnimateCommittedTextPreview check: these characters
        // were already visible as marked text, so we know they're printable.
        for i in prefixCount..<previousCharacters.count {
            let charText = String(previousCharacters[i])
            let charWidth = columnWidth(for: charText)
            showCommittedTextPreview(
                text: charText,
                row: cursor.row,
                col: cursor.col + colOffset,
                columnWidth: charWidth,
                cursorRow: nil,
                cursorCol: nil,
                kind: .fadeOut,
                duration: 0.34
            )
            colOffset += charWidth
        }
    }

    private func showCommittedTextPreview(
        text: String,
        row: Int,
        col: Int,
        columnWidth: Int,
        cursorRow: Int?,
        cursorCol: Int?,
        kind: CommittedTextPreview.Kind,
        duration: CFTimeInterval
    ) {
        committedTextPreviews.append(CommittedTextPreview(
            text: text,
            row: row,
            col: col,
            columnWidth: columnWidth,
            cursorRow: cursorRow,
            cursorCol: cursorCol,
            startedAt: CACurrentMediaTime(),
            duration: duration,
            kind: kind
        ))
        if kind == .fadeIn && !outputConfirmedInputAnimationsEnabled {
            recordRecentCommittedInsertion(text: text, row: row, col: col, columnWidth: columnWidth)
        } else {
            discardRecentCommittedInsertion(text: text, row: row, col: col, columnWidth: columnWidth)
        }
        if committedTextPreviews.count > PreviewPolicy.maxCommittedTextPreviewCount {
            committedTextPreviews.removeFirst(committedTextPreviews.count - PreviewPolicy.maxCommittedTextPreviewCount)
        }
        ensureTransientOverlayAnimationTimer()
        requestDisplayUpdate()
    }

    private func hasActiveMarkedTextAnimations(at now: CFTimeInterval = CACurrentMediaTime()) -> Bool {
        guard hasMarkedText(), let startedAt = markedTextPreviewStartedAt else {
            return false
        }
        return now - startedAt < 0.20 || markedTextAnimatedSegment != nil
    }

    private func ensureTransientOverlayAnimationTimer() {
        committedTextPreviewTimer?.invalidate()
        let timer = Timer.scheduledTimer(withTimeInterval: committedTextPreviewFrameInterval(), repeats: true) { [weak self] _ in
            guard let self else { return }
            if self.activeCommittedTextPreviewOverlays().isEmpty && !self.hasActiveMarkedTextAnimations() {
                self.committedTextPreviewTimer?.invalidate()
                self.committedTextPreviewTimer = nil
                return
            }
            self.requestDisplayUpdate()
        }
        RunLoop.main.add(timer, forMode: .common)
        committedTextPreviewTimer = timer
    }

    private func recordRecentCommittedInsertion(text: String, row: Int, col: Int, columnWidth: Int) {
        recentCommittedInsertions.append(contentsOf: recentCommittedInsertionSegments(text: text, row: row, col: col))
        if recentCommittedInsertions.count > PreviewPolicy.maxCommittedTextPreviewCount {
            recentCommittedInsertions.removeFirst(recentCommittedInsertions.count - PreviewPolicy.maxCommittedTextPreviewCount)
        }
    }

    private func discardRecentCommittedInsertion(text: String, row: Int, col: Int, columnWidth: Int) {
        let segments = recentCommittedInsertionSegments(text: text, row: row, col: col)
        for segment in segments.reversed() {
            if let index = recentCommittedInsertions.lastIndex(where: {
                $0.text == segment.text &&
                $0.row == segment.row &&
                $0.col == segment.col &&
                $0.columnWidth == segment.columnWidth
            }) {
                recentCommittedInsertions.remove(at: index)
            }
        }
    }

    private func recentCommittedInsertionSegments(text: String, row: Int, col: Int) -> [RecentCommittedInsertion] {
        var segments: [RecentCommittedInsertion] = []
        segments.reserveCapacity(text.count)
        var currentCol = col
        for character in text {
            let segmentText = String(character)
            let segmentWidth = columnWidth(for: segmentText)
            segments.append(
                RecentCommittedInsertion(
                    text: segmentText,
                    row: row,
                    col: currentCol,
                    columnWidth: segmentWidth
                )
            )
            currentCol += segmentWidth
        }
        return segments
    }

    private func showCommittedTextPreview(_ text: String) {
        guard shouldAnimateCommittedTextPreview(for: text),
              let controller = terminalController else { return }
        let cursor = controller.withModel { $0.cursor }
        showCommittedTextPreview(
            text: text,
            row: cursor.row,
            col: cursor.col,
            columnWidth: columnWidth(for: text),
            cursorRow: cursor.row,
            cursorCol: cursor.col + columnWidth(for: text),
            kind: .fadeIn,
            duration: 0.20
        )
    }

    private func enqueueCommittedInsertIntentIfNeeded(for text: String) {
        guard outputConfirmedInputAnimationsEnabled,
              shouldAnimateCommittedTextPreview(for: text),
              let controller = terminalController else {
            return
        }
        let cursor = controller.withModel { $0.cursor }
        let width = columnWidth(for: text)
        recordRecentCommittedInsertion(text: text, row: cursor.row, col: cursor.col, columnWidth: width)
        enqueueCommittedTextIntent(
            kind: .insert,
            text: text,
            row: cursor.row,
            col: cursor.col,
            columnWidth: width,
            cursorRow: cursor.row,
            cursorCol: cursor.col + width
        )
    }

    private func fallbackDirectTextInput(for event: NSEvent) -> String? {
        guard !event.modifierFlags.contains(.command),
              !event.modifierFlags.contains(.control),
              !hasMarkedText(),
              ensureKeyboardHandler()?.debugWillTreatAsRegularTextInput(event: event) == true,
              let characters = event.characters,
              shouldAnimateCommittedTextPreview(for: characters) else {
            return nil
        }
        return characters
    }

    private func enqueueFallbackDeletionIntentIfNeeded(for event: NSEvent) {
        guard outputConfirmedInputAnimationsEnabled,
              !hasMarkedText(),
              let selector = ensureKeyboardHandler()?.debugSpecialKeySelector(for: event) else {
            return
        }
        switch selector {
        case #selector(NSResponder.deleteBackward(_:)):
            if let preview = deletionPreview(backward: true),
               shouldAnimateCommittedTextPreview(for: preview.text) {
                enqueueCommittedTextIntent(
                    kind: .deleteBackward,
                    text: preview.text,
                    row: preview.row,
                    col: preview.col,
                    columnWidth: preview.width,
                    cursorRow: preview.row,
                    cursorCol: preview.col
                )
            }
        case #selector(NSResponder.deleteForward(_:)):
            if let preview = deletionPreview(backward: false),
               shouldAnimateCommittedTextPreview(for: preview.text) {
                enqueueCommittedTextIntent(
                    kind: .deleteForward,
                    text: preview.text,
                    row: preview.row,
                    col: preview.col,
                    columnWidth: preview.width,
                    cursorRow: preview.row,
                    cursorCol: preview.col
                )
            }
        default:
            break
        }
    }

    private func currentViewportSnapshot() -> TerminalViewportTextSnapshot? {
        guard let controller = terminalController else { return nil }
        return controller.withViewport { model, scrollback, scrollOffset in
            let rows = model.rows
            let cols = model.cols
            let scrollbackRowCount = scrollback.rowCount
            let firstAbsolute = scrollOffset > 0 ? max(0, scrollbackRowCount - scrollOffset) : scrollbackRowCount
            let snapshotRows: [[TerminalViewportTextSnapshot.Cell]] = (0..<rows).map { row in
                let absoluteRow = firstAbsolute + row
                let isScrollbackRow = absoluteRow < scrollbackRowCount
                let scrollbackRow = isScrollbackRow ? (scrollback.getRow(at: absoluteRow) ?? []) : nil
                let gridRow = isScrollbackRow ? -1 : absoluteRow - scrollbackRowCount
                return (0..<cols).map { col in
                    let cell: Cell
                    if let scrollbackRow {
                        cell = col < scrollbackRow.count ? scrollbackRow[col] : .empty
                    } else {
                        cell = model.grid.cell(at: gridRow, col: col)
                    }
                    return TerminalViewportTextSnapshot.Cell(
                        codepoint: cell.codepoint,
                        width: max(Int(cell.width), 1),
                        isWideContinuation: cell.isWideContinuation
                    )
                }
            }
            return TerminalViewportTextSnapshot(
                rows: rows,
                cols: cols,
                scrollOffset: scrollOffset,
                cursorRow: model.cursor.row,
                cursorCol: model.cursor.col,
                cells: snapshotRows
            )
        }
    }

    private func enqueueCommittedTextIntent(
        kind: CommittedTextAnimationIntent.Kind,
        text: String,
        row: Int,
        col: Int,
        columnWidth: Int,
        cursorRow: Int?,
        cursorCol: Int?
    ) {
        guard let snapshot = currentViewportSnapshot() else { return }
        let now = CACurrentMediaTime()
        pendingCommittedTextIntents.append(
            CommittedTextAnimationIntent(
                kind: kind,
                text: text,
                row: row,
                col: col,
                columnWidth: columnWidth,
                cursorRow: cursorRow,
                cursorCol: cursorCol,
                capturedAt: now,
                expiresAt: now + PreviewPolicy.pendingIntentTimeout,
                baselineSnapshot: snapshot
            )
        )
        if pendingCommittedTextIntents.count > PreviewPolicy.maxCommittedTextPreviewCount {
            pendingCommittedTextIntents.removeFirst(
                pendingCommittedTextIntents.count - PreviewPolicy.maxCommittedTextPreviewCount
            )
        }
        ensurePendingIntentResolutionTimer()
    }

    private func resolvePendingCommittedTextIntentsIfNeeded() {
        guard outputConfirmedInputAnimationsEnabled,
              !pendingCommittedTextIntents.isEmpty,
              let currentSnapshot = currentViewportSnapshot() else {
            return
        }
        let now = CACurrentMediaTime()
        var remaining: [CommittedTextAnimationIntent] = []
        remaining.reserveCapacity(pendingCommittedTextIntents.count)
        for intent in pendingCommittedTextIntents {
            let evaluation = CommittedTextAnimationMatcher.evaluate(intent, currentSnapshot: currentSnapshot, now: now)
            switch evaluation {
            case .pending:
                remaining.append(intent)
            case .discard:
                continue
            case .matched(let match):
                showCommittedTextPreview(
                    text: match.text,
                    row: match.row,
                    col: match.col,
                    columnWidth: match.columnWidth,
                    cursorRow: match.cursorRow,
                    cursorCol: match.cursorCol,
                    kind: match.kind == .fadeIn ? .fadeIn : .fadeOut,
                    duration: match.kind == .fadeIn ? 0.20 : 0.34
                )
            }
        }
        pendingCommittedTextIntents = remaining
        if pendingCommittedTextIntents.isEmpty {
            pendingIntentResolutionTimer?.invalidate()
            pendingIntentResolutionTimer = nil
        } else {
            ensurePendingIntentResolutionTimer()
        }
    }

    private func deletionPreview(backward: Bool) -> (text: String, row: Int, col: Int, width: Int)? {
        guard let controller = terminalController else { return nil }
        if let modelPreview = controller.withModel({ model -> (text: String, row: Int, col: Int, width: Int)? in
            let row = model.cursor.row
            let baseCol = backward ? model.cursor.col - 1 : model.cursor.col
            guard row >= 0, row < model.rows, baseCol >= 0, baseCol < model.cols else { return nil }

            var targetCol = baseCol
            let cellAtBase = model.grid.cell(at: row, col: targetCol)
            if cellAtBase.isWideContinuation || cellAtBase.isWideWrapSpacer {
                targetCol = max(0, targetCol - 1)
            }

            let cell = model.grid.cell(at: row, col: targetCol)
            guard !cell.isWideContinuation,
                  !cell.isWideWrapSpacer,
                  cell.codepoint >= 0x20,
                  let scalar = UnicodeScalar(cell.codepoint) else {
                return nil
            }

            return (String(scalar), row, targetCol, max(Int(cell.width), 1))
        }) {
            return modelPreview
        }
        guard backward else { return nil }
        guard let recent = recentCommittedInsertions.last else { return nil }
        return (recent.text, recent.row, recent.col, recent.columnWidth)
    }

    private func showDeletionPreview(backward: Bool) {
        guard let preview = deletionPreview(backward: backward),
              shouldAnimateCommittedTextPreview(for: preview.text) else {
            return
        }
        showCommittedTextPreview(
            text: preview.text,
            row: preview.row,
            col: preview.col,
            columnWidth: preview.width,
            cursorRow: preview.row,
            cursorCol: preview.col,
            kind: .fadeOut,
            duration: 0.34
        )
    }

    private func committedTextPreviewFrameInterval() -> TimeInterval {
        window?.firstResponder === self ? (1.0 / 60.0) : (1.0 / 30.0)
    }
}

// MARK: - MTKViewDelegate

extension TerminalView: MTKViewDelegate {
    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        updateTerminalSize()
    }

    func draw(in view: MTKView) {
        guard !renderingSuppressed,
              let renderer = renderer,
              let controller = terminalController else { return }
        let activeScale = currentBackingScaleFactor()
        if layer?.contentsScale != activeScale {
            layer?.contentsScale = activeScale
            applyRenderTargetColorSpace()
        }
        if activeScale != renderer.glyphAtlas.scaleFactor {
            renderer.glyphAtlas.updateScaleFactor(activeScale)
            updateTerminalSize(notificationMode: .immediateAndDeferred)
            updateMarkedTextOverlay()
        }
        _ = syncDrawableSizeToBoundsIfNeeded()
        guard view.drawableSize.width > 0, view.drawableSize.height > 0 else { return }
        RenderFPSMonitor.shared.recordFrame()
        lastDisplaySubmissionTime = CACurrentMediaTime()
        deferredDisplayUpdateWorkItem?.cancel()
        deferredDisplayUpdateWorkItem = nil

        let currentVersion = controller.currentRenderContentVersion
        if controller.isInInterruptCatchUpMode && currentVersion == lastDrawnRenderContentVersion {
            displayUpdateScheduled = false
            return
        }

        let highlight: MetalRenderer.SearchHighlight? = searchMatches.isEmpty ? nil :
            MetalRenderer.SearchHighlight(matches: searchMatches, currentIndex: currentSearchIndex)
        let linkUL: MetalRenderer.LinkUnderline? = hoveredLinkRange.map {
            MetalRenderer.LinkUnderline(row: $0.row, startCol: $0.startCol, endCol: $0.endCol)
        }

        let border = effectiveBorderConfig()
        let transientTextOverlays = activeTransientTextOverlaysForRendering()
        let suppressCursorBlink = !transientTextOverlays.isEmpty || !pendingCommittedTextIntents.isEmpty || hasMarkedText()
        // Capture the exact visible frame under the controller read lock, then
        // release the lock before vertex building and Metal submission.
        guard let snapshot = controller.captureRenderSnapshotIfAvailable() else {
            displayUpdateScheduled = false
            requestDisplayUpdate()
            return
        }
        renderer.render(
            snapshot: snapshot,
            selection: selection(alignedWith: snapshot),
            searchHighlight: highlight,
            linkUnderline: linkUL,
            borderConfig: border,
            headerOverlayConfig: commandIdentityHeaderConfig(),
            transientTextOverlays: transientTextOverlays,
            suppressCursorBlink: suppressCursorBlink,
            in: view
        )
        pendingScrollSyncState = PendingScrollSyncState(
            scrollbackRowCount: snapshot.scrollbackRowCount,
            viewRows: snapshot.rows,
            scrollOffset: snapshot.scrollOffset,
            cellHeight: renderer.glyphAtlas.cellHeight,
            wheelScrollSerial: wheelScrollSerial
        )
        scheduleScrollerSyncIfNeeded()
        if !searchMatches.isEmpty {
            syncSearchMatchMap()
        }
        lastDrawnRenderContentVersion = snapshot.contentVersion
        scheduleIdleBufferRelease()
        displayUpdateScheduled = false
        if !isOutputActive,
           controller.currentRenderContentVersion != snapshot.contentVersion {
            requestDisplayUpdate()
        }
    }
}

// MARK: - NSTextInputClient

extension TerminalView {
    func insertText(_ string: Any, replacementRange: NSRange) {
        guard let controller = terminalController else { return }
        let text: String
        if let attributed = string as? NSAttributedString {
            text = attributed.string
        } else if let plain = string as? String {
            text = plain
        } else {
            text = String(describing: string)
        }
        guard !text.isEmpty else { return }
        let previousMarkedString = markedTextStorage?.string
        let hadVisibleMarkedText = previousMarkedString != nil && !previousMarkedString!.isEmpty
        pendingTextInputHandled = true
        markedTextStorage = nil
        markedTextSelection = NSRange(location: NSNotFound, length: 0)
        clearDeferredMarkedTextOverlay()
        markedTextPreviewStartedAt = nil
        lastMarkedTextForAnimation = nil
        pendingMarkedTextContinuation = nil
        markedTextAnimatedSegment = nil
        destroyMarkedTextLayer()
        let shouldShowCommittedPreview = shouldAnimateCommittedTextPreview(for: text)
        if hadVisibleMarkedText && shouldShowCommittedPreview {
            let cursor = controller.withModel { $0.cursor }
            let width = columnWidth(for: text)
            if text == previousMarkedString {
                // Same text committed: hold at full alpha so it doesn't
                // flash while waiting for the grid to update via PTY.
                showCommittedTextPreview(
                    text: text,
                    row: cursor.row,
                    col: cursor.col,
                    columnWidth: width,
                    cursorRow: cursor.row,
                    cursorCol: cursor.col + width,
                    kind: .hold,
                    duration: 0.40
                )
            } else {
                // Converted (e.g. "かな" → "仮名"): fade out old, fade in new.
                showMarkedTextDeletionPreviews(
                    previous: previousMarkedString,
                    current: ""
                )
                showCommittedTextPreview(
                    text: text,
                    row: cursor.row,
                    col: cursor.col,
                    columnWidth: width,
                    cursorRow: cursor.row,
                    cursorCol: cursor.col + width,
                    kind: .fadeIn,
                    duration: 0.20
                )
            }
            if outputConfirmedInputAnimationsEnabled {
                enqueueCommittedInsertIntentIfNeeded(for: text)
            }
        } else if shouldShowCommittedPreview {
            if outputConfirmedInputAnimationsEnabled {
                enqueueCommittedInsertIntentIfNeeded(for: text)
            } else {
                showCommittedTextPreview(text)
            }
        }
        controller.sendInput(text)
        requestDisplayUpdate()
        queueInputFeedbackIfEnabled()
    }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        let attributed: NSAttributedString
        if let value = string as? NSAttributedString {
            attributed = value
        } else if let plain = string as? String {
            attributed = NSAttributedString(string: plain)
        } else {
            attributed = NSAttributedString(string: String(describing: string))
        }
        let previousText = markedTextStorage?.string
            ?? deferredMarkedTextOverlayStorage?.string
            ?? pendingMarkedTextContinuation
            ?? lastMarkedTextForAnimation
        let nextAnimatedSegment = animatedMarkedTextSegment(previous: previousText, current: attributed.string)
        let shouldRestartPreview = nextAnimatedSegment != nil
        pendingTextInputHandled = true
        clearCommittedInputAnimationState()
        clearDeferredMarkedTextOverlay()
        showMarkedTextDeletionPreviews(previous: previousText, current: attributed.string)
        markedTextStorage = NSMutableAttributedString(attributedString: attributed)
        markedTextSelection = selectedRange
        if shouldRestartPreview {
            markedTextPreviewStartedAt = CACurrentMediaTime()
        }
        markedTextAnimatedSegment = nextAnimatedSegment.map { ($0.text, $0.colOffset, markedTextPreviewStartedAt ?? CACurrentMediaTime()) }
        lastMarkedTextForAnimation = attributed.string
        pendingMarkedTextContinuation = nil
        updateMarkedTextOverlay()
        ensureTransientOverlayAnimationTimer()
        requestDisplayUpdate()
        if attributed.length > 0 {
            queueInputFeedbackIfEnabled()
        }
    }

    func unmarkText() {
        pendingMarkedTextContinuation = markedTextStorage?.string
        if let markedTextStorage, !markedTextStorage.string.isEmpty {
            deferredMarkedTextOverlayStorage = NSMutableAttributedString(attributedString: markedTextStorage)
            deferredMarkedTextOverlaySelection = markedTextSelection
            cancelDeferredMarkedTextOverlayClear()
            let clearWorkItem = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.deferredMarkedTextOverlayStorage = nil
                self.deferredMarkedTextOverlaySelection = NSRange(location: NSNotFound, length: 0)
                self.deferredMarkedTextOverlayClearWorkItem = nil
                self.updateMarkedTextOverlay()
                self.requestDisplayUpdate()
            }
            deferredMarkedTextOverlayClearWorkItem = clearWorkItem
            DispatchQueue.main.async(execute: clearWorkItem)
        }
        markedTextStorage = nil
        markedTextSelection = NSRange(location: NSNotFound, length: 0)
        markedTextPreviewStartedAt = nil
        markedTextAnimatedSegment = nil
        updateMarkedTextOverlay()
        ensureTransientOverlayAnimationTimer()
        requestDisplayUpdate()
    }

    func selectedRange() -> NSRange {
        markedTextSelection.location == NSNotFound ? NSRange(location: 0, length: 0) : markedTextSelection
    }

    func markedRange() -> NSRange {
        guard let markedTextStorage, markedTextStorage.length > 0 else {
            return NSRange(location: NSNotFound, length: 0)
        }
        return NSRange(location: 0, length: markedTextStorage.length)
    }

    func hasMarkedText() -> Bool {
        (markedTextStorage?.length ?? 0) > 0
    }

    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? {
        guard let markedTextStorage, hasMarkedText() else {
            actualRange?.pointee = NSRange(location: NSNotFound, length: 0)
            return nil
        }
        let location = min(max(0, range.location), markedTextStorage.length)
        let length = min(max(0, range.length), markedTextStorage.length - location)
        let actual = NSRange(location: location, length: length)
        actualRange?.pointee = actual
        return markedTextStorage.attributedSubstring(from: actual)
    }

    func validAttributesForMarkedText() -> [NSAttributedString.Key] {
        [.font, .foregroundColor, .underlineStyle]
    }

    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        let rect = currentCursorRect()
        actualRange?.pointee = range
        guard let window else { return .zero }
        return window.convertToScreen(convert(rect, to: nil))
    }

    func characterIndex(for point: NSPoint) -> Int {
        0
    }

    override func doCommand(by selector: Selector) {
        if !hasMarkedText() {
            switch selector {
            case #selector(NSResponder.deleteBackward(_:)):
                if outputConfirmedInputAnimationsEnabled,
                   let preview = deletionPreview(backward: true),
                   shouldAnimateCommittedTextPreview(for: preview.text) {
                    enqueueCommittedTextIntent(
                        kind: .deleteBackward,
                        text: preview.text,
                        row: preview.row,
                        col: preview.col,
                        columnWidth: preview.width,
                        cursorRow: preview.row,
                        cursorCol: preview.col
                    )
                } else {
                    showDeletionPreview(backward: true)
                }
            case #selector(NSResponder.deleteForward(_:)):
                if outputConfirmedInputAnimationsEnabled,
                   let preview = deletionPreview(backward: false),
                   shouldAnimateCommittedTextPreview(for: preview.text) {
                    enqueueCommittedTextIntent(
                        kind: .deleteForward,
                        text: preview.text,
                        row: preview.row,
                        col: preview.col,
                        columnWidth: preview.width,
                        cursorRow: preview.row,
                        cursorCol: preview.col
                    )
                } else {
                    showDeletionPreview(backward: false)
                }
            default:
                break
            }
        }
        pendingTextInputHandled = ensureKeyboardHandler()?.handleCommand(selector: selector) ?? false
    }
}

// MARK: - TerminalScrollView

/// NSScrollView wrapper that provides native macOS scrollbar behavior
/// for the terminal's virtual scrollback.
///
/// The scroll view doesn't actually scroll the MTKView — instead it
/// syncs the native NSScroller position with TerminalController's
/// scrollOffset, giving the user standard macOS scrollbar interaction
/// (drag, hover-expand, click-in-track) over virtual content.
///
/// IMPORTANT: The terminal view's frame is managed explicitly (no
/// autoresizingMask) to prevent deadlocks. Changing the document view's
/// frame height (to reflect scrollback size) must not trigger a resize
/// cascade that tries to re-acquire the TerminalController lock.
final class TerminalScrollView: NSScrollView {
    private struct ScrollSyncSignature: Equatable {
        let scrollbackRowCount: Int
        let viewRows: Int
        let scrollOffset: Int
        let viewportSize: NSSize
        let cellHeight: CGFloat
    }

    private enum Layout {
        static let backButtonInset: CGFloat = 10
        static let backButtonSize = NSSize(width: 30, height: 24)
    }

    /// The terminal view inside this scroll view.
    private(set) var terminalView: TerminalView!
    private let backButton = NSButton(title: "▦", target: nil, action: nil)
    private(set) var searchMatchMapView: SearchMatchMapView?
    var shortcutConfiguration: ShortcutConfiguration = .default {
        didSet {
            terminalView.shortcutConfiguration = shortcutConfiguration
        }
    }

    /// Guard against feedback loops during programmatic scroller updates.
    private var isSyncing = false
    private var lastScrollSyncSignature: ScrollSyncSignature?
    /// Clip view position last seen, to tell a scroll from a mere resize.
    private var lastObservedClipOriginY: CGFloat = 0
    /// Half a point: closer than that, the clip view already shows the position.
    private static let clipPositionTolerance: CGFloat = 0.5

    private var isUserDraggingScroller: Bool {
        (verticalScroller as? TerminalScroller)?.isTrackingMouse ?? false
    }

    override var scrollerStyle: NSScroller.Style {
        get { .overlay }
        set { super.scrollerStyle = .overlay }
    }

    init(frame: NSRect, renderer: MetalRenderer) {
        super.init(frame: frame)

        // Configure scroll view for overlay-style scrollbar
        self.hasVerticalScroller = true
        self.hasHorizontalScroller = false
        self.autohidesScrollers = true
        self.verticalScroller = TerminalScroller()
        self.scrollerStyle = .overlay
        self.verticalScroller?.knobStyle = .light
        self.drawsBackground = false
        self.borderType = .noBorder
        self.scrollerInsets = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0)

        // Create the flipped container (NSScrollView needs a flipped documentView)
        let container = FlippedDocumentView(frame: NSRect(origin: .zero, size: frame.size))
        self.documentView = container

        // Create the terminal MTKView.
        // NO autoresizingMask — we manage its frame explicitly to prevent
        // resize cascades when the document view height changes for scrollbar sync.
        terminalView = TerminalView(frame: NSRect(origin: .zero, size: frame.size),
                                     renderer: renderer)
        terminalView.shortcutConfiguration = shortcutConfiguration
        container.addSubview(terminalView)

        backButton.bezelStyle = .texturedRounded
        backButton.isBordered = true
        backButton.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        backButton.contentTintColor = .white
        backButton.target = self
        backButton.action = #selector(backButtonPressed(_:))
        backButton.isHidden = true
        addSubview(backButton)

        // Observe scroll events from the native scroller (for knob drag)
        self.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(scrollViewDidScroll(_:)),
            name: NSView.boundsDidChangeNotification,
            object: self.contentView
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) not implemented")
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    // MARK: - Layout

    override func resizeSubviews(withOldSize oldSize: NSSize) {
        super.resizeSubviews(withOldSize: oldSize)
        // Update document view width to match, keep height as-is (managed by syncScroller)
        documentView?.frame.size.width = bounds.width
        pinTerminalViewToViewport()
        layoutBackButton()
        lastScrollSyncSignature = nil
        terminalView?.refreshTerminalLayoutForCurrentBounds()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if shortcutConfiguration.matches(.backToIntegrated, event: event) {
            terminalView.onBackToIntegrated?()
            return true
        }
        if terminalView.performKeyEquivalent(with: event) {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    /// Keep the terminal MTKView pinned to the visible area.
    /// The MTKView must always fill exactly the viewport — it renders
    /// the virtual scroll position, not a physical offset.
    private func pinTerminalViewToViewport() {
        let targetFrame = NSRect(origin: contentView.bounds.origin,
                                 size: contentView.bounds.size)
        if terminalView.frame != targetFrame {
            terminalView.frame = targetFrame
        }
    }

    /// Force scroll-view geometry and terminal rows/cols to match immediately.
    func refreshViewportLayoutAndTerminalSize() {
        documentView?.frame.size.width = bounds.width
        pinTerminalViewToViewport()
        lastScrollSyncSignature = nil
        terminalView.refreshTerminalLayoutForCurrentBounds()
        syncScroller()
    }

    func showSearchMatchMap() {
        guard searchMatchMapView == nil else { return }
        let map = SearchMatchMapView(frame: bounds)
        map.autoresizingMask = [.width, .height]
        addSubview(map)
        searchMatchMapView = map
    }

    func hideSearchMatchMap() {
        searchMatchMapView?.removeFromSuperview()
        searchMatchMapView = nil
    }

    func updateSearchMatchMap(state: SearchMatchMapView.State) {
        searchMatchMapView?.frame = bounds
        searchMatchMapView?.update(state: state)
    }

    private func layoutBackButton() {
        backButton.frame = NSRect(
            x: Layout.backButtonInset,
            y: Layout.backButtonInset,
            width: Layout.backButtonSize.width,
            height: Layout.backButtonSize.height
        )
    }

    // MARK: - Scroller Sync

    /// Show the terminal's scroll position on the native scroller.
    ///
    /// The terminal's scroll offset is the only truth. The document view is sized to the whole
    /// history and the clip view is placed where that offset falls in it, so the knob has the
    /// right size and position; nothing is read back from the clip view except while the user
    /// holds the scroller itself.
    ///
    /// CRITICAL: All reads from TerminalController happen first (under lock),
    /// then the lock is released BEFORE any UI mutation. This prevents deadlocks
    /// caused by layout cascades (docView resize → terminalView resize →
    /// updateTerminalSize → controller.resize → lock).
    func syncScroller() {
        guard let controller = terminalView.terminalController,
              let renderer = terminalView.renderer else { return }

        let (sbCount, viewRows, scrollOffset) = controller.withViewport { model, scrollback, offset in
            (scrollback.rowCount, model.rows, offset)
        }
        syncScroller(scrollbackRowCount: sbCount, viewRows: viewRows, scrollOffset: scrollOffset,
                     cellHeight: renderer.glyphAtlas.cellHeight)
    }

    func syncScroller(snapshot: TerminalController.RenderSnapshot, cellHeight: CGFloat) {
        syncScroller(
            scrollbackRowCount: snapshot.scrollbackRowCount,
            viewRows: snapshot.rows,
            scrollOffset: snapshot.scrollOffset,
            cellHeight: cellHeight
        )
    }

    /// Show where the wheel just scrolled to, and bring the overlay scroller into view the
    /// way a native scroll would.
    func showWheelScroll(to position: TerminalController.ScrollPosition, cellHeight: CGFloat) {
        syncScroller(scrollbackRowCount: position.scrollbackRowCount, viewRows: position.viewRows,
                     scrollOffset: position.scrollOffset, cellHeight: cellHeight)
        flashScrollers()
    }

    func syncScroller(scrollbackRowCount sbCount: Int, viewRows: Int, scrollOffset: Int, cellHeight: CGFloat) {
        guard cellHeight > 0 else { return }

        let totalRows = sbCount + viewRows
        let viewportHeight = bounds.height
        let documentHeight = max(viewportHeight, CGFloat(totalRows) * cellHeight)
        let signature = ScrollSyncSignature(
            scrollbackRowCount: sbCount,
            viewRows: viewRows,
            scrollOffset: scrollOffset,
            viewportSize: bounds.size,
            cellHeight: cellHeight
        )
        let targetFrame = NSRect(origin: contentView.bounds.origin, size: contentView.bounds.size)
        if lastScrollSyncSignature == signature, terminalView.frame == targetFrame {
            return
        }

        // All UI mutations under isSyncing to block re-entrant notifications.
        isSyncing = true
        defer { isSyncing = false }

        let docView = self.documentView!
        if abs(docView.frame.height - documentHeight) > 1 {
            docView.frame = NSRect(x: 0, y: 0, width: self.bounds.width, height: documentHeight)
            self.reflectScrolledClipView(self.contentView)
        }

        // While the user holds the scroller, the knob is theirs: the clip view says where they
        // want to be, and moving it under their hand would fight the drag.
        if !isUserDraggingScroller {
            let targetY = Self.clipOriginY(
                scrollOffset: scrollOffset,
                scrollbackRowCount: sbCount,
                documentHeight: documentHeight,
                viewportHeight: viewportHeight
            )
            if abs(self.contentView.bounds.origin.y - targetY) > Self.clipPositionTolerance {
                self.contentView.setBoundsOrigin(NSPoint(x: 0, y: targetY))
                self.reflectScrolledClipView(self.contentView)
            }
        }

        pinTerminalViewToViewport()
        lastObservedClipOriginY = contentView.bounds.origin.y
        lastScrollSyncSignature = signature
    }

    /// Clip view position that shows `scrollOffset`: the bottom of the document for the
    /// newest output, the top for the oldest row.
    static func clipOriginY(
        scrollOffset: Int,
        scrollbackRowCount: Int,
        documentHeight: CGFloat,
        viewportHeight: CGFloat
    ) -> CGFloat {
        let maxY = max(0, documentHeight - viewportHeight)
        guard scrollbackRowCount > 0 else { return maxY }
        let clamped = max(0, min(scrollbackRowCount, scrollOffset))
        return maxY * CGFloat(scrollbackRowCount - clamped) / CGFloat(scrollbackRowCount)
    }

    /// Scroll offset the scroller asks for when the clip view sits at `clipOriginY`.
    static func scrollOffset(
        clipOriginY: CGFloat,
        scrollbackRowCount: Int,
        documentHeight: CGFloat,
        viewportHeight: CGFloat
    ) -> Int? {
        let maxY = documentHeight - viewportHeight
        guard maxY > 0, scrollbackRowCount > 0 else { return nil }
        let fraction = max(0, min(1, clipOriginY / maxY))  // 0 = top, 1 = bottom
        return scrollbackRowCount - Int((fraction * CGFloat(scrollbackRowCount)).rounded())
    }

    /// The user moved the scroller: knob drag or a click in its track. The wheel does not come
    /// through here; it moves the terminal directly.
    @objc private func scrollViewDidScroll(_ notification: Notification) {
        guard !isSyncing else { return }
        guard let controller = terminalView.terminalController else { return }

        // The clip view also reports when only its size changed. That is not a scroll.
        let currentY = contentView.bounds.origin.y
        guard currentY != lastObservedClipOriginY else {
            pinTerminalViewToViewport()
            return
        }
        lastObservedClipOriginY = currentY

        let viewportHeight = bounds.height
        let documentHeight = documentView?.frame.height ?? viewportHeight
        let sbCount = controller.withViewport { _, scrollback, _ in scrollback.rowCount }
        guard let newOffset = Self.scrollOffset(
            clipOriginY: currentY,
            scrollbackRowCount: sbCount,
            documentHeight: documentHeight,
            viewportHeight: viewportHeight
        ) else { return }
        controller.setScrollOffset(newOffset)
        lastScrollSyncSignature = nil

        pinTerminalViewToViewport()
        if terminalView.renderingSuppressed,
           let splitContainer = terminalView.enclosingScrollView?.superview as? SplitTerminalContainerView {
            splitContainer.requestRender()
        }
    }

    /// A wheel event that lands on the scroller or another overlay still scrolls the terminal.
    override func scrollWheel(with event: NSEvent) {
        terminalView.scrollWheel(with: event)
    }

    // MARK: - First Responder

    override var acceptsFirstResponder: Bool { true }
    override func becomeFirstResponder() -> Bool {
        return window?.makeFirstResponder(terminalView) ?? false
    }

    @objc private func backButtonPressed(_ sender: Any?) {
        terminalView.onBackToIntegrated?()
    }
}

/// Scroller that tells when the user has hold of it.
final class TerminalScroller: NSScroller {
    private(set) var isTrackingMouse = false

    override class var isCompatibleWithOverlayScrollers: Bool { self == TerminalScroller.self }

    override func mouseDown(with event: NSEvent) {
        isTrackingMouse = true
        defer { isTrackingMouse = false }
        super.mouseDown(with: event)
    }
}

/// Flipped document view so NSScrollView's origin is at the top.
private final class FlippedDocumentView: NSView {
    override var isFlipped: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        if let terminalView = subviews.first(where: { $0 is TerminalView }),
           terminalView.frame.contains(point) {
            return terminalView
        }
        return super.hitTest(point)
    }

    override func mouseDown(with event: NSEvent) {
        guard let terminalView = subviews.first(where: { $0 is TerminalView }) as? TerminalView else {
            super.mouseDown(with: event)
            return
        }
        terminalView.mouseDown(with: event)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let terminalView = subviews.first(where: { $0 is TerminalView }) as? TerminalView else {
            super.mouseDragged(with: event)
            return
        }
        terminalView.mouseDragged(with: event)
    }

    override func mouseUp(with event: NSEvent) {
        guard let terminalView = subviews.first(where: { $0 is TerminalView }) as? TerminalView else {
            super.mouseUp(with: event)
            return
        }
        terminalView.mouseUp(with: event)
    }
}
