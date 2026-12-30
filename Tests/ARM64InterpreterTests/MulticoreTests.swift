import ARM64Interpreter
import XCTest

final class MulticoreTests: XCTestCase {
    private let halt: UInt32 = 0xd440_0000
    private let increment: UInt32 = 0x9100_0400
    private let back: UInt32 = 0x17ff_ffff

    func testBoundedRoundsAndIndependentRegisters() throws {
        let m = try ARM64Machine(coreCount: 4, memorySize: 8192, baseAddress: 0x4000)
        try m.load([increment, back])
        for i in 0..<m.coreCount {
            var state = try m.state(for: i)
            XCTAssertEqual(state.pc, 0x4000)
            state.x[0] = UInt64(i * 100)
            try m.setState(state, for: i)
            try m.setFloatingPointState(fpcr: UInt64(i) << 22, fpsr: 0, for: i)
        }
        for _ in 0..<20 {
            let results = try m.run(instructionBudgets: [0, 2, 4, 6])
            XCTAssertEqual(results.map(\.steps), [0, 2, 4, 6])
            XCTAssertTrue(results.allSatisfy { $0.reason == .instructionLimit })
        }
        for i in 0..<4 {
            XCTAssertEqual(try m.state(for: i).x[0], UInt64(i * 120))
            XCTAssertEqual(try m.floatingPointState(for: i).fpcr, UInt64(i) << 22)
        }
        XCTAssertEqual(try m.step(core: 3).steps, 1)
        XCTAssertEqual(try m.state(for: 3).pc, 0x4004)
        XCTAssertEqual(try m.state(for: 0).pc, 0x4000)
    }

    func testFaultWaitAndHaltAreLocal() throws {
        let m = try ARM64Machine(coreCount: 4, memorySize: 4096)
        try m.load([0xd503_207f, halt, increment, back]) // WFI, HLT, loop
        for (id, pc) in [4096, 0, 4, 8].enumerated() {
            try m.setState(CPUState(pc: UInt64(pc)), for: id)
        }
        let first = try m.run(maxInstructionsPerCore: 100)
        XCTAssertEqual(first.map(\.reason), [.instructionFetchFault(address: 4096),
                                             .waitForInterrupt, .halted, .instructionLimit])
        XCTAssertEqual(first.map(\.steps), [0, 0, 1, 100])
        try m.setState(CPUState(pc: 4), for: 1)
        let next = try m.run(instructionBudgets: [0, 1, 1, 2])
        XCTAssertEqual(next.map(\.steps), [0, 1, 0, 2])
        XCTAssertEqual(try m.state(for: 3).x[0], 51)
    }

    func testPeerAndHostWritesInvalidateWarmCode() throws {
        let m = try ARM64Machine(coreCount: 3, memorySize: 8192)
        try m.load([increment, back])
        _ = try m.run(maxInstructionsPerCore: 10_000)
        try m.load([0xb900_0022, halt], at: 4096) // str w2, [x1]
        var writer = CPUState(pc: 4096)
        writer.x[2] = UInt64(halt)
        try m.setState(writer, for: 1)
        _ = try m.run(instructionBudgets: [0, 2, 0])
        XCTAssertEqual(try m.run(maxInstructionsPerCore: 4).map(\.steps), [1, 0, 1])
        XCTAssertEqual(try m.state(for: 2).x[0], 5000)
        try m.writeMemory([0, 8, 0, 0x91], at: 0) // add x0, x0, #2
        for id in 0..<3 { try m.setState(CPUState(), for: id) }
        _ = try m.run(maxInstructionsPerCore: 4)
        for id in 0..<3 { XCTAssertEqual(try m.state(for: id).x[0], 4) }
    }

    func testPeerStoreBreaksExclusiveReservation() throws {
        let m = try ARM64Machine(coreCount: 2, memorySize: 8192)
        try m.load([0xc85f_7c20, 0xc802_7c23, 0xf900_0023]) // ldxr, stxr, str
        for id in 0..<2 {
            var s = CPUState(pc: id == 0 ? 0 : 8)
            s.x[1] = 4096
            s.x[3] = UInt64(41 + id)
            try m.setState(s, for: id)
        }
        _ = try m.step(core: 0)
        _ = try m.run(instructionBudgets: [0, 1])
        _ = try m.step(core: 0)
        XCTAssertEqual(try m.state(for: 0).x[2], 1)
        XCTAssertEqual(try m.readMemory(at: 4096, count: 1), [42])
    }

    func testWarmObservedStoresRespectExclusiveGranules() throws {
        let machine = try ARM64Machine(coreCount: 2, memorySize: 8192)
        // Core 0 reserves [x1]. Core 1 executes STRB, STRH, STR W or STR X.
        try machine.load([0xc85f_7c20, 0xc802_7c23, 0x3900_0023, 0x7900_0023,
                          0xb900_0023, 0xf900_0023])
        for (index, width) in [1, 2, 4, 8].enumerated() {
            for conflicts in [false, true] {
                var reader = CPUState()
                reader.x[1] = 4096
                reader.x[3] = 42
                var writer = CPUState(pc: UInt64(8 + 4 * index))
                writer.x[1] = UInt64(4096 + (conflicts ? 16 - width : 256))
                writer.x[3] = UInt64.max
                try machine.setState(writer, for: 1)
                _ = try machine.step(core: 1) // warm page before the reservation
                try machine.setState(reader, for: 0)
                _ = try machine.step(core: 0)
                try machine.setState(writer, for: 1)
                _ = try machine.step(core: 1)
                _ = try machine.step(core: 0)
                XCTAssertEqual(try machine.state(for: 0).x[2], conflicts ? 1 : 0)
                XCTAssertEqual(try machine.readMemory(at: writer.x[1], count: width),
                               Array(repeating: 0xff, count: width))
            }
        }
    }

    func testFourCoresContendForOneCounter() throws {
        let m = try ARM64Machine(coreCount: 4, memorySize: 8192)
        try m.load([
            0xc85f_fc20, // ldaxr x0, [x1]
            increment,
            0xc802_fc20, // stlxr w2, x0, [x1]
            0x35ff_ffa2, // cbnz w2, .-12
            0xf100_0463, // subs x3, x3, #1
            0x54ff_ff61, // b.ne .-20
            halt
        ])
        for i in 0..<4 {
            var state = CPUState()
            state.x[1] = 4096
            state.x[3] = 5000
            try m.setState(state, for: i)
        }
        let results = try m.run(maxInstructionsPerCore: 2_000_000)
        XCTAssertTrue(results.allSatisfy { $0.reason == .halted }, "\(results)")
        XCTAssertEqual(try m.readMemory(at: 4096, count: 8), [0x20, 0x4e, 0, 0, 0, 0, 0, 0])
    }

    func testValidationPrecedesAnyExecution() throws {
        for count in [0, -1, 9] {
            XCTAssertThrowsError(try ARM64Machine(coreCount: count, memorySize: 4096))
        }
        let m = try ARM64Machine(coreCount: 8, memorySize: 4096)
        try m.load([halt])
        XCTAssertThrowsError(try m.run(instructionBudgets: [1]))
        XCTAssertThrowsError(try m.run(instructionBudgets: [1, 1, 1, 1, 1, 1, 1, -1]))
        XCTAssertThrowsError(try m.step(core: -1))
        XCTAssertThrowsError(try m.state(for: 8))
        var bad = CPUState()
        bad.x.removeLast()
        XCTAssertThrowsError(try m.setState(bad, for: 1))
        XCTAssertEqual(try m.run(maxInstructionsPerCore: 1).map(\.steps), Array(repeating: 1, count: 8))
        let one = try ARM64Machine(coreCount: 1, memorySize: 4096)
        try one.load([halt])
        XCTAssertEqual(try one.run(maxInstructionsPerCore: 1).first?.reason, .halted)
    }
}

private final class ProbeWorker: ARM64CoreWorker, @unchecked Sendable {
    let condition = NSCondition()
    let started = DispatchSemaphore(value: 0)
    let resume = DispatchSemaphore(value: 0)
    private var ready = false
    private(set) var stops = 0
    private(set) var exits = 0

    func schedule() {
        condition.withLock {
            ready = true
            condition.signal()
        }
    }

    func nextAction() -> ARM64CoreAction {
        guard ready else { return .park }
        ready = false
        return .run { [self] in
            started.signal()
            _ = resume.wait(timeout: .now() + 5)
        }
    }

    func willStop() { stops += 1 }
    func didStop() { exits += 1 }
}

extension MulticoreTests {
    func testWorkersOverlapAndShutdownJoinsEachExactlyOnce() {
        let a = ProbeWorker(), b = ProbeWorker()
        // Publish before launch to exercise the predicate even without a waiter.
        a.schedule()
        let cluster = ARM64CoreCluster(secondaries: [a, b])
        XCTAssertEqual(a.started.wait(timeout: .now() + 2), .success)
        b.schedule()
        XCTAssertEqual(b.started.wait(timeout: .now() + 2), .success)
        a.resume.signal()
        b.resume.signal()
        cluster.stop()
        cluster.stop()
        for worker in [a, b] {
            XCTAssertEqual(worker.stops, 1)
            XCTAssertEqual(worker.exits, 1)
        }
    }
}
