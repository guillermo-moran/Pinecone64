# Pinecone64

Pinecone64 is a standalone AArch64 interpreter for macOS 13+ and iOS 17+.
Import `ARM64Interpreter` in Swift to load instruction words, run a bounded
number of instructions and inspect registers or memory. The Swift API wraps
a cached C interpreter with private little-endian RAM. It runs without a JIT,
a guest operating system, a hypervisor or any external package dependencies.

## Build in Xcode

Open `Pinecone64.xcodeproj`, choose the shared **Pinecone64** scheme, and
select My Mac, an iOS device or an iOS Simulator. Press **⌘B** to build
`ARM64Interpreter.framework` or **⌘U** to run the tests on a supported
destination. The macOS Xcode test target requires macOS 14 or later.

The project is checked in. After changing the project definition in
`project.yml`, regenerate it with `xcodegen generate --spec project.yml`.

## Add the interpreter to an app

Choose one integration method to avoid linking the interpreter twice.

### Swift Package Manager

Add this directory as a local package in Xcode and link the
**ARM64Interpreter** product. For a sibling Swift package, use these entries
in the consumer's `Package.swift`.

```swift
// Package dependencies
.package(path: "../Pinecone64")

// Target dependencies
.product(name: "ARM64Interpreter", package: "Pinecone64")
```

### Binary framework

With Xcode 16 or later selected, run these commands from the repository root.

```sh
./scripts/build-xcframework.sh
./scripts/test-xcframework.sh
```

Add `dist/ARM64Interpreter.xcframework` to the app target under **Frameworks,
Libraries, and Embedded Content** and choose **Embed & Sign**. The build
script archives unsigned Release frameworks and their debug symbols for iOS
devices (arm64), iOS Simulator (arm64 and x86_64), and macOS (arm64 and
x86_64). The C engine is included. Clients only import the Swift module.

The verification script links a standalone client for each architecture
and executes the macOS client on the build machine. It should print
`3 halted 42`.

## Run a program

```swift
import ARM64Interpreter

let cpu = try Interpreter(memorySize: 4096)
try cpu.load([
    0xd280_0520, // mov x0, #41
    0x9100_0400, // add x0, x0, #1
    0xd440_0000  // hlt #0
])
let result = try cpu.run(maxInstructions: 100)
print(result.steps, result.reason, cpu.state[register: 0]) // 3 halted 42
```

## Execution contract

- Each instance owns one CPU, its decoded block cache, and zeroed RAM. Serialize
  calls and register edits on that instance. Independent instances share no
  guest memory. Use a release build for performance measurements.
- `memorySize` and `baseAddress` must be multiples of 4096 bytes. Size must be
  positive. PC starts at the base and SP starts at zero. Set SP explicitly for
  programs that use a stack.
- `load(_:at:)` writes aligned 32-bit instructions. The address defaults to
  the base. `writeMemory(_:at:)` and `readMemory(at:count:)` work with bytes.
  Addresses are guest addresses. Writes invalidate affected cached code and
  leave PC unchanged.
- Edit `state` between calls to set PC, SP, PSTATE, the 31 X registers, or
  the 32 vector registers. `fpcr` and `fpsr` live on the interpreter. Restoring
  register state alone does not restore memory. Keep any exclusive reservation
  address, size, and generation together. A reservation must be naturally
  aligned and its size must be 1, 2, 4, 8, or 16 bytes.
- `step()` runs at most one instruction. `run(maxInstructions:)` returns
  the number retired during that call and a stop reason. A zero budget leaves
  state unchanged. Budgets count instructions. Registers stay in the native
  engine between calls until you read or edit them. A saved Swift copy of
  `state` stays independent of later runs.
- A vector transfer that crosses the RAM boundary faults before changing RAM,
  vector registers, or the base register. Unaligned exclusive accesses and
  atomic read-modify-write operations return `dataFault`. Ordinary scalar
  loads and stores may cross internal pages.

| Stop reason | Where execution resumes |
| --- | --- |
| `instructionLimit` | Call again to continue at the next instruction. |
| `halted` | HLT retires and advances PC. Clear `state.halted` to resume. |
| `supervisorCall`, `breakpoint`, `waitForEvent`, `waitForInterrupt` | PC stays at the trap. Handle it in the host and advance PC by four to skip it. |
| `instructionFetchFault`, `dataFault`, `unsupportedInstruction` | PC stays at the unexecuted instruction. Fix the address, change the code, or end the run. |

Host mistakes such as an invalid RAM range throw `InterpreterError`. The flat
CPU executes the native engine's supported instructions. It provides no ELF
loader, syscall implementation, MMU setup, virtual devices, or Swift VM fallback.
Treat it as research software and run trusted programs.

## Tests and benchmarks

```sh
swift test -c release
swift run --package-path examples/InterpreterBenchmark -c release InterpreterBenchmark
```

The benchmark consumes the local package from a separate executable. It
reports median nanoseconds per guest instruction across seven timed samples
after warmup and checks the instruction count and register state.

## Source and notices

Extracted from Pinecone at `b62c41fa8f8e805c8a6f7fbd60681d4cf7ee1049`.
The Swift interface lives in `Sources/ARM64Interpreter`. The C engine and its
generated instruction dictionary live in `Sources/ARM64VizNative`.

Keep the license notices in the source files. The GPL version 2 text for
files marked `GPL-2.0-or-later` is in [LICENSES/GPL-2.0.txt](LICENSES/GPL-2.0.txt).
