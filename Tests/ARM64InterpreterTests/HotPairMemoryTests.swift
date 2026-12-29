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
}
