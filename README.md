# Pinecone64

**A JIT-free AArch64 interpreter for Swift on macOS and iOS.** Load a program
as 32-bit instruction words, give it a budget, then examine registers, memory
and the reason it stopped. A program can run one instruction at a time for
debugging or stay in the C engine across thousands of instructions.

Pinecone64 speeds up repeated code by remembering how to execute it. It caches
decoded instructions, links blocks that follow one another and can execute
several guest operations with one precompiled handler. The guest bytes stay
in ordinary read/write memory. The interpreter never emits host machine code.

[Quick start](#quick-start) · [Installation](#installation) ·
[Shared-memory multicore](#shared-memory-multicore) · [Swift API](#swift-api) · [Instruction coverage](#instruction-coverage) ·
[Execution pipeline](#execution-pipeline) · [Adaptive compressed execution](#adaptive-compressed-execution) ·
[Memory and invalidation](#memory-and-invalidation) · [Benchmarks](#benchmarks) ·
[Development](#development) · [License](#license)

| Property | Standalone interpreter |
| --- | --- |
| Swift product and import | `ARM64Interpreter` |
| Guest | AArch64, selected A64 instructions, little-endian, 4 bytes per instruction |
| Host | macOS 13+, iOS 17+ and iOS Simulator |
| Implementation | Swift API over a C engine, with specialized paths for Apple silicon |
| Execution | One CPU per `Interpreter`, or 1–8 CPUs per `ARM64Machine` |
| Memory | Contiguous RAM shared within a machine, configurable guest base, 4 KiB guest pages |
| Dependencies | No external Swift packages, hypervisor, guest image or operating system required |
| License | [GPL-2.0-or-later](#license) |

## Quick start

Add the [Swift package](#installation) and put this in a command-line target's
`main.swift`. The three words load 41 into X0, increment it and halt.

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

The budget is an upper bound. `HLT` retires as the third instruction, so
`result.steps` is 3, `cpu.state.pc` is 12 and `cpu.state.halted` is true.
Running again returns `.halted` with zero steps until the host clears the flag.

### Choose the right layer

Use the Swift API to test an instruction sequence, build a register inspector,
step through an algorithm or host a small program with your own trap handlers.
It accepts raw instruction words and bytes. The caller supplies the entry
point, stack, data layout and any services the program expects.

[Pinecone](https://github.com/guillermo-moran/Pinecone) uses the same CPU
sources in a larger system. Its VM supplies virtual devices, interrupt delivery,
address translation and scheduling policy. Pinecone64 manages secondary
threads and timed waits. Pinecone’s native Linux runtime uses a separate
C adapter. The standalone Swift API has no ELF loader, Linux syscall
implementation, board model or display. Loading an application binary into
RAM alone will not start it.

Use trusted guest programs. An instruction budget limits execution work,
but the interpreter runs inside the host process and provides no process
isolation.

## Shared-memory multicore

Use [ARM64Machine](Sources/ARM64Interpreter/ARM64Machine.swift) for
1–8 cores running against the same zeroed RAM. Each core has its own
registers, FPCR, FPSR, exclusive reservation, decoded blocks and ACE cache.
This example gives each core a different argument and a separate output slot.

```swift
import ARM64Interpreter

let machine = try ARM64Machine(coreCount: 4, memorySize: 8192)
try machine.load([
    0x9100_0400, // add x0, x0, #1
    0xf900_0020, // str x0, [x1]
    0xd440_0000  // hlt #0
])
for id in 0..<machine.coreCount {
    var state = try machine.state(for: id)
    state.x[0] = UInt64(id)
    state.x[1] = UInt64(4096 + 8 * id)
    try machine.setState(state, for: id)
}
let results = try machine.run(maxInstructionsPerCore: 100)
print(results.map(\.steps)) // [3, 3, 3, 3]
print(try machine.readMemory(at: 4120, count: 1)) // [4]
```

Core 0 runs on the calling thread. The other cores run on persistent
workers. A round returns once all requested slices finish, with results
in core ID order. Host scheduling determines the actual overlap. A single
guest instruction stream still runs on one core.

- All PCs start at `baseAddress`. Set independent entry points and stack
  regions if the program needs them. Use `floatingPointState(for:)` and
  `setFloatingPointState(fpcr:fpsr:for:)` for floating-point control and status.
- Use `run(instructionBudgets: [1000, 0, 500, 0])` to leave two peers parked
  or `step(core: 2)` to step just one CPU. The budget array must contain one
  nonnegative value per core. Invalid budgets fail before any CPU runs.
- Inspect each stop reason. A fault, wait or halt affects only that core.
  Waits leave the PC at the trapping word. The host handles the event and
  advances the PC before resuming. A halted core remains stopped until its
  state is edited. A thrown engine error can leave partial progress.
- Serialize all host access to a machine. Read or change RAM and register
  state between rounds. Guest programs must synchronize competing accesses
  with suitable instructions such as LDAXR and STLXR. Host writes invalidate
  affected code in every core. Releasing the machine stops its workers.
- The same memory layout and instruction limitations as `Interpreter` apply.
  A machine supplies no operating system, peripheral devices or automatic
  interrupt routing.

### Embedding in a full-system VM

[ARM64CoreCluster](Sources/ARM64Interpreter/ARM64CoreCluster.swift) is the
scheduling layer used by both the flat machine and Pinecone. Each secondary
implements `ARM64CoreWorker` with its own stable condition variable. The
cluster calls `nextAction()` with that lock held. Return `.park` for an
indefinite wait, `.wait(nanoseconds:)` for a deadline, or `.run` with a
bounded slice. The slice executes outside the lock. Publish readiness and
signal under the same condition to avoid lost wakeups. Each wake rechecks
the predicate, including early and spurious wakes.

The embedding host owns primary execution, devices, guest timers and
interrupt semantics. Call `stop()` from the host outside worker callbacks
and locks. All workers receive the stop request before the cluster joins
them. Keep slices bounded so shutdown can progress.

## Installation

Choose a source dependency for development or an XCFramework for binary
integration. Linking both in one target can include the interpreter twice.

### Swift Package Manager

In Xcode, choose **File → Add Package Dependencies**, enter
`https://github.com/guillermo-moran/Pinecone64.git` and select the
**ARM64Interpreter** product. To build against a local checkout, use
**Add Local** and select the directory containing [Package.swift](Package.swift).

The following consumer manifest uses a sibling checkout and Swift tools 5.9.
Place the quick-start program in `Sources/Runner/main.swift` and run
`swift run -c release Runner` from the consumer directory.

```swift
// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Runner",
    platforms: [.macOS(.v13), .iOS(.v17)],
    dependencies: [.package(path: "../Pinecone64")],
    targets: [
        .executableTarget(name: "Runner", dependencies: [
            .product(name: "ARM64Interpreter", package: "Pinecone64")
        ])
    ]
)
```

For a remote dependency, replace the local `.package` entry with
`.package(url: "https://github.com/guillermo-moran/Pinecone64.git", branch: "main")`.
Use a commit revision when you need to reproduce a specific build. The
[benchmark package](examples/InterpreterBenchmark/Package.swift) is a complete
example of a separate executable consuming the library.

### Xcode and binary distribution

Open [Pinecone64.xcodeproj](Pinecone64.xcodeproj), select the shared
**Pinecone64** scheme and choose My Mac, an iOS device or a Simulator.
Press **⌘B** to build `ARM64Interpreter.framework` or **⌘U** to run the tests.
The macOS Xcode test bundle targets macOS 14 or later. The library targets 13.

To package all platforms, select Xcode 16 or later and run these commands
from the repository root.

```sh
./scripts/build-xcframework.sh
./scripts/test-xcframework.sh
```

| Release slice | Architectures |
| --- | --- |
| macOS | arm64, x86_64 |
| iOS device | arm64 |
| iOS Simulator | arm64, x86_64 |

The [build script](scripts/build-xcframework.sh) archives the platforms
separately with library evolution enabled and combines the unsigned frameworks
and available debug symbols in `dist/ARM64Interpreter.xcframework`. Add that
bundle under **Frameworks, Libraries, and Embedded Content** in the app target
and choose **Embed & Sign**. The C engine ships inside the framework. Swift
clients need no bridging header or separate C module.

The [smoke test](scripts/test-xcframework.sh) compiles and links a client
against each architecture, then runs the macOS client for the current host.
Expect `3 halted 42`. Device and Simulator execution require separate runs.

## Swift API

### CPU and memory

| Operation | Contract |
| --- | --- |
| `try Interpreter(memorySize:baseAddress:)` | Allocates zeroed RAM and a CPU. The base defaults to zero. PC starts at the base. Both stack pointers start at zero. |
| `try cpu.load(_:at:)` | Copies an array of `UInt32` words to a 4-byte aligned guest address. Defaults to the RAM base. Leaves PC and halt state unchanged. |
| `try cpu.writeMemory(_:at:)` | Copies bytes into guest RAM and invalidates affected cached code. |
| `try cpu.readMemory(at:count:)` | Returns a copy of the requested bytes. Editing the returned array does not edit RAM. |
| `try cpu.step()` | Equivalent to `run(maxInstructions: 1)`. A normal single instruction returns `.instructionLimit`. |
| `try cpu.run(maxInstructions:)` | Runs synchronously until the budget expires or execution stops. Returns an `Interpreter.ExecutionResult` containing `steps` and `reason`. |

Both `baseAddress` and `memorySize` must be multiples of 4,096. The size must
be positive and the final byte must fit in a `UInt64` guest address. Addresses
passed to the API are absolute guest addresses. For example, with a base of
`0x4000_0000`, the first byte is at `0x4000_0000`. If a program starts elsewhere,
set `cpu.state.pc` explicitly after loading it. Reserve space for a stack and
set `cpu.state.sp` before executing code that uses one.

### Registers and snapshots

| State | Representation |
| --- | --- |
| `state.x` and `state[register: i]` | 31 general registers X0–X30 as `UInt64`. W-register writes zero-extend. Register encoding 31 denotes SP or the zero register according to the instruction. Index 31 is invalid. |
| `state.v` | 32 vector registers V0–V31. Each `ARM64VectorRegister` holds `low` and `high` 64-bit halves. Scalar FP and vector instructions share this bank. |
| `state.pc`, `state.sp` | 64-bit program counter and the stack pointer used by the flat engine. |
| `state.pstate` | Processor state, including the N, Z, C and V flags in bits 31–28. `currentExceptionLevel` reads bits 3–2. |
| `state.spEL1`, `state.activeStackPointerBank` | Shared VM state and bank selection metadata. The flat Swift bridge transfers `sp`. It does not automatically swap in `spEL1`. |
| `cpu.fpcr`, `cpu.fpsr` | Floating-point control and status registers, stored separately from `CPUState`. |
| `state.halted` | Sticky stop flag. Clear it and choose a valid PC to resume. |
| `state.exclusiveReservationAddress`, `state.exclusiveReservationSize`, `state.exclusiveReservationGeneration` | The exclusive monitor's address, access size and memory generation. Preserve or clear all three together. |

`CPUState` is a `Codable`, `Equatable`, `Sendable` value. Reading it creates
a register snapshot that remains independent of later execution. To save a
program's complete working state, also account for RAM, FPCR, FPSR and any
host-side services. Restoring a register snapshot cannot rewind memory writes
or a host action. An exclusive reservation can become stale after a write.

Serialize access to each `Interpreter`, including memory reads and register
edits. Separate instances own independent RAM and execution state. For an
interactive app, give the CPU a serial worker, run bounded slices, and send
snapshots to the UI at the rate it displays them. A budget counts guest
instructions, so it cannot guarantee a wall-clock deadline.

### Stops and resumption

`steps` counts instructions retired **during this call**. An instruction that
reports an unhandled trap, wait or fault has not retired. Prior instructions
in the same call remain committed.

| `Interpreter.StopReason` | PC on return | Host action |
| --- | --- | --- |
| `.instructionLimit` | Next instruction to execute | Continue with another budget. Zero requests no work on a runnable CPU. |
| `.halted` | After `HLT` | Clear `state.halted` to resume. A CPU already halted returns zero steps, even for a zero budget. |
| `.supervisorCall(imm16)` | At `SVC` | Implement the service, write its result and advance PC by four once handled. |
| `.breakpoint(imm16)` | At `BRK` | Inspect state, replace the breakpoint or skip the instruction. |
| `.waitForEvent`, `.waitForInterrupt` | At `WFE` or `WFI` | Let the host decide when to wake the guest and advance PC if the wait is complete. |
| `.instructionFetchFault(address:)` | At the invalid PC | Check alignment, address range and branch targets. |
| `.dataFault(address:)` | At the faulting operation | Correct the address or register and retry the same PC. |
| `.unsupportedInstruction(word)` | At the original word | Inspect the encoding, emulate the operation in the host or stop. Repeating unchanged makes no progress. |

Here the host implements a single service. It adds one to X0, then explicitly
resumes at the instruction after `SVC`.

```swift
import ARM64Interpreter

let cpu = try Interpreter(memorySize: 8192, baseAddress: 0x4000_0000)
cpu.state.sp = cpu.baseAddress + UInt64(cpu.memorySize)
try cpu.load([0xd280_0520, 0xd400_00e1, 0xd440_0000]) // mov, svc #7, hlt

let first = try cpu.run(maxInstructions: 32)
guard case .supervisorCall(7) = first.reason else {
    fatalError("Unexpected stop: \(first.reason)")
}
precondition(first.steps == 1 && cpu.state.pc == cpu.baseAddress + 4)
cpu.state[register: 0] &+= 1
cpu.state.pc &+= 4
let last = try cpu.run(maxInstructions: 32)
precondition(last.steps == 1 && last.reason == .halted)
print(cpu.state[register: 0]) // 42
```

### Host errors

Invalid host requests throw `InterpreterError`. Guest execution stops are
returned in `ExecutionResult` so the host can inspect the CPU and resume.

| Error | Check |
| --- | --- |
| `invalidMemoryLayout` | Positive page-multiple size, aligned base and representable last byte |
| `invalidMemoryRange(address:count:)` | Nonnegative byte count and the entire request inside RAM |
| `misalignedCode(address:)` | `load` destination divisible by four |
| `invalidInstructionLimit` | Nonnegative instruction budget |
| `invalidState` | 31 X registers, 32 V registers and either no reservation or a complete, naturally aligned one of size 1, 2, 4, 8 or 16 bytes |
| `allocationFailed` | Memory or execution resources could not be allocated |

The `CPUState` initializer checks register-array lengths with preconditions.
The register subscript also checks its index with a precondition. These are
programmer errors. Invalid arrays introduced by editing an existing state
are checked by `run` before loading registers into the engine.

## Instruction coverage

Pinecone64 executes a subset of A64. The native decoder groups related
encodings into **111 operation kinds**. That number counts internal dispatch
categories. It does not measure architectural coverage. A single category
can represent many encodings, and a supported family can still reject a
particular width, addressing mode or combination of operands.

| Family | Examples of implemented operations |
| --- | --- |
| Integer and flags | ADD/SUB, carry and borrow, logical operations, shifts, bitfields, conditional compare and select, multiply-add, wide moves |
| Control flow | ADR/ADRP, immediate and register branches, conditional branches, compare-and-branch, test-bit branches, calls and returns |
| Data movement | Literal, immediate, register-offset and paired loads/stores, sign and zero extension, selected pre/post-index forms |
| Synchronization | Acquire/release operations, exclusive loads and stores including pairs, clear-exclusive, selected LSE atomics and barriers |
| Floating point | Scalar arithmetic, fused multiply-add, compare, conditional select, rounding, conversions and FPCR/FPSR transfers |
| Advanced SIMD | Vector moves, broadcasts, permutations, arithmetic, narrowing, widening, saturating operations, vector and structure transfers |
| Host interaction | HLT, SVC, BRK, WFE and WFI produce explicit stops in the standalone API |

The [operation identifiers](Sources/ARM64VizNative/include/ARM64VizNative.h)
and [decoder and handlers](Sources/ARM64VizNative/ARM64VizNative.c) are
the implementation reference. There is no AArch32, ARM-state or Thumb
decoder. The flat host supplies no privileged system callbacks. An instruction
recognized by the decoder can still return `.unsupportedInstruction` if it
requires a service the host does not provide. There is no second Swift
instruction interpreter to handle an unsupported word.

## Execution pipeline

Consider an infinite two-word loop, `ADD X0, X0, #1` followed by `B -4`.
After 64 retired instructions, X0 has increased by 32 and PC is back at the
first word. After 65, X0 has increased by 33 and PC points at the branch.
The engine must produce both answers, even after caching or fusing the loop.

The flow below follows a standalone run. A cache hit avoids decoding. A
successful link avoids repeating the full lookup at the next block.

```mermaid
flowchart TD
    A["Swift run or step"] --> B["Load edited state or reuse native registers"]
    B --> C{"Current decoded block?"}
    C -->|Miss| D["Fetch and decode a valid prefix"]
    D -->|No executable word| Z["Return steps and stop reason"]
    D -->|Ready| E["Select a block or validated trace"]
    C -->|Hit| E
    E --> F{"Eligible shortcut fits the budget?"}
    F -->|Yes| G["Execute a precompiled sequence handler"]
    F -->|No| H["Dispatch one decoded instruction"]
    G --> I["Account for retired instructions and check PC"]
    H --> I
    I -->|Stop or budget exhausted| Z
    I -->|More work in this path| F
    I -->|Valid linked successor| E
    I -->|New target or stale code| C
```

### 1. Keep registers in the engine

[Interpreter.swift](Sources/ARM64Interpreter/Interpreter.swift) tracks
which copy of the register file is current.

| State | What happens next |
| --- | --- |
| `host` | The next run validates the Swift state. A nonempty run on a runnable CPU loads it into C. |
| `native` | The C context owns the latest values. Another slice can start without copying them out and back. |
| `synchronized` | A host read has refreshed the Swift copy. Further reads reuse it. An edit makes the host copy authoritative again. |

Moving a full register file means handling 31 general registers, 64 vector
halves, flags, control registers and the exclusive monitor. An instruction
slice that ends at its budget can avoid that transfer entirely. Reading a
register after every step deliberately gives up this benefit.

[NativeEngine.swift](Sources/ARM64Interpreter/NativeEngine.swift) passes
the remaining budget and a persistent memory handle to a C execution chain.
The flat API uses a checkpoint interval of 1,024 blocks and a callback that
returns the remaining allowance. The instruction budget still applies inside
a block. A barrier or code revalidation can end an internal chain early, so
one Swift call may enter the engine more than once.

When a caller starts a new slice, a previous budget stop may have split a
basic block. The engine clears the previous-block link used for training.
It keeps the decoded cache, avoiding a false control-flow edge across calls.

### 2. Fetch and decode a basic block

On a miss, [ARM64VizBlockCache.c](Sources/ARM64VizNative/ARM64VizBlockCache.c)
fetches aligned instruction words and decodes a valid prefix into scratch
storage. A block holds up to **16 instructions** and tracks up to **two code
pages**. Control transfers and other terminating operations can end it sooner.
A fetch window can reuse a page mapping for nearby instructions.

The cached form stores the operation kind, operand registers, widths, flags,
immediates and original word. The decoder also records chain barriers,
checkpoint requirements, code-page dependencies and candidate instruction
sequences. A later visit can use that information without repeating the
bit-field decoding. The general execution loop dispatches on the decoded
kind with a C `switch`.

### 3. Reuse the next block

The cache key includes the PC and the relevant translation context. The flat
interpreter uses a zero-initialized system context. A VM can distinguish
identical virtual PCs mapped to different code. A front table accelerates
common hits, and the main cache checks the key and validity of the entry.

Each decoded block can retain two successors, useful for the taken and
fall-through paths of a conditional branch. A link records which version of
the target it selected. Replacing the block in the same slot changes its
serial number, so an old link cannot silently execute the replacement.

### 4. Follow a recurring path

A **superblock** is a sequence of decoded blocks connected by observed
successors. The engine can compose up to 32 blocks, with a maximum of 512
instruction positions. It stores original guest PCs, constituent block
boundaries and validation metadata alongside the sequence. This lets the
dispatcher continue across predicted edges without returning to the outer
block lookup on each branch.

The actual guest PC controls execution. When a branch leaves the expected
path, the source trace can remember up to four alternate traces, indexed
by exit position and destination PC. A later visit checks the selected
trace's full key, cache ownership and code epochs before reuse. A failed
check returns to ordinary lookup. Changed code, a stale serial, a checkpoint
or a limited budget can shorten the run.

An indirect branch can reach many small blocks that all jump back to the
same dispatcher. The engine learns each return edge even when the dispatcher
already has a trace. This lets a target execute together with the dispatcher
on its next visit. The C accessor
`avz_native_execution_context_alternate_trace_hits` counts successful
alternate lookups over the lifetime of the execution context. Each is also
included in `superblock_hits` and excluded from `superblock_front_hits`.

### 5. Recognize common operations

Some sequences have specialized C handlers. Examples include byte scans,
comparisons, copies, paired stores, solid fills and selected pixel blends.
The block records likely candidates so the engine can avoid scanning every
instruction for every pattern on every visit. A handler checks the required
instruction shape, operand relationships, memory conditions and remaining
budget before taking over. When a condition fails, ordinary execution remains
available. The recognizers inspect instruction patterns, so the guest does
not need to provide host symbols or use a particular loader.

### Linux zero fills

The cached native interpreter recognizes the Linux `DC ZVA`, `ADD`, `SUBS`,
`B.GE` loop across the system-instruction boundary. A host that implements
`DC ZVA` as a plain RAM zero fill can opt in by calling
`avz_native_memory_fast_path_set_dc_zva(path, dczid_el0)` when it installs
the guest's architectural state. Refresh this setting if permissions or
`DCZID_EL0` change. Pass `0x10` to disable it. The default is off.

Batching requires the exact instruction sequence on one code page, a stride
matching the configured line size and a warm write translation to unobserved
RAM without code. A batch stays within one data page and respects instruction,
block, checkpoint, sampling and interrupt limits. Each iteration still counts
as four instructions and two blocks. Mapped hosts handle the last line through
the original callback so the next slice starts at the same PC. The direct
decoded-block API keeps its existing four-instruction fill callback.

## Adaptive compressed execution

Adaptive compressed execution (ACE) reduces **dispatches**. Several guest
instructions can share one handler while retaining their original instruction
count. Compression applies to the execution plan. The bytes in guest RAM
remain available for inspection, patching and single-stepping.

The [generated dictionary](Sources/ARM64VizNative/ace/ace_dictionary_generated.inc)
contains **93 tokens** for patterns of two to four operations. Each token
selects precompiled code. The [normalizer](Sources/ARM64VizNative/ace/ace_dictionary.h)
extracts widths, register indices, shifts and immediates from eligible words.
Memory operations and other unsupported matches can remain individual steps
in a mixed plan. IDs 65–84 extend the original 64 entries with patterns
sampled during Raspberry Pi OS boot, Python, desktop startup and Chromium.
IDs 85–93 cover additional integer sequences sampled during DietPi package
processing, including a multiply followed by a register comparison and branch.
The planner indexes the first two operations and visits matching candidates
in token ID order before checking operands and costs.

### How a plan earns its place

1. **Filter cold blocks.** A small probation table counts repeated hashes.
   The fourth matching observation can admit a candidate. The plan cache
   compares the instruction count and words before reusing an entry.
2. **Wait for reuse.** An admitted entry starts with an eight-visit warmup.
   The [planner](Sources/ARM64VizNative/ace/ace_plan.h) defers matching until
   the entry reaches that threshold.
3. **Choose the lowest estimated cost.** Working backward from the end of the
   block, the planner compares a scalar step with each legal token plus the
   cost of the suffix left over. Overlapping patterns compete. The longest
   first match does not always give the cheapest complete plan.
4. **Recover the cost of planning.** The engine estimates the work saved per
   visit. A small saving requires more visits before promotion. A plan with
   no saving stays scalar until eviction.
5. **Check the result at runtime.** Sampling compares scalar and fused runs
   with compatible exit PCs and paths. An unproductive plan can be demoted
   and must wait longer before it is tried again.

For example, token 1 represents two immediate additions. With the initial
cost estimates, two scalar steps cost 16 units and the token costs 9. For
a two-instruction block with that one token, the estimated construction cost
is `32 + 4 × 2 + 2 × 1 = 42` units. Saving 7 units per visit raises the
activation threshold to `8 + ceil(42 / 7) = 14` admitted visits. These
abstract costs can change as the planner collects timing samples.
With only one instruction left in the budget, the two-instruction token cannot
run. The dispatcher executes just the next scalar instruction.

Selected `MOVZ`/`MOVK` chains let the planner compute a constant once and
store the value with the plan. A compare followed by a conditional branch
must still compute NZCV and the actual destination. Inside a validated trace,
a hint can remember an active plan or a known scalar-only result. Slot
generations protect hints when entries are reused.

### Measuring whether fusion pays

The planner samples lookup cost on roughly 1 in 256 eligible lookups and
whole-block cost on a separate 1 in 128. A timed visit executes the guest
once. The fused timing includes plan selection. After at least eight matching
samples per path, a fused mean more than 5% slower than the scalar mean
triggers demotion. A separate check evaluates dispatch reduction over
32 observations, which helps when small budgets repeatedly split tokens.

The fast-memory interpreter also compares the [two trace executors](ACE.md#selecting-the-trace-executor).
Traces without token candidates take the scalar loop. Other traces periodically
run each executor on separate guest visits, comparing only matching work and
exit PCs. Each trace retains its own preference until reassessment or eviction.

The native API also supports [plan persistence](Sources/ARM64VizNative/ace/ace_plan_store.h).
Records contain a dictionary fingerprint, instruction words and token IDs.
Loading reconstructs operands instead of restoring host pointers. The Swift
`Interpreter` keeps its plans in memory and does not automatically read or
write a plan file.

### A bounded loop shortcut

The engine also recognizes this exact three-instruction loop shape, subject
to width, register and branch checks.

```asm
loop:
    add  x0, x0, #1
    subs x1, x1, #1
    b.ne loop
```

For independent accumulator and counter registers, the engine can batch up
to 64 complete iterations at a time. It limits the batch by the remaining
instruction budget and a nonzero counter, computes the flags from the final
subtraction and charges three guest instructions per iteration. A host that
requires a checkpoint on every backward branch restricts this shortcut to
one iteration. A budget that ends partway through the loop still has to stop
at the correct guest instruction.

## Memory and invalidation

[FlatMemory.swift](Sources/ARM64Interpreter/FlatMemory.swift) owns an
[anonymous private mapping](Sources/ARM64VizNative/ARM64VizGuestMemory.c).
The standalone guest sees a contiguous range beginning at `baseAddress`.
The host locates a byte at `address - baseAddress` after checking the range.
Guest page size is 4 KiB even when the host uses a different page size.

### Fast loads and stores

Instruction fetch, reads and writes have separate translation caches.
A translation lookaside buffer (TLB) entry remembers the guest page, the
corresponding host bytes and how much of the mapping is valid. Small front
tables serve repeated accesses before a set lookup. For a hit wholly inside
a validated mapping, the engine can work directly with RAM. In flat mode
translation is an identity mapping. A host using the C system interfaces can
supply more complex translation and device behavior.

Ordinary scalar loads and stores can span internal page boundaries. A flat
transfer crossing the end of RAM must fail. The engine checks the complete
range before splitting transfers that could otherwise publish partial writes.
A faulting vector transfer must preserve its destination and base writeback
state. Exclusive and atomic read-modify-write operations require natural
alignment.

Aligned stores and store pairs can reuse a hot write translation on an
observed RAM page. Host observers and bulk readers still require the page
lock. If only exclusive reservations are present, the store checks all
overlapping 16-byte granules before deciding whether to lock. Dirty tracking,
reservation invalidation and code invalidation still run after the write.

### Why writing code is safe to retry

A cached block knows the physical pages from which it was decoded. The
block cache indexes those dependencies by page. A host `load` or
`writeMemory` operation performs the copy, records the write and invalidates
the affected physical range. Guest stores also participate in code tracking.
Before reusing decoded code or a composed path, the engine checks the
relevant mutation epochs, page generations and block serials. A stale path
must return to lookup or decoding.

This example changes one instruction in a warmed loop. The branch stays
in place and the next run starts at the same PC.

```swift
import ARM64Interpreter

let cpu = try Interpreter(memorySize: 4096)
try cpu.load([0x9100_0400, 0x17ff_ffff]) // add x0, x0, #1 followed by b -4
let warm = try cpu.run(maxInstructions: 10_000)
precondition(warm.reason == .instructionLimit && cpu.state.pc == 0)
precondition(cpu.state.x[0] == 5_000)

try cpu.load([0x9100_0800])             // replace the add with add x0, x0, #2
let next = try cpu.run(maxInstructions: 4)
precondition(next.steps == 4 && cpu.state.pc == 0)
print(cpu.state.x[0])                    // 5004
```

The exclusive monitor uses a separate write generation with **16-byte
granules**. An exclusive load records a reservation. A conflicting host write
between the load and store can cause the exclusive store to fail even if
execution was paused in Swift. The [test suite](Tests/ARM64InterpreterTests/InterpreterTests.swift)
covers both an uninterrupted reservation and a reservation invalidated by a
host write.

### Capacity and memory costs

These implementation limits can change between releases. A four-way table
gives each indexed set four candidate slots.

| Structure | Capacity | Purpose |
| --- | --- | --- |
| Decoded block cache | 8,192 sets × 4 ways = 32,768 slots | Reuse decoded words and block metadata |
| Block front table | 8,192 entries | Shortcut to a candidate block slot |
| Physical page index | 16,384 buckets | Find cached blocks affected by a write |
| Direct and recent links | 8,192 entries each, 4 ways | Find observed targets and build longer paths |
| Superblocks | 1,024 entries, 4 ways, 256 front entries and 4 alternate pointers per trace | Reuse multi-block paths and frequent branch exits |
| Fetch, read and write TLBs | 4,096 sets × 4 ways **per table** | Cache translations independently by access type |
| Translation front tables | 16 fetch entries, 1,024 read entries and 1,024 write entries | Serve frequently reused pages |
| ACE plan cache | 512 entries, 4 ways | Retain selected execution plans |
| ACE probation and trace hints | 1,024 probation slots and 2,048 hints | Filter cold code and reuse trace decisions |

`memorySize` covers guest RAM only. A small guest can still have substantial
host-side bookkeeping. The following sizes come from Apple Clang's record
layouts for an arm64 macOS build of revision `4a7d498`.

| Selected allocation | Size or calculation |
| --- | ---: |
| Execution context | 4,979,072 bytes |
| Memory fast path including translation tables | 4,011,712 bytes |
| Block cache entry array | 32,768 × 328 bytes = 10.25 MiB |
| Default decoded payload array, allocated on first use | 32,768 × 672 bytes = 21 MiB |
| ACE plan cache including hints | 213,256 bytes |

These figures describe data structures and allocation sizes. Resident memory
depends on touched pages, decoded paths, additional metadata and the host
allocator. The table excludes guest RAM and some smaller allocations.
Reuse an instance when the guest state permits it. Budget for independent
caches when running many CPUs.

### Native system paths

Some files in this repository support the native Linux host in Pinecone.
The public Swift `Interpreter` uses flat RAM and the general decoded execution
path. It does not attach the sparse RAM adapter or enter the fixed-register
assembly loop.

| Mechanism | How the system host uses it |
| --- | --- |
| [Sparse RAM](Sources/ARM64VizNative/ARM64VizSparseRAM.h) | The embedding supplies mappings and access callbacks. Direct access requires a valid mapping for the operation. |
| [Compact operations](Sources/ARM64VizNative/ARM64VizCompactInternal.h) | The adapter can prepare register offsets, widths and addressing fields ahead of dispatch. Eligible compact operations use a separate dispatch loop. |
| [Prepared streams](Sources/ARM64VizNative/ARM64VizHotStream.inc) | Repeated paths can reuse handler and operand records with guarded successor links. The stream tracks direct branches, indirect targets and return predictions. |
| [Apple arm64 loop](Sources/ARM64VizNative/ARM64VizFixedLoop.inc) | The [admission code](Sources/ARM64VizNative/ARM64VizFixedBridge.inc) checks whether a bounded sequence can run without callbacks. Precompiled assembly keeps selected values in host registers and exits on failed guards. |

These paths depend on the host's mapping, cache lifetime and checkpoint
contracts. The standalone benchmarks below do not measure the native Linux
adapter, virtual devices, a compositor or a guest desktop.

## Benchmarks

Run the [benchmark client](examples/InterpreterBenchmark/Sources/InterpreterBenchmark/main.swift)
as a separate Release executable from the repository root.

```sh
swift run --package-path examples/InterpreterBenchmark -c release InterpreterBenchmark
```

One measured run of revision `4a7d498` on an arm64 Mac running macOS 26.7.3,
Apple Swift 6.4.2 and Xcode 27.2 produced the following medians. Lower is
better. The final column is calculated as `1,000 / ns per instruction` and
rounded to the nearest million guest instructions per second.

| Workload | Calls × budget per sample | ns per guest instruction | Million guest instructions/s |
| --- | ---: | ---: | ---: |
| Single step | 180,000 × 1 | 119.99 | 8 |
| 64-instruction slices | 60,000 × 64 | 5.64 | 177 |
| Integer add, compare and branch | 1 × 9,000,000 | 4.04 | 248 |
| SIMD broadcast, increment and branch | 1 × 9,000,000 | 4.62 | 216 |
| RAM load, increment, store and branch | 1 × 8,000,000 | 6.70 | 149 |

**The first two rows run the same two-word loop.** With 64 instructions
per call, the measured time per instruction fell by a factor of about 21.3.
A longer slice spreads Swift entry, budget handling and return costs across
more work. It also lets the engine follow more edges without breaking the
chain. This comparison measures those effects together. It cannot isolate
the contribution of ACE, the block cache or any individual optimization.

Each of these five workloads uses 8 KiB of guest RAM and warms up for 8,192 loop iterations.
The client times seven samples with a monotonic clock and reports the median.
It checks the retirement count and stop reason on every call, then checks PC
and X0 after each sample. The RAM loop repeatedly accesses one address.
These small, warm loops favor cache reuse. Cold startup, large working sets,
frequent traps and self-modifying code can behave quite differently.

The [nine native workloads](examples/InterpreterBenchmark/Sources/InterpreterBenchmark/TraceBenchmarks.swift)
use 16 KiB of flat RAM, warm up for 2,048 iterations and run seven samples
of about two million guest instructions. They cover a 64-block ring, a mixed
ACE trace, alternating exits, 64 indirect targets, stores on and near a
reserved granule, observed and ordinary store pairs, and a page-sized
`DC ZVA` loop. The client checks guest
state and path usage. It reports counters summed across the timed samples,
including scalar and ACE trace dispatches, alternate hits and fast-path steps.
The zero-fill case reports fill calls because one batch can span many blocks.

To check for regressions, record a baseline on the same machine and compare
it with a later build using a percentage tolerance. For example, this allows
10% more time per instruction on each workload.

```sh
swift run --package-path examples/InterpreterBenchmark -c release InterpreterBenchmark --json > /tmp/pinecone-baseline.json
swift run --package-path examples/InterpreterBenchmark -c release InterpreterBenchmark --compare /tmp/pinecone-baseline.json 10
```

Comparison exits with status 1 if any workload exceeds the tolerance.
Repeat noisy measurements on an idle machine before drawing conclusions.

### Tuning an embedding

- **Throughput.** Prefer `run(maxInstructions:)` with a useful slice of work.
  Read state only when the host needs it. Use `step()` for debugging and
  precise external inspection.
- **Responsiveness.** Measure the distribution of wall time per slice with
  your guest. Shorten the budget if the host waits too long for control.
- **Memory traffic.** Batch host writes where possible. Rewriting executable
  pages makes the engine revalidate or rebuild cached paths.
- **Comparisons.** Keep the guest bytes, initial state, budget, build mode and
  hardware fixed. Check the final state before comparing timings. Measure
  first-run latency separately from warmed throughput.

## Development

```sh
swift build -c release
swift test -c release
```

The [interpreter tests](Tests/ARM64InterpreterTests/InterpreterTests.swift)
cover exact budgets, register snapshots, nonzero bases, code modification,
unaligned and cross-page transfers, fault recovery, trap PCs, SIMD and FP
state, reservation conflicts and rejected inputs. When adding a faster
handler, compare single-step and batched execution, including a budget that
stops inside the candidate sequence. Check PC, flags, register values and
memory as well as retired instructions.

The Xcode project is checked in. After changing [project.yml](project.yml),
regenerate it with `xcodegen generate --spec project.yml`. Normal package
and framework builds do not require XcodeGen.

### Source map

| Start here | What to inspect |
| --- | --- |
| [Interpreter.swift](Sources/ARM64Interpreter/Interpreter.swift) | Public entry points, register synchronization, validation, stop reasons and trap decoding |
| [CPUState.swift](Sources/ARM64Interpreter/CPUState.swift) | Register layout, PSTATE helpers, vectors and stack pointer banks |
| [FlatMemory.swift](Sources/ARM64Interpreter/FlatMemory.swift) | Checked host transfers, RAM lifetime and code invalidation |
| [NativeEngine.swift](Sources/ARM64Interpreter/NativeEngine.swift) | Ownership of the C cache and context, execution-chain callbacks |
| [ARM64VizNative.c](Sources/ARM64VizNative/ARM64VizNative.c) | A64 decoding, dispatch, semantic handlers, block linking and superblocks |
| [ARM64VizBlockCache.c](Sources/ARM64VizNative/ARM64VizBlockCache.c) | Cache keys, block storage, successor tracking and page invalidation |
| [ARM64VizGuestMemory.c](Sources/ARM64VizNative/ARM64VizGuestMemory.c) | Guest memory, address translation, access checks and exclusive generations |
| [ace](Sources/ARM64VizNative/ace) | Normalization, generated tokens, adaptive plan selection and persistence |
| [Framework scripts](scripts) | Release archive packaging and standalone client verification |

Pinecone64 was extracted from [Pinecone at b62c41f](https://github.com/guillermo-moran/Pinecone/tree/b62c41fa8f8e805c8a6f7fbd60681d4cf7ee1049).
The generated ACE dictionary is included in this repository. Its generator,
pattern definitions and differential harnesses live in
[Pinecone's ACE tools](https://github.com/guillermo-moran/Pinecone/tree/main/scripts/ace).
They are not needed to build the library.

## License

Pinecone64 is licensed under **GPL-2.0-or-later**.

You can redistribute it and modify it under
the terms of the GNU General Public License as published by the Free Software
Foundation, either version 2 of the License, or (at your option) any later
version.

This license covers the entire repository, including the Swift API, C engine,
assembly, generated dictionary, examples, tests, build scripts and documentation.
Existing copyright and license notices are preserved.

Pinecone64 is distributed in the hope that it will be useful, but **without
any warranty**, including the implied warranties of merchantability or fitness
for a particular purpose. See the [GNU General Public License](LICENSE) for
the full terms.

`SPDX-License-Identifier: GPL-2.0-or-later`
