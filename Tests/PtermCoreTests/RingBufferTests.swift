import Foundation
import XCTest
import PtermCore

final class RingBufferTests: XCTestCase {
    private func overwriteBufferWithSingleByteRow(_ rb: UnsafeMutablePointer<RingBuffer>, byte: UInt8) {
        rb.pointee.data[0] = byte
        rb.pointee.write_offset = 1
        rb.pointee.bytes_used = 1
        rb.pointee.row_count = 1
        rb.pointee.row_head = 0
        rb.pointee.row_tail = 1
        rb.pointee.rows[0].offset = 0
        rb.pointee.rows[0].length = 1
        rb.pointee.rows[0].flags = 0
        rb.pointee.rows[0].reserved = (0, 0, 0)
    }

    /// Reads a row and joins its two segments, as `ScrollbackBuffer.getRow` does.
    private func readRow(_ rb: UnsafeMutablePointer<RingBuffer>?, _ index: UInt32) -> (bytes: [UInt8], continuation: Bool)? {
        var first: UnsafePointer<UInt8>?
        var firstLength: UInt32 = 0
        var second: UnsafePointer<UInt8>?
        var secondLength: UInt32 = 0
        var continuation = false
        guard ring_buffer_get_row(rb, index, &first, &firstLength, &second, &secondLength, &continuation) else {
            return nil
        }
        var bytes = Array(UnsafeBufferPointer(start: first, count: Int(firstLength)))
        if secondLength > 0 {
            bytes += Array(UnsafeBufferPointer(start: second, count: Int(secondLength)))
        }
        return (bytes, continuation)
    }

    private func overwriteBufferWithWrappedSingleRow(_ rb: UnsafeMutablePointer<RingBuffer>,
                                                     bytes: [UInt8],
                                                     offset: UInt32) {
        XCTAssertEqual(bytes.count, 4)
        XCTAssertGreaterThanOrEqual(Int(rb.pointee.data_capacity), bytes.count)
        XCTAssertNotNil(rb.pointee.data)
        XCTAssertNotNil(rb.pointee.rows)

        memset(rb.pointee.data, 0, rb.pointee.data_capacity)
        let capacity = Int(rb.pointee.data_capacity)
        let start = Int(offset)
        for (index, byte) in bytes.enumerated() {
            rb.pointee.data[(start + index) % capacity] = byte
        }

        rb.pointee.write_offset = (start + bytes.count) % capacity
        rb.pointee.bytes_used = bytes.count
        rb.pointee.row_count = 1
        rb.pointee.row_head = 0
        rb.pointee.row_tail = 1
        rb.pointee.rows[0].offset = offset
        rb.pointee.rows[0].length = UInt32(bytes.count)
        rb.pointee.rows[0].flags = 0
        rb.pointee.rows[0].reserved = (0, 0, 0)
    }

    func testAppendAndReadRowsPreservesOrderAndContinuationFlags() {
        let rb = ring_buffer_create_sized(64, 64)
        XCTAssertNotNil(rb)
        defer { ring_buffer_destroy(rb) }

        let row1: [UInt8] = [1, 2, 3]
        let row2: [UInt8] = [4, 5]
        row1.withUnsafeBufferPointer { pointer in
            XCTAssertGreaterThanOrEqual(ring_buffer_append_row(rb, pointer.baseAddress, UInt32(pointer.count), false), 0)
        }
        row2.withUnsafeBufferPointer { pointer in
            XCTAssertGreaterThanOrEqual(ring_buffer_append_row(rb, pointer.baseAddress, UInt32(pointer.count), true), 0)
        }

        XCTAssertEqual(ring_buffer_row_count(rb), 2)

        let first = readRow(rb, 0)
        XCTAssertEqual(first?.bytes, row1)
        XCTAssertEqual(first?.continuation, false)

        let second = readRow(rb, 1)
        XCTAssertEqual(second?.bytes, row2)
        XCTAssertEqual(second?.continuation, true)
    }

    func testBufferEvictsOldestRowsWhenCapacityExceeded() {
        let rb = ring_buffer_create_sized(8, 8)
        XCTAssertNotNil(rb)
        defer { ring_buffer_destroy(rb) }

        for value in 0..<4 {
            let row: [UInt8] = Array(repeating: UInt8(value), count: 4)
            row.withUnsafeBufferPointer { pointer in
                _ = ring_buffer_append_row(rb, pointer.baseAddress, UInt32(pointer.count), false)
            }
        }

        XCTAssertEqual(ring_buffer_row_count(rb), 2)

        XCTAssertEqual(readRow(rb, 0)?.bytes, [2, 2, 2, 2])
        XCTAssertEqual(readRow(rb, 1)?.bytes, [3, 3, 3, 3])
    }

    func testClearRemovesAllRowsAndBytes() {
        let rb = ring_buffer_create_sized(32, 32)
        XCTAssertNotNil(rb)
        defer { ring_buffer_destroy(rb) }

        let row: [UInt8] = [1, 2, 3, 4]
        row.withUnsafeBufferPointer { pointer in
            _ = ring_buffer_append_row(rb, pointer.baseAddress, UInt32(pointer.count), false)
        }
        XCTAssertGreaterThan(ring_buffer_bytes_used(rb), 0)

        ring_buffer_clear(rb)
        XCTAssertEqual(ring_buffer_row_count(rb), 0)
        XCTAssertEqual(ring_buffer_bytes_used(rb), 0)
    }

    func testAppendFailsWhenSingleRowExceedsMaxCapacity() {
        let rb = ring_buffer_create_sized(8, 16)
        XCTAssertNotNil(rb)
        defer { ring_buffer_destroy(rb) }

        let row: [UInt8] = Array(repeating: 1, count: 32)
        let result = row.withUnsafeBufferPointer {
            ring_buffer_append_row(rb, $0.baseAddress, UInt32($0.count), false)
        }

        XCTAssertEqual(result, -1)
        XCTAssertEqual(ring_buffer_row_count(rb), 0)
    }

    func testBufferGrowsBeyondInitialCapacityWhenNeeded() {
        let rb = ring_buffer_create_sized(8, 64)
        XCTAssertNotNil(rb)
        defer { ring_buffer_destroy(rb) }

        let row: [UInt8] = Array(repeating: 7, count: 20)
        row.withUnsafeBufferPointer { pointer in
            XCTAssertGreaterThanOrEqual(ring_buffer_append_row(rb, pointer.baseAddress, UInt32(pointer.count), false), 0)
        }

        XCTAssertGreaterThan(ring_buffer_capacity(rb), 8)
        XCTAssertLessThanOrEqual(ring_buffer_capacity(rb), 64)
    }

    func testRowIndexGrowsForManySmallRowsWithoutEarlyEviction() {
        let rb = ring_buffer_create_sized(64, 64)
        XCTAssertNotNil(rb)
        defer { ring_buffer_destroy(rb) }

        let initialRowCapacity = ring_buffer_row_index_capacity(rb)
        XCTAssertGreaterThan(initialRowCapacity, 0)

        let row: [UInt8] = [7]
        for _ in 0..<(Int(initialRowCapacity) + 8) {
            row.withUnsafeBufferPointer { pointer in
                XCTAssertGreaterThanOrEqual(ring_buffer_append_row(rb, pointer.baseAddress, UInt32(pointer.count), false), 0)
            }
        }

        XCTAssertEqual(ring_buffer_row_count(rb), initialRowCapacity + 8)
        XCTAssertGreaterThan(ring_buffer_row_index_capacity(rb), initialRowCapacity)
        XCTAssertEqual(ring_buffer_bytes_used(rb), size_t(ring_buffer_row_count(rb)))
    }

    func testBatchAppendRowsGrowsRowIndexWithoutPerRowEviction() {
        let rb = ring_buffer_create_sized(512, 512)
        XCTAssertNotNil(rb)
        defer { ring_buffer_destroy(rb) }

        let rowCount = 96
        let payload = Array(repeating: UInt8(ascii: "x"), count: rowCount)
        let offsets = (0..<rowCount).map(UInt32.init)
        let lengths = Array(repeating: UInt32(1), count: rowCount)
        let continuations = Array(repeating: false, count: rowCount)

        let result = payload.withUnsafeBufferPointer { payloadPointer in
            offsets.withUnsafeBufferPointer { offsetsPointer in
                lengths.withUnsafeBufferPointer { lengthsPointer in
                    continuations.withUnsafeBufferPointer { continuationPointer in
                        ring_buffer_append_rows(
                            rb,
                            payloadPointer.baseAddress,
                            offsetsPointer.baseAddress,
                            lengthsPointer.baseAddress,
                            continuationPointer.baseAddress,
                            UInt32(rowCount)
                        )
                    }
                }
            }
        }

        XCTAssertGreaterThanOrEqual(result, 0)
        XCTAssertEqual(ring_buffer_row_count(rb), UInt32(rowCount))
        XCTAssertGreaterThanOrEqual(ring_buffer_row_index_capacity(rb), UInt32(rowCount))
        XCTAssertEqual(ring_buffer_bytes_used(rb), size_t(rowCount))
    }

    func testBatchAppendRowsOverSmallBudgetStillRetainsNewestRowsByEvictingOldest() {
        let rb = ring_buffer_create_sized(8, 8)
        XCTAssertNotNil(rb)
        defer { ring_buffer_destroy(rb) }

        let payload: [UInt8] = [0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3]
        let offsets: [UInt32] = [0, 4, 8, 12]
        let lengths: [UInt32] = [4, 4, 4, 4]
        let continuations = Array(repeating: false, count: 4)

        let result = payload.withUnsafeBufferPointer { payloadPointer in
            offsets.withUnsafeBufferPointer { offsetsPointer in
                lengths.withUnsafeBufferPointer { lengthsPointer in
                    continuations.withUnsafeBufferPointer { continuationPointer in
                        ring_buffer_append_rows(
                            rb,
                            payloadPointer.baseAddress,
                            offsetsPointer.baseAddress,
                            lengthsPointer.baseAddress,
                            continuationPointer.baseAddress,
                            4
                        )
                    }
                }
            }
        }

        XCTAssertGreaterThanOrEqual(result, 0)
        XCTAssertEqual(ring_buffer_row_count(rb), 2)

        XCTAssertEqual(readRow(rb, 0)?.bytes, [2, 2, 2, 2])
        XCTAssertEqual(readRow(rb, 1)?.bytes, [3, 3, 3, 3])
    }

    func testInitialRowIndexCapacityStartsAtSoftLimitInsteadOfScalingWithInitialBytes() {
        let rb = ring_buffer_create_sized(2 * 1024 * 1024, 2 * 1024 * 1024)
        XCTAssertNotNil(rb)
        defer { ring_buffer_destroy(rb) }

        XCTAssertEqual(ring_buffer_row_index_capacity(rb), 64)
    }

    func testHeapBackedBufferDefersDataAllocationUntilFirstAppend() {
        let rb = ring_buffer_create_sized(2 * 1024 * 1024, 2 * 1024 * 1024)
        XCTAssertNotNil(rb)
        defer { ring_buffer_destroy(rb) }

        XCTAssertNil(rb?.pointee.data)
        XCTAssertNil(rb?.pointee.rows)
        XCTAssertEqual(ring_buffer_row_count(rb), 0)
        XCTAssertEqual(ring_buffer_bytes_used(rb), 0)

        let row: [UInt8] = [1, 2, 3, 4]
        row.withUnsafeBufferPointer { pointer in
            XCTAssertGreaterThanOrEqual(ring_buffer_append_row(rb, pointer.baseAddress, UInt32(pointer.count), false), 0)
        }

        XCTAssertNotNil(rb?.pointee.data)
        XCTAssertNotNil(rb?.pointee.rows)
        XCTAssertEqual(ring_buffer_row_count(rb), 1)
        XCTAssertEqual(ring_buffer_bytes_used(rb), 4)
    }

    func testMmapBackedBufferDefersDataAndRowAllocationUntilFirstAppend() throws {
        let tempRoot = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let path = tempRoot.appendingPathComponent("scrollback.bin").path
        let rb = ring_buffer_create_mmap_sized(path, 2 * 1024 * 1024, 2 * 1024 * 1024)
        XCTAssertNotNil(rb)
        defer { ring_buffer_destroy(rb) }

        XCTAssertEqual(ring_buffer_capacity(rb), 0)
        XCTAssertEqual(ring_buffer_row_index_capacity(rb), 0)
        XCTAssertNil(rb?.pointee.data)
        XCTAssertNil(rb?.pointee.rows)

        let row: [UInt8] = [1, 2, 3, 4]
        row.withUnsafeBufferPointer { pointer in
            XCTAssertGreaterThanOrEqual(ring_buffer_append_row(rb, pointer.baseAddress, UInt32(pointer.count), false), 0)
        }

        XCTAssertEqual(ring_buffer_capacity(rb), 2 * 1024 * 1024)
        XCTAssertEqual(ring_buffer_row_index_capacity(rb), 64)
        XCTAssertNotNil(rb?.pointee.data)
        XCTAssertNotNil(rb?.pointee.rows)
    }

    func testHeapBackedClearReleasesLazyAllocatedRowIndexStorage() {
        let rb = ring_buffer_create_sized(2 * 1024 * 1024, 2 * 1024 * 1024)
        XCTAssertNotNil(rb)
        defer { ring_buffer_destroy(rb) }

        let row: [UInt8] = [1, 2, 3, 4]
        row.withUnsafeBufferPointer { pointer in
            XCTAssertGreaterThanOrEqual(ring_buffer_append_row(rb, pointer.baseAddress, UInt32(pointer.count), false), 0)
        }

        XCTAssertNotNil(rb?.pointee.rows)
        XCTAssertEqual(ring_buffer_row_count(rb), 1)

        ring_buffer_clear(rb)

        XCTAssertNil(rb?.pointee.rows)
        XCTAssertEqual(ring_buffer_row_count(rb), 0)
        XCTAssertEqual(ring_buffer_row_index_capacity(rb), 64)
    }

    func testHeapBackedClearReleasesLazyAllocatedDataStorage() {
        let rb = ring_buffer_create_sized(2 * 1024 * 1024, 2 * 1024 * 1024)
        XCTAssertNotNil(rb)
        defer { ring_buffer_destroy(rb) }

        let row: [UInt8] = [1, 2, 3, 4]
        row.withUnsafeBufferPointer { pointer in
            XCTAssertGreaterThanOrEqual(ring_buffer_append_row(rb, pointer.baseAddress, UInt32(pointer.count), false), 0)
        }

        XCTAssertNotNil(rb?.pointee.data)
        XCTAssertEqual(ring_buffer_row_count(rb), 1)

        ring_buffer_clear(rb)

        XCTAssertNil(rb?.pointee.data)
        XCTAssertEqual(ring_buffer_capacity(rb), 2 * 1024 * 1024)
        XCTAssertEqual(ring_buffer_row_count(rb), 0)
        XCTAssertEqual(ring_buffer_bytes_used(rb), 0)
    }

    func testClearShrinksHeapBufferBackToInitialCapacity() {
        let rb = ring_buffer_create_sized(8, 64)
        XCTAssertNotNil(rb)
        defer { ring_buffer_destroy(rb) }

        let row: [UInt8] = Array(repeating: 1, count: 20)
        row.withUnsafeBufferPointer { pointer in
            _ = ring_buffer_append_row(rb, pointer.baseAddress, UInt32(pointer.count), false)
        }
        XCTAssertEqual(ring_buffer_capacity(rb), 32)

        ring_buffer_clear(rb)

        XCTAssertEqual(ring_buffer_capacity(rb), 8)
        XCTAssertEqual(ring_buffer_row_count(rb), 0)
        XCTAssertEqual(ring_buffer_bytes_used(rb), 0)
    }

    func testWrappedRowReadReturnsBothSegmentsWithoutMutatingBuffer() {
        let rb = ring_buffer_create_sized(8, 8)
        XCTAssertNotNil(rb)
        defer { ring_buffer_destroy(rb) }

        let seedRow: [UInt8] = [1]
        seedRow.withUnsafeBufferPointer { pointer in
            XCTAssertGreaterThanOrEqual(ring_buffer_append_row(rb, pointer.baseAddress, UInt32(pointer.count), false), 0)
        }

        overwriteBufferWithWrappedSingleRow(rb!, bytes: [9, 8, 7, 6], offset: 6)

        func snapshot() -> Data {
            Data(bytes: UnsafeRawPointer(rb!), count: MemoryLayout<RingBuffer>.size)
                + Data(bytes: rb!.pointee.data, count: Int(rb!.pointee.data_capacity))
        }
        let before = snapshot()
        var first: UnsafePointer<UInt8>?
        var firstLength: UInt32 = 0
        var second: UnsafePointer<UInt8>?
        var secondLength: UInt32 = 0
        XCTAssertTrue(ring_buffer_get_row(rb, 0, &first, &firstLength, &second, &secondLength, nil))
        XCTAssertEqual(firstLength, 2)
        XCTAssertEqual(secondLength, 2)
        XCTAssertEqual(first, UnsafePointer(rb!.pointee.data + 6))
        XCTAssertEqual(second, UnsafePointer(rb!.pointee.data))
        XCTAssertEqual(readRow(rb, 0)?.bytes, [9, 8, 7, 6])
        XCTAssertEqual(snapshot(), before,
                       "reads must not mutate the ring buffer: concurrent readers share it")
    }

    func testClearShrinksHeapRowIndexBackToInitialCapacity() {
        let rb = ring_buffer_create_sized(64, 64)
        XCTAssertNotNil(rb)
        defer { ring_buffer_destroy(rb) }

        let initialRowCapacity = ring_buffer_row_index_capacity(rb)
        let row: [UInt8] = [2]
        for _ in 0..<(Int(initialRowCapacity) + 8) {
            row.withUnsafeBufferPointer { pointer in
                _ = ring_buffer_append_row(rb, pointer.baseAddress, UInt32(pointer.count), false)
            }
        }
        XCTAssertGreaterThan(ring_buffer_row_index_capacity(rb), initialRowCapacity)

        ring_buffer_clear(rb)

        XCTAssertEqual(ring_buffer_row_index_capacity(rb), initialRowCapacity)
        XCTAssertEqual(ring_buffer_row_count(rb), 0)
    }

    func testLowUsageAppendPathShrinksBufferAfterPeakUsageDrops() {
        let rb = ring_buffer_create_sized(8, 64)
        XCTAssertNotNil(rb)
        defer { ring_buffer_destroy(rb) }

        let largeRow: [UInt8] = Array(repeating: 9, count: 61)
        largeRow.withUnsafeBufferPointer { pointer in
            XCTAssertGreaterThanOrEqual(ring_buffer_append_row(rb, pointer.baseAddress, UInt32(pointer.count), false), 0)
        }
        XCTAssertEqual(ring_buffer_capacity(rb), 64)

        let smallRow: [UInt8] = [1]
        for _ in 0..<4 {
            smallRow.withUnsafeBufferPointer { pointer in
                XCTAssertGreaterThanOrEqual(ring_buffer_append_row(rb, pointer.baseAddress, UInt32(pointer.count), false), 0)
            }
        }

        XCTAssertEqual(ring_buffer_capacity(rb), 32)
        XCTAssertEqual(ring_buffer_row_count(rb), 4)
        XCTAssertEqual(ring_buffer_bytes_used(rb), 4)
    }

    func testLowUsageAppendPathShrinksRowIndexAfterPeakRowCountDrops() {
        let rb = ring_buffer_create_sized(64, 64)
        XCTAssertNotNil(rb)
        defer { ring_buffer_destroy(rb) }

        let initialRowCapacity = ring_buffer_row_index_capacity(rb)
        let singleByteRow: [UInt8] = [1]
        for _ in 0..<(Int(initialRowCapacity) + 16) {
            singleByteRow.withUnsafeBufferPointer { pointer in
                XCTAssertGreaterThanOrEqual(ring_buffer_append_row(rb, pointer.baseAddress, UInt32(pointer.count), false), 0)
            }
        }
        XCTAssertGreaterThan(ring_buffer_row_index_capacity(rb), initialRowCapacity)

        ring_buffer_clear(rb)
        XCTAssertEqual(ring_buffer_row_index_capacity(rb), initialRowCapacity)

        let largeRow: [UInt8] = Array(repeating: 9, count: 61)
        largeRow.withUnsafeBufferPointer { pointer in
            XCTAssertGreaterThanOrEqual(ring_buffer_append_row(rb, pointer.baseAddress, UInt32(pointer.count), false), 0)
        }
        for _ in 0..<4 {
            singleByteRow.withUnsafeBufferPointer { pointer in
                XCTAssertGreaterThanOrEqual(ring_buffer_append_row(rb, pointer.baseAddress, UInt32(pointer.count), false), 0)
            }
        }

        XCTAssertEqual(ring_buffer_row_count(rb), 4)
        XCTAssertEqual(ring_buffer_row_index_capacity(rb), initialRowCapacity)
    }

    func testCompactDoesNotShrinkWhenUsageRemainsAboveThreshold() {
        let rb = ring_buffer_create_sized(8, 64)
        XCTAssertNotNil(rb)
        defer { ring_buffer_destroy(rb) }

        let row: [UInt8] = Array(repeating: 9, count: 61)
        row.withUnsafeBufferPointer { pointer in
            XCTAssertGreaterThanOrEqual(ring_buffer_append_row(rb, pointer.baseAddress, UInt32(pointer.count), false), 0)
        }
        XCTAssertEqual(ring_buffer_capacity(rb), 64)

        XCTAssertFalse(ring_buffer_compact(rb))
        XCTAssertEqual(ring_buffer_capacity(rb), 64)
        XCTAssertEqual(ring_buffer_row_count(rb), 1)
    }

    func testCompactShrinksUnderutilizedHeapBufferAndPreservesRows() {
        let rb = ring_buffer_create_sized(8, 64)
        XCTAssertNotNil(rb)
        defer { ring_buffer_destroy(rb) }

        let largeRow: [UInt8] = Array(repeating: 1, count: 20)
        largeRow.withUnsafeBufferPointer { pointer in
            XCTAssertGreaterThanOrEqual(ring_buffer_append_row(rb, pointer.baseAddress, UInt32(pointer.count), false), 0)
        }
        XCTAssertEqual(ring_buffer_capacity(rb), 32)

        overwriteBufferWithSingleByteRow(rb!, byte: 42)
        XCTAssertTrue(ring_buffer_compact(rb))
        XCTAssertEqual(ring_buffer_capacity(rb), 8)
        XCTAssertEqual(ring_buffer_row_count(rb), 1)
        XCTAssertEqual(ring_buffer_bytes_used(rb), 1)

        XCTAssertEqual(readRow(rb, 0)?.bytes, [42])
    }

    func testCompactUnwrapsWrappedRowIntoOneSegment() {
        let rb = ring_buffer_create_sized(8, 64)
        XCTAssertNotNil(rb)
        defer { ring_buffer_destroy(rb) }

        let largeRow: [UInt8] = Array(repeating: 1, count: 61)
        largeRow.withUnsafeBufferPointer { pointer in
            XCTAssertGreaterThanOrEqual(ring_buffer_append_row(rb, pointer.baseAddress, UInt32(pointer.count), false), 0)
        }
        XCTAssertEqual(ring_buffer_capacity(rb), 64)

        overwriteBufferWithWrappedSingleRow(rb!, bytes: [4, 3, 2, 1], offset: 62)

        XCTAssertEqual(readRow(rb, 0)?.bytes, [4, 3, 2, 1])

        XCTAssertTrue(ring_buffer_compact(rb))

        var secondLength: UInt32 = 99
        XCTAssertTrue(ring_buffer_get_row(rb, 0, nil, nil, nil, &secondLength, nil))
        XCTAssertEqual(secondLength, 0, "a repacked row is contiguous")
        XCTAssertEqual(readRow(rb, 0)?.bytes, [4, 3, 2, 1])
    }

    func testCompactShrinksUnderutilizedMmapBufferAndRowsWhilePreservingRows() throws {
        let tempRoot = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let path = tempRoot.appendingPathComponent("scrollback.bin").path
        let rb = ring_buffer_create_mmap_sized(path, 8, 64)
        XCTAssertNotNil(rb)
        defer { ring_buffer_destroy(rb) }

        let initialRowCapacity: UInt32 = 16
        let oneByteRow: [UInt8] = [7]
        for _ in 0..<(Int(initialRowCapacity) + 8) {
            oneByteRow.withUnsafeBufferPointer { pointer in
                XCTAssertGreaterThanOrEqual(ring_buffer_append_row(rb, pointer.baseAddress, UInt32(pointer.count), false), 0)
            }
        }
        XCTAssertGreaterThan(ring_buffer_row_index_capacity(rb), initialRowCapacity)

        overwriteBufferWithSingleByteRow(rb!, byte: 99)
        XCTAssertTrue(ring_buffer_compact(rb))
        XCTAssertEqual(ring_buffer_capacity(rb), 8)
        XCTAssertEqual(ring_buffer_row_index_capacity(rb), initialRowCapacity)
        XCTAssertEqual(ring_buffer_row_count(rb), 1)

        XCTAssertEqual(readRow(rb, 0)?.bytes, [99])
    }

    func testMmapBackedBufferPersistsRowsAcrossReopen() throws {
        let tempRoot = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let path = tempRoot.appendingPathComponent("scrollback.bin").path
        do {
            let rb = ring_buffer_create_mmap_sized(path, 64, 64)
            XCTAssertNotNil(rb)
            defer { ring_buffer_destroy(rb) }

            let row: [UInt8] = [9, 8, 7]
            row.withUnsafeBufferPointer { pointer in
                _ = ring_buffer_append_row(rb, pointer.baseAddress, UInt32(pointer.count), true)
            }
        }

        let reopened = ring_buffer_create_mmap_sized(path, 64, 64)
        XCTAssertNotNil(reopened)
        defer { ring_buffer_destroy(reopened) }

        let row = readRow(reopened, 0)
        XCTAssertEqual(row?.bytes, [9, 8, 7])
        XCTAssertEqual(row?.continuation, true)
    }

    func testDestroyAndUnlinkRemovesMmapBackingFile() throws {
        let tempRoot = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let path = tempRoot.appendingPathComponent("scrollback.bin").path
        let rb = ring_buffer_create_mmap_sized(path, 64, 64)
        XCTAssertNotNil(rb)

        ring_buffer_destroy_and_unlink(rb)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
    }

    func testClearShrinksMmapBufferBackToInitialCapacity() throws {
        let tempRoot = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let path = tempRoot.appendingPathComponent("scrollback.bin").path
        let rb = ring_buffer_create_mmap_sized(path, 8, 64)
        XCTAssertNotNil(rb)
        defer { ring_buffer_destroy(rb) }

        let row: [UInt8] = Array(repeating: 4, count: 20)
        row.withUnsafeBufferPointer { pointer in
            _ = ring_buffer_append_row(rb, pointer.baseAddress, UInt32(pointer.count), false)
        }
        XCTAssertEqual(ring_buffer_capacity(rb), 32)

        ring_buffer_clear(rb)

        XCTAssertEqual(ring_buffer_capacity(rb), 0)
        XCTAssertEqual(ring_buffer_row_index_capacity(rb), 0)
        XCTAssertEqual(ring_buffer_row_count(rb), 0)
        XCTAssertEqual(ring_buffer_bytes_used(rb), 0)
    }

    func testMmapBackedRowIndexGrowthPersistsAcrossReopen() throws {
        let tempRoot = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let path = tempRoot.appendingPathComponent("scrollback.bin").path
        let initialRowCapacity: UInt32
        do {
            let rb = ring_buffer_create_mmap_sized(path, 64, 64)
            XCTAssertNotNil(rb)
            defer { ring_buffer_destroy(rb) }

            initialRowCapacity = 16
            let row: [UInt8] = [3]
            for _ in 0..<(Int(initialRowCapacity) + 8) {
                row.withUnsafeBufferPointer { pointer in
                    XCTAssertGreaterThanOrEqual(ring_buffer_append_row(rb, pointer.baseAddress, UInt32(pointer.count), false), 0)
                }
            }
            XCTAssertGreaterThan(ring_buffer_row_index_capacity(rb), initialRowCapacity)
        }

        let reopened = ring_buffer_create_mmap_sized(path, 64, 64)
        XCTAssertNotNil(reopened)
        defer { ring_buffer_destroy(reopened) }

        XCTAssertGreaterThan(ring_buffer_row_index_capacity(reopened), initialRowCapacity)
        XCTAssertEqual(ring_buffer_row_count(reopened), initialRowCapacity + 8)
    }

    func testClearShrinksMmapRowIndexBackToInitialCapacity() throws {
        let tempRoot = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let path = tempRoot.appendingPathComponent("scrollback.bin").path
        let rb = ring_buffer_create_mmap_sized(path, 64, 64)
        XCTAssertNotNil(rb)
        defer { ring_buffer_destroy(rb) }

        let initialRowCapacity: UInt32 = 16
        let row: [UInt8] = [5]
        for _ in 0..<(Int(initialRowCapacity) + 8) {
            row.withUnsafeBufferPointer { pointer in
                _ = ring_buffer_append_row(rb, pointer.baseAddress, UInt32(pointer.count), false)
            }
        }
        XCTAssertGreaterThan(ring_buffer_row_index_capacity(rb), initialRowCapacity)

        ring_buffer_clear(rb)

        XCTAssertEqual(ring_buffer_row_index_capacity(rb), 0)
        XCTAssertEqual(ring_buffer_row_count(rb), 0)
    }

    func testClearedMmapBackedBufferReopensAsLazyEmptyMapping() throws {
        let tempRoot = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let path = tempRoot.appendingPathComponent("scrollback.bin").path
        do {
            let rb = ring_buffer_create_mmap_sized(path, 64, 64)
            XCTAssertNotNil(rb)
            defer { ring_buffer_destroy(rb) }

            let row: [UInt8] = [1, 2, 3]
            row.withUnsafeBufferPointer { pointer in
                XCTAssertGreaterThanOrEqual(ring_buffer_append_row(rb, pointer.baseAddress, UInt32(pointer.count), false), 0)
            }
            ring_buffer_clear(rb)
            XCTAssertEqual(ring_buffer_capacity(rb), 0)
            XCTAssertEqual(ring_buffer_row_index_capacity(rb), 0)
        }

        let reopened = ring_buffer_create_mmap_sized(path, 64, 64)
        XCTAssertNotNil(reopened)
        defer { ring_buffer_destroy(reopened) }

        XCTAssertEqual(ring_buffer_capacity(reopened), 0)
        XCTAssertEqual(ring_buffer_row_index_capacity(reopened), 0)
        XCTAssertEqual(ring_buffer_row_count(reopened), 0)
        XCTAssertNil(reopened?.pointee.data)
        XCTAssertNil(reopened?.pointee.rows)
    }

    func testGetRowReturnsFalseForOutOfRangeIndex() {
        let rb = ring_buffer_create_sized(64, 64)
        XCTAssertNotNil(rb)
        defer { ring_buffer_destroy(rb) }

        XCTAssertNil(readRow(rb, 0))
    }

    func testAppendZeroLengthRowIsRejected() {
        let rb = ring_buffer_create_sized(64, 64)
        XCTAssertNotNil(rb)
        defer { ring_buffer_destroy(rb) }

        XCTAssertEqual(ring_buffer_append_row(rb, nil, 0, false), -1)
        XCTAssertEqual(ring_buffer_row_count(rb), 0)
    }

    /// Global row addresses used by selection, search and MCP text capture are
    /// `evicted + rowIndex`. They are only stable if the evicted count is a true
    /// cumulative counter. It used to be `row_head`, which every heap repack
    /// (row index growth, data growth, shrink after eviction, compaction)
    /// reset to 0, shifting every global row while output was streaming.
    func testEvictedRowCountIsCumulativeAcrossGrowthShrinkAndCompaction() {
        let rb = ring_buffer_create_sized(64, 512)
        XCTAssertNotNil(rb)
        defer { ring_buffer_destroy(rb) }

        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        func nextLength() -> Int {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            let roll = Int(state >> 33) % 100
            if roll < 70 { return 1 + roll % 4 }       // blank-ish / short rows
            if roll < 95 { return 8 + roll % 24 }      // regular rows
            return 200 + roll                          // long rows forcing bulk eviction
        }

        var appended: UInt64 = 0
        var previousEvicted: UInt64 = 0
        let payload = [UInt8](repeating: 0x41, count: 512)
        for step in 0..<5_000 {
            let length = nextLength()
            payload.withUnsafeBufferPointer { pointer in
                XCTAssertGreaterThanOrEqual(
                    ring_buffer_append_row(rb, pointer.baseAddress, UInt32(length), false), 0)
            }
            appended += 1
            if step % 97 == 0 {
                _ = ring_buffer_compact(rb)
            }

            let evicted = ring_buffer_evicted_rows(rb)
            let liveRows = UInt64(ring_buffer_row_count(rb))
            XCTAssertGreaterThanOrEqual(evicted, previousEvicted, "evicted count went backwards at step \(step)")
            XCTAssertEqual(evicted + liveRows, appended,
                           "evicted + live rows must equal appended rows at step \(step)")
            guard evicted >= previousEvicted, evicted + liveRows == appended else { return }
            previousEvicted = evicted
        }
        XCTAssertGreaterThan(previousEvicted, 0, "fixture must exercise eviction")

        let liveRows = UInt64(ring_buffer_row_count(rb))
        ring_buffer_clear(rb)
        XCTAssertEqual(ring_buffer_row_count(rb), 0)
        XCTAssertEqual(ring_buffer_evicted_rows(rb), previousEvicted + liveRows,
                       "clearing discards live rows, so they count as evicted")
    }

    func testPopLastRowRemovesNewestRowsAcrossWrapAndZeroesStorageWithoutIncrementingEvicted() throws {
        // Heap-backed ring buffer with wraparound across data_capacity boundary
        let rb = ring_buffer_create_sized(12, 12)
        XCTAssertNotNil(rb)
        defer { ring_buffer_destroy(rb) }

        XCTAssertFalse(ring_buffer_pop_last_row(rb), "popping an empty ring buffer returns false")

        let rowsToWrite: [[UInt8]] = [
            [1, 1, 1, 1, 1], // offset 0..5
            [2, 2, 2, 2, 2], // offset 5..10
            [3, 3, 3, 3, 3], // evicts row 0; wraps offset 10..12 + 0..3
        ]
        for (idx, row) in rowsToWrite.enumerated() {
            row.withUnsafeBufferPointer { ptr in
                XCTAssertGreaterThanOrEqual(
                    ring_buffer_append_row(rb, ptr.baseAddress, UInt32(ptr.count), idx == 2),
                    0
                )
            }
        }

        let evictedBeforePop = ring_buffer_evicted_rows(rb)
        XCTAssertEqual(ring_buffer_row_count(rb), 2)
        XCTAssertEqual(readRow(rb, 0)?.bytes, [2, 2, 2, 2, 2])
        XCTAssertEqual(readRow(rb, 1)?.bytes, [3, 3, 3, 3, 3])
        XCTAssertEqual(readRow(rb, 1)?.continuation, true)

        // Pop the wrapped newest row
        XCTAssertTrue(ring_buffer_pop_last_row(rb))
        XCTAssertEqual(ring_buffer_row_count(rb), 1)
        XCTAssertEqual(ring_buffer_bytes_used(rb), 5)
        XCTAssertEqual(ring_buffer_evicted_rows(rb), evictedBeforePop, "pop must not increment evicted_rows")
        XCTAssertEqual(readRow(rb, 0)?.bytes, [2, 2, 2, 2, 2])
        XCTAssertNil(readRow(rb, 1))
        // Popped bytes across the wrap boundary must be zeroed
        XCTAssertEqual(rb!.pointee.data[10], 0)
        XCTAssertEqual(rb!.pointee.data[11], 0)
        XCTAssertEqual(rb!.pointee.data[0], 0)
        XCTAssertEqual(rb!.pointee.data[1], 0)
        XCTAssertEqual(rb!.pointee.data[2], 0)

        // Appending after pop reuses the rewound tail cleanly
        let row4: [UInt8] = [4, 4, 4, 4]
        row4.withUnsafeBufferPointer { ptr in
            XCTAssertGreaterThanOrEqual(ring_buffer_append_row(rb, ptr.baseAddress, UInt32(ptr.count), false), 0)
        }
        XCTAssertEqual(ring_buffer_row_count(rb), 2)
        XCTAssertEqual(readRow(rb, 0)?.bytes, [2, 2, 2, 2, 2])
        XCTAssertEqual(readRow(rb, 1)?.bytes, [4, 4, 4, 4])

        XCTAssertTrue(ring_buffer_pop_last_row(rb))
        XCTAssertTrue(ring_buffer_pop_last_row(rb))
        XCTAssertFalse(ring_buffer_pop_last_row(rb))
        XCTAssertEqual(ring_buffer_row_count(rb), 0)
        XCTAssertEqual(ring_buffer_bytes_used(rb), 0)

        // Verify mmap-backed pop syncs header cleanly
        let tmpPath = FileManager.default.temporaryDirectory
            .appendingPathComponent("ring_pop_\(UUID().uuidString).sb").path
        defer { try? FileManager.default.removeItem(atPath: tmpPath) }
        let mmapRB = ring_buffer_create_mmap_sized(tmpPath, 4096, 4096)
        XCTAssertNotNil(mmapRB)
        let sampleA: [UInt8] = [10, 20, 30]
        let sampleB: [UInt8] = [40, 50, 60]
        sampleA.withUnsafeBufferPointer { _ = ring_buffer_append_row(mmapRB, $0.baseAddress, 3, false) }
        sampleB.withUnsafeBufferPointer { _ = ring_buffer_append_row(mmapRB, $0.baseAddress, 3, true) }
        XCTAssertTrue(ring_buffer_pop_last_row(mmapRB))
        XCTAssertEqual(ring_buffer_row_count(mmapRB), 1)
        ring_buffer_destroy(mmapRB)

        let reopened = ring_buffer_create_mmap_sized(tmpPath, 4096, 4096)
        XCTAssertNotNil(reopened)
        defer { ring_buffer_destroy_and_unlink(reopened) }
        XCTAssertEqual(ring_buffer_row_count(reopened), 1)
        XCTAssertEqual(readRow(reopened, 0)?.bytes, sampleA)
    }
}
