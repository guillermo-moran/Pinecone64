import ARM64VizNative
import Dispatch

struct TraceCounters: Codable {
    var blocks: UInt64 = 0
    var traceBlocks: UInt64 = 0
    var traceDispatches: UInt64 = 0
    var fills: UInt64 = 0
    var scalarTraces: UInt64 = 0
    var aceTraces: UInt64 = 0
    var alternateHits: UInt64 = 0
    var fastSteps: UInt64 = 0
}

private func branch(_ words: Int) -> UInt32 {
    0x1400_0000 | (UInt32(truncatingIfNeeded: words) & 0x03ff_ffff)
}

enum Workload: String, CaseIterable {
    case ring = "64-block ring"
    case mixed = "Mixed ACE trace"
    case alternating = "Alternating branch"
    case indirect = "64 indirect targets"
    case observed = "Observed store"
    case neighbor = "Store near reservation"
    case pair = "RAM load and store pair"
    case observedPair = "Observed store pair"
    case zero = "DC ZVA page"

    // Each complete iteration returns to PC zero and increments X0 once.
    var program: [UInt32] {
        let add: UInt32 = 0x9100_0400
        switch self {
        case .ring:
            var words = [add, branch(1)]
            for _ in 1..<64 { words += [0x9100_0463, branch(1)] } // add x3, x3, #1
            words[127] = branch(-127)
            return words
        case .mixed:
            return [
                0xd282_4683, 0xf2aa_cf03, branch(1), // movz/movk x3
                add, branch(1),
                0x9100_0484, 0x9100_04a5, branch(-7) // add x4 and x5
            ]
        case .alternating:
            return [
                add, 0x3600_0060,                 // tbz w0, #0, even
                0x9100_0463, branch(-3),          // odd
                0x9100_0484, branch(-5)           // even
            ]
        case .indirect:
            // and x1,x0,#63 / adr x2,0x100 / add x2,x2,x1,lsl #4 / br x2
            var words = [UInt32](repeating: 0, count: 64 + 4 * 64)
            words[0...4] = [add, 0x9240_1401, 0x1000_07c2, 0x8b01_1042, 0xd61f_0040]
            for target in 0..<64 {
                let i = 64 + 4 * target
                words[i] = 0x9100_0463
                words[i + 1] = branch(-i - 1)
            }
            return words
        case .observed, .neighbor:
            return [0xf940_0020, add, 0xf900_0020, branch(-3)]
        case .pair, .observedPair:
            return [0xa940_0820, add, 0xa900_0820, branch(-3)] // ldp / add / stp / b
        case .zero:
            return [
                0xd284_0008, 0xd281_f802, branch(1), // x8 = 8192, x2 = 4032
                0xd50b_7428, 0x8b05_0108, 0xeb05_0042, 0x54ff_ffaa, // 64 lines
                add, branch(-8)
            ]
        }
    }

    var period: UInt64 {
        switch self {
        case .ring: return 128
        case .mixed: return 8
        case .indirect: return 7
        case .alternating, .observed, .neighbor, .pair, .observedPair: return 4
        case .zero: return 3 + 64 * 4 + 2
        }
    }

    func run() -> Measurement {
        let memory = avz_guest_memory_create(16384)!
        defer { avz_guest_memory_destroy(memory) }
        let cache = avz_native_block_cache_create()!
        defer { avz_native_block_cache_destroy(cache) }
        let path = avz_native_memory_fast_path_create_flat(memory, 0, cache)!
        defer { avz_native_memory_fast_path_destroy(path) }
        let context = avz_native_execution_context_create_full_system()!
        defer { avz_native_execution_context_destroy(context) }
        let opaque = UnsafeMutableRawPointer(path)
        let bytes = avz_guest_memory_bytes(memory)!
        program.withUnsafeBytes { bytes.update(from: $0.bindMemory(to: UInt8.self).baseAddress!, count: $0.count) }
        var x = [UInt64](repeating: 0, count: 31)
        x[1] = 8192
        if self == .zero {
            x[5] = 64
            avz_native_memory_fast_path_set_dc_zva(path, 4)
            avz_native_memory_fast_path_set_detailed_statistics_enabled(path, 1)
        }
        if self == .pair || self == .observedPair {
            precondition(avz_native_fast_memory_write(opaque, x[1] + 8, 8, 0x5678_1234) == 1)
        }
        if self == .observed || self == .neighbor || self == .observedPair {
            var value: UInt64 = 0, generation: UInt64 = 0
            let address = x[1] + (self == .neighbor ? 256 : 0)
            precondition(avz_native_fast_memory_exclusive_read(opaque, address, 8, &value, &generation) == 1)
        }
        avz_native_execution_context_load(context, x, nil, nil, 0, 0, 0, 0, 0, 0, 0, 0, 0)
        var key = AVZNativeBlockKey()
        var samples = [Double]()
        var counters = TraceCounters()
        var iterations: UInt64 = 0
        var afterWarmup = AVZNativeACETraceStatistics()
        var warmHits: UInt64 = 0
        var warmFills: UInt64 = 0
        for round in 0...7 {
            let count = round == 0 ? 2048 : 2_000_000 / period
            let steps = count * period
            if self == .zero {
                bytes.advanced(by: 8192).update(repeating: 0xa5, count: 4097)
                avz_guest_memory_note_write(memory, 8192, 4097)
            }
            avz_native_execution_context_reset_chain(context)
            let start = DispatchTime.now().uptimeNanoseconds
            var left = steps
            var fastSteps: UInt64 = 0
            // A system instruction ends a chain even when the host has more budget.
            while left > 0 {
                let result = avz_native_execution_context_run_cached_chain_checkpointed_fast_memory(
                    context, cache, &key, left, left, left, 1024,
                    { _, _, _, _, _, _, remaining in remaining }, nil,
                    avz_native_fast_fetch_instruction, opaque, avz_native_fast_memory_read,
                    avz_native_fast_memory_write, avz_native_fast_memory_can_access,
                    avz_native_fast_memory_fill, nil, nil, avz_native_fast_execute_system_instruction,
                    nil, nil, nil, opaque)
                precondition(result.steps > 0 && result.steps <= left, rawValue)
                left -= result.steps
                precondition(result.status == AVZ_NATIVE_STATUS_MAX_STEPS ||
                             (self == .zero && result.status == AVZ_NATIVE_STATUS_OUTSIDE_BLOCK), rawValue)
                fastSteps += result.fast_path_steps
                if round > 0 {
                    counters.blocks += result.blocks
                    counters.traceBlocks += result.superblock_blocks
                    counters.traceDispatches += result.superblock_dispatches
                }
            }
            let elapsed = DispatchTime.now().uptimeNanoseconds - start
            var pc: UInt64 = 0, sp: UInt64 = 0, flags: UInt64 = 0, halted: UInt8 = 0
            avz_native_execution_context_store(context, &x, nil, nil, &sp, &pc, &flags,
                                               nil, nil, nil, nil, nil, &halted)
            iterations += count
            precondition(pc == 0 && x[0] == iterations && halted == 0, rawValue)
            switch self {
            case .ring: precondition(x[3] == 63 * iterations)
            case .mixed: precondition(x[3] == 0x5678_1234 && x[4] == iterations && x[5] == iterations)
            case .indirect: precondition(x[3] == iterations && x[1] == iterations % 64)
            case .alternating: precondition(x[3] == (iterations + 1) / 2 && x[4] == iterations / 2)
            case .observed, .neighbor, .pair, .observedPair:
                precondition(UnsafeRawPointer(bytes + 8192).load(as: UInt64.self) == iterations)
                if self == .pair || self == .observedPair {
                    precondition(x[2] == 0x5678_1234 && UnsafeRawPointer(bytes + 8200).load(as: UInt64.self) == x[2])
                }
            case .zero:
                precondition(x[8] == 12288 && x[2] == UInt64.max - 63 && bytes[12288] == 0xa5)
                precondition(UnsafeBufferPointer(start: bytes + 8192, count: 4096).allSatisfy { $0 == 0 })
                precondition(fastSteps >= count * 64 * 3, "DC ZVA batching was lost")
            }
            if round == 0 {
                afterWarmup = avz_native_execution_context_ace_trace_statistics(context)
                warmHits = avz_native_execution_context_alternate_trace_hits(context)
                warmFills = avz_native_memory_fast_path_statistics(path).fill_hits
                continue
            }
            samples.append(Double(elapsed) / Double(steps))
            counters.fastSteps += fastSteps
        }
        let stats = avz_native_execution_context_ace_trace_statistics(context)
        counters.scalarTraces = stats.scalar_dispatches - afterWarmup.scalar_dispatches
        counters.aceTraces = stats.ace_dispatches - afterWarmup.ace_dispatches
        counters.alternateHits = avz_native_execution_context_alternate_trace_hits(context) - warmHits
        counters.fills = avz_native_memory_fast_path_statistics(path).fill_hits - warmFills
        switch self {
        case .ring:
            precondition(counters.scalarTraces > 0 && counters.aceTraces == 0)
        case .mixed:
            precondition(counters.scalarTraces > 0 && counters.aceTraces > 0)
        case .alternating, .indirect:
            precondition(counters.alternateHits > 0 && counters.traceBlocks > counters.blocks / 2)
        case .zero:
            precondition(counters.fills > 0 && counters.fills < 2 * (iterations - 2048))
        case .observed, .neighbor, .pair, .observedPair:
            break
        }
        return Measurement(name: rawValue, nsPerInstruction: samples.sorted()[3], counters: counters)
    }
}
