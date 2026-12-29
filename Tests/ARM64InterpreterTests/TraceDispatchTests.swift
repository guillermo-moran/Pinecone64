import XCTest
import ARM64VizNative

final class TraceDispatchTests: XCTestCase {
    private func execute(_ program: [UInt32], steps: UInt64, address: UInt64 = 0x2000,
                         value: UInt64 = 0, compare: UInt64 = 0, fullSystem: Bool = false) throws
        -> (result: AVZNativeChainResult, x: [UInt64], pc: UInt64, flags: UInt64,
            samples: [AVZNativeHotPC], ace: AVZNativeACEStatistics) {
        let memory = try XCTUnwrap(avz_guest_memory_create(0x4000))
        defer { avz_guest_memory_destroy(memory) }
        let bytes = try XCTUnwrap(avz_guest_memory_bytes(memory))
        // A second block forces trace composition instead of looping within
        // the first decoded block until the entire instruction budget expires.
        UnsafeMutableRawPointer(bytes.advanced(by: 0xffc)).storeBytes(of: UInt32(0x1400_0001), as: UInt32.self)
        program.withUnsafeBytes { buffer in
            bytes.advanced(by: 0x1000).update(from: buffer.bindMemory(to: UInt8.self).baseAddress!, count: buffer.count)
        }
        UnsafeMutableRawPointer(bytes.advanced(by: 0x2000)).storeBytes(of: value, as: UInt64.self)
        let cache = try XCTUnwrap(avz_native_block_cache_create())
        defer { avz_native_block_cache_destroy(cache) }
        let path = try XCTUnwrap(avz_native_memory_fast_path_create_flat(memory, 0, cache))
        defer { avz_native_memory_fast_path_destroy(path) }
        let context = try XCTUnwrap(fullSystem ? avz_native_execution_context_create_full_system()
                                              : avz_native_execution_context_create())
        defer { avz_native_execution_context_destroy(context) }
        avz_native_execution_context_set_hot_pc_profiling(context, 1)
        var x = [UInt64](repeating: 0, count: 31)
        x[0] = address
        x[2] = compare
        var pc: UInt64 = 0x1000, flags: UInt64 = 0xa000_0000, sp: UInt64 = 0
        var halted: UInt8 = 0
        avz_native_execution_context_load(context, x, nil, nil, sp, pc, flags, 0, 0, 0, 0, 0, 0)
        var key = AVZNativeBlockKey()
        let opaque = UnsafeMutableRawPointer(path)
        let result = avz_native_execution_context_run_cached_chain_checkpointed_fast_memory(
            context, cache, &key, steps, steps, steps, 1000,
            { _, _, _, _, _, _, remaining in remaining }, nil,
            avz_native_fast_fetch_instruction, opaque,
            avz_native_fast_memory_read, avz_native_fast_memory_write,
            avz_native_fast_memory_can_access, avz_native_fast_memory_fill,
            nil, nil, nil, nil, nil, nil, opaque)
        avz_native_execution_context_store(context, &x, nil, nil, &sp, &pc, &flags,
                                           nil, nil, nil, nil, nil, &halted)
        var samples = [AVZNativeHotPC](repeating: .init(), count: 4)
        let n = avz_native_execution_context_copy_hot_pcs(context, &samples, 4)
        XCTAssertGreaterThan(result.superblock_dispatches, 0)
        if !fullSystem { XCTAssertGreaterThan(result.fast_path_hits, 0) }
        return (result, x, pc, flags, Array(samples.prefix(n)),
                avz_native_execution_context_ace_statistics(context))
    }

    func testMismatchedConstantPairSkipsPlanning() throws {
        // movz x3, #0x1234 ; movk x4, #0x5678, lsl #16 ; b 0xffc
        let result = try execute([0xd282_4683, 0xf2aa_cf04, 0x17ff_fffd],
                                 steps: 4096, fullSystem: true)
        XCTAssertEqual(result.x[3], 0x1234)
        XCTAssertEqual(result.x[4], 0x5678_0000)
        XCTAssertGreaterThan(result.ace.negative_hint_hits, 0)
        XCTAssertEqual(result.ace.cache_lookups, result.ace.negative_hint_hits)
        XCTAssertGreaterThan(result.ace.miss_samples, 0)
        XCTAssertEqual(result.ace.lookup_samples, result.ace.miss_samples)
        XCTAssertEqual(result.ace.constructions, 0)
        XCTAssertEqual(result.ace.cache_admission_skips, 0)
    }

    func testTraceCompareExitPreservesEarlierFusion() throws {
        // movz/movk x3 ; cmp x1, x2 ; b.eq 0xffc
        let loop: [UInt32] = [0xd282_4683, 0xf2aa_cf03, 0xeb02_003f, 0x54ff_ff80]
        let result = try execute(loop, steps: 8192, fullSystem: true)
        XCTAssertEqual(result.pc, 0x1008)
        XCTAssertEqual(result.x[3], 0x5678_1234)
        XCTAssertEqual(result.flags, 0x6000_0000)
        XCTAssertGreaterThan(result.ace.token_dispatches, 0)
    }

    func testFullSystemCompareExitAtEveryBudgetBoundary() throws {
        // ldr x1, [x0] ; cmp x1, x2 ; b.lt 0xffc
        let loop: [UInt32] = [0xf940_0001, 0xeb02_003f, 0x54ff_ffab]
        for steps in UInt64(4096)...4100 {
            let reference = try execute(loop, steps: steps, value: 1 << 63, compare: 1)
            let result = try execute(loop, steps: steps, value: 1 << 63, compare: 1, fullSystem: true)
            XCTAssertEqual(result.result.steps, steps)
            XCTAssertEqual(result.pc, reference.pc)
            XCTAssertEqual(result.flags, reference.flags)
            XCTAssertEqual(result.x, reference.x)
            XCTAssertGreaterThan(result.result.fast_path_hits, 0)
        }
    }

    func testTraceRepeatsUnequalBlocksThroughPartialCycle() throws {
        // Three blocks of 2, 3 and 3 instructions. A 32-block trace ends
        // between iterations. Check every possible final instruction budget.
        let program: [UInt32] = [
            0x9100_0463, 0x1400_0001,              // add x3,x3,#1 ; b next
            0x9100_0884, 0x9100_0ca5, 0x1400_0001, // add x4,x4,#2 ; add x5,x5,#3 ; b next
            0x9100_10c6, 0xeb02_005f, 0x54ff_ff20  // add x6,x6,#4 ; cmp x2,x2 ; b.eq start
        ]
        for remainder in 0..<8 {
            let run = try execute(program, steps: 4096 + UInt64(remainder), fullSystem: true)
            XCTAssertEqual(run.result.steps, 4096 + UInt64(remainder))
            XCTAssertEqual(run.pc, 0x1000 + UInt64(remainder * 4))
            XCTAssertEqual(run.x[3], remainder >= 1 ? 513 : 512)
            XCTAssertEqual(run.x[4], remainder >= 3 ? 1026 : 1024)
            XCTAssertEqual(run.x[5], remainder >= 4 ? 1539 : 1536)
            XCTAssertEqual(run.x[6], remainder >= 6 ? 2052 : 2048)
            XCTAssertEqual(run.flags, 0x6000_0000)
        }
    }

    func testPostIndexLoadBranchBudgetAndFault() throws {
        // ldrb w1, [x0], #1 ; cbz w1, loop
        let loop: [UInt32] = [0x3840_1401, 0x34ff_ffc1]
        let partial = try execute(loop, steps: 301)
        XCTAssertEqual(partial.x[0], 0x2065)
        XCTAssertEqual(partial.pc, 0x1004)
        XCTAssertEqual(partial.flags, 0xa000_0000)
        let fault = try execute(loop, steps: 301, address: 0x3fa0)
        XCTAssertEqual(fault.result.steps, 288)
        XCTAssertEqual(fault.pc, 0x1000)
        XCTAssertEqual(fault.x[0], 0x4000)
    }

    func testLoadAndBranchUsesBranchOperandWidth() throws {
        // ldr x1, [x0] ; cbz w1, loop
        let test = try execute([0xf940_0001, 0x34ff_ffc1], steps: 300, value: 1 << 40)
        XCTAssertEqual(test.x[1], 1 << 40)
        XCTAssertEqual(test.pc, 0x1000)
        XCTAssertEqual(test.flags, 0xa000_0000)
        // ldr x1, [x0] ; tbnz x1, #40, loop
        let bit = try execute([0xf940_0001, 0xb747_ffc1], steps: 300, value: 1 << 40)
        XCTAssertEqual(bit.pc, 0x1000)
        XCTAssertEqual(bit.flags, 0xa000_0000)
    }

    func testRegisterCompareAndTraceSampling() throws {
        // ldr x1, [x0] ; cmp x1, x2 ; b.lt loop ; b loop
        // INT64_MIN - 1 overflows, so signed less-than must branch despite N=0.
        let loop: [UInt32] = [0xf940_0001, 0xeb02_003f, 0x54ff_ffab, 0x17ff_fffd]
        let taken = try execute(loop, steps: 400, value: 1 << 63, compare: 1)
        XCTAssertEqual(taken.pc, 0x1000)
        XCTAssertEqual(taken.flags, 0x3000_0000)
        let alternate = try execute(loop, steps: 16384, value: 1, compare: 1)
        XCTAssertEqual(alternate.flags, 0x6000_0000)
        XCTAssertEqual(alternate.samples.map(\.pc), [0x100c])
        XCTAssertEqual(alternate.samples.map(\.samples), [2])
    }
}
