import ARM64VizNative
import XCTest

final class DCZVATests: XCTestCase {
    private final class Host {
        var writable = true
        var calls = 0
        var path: UnsafeMutableRawPointer?
    }

    private struct Machine {
        let memory: OpaquePointer
        let cache: OpaquePointer
        let path: OpaquePointer
        let context: OpaquePointer
        let bytes: UnsafeMutablePointer<UInt8>
        var opaque: UnsafeMutableRawPointer { UnsafeMutableRawPointer(path) }

        func reset(address: UInt64 = 0x2000, count: UInt64 = 320, stride: UInt64 = 64) {
            bytes.advanced(by: 0x2000).update(repeating: 0xff, count: 0x2000)
            var x = [UInt64](repeating: 0, count: 31)
            x[8] = address
            x[5] = stride
            x[2] = count
            avz_native_execution_context_load_with_exclusive_generation(
                context, x, nil, nil, 0, 0x1000, 0xa000_0005, 0, 0, 0x3800, 17, 8, 1, 0)
        }

        func run(_ steps: UInt64, limit: UInt64? = nil, blocks: UInt64 = 512,
                 interval: UInt64 = 512,
                 system: AVZNativeSystemInstructionCallback = avz_native_fast_execute_system_instruction,
                 checkpoint: AVZNativeChainCheckpointCallback = { _, _, _, _, _, _, left in left })
            -> AVZNativeChainResult {
            var key = AVZNativeBlockKey()
            return avz_native_execution_context_run_cached_chain_checkpointed_fast_memory(
                context, cache, &key, limit ?? steps, steps, blocks, interval,
                checkpoint, nil, avz_native_fast_fetch_instruction, opaque,
                avz_native_fast_memory_read, avz_native_fast_memory_write,
                avz_native_fast_memory_can_access, avz_native_fast_memory_fill,
                nil, nil, system, nil, nil, nil, opaque)
        }

        func snapshot() -> [UInt64] {
            var x = [UInt64](repeating: 0, count: 31)
            var pc: UInt64 = 0, sp: UInt64 = 0, pstate: UInt64 = 0
            var exclusive: UInt64 = 0, generation: UInt64 = 0
            var valid: UInt8 = 0, size: UInt8 = 0, halted: UInt8 = 0
            avz_native_execution_context_store_with_exclusive_generation(
                context, &x, nil, nil, &sp, &pc, &pstate, nil, nil, &exclusive, &generation,
                &size, &valid, &halted)
            XCTAssertEqual([exclusive, generation, UInt64(size), UInt64(valid)], [0x3800, 17, 8, 1])
            return x + [pc, pstate]
        }
    }

    private func withLoop(host: Host? = nil, _ body: (Machine) -> Void) throws {
        let memory = try XCTUnwrap(avz_guest_memory_create(0x4000))
        defer { avz_guest_memory_destroy(memory) }
        let bytes = try XCTUnwrap(avz_guest_memory_bytes(memory))
        let cache = try XCTUnwrap(avz_native_block_cache_create())
        defer { avz_native_block_cache_destroy(cache) }
        let path: OpaquePointer
        if let host {
            let translate: AVZNativeMemoryTranslateRAMCallback = { raw, address, _, write, out in
                let host = Unmanaged<Host>.fromOpaque(raw!).takeUnretainedValue()
                guard write == 0 || host.writable else { return 0 }
                out?.pointee = address
                return 1
            }
            let system: AVZNativeSystemInstructionCallback = { raw, instruction, operand in
                let host = Unmanaged<Host>.fromOpaque(raw!).takeUnretainedValue()
                host.calls += 1
                XCTAssertEqual(instruction, 0xd50b_7428)
                return avz_native_fast_memory_fill(host.path, operand & ~63, 64, 0, 8)
            }
            path = try XCTUnwrap(avz_native_memory_fast_path_create(
                bytes, 0, 0x4000, cache, Unmanaged.passUnretained(host).toOpaque(), translate,
                nil, nil, nil, nil, nil, nil, system, nil, nil, nil))
            host.path = UnsafeMutableRawPointer(path)
            XCTAssertEqual(avz_native_memory_fast_path_set_guest_memory(path, memory), 1)
            avz_native_memory_fast_path_set_instruction_translator(path, translate)
        } else {
            path = try XCTUnwrap(avz_native_memory_fast_path_create_flat(memory, 0, cache))
        }
        defer { avz_native_memory_fast_path_destroy(path) }
        let context = try XCTUnwrap(avz_native_execution_context_create_full_system())
        defer { avz_native_execution_context_destroy(context) }
        // dc zva, x8 / add x8, x8, x5 / subs x2, x2, x5 / b.ge .-12
        let loop: [UInt32] = [0xd50b_7428, 0x8b05_0108, 0xeb05_0042, 0x54ff_ffaa]
        loop.withUnsafeBytes {
            bytes.advanced(by: 0x1000).update(from: $0.bindMemory(to: UInt8.self).baseAddress!, count: $0.count)
        }
        let cpu = Machine(memory: memory, cache: cache, path: path, context: context, bytes: bytes)
        cpu.reset()
        XCTAssertEqual(avz_native_fast_memory_write(cpu.opaque, 0x2000, 8, .max), 1)
        withExtendedLifetime(host) { body(cpu) }
    }

    func testLinuxLoopMatchesScalarAcrossBudgets() throws {
        try withLoop { cpu in
            avz_native_memory_fast_path_set_dc_zva(cpu.path, 4)
            func execute(_ steps: UInt64, interval: UInt64) -> [UInt64] {
                cpu.reset()
                var left = steps
                while left > 0 {
                    let result = cpu.run(left, interval: interval)
                    guard result.steps > 0, result.steps <= left else {
                        XCTFail("Invalid progress for budget \(steps)")
                        break
                    }
                    left -= result.steps
                }
                let length = Int((steps + 3) / 4) * 64
                XCTAssertTrue(UnsafeBufferPointer(start: cpu.bytes + 0x2000, count: length).allSatisfy { $0 == 0 })
                XCTAssertEqual(cpu.bytes[0x2000 + length], 0xff)
                return cpu.snapshot()
            }
            for steps in UInt64(1)...24 {
                XCTAssertEqual(execute(steps, interval: 512), execute(steps, interval: 1))
            }
            cpu.reset()
            let batch = cpu.run(24, checkpoint: { _, steps, blocks, total, pc, pstate, left in
                XCTAssertEqual([steps, blocks, total, pc, pstate, left], [24, 12, 24, 0x1010, 0x8000_0005, 0])
                return left
            })
            XCTAssertEqual(batch.fast_path_steps, 24)
            XCTAssertEqual(batch.fast_path_hits, 1)
            XCTAssertEqual(batch.blocks, 12)
        }
    }

    func testBatchRespectsCheckpointBlockAndPageLimits() throws {
        try withLoop { cpu in
            avz_native_memory_fast_path_set_dc_zva(cpu.path, 4)
            XCTAssertEqual(cpu.run(24, limit: 11).steps, 8)
            XCTAssertEqual(cpu.run(16, blocks: 3).steps, 4)
            XCTAssertEqual(cpu.run(12, interval: 5).steps, 8)
            XCTAssertEqual(cpu.snapshot()[8], 0x2140)
            XCTAssertEqual(cpu.bytes[0x2140], 0xff)

            cpu.reset(address: 0x3fc0, count: 64)
            XCTAssertEqual(avz_native_fast_memory_write(cpu.opaque, 0x3fc0, 8, .max), 1)
            XCTAssertEqual(cpu.run(8).steps, 4)
            XCTAssertEqual(cpu.bytes[0x3fff], 0)
            let previous = cpu.snapshot()
            XCTAssertEqual(previous[8], 0x4000)
            XCTAssertEqual(cpu.run(4).steps, 0)
            var fault: UInt64 = 0
            XCTAssertEqual(avz_native_memory_fast_path_take_data_fault(cpu.path, &fault), 1)
            XCTAssertEqual(fault, 0x4000)
            XCTAssertEqual(previous, cpu.snapshot())
        }
    }

    func testSignedLoopExitAndUnalignedOperand() throws {
        try withLoop { cpu in
            avz_native_memory_fast_path_set_dc_zva(cpu.path, 4)
            cpu.reset(count: 1 << 63)
            XCTAssertEqual(cpu.run(24).fast_path_steps, 4)
            let state = cpu.snapshot()
            XCTAssertEqual(state[2], (1 << 63) - 64)
            XCTAssertEqual(state.suffix(2), [0x1010, 0x3000_0005])
            cpu.reset(address: 0x2003)
            XCTAssertEqual(cpu.run(24).steps, 1)
            XCTAssertEqual(cpu.bytes[0x2000], 0)
            XCTAssertEqual(cpu.bytes[0x2040], 0xff)
        }
    }

    func testHotPCSamplesTheArithmeticBlock() throws {
        try withLoop { cpu in
            avz_native_memory_fast_path_set_dc_zva(cpu.path, 4)
            avz_native_execution_context_set_hot_pc_profiling(cpu.context, 1)
            // 32 pages of 64 iterations reach the 4096th block at the ADD.
            for _ in 0..<32 {
                cpu.reset(count: 4096 - 64)
                var left: UInt64 = 256
                while left > 0 {
                    let result = cpu.run(left)
                    guard result.steps > 0, result.steps <= left else {
                        XCTFail("Invalid progress while sampling")
                        return
                    }
                    left -= result.steps
                }
            }
            var sample = AVZNativeHotPC()
            XCTAssertEqual(avz_native_execution_context_copy_hot_pcs(cpu.context, &sample, 1), 1)
            XCTAssertEqual(sample.pc, 0x1004)
            XCTAssertEqual(sample.instruction_count, 3)
        }
    }

    func testRequiresHostConsentExactLoopAndCurrentCode() throws {
        try withLoop { cpu in
            XCTAssertEqual(cpu.run(24).steps, 0)
            avz_native_memory_fast_path_set_dc_zva(cpu.path, 4)
            XCTAssertEqual(cpu.run(24, system: { _, _, _ in 0 }).steps, 0)
            avz_native_memory_fast_path_set_dc_zva(cpu.path, 0x14)
            XCTAssertEqual(cpu.run(24).steps, 0)
            XCTAssertEqual(cpu.bytes[0x2000], 0xff)

            avz_native_memory_fast_path_set_dc_zva(cpu.path, 5)
            XCTAssertEqual(cpu.run(24).steps, 1) // 128-byte line with a 64-byte stride
            XCTAssertEqual(cpu.bytes[0x207f], 0)
            XCTAssertEqual(cpu.bytes[0x2080], 0xff)
            cpu.reset(count: 128, stride: 128)
            XCTAssertEqual(cpu.run(8).fast_path_steps, 8)
            cpu.reset(count: 128, stride: 128)
            XCTAssertEqual(avz_native_fast_memory_write(cpu.opaque, 0x1004, 4, 0xd503_201f), 1)
            XCTAssertEqual(cpu.run(8).steps, 1)
            XCTAssertEqual(cpu.bytes[0x2080], 0xff)
        }
    }

    func testObservedAndStalePagesUseSingleLineCallback() throws {
        try withLoop { cpu in
            avz_native_memory_fast_path_set_dc_zva(cpu.path, 4)
            avz_guest_memory_invalidate_translations(cpu.memory)
            XCTAssertEqual(cpu.run(24).steps, 1)
            cpu.reset()
            var value: UInt64 = 0, generation: UInt64 = 0
            XCTAssertEqual(avz_native_fast_memory_exclusive_read(cpu.opaque, 0x2030, 8, &value, &generation), 1)
            XCTAssertEqual(cpu.run(24).steps, 1)
            XCTAssertEqual(cpu.bytes[0x2040], 0xff)
            XCTAssertEqual(avz_native_fast_memory_exclusive_write(cpu.opaque, 0x2030, 8, 1, generation), 0)
            cpu.reset()
            avz_guest_memory_mark_code_page(cpu.memory, 0x2000, 0)
            let epoch = avz_guest_memory_code_mutation_epoch(cpu.memory)
            XCTAssertEqual(cpu.run(24).steps, 1)
            XCTAssertGreaterThan(avz_guest_memory_code_mutation_epoch(cpu.memory), epoch)
        }
    }

    func testMappedHostCanRevokeWritePermissionOrOptOut() throws {
        let host = Host()
        try withLoop(host: host) { cpu in
            XCTAssertEqual(cpu.run(24).steps, 1)
            XCTAssertEqual(host.calls, 1)
            avz_native_memory_fast_path_set_dc_zva(cpu.path, 4)
            cpu.reset(count: 384)
            XCTAssertEqual(cpu.run(24).fast_path_steps, 24)
            XCTAssertEqual(host.calls, 1)
            host.writable = false
            avz_guest_memory_invalidate_translations(cpu.memory)
            cpu.reset()
            XCTAssertEqual(cpu.run(24).steps, 0)
            XCTAssertEqual(host.calls, 2)
            XCTAssertEqual(cpu.bytes[0x2000], 0xff)
            host.writable = true
            avz_guest_memory_invalidate_translations(cpu.memory)
            XCTAssertEqual(cpu.run(24).steps, 1) // cold write TLB
            XCTAssertEqual(host.calls, 3)
            cpu.reset()
            avz_native_memory_fast_path_set_dc_zva(cpu.path, 0x14)
            XCTAssertEqual(cpu.run(24).steps, 1)
            XCTAssertEqual(host.calls, 4)
        }
    }

    func testMappedHostKeepsFinalSystemCheckpointBeforeLoopExit() throws {
        let host = Host()
        try withLoop(host: host) { cpu in
            avz_native_memory_fast_path_set_dc_zva(cpu.path, 4)
            XCTAssertEqual(cpu.run(64).fast_path_steps, 20)
            XCTAssertEqual(host.calls, 0)
            XCTAssertEqual(cpu.bytes[0x2140], 0xff)
            let final = cpu.run(44)
            XCTAssertEqual(final.steps, 1)
            XCTAssertEqual(host.calls, 1)
            XCTAssertEqual(avz_native_execution_context_pc(cpu.context), 0x1004)
            XCTAssertEqual(cpu.bytes[0x2140], 0)
            XCTAssertEqual(cpu.run(3).steps, 3)
            let state = cpu.snapshot()
            XCTAssertEqual(state[8], 0x2180)
            XCTAssertEqual(state.suffix(2), [0x1010, 0x8000_0005])
        }
    }

    func testTimerDeadlineCanInterruptBeforeArithmetic() throws {
        try withLoop { cpu in
            avz_native_memory_fast_path_set_dc_zva(cpu.path, 4)
            var state = AVZNativeArchitecturalState()
            state.timer_cycles_per_instruction = 1
            state.cntv_ctl_el0 = 1
            state.cntv_cval_el0 = 1
            avz_native_memory_fast_path_set_architectural_state(cpu.path, &state)
            let result = cpu.run(24)
            XCTAssertEqual(result.steps, 1)
            XCTAssertEqual(result.status, UInt32(AVZ_NATIVE_STATUS_YIELDED))
            XCTAssertEqual(cpu.snapshot()[8], 0x2000)
            XCTAssertEqual(avz_native_execution_context_pc(cpu.context), 0x1004)
            XCTAssertEqual(cpu.bytes[0x203f], 0)
            XCTAssertEqual(cpu.bytes[0x2040], 0xff)
        }
    }
}
