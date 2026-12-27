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

    // MARK: - 7. Inline Primary-Screen TUIs (Codex / Claude Code) Must Not Corrupt Layout or Shift Cursor Below Input Box

    func testEraseAndCUPResetStaleWrapFlagsAndScrollbackBoundaryDoesNotInvadeInlineTUIViewport() throws {
        try withTemporaryPtermConfig { _ in
            let renderer = try makeRendererWithPipelinesOrSkip(scaleFactor: 1.0)
            let controller = TerminalController(
                rows: 22,
                cols: 40,
                termEnv: "xterm-256color",
                textEncoding: .utf8,
                scrollbackInitialCapacity: 65536,
                scrollbackMaxCapacity: 65536,
                fontName: renderer.glyphAtlas.fontName,
                fontSize: Double(renderer.glyphAtlas.fontSize),
                initialDirectory: NSTemporaryDirectory(),
                isTransient: true
            )

            // 1. Stream a 10-row soft-wrapped paragraph that scrolls 9 rows into scrollback
            //    and leaves its last wrapped segment at grid[0] (isWrapped(0) == true),
            //    plus soft-wrapped preview lines across rows 1..18 (setting isWrapped == true on physical rows).
            let longBlob = String(repeating: "あいうえおかきくけこさしすせそたちつてと", count: 9) // 360 cols -> 9 rows at 40 cols
            let previewWrapped = String(repeating: "WRAP_PREVIEW_SEGMENT_0123456789_ABCDEFGH", count: 16)
            controller.debugProcessPTYOutputForTesting(Data((longBlob + "\r\n" + previewWrapped).utf8))

            // 2. Claude Code / Codex clears screen or erases from top/cursor down (\e[H\e[2J or \e[J / \e[2K)
            //    and renders an inline TUI with header at row 0, blank rows 1..13, and a 4-row prompt box at rows 14..17,
            //    parking the hardware cursor on the input line (row 15, col 2) with 4 blank rows (18..21) below.
            let border40 = String(repeating: "─", count: 40)
            var claudeFrame = "\u{1B}[?2026h\u{1B}[H\u{1B}[2J"
            claudeFrame += "[*] 5 left · Share Claude Code · /passes"
            claudeFrame += "\u{1B}[15;1H" + border40
            claudeFrame += "\u{1B}[16;1H  "
            claudeFrame += "\u{1B}[17;1H" + border40
            claudeFrame += "\u{1B}[18;1H  >> bypass permissions on · <- 1 agent"
            claudeFrame += "\u{1B}[16;3H\u{1B}[?2026l"
            controller.debugProcessPTYOutputForTesting(Data(claudeFrame.utf8))

            // Every row on the cleared & redrawn TUI screen must have isWrapped == false.
            controller.withModel { model in
                for r in 0..<model.rows {
                    XCTAssertFalse(
                        model.grid.isWrapped(r),
                        "Erased/redrawn TUI row \(r) must not retain stale isWrapped == true"
                    )
                }
                XCTAssertEqual(model.cursor.row, 15)
                XCTAssertEqual(model.cursor.col, 2)
            }

            // 3. Resize slightly wider (40 -> 44 cols, e.g. display move / split layout sync).
            //    Old scrollback must NEVER invade row 0, blank rows 1..13 must NOT collapse,
            //    and the cursor must remain on row 15 inside the input box (between the two borders at rows 14 and 16).
            controller.resize(rows: 22, cols: 44)

            let rowText: (Int) -> String = { row in
                controller.withModel { model in
                    var s = ""
                    for c in 0..<model.cols {
                        let cell = model.grid.cell(at: row, col: c)
                        if cell.isWideContinuation || cell.isWideWrapSpacer { continue }
                        s.append(cell.renderedString())
                    }
                    return s.trimmingCharacters(in: .whitespaces)
                }
            }

            XCTAssertEqual(rowText(0), "[*] 5 left · Share Claude Code · /passes", "Old scrollback must never invade row 0 after ED 2 clear")
            XCTAssertEqual(rowText(14), border40)
            XCTAssertEqual(rowText(15), "")
            XCTAssertEqual(rowText(16), border40)
            XCTAssertEqual(rowText(17), ">> bypass permissions on · <- 1 agent")
            let cursorAfterWiden = controller.withModel { $0.cursor }
            XCTAssertEqual(cursorAfterWiden.row, 15, "Input cursor must stay inside the prompt box at row 15, never shift below the status bar")
            XCTAssertEqual(cursorAfterWiden.col, 2)

            // 4. Also verify genuine scrollback-to-grid soft-wrap boundary with blank rows below prompt:
            //    Even when grid[0] IS genuinely a soft-wrapped continuation of a 10-row scrollback paragraph,
            //    widening columns (44 -> 46) must NOT dump 6 old scrollback rows onto the live viewport
            //    by consuming blank rows below the inline TUI box.
            let controller2 = TerminalController(
                rows: 22,
                cols: 40,
                termEnv: "xterm-256color",
                textEncoding: .utf8,
                scrollbackInitialCapacity: 65536,
                scrollbackMaxCapacity: 65536,
                fontName: renderer.glyphAtlas.fontName,
                fontSize: Double(renderer.glyphAtlas.fontSize),
                initialDirectory: NSTemporaryDirectory(),
                isTransient: true
            )
            // Push 10-row soft-wrapped paragraph so 9 rows are in scrollback and last 20 chars sit at grid[0] (isWrapped(0) == true),
            // followed by inline TUI box at rows 12..15 and 6 blank rows (16..21) below it!
            let tenRowLine = String(repeating: "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcd", count: 9) + "TAIL_ON_GRID_ROW_ZERO"
            var stream = tenRowLine + "\r\n"
            for i in 1..<21 {
                stream += "history \(i)\r\n"
            }
            controller2.debugProcessPTYOutputForTesting(Data(stream.utf8))
            // Scroll enough so tenRowLine's tail is at grid[0]
            let controller3 = TerminalController(
                rows: 22,
                cols: 40,
                termEnv: "xterm-256color",
                textEncoding: .utf8,
                scrollbackInitialCapacity: 65536,
                scrollbackMaxCapacity: 65536,
                fontName: renderer.glyphAtlas.fontName,
                fontSize: Double(renderer.glyphAtlas.fontSize),
                initialDirectory: NSTemporaryDirectory(),
                isTransient: true
            )
            // 9 full wrapped rows (360 chars) + 20 chars on row 10, then scroll 9 rows into scrollback so only the 20-char tail remains at grid[0]!
            let exactNinePlusTail = String(repeating: "ABCDEFGHIJ0123456789abcdefghij0123456789", count: 9) + "TAIL_AT_GRID_ZERO_!!"
            var setup3 = exactNinePlusTail
            for _ in 0..<21 { setup3 += "\r\n" }
            // Now 9 rows of exactNinePlusTail are in scrollback and its 20-char tail sits at grid[0] (isWrapped(0) == true)!
            // Draw Codex inline box at rows 12..16 (1-based 13..17), erase below (\e[J), and park cursor at (13, 2), leaving rows 17..21 blank!
            setup3 += "\u{1B}[13;1H\u{1B}[J"
            setup3 += "\u{1B}[13;1H" + border40
            setup3 += "\u{1B}[14;1H> Ask Codex to do anything"
            setup3 += "\u{1B}[15;1H" + border40
            setup3 += "\u{1B}[16;1Hgh fast · ~/Developments/workspace/eng-ai"
            setup3 += "\u{1B}[17;1H<- for agents · ? for shortcuts"
            setup3 += "\u{1B}[14;3H" // 1-based row 14, col 3 -> 0-based (13, 2)
            controller3.debugProcessPTYOutputForTesting(Data(setup3.utf8))

            XCTAssertTrue(controller3.withModel { $0.grid.isWrapped(0) }, "Precondition: grid[0] is genuinely soft-wrapped from scrollback")
            XCTAssertEqual(controller3.withModel { $0.cursor.row }, 13)

            // Widen 40 -> 44 cols while rows stays 22: old scrollback rows must stay in scrollback and NOT push prompt box down into rows 17..21!
            controller3.resize(rows: 22, cols: 44)
            let cursor3 = controller3.withModel { $0.cursor }
            XCTAssertLessThanOrEqual(
                cursor3.row,
                13,
                "Scrollback boundary stitch must not pull scrolled-off rows onto live screen and shift inline TUI cursor down (got row \(cursor3.row))"
            )

            // 5. Ratatui/Codex-style CUP overwrite WITHOUT \e[2J or \e[2K:
            //    Overwriting previously soft-wrapped rows via CUP (\e[row;1H) must clear stale wrap flags.
            let controller4 = TerminalController(
                rows: 10,
                cols: 20,
                termEnv: "xterm-256color",
                textEncoding: .utf8,
                scrollbackInitialCapacity: 65536,
                scrollbackMaxCapacity: 65536,
                fontName: renderer.glyphAtlas.fontName,
                fontSize: Double(renderer.glyphAtlas.fontSize),
                initialDirectory: NSTemporaryDirectory(),
                isTransient: true
            )
            // Soft-wrap across rows 0..7
            controller4.debugProcessPTYOutputForTesting(Data(String(repeating: "WRAPPED_TEXT_1234567", count: 8).utf8))
            // Overwrite rows 4..7 using pure CUP + spaces (no ED/EL!)
            let border20 = String(repeating: "─", count: 20)
            let prompt20 = "> Ask Codex         "
            let footer20 = "gh fast · eng-ai    "
            var cupOnlyFrame = "\u{1B}[5;1H" + border20
            cupOnlyFrame += "\u{1B}[6;1H" + prompt20
            cupOnlyFrame += "\u{1B}[7;1H" + border20
            cupOnlyFrame += "\u{1B}[8;1H" + footer20
            cupOnlyFrame += "\u{1B}[6;3H"
            controller4.debugProcessPTYOutputForTesting(Data(cupOnlyFrame.utf8))
            controller4.withModel { model in
                for r in 4...7 {
                    XCTAssertFalse(model.grid.isWrapped(r), "Pure CUP overwrite on row \(r) must clear stale isWrapped")
                }
            }

            // 6. Alternate Screen (?1049h, e.g. Codex / Claude fullscreen / agy) is a 2D cell canvas
            //    without scrollback: shrinking columns crops at the right edge without soft-wrap reflow,
            //    preserves exact row indices (never shifting full-width borders or deleting top rows),
            //    sanitizes split wide characters at the right edge, and never leaks into primary scrollback.
            let altHarness = TerminalModelHarness(rows: 6, cols: 20)
            var altScrollOutCount = 0
            altHarness.model.onScrollOut = { _ in altScrollOutCount += 1 }
            altHarness.feed("\u{1B}[?1049h\u{1B}[2J\u{1B}[H" + border20 + "\u{1B}[2;1H> prompt_row_1" + "\u{1B}[3;1H" + border20 + "\u{1B}[4;1Hあいうえおかき" + "\u{1B}[6;1Hfooter_row_5\u{1B}[2;3H")
            XCTAssertFalse(altHarness.model.grid.isWrapped(1), "CUP overwrite on ?1049h must clear stale isWrapped(1)")
            XCTAssertFalse(altHarness.model.grid.isWrapped(2), "Right-margin CUP overwrite on ?1049h must clear stale isWrapped(2)")
            // Shrink to odd width 11 (cuts through 6th double-width char 'か' at col 10..11!)
            altHarness.model.resize(newRows: 6, newCols: 11)
            XCTAssertFalse(altHarness.model.grid.isWrapped(1), "Alternate screen must never soft-wrap border onto row 1")
            XCTAssertEqual(altHarness.model.grid.cell(at: 0, col: 0).codepoint, 0x2500)
            XCTAssertEqual(altHarness.model.grid.cell(at: 1, col: 0).codepoint, UInt32(UInt8(ascii: ">")), "Prompt row must stay on exact row 1")
            XCTAssertEqual(altHarness.model.grid.cell(at: 2, col: 0).codepoint, 0x2500, "Bottom border must stay on exact row 2")
            XCTAssertEqual(altHarness.model.grid.cell(at: 5, col: 0).codepoint, UInt32(UInt8(ascii: "f")), "Footer must stay on exact row 5")
            let croppedEdgeCell = altHarness.model.grid.cell(at: 3, col: 10)
            XCTAssertEqual(croppedEdgeCell.codepoint, Cell.empty.codepoint, "Split double-width cell at right crop edge must be sanitized")
            XCTAssertEqual(croppedEdgeCell.width, 1)
            XCTAssertFalse(croppedEdgeCell.isWideContinuation)
            XCTAssertEqual(altHarness.model.cursor.row, 1, "Alternate screen cursor must stay on row 1")
            XCTAssertEqual(altHarness.model.cursor.col, 2)
            // Grow back to 20 cols: row indices remain completely unchanged
            altHarness.model.resize(newRows: 6, newCols: 20)
            XCTAssertEqual(altHarness.model.grid.cell(at: 1, col: 0).codepoint, UInt32(UInt8(ascii: ">")))
            XCTAssertEqual(altHarness.model.grid.cell(at: 5, col: 0).codepoint, UInt32(UInt8(ascii: "f")))
            XCTAssertEqual(altScrollOutCount, 0, "Alternate-screen resize must never push rows into primary scrollback")
        }
    }

    func testRealPTYInlineCodexAndClaudeStyleTUIInSplitViewStaysAlignedAcrossTransientAndDisplayResizes() throws {
        try withTemporaryPtermConfig { _ in
            let renderer = try makeRendererWithPipelinesOrSkip(scaleFactor: 2.0)
            let manager = TerminalManager(rows: 30, cols: 100, config: .default)
            let delegate = AppDelegate()
            let window = PtermWindow(
                contentRect: NSRect(x: 0, y: 0, width: 960, height: 560),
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

            // Real PTY Python inline TUI mimicking Codex's custom_terminal.rs:
            // - Queries TIOCGWINSZ and DSR (\e[6n) on SIGWINCH
            // - Renders a 5-row inline box (top border, "> input", bottom border, status, shortcuts)
            // - On keystroke input, performs differential CUP (\e[row;colH) update ONLY on the input row!
            let inlineTUIScript = """
            import fcntl, os, select, signal, struct, sys, termios, tty
            fd = sys.stdin.fileno()
            tty.setraw(fd)
            def winsz():
                s = fcntl.ioctl(fd, termios.TIOCGWINSZ, b'\\x00'*8)
                r, c, _, _ = struct.unpack('HHHH', s)
                return r, c
            def query_cpr():
                os.write(sys.stdout.fileno(), b'\\x1b[6n')
                buf = b''
                while not buf.endswith(b'R'):
                    r, _, _ = select.select([fd], [], [], 1.0)
                    if not r: break
                    buf += os.read(fd, 1)
                body = buf.decode('latin1').split('[')[-1].rstrip('R')
                parts = body.split(';')
                return int(parts[0]) - 1, int(parts[1]) - 1
            resized = [False]
            def on_winch(signum, frame):
                resized[0] = True
            signal.signal(signal.SIGWINCH, on_winch)
            # Wait for test harness start gate ('\\x1e') so initial layout matches settled split size
            while True:
                r, _, _ = select.select([fd], [], [], 5.0)
                if not r: break
                if os.read(fd, 1) == b'\\x1e': break
            resized[0] = False
            rows, cols = winsz()
            # Emit wrapped history + clear lower viewport + draw inline box anchored near the bottom (rows - 6)
            os.write(sys.stdout.fileno(), (('HIST_' + 'あいうえお'*10 + '\\r\\n') * max(14, rows)).encode('utf-8'))
            box_top = max(0, rows - 6)
            text = ''
            def full_draw(top, c, txt):
                line = ('─' * max(1, c))
                out = f'\\x1b[?2026h\\x1b[{top+1};1H\\x1b[J'
                out += f'\\x1b[{top+1};1H{line}'
                out += f'\\x1b[{top+2};1H> {txt}'
                out += f'\\x1b[{top+3};1H{line}'
                out += f'\\x1b[{top+4};1Hgh fast · ~/Developments/workspace/eng-ai'[:c+12]
                out += f'\\x1b[{top+5};1H<- for agents · ? for shortcuts'[:c+12]
                out += f'\\x1b[{top+2};{3+len(txt)*2 if any(ord(ch)>127 for ch in txt) else 3+len(txt)}H\\x1b[?2026l'
                os.write(sys.stdout.fileno(), out.encode('utf-8'))
            full_draw(box_top, cols, text)
            os.write(sys.stdout.fileno(), b'\\x1b[1;1HREADY_TUI_MARKER')
            os.write(sys.stdout.fileno(), f'\\x1b[{box_top+2};3H'.encode('ascii'))
            while True:
                if resized[0]:
                    resized[0] = False
                    rows, cols = winsz()
                    cr, cc = query_cpr()
                    box_top = max(0, min(rows - 5, cr - 1))
                    full_draw(box_top, cols, text)
                try:
                    r, _, _ = select.select([fd], [], [], 0.05)
                except InterruptedError:
                    continue
                if not r:
                    continue
                ch = os.read(fd, 64)
                if not ch or b'\\x04' in ch:
                    break
                text += ch.decode('utf-8', errors='ignore')
                # Differential update ONLY on the input line (box_top + 2), exactly like Codex/Claude!
                col_after = 3 + sum(2 if ord(x) > 127 else 1 for x in text)
                diff = f'\\x1b[?2026h\\x1b[{box_top+2};3H{text}\\x1b[{box_top+2};{col_after}H\\x1b[?2026l'
                os.write(sys.stdout.fileno(), diff.encode('utf-8'))
            """

            let codexPane = try manager.addTerminal(
                initialDirectory: PTY.shellHomeDirectory,
                executablePath: "/usr/bin/python3",
                executableArguments: ["-u", "-c", inlineTUIScript],
                isTransient: true,
                workspaceName: "SplitTUI",
                fontName: renderer.glyphAtlas.fontName,
                fontSize: Double(renderer.glyphAtlas.fontSize)
            )
            let peerPane = try manager.addTerminal(
                initialDirectory: PTY.shellHomeDirectory,
                executablePath: "/bin/sh",
                executableArguments: ["-c", "stty -echo -isig; exec sleep 86400"],
                isTransient: true,
                workspaceName: "SplitTUI",
                fontName: renderer.glyphAtlas.fontName,
                fontSize: Double(renderer.glyphAtlas.fontSize)
            )

            delegate.installProductionWindowForTesting(window: window, renderer: renderer, manager: manager)
            delegate.switchToSplit([codexPane, peerPane])
            window.orderFrontRegardless()
            // Wait for initial split PTY size to settle before starting the TUI's initial draw
            RunLoop.main.run(until: Date().addingTimeInterval(0.12))
            codexPane.sendInput("\u{1E}")

            func waitUntil(_ timeout: TimeInterval = 6.0, predicate: () -> Bool) -> Bool {
                let deadline = Date().addingTimeInterval(timeout)
                while Date() < deadline {
                    if predicate() { return true }
                    RunLoop.main.run(until: Date().addingTimeInterval(0.02))
                }
                return predicate()
            }

            XCTAssertTrue(
                waitUntil { codexPane.allText().contains("<- for agents") },
                "Inline TUI failed to start: \(codexPane.allText().debugDescription)"
            )
            // Let initial split PTY size settle so appliedPTYSize matches originalSize (just like an active TUI session).
            RunLoop.main.run(until: Date().addingTimeInterval(0.12))

            // Simulate rapid transient resize (R1,C1) -> smaller (R2,C2) -> back to (R1,C1) within < 50ms
            // (e.g. layout bounce / display transition / split relayout) where model reflows and trims rows!
            let originalSize = codexPane.withModel { (rows: $0.rows, cols: $0.cols) }
            codexPane.resize(rows: max(8, originalSize.rows - 10), cols: max(20, originalSize.cols - 12))
            codexPane.resize(rows: originalSize.rows, cols: originalSize.cols)

            // Also simulate display move 2.0x -> 1.0x
            window.debugBackingScaleFactorOverrideForTesting = 1.0
            delegate.windowDidChangeBackingProperties(Notification(name: NSWindow.didChangeBackingPropertiesNotification, object: window))
            delegate.windowDidChangeScreen(Notification(name: NSWindow.didChangeScreenNotification, object: window))
            RunLoop.main.run(until: Date().addingTimeInterval(0.20))

            // Now user types Japanese text into Codex pane!
            codexPane.sendInput("テスト入力OK")
            XCTAssertTrue(waitUntil { codexPane.allText().contains("テスト入力OK") })

            // Verify visually on grid AND via SplitRenderView GPU offscreen texture:
            // "テスト入力OK" MUST sit on the exact row between the top "───" border and bottom "───" border,
            // NEVER below "<- for agents · ? for shortcuts"!
            var inputRowIndex: Int?
            var topBorderRowIndex: Int?
            var bottomBorderRowIndex: Int?
            var shortcutsRowIndex: Int?
            codexPane.withModel { model in
                for r in 0..<model.rows {
                    var line = ""
                    for c in 0..<model.cols {
                        let cell = model.grid.cell(at: r, col: c)
                        if cell.isWideContinuation || cell.isWideWrapSpacer { continue }
                        line.append(cell.renderedString())
                    }
                    let trimmed = line.trimmingCharacters(in: .whitespaces)
                    if trimmed.contains("テスト入力OK") {
                        inputRowIndex = r
                    }
                    if trimmed.hasPrefix("─────") {
                        if topBorderRowIndex == nil {
                            topBorderRowIndex = r
                        } else {
                            bottomBorderRowIndex = r
                        }
                    }
                    if trimmed.contains("<- for agents") {
                        shortcutsRowIndex = r
                    }
                }
            }

            let resolvedTop = try XCTUnwrap(topBorderRowIndex, "Grid: \(codexPane.allText())")
            let resolvedInput = try XCTUnwrap(inputRowIndex, "Grid: \(codexPane.allText())")
            let resolvedBottom = try XCTUnwrap(bottomBorderRowIndex, "Grid: \(codexPane.allText())")
            let resolvedShortcuts = try XCTUnwrap(shortcutsRowIndex, "Grid: \(codexPane.allText())")

            let debugGridDump: String = codexPane.withModel { model in
                (0..<model.rows).map { r in
                    var line = ""
                    for c in 0..<model.cols {
                        let cell = model.grid.cell(at: r, col: c)
                        if cell.isWideContinuation || cell.isWideWrapSpacer { continue }
                        line.append(cell.renderedString())
                    }
                    return "r\(r)[w=\(model.grid.isWrapped(r) ? 1 : 0)]: \(line.trimmingCharacters(in: .whitespaces))"
                }.joined(separator: "\n")
            }
            XCTAssertEqual(resolvedInput, resolvedTop + 1, "Typed input must appear on row immediately below top border, not shifted down. originalSize=\(originalSize) finalSize=\(codexPane.withModel { ($0.rows, $0.cols) })\n\(debugGridDump)")
            XCTAssertEqual(resolvedBottom, resolvedInput + 1, "Bottom border must appear immediately below typed input")
            XCTAssertLessThan(resolvedInput, resolvedShortcuts, "Typed input must never appear below TUI shortcuts footer")

            // GPU offscreen pixel check on SplitRenderView at 1.0x external display scale
            let hosted = delegate.debugHostedContentViewForTesting
            let splitRenderView = try XCTUnwrap(allSubviews(in: hosted).compactMap { $0 as? SplitRenderView }.first)
            let texDesc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: MetalRenderer.renderTargetPixelFormat,
                width: max(1, Int(splitRenderView.bounds.width.rounded())),
                height: max(1, Int(splitRenderView.bounds.height.rounded())),
                mipmapped: false
            )
            texDesc.storageMode = .shared
            texDesc.usage = [.renderTarget, .shaderRead]
            let splitTex = try XCTUnwrap(renderer.device.makeTexture(descriptor: texDesc))
            splitRenderView.debugRenderFrameToTextureForTesting(splitTex)
            try exportTextureAsPNGIfRequested(splitTex, filename: "split_inline_tui_1.0x.png")

            let paneFrame = try XCTUnwrap(splitRenderView.cellRefs.first?.frame)
            let cellW = renderer.glyphAtlas.cellWidth
            let cellH = renderer.glyphAtlas.cellHeight
            let pad = renderer.gridPadding
            let inputGlyphRect = CGRect(
                x: paneFrame.minX + pad + 2 * cellW,
                y: (splitRenderView.bounds.height - paneFrame.maxY) + pad + CGFloat(resolvedInput) * cellH,
                width: 12 * cellW,
                height: cellH
            )
            XCTAssertGreaterThan(
                brightPixelCount(in: splitTex, pixelRect: inputGlyphRect),
                0,
                "SplitRenderView must render typed Japanese text inside the inline TUI input box"
            )
        }
    }

    // MARK: - 8. Split View Sub-Column Shrink & Same-Size-SIGWINCH-Ignoring TUIs (Real Codex/Claude Regression)

    @MainActor
    func testSplitViewSubColumnWindowShrinkAndAppDelegateTransitionsNeverTriggerTransientResizeOrRowDrift() throws {
        try withTemporaryPtermConfig { _ in
            let renderer = try makeRendererWithPipelinesOrSkip(scaleFactor: 2.0)
            renderer.updateFont(name: "Menlo-Regular", size: 16.0)
            let cellW = renderer.glyphAtlas.cellWidth
            let cellH = renderer.glyphAtlas.cellHeight
            let pad = renderer.gridPadding * 2

            // Size window so 2 split panes each have 89 cols with 6pt spare width per pane.
            // Previously, shrinking the window by 8pt applied the full -8pt delta to each pane via
            // scrollView.autoresizingMask = [.width, .height] before layoutGrid() ran, causing a
            // synchronous cols 89 -> 88 -> 89 round-trip that shifted Codex and Claude up by 2 rows.
            let paneW = pad + 89 * cellW + 6
            let paneH = pad + 33 * cellH + 4
            let containerW = paneW * 2 + 1
            let windowH = paneH + 60

            let manager = TerminalManager(rows: 33, cols: 180, config: .default)
            let delegate = AppDelegate()
            let window = PtermWindow(
                contentRect: NSRect(x: 0, y: 0, width: containerW, height: windowH),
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

            let codexPane = try manager.addTerminal(
                initialDirectory: PTY.shellHomeDirectory,
                executablePath: "/bin/sh",
                executableArguments: ["-c", "stty -echo -isig; exec sleep 86400"],
                isTransient: true,
                workspaceName: "SplitDrift",
                fontName: "Menlo-Regular",
                fontSize: 16.0
            )
            let claudePane = try manager.addTerminal(
                initialDirectory: PTY.shellHomeDirectory,
                executablePath: "/bin/sh",
                executableArguments: ["-c", "stty -echo -isig; exec sleep 86400"],
                isTransient: true,
                workspaceName: "SplitDrift",
                fontName: "Menlo-Regular",
                fontSize: 16.0
            )

            delegate.installProductionWindowForTesting(window: window, renderer: renderer, manager: manager)
            window.orderFrontRegardless()
            delegate.switchToSplit([codexPane, claudePane])
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))

            let codexSize = codexPane.withModel { (rows: $0.rows, cols: $0.cols) }
            let claudeSize = claudePane.withModel { (rows: $0.rows, cols: $0.cols) }
            XCTAssertEqual(codexSize.cols, 89)
            XCTAssertEqual(claudeSize.cols, 89)

            let border = String(repeating: "─", count: codexSize.cols)
            let topBorderRow = codexSize.rows - 5
            let inputRow = codexSize.rows - 4
            let bottomBorderRow = codexSize.rows - 3
            let footerRow = codexSize.rows - 1

            // Seed Codex-style Alternate Screen (?1049h) on left pane
            let codexFrame =
                "\u{1B}[?1049h\u{1B}[2J\u{1B}[H" +
                "\u{1B}[1;1H  ROSE_TOP_0\u{1B}[2;1H  ROSE_ROW_1\u{1B}[3;1H  ROSE_ROW_2" +
                "\u{1B}[\(topBorderRow + 1);1H\(border)" +
                "\u{1B}[\(inputRow + 1);1H› Ask Codex to do anything" +
                "\u{1B}[\(bottomBorderRow + 1);1H\(border)" +
                "\u{1B}[\(footerRow + 1);1H  ← for agents · ? for shortcuts" +
                "\u{1B}[\(inputRow + 1);3H"
            codexPane.debugProcessPTYOutputForTesting(Data(codexFrame.utf8))

            // Seed pre-existing shell history + Claude-style Primary Screen on right pane
            let priorHistory = (0..<25).map { "OLD_LS_HISTORY_\($0)\r\n" }.joined()
            let claudeFrame =
                priorHistory +
                "\u{1B}[2J\u{1B}[H" +
                "\u{1B}[1;1H ▐▛███▜▌   Claude Code\u{1B}[2;1H▝▜█████▛▘  Opus\u{1B}[3;1H  ▘▘ ▝▝    ~/workspace" +
                "\u{1B}[\(topBorderRow + 1);1H\(border)" +
                "\u{1B}[\(inputRow + 1);1H❯ " +
                "\u{1B}[\(bottomBorderRow + 1);1H\(border)" +
                "\u{1B}[\(footerRow + 1);1H  ▸▸ bypass permissions on · ← 1 agent" +
                "\u{1B}[\(inputRow + 1);3H"
            claudePane.debugProcessPTYOutputForTesting(Data(claudeFrame.utf8))

            // Exercise all transitions that must NOT corrupt pane rows or emit spurious resizes:
            // 1. Sub-column window shrink (-8pt) and grow (+8pt)
            var frame = window.frame
            frame.size.width -= 8
            window.setFrame(frame, display: true)
            delegate.windowDidResize(Notification(name: NSWindow.didResizeNotification, object: window))
            frame.size.width += 8
            window.setFrame(frame, display: true)
            delegate.windowDidResize(Notification(name: NSWindow.didResizeNotification, object: window))

            // 2. Display scale transition 2.0x -> 1.0x
            window.debugBackingScaleFactorOverrideForTesting = 1.0
            delegate.windowDidChangeBackingProperties(Notification(name: NSWindow.didChangeBackingPropertiesNotification, object: window))
            delegate.windowDidChangeScreen(Notification(name: NSWindow.didChangeScreenNotification, object: window))

            // 3. App deactivation/reactivation and Overview round-trip (16pt -> 14pt clamp -> 16pt)
            delegate.applicationDidResignActive(Notification(name: NSApplication.didResignActiveNotification))
            delegate.applicationDidBecomeActive(Notification(name: NSApplication.didBecomeActiveNotification))
            let hosted = delegate.debugHostedContentViewForTesting
            let splitBeforeOverview = try XCTUnwrap(allSubviews(in: hosted).compactMap { $0 as? SplitTerminalContainerView }.first)
            splitBeforeOverview.onBackToIntegrated?()
            delegate.switchToSplit([codexPane, claudePane])
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))

            // Simulate differential CUP input from apps that saw unchanged geometry (no redraw)
            codexPane.debugProcessPTYOutputForTesting(Data("\u{1B}[\(inputRow + 1);3Hあああ                       \u{1B}[\(inputRow + 1);9H".utf8))
            claudePane.debugProcessPTYOutputForTesting(Data("\u{1B}[\(inputRow + 1);3Hここに入力できちゃう\u{1B}[\(inputRow + 1);23H".utf8))

            func renderedRow(_ controller: TerminalController, _ row: Int) -> String {
                controller.withModel { model in
                    var s = ""
                    for col in 0..<model.cols {
                        let cell = model.grid.cell(at: row, col: col)
                        if cell.isWideContinuation || cell.isWideWrapSpacer { continue }
                        s.append(cell.renderedString())
                    }
                    return s.trimmingCharacters(in: .whitespaces)
                }
            }

            XCTAssertEqual(renderedRow(codexPane, 0), "ROSE_TOP_0", "Codex alt-screen row 0 must not scroll off")
            XCTAssertEqual(renderedRow(codexPane, topBorderRow), border)
            XCTAssertEqual(renderedRow(codexPane, inputRow), "› あああ")
            XCTAssertEqual(renderedRow(codexPane, bottomBorderRow), border)
            XCTAssertEqual(renderedRow(codexPane, footerRow), "← for agents · ? for shortcuts")
            XCTAssertEqual(codexPane.withModel { $0.cursor.row }, inputRow)

            XCTAssertEqual(renderedRow(claudePane, 0), "▐▛███▜▌   Claude Code", "Claude primary-screen mascot row 0 must remain intact")
            XCTAssertEqual(renderedRow(claudePane, topBorderRow), border)
            XCTAssertEqual(renderedRow(claudePane, inputRow), "❯ ここに入力できちゃう")
            XCTAssertEqual(renderedRow(claudePane, bottomBorderRow), border)
            XCTAssertEqual(renderedRow(claudePane, footerRow), "▸▸ bypass permissions on · ← 1 agent")
            XCTAssertEqual(claudePane.withModel { $0.cursor.row }, inputRow)

            // GPU offscreen texture check on SplitRenderView at 1.0x scale:
            // Both panes must render bright pixels inside inputRow and zero stray typed text below bottomBorderRow.
            let splitRenderView = try XCTUnwrap(allSubviews(in: hosted).compactMap { $0 as? SplitRenderView }.first)
            let texDesc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: MetalRenderer.renderTargetPixelFormat,
                width: max(1, Int(splitRenderView.bounds.width.rounded())),
                height: max(1, Int(splitRenderView.bounds.height.rounded())),
                mipmapped: false
            )
            texDesc.storageMode = .shared
            texDesc.usage = [.renderTarget, .shaderRead]
            let splitTex = try XCTUnwrap(renderer.device.makeTexture(descriptor: texDesc))
            splitRenderView.debugRenderFrameToTextureForTesting(splitTex)
            try exportTextureAsPNGIfRequested(splitTex, filename: "split_codex_claude_1.0x.png")

            let gridPad = renderer.gridPadding
            for ref in splitRenderView.cellRefs {
                let paneFrame = ref.frame
                let inputRect = CGRect(
                    x: paneFrame.minX + gridPad + 2 * cellW,
                    y: (splitRenderView.bounds.height - paneFrame.maxY) + gridPad + CGFloat(inputRow) * cellH,
                    width: 6 * cellW,
                    height: cellH
                )
                let rowBelowBottomBorder = CGRect(
                    x: paneFrame.minX + gridPad + 2 * cellW,
                    y: (splitRenderView.bounds.height - paneFrame.maxY) + gridPad + CGFloat(bottomBorderRow + 1) * cellH,
                    width: 10 * cellW,
                    height: cellH
                )
                XCTAssertGreaterThan(
                    brightPixelCount(in: splitTex, pixelRect: inputRect),
                    0,
                    "Typed Japanese text must render inside the prompt box at row \(inputRow)"
                )
                XCTAssertEqual(
                    brightPixelCount(in: splitTex, pixelRect: rowBelowBottomBorder),
                    0,
                    "Blank row directly below bottom border must remain clean (no 2-row input drift)"
                )
            }
        }
    }

    @MainActor
    func testRealPTYCodexAndClaudeStyleTUIsIgnoringSameSizeSIGWINCHStayAlignedAcrossRoundTrips() throws {
        try withTemporaryPtermConfig { _ in
            let renderer = try makeRendererWithPipelinesOrSkip(scaleFactor: 1.0)
            renderer.updateFont(name: "Menlo-Regular", size: 16.0)

            // Real PTY Python TUI that strictly ignores same-size SIGWINCH (matching Bun WriteStream._refreshSize
            // in Claude Code and Rust crossterm/ratatui in Codex). Arg 1 selects "alt" (?1049h) or "primary".
            let realisticTUIScript = """
            import fcntl, os, select, signal, struct, sys, termios, tty
            mode = sys.argv[1]
            fd = sys.stdin.fileno()
            tty.setraw(fd)
            def winsz():
                s = fcntl.ioctl(fd, termios.TIOCGWINSZ, b'\\x00'*8)
                r, c, _, _ = struct.unpack('HHHH', s)
                return r, c
            winch_pending = [False]
            def on_winch(signum, frame):
                winch_pending[0] = True
            signal.signal(signal.SIGWINCH, on_winch)
            rows, cols = winsz()
            last_rows, last_cols = rows, cols
            text = ''
            if mode == 'primary':
                # Emit pre-existing shell history into scrollback before starting TUI
                os.write(sys.stdout.fileno(), (''.join(f'PRE_HISTORY_{i:02d}\\r\\n' for i in range(40))).encode('utf-8'))
            else:
                os.write(sys.stdout.fileno(), b'\\x1b[?1049h')
            def draw_full(r, c, txt):
                border = '─' * max(1, c)
                top_b = max(4, r - 5)
                inp = top_b + 1
                bot_b = top_b + 2
                foot = r - 1
                out = '\\x1b[?2026h\\x1b[2J\\x1b[H'
                out += '\\x1b[1;1HHEADER_LINE_0'
                out += '\\x1b[2;1HHEADER_LINE_1'
                out += '\\x1b[3;1HHEADER_LINE_2'
                out += f'\\x1b[{top_b+1};1H{border}'
                out += f'\\x1b[{inp+1};1H> {txt}'
                out += f'\\x1b[{bot_b+1};1H{border}'
                out += f'\\x1b[{foot+1};1H  footer_ok'
                col_after = 3 + sum(2 if ord(x) > 127 else 1 for x in txt)
                out += f'\\x1b[{inp+1};{col_after}H\\x1b[?2026l'
                os.write(sys.stdout.fileno(), out.encode('utf-8'))
            draw_full(rows, cols, text)
            while True:
                if winch_pending[0]:
                    winch_pending[0] = False
                    r, c = winsz()
                    # Real Bun / Rust TUI behavior: ignore SIGWINCH when winsize is unchanged!
                    if (r, c) != (last_rows, last_cols):
                        last_rows, last_cols = r, c
                        rows, cols = r, c
                        draw_full(rows, cols, text)
                try:
                    ready, _, _ = select.select([fd], [], [], 0.05)
                except InterruptedError:
                    continue
                if not ready:
                    continue
                ch = os.read(fd, 64)
                if not ch or b'\\x04' in ch:
                    break
                text += ch.decode('utf-8', errors='ignore')
                inp = max(4, rows - 5) + 1
                col_after = 3 + sum(2 if ord(x) > 127 else 1 for x in text)
                diff = f'\\x1b[?2026h\\x1b[{inp+1};3H{text}\\x1b[{inp+1};{col_after}H\\x1b[?2026l'
                os.write(sys.stdout.fileno(), diff.encode('utf-8'))
            """

            for mode in ["alt", "primary"] {
                let controller = TerminalController(
                    rows: 33,
                    cols: 89,
                    termEnv: "xterm-256color",
                    textEncoding: .utf8,
                    scrollbackInitialCapacity: 65536,
                    scrollbackMaxCapacity: 65536,
                    fontName: "Menlo-Regular",
                    fontSize: 16.0,
                    initialDirectory: PTY.shellHomeDirectory,
                    executablePath: "/usr/bin/python3",
                    executableArguments: ["-u", "-c", realisticTUIScript, mode],
                    isTransient: true
                )
                try controller.start()
                defer { controller.stop(waitForExit: true) }

                func waitUntil(_ timeout: TimeInterval = 5.0, predicate: () -> Bool) -> Bool {
                    let deadline = Date().addingTimeInterval(timeout)
                    while Date() < deadline {
                        if predicate() { return true }
                        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
                    }
                    return predicate()
                }

                XCTAssertTrue(waitUntil { controller.allText().contains("footer_ok") }, "Mode \(mode) failed to start")
                RunLoop.main.run(until: Date().addingTimeInterval(0.10))

                // 1. 0ms single-column shrink round-trip (cols 89 -> 88 -> 89)
                controller.resize(rows: 33, cols: 88)
                controller.resize(rows: 33, cols: 89)
                // 2. Multi-step drag bounce within 50ms coalescing window
                for col in [84, 79, 84, 89] {
                    controller.resize(rows: 33, cols: col)
                }
                // 3. Row shrink -> grow round-trip within 50ms coalescing window
                controller.resize(rows: 27, cols: 89)
                controller.resize(rows: 33, cols: 89)
                RunLoop.main.run(until: Date().addingTimeInterval(0.15))

                // Send Japanese input; app ignores same-size SIGWINCH and writes differential CUP to row 29 col 2
                controller.sendInput("テスト入力")
                XCTAssertTrue(waitUntil { controller.allText().contains("テスト入力") }, "Mode \(mode) did not echo input")

                func rowText(_ r: Int) -> String {
                    controller.withModel { m in
                        var s = ""
                        for col in 0..<m.cols {
                            let cell = m.grid.cell(at: r, col: col)
                            if cell.isWideContinuation || cell.isWideWrapSpacer { continue }
                            s.append(cell.renderedString())
                        }
                        return s.trimmingCharacters(in: .whitespaces)
                    }
                }

                XCTAssertEqual(rowText(0), "HEADER_LINE_0", "Mode \(mode): row 0 must stay intact (never shifted off or invaded by old history)")
                XCTAssertTrue(rowText(28).hasPrefix("─────"), "Mode \(mode): top border must stay at row 28, got \(rowText(28))")
                XCTAssertEqual(rowText(29), "> テスト入力", "Mode \(mode): typed text must stay inside input box at row 29")
                XCTAssertTrue(rowText(30).hasPrefix("─────"), "Mode \(mode): bottom border must stay at row 30, got \(rowText(30))")
                XCTAssertEqual(rowText(31), "", "Mode \(mode): row 31 below bottom border must stay blank")
                XCTAssertEqual(rowText(32), "footer_ok", "Mode \(mode): footer must stay at row 32")
                XCTAssertEqual(controller.withModel { $0.cursor.row }, 29, "Mode \(mode): cursor must remain on row 29")
            }
        }
    }

    func testPrimaryScreenResizeRoundTripRestoresTrimmedRowsWithoutLeakingOldHistoryAndTracksDECSCAndDECSTBM() throws {
        try withTemporaryPtermConfig { _ in
            let renderer = try makeRendererWithPipelinesOrSkip(scaleFactor: 1.0)
            let controller = TerminalController(
                rows: 10,
                cols: 20,
                termEnv: "xterm-256color",
                textEncoding: .utf8,
                scrollbackInitialCapacity: 65536,
                scrollbackMaxCapacity: 65536,
                fontName: renderer.glyphAtlas.fontName,
                fontSize: Double(renderer.glyphAtlas.fontSize),
                initialDirectory: NSTemporaryDirectory(),
                isTransient: true
            )

            // 1. Seed 15 pre-existing history lines into scrollback, then clear screen and draw a layout
            //    with 2 full-width borders and 1 blank row at the bottom (row 9 blank, footer at row 8).
            let history = (0..<15).map { "OLD_HIST_\($0)\r\n" }.joined()
            let b20 = String(repeating: "─", count: 20)
            let screen = history +
                "\u{1B}[2J\u{1B}[H" +
                "\u{1B}[1;1HTOP_0\u{1B}[2;1HTOP_1" +
                "\u{1B}[6;1H\(b20)\u{1B}[7;1H> input\u{1B}[8;1H\(b20)\u{1B}[9;1Hfooter" +
                "\u{1B}[7;8H\u{1B}7" // DECSC save cursor at (6, 7)
            controller.debugProcessPTYOutputForTesting(Data(screen.utf8))

            // Shrink 20 -> 19: 2 borders wrap (+2 rows); 1 blank bottom row is consumed, 1 top row (TOP_0) trims into scrollback.
            controller.resize(rows: 10, cols: 19)
            // Grow back 19 -> 20: only the 1 resize-trimmed row (TOP_0) must return, NEVER OLD_HIST_14!
            controller.resize(rows: 10, cols: 20)

            func rowStr(_ r: Int) -> String {
                controller.withModel { m in
                    var s = ""
                    for col in 0..<m.cols {
                        let cell = m.grid.cell(at: r, col: col)
                        if cell.isWideContinuation || cell.isWideWrapSpacer { continue }
                        s.append(cell.renderedString())
                    }
                    return s.trimmingCharacters(in: .whitespaces)
                }
            }

            XCTAssertEqual(rowStr(0), "TOP_0", "Resize-trimmed TOP_0 must be restored")
            XCTAssertEqual(rowStr(1), "TOP_1")
            XCTAssertEqual(rowStr(5), b20)
            XCTAssertEqual(rowStr(6), "> input")
            XCTAssertEqual(rowStr(7), b20)
            XCTAssertEqual(rowStr(8), "footer")
            XCTAssertEqual(rowStr(9), "", "Pre-existing scrollback must never leak to fill the bottom blank row")

            // DECRC (\e8) must restore saved cursor to exact row 6, col 7 even after shrink/grow reflow!
            controller.debugProcessPTYOutputForTesting(Data("\u{1B}[1;1H\u{1B}8".utf8))
            XCTAssertEqual(controller.withModel { $0.cursor.row }, 6)
            XCTAssertEqual(controller.withModel { $0.cursor.col }, 7)

            // 2. Verify VT100/xterm DECSTBM CUU/CUD/CNL/CPL behavior when cursor is outside scroll region
            let decstbm = TerminalModelHarness(rows: 12, cols: 20)
            decstbm.feed("\u{1B}[3;8r") // scrollTop = 2, scrollBottom = 7
            // Cursor below scrollBottom (row 9): CUD 1 must move to row 10, NOT clamp up to scrollBottom (7)!
            decstbm.feed("\u{1B}[10;1H\u{1B}[1B")
            XCTAssertEqual(decstbm.model.cursor.row, 10, "CUD below scrollBottom must move down toward screen bottom, not jump up to scrollBottom")
            // Cursor above scrollTop (row 1): CUU 1 must move to row 0, NOT jump down to scrollTop (2)!
            decstbm.feed("\u{1B}[2;1H\u{1B}[1A")
            XCTAssertEqual(decstbm.model.cursor.row, 0, "CUU above scrollTop must move up toward row 0, not jump down to scrollTop")
            // Cursor inside scroll region (row 4): CUU 10 stops at scrollTop (2), CUD 10 stops at scrollBottom (7)
            decstbm.feed("\u{1B}[5;1H\u{1B}[10A")
            XCTAssertEqual(decstbm.model.cursor.row, 2)
            decstbm.feed("\u{1B}[10B")
            XCTAssertEqual(decstbm.model.cursor.row, 7)

            // 3. Multi-step column resize across a soft-wrapped scrollback boundary (grid[0].isWrapped == true)
            //    must never duplicate boundary rows on rollback or multi-step return to baseline width.
            let boundaryController = TerminalController(
                rows: 6,
                cols: 20,
                termEnv: "xterm-256color",
                textEncoding: .utf8,
                scrollbackInitialCapacity: 65536,
                scrollbackMaxCapacity: 65536,
                fontName: renderer.glyphAtlas.fontName,
                fontSize: Double(renderer.glyphAtlas.fontSize),
                initialDirectory: NSTemporaryDirectory(),
                isTransient: true
            )
            // Emit a 50-char soft-wrapped line (3 rows at 20 cols), then 4 newlines so 2 rows sit in scrollback
            // and the 3rd row ("0123456789") sits at grid[0] with isWrapped(0) == true.
            let boundaryLine = "AAAAAAAAAAAAAAAAAAAABBBBBBBBBBBBBBBBBBBB0123456789"
            boundaryController.debugProcessPTYOutputForTesting(
                Data((boundaryLine + "\r\nL1\r\nL2\r\nL3\r\nL4\r\nL5").utf8)
            )
            XCTAssertTrue(boundaryController.withModel { $0.grid.isWrapped(0) })
            let baselineText = boundaryController.allText().trimmingCharacters(in: .whitespaces)
            let baselineScrollbackCount = boundaryController.withViewport { _, sb, _ in sb.rowCount }
            // Set appliedPTYSize so coalesced-resize checkpoint is active across boundary resizes
            boundaryController.notifyCurrentSizeChanged()
            // Single-step boundary shrink -> rollback
            boundaryController.resize(rows: 6, cols: 15)
            boundaryController.resize(rows: 6, cols: 20)
            XCTAssertEqual(
                boundaryController.allText().trimmingCharacters(in: .whitespaces),
                baselineText,
                "Single-step boundary resize rollback must preserve exact text without duplicating boundary rows"
            )
            XCTAssertEqual(boundaryController.withViewport { _, sb, _ in sb.rowCount }, baselineScrollbackCount)
            // Multi-step boundary shrink -> return (exercises conservative checkpoint invalidation + exact reflow)
            boundaryController.resize(rows: 6, cols: 15)
            boundaryController.resize(rows: 6, cols: 12)
            boundaryController.resize(rows: 6, cols: 20)
            XCTAssertEqual(
                boundaryController.allText().trimmingCharacters(in: .whitespaces),
                baselineText,
                "Multi-step boundary resize round-trip must preserve exact text without duplicating boundary rows"
            )
            XCTAssertEqual(boundaryController.withViewport { _, sb, _ in sb.rowCount }, baselineScrollbackCount)
        }
    }
}
