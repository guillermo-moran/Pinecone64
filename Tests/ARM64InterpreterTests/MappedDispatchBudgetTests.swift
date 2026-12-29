import XCTest
import ARM64VizNative

final class MappedDispatchBudgetTests: XCTestCase {
    func testTraceBudgetAtEveryInstructionAroundChangedBranch() throws {
        let memory = try XCTUnwrap(avz_guest_memory_create(0x4000))
        defer { avz_guest_memory_destroy(memory) }
        let bytes = try XCTUnwrap(avz_guest_memory_bytes(memory))
        // Train a two-block trace, then change the edge on iteration 128.
        let words: [UInt32] = [
            0x9100_0400, 0x9100_0c21, 0x9100_1442, // add 1, 3, 5 to x0, x1, x2
            0x3738_0060,                           // tbnz w0, #7, +12
            0x9100_1c63, 0x17ff_fffb,              // add x3, x3, #7; b start
            0x9100_2484, 0x17ff_fff9               // add x4, x4, #9; b start
        ]
        words.withUnsafeBytes {
            bytes.advanced(by: 0x1000).update(from: $0.bindMemory(to: UInt8.self).baseAddress!, count: $0.count)
        }
        let cache = try XCTUnwrap(avz_native_block_cache_create())
        defer { avz_native_block_cache_destroy(cache) }
        let path = try XCTUnwrap(avz_native_memory_fast_path_create_flat(memory, 0, cache))
        defer { avz_native_memory_fast_path_destroy(path) }
        let opaque = UnsafeMutableRawPointer(path)
        let context = try XCTUnwrap(avz_native_execution_context_create_full_system())
        defer { avz_native_execution_context_destroy(context) }
        var key = AVZNativeBlockKey()
        let offsets: [UInt64] = [0, 4, 8, 12, 24, 28, 0]
        for (extra, offset) in offsets.enumerated() {
            var registers = [UInt64](repeating: 0, count: 31)
            var pc: UInt64 = 0x1000, sp: UInt64 = 0, flags: UInt64 = 0
            var halted: UInt8 = 0
            avz_native_execution_context_load(context, registers, nil, nil, 0, pc, 0, 0, 0, 0, 0, 0, 0)
            let steps = UInt64(127 * 6 + extra)
            let result = avz_native_execution_context_run_cached_chain_checkpointed_fast_memory(
                context, cache, &key, steps, steps, steps, 7,
                { _, _, _, _, _, _, remaining in remaining }, nil,
                avz_native_fast_fetch_instruction, opaque,
                avz_native_fast_memory_read, avz_native_fast_memory_write,
                avz_native_fast_memory_can_access, avz_native_fast_memory_fill,
                nil, nil, nil, nil, nil, nil, opaque)
            avz_native_execution_context_store(context, &registers, nil, nil, &sp, &pc, &flags,
                                               nil, nil, nil, nil, nil, &halted)
            XCTAssertGreaterThan(result.superblock_dispatches, 0)
            XCTAssertEqual(result.steps, steps)
            XCTAssertEqual(pc, 0x1000 + offset)
            XCTAssertEqual(registers[0], extra >= 1 ? 128 : 127)
            XCTAssertEqual(registers[1], extra >= 2 ? 384 : 381)
            XCTAssertEqual(registers[2], extra >= 3 ? 640 : 635)
            XCTAssertEqual(registers[3], 889)
            XCTAssertEqual(registers[4], extra >= 5 ? 9 : 0)
        }
    }
}
