import Foundation

/// A bounded, shared-memory AArch64 machine. As with Interpreter, serialize
/// host access. Each run joins all selected slices before returning or throwing.
public final class ARM64Machine {
    public enum ConfigurationError: Error, Equatable {
        case invalidCoreCount
        case invalidCore(Int)
        case invalidBudgetCount
    }

    /// Only the host accesses the CPU between rounds. A signal hands ownership
    /// to the worker until publication through the completion semaphore.
    private final class Secondary: ARM64CoreWorker, @unchecked Sendable {
        let cpu: Interpreter
        let condition = NSCondition()
        private let finished = DispatchSemaphore(value: 0)
        private var budget: Int?
        private var result: Result<Interpreter.ExecutionResult, Error>?

        init(_ cpu: Interpreter) { self.cpu = cpu }

        func submit(_ limit: Int) {
            condition.withLock {
                budget = limit
                condition.signal()
            }
        }

        func nextAction() -> ARM64CoreAction {
            guard let limit = budget else { return .park }
            budget = nil
            return .run { [self] in
                result = Result { try cpu.run(maxInstructions: limit) }
                finished.signal()
            }
        }

        func collect() -> Result<Interpreter.ExecutionResult, Error> {
            finished.wait()
            defer { result = nil }
            return result!
        }
    }

    public static let supportedCoreCounts = 1...8
    public var coreCount: Int { cluster.coreCount }
    public var baseAddress: UInt64 { primary.baseAddress }
    public var memorySize: Int { primary.memorySize }

    private let primary: Interpreter
    private let secondaries: [Secondary]
    private let cluster: ARM64CoreCluster

    /// All cores start at baseAddress with zeroed registers. Assign per-core
    /// entry points, arguments and stack pointers before the first run.
    public init(coreCount: Int, memorySize: Int, baseAddress: UInt64 = 0) throws {
        guard Self.supportedCoreCounts.contains(coreCount) else {
            throw ConfigurationError.invalidCoreCount
        }
        let ram = try FlatMemory(base: baseAddress, count: memorySize)
        primary = try Interpreter(ram: ram)
        secondaries = try (1..<coreCount).map { _ in Secondary(try Interpreter(ram: ram)) }
        cluster = ARM64CoreCluster(secondaries: secondaries)
    }

    private func cpu(_ id: Int) throws -> Interpreter {
        guard (0..<coreCount).contains(id) else { throw ConfigurationError.invalidCore(id) }
        return id == 0 ? primary : secondaries[id - 1].cpu
    }

    public func state(for core: Int) throws -> CPUState { try cpu(core).state }

    public func setState(_ state: CPUState, for core: Int) throws {
        let target = try cpu(core)
        try state.validate()
        target.state = state
    }

    public func floatingPointState(for core: Int) throws -> (fpcr: UInt64, fpsr: UInt64) {
        let target = try cpu(core)
        return (target.fpcr, target.fpsr)
    }

    public func setFloatingPointState(fpcr: UInt64, fpsr: UInt64, for core: Int) throws {
        let target = try cpu(core)
        target.fpcr = fpcr
        target.fpsr = fpsr
    }

    public func load(_ instructions: [UInt32], at address: UInt64? = nil) throws {
        try primary.load(instructions, at: address)
        for worker in secondaries {
            worker.cpu.invalidateCode(at: address ?? baseAddress, count: instructions.count * 4)
        }
    }

    public func readMemory(at address: UInt64, count: Int) throws -> [UInt8] {
        try primary.readMemory(at: address, count: count)
    }

    public func writeMemory(_ bytes: [UInt8], at address: UInt64) throws {
        try primary.writeMemory(bytes, at: address)
        for worker in secondaries {
            worker.cpu.invalidateCode(at: address, count: bytes.count)
        }
    }

    /// Step only this core while all peers remain parked.
    public func step(core: Int) throws -> Interpreter.ExecutionResult {
        try cpu(core).step()
    }

    public func run(maxInstructionsPerCore limit: Int) throws -> [Interpreter.ExecutionResult] {
        try run(instructionBudgets: Array(repeating: limit, count: coreCount))
    }

    /// One budget and one result per core, in core ID order. Zero leaves a
    /// core parked. A fault or wait on one core does not cancel its peers.
    public func run(instructionBudgets limits: [Int]) throws -> [Interpreter.ExecutionResult] {
        guard limits.count == coreCount else { throw ConfigurationError.invalidBudgetCount }
        guard limits.allSatisfy({ $0 >= 0 }) else { throw InterpreterError.invalidInstructionLimit }
        for (index, worker) in secondaries.enumerated() where limits[index + 1] > 0 {
            worker.submit(limits[index + 1])
        }
        var outcomes = [Result { try primary.run(maxInstructions: limits[0]) }]
        for (index, worker) in secondaries.enumerated() {
            outcomes.append(limits[index + 1] > 0
                ? worker.collect()
                : Result { try worker.cpu.run(maxInstructions: 0) })
        }
        // An engine failure can leave partial progress. Always rejoin all
        // other workers before propagating it to the host.
        return try outcomes.map { try $0.get() }
    }
}
