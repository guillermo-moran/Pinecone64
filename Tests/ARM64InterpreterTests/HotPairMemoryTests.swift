import ARM64VizNative
import XCTest

final class HotPairMemoryTests: XCTestCase {
    private final class Mapping {
        var base: UInt64 = 0
        var writable = true
    }

    private func withMemory(_ body: (OpaquePointer, UnsafeMutableRawPointer, Mapping) -> Void) throws {
        let memory = try XCTUnwrap(avz_guest_memory_create(0x2008))
        defer { avz_guest_memory_destroy(memory) }
        let mapping = Mapping()
        let translate: AVZNativeMemoryTranslateRAMCallback = { context, address, _, write, output in
            guard let context, let output else { return 0 }
            let current = Unmanaged<Mapping>.fromOpaque(context).takeUnretainedValue()
            guard write == 0 || current.writable else { return 0 }
            output.pointee = current.base + address
            return 1
        }
        let path = try XCTUnwrap(avz_native_memory_fast_path_create(
            avz_guest_memory_bytes(memory), 0, 0x2008, nil,
            Unmanaged.passUnretained(mapping).toOpaque(), translate,
            nil, nil, nil, nil, nil, nil, nil, nil, nil, nil))
        defer { avz_native_memory_fast_path_destroy(path) }
        XCTAssertEqual(avz_native_memory_fast_path_set_guest_memory(path, memory), 1)
        body(memory, UnsafeMutableRawPointer(path), mapping)
    }

    func testWarmPairsRespectBroadcastRemapAndPermissions() throws {
        try withMemory { memory, path, mapping in
            var first: UInt64 = 0, second: UInt64 = 0
            for width: UInt8 in [4, 8] {
                let address = UInt64(width) * 32
                for value: UInt64 in [1, 2] {
                    XCTAssertEqual(avz_native_fast_memory_write_pair(path, address, width, value, value+1), 1)
                    XCTAssertEqual(avz_native_fast_memory_read_pair(path, address, width, &first, &second), 1)
                    XCTAssertEqual([first, second], [value, value+1])
                }
                mapping.base = 0x1000
                mapping.writable = false
                avz_guest_memory_invalidate_translations(memory)
                XCTAssertEqual(avz_native_fast_memory_write_pair(path, address, width, 7, 8), 0)
                XCTAssertEqual(avz_native_fast_memory_read_pair(path, address, width, &first, &second), 1)
                XCTAssertEqual([first, second], [0, 0])
                mapping.base = 0
                mapping.writable = true
                avz_guest_memory_invalidate_translations(memory)
                XCTAssertEqual(avz_native_fast_memory_read_pair(path, address, width, &first, &second), 1)
                XCTAssertEqual([first, second], [2, 3])
            }
        }
    }

    func testWarmPairCannotOverrunRAMOrSkipCodeInvalidation() throws {
        try withMemory { memory, path, _ in
            var first: UInt64 = 0, second: UInt64 = 0
            XCTAssertEqual(avz_native_fast_memory_write_pair(path, 0x1ff8, 8, 11, 22), 1)
            XCTAssertEqual(avz_native_fast_memory_read_pair(path, 0x1ff8, 8, &first, &second), 1)
            XCTAssertEqual(avz_native_fast_memory_write_pair(path, 0x2000, 8, 33, 44), 0)
            XCTAssertEqual(avz_native_fast_memory_read_pair(path, 0x2000, 8, &first, &second), 0)
            XCTAssertEqual([first, second], [11, 22])
            XCTAssertEqual(avz_native_fast_memory_read(path, 0x2000, 8, &first), 1)
            XCTAssertEqual(first, 22)
            avz_guest_memory_mark_code_page(memory, 0x1000, 0)
            let epoch = avz_guest_memory_code_mutation_epoch(memory)
            XCTAssertEqual(avz_native_fast_memory_write_pair(path, 0x1ff0, 8, 55, 66), 1)
            XCTAssertGreaterThan(avz_guest_memory_code_mutation_epoch(memory), epoch)
        }
    }

    func testObservedPairCommitsOnceAndInvalidatesSecondGranule() throws {
        try withMemory { memory, path, _ in
            // Warm the writable page before any observations. The second
            // element starts a different 16-byte exclusive granule.
            XCTAssertEqual(avz_native_fast_memory_write_pair(path, 8, 8, 1, 2), 1)
            var value: UInt64 = 0, generation: UInt64 = 0
            XCTAssertEqual(avz_native_fast_memory_exclusive_read(path, 16, 8, &value, &generation), 1)
            XCTAssertEqual(value, 2)
            let before = avz_guest_memory_advance_dirty_epoch(memory)
            // Even a same-value store breaks the reservation.
            XCTAssertEqual(avz_native_fast_memory_write_pair(path, 8, 8, 3, 2), 1)
            XCTAssertEqual(avz_native_fast_memory_exclusive_write(path, 16, 8, 99, generation), 0)
            let after = avz_guest_memory_advance_dirty_epoch(memory)
            var range = AVZGuestDirtyRange()
            XCTAssertEqual(avz_guest_memory_dirty_ranges(memory, 0, 8192, before, after, &range, 1), 1)
            XCTAssertEqual(range.offset, 0)
            XCTAssertEqual(range.length, 4096)

            // The same cached mapping can gain host observers and become code.
            XCTAssertEqual(avz_guest_memory_register_host_range(memory, 0, 32), 1)
            avz_guest_memory_mark_code_page(memory, 0, 0)
            let epoch = avz_guest_memory_code_mutation_epoch(memory)
            let stats = avz_native_memory_fast_path_statistics(OpaquePointer(path))
            XCTAssertEqual(avz_native_fast_memory_write_pair(path, 8, 8, 5, 6), 1)
            let next = avz_native_memory_fast_path_statistics(OpaquePointer(path))
            XCTAssertEqual(next.write_tlb_hits, stats.write_tlb_hits + 1)
            XCTAssertEqual(next.write_hits, stats.write_hits + 2)
            XCTAssertGreaterThan(avz_guest_memory_code_mutation_epoch(memory), epoch)
            var second: UInt64 = 0
            XCTAssertEqual(avz_native_fast_memory_read_pair(path, 8, 8, &value, &second), 1)
            XCTAssertEqual([value, second], [5, 6])
        }
    }
}
