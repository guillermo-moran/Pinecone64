import XCTest
import ARM64VizNative

final class TraceLookupTests: XCTestCase {
    func testCollidingTracePCsSurviveFrontMissAndRejectRewrittenCode() throws {
        let memory = try XCTUnwrap(avz_guest_memory_create(0x20000))
        defer { avz_guest_memory_destroy(memory) }
        let bytes = try XCTUnwrap(avz_guest_memory_bytes(memory))
        // All five PCs map to front slot 239 and trace set 180 at EL0.
        let starts = [0x47b4, 0x77b0, 0x12398, 0x13398, 0x13b98]
        func put(_ word: UInt32, at pc: Int) {
            UnsafeMutableRawPointer(bytes.advanced(by: pc)).storeBytes(of: word, as: UInt32.self)
        }
        for (i, pc) in starts.enumerated() {
            put(0x9100_0000 | (UInt32(i + 1) << 10), at: pc) // add x0, x0, #i+1
            put(0x1400_0007, at: pc + 4)                     // b second
            put(0x9100_0421, at: pc + 0x20)                  // add x1, x1, #1
            put(0x17ff_fff7, at: pc + 0x24)                  // b first
        }
        let cache = try XCTUnwrap(avz_native_block_cache_create())
        defer { avz_native_block_cache_destroy(cache) }
        let path = try XCTUnwrap(avz_native_memory_fast_path_create_flat(memory, 0, cache))
        defer { avz_native_memory_fast_path_destroy(path) }
        let context = try XCTUnwrap(avz_native_execution_context_create_full_system())
        defer { avz_native_execution_context_destroy(context) }
        let opaque = UnsafeMutableRawPointer(path)

        func run(_ i: Int, increment: Int? = nil) -> AVZNativeChainResult {
            var key = AVZNativeBlockKey()
            var x = [UInt64](repeating: 0, count: 31)
            var pc = UInt64(starts[i]), sp: UInt64 = 0, flags: UInt64 = 0
            var halted: UInt8 = 0
            avz_native_execution_context_load(context, x, nil, nil, sp, pc, flags, 0, 0, 0, 0, 0, 0)
            let result = avz_native_execution_context_run_cached_chain_checkpointed_fast_memory(
                context, cache, &key, 32, 32, 16, 16,
                { _, _, _, _, _, _, remaining in remaining }, nil,
                avz_native_fast_fetch_instruction, opaque,
                avz_native_fast_memory_read, avz_native_fast_memory_write,
                avz_native_fast_memory_can_access, avz_native_fast_memory_fill,
                nil, nil, nil, nil, nil, nil, opaque)
            avz_native_execution_context_store(context, &x, nil, nil, &sp, &pc, &flags,
                                               nil, nil, nil, nil, nil, &halted)
            XCTAssertEqual(result.steps, 32)
            XCTAssertEqual(pc, UInt64(starts[i]))
            XCTAssertEqual(x[0], UInt64(increment ?? (i + 1)) * 8)
            XCTAssertEqual(x[1], 8)
            return result
        }

        for i in 0..<4 { XCTAssertEqual(run(i).superblock_hits, 0) }
        for i in 0..<4 {
            let result = run(i)
            XCTAssertEqual(result.superblock_front_hits, 0)
            XCTAssertEqual(result.superblock_hits, 1)
        }
        XCTAssertEqual(run(4).superblock_hits, 0) // replace one way
        XCTAssertEqual(run(1).superblock_hits, 1)
        XCTAssertEqual(run(4).superblock_hits, 1)
        XCTAssertEqual(run(4).superblock_front_hits, 1)

        // The stale tag for the second trace still matches its PC.
        put(0x9100_1c00, at: starts[1]) // add x0, x0, #7
        avz_native_block_cache_invalidate_physical_range(cache, UInt64(starts[1]), 4)
        XCTAssertEqual(run(1, increment: 7).superblock_hits, 0)
    }
}
