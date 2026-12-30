import ARM64Interpreter
import Dispatch
import Foundation

struct Measurement: Codable {
    let name: String
    let nsPerInstruction: Double
    var counters: TraceCounters? = nil
}

private var results = [Measurement]()
let args = Array(CommandLine.arguments.dropFirst())
let jsonOutput = args == ["--json"]
var baseline = [Measurement]()
var threshold = 0.0
if !args.isEmpty && !jsonOutput {
    guard args.count == 3, args[0] == "--compare",
          let percent = Double(args[2]), percent >= 0, percent.isFinite else {
        print("Usage: InterpreterBenchmark [--json | --compare baseline.json allowed-percent]")
        exit(2)
    }
    threshold = percent
    do {
        let data = try Data(contentsOf: URL(fileURLWithPath: args[1]))
        baseline = try JSONDecoder().decode([Measurement].self, from: data)
    } catch {
        print("Cannot read benchmark baseline \(args[1]). \(error.localizedDescription)")
        exit(2)
    }
}

// Each loop increments X0 exactly once and returns to PC zero. Warm up first,
// then check the retired count and final registers for every timed sample.
func measure(_ name: String, code: [UInt32], calls: Int, budget: Int) throws {
    let cpu = try Interpreter(memorySize: 8192)
    cpu.state.x[1] = 4096
    try cpu.load(code)
    let warmup = try cpu.run(maxInstructions: code.count * 8192)
    precondition(warmup.reason == .instructionLimit && cpu.state.x[0] == 8192)

    let instructions = calls * budget
    var samples = [Double]()
    for round in 1...7 {
        let start = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<calls {
            let result = try cpu.run(maxInstructions: budget)
            precondition(result.steps == budget && result.reason == .instructionLimit)
        }
        let elapsed = DispatchTime.now().uptimeNanoseconds - start
        precondition(cpu.state.pc == 0)
        precondition(cpu.state.x[0] == UInt64(8192 + round * instructions / code.count))
        samples.append(Double(elapsed) / Double(instructions))
    }
    let median = samples.sorted()[samples.count / 2]
    results.append(Measurement(name: name, nsPerInstruction: median))
}

let increment: UInt32 = 0x9100_0400 // add x0, x0, #1
let loop: [UInt32] = [increment, 0x17ff_ffff]
try measure("Single step", code: loop, calls: 180_000, budget: 1)
try measure("64-instruction slices", code: loop, calls: 60_000, budget: 64)
try measure("Integer branch", code: [
    increment, 0xf100_001f, 0x54ff_ffc1 // cmp x0, #0 / b.ne -8
], calls: 1, budget: 9_000_000)
try measure("SIMD broadcast", code: [
    0x4e01_0c00, increment, 0x17ff_fffe // dup v0.16b, w0 / add / b -8
], calls: 1, budget: 9_000_000)
try measure("RAM load and store", code: [
    0xf940_0020, increment, 0xf900_0020, 0x17ff_fffd // ldr / add / str / b -12
], calls: 1, budget: 8_000_000)

results += Workload.allCases.map { $0.run() }

func rounded(_ value: Double) -> Double { (value * 100).rounded() / 100 }

if jsonOutput {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    print(String(decoding: try encoder.encode(results), as: UTF8.self))
} else {
    if !args.isEmpty {
        guard baseline.map(\.name).sorted() == results.map(\.name).sorted(),
              baseline.allSatisfy({ $0.nsPerInstruction > 0 }) else {
            print("Baseline must contain one positive measurement for each workload")
            exit(2)
        }
    }
    var regression = false
    for result in results {
        var line = "\(result.name)  \(rounded(result.nsPerInstruction)) ns/instruction"
        if let c = result.counters {
            if c.fills > 0 {
                line += "  \(c.fills) fills"
            } else {
                let dispatches = c.blocks - c.traceBlocks + c.traceDispatches
                line += "  \(rounded(Double(c.blocks) / Double(dispatches))) blocks/dispatch"
            }
            line += "  scalar \(c.scalarTraces)  ACE \(c.aceTraces)"
            line += "  alternate hits \(c.alternateHits)  fast steps \(c.fastSteps)"
        }
        if let prior = baseline.first(where: { $0.name == result.name }) {
            let delta = (result.nsPerInstruction / prior.nsPerInstruction - 1) * 100
            line += "  \(rounded(delta))%"
            if delta > threshold {
                regression = true
                line += "  REGRESSION"
            }
        }
        print(line)
    }
    if regression { exit(1) }
}
