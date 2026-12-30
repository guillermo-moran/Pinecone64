import XCTest
import ARM64VizNative

final class AlternateTraceTests: XCTestCase {
    private struct Machine {
        let memory: OpaquePointer
        let cache: OpaquePointer
        let path: OpaquePointer
        let context: OpaquePointer

        func put(_ word: UInt32, at address: Int) {
            let bytes = avz_guest_memory_bytes(memory)!.advanced(by: address)
            UnsafeMutableRawPointer(bytes).storeBytes(of: word, as: UInt32.self)
        }

        var alternateHits: UInt64 { avz_native_execution_context_alternate_trace_hits(context) }

        func run(_ steps: UInt64, entry: UInt64 = 0x1000, x0: UInt64 = 0, interval: UInt64 = 1024,
                 initialLimit: UInt64? = nil,
                 checkpoint: AVZNativeChainCheckpointCallback = { _, _, _, _, _, _, left in left })
            -> (result: AVZNativeChainResult, pc: UInt64, x: [UInt64]) {
            var key = AVZNativeBlockKey()
            var x = [UInt64](repeating: 0, count: 31)
            x[0] = x0
            x[4] = 0x2000
            var sp: UInt64 = 0, pc: UInt64 = entry, pstate: UInt64 = 0xa000_0000
            var halted: UInt8 = 0
            avz_native_execution_context_load(context, x, nil, nil, sp, pc, pstate, 0, 0, 0, 0, 0, 0)
            let opaque = UnsafeMutableRawPointer(path)
            let result = avz_native_execution_context_run_cached_chain_checkpointed_fast_memory(
                context, cache, &key, initialLimit ?? steps, steps, steps, interval,
                checkpoint, UnsafeMutableRawPointer(cache), avz_native_fast_fetch_instruction,
                opaque, avz_native_fast_memory_read, avz_native_fast_memory_write,
                avz_native_fast_memory_can_access, avz_native_fast_memory_fill,
                nil, nil, nil, nil, nil, nil, opaque)
            avz_native_execution_context_store(context, &x, nil, nil, &sp, &pc, &pstate,
                                               nil, nil, nil, nil, nil, &halted)
            XCTAssertEqual(result.steps, steps)
            XCTAssertEqual(result.status, UInt32(AVZ_NATIVE_STATUS_MAX_STEPS))
            XCTAssertEqual(pstate, 0xa000_0000)
            return (result, pc, x)
        }
    }

    private func withDispatchLoop(_ test: (Machine) -> Void) throws {
        let memory = try XCTUnwrap(avz_guest_memory_create(0x42000))
        defer { avz_guest_memory_destroy(memory) }
        let cache = try XCTUnwrap(avz_native_block_cache_create())
        defer { avz_native_block_cache_destroy(cache) }
        let path = try XCTUnwrap(avz_native_memory_fast_path_create_flat(memory, 0, cache))
        defer { avz_native_memory_fast_path_destroy(path) }
        let context = try XCTUnwrap(avz_native_execution_context_create_full_system())
        defer { avz_native_execution_context_destroy(context) }
        let cpu = Machine(memory: memory, cache: cache, path: path, context: context)

        // Each indirect destination lives on a separate page and returns to
        // the dispatcher. Its contribution to x3 identifies the actual target.
        cpu.put(0x9100_0400, at: 0x1000) // add x0, x0, #1
        cpu.put(0x9240_1401, at: 0x1004) // and x1, x0, #63
        cpu.put(0x8b01_3082, at: 0x1008) // add x2, x4, x1, lsl #12
        cpu.put(0xd61f_0040, at: 0x100c) // br x2
        for i in 0..<64 {
            let target = 0x2000 + 4096 * i
            cpu.put(0x9100_0063 | (UInt32(i + 1) << 10), at: target)
            let jump = UInt32(truncatingIfNeeded: (0x1000 - target - 4) / 4)
            cpu.put(0x1400_0000 | (jump & 0x03ff_ffff), at: target + 4)
        }
        test(cpu)
    }

    func testWideIndirectDispatchReusesAlternateTraces() throws {
        try withDispatchLoop { cpu in
            let steps: UInt64 = 6 * 64 * 64
            _ = cpu.run(steps)
            let before = cpu.alternateHits
            let (result, pc, x) = cpu.run(steps)
            let hits = cpu.alternateHits - before
            XCTAssertEqual(pc, 0x1000)
            XCTAssertEqual(x[0], 64 * 64)
            XCTAssertEqual(x[3], 64 * (64 * 65 / 2))
            XCTAssertEqual(result.blocks, 2 * 64 * 64)
            XCTAssertGreaterThan(hits, 1024)
            XCTAssertLessThanOrEqual(hits + result.superblock_front_hits, result.superblock_hits)
            // A return to a hot dispatcher must train the returning block,
            // otherwise almost every target is dispatched as a lone block.
            XCTAssertGreaterThan(result.superblock_blocks, result.blocks * 9 / 10)
        }
    }

    func testAlternateRejectsRewrittenCodeAndCheckpointReset() throws {
        try withDispatchLoop { cpu in
            _ = cpu.run(6 * 4096)
            XCTAssertGreaterThan(cpu.alternateHits, 0)
            cpu.put(0x9100_0063 | (UInt32(99) << 10), at: 0x4000)
            avz_native_block_cache_invalidate_physical_range(cpu.cache, 0x4000, 4)
            let changed = cpu.run(12)
            XCTAssertEqual(changed.x[3], 2 + 99)
            XCTAssertEqual(changed.pc, 0x1000)

            // A host checkpoint may recycle all decoded slots immediately
            // before the branch destination would otherwise be entered.
            _ = cpu.run(6 * 4096)
            let reset = cpu.run(12, initialLimit: 10) { opaque, _, _, total, _, _, left in
                if total == 10 { avz_native_block_cache_clear(OpaquePointer(opaque)) }
                return left
            }
            XCTAssertEqual(reset.x[3], 2 + 99)
            XCTAssertEqual(reset.pc, 0x1000)
            XCTAssertGreaterThan(reset.result.blocks, reset.result.superblock_blocks)
        }
    }

    func testReplacedAlternateSlotAndMappingInvalidationForceLookup() throws {
        try withDispatchLoop { cpu in
            // Build a trace that predicts the first destination, then train an
            // alternate. The five remaining loops all occupy trace set 180.
            let sites = [0x3000, 0x47b4, 0x77b0, 0x12398, 0x13398, 0x13b98]
            cpu.put(0x1400_0001, at: 0x1000) // b next
            cpu.put(0xd61f_0000, at: 0x1004) // br x0
            for (i, pc) in sites.enumerated() {
                cpu.put(0x9100_0063 | (UInt32(i + 1) << 10), at: pc)
                cpu.put(0x1400_0007, at: pc + 4)
                cpu.put(0x9100_0421, at: pc + 0x20)
                cpu.put(0x17ff_fff7, at: pc + 0x24)
            }
            let target = UInt64(sites[1])
            _ = cpu.run(66, x0: UInt64(sites[0]))
            _ = cpu.run(64, entry: target)
            _ = cpu.run(6, x0: target)
            let before = cpu.alternateHits
            XCTAssertEqual(cpu.run(6, x0: target).x[3], 2)
            XCTAssertEqual(cpu.alternateHits, before + 1)

            avz_native_block_cache_invalidate_translation_mappings(cpu.cache)
            XCTAssertEqual(cpu.run(6, x0: target).x[3], 2)
            XCTAssertEqual(cpu.alternateHits, before + 1)
            for site in sites.dropFirst(2) { _ = cpu.run(64, entry: UInt64(site)) }
            let after = cpu.alternateHits
            XCTAssertEqual(cpu.run(6, x0: target).x[3], 2)
            XCTAssertEqual(cpu.alternateHits, after)
        }
    }

    func testConditionalExitRespectsEveryBudgetAndDestination() throws {
        try withDispatchLoop { cpu in
            // Alternate between the branches with odd and even x0. These
            // ordinary targets leave the underlying register flags unchanged.
            cpu.put(0x3700_0060, at: 0x1004) // tbnz w0, #0, +12
            cpu.put(0x9100_0463, at: 0x1008) // add x3, x3, #1
            cpu.put(0x17ff_fffd, at: 0x100c) // b 0x1000
            cpu.put(0x9100_0c63, at: 0x1010) // add x3, x3, #3
            cpu.put(0x17ff_fffb, at: 0x1014) // b 0x1000
            _ = cpu.run(8192)
            XCTAssertGreaterThan(cpu.alternateHits, 0)
            let pcs: [UInt64] = [0x1000, 0x1004, 0x1010, 0x1014, 0x1000, 0x1004, 0x1008, 0x100c]
            for (extra, pc) in pcs.enumerated() {
                let run = cpu.run(256 + UInt64(extra), interval: 7)
                XCTAssertEqual(run.pc, pc)
                XCTAssertEqual(run.x[0], 64 + (extra > 4 ? 2 : extra > 0 ? 1 : 0))
                XCTAssertEqual(run.x[3], 128 + (extra >= 7 ? 4 : extra >= 3 ? 3 : 0))
            }
        }
    }
}
