import XCTest
import ARM64VizNative

final class TraceDispatchTests: XCTestCase {
    private func execute(_ program: [UInt32], steps: UInt64, address: UInt64 = 0x2000,
                         value: UInt64 = 0, compare: UInt64 = 0) throws
        -> (result: AVZNativeChainResult, x: [UInt64], pc: UInt64, flags: UInt64, samples: [AVZNativeHotPC]) {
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
        let context = try XCTUnwrap(avz_native_execution_context_create())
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
        XCTAssertGreaterThan(result.fast_path_hits, 0)
        return (result, x, pc, flags, Array(samples.prefix(n)))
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
