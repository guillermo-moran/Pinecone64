import ARM64Interpreter
import XCTest

final class BitAndLaneTests: XCTestCase {
    private let a = ARM64VectorRegister(low: 0x8000_0000_ff01_8000, high: 0x0000_0000_0000_0000)
    private let b = ARM64VectorRegister(low: 0x0000_8000_80ff_8000, high: 0xffff_ffff_ffff_ffff)

    func testBitOperationsAtBothWidths() throws {
        let cpu = try Interpreter(memorySize: 4096)
        let words: [UInt32] = [0x5ac00000, 0xdac00000].flatMap { (base: UInt32) -> [UInt32] in
            (0...5).compactMap { op in
                if op == 3 && base == 0x5ac00000 { return nil }
                return base | UInt32(op << 10) | UInt32((base == 0x5ac00000 ? 1 : 7) + op)
            }
        }
        try cpu.load(words)
        for input: UInt64 in [0, 1, .max, 0xffff_ffff_0000_0000, 1 << 31, 1 << 63, 0x0123_4567_89ab_cdef] {
            cpu.state.pc = cpu.baseAddress
            cpu.state.x[0] = input
            cpu.state.pstate = 0xa000_0000
            XCTAssertEqual(try cpu.run(maxInstructions: 11).steps, 11)
            XCTAssertEqual(cpu.state.pstate, 0xa000_0000)
            for width in [32, 64] {
                let start = width == 32 ? 1 : 7
                let value = input & (UInt64.max >> (64 - width))
                var reversed: UInt64 = 0
                for i in 0..<width { reversed |= ((value >> i) & 1) << (width - 1 - i) }
                XCTAssertEqual(cpu.state.x[start], reversed)
                for op in 1...(width == 32 ? 2 : 3) {
                    var swapped: UInt64 = 0
                    for i in 0..<(width / 8) {
                        let offset = (i ^ ((1 << op) - 1)) * 8
                        swapped |= ((value >> (i * 8)) & 255) << offset
                    }
                    XCTAssertEqual(cpu.state.x[start + op], swapped)
                }
                let aligned = value << (64 - width)
                let signed = aligned >> 63 == 1 ? ~aligned : aligned
                XCTAssertEqual(cpu.state.x[start + 4], UInt64(min(width, aligned.leadingZeroBitCount)))
                XCTAssertEqual(cpu.state.x[start + 5], UInt64(min(width, signed.leadingZeroBitCount) - 1))
            }
        }
    }

    private func check(_ opcode: UInt32, width: Int, full: Bool,
                       lane: (UInt64, UInt64, UInt64) -> UInt64) throws {
        let cpu = try Interpreter(memorySize: 4096)
        try cpu.load([opcode | (full ? 0x4000_0000 : 0)]) // Rd aliases Rn = V0
        cpu.state.v[0] = a
        cpu.state.v[1] = b
        cpu.state.pstate = 0xb000_0000
        let mask = UInt64.max >> (64 - width)
        func expected(_ x: UInt64, _ y: UInt64) -> UInt64 {
            var result: UInt64 = 0
            for shift in stride(from: 0, to: 64, by: width) {
                result |= lane((x >> shift) & mask, (y >> shift) & mask, mask) << shift
            }
            return result
        }
        XCTAssertEqual(try cpu.run(maxInstructions: 1).steps, 1)
        XCTAssertEqual(cpu.state.v[0], .init(low: expected(a.low, b.low),
                                             high: full ? expected(a.high, b.high) : 0),
                       "opcode \(String(opcode, radix: 16)), full \(full)")
        XCTAssertEqual(cpu.state.v[1], b)
        XCTAssertEqual(cpu.state.pstate, 0xb000_0000)
    }

    func testCompareMasksAtEveryWidth() throws {
        let bases: [UInt32] = [
            0x2e218c00, 0x0e218c00, 0x2e213400, 0x2e213c00,
            0x0e209800, 0x0e208800, 0x2e208800, 0x0e20a800, 0x2e209800,
            0x0e213400, 0x0e213c00
        ]
        for size in 0...3 {
            let width = 8 << size
            for full in [false, true] {
                for (op, base) in bases.enumerated() {
                    if width == 64 && !full && op == 1 { continue } // No scalar CMTST in decoder.
                    let scalar: UInt32 = width == 64 && !full ? 0x5000_0000 : 0
                    try check(base | UInt32(size << 22) | scalar, width: width, full: full) { x, y, mask in
                        let lhs = Int64(bitPattern: x << (64 - width))
                        let rhs = Int64(bitPattern: y << (64 - width))
                        let cases = [x == y, x & y != 0, x > y, x >= y, x == 0, lhs > 0, lhs >= 0,
                                     lhs < 0, lhs <= 0, lhs > rhs, lhs >= rhs]
                        return cases[op] ? mask : 0
                    }
                }
            }
        }
    }

    func testVectorPopulationAndLeadingZeroCounts() throws {
        for full in [false, true] {
            try check(0x0e205800, width: 8, full: full) { x, _, _ in UInt64(x.nonzeroBitCount) }
            for size in 0...2 {
                let width = 8 << size
                try check(0x2e204800 | UInt32(size << 22), width: width, full: full) { x, _, _ in
                    UInt64(x.leadingZeroBitCount - (64 - width))
                }
            }
        }
    }
}
