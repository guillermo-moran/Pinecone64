import ARM64Interpreter
import XCTest

final class FixedPointConversionTests: XCTestCase {
    func testLXDEInPlaceConversionAndImmediateMove() throws {
        let cpu = try Interpreter(memorySize: 4096)
        try cpu.load([
            0x5f7ae6f7, // scvtf d23, d23, #6 (observed during LXDE startup)
            0x4f01e664, // movi v4.16b, #51 (immh = 0)
        ])
        cpu.state.v[23] = .init(low: UInt64(bitPattern: -96), high: .max)
        cpu.state.pstate = 0xb000_0000
        XCTAssertEqual(try cpu.run(maxInstructions: 2).steps, 2)
        XCTAssertEqual(cpu.state.v[23], .init(low: (-1.5).bitPattern, high: 0))
        XCTAssertEqual(cpu.state.v[4], .init(low: 0x3333333333333333, high: 0x3333333333333333))
        XCTAssertEqual(cpu.state.pstate, 0xb000_0000)
    }

    func testScalarWidthsAndScaleLimits() throws {
        let cpu = try Interpreter(memorySize: 4096)
        try cpu.load([
            0x7f40e441, // ucvtf d1, d2, #64
            0x5f3fe483, // scvtf s3, s4, #1
            0x7f20e4c5, // ucvtf s5, s6, #32
            0x7f34fd07, // fcvtzu s7, s8, #12
            0x5f7ffc41, // fcvtzs d1, d2, #1
        ])
        cpu.state.v[2] = .init(low: 1 << 63, high: .max)
        cpu.state.v[4] = .init(low: 0xffff_fffd, high: .max)
        cpu.state.v[6] = .init(low: 0x8000_0000, high: .max)
        cpu.state.v[8] = .init(low: UInt64(Float(1.25).bitPattern), high: .max)
        XCTAssertEqual(try cpu.run(maxInstructions: 4).steps, 4)
        XCTAssertEqual(cpu.state.v[1], .init(low: 0.5.bitPattern, high: 0))
        XCTAssertEqual(cpu.state.v[3], .init(low: UInt64(Float(-1.5).bitPattern), high: 0))
        XCTAssertEqual(cpu.state.v[5], .init(low: UInt64(Float(0.5).bitPattern), high: 0))
        XCTAssertEqual(cpu.state.v[7], .init(low: 5120, high: 0))
        cpu.state.v[2] = .init(low: (-1.75).bitPattern, high: .max)
        XCTAssertEqual(try cpu.step().steps, 1)
        XCTAssertEqual(cpu.state.v[1], .init(low: UInt64(bitPattern: -3), high: 0))
    }

    func testVectorLaneWidths() throws {
        let cpu = try Interpreter(memorySize: 4096)
        try cpu.load([
            0x4f7ae420, // scvtf v0.2d, v1.2d, #6
            0x6f34e462, // ucvtf v2.4s, v3.4s, #12
            0x0f34e462, // scvtf v2.2s, v3.2s, #12
            0x0f7ae420, // reserved Q=0 with 64-bit elements
        ])
        cpu.state.v[1] = .init(low: 32, high: UInt64(bitPattern: -128))
        cpu.state.v[3] = .init(low: 0x00001000_80000000, high: 0x00000000_00000800)
        XCTAssertEqual(try cpu.run(maxInstructions: 2).steps, 2)
        XCTAssertEqual(cpu.state.v[0], .init(low: 0.5.bitPattern, high: (-2.0).bitPattern))
        XCTAssertEqual(cpu.state.v[2], .init(low: 0x3f800000_49000000, high: 0x3f000000))
        XCTAssertEqual(try cpu.step().steps, 1)
        XCTAssertEqual(cpu.state.v[2], .init(low: 0x3f800000_c9000000, high: 0))
        XCTAssertEqual(try cpu.step().reason, .unsupportedInstruction(0x0f7ae420))
    }
}
