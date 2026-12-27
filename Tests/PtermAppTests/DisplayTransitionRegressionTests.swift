import AppKit
import Metal
import MetalKit
import XCTest
@testable import PtermApp

@MainActor
final class DisplayTransitionRegressionTests: XCTestCase {
    private func makeRendererWithPipelinesOrSkip(scaleFactor: CGFloat = 2.0) throws -> MetalRenderer {
        guard let renderer = MetalRenderer(scaleFactor: scaleFactor) else {
            throw XCTSkip("Metal unavailable")
        }
        let shaderURL = projectRootURL()
            .appendingPathComponent("Sources/PtermApp/Rendering/Shaders/terminal.metal")
        let source = try String(contentsOf: shaderURL, encoding: .utf8)
        let library = try renderer.device.makeLibrary(source: source, options: nil)
        renderer.setupPipelines(library: library)
        return renderer
    }

    private func allSubviews(in root: NSView?) -> [NSView] {
        guard let root else { return [] }
        return [root] + root.subviews.flatMap { allSubviews(in: $0) }
    }

    /// Reads bright pixel count (`max(r, g, b) > threshold`) inside a pixel-coordinate rectangle
    /// of an `.bgra8Unorm_srgb` texture.
    private func brightPixelCount(
        in texture: MTLTexture,
        pixelRect: CGRect,
        threshold: UInt8 = 28
    ) -> Int {
        let minX = max(0, min(texture.width, Int(floor(pixelRect.minX))))
        let maxX = max(minX, min(texture.width, Int(ceil(pixelRect.maxX))))
        let minY = max(0, min(texture.height, Int(floor(pixelRect.minY))))
        let maxY = max(minY, min(texture.height, Int(ceil(pixelRect.maxY))))
        let width = maxX - minX
        let height = maxY - minY
        guard width > 0, height > 0 else { return 0 }

        let bytesPerRow = width * 4
        var bytes = [UInt8](repeating: 0, count: bytesPerRow * height)
        texture.getBytes(
            &bytes,
            bytesPerRow: bytesPerRow,
            from: MTLRegionMake2D(minX, minY, width, height),
            mipmapLevel: 0
        )

        var bright = 0
        var offset = 0
        while offset + 3 < bytes.count {
            let b = bytes[offset]
            let g = bytes[offset + 1]
            let r = bytes[offset + 2]
            if max(r, max(g, b)) > threshold {
                bright += 1
            }
            offset += 4
        }
        return bright
    }

    private func renderTerminalViewToTexture(
        _ view: TerminalView,
        scale: CGFloat
    ) throws -> MTLTexture {
        let renderer = try XCTUnwrap(view.renderer)
        let width = max(1, Int((view.bounds.width * scale).rounded()))
        let height = max(1, Int((view.bounds.height * scale).rounded()))
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: MetalRenderer.renderTargetPixelFormat,
            width: width,
            height: height,
            mipmapped: false
        )
        descriptor.storageMode = .shared
        descriptor.usage = [.renderTarget, .shaderRead]
        let texture = try XCTUnwrap(renderer.device.makeTexture(descriptor: descriptor))
        view.debugRenderFrameToTextureForTesting(texture)
        return texture
    }

    private func exportTextureAsPNGIfRequested(_ texture: MTLTexture, filename: String) throws {
        guard let exportDir = ProcessInfo.processInfo.environment["PTERM_TEST_EXPORT_PNG_DIR"],
              !exportDir.isEmpty else { return }
        let dirURL = URL(fileURLWithPath: exportDir, isDirectory: true)
        try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
        let width = texture.width
        let height = texture.height
        let bytesPerRow = width * 4
        var bgra = [UInt8](repeating: 0, count: bytesPerRow * height)
        texture.getBytes(
            &bgra,
            bytesPerRow: bytesPerRow,
            from: MTLRegionMake2D(0, 0, width, height),
            mipmapLevel: 0
        )
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: width,
            pixelsHigh: height,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: bytesPerRow,
            bitsPerPixel: 32
        ), let dst = rep.bitmapData else { return }
        var i = 0
        while i + 3 < bgra.count {
            dst[i] = bgra[i + 2]
            dst[i + 1] = bgra[i + 1]
            dst[i + 2] = bgra[i]
            dst[i + 3] = 255
            i += 4
        }
        if let pngData = rep.representation(using: .png, properties: [:]) {
            try pngData.write(to: dirURL.appendingPathComponent(filename))
        }
    }

    // MARK: - 1. Focused Terminal Display Scale Transitions + Idle Drawable Recovery + Pixel Verification

    func testFocusedTerminalDisplayMoveSyncsContentsScaleRecoversFromIdleZeroDrawableAndRendersGlyphsAndCursorAcrossScales() throws {
        try withTemporaryPtermConfig { _ in
            let renderer = try makeRendererWithPipelinesOrSkip(scaleFactor: 2.0)
            let manager = TerminalManager(rows: 24, cols: 80, config: .default)
            let delegate = AppDelegate()
            let window = PtermWindow(
                contentRect: NSRect(x: 0, y: 0, width: 760, height: 480),
                styleMask: WindowChrome.requiredStyleMask.union([.closable, .miniaturizable, .resizable]),
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            window.debugBackingScaleFactorOverrideForTesting = 2.0

            defer {
                manager.stopAll(waitForExit: false)
                delegate.debugEndSessionPersistenceForTesting()
                window.delegate = nil
                window.close()
            }

            let controller = TerminalController(
                rows: 24,
                cols: 80,
                termEnv: "xterm-256color",
                textEncoding: .utf8,
                scrollbackInitialCapacity: 65536,
                scrollbackMaxCapacity: 65536,
                fontName: renderer.glyphAtlas.fontName,
                fontSize: Double(renderer.glyphAtlas.fontSize),
                initialDirectory: NSTemporaryDirectory(),
                isTransient: true,
                workspaceName: "DisplayMove"
            )
            delegate.installProductionWindowForTesting(window: window, renderer: renderer, manager: manager)
            delegate.switchToSplit([controller])

            let hosted = delegate.debugHostedContentViewForTesting
            let terminalView = try XCTUnwrap(allSubviews(in: hosted).compactMap { $0 as? TerminalView }.first)
            terminalView.framebufferOnly = false
            window.orderFrontRegardless()

            // Feed ASCII, Japanese wide characters, prompt, and steady visible block cursor.
            controller.debugProcessPTYOutputForTesting(
                Data("\u{1B}[H\u{1B}[2J\u{1B}[2 qABC日本語XYZ\r\nuser@mac % ".utf8)
            )
            drainMainQueue(testCase: self)

            // Initial draw on Display 1 (2.0x)
            terminalView.draw(in: terminalView)
            XCTAssertEqual(terminalView.layer?.contentsScale ?? 0, 2.0, accuracy: 0.001)

            // Simulate 1.0s idle buffer release (e.g. steady cursor / unfocused window before drag)
            terminalView.debugReleaseIdleBuffersNow()
            XCTAssertEqual(terminalView.drawableSize, .zero)

            // Core Animation triggers draw(in:) directly when migrating layer across screens BEFORE setNeedsDisplay!
            window.debugBackingScaleFactorOverrideForTesting = 1.0
            terminalView.draw(in: terminalView)
            XCTAssertGreaterThan(terminalView.drawableSize.width, 0, "draw(in:) must recover non-zero drawableSize immediately")
            XCTAssertEqual(terminalView.drawableSize.width, (terminalView.bounds.width * 1.0).rounded(), accuracy: 0.5)
            XCTAssertEqual(terminalView.layer?.contentsScale ?? 0, 1.0, accuracy: 0.001)
            XCTAssertEqual(renderer.glyphAtlas.scaleFactor, 1.0, accuracy: 0.001)

            for targetScale: CGFloat in [1.0, 1.5, 2.0, 1.0, 2.0] {
                window.debugBackingScaleFactorOverrideForTesting = targetScale
                delegate.windowDidChangeBackingProperties(Notification(name: NSWindow.didChangeBackingPropertiesNotification, object: window))
                delegate.windowDidChangeScreen(Notification(name: NSWindow.didChangeScreenNotification, object: window))

                XCTAssertEqual(renderer.glyphAtlas.scaleFactor, targetScale, accuracy: 0.001)
                XCTAssertEqual(terminalView.layer?.contentsScale ?? 0, targetScale, accuracy: 0.001)
                XCTAssertEqual(terminalView.drawableSize.width, (terminalView.bounds.width * targetScale).rounded(), accuracy: 0.5)
                XCTAssertEqual(terminalView.drawableSize.height, (terminalView.bounds.height * targetScale).rounded(), accuracy: 0.5)

                terminalView.draw(in: terminalView)
                let texture = try renderTerminalViewToTexture(terminalView, scale: targetScale)
                try exportTextureAsPNGIfRequested(texture, filename: "focused_scale_\(targetScale)x.png")

                let cellW = renderer.glyphAtlas.cellWidth * targetScale
                let cellH = renderer.glyphAtlas.cellHeight * targetScale
                let pad = renderer.gridPadding * targetScale

                // Row 0: "ABC" (cols 0..2), "日" (cols 3..4), "本" (cols 5..6), "語" (cols 7..8), "XYZ" (cols 9..11)
                let asciiCell = CGRect(x: pad + 0 * cellW, y: pad, width: cellW * 3, height: cellH)
                let kanjiCell = CGRect(x: pad + 3 * cellW, y: pad, width: cellW * 6, height: cellH)
                let emptyRightOfRow0 = CGRect(x: pad + 14 * cellW, y: pad, width: cellW * 4, height: cellH)
                XCTAssertGreaterThan(
                    brightPixelCount(in: texture, pixelRect: asciiCell),
                    0,
                    "ASCII glyphs must render visibly at scale \(targetScale)"
                )
                XCTAssertGreaterThan(
                    brightPixelCount(in: texture, pixelRect: kanjiCell),
                    0,
                    "Japanese wide glyphs must render visibly at scale \(targetScale)"
                )
                XCTAssertEqual(
                    brightPixelCount(in: texture, pixelRect: emptyRightOfRow0),
                    0,
                    "Empty cells right of row 0 text must stay blank at scale \(targetScale)"
                )

                // Row 1: "user@mac % " -> cursor at (row: 1, col: 11)
                let cursorState = controller.withModel { $0.cursor }
                XCTAssertEqual(cursorState.row, 1)
                XCTAssertEqual(cursorState.col, 11)

                let cursorPixelRect = CGRect(
                    x: pad + CGFloat(cursorState.col) * cellW + 1,
                    y: pad + CGFloat(cursorState.row) * cellH + 1,
                    width: max(1, cellW - 2),
                    height: max(1, cellH - 2)
                )
                let afterCursorPixelRect = CGRect(
                    x: pad + CGFloat(cursorState.col + 2) * cellW,
                    y: pad + CGFloat(cursorState.row) * cellH,
                    width: cellW * 3,
                    height: cellH
                )
                XCTAssertGreaterThan(
                    brightPixelCount(in: texture, pixelRect: cursorPixelRect, threshold: 10),
                    0,
                    "Block cursor must render at exact cursor cell (1, 11) at scale \(targetScale)"
                )
                XCTAssertEqual(
                    brightPixelCount(in: texture, pixelRect: afterCursorPixelRect, threshold: 10),
                    0,
                    "Cells past cursor must remain blank at scale \(targetScale)"
                )

                // Verify IME screen rect maps back to exact cursor cell in view coordinates
                let screenCursorRect = terminalView.firstRect(forCharacterRange: NSRange(location: 0, length: 0), actualRange: nil)
                let windowCursorRect = window.convertFromScreen(screenCursorRect)
                let viewCursorRect = terminalView.convert(windowCursorRect, from: nil)
                let expectedViewX = renderer.gridPadding + CGFloat(cursorState.col) * renderer.glyphAtlas.cellWidth
                let expectedViewY = terminalView.bounds.height - renderer.gridPadding - CGFloat(cursorState.row + 1) * renderer.glyphAtlas.cellHeight
                XCTAssertEqual(viewCursorRect.origin.x, expectedViewX, accuracy: 0.5)
                XCTAssertEqual(viewCursorRect.origin.y, expectedViewY, accuracy: 0.5)
            }

            // Now simulate moving to a narrower 1.0x display (causing Japanese wide-char reflow),
            // followed by moving back to a wider 2.0x Retina display (unwrapping back cleanly).
            controller.debugProcessPTYOutputForTesting(
                Data("あいうえおかきくけこさしすせそたちつてと\r\nnext@mac % ".utf8)
            )
            window.debugBackingScaleFactorOverrideForTesting = 1.0
            window.setFrame(NSRect(x: 0, y: 0, width: 320, height: 360), display: true)
            delegate.windowDidChangeBackingProperties(Notification(name: NSWindow.didChangeBackingPropertiesNotification, object: window))
            delegate.windowDidChangeScreen(Notification(name: NSWindow.didChangeScreenNotification, object: window))
            delegate.windowDidResize(Notification(name: NSWindow.didResizeNotification, object: window))
            terminalView.draw(in: terminalView)
            let narrowTex = try renderTerminalViewToTexture(terminalView, scale: 1.0)
            try exportTextureAsPNGIfRequested(narrowTex, filename: "focused_narrow_reflow_1.0x.png")

            window.debugBackingScaleFactorOverrideForTesting = 2.0
            window.setFrame(NSRect(x: 0, y: 0, width: 760, height: 480), display: true)
            delegate.windowDidChangeBackingProperties(Notification(name: NSWindow.didChangeBackingPropertiesNotification, object: window))
            delegate.windowDidChangeScreen(Notification(name: NSWindow.didChangeScreenNotification, object: window))
            delegate.windowDidResize(Notification(name: NSWindow.didResizeNotification, object: window))
            terminalView.draw(in: terminalView)
            let restoredTex = try renderTerminalViewToTexture(terminalView, scale: 2.0)
            try exportTextureAsPNGIfRequested(restoredTex, filename: "focused_restored_reflow_2.0x.png")

            XCTAssertTrue(controller.allText().contains("あいうえおかきくけこさしすせそたちつてと"))
            let finalCursor = controller.withModel { $0.cursor }
            XCTAssertEqual(finalCursor.row, 2)
            XCTAssertEqual(finalCursor.col, 11)
        }
    }

    // MARK: - 2. Split View Display Move + Window Resize Must Not Clobber Split Pane Columns

    func testSplitTerminalDisplayMoveAndWindowResizePreservesSplitPaneColumnsAndRecoversFromIdleDrawable() throws {
        try withTemporaryPtermConfig { _ in
            let renderer = try makeRendererWithPipelinesOrSkip(scaleFactor: 2.0)
            let manager = TerminalManager(rows: 24, cols: 80, config: .default)
            let delegate = AppDelegate()
            let window = PtermWindow(
                contentRect: NSRect(x: 0, y: 0, width: 920, height: 540),
                styleMask: WindowChrome.requiredStyleMask.union([.closable, .miniaturizable, .resizable]),
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            window.debugBackingScaleFactorOverrideForTesting = 2.0

            defer {
                manager.stopAll(waitForExit: false)
                delegate.debugEndSessionPersistenceForTesting()
                window.delegate = nil
                window.close()
            }

            let left = try manager.addTerminal(
                initialDirectory: NSTemporaryDirectory(),
                executablePath: "/bin/sh",
                executableArguments: ["-c", "stty -echo -isig; exec sleep 86400"],
                isTransient: true,
                workspaceName: "SplitWS",
                fontName: renderer.glyphAtlas.fontName,
                fontSize: Double(renderer.glyphAtlas.fontSize)
            )
            let right = try manager.addTerminal(
                initialDirectory: NSTemporaryDirectory(),
                executablePath: "/bin/sh",
                executableArguments: ["-c", "stty -echo -isig; exec sleep 86400"],
                isTransient: true,
                workspaceName: "SplitWS",
                fontName: renderer.glyphAtlas.fontName,
                fontSize: Double(renderer.glyphAtlas.fontSize)
            )
            let background = try manager.addTerminal(
                initialDirectory: NSTemporaryDirectory(),
                executablePath: "/bin/sh",
                executableArguments: ["-c", "stty -echo -isig; exec sleep 86400"],
                isTransient: true,
                workspaceName: "SplitWS",
                fontName: renderer.glyphAtlas.fontName,
                fontSize: Double(renderer.glyphAtlas.fontSize)
            )

            delegate.installProductionWindowForTesting(window: window, renderer: renderer, manager: manager)
            delegate.switchToSplit([left, right])
            window.orderFrontRegardless()
            drainMainQueue(testCase: self)

            let hosted = delegate.debugHostedContentViewForTesting
            let splitRenderView = try XCTUnwrap(allSubviews(in: hosted).compactMap { $0 as? SplitRenderView }.first)

            // Simulate 1.0s idle buffer release in Split View, then move to a smaller 1.0x external display
            splitRenderView.debugReleaseIdleBuffersNow()
            XCTAssertEqual(splitRenderView.drawableSize, .zero)

            window.debugBackingScaleFactorOverrideForTesting = 1.0
            window.setFrame(NSRect(x: 40, y: 40, width: 820, height: 500), display: true)
            delegate.windowDidChangeBackingProperties(Notification(name: NSWindow.didChangeBackingPropertiesNotification, object: window))
            delegate.windowDidChangeScreen(Notification(name: NSWindow.didChangeScreenNotification, object: window))
            delegate.windowDidResize(Notification(name: NSWindow.didResizeNotification, object: window))
            splitRenderView.draw(in: splitRenderView)
            drainMainQueue(testCase: self)

            let leftCols = left.withModel { $0.cols }
            let rightCols = right.withModel { $0.cols }
            let bgCols = background.withModel { $0.cols }

            XCTAssertEqual(leftCols, rightCols)
            XCTAssertLessThan(
                leftCols,
                manager.fullCols - 10,
                "Displayed split panes (\(leftCols) cols) must NEVER be overwritten with full-window width (\(manager.fullCols) cols)"
            )
            XCTAssertEqual(bgCols, manager.fullCols, "Non-displayed background terminal must track full-window cols")
            XCTAssertFalse(splitRenderView.autoResizeDrawable)
            XCTAssertEqual(splitRenderView.layer?.contentsScale ?? 0, 1.0, accuracy: 0.001)
            XCTAssertEqual(splitRenderView.drawableSize.width, (splitRenderView.bounds.width * 1.0).rounded(), accuracy: 0.5)
        }
    }

    // MARK: - 3. Overview Zoomed Font Display Move Must Not Resize Terminals With Clamped 14pt UI Font

    func testOverviewZoomedFontDisplayMovePreservesTrueTerminalFontGridDimensions() throws {
        try withTemporaryPtermConfig { _ in
            let renderer = try makeRendererWithPipelinesOrSkip(scaleFactor: 2.0)
            renderer.updateFont(name: renderer.glyphAtlas.fontName, size: 18.0)
            let trueCellWidth = renderer.glyphAtlas.cellWidth
            let trueCellHeight = renderer.glyphAtlas.cellHeight

            let manager = TerminalManager(rows: 20, cols: 60, config: .default)
            let delegate = AppDelegate()
            let window = PtermWindow(
                contentRect: NSRect(x: 0, y: 0, width: 900, height: 600),
                styleMask: WindowChrome.requiredStyleMask.union([.closable, .miniaturizable, .resizable]),
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            window.debugBackingScaleFactorOverrideForTesting = 2.0

            defer {
                manager.stopAll(waitForExit: false)
                delegate.debugEndSessionPersistenceForTesting()
                window.delegate = nil
                window.close()
            }

            let t1 = try manager.addTerminal(
                initialDirectory: NSTemporaryDirectory(),
                executablePath: "/bin/sh",
                executableArguments: ["-c", "stty -echo -isig; exec sleep 86400"],
                isTransient: true,
                workspaceName: "ZoomWS",
                fontName: renderer.glyphAtlas.fontName,
                fontSize: 18.0
            )

            delegate.installProductionWindowForTesting(window: window, renderer: renderer, manager: manager)
            window.orderFrontRegardless()
            let hosted = delegate.debugHostedContentViewForTesting
            let overview = try XCTUnwrap(allSubviews(in: hosted).compactMap { $0 as? IntegratedView }.first)

            // Trigger Overview layout & draw (which clamps UI chrome glyph scale to 14pt)
            overview.draw(in: overview)

            // Move window in Overview to a 1.0x external display with different frame size
            window.debugBackingScaleFactorOverrideForTesting = 1.0
            window.setFrame(NSRect(x: 20, y: 20, width: 780, height: 520), display: true)
            delegate.windowDidChangeBackingProperties(Notification(name: NSWindow.didChangeBackingPropertiesNotification, object: window))
            delegate.windowDidChangeScreen(Notification(name: NSWindow.didChangeScreenNotification, object: window))
            delegate.windowDidResize(Notification(name: NSWindow.didResizeNotification, object: window))

            XCTAssertEqual(overview.layer?.contentsScale ?? 0, 1.0, accuracy: 0.001)
            XCTAssertTrue(overview.needsDisplay)

            let presentationBounds = try XCTUnwrap(overview.superview?.bounds)
            let expectedPad = trueCellWidth * 2
            let expectedCols = max(1, Int((presentationBounds.width - expectedPad) / trueCellWidth))
            let expectedRows = max(1, Int((presentationBounds.height - expectedPad) / trueCellHeight))
            let actualSize = t1.withModel { ($0.rows, $0.cols) }
            XCTAssertEqual(actualSize.1, expectedCols, "Overview window move/resize must size terminals with 18pt metrics, not 14pt UI clamp")
            XCTAssertEqual(actualSize.0, expectedRows)
        }
    }

    // MARK: - 4. Japanese Wide Character Reflow Integrity Across Grid + Scrollback

    func testWideCharacterReflowPreservesJapaneseTextWithoutPhantomSpacesOrSplitCellsAcrossRepeatedResizes() {
        let controller = TerminalController(
            rows: 6,
            cols: 19,
            termEnv: "xterm-256color",
            textEncoding: .utf8,
            scrollbackInitialCapacity: 65536,
            scrollbackMaxCapacity: 65536,
            fontName: "SFMono-Regular",
            fontSize: 11.0,
            initialDirectory: NSTemporaryDirectory(),
            isTransient: true
        )

        let line1 = "あいうえおかきくけこさしすせそたちつてと"
        let line2 = "A漢字テストB日本語表示C文字崩れ防止確認D"
        let line3 = "user@mac ~/日本語ディレクトリ % "
        controller.debugProcessPTYOutputForTesting(
            Data((line1 + "\r\n" + line2 + "\r\n" + line3).utf8)
        )

        for targetCols in [20, 13, 14, 9, 10, 25, 17, 19, 36] {
            controller.resize(rows: 8, cols: targetCols)

            // Verify every row in scrollback and grid has valid wide-cell pairing
            controller.withViewport { model, scrollback, _ in
                for sbRow in 0..<scrollback.rowCount {
                    let cells = scrollback.getRow(at: sbRow) ?? []
                    assertValidWideCellPairing(cells, cols: targetCols, context: "scrollback[\(sbRow)]@cols=\(targetCols)")
                }
                for gridRow in 0..<model.rows {
                    let cells = (0..<model.cols).map { model.grid.cell(at: gridRow, col: $0) }
                    assertValidWideCellPairing(cells, cols: targetCols, context: "grid[\(gridRow)]@cols=\(targetCols)")
                }
            }

            let extracted = controller.allText()
            XCTAssertFalse(extracted.contains("\0"), "Extracted text must never contain NUL at cols=\(targetCols)")
            XCTAssertTrue(
                extracted.contains(line1),
                "Japanese line1 broken at cols=\(targetCols): got \(extracted.debugDescription)"
            )
            XCTAssertTrue(
                extracted.contains(line2),
                "Mixed Japanese line2 broken at cols=\(targetCols): got \(extracted.debugDescription)"
            )
        }
    }

    private func assertValidWideCellPairing(_ cells: [Cell], cols: Int, context: String, file: StaticString = #filePath, line: UInt = #line) {
        var col = 0
        while col < cells.count {
            let cell = cells[col]
            XCTAssertFalse(
                cell.isWideContinuation,
                "Orphaned wide continuation cell at col \(col) in \(context)",
                file: file,
                line: line
            )
            if cell.width == 2 {
                XCTAssertLessThan(
                    col + 1,
                    min(cols, cells.count),
                    "Unpaired wide lead cell at right edge col \(col) in \(context)",
                    file: file,
                    line: line
                )
                if col + 1 < cells.count {
                    XCTAssertTrue(
                        cells[col + 1].isWideContinuation,
                        "Wide lead cell at col \(col) missing continuation at col \(col + 1) in \(context)",
                        file: file,
                        line: line
                    )
                }
                col += 2
            } else {
                col += 1
            }
        }
    }

    // MARK: - 5. Cursor Tracking & PendingWrap Across Reflow + Alternate Screen Saved Cursor

    func testResizeTracksCursorPositionAndPendingWrapWithoutTeleportingToRowZero() {
        // Case A1: Short lines (<= 12 cols) + prompt ending in trailing space ("user@host % ", 12 chars) on row 6
        let h1 = TerminalModelHarness(rows: 10, cols: 40)
        for i in 0..<6 {
            h1.feed("line \(i)\r\n")
        }
        h1.feed("user@host % ")
        XCTAssertEqual(h1.model.cursor.row, 6)
        XCTAssertEqual(h1.model.cursor.col, 12)

        // Resize to exact 12 cols: cursor must stay on row 6 (NOT teleport to row 0!)
        h1.model.resize(newRows: 10, newCols: 12)
        XCTAssertEqual(h1.model.cursor.row, 6, "Cursor on row 6 must never teleport to row 0 when cursorLogicalCol == newCols")
        XCTAssertEqual(h1.model.cursor.col, 11)
        XCTAssertTrue(h1.model.cursor.pendingWrap)

        // Case A2: Preceding 13-char lines ("output line i") wrap to 2 rows each at 12 cols, pushing prompt to row 9 (NOT row 0!)
        let h1Wrapped = TerminalModelHarness(rows: 10, cols: 40)
        for i in 0..<6 {
            h1Wrapped.feed("output line \(i)\r\n")
        }
        h1Wrapped.feed("user@host % ")
        h1Wrapped.model.resize(newRows: 10, newCols: 12)
        XCTAssertEqual(h1Wrapped.model.cursor.row, 9, "Wrapped preceding lines must push prompt cursor to row 9, never row 0")
        XCTAssertEqual(h1Wrapped.model.cursor.col, 11)
        XCTAssertTrue(h1Wrapped.model.cursor.pendingWrap)

        // Case B: Exact multiple of newCols ("1234567890" = 10 chars, cursorCol = 10 on row 4), resized 20 -> 10 -> type 'X' -> widen 10 -> 20
        let h2 = TerminalModelHarness(rows: 8, cols: 20)
        for i in 0..<4 {
            h2.feed("line\(i)\r\n")
        }
        h2.feed("1234567890")
        XCTAssertEqual(h2.model.cursor.row, 4)
        XCTAssertEqual(h2.model.cursor.col, 10)

        h2.model.resize(newRows: 8, newCols: 10)
        XCTAssertEqual(h2.model.cursor.row, 4, "Cursor must stay on row 4 at right margin, not teleport to row 0")
        XCTAssertEqual(h2.model.cursor.col, 9)
        XCTAssertTrue(h2.model.cursor.pendingWrap, "Cursor after 10th char on 10-col row must preserve pendingWrap")

        // Widen back before typing: pendingWrap at col 9 must expand to col 10 without overwriting '0'!
        h2.model.resize(newRows: 8, newCols: 20)
        XCTAssertEqual(h2.model.cursor.row, 4)
        XCTAssertEqual(h2.model.cursor.col, 10)
        XCTAssertFalse(h2.model.cursor.pendingWrap)
        h2.feed("A")
        XCTAssertEqual(h2.model.grid.cell(at: 4, col: 9).codepoint, UInt32(UInt8(ascii: "0")))
        XCTAssertEqual(h2.model.grid.cell(at: 4, col: 10).codepoint, UInt32(UInt8(ascii: "A")))

        // Case C: Multi-row (3 rows) soft-wrapped line with spaces at end of intermediate row 2
        let h3 = TerminalModelHarness(rows: 8, cols: 10)
        h3.feed("HEADER\r\n")
        // 10 non-spaces + 6 non-spaces + 4 spaces + 5 non-spaces = 25 chars across rows 1, 2, 3
        h3.feed("0123456789ABCDEF    VWXYZ")
        XCTAssertEqual(h3.model.cursor.row, 3)
        XCTAssertEqual(h3.model.cursor.col, 5)

        h3.model.resize(newRows: 8, newCols: 30)
        XCTAssertEqual(h3.model.cursor.row, 1)
        XCTAssertEqual(h3.model.cursor.col, 25, "4 spaces at end of intermediate wrapped row must be preserved")
        let row1String = String((0..<25).compactMap { UnicodeScalar(h3.model.grid.cell(at: 1, col: $0).codepoint).map(Character.init) })
        XCTAssertEqual(row1String, "0123456789ABCDEF    VWXYZ")

        // Case D: Cursor positioned via CUP at col 35 on blank row 5, resized 40 -> 20
        let h4 = TerminalModelHarness(rows: 8, cols: 40)
        h4.feed("TOP\r\n")
        h4.feed("\u{1B}[6;36H") // 1-based row 6, col 36 -> 0-based (5, 35)
        XCTAssertEqual(h4.model.cursor.row, 5)
        XCTAssertEqual(h4.model.cursor.col, 35)
        h4.model.resize(newRows: 8, newCols: 20)
        XCTAssertEqual(h4.model.cursor.row, 5, "CUP cursor on blank row 5 must stay on row 5, not jump to row 0")
        XCTAssertEqual(h4.model.cursor.col, 19)

        // Case E: Alternate screen (?1049h) resize updates saved primary cursor and preserves primary history
        let h5 = TerminalModelHarness(rows: 6, cols: 20)
        h5.feed("0123456789ABCDEFGHIJ\r\n") // 20 chars on row 0
        h5.feed("prompt % ") // row 1, col 9
        XCTAssertEqual(h5.model.cursor.row, 1)
        XCTAssertEqual(h5.model.cursor.col, 9)

        h5.feed("\u{1B}[?1049h\u{1B}[HALT_TUI")
        h5.model.resize(newRows: 6, newCols: 10) // row 0 of primary wraps into 2 rows, so prompt moves to row 2!
        h5.feed("\u{1B}[?1049l")
        XCTAssertEqual(h5.model.cursor.row, 2, "Restoring primary screen after resize in alternate screen must place cursor on reflowed prompt row")
        XCTAssertEqual(h5.model.cursor.col, 9)

        // Case F: Prompt of length (newCols + 1) ending in a trailing space (e.g. 12-char "prompt1234% " narrowed to 11 cols)
        // must wrap the trailing space onto the second row (col 1) so zsh SIGWINCH (\e[1A\r\e[J) never erases the preceding output row!
        let h6 = TerminalModelHarness(rows: 6, cols: 11)
        h6.feed("__DONE__\r\n")
        h6.feed("prompt1234% ") // 12 chars -> row 1 ("prompt1234%") + row 2 (" ", cursor at (2, 1))
        XCTAssertEqual(h6.model.cursor.row, 2)
        XCTAssertEqual(h6.model.cursor.col, 1)
        h6.model.resize(newRows: 6, newCols: 40) // maximize -> 1 row (row 1, col 12)
        XCTAssertEqual(h6.model.cursor.row, 1)
        XCTAssertEqual(h6.model.cursor.col, 12)
        h6.model.resize(newRows: 6, newCols: 11) // restore narrow -> must wrap back to row 2, col 1!
        XCTAssertEqual(h6.model.cursor.row, 2, "Trailing prompt space at col (newCols + 1) must wrap onto row 2 so zsh SIGWINCH does not overwrite row 0")
        XCTAssertEqual(h6.model.cursor.col, 1)
    }

    // MARK: - 6. Real /bin/zsh PTY Preserves Output, Japanese Text, and Cursor Across Display Resize

    func testRealZshPTYPreservesDisplayedOutputAndCursorAcrossResizes() throws {
        try withTemporaryPtermConfig { _ in
            let controller = TerminalController(
                rows: 20,
                cols: 80,
                termEnv: "xterm-256color",
                textEncoding: .utf8,
                shellLaunchOrder: ["/bin/zsh"],
                scrollbackInitialCapacity: 65536,
                scrollbackMaxCapacity: 65536,
                fontName: "SFMono-Regular",
                fontSize: 11.0,
                initialDirectory: PTY.shellHomeDirectory,
                isTransient: true
            )
            try controller.start()
            defer { controller.stop(waitForExit: true) }

            func waitUntil(_ timeout: TimeInterval = 8.0, predicate: () -> Bool) -> Bool {
                let deadline = Date().addingTimeInterval(timeout)
                while Date() < deadline {
                    if predicate() { return true }
                    RunLoop.main.run(until: Date().addingTimeInterval(0.02))
                }
                return predicate()
            }

            XCTAssertTrue(waitUntil { controller.allText().contains("%") }, "Got: \(controller.allText().debugDescription)")
            controller.sendInput("PROMPT='pterm-zsh%% '\n")
            XCTAssertTrue(waitUntil { controller.allText().contains("pterm-zsh%") }, "Got: \(controller.allText().debugDescription)")

            controller.sendInput("printf '%s%s\\n' 'JP_MARK_' 'あいうえおかきくけこさしすせそ'\n")
            XCTAssertTrue(waitUntil { controller.allText().contains("JP_MARK_あいうえおかきくけこさしすせそ") }, "Got: \(controller.allText().debugDescription)")

            // Simulate display move narrowing then widening terminal columns
            controller.resize(rows: 18, cols: 23)
            RunLoop.main.run(until: Date().addingTimeInterval(0.20))
            controller.resize(rows: 20, cols: 80)
            RunLoop.main.run(until: Date().addingTimeInterval(0.20))

            // Type after display move/resize and verify output + cursor stay coherent
            controller.sendInput("printf '%s%s\\n' 'AFTER_' 'MOVE_OK'\n")
            XCTAssertTrue(waitUntil { controller.allText().contains("AFTER_MOVE_OK") }, "Got: \(controller.allText().debugDescription)")

            let text = controller.allText()
            XCTAssertTrue(
                text.contains("JP_MARK_あいうえおかきくけこさしすせそ"),
                "Displayed Japanese output must not be corrupted or erased after resize: \(text.debugDescription)"
            )
            XCTAssertTrue(text.contains("AFTER_MOVE_OK"))
        }
    }
}
