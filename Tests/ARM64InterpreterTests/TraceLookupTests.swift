import XCTest
import ARM64VizNative

final class TraceLookupTests: XCTestCase {
    func testLoopHintsKeepDistinctPlansAcrossRemapsAndCodeChanges() throws {
        let memory = try XCTUnwrap(avz_guest_memory_create(0x10000))
        defer { avz_guest_memory_destroy(memory) }
        let bytes = try XCTUnwrap(avz_guest_memory_bytes(memory))
        let cache = try XCTUnwrap(avz_native_block_cache_create())
        defer { avz_native_block_cache_destroy(cache) }
        let path = try XCTUnwrap(avz_native_memory_fast_path_create_flat(memory, 0, cache))
        defer { avz_native_memory_fast_path_destroy(path) }
        let context = try XCTUnwrap(avz_native_execution_context_create_full_system())
        defer { avz_native_execution_context_destroy(context) }
        let opaque = UnsafeMutableRawPointer(path)
        // Two different MOVZ/MOVK plans separated by a scalar block. A
        // 32-block trace contains ten cycles plus a partial last cycle.
        func put(_ site: Int, _ value: UInt32) {
            let code: [UInt32] = [
                0xd280_0003 | (value << 5), 0xf2a2_4683, 0x1400_0001,
                0x9100_04a5, 0x1400_0001,
                0xd280_0004 | ((value + 7) << 5), 0xf2aa_cf04, 0x17ff_fff9
            ]
            code.withUnsafeBytes {
                bytes.advanced(by: 0x1000 + 32 * site).update(
                    from: $0.bindMemory(to: UInt8.self).baseAddress!, count: $0.count)
            }
        }
        func run(_ site: Int, _ value: UInt64) {
            var x = [UInt64](repeating: 0, count: 31)
            var pc = UInt64(0x1000 + 32 * site), flags: UInt64 = 0, sp: UInt64 = 0
            var halted: UInt8 = 0
            var key = AVZNativeBlockKey()
            avz_native_execution_context_load(context, x, nil, nil, sp, pc, flags, 0, 0, 0, 0, 0, 0)
            let result = avz_native_execution_context_run_cached_chain_checkpointed_fast_memory(
                context, cache, &key, 128, 128, 128, 128,
                { _, _, _, _, _, _, remaining in remaining }, nil,
                avz_native_fast_fetch_instruction, opaque, avz_native_fast_memory_read,
                avz_native_fast_memory_write, avz_native_fast_memory_can_access,
                avz_native_fast_memory_fill, nil, nil, nil, nil, nil, nil, opaque)
            avz_native_execution_context_store(context, &x, nil, nil, &sp, &pc, &flags,
                                               nil, nil, nil, nil, nil, &halted)
            XCTAssertEqual(result.steps, 128)
            XCTAssertEqual(pc, UInt64(0x1000 + 32 * site))
            XCTAssertEqual(x[3], 0x1234_0000 + value)
            XCTAssertEqual(x[4], 0x5678_0000 + value + 7)
            XCTAssertEqual(x[5], 16)
        }
        for i in 0..<96 { put(i, UInt32(i)) }
        for _ in 0..<4 {
            avz_native_block_cache_invalidate_translation_mappings(cache)
            for i in 0..<96 { run(i, UInt64(i)) }
        }
        let stats = avz_native_execution_context_ace_statistics(context)
        XCTAssertGreaterThan(stats.hint_hits, 0)
        XCTAssertGreaterThan(stats.token_dispatches, 0)
        put(0, 999)
        avz_native_block_cache_invalidate_physical_range(cache, 0x1000, 32)
        run(0, 999)
        run(1, 1)
    }

    func testSuccessorRejectsRefilledTargetAndPreservesOtherEdge() throws {
        let cache = try XCTUnwrap(avz_native_block_cache_create())
        defer { avz_native_block_cache_destroy(cache) }
        func decode(_ pc: UInt64) throws -> OpaquePointer {
            var key = AVZNativeBlockKey()
            key.pc = pc
            var status: UInt32 = 0, unsupported: UInt32 = 0
            return try XCTUnwrap(avz_native_block_cache_get_or_decode(cache, &key, { _, pc, pa, word in
                pa?.pointee = pc
                word?.pointee = 0x1400_0000 // b .
                return 1
            }, nil, &status, &unsupported))
        }
        let source = try decode(0x1000)
        let serial = avz_native_decoded_block_serial(cache, source)
        let first = try decode(0x2000)
        let second = try decode(0x3000)
        for target in [first, second] {
            avz_native_decoded_block_record_successor(cache, source, serial, target,
                                                       avz_native_decoded_block_serial(cache, target))
        }
        var key = AVZNativeBlockKey()
        key.pc = 0x2000
        var hit: UInt64 = 0
        XCTAssertEqual(avz_native_decoded_block_find_successor(cache, source, serial, &key, &hit), first)
        let original = hit
        key.current_el = 1
        XCTAssertNil(avz_native_decoded_block_find_successor(cache, source, serial, &key, &hit))
        key.current_el = 0
        avz_native_block_cache_invalidate_physical_range(cache, key.pc, 4)
        let refill = try decode(key.pc)
        XCTAssertNotEqual(avz_native_decoded_block_serial(cache, refill), original)
        XCTAssertNil(avz_native_decoded_block_find_successor(cache, source, serial, &key, &hit))
        XCTAssertEqual(hit, 0)
        XCTAssertEqual(avz_native_decoded_block_find_recent_successor(cache, source, serial, &key, &hit), second)
        XCTAssertEqual(hit, avz_native_decoded_block_serial(cache, second))
        avz_native_block_cache_clear(cache)
        XCTAssertNil(avz_native_decoded_block_find_recent_successor(cache, source, serial, &key, &hit))
    }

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
