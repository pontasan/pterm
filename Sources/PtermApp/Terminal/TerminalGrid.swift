import Foundation

/// Terminal character grid.
/// Stores a 2D array of cells representing the visible terminal screen.
/// Each row has a `isWrapped` flag indicating whether it is a soft-wrapped
/// continuation of the previous row (as opposed to a hard line break).
final class TerminalGrid {
    /// Row content hints are intentionally layout-independent.
    /// Resize/reflow invalidates wrap/visible layout state, but "can this row be
    /// serialized as compact default/uniform/full?" depends only on the row's cells.
    /// We therefore track per-physical-row content hints here and either keep them
    /// exact across simple mutations or mark them dirty for on-demand recomputation.
    private enum RowEncodingHintState {
        case blankDefault
        case compactDefault(serializedCount: Int)
        case dirty
    }

    private static let defaultASCIIByteCells: [Cell] = (0..<128).map { byte in
        if byte == 0x20 {
            return .empty
        }
        return Cell(
            codepoint: UInt32(byte),
            attributes: .default,
            width: 1,
            isWideContinuation: false
        )
    }
    private static let defaultWideContinuationCell = Cell(
        codepoint: 0,
        attributes: .default,
        width: 0,
        isWideContinuation: true
    )
    private static let defaultSingleWidthCellTemplate = Cell(
        codepoint: 0,
        attributes: .default,
        width: 1,
        isWideContinuation: false
    )
    private static let defaultDoubleWidthCellTemplate = Cell(
        codepoint: 0,
        attributes: .default,
        width: 2,
        isWideContinuation: false
    )
    /// Number of rows
    private(set) var rows: Int

    /// Number of columns
    private(set) var cols: Int

    /// Cell storage: row-major order
    private var cells: [Cell]
    private var emptyRowTemplate: [Cell]
    private var rowEncodingHintStates: [RowEncodingHintState]

    /// Logical row -> physical storage row mapping.
    /// Scroll operations rotate this indirection instead of physically
    /// copying every row's cells on each line feed.
    private var rowOrder: [Int]
    private var hasRowPermutation = false
    /// Fast path for full-screen scroll: logical row 0 maps to rowOrder[rowOrderHead].
    /// Partial region transforms first normalize this head back into rowOrder itself.
    private var rowOrderHead = 0

    /// Wrap flags are stored per physical row so row rotation automatically
    /// carries wrap state with the row content.
    private var physicalWrappedFlags: [Bool]
    private var physicalLineAttributes: [TerminalLineAttribute]
    private var nonSingleWidthLineCount: Int
    private var physicalMayContainProtectedCells: [Bool]
    /// Blank rows are tracked as metadata so scroll-heavy workloads can expose
    /// fresh empty rows without touching `cols` cells on every line feed.
    /// Writers materialize the row lazily before mutating individual cells.
    private var physicalBlankRows: [Bool]
    /// Rows built as a contiguous default-attribute prefix from column 0 can
    /// stay sparse: columns at or past the prefix count are logically blank
    /// and their storage is left unmaterialized. This avoids touching an
    /// entire viewport-width row for workloads like `seq` that mostly write a
    /// handful of digits and immediately line-feed.
    ///
    /// The prefix may hold wide cells, so it says nothing about how the row
    /// serializes; `rowEncodingHintStates` alone carries that.
    private var physicalSparsePrefixCounts: [Int]

    /// Snapshot of per-row wrap flags for local transforms and tests.
    var lineWrapped: [Bool] {
        (0..<rows).map(isWrapped)
    }

    /// Scroll region top (inclusive, 0-based)
    var scrollTop: Int = 0

    /// Scroll region bottom (inclusive, 0-based)
    var scrollBottom: Int
    /// Alternate screen never serializes into scrollback, so exact compact-row
    /// hint maintenance can be disabled there to keep mutation hot paths lean.
    var tracksPreciseRowEncodingHints = true

    convenience init(rows: Int, cols: Int) {
        self.init(rows: rows, cols: cols, allocateStorage: true)
    }

    /// Create an independent copy of this grid for short-lived coalesced-resize transactions.
    func clone() -> TerminalGrid {
        let copy = TerminalGrid(rows: rows, cols: cols, allocateStorage: false)
        copy.cells = cells
        copy.emptyRowTemplate = emptyRowTemplate
        copy.rowEncodingHintStates = rowEncodingHintStates
        copy.rowOrder = rowOrder
        copy.hasRowPermutation = hasRowPermutation
        copy.rowOrderHead = rowOrderHead
        copy.physicalWrappedFlags = physicalWrappedFlags
        copy.physicalLineAttributes = physicalLineAttributes
        copy.nonSingleWidthLineCount = nonSingleWidthLineCount
        copy.physicalMayContainProtectedCells = physicalMayContainProtectedCells
        copy.physicalBlankRows = physicalBlankRows
        copy.physicalSparsePrefixCounts = physicalSparsePrefixCounts
        copy.scrollTop = scrollTop
        copy.scrollBottom = scrollBottom
        copy.tracksPreciseRowEncodingHints = tracksPreciseRowEncodingHints
        return copy
    }

    private init(rows: Int, cols: Int, allocateStorage: Bool) {
        self.rows = rows
        self.cols = cols
        self.scrollBottom = rows - 1
        self.cells = allocateStorage ? Array(repeating: Cell.empty, count: rows * cols) : []
        self.emptyRowTemplate = allocateStorage ? Array(repeating: Cell.empty, count: cols) : []
        self.rowEncodingHintStates = allocateStorage ? Array(repeating: .blankDefault, count: rows) : []
        self.rowOrder = []
        self.physicalWrappedFlags = allocateStorage ? Array(repeating: false, count: rows) : []
        self.physicalLineAttributes = allocateStorage ? Array(repeating: .singleWidth, count: rows) : []
        self.nonSingleWidthLineCount = 0
        self.physicalMayContainProtectedCells = allocateStorage ? Array(repeating: false, count: rows) : []
        self.physicalBlankRows = allocateStorage ? Array(repeating: true, count: rows) : []
        self.physicalSparsePrefixCounts = allocateStorage ? Array(repeating: 0, count: rows) : []
    }

    // MARK: - Cell Access

    /// Get cell at (row, col). Returns empty cell if out of bounds.
    func cell(at row: Int, col: Int) -> Cell {
        let dimensions = readableDimensions()
        guard row >= 0, row < dimensions.rows, col >= 0, col < dimensions.cols,
              let physicalRow = readablePhysicalRow(for: row, readableRowCount: dimensions.rows) else {
            return Cell.empty
        }
        if isPhysicalRowBlank(physicalRow) {
            return .empty
        }
        let sparsePrefixCount = physicalSparsePrefixCounts[physicalRow]
        if sparsePrefixCount > 0, col >= sparsePrefixCount {
            return .empty
        }
        let index = physicalRow * dimensions.cols + col
        guard index >= 0, index < cells.count else {
            return .empty
        }
        return cells[index]
    }

    /// Set cell at (row, col). No-op if out of bounds.
    func setCell(_ cell: Cell, at row: Int, col: Int) {
        guard row >= 0, row < rows, col >= 0, col < cols else { return }
        let physicalRow = physicalRow(for: row)
        materializePhysicalRowIfNeeded(physicalRow)
        if cell.attributes.decProtected {
            physicalMayContainProtectedCells[physicalRow] = true
        }
        cells[physicalRow * cols + col] = cell
        clearNextRowWrapIfTouchingRightMargin(row: row, endExclusiveCol: col + 1)
        guard tracksPreciseRowEncodingHints else { return }
        markRowEncodingHintDirty(row)
    }

    /// Write a contiguous run of single-width cells into one row.
    /// The caller guarantees bounds and width semantics.
    func writeSingleWidthCells(
        _ codepoints: UnsafeBufferPointer<UInt32>,
        attributes: CellAttributes,
        atRow row: Int,
        startCol: Int
    ) {
        guard !codepoints.isEmpty else { return }
        writeSingleWidthCells(
            codepoints.baseAddress!,
            count: codepoints.count,
            attributes: attributes,
            atRow: row,
            startCol: startCol
        )
    }

    func writeSingleWidthCells(
        _ codepoints: UnsafePointer<UInt32>,
        count: Int,
        attributes: CellAttributes,
        atRow row: Int,
        startCol: Int
    ) {
        guard count > 0 else { return }
        let physicalRow = physicalRow(for: row)
        materializePhysicalRowIfNeeded(physicalRow)
        let offset = physicalRow * cols + startCol
        initializeSingleWidthCells(at: offset, codepoints: codepoints, count: count, attributes: attributes)
        clearNextRowWrapIfTouchingRightMargin(row: row, endExclusiveCol: startCol + count)
        if attributes.decProtected {
            physicalMayContainProtectedCells[physicalRow] = true
        }
        guard tracksPreciseRowEncodingHints else {
            markRowEncodingHintDirty(row)
            return
        }
        updateCompactDefaultHintIfPossible(
            row: row,
            startCol: startCol,
            scalarProvider: { codepoints[$0] },
            count: count,
            attributes: attributes
        )
    }

    func writeSingleWidthDefaultCells(
        _ codepoints: UnsafePointer<UInt32>,
        count: Int,
        atRow row: Int,
        startCol: Int
    ) {
        guard count > 0 else { return }
        let physicalRow = physicalRow(for: row)
        let priorSparsePrefixCount = physicalSparsePrefixCounts[physicalRow]
        let canUseSparseFastPath = startCol == 0 && isPhysicalRowBlank(physicalRow)
        let canExtendSparseFastPath = priorSparsePrefixCount > 0 && startCol == priorSparsePrefixCount

        if canUseSparseFastPath || canExtendSparseFastPath {
            let offset = physicalRow * cols + startCol
            initializeSingleWidthDefaultCells(at: offset, codepoints: codepoints, count: count)
            physicalBlankRows[physicalRow] = false
            physicalSparsePrefixCounts[physicalRow] = startCol + count
            appendCompactDefaultCellsToSparseRowHint(
                physicalRow: physicalRow,
                rowWasBlank: canUseSparseFastPath,
                endColumn: startCol + count
            )
            clearNextRowWrapIfTouchingRightMargin(row: row, endExclusiveCol: startCol + count)
            return
        }

        materializePhysicalRowIfNeeded(physicalRow)
        let offset = physicalRow * cols + startCol
        clearNextRowWrapIfTouchingRightMargin(row: row, endExclusiveCol: startCol + count)
        guard tracksPreciseRowEncodingHints else {
            initializeSingleWidthDefaultCells(at: offset, codepoints: codepoints, count: count)
            markRowEncodingHintDirty(row)
            return
        }
        physicalBlankRows[physicalRow] = false
        physicalSparsePrefixCounts[physicalRow] = 0
        let priorSerializedCount: Int
        switch rowEncodingHintStates[physicalRow] {
        case .blankDefault:
            priorSerializedCount = 0
        case .compactDefault(let serializedCount):
            priorSerializedCount = serializedCount
        case .dirty:
            initializeSingleWidthDefaultCells(at: offset, codepoints: codepoints, count: count)
            return
        }

        let serializedCount = initializeSingleWidthDefaultCellsTrackingSerializedCount(
            at: offset,
            codepoints: codepoints,
            count: count,
            startCol: startCol,
            priorSerializedCount: priorSerializedCount
        )
        if serializedCount >= 0 {
            rowEncodingHintStates[physicalRow] = serializedCount == 0
                ? .blankDefault
                : .compactDefault(serializedCount: serializedCount)
        } else {
            rowEncodingHintStates[physicalRow] = .dirty
        }
    }

    func writeSingleWidthASCIIBytes(
        _ bytes: UnsafePointer<UInt8>,
        count: Int,
        attributes: CellAttributes,
        atRow row: Int,
        startCol: Int
    ) {
        guard count > 0 else { return }
        let physicalRow = physicalRow(for: row)
        materializePhysicalRowIfNeeded(physicalRow)
        let offset = physicalRow * cols + startCol
        initializeSingleWidthASCIIBytes(at: offset, bytes: bytes, count: count, attributes: attributes)
        clearNextRowWrapIfTouchingRightMargin(row: row, endExclusiveCol: startCol + count)
        if attributes.decProtected {
            physicalMayContainProtectedCells[physicalRow] = true
        }
        guard tracksPreciseRowEncodingHints else {
            markRowEncodingHintDirty(row)
            return
        }
        updateCompactDefaultHintIfPossible(
            row: row,
            startCol: startCol,
            scalarProvider: { UInt32(bytes[$0]) },
            count: count,
            attributes: attributes
        )
    }

    func writeSingleWidthDefaultASCIIBytes(
        _ bytes: UnsafePointer<UInt8>,
        count: Int,
        atRow row: Int,
        startCol: Int
    ) {
        guard count > 0 else { return }
        let physicalRow = physicalRow(for: row)
        let priorSparsePrefixCount = physicalSparsePrefixCounts[physicalRow]
        let canUseSparseFastPath = startCol == 0 && isPhysicalRowBlank(physicalRow)
        let canExtendSparseFastPath = priorSparsePrefixCount > 0 && startCol == priorSparsePrefixCount

        if canUseSparseFastPath || canExtendSparseFastPath {
            let offset = physicalRow * cols + startCol
            initializeDefaultASCIIBytes(at: offset, bytes: bytes, count: count)
            physicalBlankRows[physicalRow] = false
            physicalSparsePrefixCounts[physicalRow] = startCol + count
            appendCompactDefaultCellsToSparseRowHint(
                physicalRow: physicalRow,
                rowWasBlank: canUseSparseFastPath,
                endColumn: startCol + count
            )
            clearNextRowWrapIfTouchingRightMargin(row: row, endExclusiveCol: startCol + count)
            return
        }

        materializePhysicalRowIfNeeded(physicalRow)
        let offset = physicalRow * cols + startCol
        initializeDefaultASCIIBytes(at: offset, bytes: bytes, count: count)
        clearNextRowWrapIfTouchingRightMargin(row: row, endExclusiveCol: startCol + count)

        switch rowEncodingHintStates[physicalRow] {
        case .dirty:
            physicalBlankRows[physicalRow] = false
        case .blankDefault:
            physicalBlankRows[physicalRow] = false
            rowEncodingHintStates[physicalRow] = .compactDefault(serializedCount: startCol + count)
        case .compactDefault(let serializedCount):
            physicalBlankRows[physicalRow] = false
            rowEncodingHintStates[physicalRow] = .compactDefault(
                serializedCount: max(serializedCount, startCol + count)
            )
        }
    }

    func writeSingleWidthDefaultASCIIBytesWithoutSpaces(
        _ bytes: UnsafePointer<UInt8>,
        count: Int,
        atRow row: Int,
        startCol: Int
    ) {
        writeSingleWidthDefaultASCIIBytes(bytes, count: count, atRow: row, startCol: startCol)
    }

    func writeRepeatedSingleWidthASCIIByte(
        _ byte: UInt8,
        count: Int,
        attributes: CellAttributes,
        atRow row: Int,
        startCol: Int
    ) {
        guard count > 0 else { return }
        if attributes == .default {
            writeRepeatedSingleWidthDefaultASCIIByte(byte, count: count, atRow: row, startCol: startCol)
            return
        }

        let physicalRow = physicalRow(for: row)
        materializePhysicalRowIfNeeded(physicalRow)
        let offset = physicalRow * cols + startCol
        let cell = Cell(
            codepoint: UInt32(byte),
            attributes: attributes,
            width: 1,
            isWideContinuation: false
        )
        fillCells(cell, count: count, at: offset)
        clearNextRowWrapIfTouchingRightMargin(row: row, endExclusiveCol: startCol + count)
        if attributes.decProtected {
            physicalMayContainProtectedCells[physicalRow] = true
        }
        guard tracksPreciseRowEncodingHints else {
            markRowEncodingHintDirty(row)
            return
        }
        updateCompactDefaultHintIfPossible(
            row: row,
            startCol: startCol,
            scalarProvider: { _ in UInt32(byte) },
            count: count,
            attributes: attributes
        )
    }

    func writeRepeatedSingleWidthDefaultASCIIByte(
        _ byte: UInt8,
        count: Int,
        atRow row: Int,
        startCol: Int
    ) {
        guard count > 0 else { return }
        let physicalRow = physicalRow(for: row)
        let priorSparsePrefixCount = physicalSparsePrefixCounts[physicalRow]
        let canUseSparseFastPath = startCol == 0 && isPhysicalRowBlank(physicalRow)
        let canExtendSparseFastPath = priorSparsePrefixCount > 0 && startCol == priorSparsePrefixCount
        let cell = Self.defaultASCIIByteCells[Int(byte)]

        if canUseSparseFastPath || canExtendSparseFastPath {
            let offset = physicalRow * cols + startCol
            fillCells(cell, count: count, at: offset)
            physicalBlankRows[physicalRow] = false
            physicalSparsePrefixCounts[physicalRow] = startCol + count
            appendCompactDefaultCellsToSparseRowHint(
                physicalRow: physicalRow,
                rowWasBlank: canUseSparseFastPath,
                endColumn: startCol + count
            )
            clearNextRowWrapIfTouchingRightMargin(row: row, endExclusiveCol: startCol + count)
            return
        }

        materializePhysicalRowIfNeeded(physicalRow)
        let offset = physicalRow * cols + startCol
        fillCells(cell, count: count, at: offset)
        clearNextRowWrapIfTouchingRightMargin(row: row, endExclusiveCol: startCol + count)

        switch rowEncodingHintStates[physicalRow] {
        case .dirty:
            physicalBlankRows[physicalRow] = false
        case .blankDefault:
            physicalBlankRows[physicalRow] = false
            rowEncodingHintStates[physicalRow] = .compactDefault(serializedCount: startCol + count)
        case .compactDefault(let serializedCount):
            physicalBlankRows[physicalRow] = false
            rowEncodingHintStates[physicalRow] = .compactDefault(
                serializedCount: max(serializedCount, startCol + count)
            )
        }
    }

    func writeDoubleWidthCells(
        _ codepoints: UnsafePointer<UInt32>,
        count: Int,
        attributes: CellAttributes,
        atRow row: Int,
        startCol: Int
    ) {
        guard count > 0 else { return }
        let physicalRow = physicalRow(for: row)
        materializePhysicalRowIfNeeded(physicalRow)
        let offset = physicalRow * cols + startCol
        initializeDoubleWidthCells(at: offset, codepoints: codepoints, count: count, attributes: attributes)
        clearNextRowWrapIfTouchingRightMargin(row: row, endExclusiveCol: startCol + count * 2)
        if attributes.decProtected {
            physicalMayContainProtectedCells[physicalRow] = true
        }
        markRowEncodingHintDirty(row)
    }

    func writeDoubleWidthDefaultCells(
        _ codepoints: UnsafePointer<UInt32>,
        count: Int,
        atRow row: Int,
        startCol: Int
    ) {
        guard count > 0 else { return }
        let physicalRow = physicalRow(for: row)
        let writtenCellCount = count * 2
        let rowWasBlank = physicalBlankRows[physicalRow]
        let priorSparsePrefixCount = physicalSparsePrefixCounts[physicalRow]
        let canUseSparseFastPath = startCol == 0 && rowWasBlank
        let canExtendSparseFastPath = priorSparsePrefixCount > 0 && startCol == priorSparsePrefixCount
        if !(canUseSparseFastPath || canExtendSparseFastPath) {
            materializePhysicalRowIfNeeded(physicalRow)
        }
        let offset = physicalRow * cols + startCol
        cells.withUnsafeMutableBufferPointer { cellBuffer in
            guard let destination = cellBuffer.baseAddress?.advanced(by: offset) else { return }
            Self.writeDoubleWidthDefaultCells(into: destination, from: codepoints, count: count)
        }
        physicalBlankRows[physicalRow] = false
        if canUseSparseFastPath || canExtendSparseFastPath {
            physicalSparsePrefixCounts[physicalRow] = startCol + writtenCellCount
        } else {
            physicalSparsePrefixCounts[physicalRow] = 0
        }
        clearNextRowWrapIfTouchingRightMargin(row: row, endExclusiveCol: startCol + writtenCellCount)
        rowEncodingHintStates[physicalRow] = .dirty
    }

    @inline(__always)
    func writeFullRowDoubleWidthDefaultCellsAtRowStart(
        _ codepoints: UnsafePointer<UInt32>,
        atRow row: Int
    ) {
        let fullRowCount = cols / 2
        guard fullRowCount > 0 else { return }
        let physicalRow = physicalRow(for: row)
        if !physicalBlankRows[physicalRow] {
            writeDoubleWidthDefaultCells(codepoints, count: fullRowCount, atRow: row, startCol: 0)
            return
        }

        let offset = physicalRow * cols
        let writtenCellCount = fullRowCount * 2
        cells.withUnsafeMutableBufferPointer { cellBuffer in
            guard let destination = cellBuffer.baseAddress?.advanced(by: offset) else { return }
            Self.writeDoubleWidthDefaultCells(into: destination, from: codepoints, count: fullRowCount)
        }
        physicalBlankRows[physicalRow] = false
        physicalSparsePrefixCounts[physicalRow] = writtenCellCount
        clearNextRowWrapIfTouchingRightMargin(row: row, endExclusiveCol: writtenCellCount)
        rowEncodingHintStates[physicalRow] = .dirty
    }

    @inline(__always)
    private func clearNextRowWrapIfTouchingRightMargin(row: Int, endExclusiveCol: Int) {
        if endExclusiveCol >= cols, row + 1 < rows {
            physicalWrappedFlags[physicalRow(for: row + 1)] = false
        }
    }


    // MARK: - Wrap Flag

    /// Mark a row as a soft-wrapped continuation of the previous row.
    func setWrapped(_ row: Int, _ wrapped: Bool) {
        guard row >= 0, row < rows else { return }
        let physicalRow = physicalRow(for: row)
        guard physicalWrappedFlags[physicalRow] != wrapped else { return }
        physicalWrappedFlags[physicalRow] = wrapped
    }

    /// Check if a row is soft-wrapped.
    func isWrapped(_ row: Int) -> Bool {
        let dimensions = readableDimensions()
        guard row >= 0, row < dimensions.rows,
              let physicalRow = readablePhysicalRow(for: row, readableRowCount: dimensions.rows) else { return false }
        return physicalWrappedFlags[physicalRow]
    }

    func lineAttribute(at row: Int) -> TerminalLineAttribute {
        let dimensions = readableDimensions()
        guard row >= 0, row < dimensions.rows,
              let physicalRow = readablePhysicalRow(for: row, readableRowCount: dimensions.rows) else { return .singleWidth }
        return physicalLineAttributes[physicalRow]
    }

    var hasOnlySingleWidthLines: Bool {
        nonSingleWidthLineCount == 0
    }

    func setLineAttribute(_ attribute: TerminalLineAttribute, at row: Int) {
        guard row >= 0, row < rows else { return }
        let physicalRow = physicalRow(for: row)
        let previous = physicalLineAttributes[physicalRow]
        guard previous != attribute else { return }
        if previous.isDoubleWidth && !attribute.isDoubleWidth {
            nonSingleWidthLineCount -= 1
        } else if !previous.isDoubleWidth && attribute.isDoubleWidth {
            nonSingleWidthLineCount += 1
        }
        physicalLineAttributes[physicalRow] = attribute
    }

    // MARK: - Line Operations

    /// Clear a range of cells in a row to empty.
    func clearCells(row: Int, fromCol: Int, toCol: Int) {
        guard row >= 0, row < rows else { return }
        let start = max(0, fromCol)
        let end = min(cols, toCol + 1)
        guard start < end else { return }

        let physicalRow = physicalRow(for: row)
        if start == 0 {
            physicalWrappedFlags[physicalRow] = false
        }
        if end == cols, row + 1 < rows {
            setWrapped(row + 1, false)
        }
        if start == 0, end == cols {
            setPhysicalRowBlank(physicalRow)
            if tracksPreciseRowEncodingHints {
                rowEncodingHintStates[physicalRow] = .blankDefault
            }
            return
        }

        materializeRowIfNeeded(row)
        let offset = rowBaseOffset(for: row) + start
        fillCells(.empty, count: end - start, at: offset)
        guard tracksPreciseRowEncodingHints else { return }
        markRowEncodingHintDirty(row)
    }

    /// Clear entire row.
    func clearRow(_ row: Int) {
        guard row >= 0, row < rows else { return }
        clearPhysicalRow(physicalRow(for: row))
    }

    /// Clear entire grid.
    func clearAll() {
        cells = Array(repeating: Cell.empty, count: rows * cols)
        rowEncodingHintStates = Array(repeating: .blankDefault, count: rows)
        rowOrder.removeAll(keepingCapacity: true)
        hasRowPermutation = false
        rowOrderHead = 0
        physicalWrappedFlags = Array(repeating: false, count: rows)
        physicalLineAttributes = Array(repeating: .singleWidth, count: rows)
        nonSingleWidthLineCount = 0
        physicalMayContainProtectedCells = Array(repeating: false, count: rows)
        physicalBlankRows = Array(repeating: true, count: rows)
        physicalSparsePrefixCounts = Array(repeating: 0, count: rows)
        debugAssertInternalInvariants()
    }

    // MARK: - Scrolling

    /// Scroll the scroll region up by `count` lines.
    /// Top lines are removed, bottom lines filled with empty cells.
    func scrollUp(count: Int = 1) {
        guard count > 0 else { return }
        let top = scrollTop
        let bottom = scrollBottom
        let regionHeight = bottom - top + 1

        if count >= regionHeight {
            for row in top...bottom {
                clearRow(row)
            }
            if bottom < rows - 1 {
                setWrapped(bottom + 1, false)
            }
            return
        }

        if count == 1 {
            ensureRowOrderMaterialized()
            if top == 0 && bottom == rows - 1 {
                let clearedPhysicalRow = rowOrder[rowOrderHead]
                rowOrderHead += 1
                if rowOrderHead == rows {
                    rowOrderHead = 0
                }
                clearPhysicalRow(clearedPhysicalRow)
            } else {
                rotateRowOrder(in: top...bottom, leftBy: 1)
                hasRowPermutation = true
                clearPhysicalRow(physicalRow(for: bottom))
                if top > 0 {
                    setWrapped(top, false)
                }
                if bottom < rows - 1 {
                    setWrapped(bottom + 1, false)
                }
            }
            hasRowPermutation = true
            debugAssertInternalInvariants()
            return
        }

        if top == 0 && bottom == rows - 1 {
            ensureRowOrderMaterialized()
            rowOrderHead = (rowOrderHead + count) % rows
            hasRowPermutation = true
            var rowOrderIndex = rowOrderHead - count
            if rowOrderIndex < 0 {
                rowOrderIndex += rows
            }
            for _ in 0..<count {
                clearPhysicalRow(rowOrder[rowOrderIndex])
                rowOrderIndex += 1
                if rowOrderIndex == rows {
                    rowOrderIndex = 0
                }
            }
            debugAssertInternalInvariants()
            return
        }

        ensureRowOrderMaterialized()
        rotateRowOrder(in: top...bottom, leftBy: count)
        hasRowPermutation = true

        // Clear newly exposed lines at bottom
        for row in (bottom - count + 1)...bottom {
            clearPhysicalRow(physicalRow(for: row))
        }
        if top > 0 {
            setWrapped(top, false)
        }
        if bottom < rows - 1 {
            setWrapped(bottom + 1, false)
        }
        debugAssertInternalInvariants()
    }

    /// Scroll the scroll region down by `count` lines.
    /// Bottom lines are removed, top lines filled with empty cells.
    func scrollDown(count: Int = 1) {
        guard count > 0 else { return }
        let top = scrollTop
        let bottom = scrollBottom
        let regionHeight = bottom - top + 1

        if count >= regionHeight {
            for row in top...bottom {
                clearRow(row)
            }
            if bottom < rows - 1 {
                setWrapped(bottom + 1, false)
            }
            return
        }

        if top == 0 && bottom == rows - 1 {
            ensureRowOrderMaterialized()
            var rowOrderIndex = rowOrderHead - count
            if rowOrderIndex < 0 {
                rowOrderIndex += rows
            }
            rowOrderHead -= count
            if rowOrderHead < 0 {
                rowOrderHead += rows
            }
            hasRowPermutation = true
            for _ in 0..<count {
                clearPhysicalRow(rowOrder[rowOrderIndex])
                rowOrderIndex += 1
                if rowOrderIndex == rows {
                    rowOrderIndex = 0
                }
            }
            if count < rows {
                setWrapped(count, false)
            }
            debugAssertInternalInvariants()
            return
        }

        ensureRowOrderMaterialized()
        rotateRowOrder(in: top...bottom, rightBy: count)
        hasRowPermutation = true

        // Clear newly exposed lines at top
        for row in top..<(top + count) {
            clearPhysicalRow(physicalRow(for: row))
        }
        if top + count <= bottom {
            setWrapped(top + count, false)
        }
        if bottom < rows - 1 {
            setWrapped(bottom + 1, false)
        }
        debugAssertInternalInvariants()
    }

    @inline(__always)
    func scrollUpOneFullScreenForAlternateScreen() {
        ensureRowOrderMaterialized()
        let clearedPhysicalRow = rowOrder[rowOrderHead]
        rowOrderHead += 1
        if rowOrderHead == rows {
            rowOrderHead = 0
        }
        clearPhysicalRow(clearedPhysicalRow)
        hasRowPermutation = true
        debugAssertInternalInvariants()
    }

    /// A row that was trimmed from the grid during resize.
    struct TrimmedRow {
        let cells: [Cell]
        let isWrapped: Bool
    }

    /// Result of a resize operation.
    struct ResizeResult {
        let cursorRow: Int
        let cursorCol: Int
        let cursorPendingWrap: Bool
        let savedCursorRow: Int?
        let savedCursorCol: Int?
        /// Rows that were pushed off the top of the grid.
        /// These should be saved to scrollback to prevent data loss.
        let trimmedRows: [TrimmedRow]
        /// Number of leading entries in `trimmedRows` that originated from
        /// `leadingScrolledPrefix` (already stored in scrollback before this resize).
        let leadingTrimmedRowCount: Int
        /// Number of rows pulled back from scrollback into the top of the grid.
        let pulledScrollbackRowCount: Int

        var viewportTrimmedRowCount: Int {
            max(0, trimmedRows.count - leadingTrimmedRowCount)
        }

        init(
            cursorRow: Int,
            cursorCol: Int,
            cursorPendingWrap: Bool = false,
            savedCursorRow: Int? = nil,
            savedCursorCol: Int? = nil,
            trimmedRows: [TrimmedRow],
            leadingTrimmedRowCount: Int = 0,
            pulledScrollbackRowCount: Int = 0
        ) {
            self.cursorRow = cursorRow
            self.cursorCol = cursorCol
            self.cursorPendingWrap = cursorPendingWrap
            self.savedCursorRow = savedCursorRow
            self.savedCursorCol = savedCursorCol
            self.trimmedRows = trimmedRows
            self.leadingTrimmedRowCount = leadingTrimmedRowCount
            self.pulledScrollbackRowCount = pulledScrollbackRowCount
        }
    }

    private struct ReconstructedLogicalLine {
        var cells: [Cell]
        let hadWrittenContent: Bool
        let startsSoftWrapped: Bool
    }

    private struct WrappedLineSegment {
        let cells: [Cell]
        let logicalStart: Int
        let consumedCount: Int
    }

    private static func normalizePulledRowCells(_ rawCells: [Cell], toWidth targetCols: Int) -> [Cell] {
        guard targetCols > 0 else { return [] }
        if rawCells.count == targetCols {
            return rawCells
        }
        if rawCells.count < targetCols {
            var padded = rawCells
            padded.reserveCapacity(targetCols)
            padded.append(contentsOf: repeatElement(Cell.empty, count: targetCols - rawCells.count))
            return padded
        }
        var cropped = Array(rawCells.prefix(targetCols))
        if let last = cropped.last, last.width == 2 && !last.isWideContinuation {
            cropped[targetCols - 1] = .empty
        }
        return cropped
    }

    // MARK: - Resize without Re-wrap (Alternate Screen)

    /// Resize the grid as an absolute-addressed 2D canvas anchored at top-left (0, 0)
    /// without soft-wrap reflow or top-row trimming. Used for the alternate screen (?1049h)
    /// so full-width TUI borders never wrap and shift row indices upward.
    func resizeWithoutReflow(
        newRows: Int,
        newCols: Int,
        cursorRow: Int,
        cursorCol: Int,
        cursorPendingWrap: Bool = false
    ) -> ResizeResult {
        guard newRows > 0, newCols > 0 else {
            return ResizeResult(cursorRow: 0, cursorCol: 0, cursorPendingWrap: false, trimmedRows: [])
        }

        let dimensions = readableDimensions()
        let readableRowCount = min(rows, dimensions.rows)
        let copyRows = min(readableRowCount, newRows)
        let copyCols = min(cols, newCols)
        let preserveWrap = (newCols == cols)

        var newCells = Array(repeating: Cell.empty, count: newRows * newCols)
        var newWrapped = Array(repeating: false, count: newRows)
        var newLineAttributes = Array(repeating: TerminalLineAttribute.singleWidth, count: newRows)

        for r in 0..<copyRows {
            let sourceRow = materializedRowCells(r)
            let dstStart = r * newCols
            for c in 0..<copyCols {
                var cell = sourceRow[c]
                if !preserveWrap && cell.isWideWrapSpacer {
                    cell = Cell(
                        codepoint: 0x20,
                        attributes: cell.attributes,
                        width: 1,
                        isWideContinuation: false
                    )
                }
                newCells[dstStart + c] = cell
            }
            if newCols < cols && copyCols > 0 {
                let lastCell = newCells[dstStart + copyCols - 1]
                if lastCell.width == 2 && !lastCell.isWideContinuation {
                    newCells[dstStart + copyCols - 1] = .empty
                }
            }
            if copyCols > 0 && newCells[dstStart].isWideContinuation {
                newCells[dstStart] = .empty
            }
            newWrapped[r] = preserveWrap ? isWrapped(r) : false
            newLineAttributes[r] = lineAttribute(at: r)
        }

        self.rows = newRows
        self.cols = newCols
        self.cells = newCells
        self.emptyRowTemplate = Array(repeating: Cell.empty, count: newCols)
        self.rowEncodingHintStates = Array(repeating: .dirty, count: newRows)
        self.rowOrder.removeAll(keepingCapacity: true)
        self.hasRowPermutation = false
        self.rowOrderHead = 0
        self.setWrappedFlags(newWrapped)
        self.physicalLineAttributes = newLineAttributes
        self.nonSingleWidthLineCount = newLineAttributes.reduce(into: 0) { count, attribute in
            if attribute.isDoubleWidth {
                count += 1
            }
        }
        self.physicalMayContainProtectedCells = stride(from: 0, to: newCells.count, by: newCols).map { start in
            newCells[start..<(start + newCols)].contains { $0.attributes.decProtected }
        }
        self.physicalBlankRows = stride(from: 0, to: newCells.count, by: newCols).map { start in
            newCells[start..<(start + newCols)].allSatisfy { cell in
                cell.codepoint == Cell.empty.codepoint &&
                cell.attributes == .default &&
                cell.width == Cell.empty.width &&
                !cell.isWideContinuation
            }
        }
        self.physicalSparsePrefixCounts = Array(repeating: 0, count: newRows)
        self.scrollTop = 0
        self.scrollBottom = newRows - 1

        let clampedRow = max(0, min(newRows - 1, cursorRow))
        let clampedCol = max(0, min(newCols - 1, cursorCol))
        debugAssertInternalInvariants()
        return ResizeResult(
            cursorRow: clampedRow,
            cursorCol: clampedCol,
            cursorPendingWrap: cursorPendingWrap && preserveWrap && clampedCol == newCols - 1,
            trimmedRows: []
        )
    }

    // MARK: - Resize with Re-wrap

    /// Resize the grid with intelligent line re-wrapping.
    /// Returns the new cursor position and any rows trimmed from the top
    /// (which the caller should save to scrollback).
    func resize(
        newRows: Int,
        newCols: Int,
        cursorRow: Int,
        cursorCol: Int,
        cursorPendingWrap: Bool = false,
        leadingScrolledPrefix: [Cell] = [],
        leadingPrefixFromResizeTrim: Bool = false,
        savedCursor: (row: Int, col: Int)? = nil,
        pullScrollbackRows: ((Int) -> [TrimmedRow])? = nil
    ) -> ResizeResult {
        guard newRows > 0, newCols > 0 else {
            return ResizeResult(cursorRow: 0, cursorCol: 0, cursorPendingWrap: false, trimmedRows: [])
        }
        if newCols == cols && leadingScrolledPrefix.isEmpty {
            // Column count unchanged — simple row adjustment
            return resizeRowsOnly(
                newRows: newRows,
                cursorRow: cursorRow,
                cursorCol: cursorCol,
                cursorPendingWrap: cursorPendingWrap,
                savedCursor: savedCursor,
                pullScrollbackRows: pullScrollbackRows
            )
        }

        // 1. Reconstruct logical lines and exact logical cursor coordinates in one pass.
        let collected = collectLogicalLinesAndCursor(
            cursorRow: cursorRow,
            cursorCol: cursorCol,
            cursorPendingWrap: cursorPendingWrap,
            leadingScrolledPrefix: leadingScrolledPrefix,
            savedCursor: savedCursor
        )
        let logicalLines = collected.lines
        let cursorLogicalIdx = collected.cursorLineIndex
        let cursorLogicalCol = collected.cursorColumnOffset
        let savedLogicalIdx = collected.savedCursorLineIndex
        let savedLogicalCol = collected.savedCursorColumnOffset
        let leadingPrefixCellCount = collected.leadingPrefixCellCount

        // 2. Re-wrap logical lines at new column width while preserving wide-character pairs.
        //    Segments of line 0 that came entirely from `leadingScrolledPrefix` were already in
        //    scrollback before this resize and must return directly to scrollback rather than
        //    invading the live viewport or consuming blank rows below an inline TUI prompt box.
        var leadingTrimmedRows = [TrimmedRow]()
        var newCells = [Cell]()
        var newWrapped = [Bool]()
        var newLineAttributes = [TerminalLineAttribute]()
        var newCursorRow = 0
        var newCursorCol = 0
        var newCursorPendingWrap = false
        var newSavedCursorRow: Int? = savedCursor != nil ? 0 : nil
        var newSavedCursorCol: Int? = savedCursor != nil ? 0 : nil

        for (lineIdx, logicalLine) in logicalLines.enumerated() {
            let wrappedSegments = wrapLogicalLineSegments(logicalLine.cells, cols: newCols)
            var gridStartSegmentIndex = 0
            if lineIdx == 0, leadingPrefixCellCount > 0, wrappedSegments.count > 1 {
                while gridStartSegmentIndex < wrappedSegments.count - 1 {
                    let seg = wrappedSegments[gridStartSegmentIndex]
                    guard seg.logicalStart + seg.consumedCount <= leadingPrefixCellCount else { break }
                    var trimmedCells = seg.cells
                    if trimmedCells.count < newCols {
                        trimmedCells.append(contentsOf: repeatElement(Cell.empty, count: newCols - trimmedCells.count))
                    }
                    let isSegWrapped = gridStartSegmentIndex == 0 ? logicalLine.startsSoftWrapped : true
                    leadingTrimmedRows.append(TrimmedRow(cells: trimmedCells, isWrapped: isSegWrapped))
                    gridStartSegmentIndex += 1
                }
            }

            let firstSegmentGridRow = newCells.count / newCols

            for segIdx in gridStartSegmentIndex..<wrappedSegments.count {
                let segment = wrappedSegments[segIdx]
                newCells.append(contentsOf: segment.cells)
                if segment.cells.count < newCols {
                    newCells.append(contentsOf:
                        repeatElement(Cell.empty, count: newCols - segment.cells.count))
                }
                let rowIsWrapped = segIdx == 0 ? logicalLine.startsSoftWrapped : true
                newWrapped.append(rowIsWrapped)
                newLineAttributes.append(.singleWidth)
            }

            if lineIdx == cursorLogicalIdx {
                let lastSegmentIndex = max(gridStartSegmentIndex, wrappedSegments.count - 1)
                let lastSegmentGridRow = firstSegmentGridRow + (lastSegmentIndex - gridStartSegmentIndex)
                if cursorLogicalCol < logicalLine.cells.count {
                    var matchedIndex = lastSegmentIndex
                    for segIdx in gridStartSegmentIndex..<wrappedSegments.count {
                        let segment = wrappedSegments[segIdx]
                        if cursorLogicalCol < segment.logicalStart + segment.consumedCount {
                            matchedIndex = segIdx
                            break
                        }
                    }
                    let matchedSegment = wrappedSegments[matchedIndex]
                    newCursorRow = firstSegmentGridRow + (matchedIndex - gridStartSegmentIndex)
                    newCursorCol = min(newCols - 1, max(0, cursorLogicalCol - matchedSegment.logicalStart))
                    newCursorPendingWrap = false
                } else {
                    let lastSegment = wrappedSegments[lastSegmentIndex]
                    let extraCols = max(0, cursorLogicalCol - lastSegment.logicalStart)
                    if !logicalLine.hadWrittenContent {
                        newCursorRow = lastSegmentGridRow
                        newCursorCol = min(extraCols, newCols - 1)
                        newCursorPendingWrap = false
                    } else if extraCols < newCols {
                        newCursorRow = lastSegmentGridRow
                        newCursorCol = extraCols
                        newCursorPendingWrap = false
                    } else if extraCols % newCols == 0 {
                        let extraBlankRows = (extraCols / newCols) - 1
                        if extraBlankRows > 0 {
                            newCells.append(contentsOf: repeatElement(Cell.empty, count: extraBlankRows * newCols))
                            newWrapped.append(contentsOf: repeatElement(true, count: extraBlankRows))
                            newLineAttributes.append(contentsOf: repeatElement(.singleWidth, count: extraBlankRows))
                        }
                        newCursorRow = lastSegmentGridRow + extraBlankRows
                        newCursorCol = newCols - 1
                        newCursorPendingWrap = true
                    } else {
                        let extraBlankRows = extraCols / newCols
                        if extraBlankRows > 0 {
                            newCells.append(contentsOf: repeatElement(Cell.empty, count: extraBlankRows * newCols))
                            newWrapped.append(contentsOf: repeatElement(true, count: extraBlankRows))
                            newLineAttributes.append(contentsOf: repeatElement(.singleWidth, count: extraBlankRows))
                        }
                        newCursorRow = lastSegmentGridRow + extraBlankRows
                        newCursorCol = extraCols % newCols
                        newCursorPendingWrap = false
                    }
                }
            }

            if let savedLogicalIdx, let savedLogicalCol, lineIdx == savedLogicalIdx {
                let lastSegmentIndex = max(gridStartSegmentIndex, wrappedSegments.count - 1)
                let lastSegmentGridRow = firstSegmentGridRow + (lastSegmentIndex - gridStartSegmentIndex)
                if savedLogicalCol < logicalLine.cells.count {
                    var matchedIndex = lastSegmentIndex
                    for segIdx in gridStartSegmentIndex..<wrappedSegments.count {
                        let segment = wrappedSegments[segIdx]
                        if savedLogicalCol < segment.logicalStart + segment.consumedCount {
                            matchedIndex = segIdx
                            break
                        }
                    }
                    let matchedSegment = wrappedSegments[matchedIndex]
                    newSavedCursorRow = firstSegmentGridRow + (matchedIndex - gridStartSegmentIndex)
                    newSavedCursorCol = min(newCols - 1, max(0, savedLogicalCol - matchedSegment.logicalStart))
                } else {
                    let lastSegment = wrappedSegments[lastSegmentIndex]
                    let extraCols = max(0, savedLogicalCol - lastSegment.logicalStart)
                    newSavedCursorRow = lastSegmentGridRow
                    newSavedCursorCol = min(extraCols, newCols - 1)
                }
            }
        }

        // 4. Trim or pad to newRows
        var totalRows = newCells.count / newCols
        var pulledScrollbackRowCount = 0

        // When a wider viewport introduced trailing padding rows below the
        // cursor, consume those rows first on shrink before pushing actual
        // terminal content into scrollback.
        while totalRows > newRows,
              totalRows - 1 > newCursorRow,
              !newWrapped.isEmpty {
            let lastRowIndex = totalRows - 1
            let start = lastRowIndex * newCols
            let rowCells = newCells[start..<(start + newCols)]
            let isBlankPaddingRow = !newWrapped[lastRowIndex] && rowCells.allSatisfy { cell in
                cell.codepoint == Cell.empty.codepoint &&
                cell.attributes == Cell.empty.attributes &&
                cell.width == Cell.empty.width &&
                cell.isWideContinuation == Cell.empty.isWideContinuation
            }
            guard isBlankPaddingRow else { break }
            newCells.removeLast(newCols)
            newWrapped.removeLast()
            newLineAttributes.removeLast()
            totalRows -= 1
        }

        if totalRows < newRows {
            // Restore rows that were trimmed into scrollback by a preceding shrink
            // before padding blank rows at the bottom, preserving chronological order:
            // [earlier scrollback] -> [leadingTrimmedRows] -> [newCells].
            if leadingPrefixFromResizeTrim && !leadingTrimmedRows.isEmpty {
                let restoreCount = min(newRows - totalRows, leadingTrimmedRows.count)
                let sliceStart = leadingTrimmedRows.count - restoreCount
                let restored = Array(leadingTrimmedRows[sliceStart..<leadingTrimmedRows.count])
                leadingTrimmedRows.removeLast(restoreCount)

                var prefixCells: [Cell] = []
                prefixCells.reserveCapacity(restoreCount * newCols)
                var prefixWrapped: [Bool] = []
                prefixWrapped.reserveCapacity(restoreCount)
                for row in restored {
                    prefixCells.append(contentsOf: Self.normalizePulledRowCells(row.cells, toWidth: newCols))
                    prefixWrapped.append(row.isWrapped)
                }
                newCells.insert(contentsOf: prefixCells, at: 0)
                newWrapped.insert(contentsOf: prefixWrapped, at: 0)
                newLineAttributes.insert(contentsOf: repeatElement(.singleWidth, count: restoreCount), at: 0)
                totalRows += restoreCount
                newCursorRow += restoreCount
                if let savedRow = newSavedCursorRow {
                    newSavedCursorRow = savedRow + restoreCount
                }
            }

            if totalRows < newRows && leadingTrimmedRows.isEmpty, let pullScrollbackRows {
                let pulled = pullScrollbackRows(newRows - totalRows)
                if !pulled.isEmpty {
                    pulledScrollbackRowCount = pulled.count
                    var prefixCells: [Cell] = []
                    prefixCells.reserveCapacity(pulled.count * newCols)
                    var prefixWrapped: [Bool] = []
                    prefixWrapped.reserveCapacity(pulled.count)
                    for row in pulled {
                        prefixCells.append(contentsOf: Self.normalizePulledRowCells(row.cells, toWidth: newCols))
                        prefixWrapped.append(row.isWrapped)
                    }
                    newCells.insert(contentsOf: prefixCells, at: 0)
                    newWrapped.insert(contentsOf: prefixWrapped, at: 0)
                    newLineAttributes.insert(contentsOf: repeatElement(.singleWidth, count: pulled.count), at: 0)
                    totalRows += pulled.count
                    newCursorRow += pulled.count
                    if let savedRow = newSavedCursorRow {
                        newSavedCursorRow = savedRow + pulled.count
                    }
                }
            }
        }

        let leadingTrimmedRowCount = leadingTrimmedRows.count
        var trimmedRows: [TrimmedRow] = leadingTrimmedRows

        if totalRows > newRows {
            // Capture excess rows from the top before discarding
            let excessRows = totalRows - newRows
            for i in 0..<excessRows {
                let start = i * newCols
                let rowCells = Array(newCells[start..<(start + newCols)])
                trimmedRows.append(TrimmedRow(cells: rowCells, isWrapped: newWrapped[i]))
            }
            newCells.removeFirst(excessRows * newCols)
            newWrapped.removeFirst(excessRows)
            newLineAttributes.removeFirst(excessRows)
            newCursorRow -= excessRows
            if let savedRow = newSavedCursorRow {
                newSavedCursorRow = savedRow - excessRows
            }
        } else if totalRows < newRows {
            let padRows = newRows - totalRows
            newCells.append(contentsOf:
                Array(repeating: Cell.empty, count: padRows * newCols))
            newWrapped.append(contentsOf:
                Array(repeating: false, count: padRows))
            newLineAttributes.append(contentsOf:
                Array(repeating: .singleWidth, count: padRows))
        }

        self.rows = newRows
        self.cols = newCols
        self.cells = newCells
        self.emptyRowTemplate = Array(repeating: Cell.empty, count: newCols)
        self.rowEncodingHintStates = Array(repeating: .dirty, count: newRows)
        self.rowOrder.removeAll(keepingCapacity: true)
        self.hasRowPermutation = false
        self.rowOrderHead = 0
        self.setWrappedFlags(newWrapped)
        self.physicalLineAttributes = newLineAttributes
        self.nonSingleWidthLineCount = newLineAttributes.reduce(into: 0) { count, attribute in
            if attribute.isDoubleWidth {
                count += 1
            }
        }
        self.physicalMayContainProtectedCells = stride(from: 0, to: newCells.count, by: newCols).map { start in
            newCells[start..<(start + newCols)].contains { $0.attributes.decProtected }
        }
        self.physicalBlankRows = stride(from: 0, to: newCells.count, by: newCols).map { start in
            newCells[start..<(start + newCols)].allSatisfy { cell in
                cell.codepoint == Cell.empty.codepoint &&
                cell.attributes == .default &&
                cell.width == Cell.empty.width &&
                !cell.isWideContinuation
            }
        }
        self.physicalSparsePrefixCounts = Array(repeating: 0, count: newRows)
        self.scrollTop = 0
        self.scrollBottom = newRows - 1

        let clampedRow = max(0, min(newRows - 1, newCursorRow))
        let clampedCol = max(0, min(newCols - 1, newCursorCol))
        let clampedSavedRow = newSavedCursorRow.map { max(0, min(newRows - 1, $0)) }
        let clampedSavedCol = newSavedCursorCol.map { max(0, min(newCols - 1, $0)) }
        debugAssertInternalInvariants()
        return ResizeResult(
            cursorRow: clampedRow,
            cursorCol: clampedCol,
            cursorPendingWrap: newCursorPendingWrap && clampedCol == newCols - 1,
            savedCursorRow: clampedSavedRow,
            savedCursorCol: clampedSavedCol,
            trimmedRows: trimmedRows,
            leadingTrimmedRowCount: leadingTrimmedRowCount,
            pulledScrollbackRowCount: pulledScrollbackRowCount
        )
    }

    /// Simple row-only resize (column count unchanged).
    private func resizeRowsOnly(
        newRows: Int,
        cursorRow: Int,
        cursorCol: Int,
        cursorPendingWrap: Bool = false,
        savedCursor: (row: Int, col: Int)? = nil,
        pullScrollbackRows: ((Int) -> [TrimmedRow])? = nil
    ) -> ResizeResult {
        let dimensions = readableDimensions()
        let readableRowCount = min(rows, dimensions.rows)
        var newCursorRow = cursorRow
        var newSavedCursorRow = savedCursor?.row
        var trimmedRows: [TrimmedRow] = []
        var pulledScrollbackRowCount = 0
        var logicalRows = (0..<readableRowCount).map { row -> [Cell] in
            let rowSnapshot = Array(rowCells(row))
            if rowSnapshot.count == cols {
                return rowSnapshot
            }
            if rowSnapshot.count > cols {
                return Array(rowSnapshot.prefix(cols))
            }
            return rowSnapshot + Array(repeating: Cell.empty, count: cols - rowSnapshot.count)
        }
        var wrappedFlags = wrappedFlagsArray(startingAt: 0, count: readableRowCount)
        var lineAttributes = (0..<readableRowCount).map(lineAttribute(at:))

        if readableRowCount < rows {
            let unreadableRows = rows - readableRowCount
            logicalRows.append(contentsOf:
                Array(repeating: Array(repeating: Cell.empty, count: cols), count: unreadableRows))
            wrappedFlags.append(contentsOf: Array(repeating: false, count: unreadableRows))
            lineAttributes.append(contentsOf: Array(repeating: .singleWidth, count: unreadableRows))
        }

        if newRows < rows {
            // Shrinking: if cursor is below new bottom, scroll content up
            if cursorRow >= newRows {
                let scrollAmount = cursorRow - newRows + 1
                // Capture rows being scrolled out
                for i in 0..<scrollAmount {
                    trimmedRows.append(TrimmedRow(cells: logicalRows[i], isWrapped: wrappedFlags[i]))
                }
                let existingRows = Array(logicalRows[scrollAmount..<rows])
                let paddingRows = Array(
                    repeating: Array(repeating: Cell.empty, count: cols),
                    count: scrollAmount
                )
                logicalRows = existingRows + paddingRows
                wrappedFlags = Array(wrappedFlags[scrollAmount..<rows]) + Array(repeating: false, count: scrollAmount)
                lineAttributes = Array(lineAttributes[scrollAmount..<rows]) + Array(repeating: .singleWidth, count: scrollAmount)
                newCursorRow -= scrollAmount
                if let savedRow = newSavedCursorRow {
                    newSavedCursorRow = savedRow - scrollAmount
                }
            }
            // Trim to newRows
            logicalRows = Array(logicalRows.prefix(newRows))
            wrappedFlags = Array(wrappedFlags.prefix(newRows))
            lineAttributes = Array(lineAttributes.prefix(newRows))
        } else if newRows > rows {
            // Growing: restore resize-trimmed scrollback rows first, then pad empty rows at bottom.
            var remainingPad = newRows - rows
            if let pullScrollbackRows {
                let pulled = pullScrollbackRows(remainingPad)
                if !pulled.isEmpty {
                    pulledScrollbackRowCount = pulled.count
                    let normalizedRows = pulled.map { Self.normalizePulledRowCells($0.cells, toWidth: cols) }
                    let pulledWrapped = pulled.map(\.isWrapped)
                    logicalRows.insert(contentsOf: normalizedRows, at: 0)
                    wrappedFlags.insert(contentsOf: pulledWrapped, at: 0)
                    lineAttributes.insert(contentsOf: repeatElement(.singleWidth, count: pulled.count), at: 0)
                    newCursorRow += pulled.count
                    if let savedRow = newSavedCursorRow {
                        newSavedCursorRow = savedRow + pulled.count
                    }
                    remainingPad -= pulled.count
                }
            }
            if remainingPad > 0 {
                logicalRows.append(contentsOf:
                    Array(repeating: Array(repeating: Cell.empty, count: cols), count: remainingPad))
                wrappedFlags.append(contentsOf: Array(repeating: false, count: remainingPad))
                lineAttributes.append(contentsOf: Array(repeating: .singleWidth, count: remainingPad))
            }
        }

        cells = logicalRows.flatMap { $0 }
        emptyRowTemplate = Array(repeating: Cell.empty, count: cols)
        rowEncodingHintStates = Array(repeating: .dirty, count: newRows)
        rowOrder.removeAll(keepingCapacity: true)
        hasRowPermutation = false
        rowOrderHead = 0
        self.rows = newRows
        setWrappedFlags(wrappedFlags)
        physicalLineAttributes = lineAttributes
        nonSingleWidthLineCount = lineAttributes.reduce(into: 0) { count, attribute in
            if attribute.isDoubleWidth {
                count += 1
            }
        }
        physicalMayContainProtectedCells = logicalRows.map { row in
            row.contains { $0.attributes.decProtected }
        }
        physicalBlankRows = logicalRows.map { row in
            row.allSatisfy { cell in
                cell.codepoint == Cell.empty.codepoint &&
                cell.attributes == .default &&
                cell.width == Cell.empty.width &&
                !cell.isWideContinuation
            }
        }
        physicalSparsePrefixCounts = Array(repeating: 0, count: newRows)
        self.scrollTop = 0
        self.scrollBottom = newRows - 1

        debugAssertInternalInvariants()
        let clampedCol = cols > 0 ? max(0, min(cols - 1, cursorCol)) : 0
        let clampedSavedRow = newSavedCursorRow.map { max(0, min(newRows - 1, $0)) }
        let clampedSavedCol = savedCursor.map { cols > 0 ? max(0, min(cols - 1, $0.col)) : 0 }
        return ResizeResult(
            cursorRow: max(0, min(newRows - 1, newCursorRow)),
            cursorCol: clampedCol,
            cursorPendingWrap: cursorPendingWrap && cols > 0 && clampedCol == cols - 1,
            savedCursorRow: clampedSavedRow,
            savedCursorCol: clampedSavedCol,
            trimmedRows: trimmedRows,
            leadingTrimmedRowCount: 0,
            pulledScrollbackRowCount: pulledScrollbackRowCount
        )
    }

    private func materializedRowCells(_ row: Int) -> [Cell] {
        guard cols > 0 else { return [] }
        let slice = rowCells(row)
        if slice.count == cols {
            return Array(slice)
        }
        if slice.count > cols {
            return Array(slice.prefix(cols))
        }
        var full = Array(slice)
        full.reserveCapacity(cols)
        full.append(contentsOf: repeatElement(Cell.empty, count: cols - slice.count))
        return full
    }

    /// Reconstruct logical lines by joining soft-wrapped rows while preserving exact
    /// intermediate spaces, stripping wide-wrap spacers, and tracking the cursor's
    /// exact logical column offset.
    private func collectLogicalLinesAndCursor(
        cursorRow: Int,
        cursorCol: Int,
        cursorPendingWrap: Bool,
        leadingScrolledPrefix: [Cell],
        savedCursor: (row: Int, col: Int)? = nil
    ) -> (
        lines: [ReconstructedLogicalLine],
        cursorLineIndex: Int,
        cursorColumnOffset: Int,
        savedCursorLineIndex: Int?,
        savedCursorColumnOffset: Int?,
        leadingPrefixCellCount: Int
    ) {
        let dimensions = readableDimensions()
        let rowCount = min(rows, dimensions.rows)
        guard rowCount > 0, cols > 0 else {
            return (
                [ReconstructedLogicalLine(cells: [], hadWrittenContent: false, startsSoftWrapped: false)],
                0,
                0,
                savedCursor != nil ? 0 : nil,
                savedCursor != nil ? 0 : nil,
                0
            )
        }

        let safeCursorRow = max(0, min(rowCount - 1, cursorRow))
        let safeCursorCol = max(0, min(cols - 1, cursorCol))
        let safeSavedCursor: (row: Int, col: Int)? = savedCursor.map {
            (max(0, min(rowCount - 1, $0.row)), max(0, min(cols - 1, $0.col)))
        }
        let cleanLeadingPrefix = leadingScrolledPrefix.filter { !$0.isWideWrapSpacer }

        var logicalLines: [ReconstructedLogicalLine] = []
        var cursorLineIndex = 0
        var cursorColumnOffset = safeCursorCol
        var savedCursorLineIndex: Int? = safeSavedCursor != nil ? 0 : nil
        var savedCursorColumnOffset: Int? = safeSavedCursor?.col

        var startRow = 0
        while startRow < rowCount {
            var endRow = startRow
            while endRow + 1 < rowCount && isWrapped(endRow + 1) {
                endRow += 1
            }

            let isFirstGroup = startRow == 0
            let hasLeadingPrefix = isFirstGroup && !cleanLeadingPrefix.isEmpty
            let startsSoftWrapped = isFirstGroup && !hasLeadingPrefix && isWrapped(0)

            var lineCells: [Cell] = hasLeadingPrefix ? cleanLeadingPrefix : []
            if endRow > startRow {
                lineCells.reserveCapacity(lineCells.count + (endRow - startRow + 1) * cols)
            }

            for r in startRow...endRow {
                let fullRow = materializedRowCells(r)
                let rowStartOffset = lineCells.count
                let isIntermediate = r < endRow

                if isIntermediate {
                    var effectiveCount = fullRow.count
                    while effectiveCount > 0 && fullRow[effectiveCount - 1].isWideWrapSpacer {
                        effectiveCount -= 1
                    }
                    if r == safeCursorRow {
                        cursorLineIndex = logicalLines.count
                        let colInRow = (cursorPendingWrap && safeCursorCol >= cols - 1)
                            ? effectiveCount
                            : min(safeCursorCol, effectiveCount)
                        cursorColumnOffset = rowStartOffset + colInRow
                    }
                    if let sc = safeSavedCursor, r == sc.row {
                        savedCursorLineIndex = logicalLines.count
                        savedCursorColumnOffset = rowStartOffset + min(sc.col, effectiveCount)
                    }
                    lineCells.append(contentsOf: fullRow.prefix(effectiveCount))
                } else {
                    var effectiveEnd = Self.trimmedContentEnd(of: fullRow)
                    if r == safeCursorRow {
                        cursorLineIndex = logicalLines.count
                        let colInRow = (cursorPendingWrap && safeCursorCol >= cols - 1)
                            ? cols
                            : safeCursorCol
                        cursorColumnOffset = rowStartOffset + colInRow
                        if effectiveEnd > 0 || r > startRow || hasLeadingPrefix {
                            effectiveEnd = max(effectiveEnd, min(colInRow, fullRow.count))
                        }
                    }
                    if let sc = safeSavedCursor, r == sc.row {
                        savedCursorLineIndex = logicalLines.count
                        savedCursorColumnOffset = rowStartOffset + sc.col
                    }
                    lineCells.append(contentsOf: fullRow.prefix(effectiveEnd))
                }
            }

            let hadWrittenContent =
                !lineCells.isEmpty ||
                endRow > startRow ||
                hasLeadingPrefix ||
                (safeCursorRow >= startRow && safeCursorRow <= endRow && cursorPendingWrap)

            logicalLines.append(
                ReconstructedLogicalLine(
                    cells: lineCells,
                    hadWrittenContent: hadWrittenContent,
                    startsSoftWrapped: startsSoftWrapped
                )
            )
            startRow = endRow + 1
        }

        return (
            logicalLines,
            cursorLineIndex,
            cursorColumnOffset,
            savedCursorLineIndex,
            savedCursorColumnOffset,
            cleanLeadingPrefix.count
        )
    }

    /// Wrap a logical line of cells into rows of the given width without splitting double-width characters.
    private func wrapLogicalLineSegments(_ rawLine: [Cell], cols newCols: Int) -> [WrappedLineSegment] {
        guard newCols > 0 else {
            return [WrappedLineSegment(cells: [], logicalStart: 0, consumedCount: 0)]
        }
        var line = rawLine.filter { !$0.isWideWrapSpacer }
        if line.isEmpty {
            return [WrappedLineSegment(cells: [], logicalStart: 0, consumedCount: 0)]
        }

        // Sanitize any corrupted orphaned continuation cells in place so col 0 is never a continuation.
        var scan = 0
        while scan < line.count {
            if line[scan].isWideContinuation {
                line[scan] = .empty
                scan += 1
            } else if line[scan].width == 2 {
                if scan + 1 < line.count && line[scan + 1].isWideContinuation {
                    scan += 2
                } else if newCols >= 2 {
                    let cont = Cell(codepoint: 0, attributes: line[scan].attributes, width: 0, isWideContinuation: true)
                    line.insert(cont, at: scan + 1)
                    scan += 2
                } else {
                    scan += 1
                }
            } else {
                scan += 1
            }
        }

        var result: [WrappedLineSegment] = []
        var idx = 0

        while idx < line.count {
            if newCols == 1 {
                var cell = line[idx]
                let step = (cell.width == 2 && idx + 1 < line.count && line[idx + 1].isWideContinuation) ? 2 : 1
                if cell.width == 2 {
                    cell.width = 1
                }
                result.append(WrappedLineSegment(cells: [cell], logicalStart: idx, consumedCount: step))
                idx += step
                continue
            }

            var end = min(idx + newCols, line.count)
            if end - idx == newCols && line[end - 1].width == 2 && !line[end - 1].isWideContinuation {
                end -= 1
                var rowCells = Array(line[idx..<end])
                if end < line.count {
                    var spacerAttrs = CellAttributes.default
                    spacerAttrs.background = line[end].attributes.background
                    rowCells.append(Cell.wideWrapSpacer(attributes: spacerAttrs))
                }
                result.append(
                    WrappedLineSegment(
                        cells: rowCells,
                        logicalStart: idx,
                        consumedCount: end - idx
                    )
                )
                idx = end
            } else {
                let rowCells = Array(line[idx..<end])
                result.append(
                    WrappedLineSegment(
                        cells: rowCells,
                        logicalStart: idx,
                        consumedCount: end - idx
                    )
                )
                idx = end
            }
        }

        if result.isEmpty {
            result.append(WrappedLineSegment(cells: [], logicalStart: 0, consumedCount: 0))
        }
        return result
    }

    /// Return the prefix length excluding trailing unwritten default-empty or wide-wrap spacer cells.
    static func trimmedContentEnd(of rowCells: [Cell]) -> Int {
        var end = rowCells.count
        while end > 0 {
            let cell = rowCells[end - 1]
            if cell.isWideWrapSpacer {
                end -= 1
                continue
            }
            if cell.codepoint == 0x20 &&
                cell.attributes == .default &&
                cell.width == 1 &&
                !cell.isWideContinuation &&
                !cell.hasInlineImage &&
                !cell.hasGraphemeTail {
                end -= 1
                continue
            }
            break
        }
        return end
    }

    // MARK: - Row Data

    /// Get raw cell data for a row (for ring buffer storage).
    func rowCells(_ row: Int) -> ArraySlice<Cell> {
        let dimensions = readableDimensions()
        guard row >= 0, row < dimensions.rows,
              let physicalRow = readablePhysicalRow(for: row, readableRowCount: dimensions.rows) else { return [] }
        if isPhysicalRowBlank(physicalRow) {
            return ArraySlice(emptyRowTemplate)
        }
        let start = physicalRow * dimensions.cols
        let sparsePrefixCount = physicalSparsePrefixCounts[physicalRow]
        if sparsePrefixCount > 0 {
            let end = min(start + sparsePrefixCount, cells.count)
            return cells[start..<end]
        }
        let end = min(start + dimensions.cols, cells.count)
        return cells[start..<end]
    }

    func liveInlineImageIDs() -> Set<Int> {
        var ids = Set<Int>()
        ids.reserveCapacity(8)
        let dimensions = readableDimensions()
        guard dimensions.rows > 0 else { return ids }
        for row in 0..<dimensions.rows {
            for cell in rowCells(row) where cell.hasInlineImage {
                ids.insert(Int(cell.imageID))
            }
        }
        return ids
    }

    /// Return only the cells that scrollback serialization actually needs.
    /// Compact rows can skip trailing blanks and avoid copying a full viewport-width row.
    func scrollbackCells(_ row: Int, encodingHint: ScrollbackBuffer.RowEncodingHint) -> [Cell] {
        guard row >= 0, row < rows else { return [] }
        let physicalRow = physicalRow(for: row)
        if isPhysicalRowBlank(physicalRow) {
            switch encodingHint.kind {
            case .compactDefault, .compactUniformAttributes:
                return []
            case .full, .unknown:
                return emptyRowTemplate
            }
        }
        let start = rowBaseOffset(for: row)
        switch encodingHint.kind {
        case .compactDefault(let serializedCount):
            guard serializedCount > 0 else { return [] }
            return Array(cells[start..<(start + min(serializedCount, cols))])
        case .compactUniformAttributes(_, let serializedCount):
            guard serializedCount > 0 else { return [] }
            return Array(cells[start..<(start + min(serializedCount, cols))])
        case .full, .unknown:
            return Array(cells[start..<(start + cols)])
        }
    }


    func rowEncodingHint(_ row: Int) -> ScrollbackBuffer.RowEncodingHint {
        guard row >= 0, row < rows else { return .unknown }
        let physicalRow = physicalRow(for: row)
        switch rowEncodingHintStates[physicalRow] {
        case .blankDefault:
            return ScrollbackBuffer.RowEncodingHint(kind: .compactDefault(serializedCount: 0))
        case .compactDefault(let serializedCount):
            return ScrollbackBuffer.RowEncodingHint(kind: .compactDefault(serializedCount: serializedCount))
        case .dirty:
            let hint = recomputeRowEncodingHint(forPhysicalRow: physicalRow)
            rowEncodingHintStates[physicalRow] = rowEncodingHintState(from: hint)
            return hint
        }
    }


    /// Insert blank cells at column, shifting existing cells right.
    func insertBlanks(row: Int, col: Int, count: Int) {
        guard row >= 0, row < rows, col >= 0, col < cols else { return }
        materializeRowIfNeeded(row)
        let offset = rowBaseOffset(for: row)
        let shift = min(count, cols - col)

        // Shift cells right
        for c in stride(from: cols - 1, through: col + shift, by: -1) {
            cells[offset + c] = cells[offset + c - shift]
        }

        // Fill inserted cells with empty
        for c in col..<min(col + shift, cols) {
            cells[offset + c] = Cell.empty
        }
        clearNextRowWrapIfTouchingRightMargin(row: row, endExclusiveCol: cols)
        markRowEncodingHintDirty(row)
    }

    /// Delete cells at column, shifting remaining cells left.
    func deleteCells(row: Int, col: Int, count: Int) {
        guard row >= 0, row < rows, col >= 0, col < cols else { return }
        materializeRowIfNeeded(row)
        let offset = rowBaseOffset(for: row)
        let shift = min(count, cols - col)

        // Shift cells left
        for c in col..<(cols - shift) {
            cells[offset + c] = cells[offset + c + shift]
        }

        // Fill vacated cells at end with empty
        for c in (cols - shift)..<cols {
            cells[offset + c] = Cell.empty
        }
        if shift > 0 {
            clearNextRowWrapIfTouchingRightMargin(row: row, endExclusiveCol: cols)
        }
        markRowEncodingHintDirty(row)
    }

    func scrollLineLeft(row: Int, count: Int) {
        deleteCells(row: row, col: 0, count: count)
    }

    func scrollLineRight(row: Int, count: Int) {
        insertBlanks(row: row, col: 0, count: count)
    }

    private func setWrappedFlags(_ wrappedFlags: [Bool]) {
        physicalWrappedFlags = Array(wrappedFlags.prefix(rows))
        if physicalWrappedFlags.count < rows {
            physicalWrappedFlags.append(contentsOf: repeatElement(false, count: rows - physicalWrappedFlags.count))
        }
    }

    private func wrappedFlagsArray(startingAt startRow: Int, count: Int) -> [Bool] {
        guard count > 0 else { return [] }
        var wrappedFlags: [Bool] = []
        wrappedFlags.reserveCapacity(count)
        for row in startRow..<(startRow + count) {
            wrappedFlags.append(isWrapped(row))
        }
        return wrappedFlags
    }

    // MARK: - Snapshot

    /// Return an immutable copy of the grid contents for diagnostics and benchmarks.
    func snapshot() -> TerminalGrid {
        let copy = TerminalGrid(rows: rows, cols: cols, allocateStorage: false)
        copy.cells = cells
        copy.emptyRowTemplate = emptyRowTemplate
        copy.rowEncodingHintStates = rowEncodingHintStates
        copy.hasRowPermutation = hasRowPermutation
        if hasRowPermutation {
            copy.rowOrder = rowOrder
            copy.rowOrderHead = rowOrderHead
        }
        copy.physicalWrappedFlags = physicalWrappedFlags
        copy.physicalLineAttributes = physicalLineAttributes
        copy.nonSingleWidthLineCount = nonSingleWidthLineCount
        copy.physicalMayContainProtectedCells = physicalMayContainProtectedCells
        copy.physicalBlankRows = physicalBlankRows
        copy.physicalSparsePrefixCounts = physicalSparsePrefixCounts
        copy.scrollTop = scrollTop
        copy.scrollBottom = scrollBottom
        copy.tracksPreciseRowEncodingHints = tracksPreciseRowEncodingHints
        return copy
    }

    @inline(__always)
    private func physicalRow(for logicalRow: Int) -> Int {
        guard hasRowPermutation else { return logicalRow }
        let index = rowOrderHead + logicalRow
        return rowOrder[index < rows ? index : index - rows]
    }

    @inline(__always)
    func readableDimensions() -> (rows: Int, cols: Int) {
        guard cols > 0 else { return (rows: 0, cols: 0) }
        var readableRows = rows
        readableRows = min(readableRows, cells.count / cols)
        readableRows = min(readableRows, rowEncodingHintStates.count)
        readableRows = min(readableRows, physicalWrappedFlags.count)
        readableRows = min(readableRows, physicalLineAttributes.count)
        readableRows = min(readableRows, physicalMayContainProtectedCells.count)
        readableRows = min(readableRows, physicalBlankRows.count)
        readableRows = min(readableRows, physicalSparsePrefixCounts.count)
        if hasRowPermutation {
            readableRows = min(readableRows, rowOrder.count)
        }
        return (rows: max(0, readableRows), cols: cols)
    }

    @inline(__always)
    private func readablePhysicalRow(for logicalRow: Int, readableRowCount: Int) -> Int? {
        guard logicalRow >= 0, logicalRow < readableRowCount else { return nil }
        guard hasRowPermutation else { return logicalRow }
        let index = rowOrderHead + logicalRow
        let wrappedIndex = index < rowOrder.count ? index : index - rowOrder.count
        guard wrappedIndex >= 0, wrappedIndex < rowOrder.count else { return nil }
        let physicalRow = rowOrder[wrappedIndex]
        guard physicalRow >= 0, physicalRow < readableRowCount else { return nil }
        return physicalRow
    }

    func debugCorruptReadableStateForTesting(
        rowOrder: [Int]? = nil,
        hasRowPermutation: Bool? = nil,
        rowOrderHead: Int? = nil,
        physicalWrappedFlags: [Bool]? = nil,
        physicalLineAttributes: [TerminalLineAttribute]? = nil,
        physicalMayContainProtectedCells: [Bool]? = nil,
        physicalBlankRows: [Bool]? = nil,
        physicalSparsePrefixCounts: [Int]? = nil,
        rowEncodingHintStatesCount: Int? = nil
    ) {
        if let rowOrder {
            self.rowOrder = rowOrder
        }
        if let hasRowPermutation {
            self.hasRowPermutation = hasRowPermutation
        }
        if let rowOrderHead {
            self.rowOrderHead = rowOrderHead
        }
        if let physicalWrappedFlags {
            self.physicalWrappedFlags = physicalWrappedFlags
        }
        if let physicalLineAttributes {
            self.physicalLineAttributes = physicalLineAttributes
        }
        if let physicalMayContainProtectedCells {
            self.physicalMayContainProtectedCells = physicalMayContainProtectedCells
        }
        if let physicalBlankRows {
            self.physicalBlankRows = physicalBlankRows
        }
        if let physicalSparsePrefixCounts {
            self.physicalSparsePrefixCounts = physicalSparsePrefixCounts
        }
        if let rowEncodingHintStatesCount {
            self.rowEncodingHintStates = Array(repeating: .dirty, count: rowEncodingHintStatesCount)
        }
    }

    func debugValidateInternalInvariants() -> [String] {
        var issues: [String] = []
        if rows < 0 {
            issues.append("rows is negative: \(rows)")
        }
        if cols < 0 {
            issues.append("cols is negative: \(cols)")
        }
        if cols == 0 {
            if !cells.isEmpty {
                issues.append("cells is non-empty while cols is zero")
            }
        } else if cells.count != rows * cols {
            issues.append("cells.count (\(cells.count)) != rows * cols (\(rows * cols))")
        }
        if emptyRowTemplate.count != cols {
            issues.append("emptyRowTemplate.count (\(emptyRowTemplate.count)) != cols (\(cols))")
        }
        if rowEncodingHintStates.count != rows {
            issues.append("rowEncodingHintStates.count (\(rowEncodingHintStates.count)) != rows (\(rows))")
        }
        if physicalWrappedFlags.count != rows {
            issues.append("physicalWrappedFlags.count (\(physicalWrappedFlags.count)) != rows (\(rows))")
        }
        if physicalLineAttributes.count != rows {
            issues.append("physicalLineAttributes.count (\(physicalLineAttributes.count)) != rows (\(rows))")
        }
        if physicalMayContainProtectedCells.count != rows {
            issues.append("physicalMayContainProtectedCells.count (\(physicalMayContainProtectedCells.count)) != rows (\(rows))")
        }
        if physicalBlankRows.count != rows {
            issues.append("physicalBlankRows.count (\(physicalBlankRows.count)) != rows (\(rows))")
        }
        if physicalSparsePrefixCounts.count != rows {
            issues.append("physicalSparsePrefixCounts.count (\(physicalSparsePrefixCounts.count)) != rows (\(rows))")
        }
        if scrollTop < 0 || scrollTop >= rows, rows > 0 {
            issues.append("scrollTop (\(scrollTop)) is out of bounds for rows (\(rows))")
        }
        if scrollBottom < 0 || scrollBottom >= rows, rows > 0 {
            issues.append("scrollBottom (\(scrollBottom)) is out of bounds for rows (\(rows))")
        }
        if rows > 0, scrollTop > scrollBottom {
            issues.append("scrollTop (\(scrollTop)) > scrollBottom (\(scrollBottom))")
        }
        if hasRowPermutation {
            if rowOrder.count != rows {
                issues.append("rowOrder.count (\(rowOrder.count)) != rows (\(rows)) while permutation is active")
            }
            if rowOrderHead < 0 || rowOrderHead >= max(rows, 1) {
                issues.append("rowOrderHead (\(rowOrderHead)) is out of bounds for rows (\(rows))")
            }
            if rowOrder.count == rows {
                var seen = Set<Int>()
                for physicalRow in rowOrder {
                    if physicalRow < 0 || physicalRow >= rows {
                        issues.append("rowOrder contains out-of-bounds physical row \(physicalRow)")
                        break
                    }
                    if !seen.insert(physicalRow).inserted {
                        issues.append("rowOrder contains duplicate physical row \(physicalRow)")
                        break
                    }
                }
            }
        } else if !rowOrder.isEmpty || rowOrderHead != 0 {
            issues.append("rowOrder state should be empty/reset when permutation is inactive")
        }
        for (physicalRow, sparsePrefixCount) in physicalSparsePrefixCounts.enumerated() {
            if sparsePrefixCount < 0 || sparsePrefixCount > cols {
                issues.append("physicalSparsePrefixCounts[\(physicalRow)] = \(sparsePrefixCount) is outside 0...\(cols)")
                break
            }
        }
        let expectedNonSingleWidthLineCount = physicalLineAttributes.reduce(into: 0) { count, attribute in
            if attribute.isDoubleWidth {
                count += 1
            }
        }
        if nonSingleWidthLineCount != expectedNonSingleWidthLineCount {
            issues.append("nonSingleWidthLineCount (\(nonSingleWidthLineCount)) != expected count (\(expectedNonSingleWidthLineCount))")
        }
        return issues
    }

    @inline(__always)
    private func debugAssertInternalInvariants(
        file: StaticString = #file,
        line: UInt = #line
    ) {
        #if DEBUG
        let issues = debugValidateInternalInvariants()
        if !issues.isEmpty {
            assertionFailure("TerminalGrid invariant failure: \(issues.joined(separator: " | "))", file: file, line: line)
        }
        #endif
    }

    private func markRowEncodingHintDirty(_ logicalRow: Int) {
        let physicalRow = physicalRow(for: logicalRow)
        physicalBlankRows[physicalRow] = false
        physicalSparsePrefixCounts[physicalRow] = 0
        rowEncodingHintStates[physicalRow] = .dirty
    }

    /// Updates the hint after compact-default cells were appended to a sparse
    /// row prefix. A blank row becomes compact-default; an extended prefix keeps
    /// its prior state, because it may already hold wide cells (dirty).
    @inline(__always)
    private func appendCompactDefaultCellsToSparseRowHint(
        physicalRow: Int,
        rowWasBlank: Bool,
        endColumn: Int
    ) {
        if rowWasBlank {
            rowEncodingHintStates[physicalRow] = .compactDefault(serializedCount: endColumn)
            return
        }
        switch rowEncodingHintStates[physicalRow] {
        case .blankDefault:
            rowEncodingHintStates[physicalRow] = .compactDefault(serializedCount: endColumn)
        case .compactDefault(let serializedCount):
            rowEncodingHintStates[physicalRow] = .compactDefault(serializedCount: max(serializedCount, endColumn))
        case .dirty:
            break
        }
    }

    private func setRowEncodingHintBlank(_ logicalRow: Int) {
        let physicalRow = physicalRow(for: logicalRow)
        physicalSparsePrefixCounts[physicalRow] = 0
        rowEncodingHintStates[physicalRow] = .blankDefault
    }

    private func updateCompactDefaultHintIfPossible(
        row: Int,
        startCol: Int,
        scalarProvider: (Int) -> UInt32,
        count: Int,
        attributes: CellAttributes
    ) {
        guard attributes == .default else {
            markRowEncodingHintDirty(row)
            return
        }

        let physicalRow = physicalRow(for: row)
        physicalBlankRows[physicalRow] = false
        physicalSparsePrefixCounts[physicalRow] = 0
        let priorSerializedCount: Int
        switch rowEncodingHintStates[physicalRow] {
        case .blankDefault:
            priorSerializedCount = 0
        case .compactDefault(let serializedCount):
            priorSerializedCount = serializedCount
        case .dirty:
            return
        }

        var lastNonBlankColumn = priorSerializedCount
        for index in 0..<count {
            let codepoint = scalarProvider(index)
            if codepoint != Cell.empty.codepoint {
                lastNonBlankColumn = max(lastNonBlankColumn, startCol + index + 1)
            } else if startCol + index < priorSerializedCount {
                rowEncodingHintStates[physicalRow] = .dirty
                return
            }
        }
        rowEncodingHintStates[physicalRow] = lastNonBlankColumn == 0
            ? .blankDefault
            : .compactDefault(serializedCount: lastNonBlankColumn)
    }

    private func updateCompactDefaultHintForDefaultCodepoints(
        row: Int,
        startCol: Int,
        codepoints: UnsafePointer<UInt32>,
        count: Int
    ) {
        let physicalRow = physicalRow(for: row)
        physicalBlankRows[physicalRow] = false
        physicalSparsePrefixCounts[physicalRow] = 0
        let priorSerializedCount: Int
        switch rowEncodingHintStates[physicalRow] {
        case .blankDefault:
            priorSerializedCount = 0
        case .compactDefault(let serializedCount):
            priorSerializedCount = serializedCount
        case .dirty:
            return
        }

        if startCol >= priorSerializedCount {
            var trailingCount = count
            while trailingCount > 0,
                  codepoints[trailingCount - 1] == Cell.empty.codepoint {
                trailingCount -= 1
            }

            let serializedCount = trailingCount == 0
                ? priorSerializedCount
                : startCol + trailingCount
            rowEncodingHintStates[physicalRow] = serializedCount == 0
                ? .blankDefault
                : .compactDefault(serializedCount: serializedCount)
            return
        }

        var lastNonBlankColumn = priorSerializedCount
        for index in 0..<count {
            let codepoint = codepoints[index]
            if codepoint != Cell.empty.codepoint {
                lastNonBlankColumn = startCol + index + 1
            } else if startCol + index < priorSerializedCount {
                rowEncodingHintStates[physicalRow] = .dirty
                return
            }
        }
        rowEncodingHintStates[physicalRow] = lastNonBlankColumn == 0
            ? .blankDefault
            : .compactDefault(serializedCount: lastNonBlankColumn)
    }

    private func recomputeRowEncodingHint(forPhysicalRow physicalRow: Int) -> ScrollbackBuffer.RowEncodingHint {
        if isPhysicalRowBlank(physicalRow) {
            return ScrollbackBuffer.RowEncodingHint(kind: .compactDefault(serializedCount: 0))
        }
        // Only the sparse prefix is materialized; the rest of the row is blank.
        let sparsePrefixCount = physicalSparsePrefixCounts[physicalRow]
        let start = physicalRow * cols
        let end = start + (sparsePrefixCount > 0 ? sparsePrefixCount : cols)
        let rowSlice = cells[start..<end]
        var serializedCount = rowSlice.count
        for cell in rowSlice where !ScrollbackBuffer.isCompactDefaultCell(cell) {
            return .unknown
        }
        while serializedCount > 0 {
            let cell = rowSlice[rowSlice.index(rowSlice.startIndex, offsetBy: serializedCount - 1)]
            guard cell.codepoint == Cell.empty.codepoint else { break }
            serializedCount -= 1
        }
        return ScrollbackBuffer.RowEncodingHint(kind: .compactDefault(serializedCount: serializedCount))
    }

    private func rowEncodingHintState(from hint: ScrollbackBuffer.RowEncodingHint) -> RowEncodingHintState {
        switch hint.kind {
        case .compactDefault(let serializedCount):
            return serializedCount == 0 ? .blankDefault : .compactDefault(serializedCount: serializedCount)
        case .compactUniformAttributes, .full, .unknown:
            return .dirty
        }
    }

    private func ensureRowOrderMaterialized() {
        guard !hasRowPermutation, rowOrder.isEmpty else { return }
        rowOrder = Array(0..<rows)
        rowOrderHead = 0
    }

    private func normalizeRowOrderIfNeeded() {
        guard hasRowPermutation, rowOrderHead != 0, !rowOrder.isEmpty else { return }
        rowOrder.rotateLeft(by: rowOrderHead)
        rowOrderHead = 0
    }

    @inline(__always)
    private func initializeSingleWidthCells(
        at offset: Int,
        codepoints: UnsafePointer<UInt32>,
        count: Int,
        attributes: CellAttributes
    ) {
        cells.withUnsafeMutableBufferPointer { buffer in
            guard var destination = buffer.baseAddress?.advanced(by: offset) else { return }
            var source = codepoints
            var remaining = count
            while remaining > 0 {
                destination.pointee = Cell(
                    codepoint: source.pointee,
                    attributes: attributes,
                    width: 1,
                    isWideContinuation: false
                )
                destination += 1
                source += 1
                remaining -= 1
            }
        }
    }

    @inline(__always)
    private func initializeSingleWidthASCIIBytes(
        at offset: Int,
        bytes: UnsafePointer<UInt8>,
        count: Int,
        attributes: CellAttributes
    ) {
        cells.withUnsafeMutableBufferPointer { buffer in
            guard var destination = buffer.baseAddress?.advanced(by: offset) else { return }
            var source = bytes
            var remaining = count
            while remaining > 0 {
                destination.pointee = Cell(
                    codepoint: UInt32(source.pointee),
                    attributes: attributes,
                    width: 1,
                    isWideContinuation: false
                )
                destination += 1
                source += 1
                remaining -= 1
            }
        }
    }

    @inline(__always)
    private func initializeDefaultASCIIBytes(
        at offset: Int,
        bytes: UnsafePointer<UInt8>,
        count: Int
    ) {
        cells.withUnsafeMutableBufferPointer { destinationBuffer in
            guard var destination = destinationBuffer.baseAddress?.advanced(by: offset) else { return }
            Self.defaultASCIIByteCells.withUnsafeBufferPointer { lookupBuffer in
                guard let lookup = lookupBuffer.baseAddress else { return }
                var source = bytes
                var remaining = count
                while remaining > 0 {
                    destination.pointee = lookup[Int(source.pointee)]
                    destination += 1
                    source += 1
                    remaining -= 1
                }
            }
        }
    }

    @inline(__always)
    private func initializeSingleWidthDefaultCells(
        at offset: Int,
        codepoints: UnsafePointer<UInt32>,
        count: Int
    ) {
        cells.withUnsafeMutableBufferPointer { buffer in
            guard var destination = buffer.baseAddress?.advanced(by: offset) else { return }
            var source = codepoints
            var remaining = count
            var template = Self.defaultSingleWidthCellTemplate
            while remaining > 0 {
                let codepoint = source.pointee
                if codepoint == Cell.empty.codepoint {
                    destination.pointee = .empty
                } else {
                    template.codepoint = codepoint
                    destination.pointee = template
                }
                destination += 1
                source += 1
                remaining -= 1
            }
        }
    }

    @inline(__always)
    private func initializeSingleWidthDefaultCellsTrackingSerializedCount(
        at offset: Int,
        codepoints: UnsafePointer<UInt32>,
        count: Int,
        startCol: Int,
        priorSerializedCount: Int
    ) -> Int {
        if startCol >= priorSerializedCount {
            return initializeSingleWidthDefaultCellsAppendingSerializedCount(
                at: offset,
                codepoints: codepoints,
                count: count,
                startCol: startCol,
                priorSerializedCount: priorSerializedCount
            )
        }

        return cells.withUnsafeMutableBufferPointer { buffer in
            guard var destination = buffer.baseAddress?.advanced(by: offset) else { return -1 }
            var source = codepoints
            var remaining = count
            var column = startCol
            var serializedCount = priorSerializedCount
            var template = Self.defaultSingleWidthCellTemplate

            while remaining > 0 {
                let codepoint = source.pointee
                if codepoint == Cell.empty.codepoint {
                    destination.pointee = .empty
                } else {
                    template.codepoint = codepoint
                    destination.pointee = template
                }
                if codepoint != Cell.empty.codepoint {
                    serializedCount = column + 1
                } else if column < priorSerializedCount {
                    return -1
                }

                destination += 1
                source += 1
                remaining -= 1
                column += 1
            }

            return serializedCount
        }
    }

    @inline(__always)
    private func initializeSingleWidthDefaultCellsAppendingSerializedCount(
        at offset: Int,
        codepoints: UnsafePointer<UInt32>,
        count: Int,
        startCol: Int,
        priorSerializedCount: Int
    ) -> Int {
        return cells.withUnsafeMutableBufferPointer { buffer in
            guard var destination = buffer.baseAddress?.advanced(by: offset) else { return -1 }
            var source = codepoints
            var remaining = count
            var processed = 0
            var lastNonSpaceCount = 0
            var template = Self.defaultSingleWidthCellTemplate

            while remaining > 0 {
                let codepoint = source.pointee
                if codepoint == Cell.empty.codepoint {
                    destination.pointee = .empty
                } else {
                    template.codepoint = codepoint
                    destination.pointee = template
                    lastNonSpaceCount = processed + 1
                }

                destination += 1
                source += 1
                remaining -= 1
                processed += 1
            }

            return max(priorSerializedCount, startCol + lastNonSpaceCount)
        }
    }

    @inline(__always)
    private func fillCells(
        _ cell: Cell,
        count: Int,
        at offset: Int
    ) {
        cells.withUnsafeMutableBufferPointer { buffer in
            guard let destination = buffer.baseAddress?.advanced(by: offset) else { return }
            destination.update(repeating: cell, count: count)
        }
    }

    @inline(__always)
    private func initializeDoubleWidthCells(
        at offset: Int,
        codepoints: UnsafePointer<UInt32>,
        count: Int,
        attributes: CellAttributes
    ) {
        cells.withUnsafeMutableBufferPointer { buffer in
            guard var destination = buffer.baseAddress?.advanced(by: offset) else { return }
            var source = codepoints
            var remaining = count
            while remaining > 0 {
                destination.pointee = Cell(
                    codepoint: source.pointee,
                    attributes: attributes,
                    width: 2,
                    isWideContinuation: false
                )
                destination.advanced(by: 1).pointee = Cell(
                    codepoint: 0,
                    attributes: attributes,
                    width: 0,
                    isWideContinuation: true
                )
                destination += 2
                source += 1
                remaining -= 1
            }
        }
    }

    @inline(__always)
    private func initializeDoubleWidthDefaultCells(
        at offset: Int,
        codepoints: UnsafePointer<UInt32>,
        count: Int
    ) {
        cells.withUnsafeMutableBufferPointer { buffer in
            guard let destination = buffer.baseAddress?.advanced(by: offset) else { return }
            Self.writeDoubleWidthDefaultCells(into: destination, from: codepoints, count: count)
        }
    }

    @inline(__always)
    private static func writeDoubleWidthDefaultCells(
        into destination: UnsafeMutablePointer<Cell>,
        from source: UnsafePointer<UInt32>,
        count: Int
    ) {
        var destination = destination
        var source = source
        var remaining = count
        let continuation = Self.defaultWideContinuationCell
        var template = Self.defaultDoubleWidthCellTemplate
        while remaining > 0 {
            template.codepoint = source.pointee
            destination[0] = template
            destination[1] = continuation
            destination += 2
            source += 1
            remaining -= 1
        }
    }

    @inline(__always)
    private func rowBaseOffset(for row: Int) -> Int {
        physicalRow(for: row) * cols
    }

    @inline(__always)
    private func isPhysicalRowBlank(_ physicalRow: Int) -> Bool {
        physicalBlankRows[physicalRow]
    }

    @inline(__always)
    func rowMayContainProtectedCells(_ row: Int) -> Bool {
        guard row >= 0, row < rows else { return false }
        return physicalMayContainProtectedCells[physicalRow(for: row)]
    }

    @inline(__always)
    private func setPhysicalRowBlank(_ physicalRow: Int) {
        physicalBlankRows[physicalRow] = true
        physicalSparsePrefixCounts[physicalRow] = 0
    }

    @inline(__always)
    private func clearPhysicalRow(_ physicalRow: Int) {
        setPhysicalRowBlank(physicalRow)
        physicalWrappedFlags[physicalRow] = false
        let previous = physicalLineAttributes[physicalRow]
        if previous.isDoubleWidth {
            nonSingleWidthLineCount -= 1
        }
        physicalLineAttributes[physicalRow] = .singleWidth
        physicalMayContainProtectedCells[physicalRow] = false
        rowEncodingHintStates[physicalRow] = .blankDefault
    }

    @inline(__always)
    private func materializeRowIfNeeded(_ logicalRow: Int) {
        materializePhysicalRowIfNeeded(physicalRow(for: logicalRow))
    }

    @inline(__always)
    private func materializePhysicalRowIfNeeded(_ physicalRow: Int) {
        let sparsePrefixCount = physicalSparsePrefixCounts[physicalRow]
        if sparsePrefixCount > 0 {
            let offset = physicalRow * cols + sparsePrefixCount
            let remainingCount = cols - sparsePrefixCount
            if remainingCount > 0 {
                fillCells(.empty, count: remainingCount, at: offset)
            }
            physicalSparsePrefixCounts[physicalRow] = 0
            return
        }
        guard physicalBlankRows[physicalRow] else { return }
        let offset = physicalRow * cols
        fillCells(.empty, count: cols, at: offset)
        physicalBlankRows[physicalRow] = false
    }

    private func cellIndex(row: Int, col: Int) -> Int {
        rowBaseOffset(for: row) + col
    }

    private func rotateRowOrder(in range: ClosedRange<Int>, leftBy amount: Int) {
        normalizeRowOrderIfNeeded()
        var segment = Array(rowOrder[range])
        segment.rotateLeft(by: amount)
        rowOrder.replaceSubrange(range, with: segment)
    }

    private func rotateRowOrder(in range: ClosedRange<Int>, rightBy amount: Int) {
        normalizeRowOrderIfNeeded()
        var segment = Array(rowOrder[range])
        segment.rotateRight(by: amount)
        rowOrder.replaceSubrange(range, with: segment)
    }
}

private extension Array where Element == Int {
    mutating func rotateLeft(by rawAmount: Int) {
        guard !isEmpty else { return }
        let amount = rawAmount % count
        guard amount > 0 else { return }
        self = Array(self[amount...]) + self[..<amount]
    }

    mutating func rotateLeftByOneInPlace() {
        guard count > 1 else { return }
        let elementCount = count
        let first = self[0]
        self.withUnsafeMutableBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            for index in 0..<(elementCount - 1) {
                base[index] = base[index + 1]
            }
            base[elementCount - 1] = first
        }
    }

    mutating func rotateRight(by rawAmount: Int) {
        guard !isEmpty else { return }
        let amount = rawAmount % count
        guard amount > 0 else { return }
        rotateLeft(by: count - amount)
    }
}
