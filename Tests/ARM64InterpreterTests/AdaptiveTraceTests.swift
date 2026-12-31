import XCTest
import ARM64VizNative

final class AdaptiveTraceTests: XCTestCase {
    // One candidate and one scalar-only block, with an exit every five steps.
    private let mixed: [UInt32] = [
        0x9100_0400, 0x9100_0821, 0x1400_0001, // add x0, #1; add x1, #2; b next
        0x9100_0c42, 0x17ff_fffc               // add x2, #3; b start
    ]

    private typealias Run = (_ program: [UInt32]?, _ budget: UInt64, _ interval: UInt64)
        -> (chain: AVZNativeChainResult, x: [UInt64], pc: UInt64)

    private func withTrace(_ body: (OpaquePointer, Run) -> Void) throws {
        let memory = try XCTUnwrap(avz_guest_memory_create(8192))
        defer { avz_guest_memory_destroy(memory) }
        let bytes = try XCTUnwrap(avz_guest_memory_bytes(memory))
        let cache = try XCTUnwrap(avz_native_block_cache_create())
        defer { avz_native_block_cache_destroy(cache) }
        let path = try XCTUnwrap(avz_native_memory_fast_path_create_flat(memory, 0, cache))
        defer { avz_native_memory_fast_path_destroy(path) }
        let context = try XCTUnwrap(avz_native_execution_context_create_full_system())
        defer { avz_native_execution_context_destroy(context) }
        let opaque = UnsafeMutableRawPointer(path)
        body(context) { program, budget, interval in
            if let program {
                program.withUnsafeBytes {
                    bytes.update(from: $0.bindMemory(to: UInt8.self).baseAddress!, count: $0.count)
                    avz_guest_memory_note_write(memory, 0, $0.count)
                    avz_native_block_cache_invalidate_physical_range(cache, 0, UInt64($0.count))
                }
            }
            var x = [UInt64](repeating: 0, count: 31)
            var pc: UInt64 = 0, flags: UInt64 = 0, sp: UInt64 = 0
            var halted: UInt8 = 0
            avz_native_execution_context_load(context, x, nil, nil, sp, pc, flags, 0, 0, 0, 0, 0, 0)
            var key = AVZNativeBlockKey()
            let chain = avz_native_execution_context_run_cached_chain_checkpointed_fast_memory(
                context, cache, &key, budget, budget, budget, interval,
                { _, _, _, _, _, _, left in left }, nil,
                avz_native_fast_fetch_instruction, opaque, avz_native_fast_memory_read,
                avz_native_fast_memory_write, avz_native_fast_memory_can_access,
                avz_native_fast_memory_fill, nil, nil, nil, nil, nil, nil, opaque)
            avz_native_execution_context_store(context, &x, nil, nil, &sp, &pc, &flags,
                                               nil, nil, nil, nil, nil, &halted)
            XCTAssertEqual(chain.steps, budget)
            XCTAssertEqual(chain.status, UInt32(AVZ_NATIVE_STATUS_MAX_STEPS))
            return (chain, x, pc)
        }
    }

    func testSelectorComparesBothLoopsAndRetriesWithoutReplayingInstructions() throws {
        try withTrace { context, run in
            var dispatches: UInt64 = 0
            for extra in UInt64(0)..<5 {
                let iterations: UInt64 = 16_384
                let result = run(extra == 0 ? mixed : nil, 5 * iterations + extra, 1024)
                dispatches += result.chain.superblock_dispatches
                XCTAssertEqual(result.x[0], iterations + (extra >= 1 ? 1 : 0))
                XCTAssertEqual(result.x[1], 2 * (iterations + (extra >= 2 ? 1 : 0)))
                XCTAssertEqual(result.x[2], 3 * (iterations + (extra >= 4 ? 1 : 0)))
                XCTAssertEqual(result.pc, 4 * extra)
            }
            let stats = avz_native_execution_context_ace_trace_statistics(context)
            XCTAssertEqual(stats.scalar_dispatches + stats.ace_dispatches, dispatches)
            XCTAssertGreaterThan(stats.scalar_dispatches, 0)
            XCTAssertGreaterThan(stats.ace_dispatches, 0)
            XCTAssertGreaterThan(avz_native_execution_context_ace_statistics(context).token_dispatches, 0)
            // The winner is host-dependent. Both arms must retire real visits
            // and the engine must reassess after the initial selection.
            XCTAssertGreaterThan(stats.scalar_selections + stats.ace_selections, 1)
            XCTAssertGreaterThanOrEqual(stats.matched_pairs, 10)
        }
    }

    func testCheckpointCutsDoNotTrainAndReplacementReclassifiesTheTrace() throws {
        try withTrace { context, run in
            let cut = run(mixed, 5120, 1)
            XCTAssertGreaterThan(cut.chain.superblock_dispatches, 0)
            XCTAssertEqual(cut.x[0], 1024)
            XCTAssertEqual(avz_native_execution_context_ace_trace_statistics(context).matched_pairs, 0)

            let scalar: [UInt32] = [0x9100_0400, 0x1400_0001, 0x9100_0c42, 0x17ff_fffd]
            let before = avz_native_execution_context_ace_trace_statistics(context)
            let prior = avz_native_execution_context_ace_statistics(context)
            let result = run(scalar, 4097, 1024)
            let after = avz_native_execution_context_ace_trace_statistics(context)
            let accounting = avz_native_execution_context_ace_statistics(context)
            XCTAssertEqual(result.x[0], 1025)
            XCTAssertEqual(result.x[2], 3072)
            XCTAssertEqual(result.pc, 4)
            XCTAssertGreaterThan(result.chain.superblock_dispatches, 0)
            XCTAssertEqual(after.scalar_dispatches - before.scalar_dispatches, result.chain.superblock_dispatches)
            XCTAssertEqual(after.ace_dispatches, before.ace_dispatches)
            XCTAssertEqual(accounting.block_visits - prior.block_visits, result.chain.blocks)
            XCTAssertEqual(accounting.negative_hint_hits - prior.negative_hint_hits, result.chain.blocks)
            XCTAssertEqual(after.matched_pairs, 0)

            // Same entry address, new code and fresh trial history.
            let restored = run(mixed, 81920, 1024)
            XCTAssertEqual(restored.x[1], 32768)
            XCTAssertGreaterThan(avz_native_execution_context_ace_trace_statistics(context).matched_pairs, 0)
        }
    }
}
