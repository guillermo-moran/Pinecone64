# Adaptive Compressed Execution (ACE)

ACE reduces the number of times Pinecone64's AArch64 interpreter must
select and enter an instruction handler. It recognizes recurring sequences
and runs several guest instructions through one precompiled C handler.
The guest code stays intact. No runtime code generation or executable
memory allocation is required.

**What learns?** Each execution context learns which combinations of existing
handlers pay off, adjusts estimated costs and temporarily retires poor plans.
The dictionary itself is fixed when the library is built.

**What survives a restart?** A host can save active plans and restore them
on the first matching visit. Learned costs, rejected plans and measurement
history live only in memory. The standalone Swift `Interpreter` starts fresh.
Pinecone's Alpine host uses the native snapshot API.

[Execution](#from-four-instructions-to-one-dispatch) ·
[Planner](#how-the-planner-chooses-a-plan) ·
[Feedback](#how-ace-learns) ·
[Persistence](#what-survives-a-restart) ·
[Measurement](#how-to-evaluate-ace) ·
[Proposals](#proposed-cross-run-learning)

## From four instructions to one dispatch

A dispatch is the interpreter's choice of the next handler. A token is
the dictionary ID of a handler for a particular sequence. A plan describes
how to cover one basic block with tokens and ordinary single instructions
(scalar steps).

Consider this block starting at guest address `0x1000`.

```asm
movz x0, #0x7788
movk x0, #0x5566, lsl #16
movk x0, #0x3344, lsl #32
movk x0, #0x1122, lsl #48
```

The instructions construct a constant in four 16-bit pieces. Token 41
matches this chain. During planning, ACE calculates the final value and
stores it in the plan. On a fused visit, the handler writes
`0x1122334455667788` to `X0` and advances the program counter (PC) to
`0x1010`. The dispatcher charges the guest for all four instructions.

| Work on a complete visit | Scalar steps | Token 41 |
| --- | ---: | ---: |
| Guest instructions retired | 4 | 4 |
| Handler dispatches | 4 | 1 |
| Initial estimated cost in planner units | 32 | 9 |
| Bytes of guest code modified | 0 | 0 |

The 75% reduction applies to dispatches in this example. Wall time also
includes lookup, execution, memory and other interpreter work. The cost
units are estimates, independent of CPU cycles or nanoseconds.

## When a block earns a plan

```mermaid
flowchart TD
    A[Validated guest block] --> B{Active plan?}
    B -->|Yes| C[Select execution mode]
    B -->|No| D{Ready to plan?}
    D -->|No| E[Run scalar steps]
    D -->|Yes| F[Score overlapping patterns]
    F --> G{Savings justify activation?}
    G -->|No| E
    G -->|Yes| C
    C --> H[Run one guest visit]
    H --> I[Check timing and dispatch savings]
    I --> J{Still worthwhile?}
    J -->|Yes| K[Keep plan active]
    J -->|No| L[Delay the next attempt]
```

The dispatcher validates the current decoded code before using a plan.
Each eligible block contains 2–16 AArch64 instructions. A trace can include
many blocks, but ACE plans each block separately.

1. **Filter cold code.** The first three observations of a matching hash
   normally bypass the plan cache. The fourth can admit the block and
   counts as admitted visit one. Collisions can change probation timing.
2. **Wait for reuse.** At eight admitted visits ACE normalizes the words
   and builds the plan. A restored active entry skips both waits.
3. **Recover planning cost.** A small predicted saving raises the visit
   threshold. Until the threshold is met, the block runs as usual. If no
   combination saves work, the entry stays scalar until eviction.
4. **Run and reassess.** Most visits use the active plan. Some supply
   scalar reference timings. A demoted plan waits for more visits before
   reactivation. Reactivation reuses its existing steps.

### Cache identity and limits

When decoding a block within the plan limit, Pinecone64 checks candidate
pairs against the full token length, instruction kinds and operand guards.
Blocks without a match skip the plan hash and cache probes. A composed
trace can also skip planning if the only match is a final compare and
conditional branch already covered by its compare-branch handler. An
earlier match keeps the block eligible. These decisions expire with the
decoded code. Skips count as negative hints. In the scalar trace executor
the engine counts these in a batch for the blocks actually entered, so
they advance lookup counters without producing individual miss timings.
The separate counted-loop handler remains eligible.

| Structure per ACE-enabled execution context | Capacity | Purpose |
| --- | ---: | --- |
| Plan cache | 512 slots in 128 four-way sets | Holds warming, active, scalar-only and demoted entries |
| Probation table | 1,024 slots | Keeps one-off code out of the plan cache |
| Trace hints | 2,048 slots | Avoids rebuilding the raw-word key at a known trace position |
| Learned costs | One byte per token plus slot zero | Supplies estimates for future plan construction |
| Complete plan cache including hints | 213,256 bytes on the measured arm64 build | Bounded by a 256 KiB compile-time assertion |

A hash selects a set. A regular hit requires the same instruction count
and exact 32-bit words. Identical code at different PCs can share a plan.
PC-relative operations use the current guest PC. If all four ways are
occupied, the least recently used entry in that set is replaced.

Inside a validated trace, only blocks with a possible token receive a
hint position. When the trace repeats a loop, each copy of a block
shares its original position. Each lookup still advances the sampling
schedule. A hint identifies a cache entry if the trace position, slot
generation and instruction count all match.
Reusing a slot changes its generation. A generation wrap clears the hint
table. Warming and demoted entries use the same visit counters and
promotion rules as a regular lookup without rebuilding the raw-word key.

## How the planner chooses a plan

The [normalizer](Sources/ARM64VizNative/ace/ace_dictionary.h) extracts the
operation kind, width, registers, shifts and immediate fields. The
[generated dictionary](Sources/ARM64VizNative/ace/ace_dictionary_generated.inc)
defines 93 tokens, each covering two to four instructions. Token zero
represents a scalar step. A pattern must also pass operand and architectural
checks. A sequence of matching mnemonics alone is insufficient.

| Token | Example operation sequence | Initial cost |
| ---: | --- | ---: |
| 1 | ADD immediate → ADD immediate | 9 |
| 4 | MOV → MOV | 9 |
| 8 | MOV → ADD → ADD → SUB | 13 |
| 13 | ADD → ADD | 9 |
| 39 | MOVZ → MOVK | 7 |
| 40 | MOVZ → MOVK → MOVK | 8 |
| 41 | MOVZ → MOVK → MOVK → MOVK | 9 |
| 62 | CMP immediate → conditional branch | 9 |
| 64 | CMP register → conditional branch | 9 |
| 68 | LSR immediate → ADD immediate → ADD immediate | 11 |
| 69 | MOVZ → SUB → MUL → ADD immediate | 13 |
| 93 | MUL → CMP register → conditional branch | 11 |

IDs 65–84 come from Pastel's four-core Raspberry Pi OS profiles. IDs 85–93
come from DietPi package index processing and X11 dependency resolution.
Token 93 writes the product before reading the two comparison operands,
preserves the independent W/X widths and branches relative to the third
instruction. All three instructions must fit the remaining step budget.

The planner indexes candidates by their first two operations in ascending
token order.
Operand guards and suffix costs still determine which candidate wins.

### Overlapping matches

The [planner](Sources/ARM64VizNative/ace/ace_plan.h) works backward
through the block using dynamic programming. At each position it compares
the cost of a single instruction with the cost of every legal token,
including the cheapest way to finish the remaining instructions.

```text
best[N] = 0
for i from N - 1 down to 0
    best[i] = 8 + best[i + 1]
    for each token t matching at i
        candidate = cost(t) + best[i + length(t)]
        if candidate < best[i]
            best[i] = candidate
            remember t at i
```

The planner walks forward through the chosen steps to reconstruct the plan.
A scalar step can sit between two tokens, so a load or store need not
disqualify the surrounding arithmetic. The strict comparison keeps the
existing choice on a tie. Precomputing selected constant chains happens
during this reconstruction.

### Worked activation threshold

For a block of `N` instructions covered by `S` steps, the implementation uses

```text
saving     = 8 × N − best[0]
investment = 32 + 4 × N + 2 × S
threshold  = 8 + ceil(investment / saving)    when saving > 0
```

For `add x0, x0, #1` followed by `add x1, x1, #2`, token 1 initially
costs 9 units. Two scalar steps cost 16. The plan saves 7 units per visit
against an estimated investment of 42. ACE builds it on admitted visit 8
and activates it on admitted visit 14. Starting cold with no collisions,
that is lookup 17, including the three probation misses.

## Execution boundaries and correctness

The [native dispatcher](Sources/ARM64VizNative/ARM64VizNative.c) looks up
the step at the current instruction offset. A token can run only at its
start and only if its full length fits the remaining instruction budget.

- With one instruction left in the budget, the two-add example executes
  only the first addition. The PC advances by four bytes. This also lets
  a debugger single-step through the original instructions.
- If the next visit resumes inside a token, there is no token start at
  that offset. The dispatcher can continue with individual instructions.
- Memory operations retain their ordinary translation, fault and callback
  handling. A compare-and-branch token updates the negative, zero, carry
  and overflow flags (NZCV) and computes the actual destination.
- The surrounding interpreter owns checkpoints, exception delivery and
  code invalidation. ACE respects the budget provided by that interpreter.
  It does not schedule vCPUs or decide when an interrupt becomes pending.

### Separate counted-loop optimization

The engine also recognizes a restricted loop of this form.

```asm
loop:
    add  x0, x0, #1
    subs x1, x1, #1
    b.ne loop
```

The accumulator and counter must be independent 64-bit registers. The
handler batches at most 64 iterations, bounded by the remaining budget
divided by three and by a nonzero initial counter. When the interpreter
requires a checkpoint at each backedge it executes one iteration at a time.
It preserves the flags from the last subtraction and charges three guest
instructions per iteration. This shortcut has a separate counter and
does not teach the dictionary a new token.

## How ACE learns

ACE asks two different questions. Does fusion take less time for comparable
work? Does the vCPU get to execute enough complete tokens to save dispatches?
A plan can lose on either measure.

### Selecting the trace executor

The fast-memory interpreter has a specialized scalar loop for mapped
traces. It avoids the per-block cost of looking up and executing ACE plans.
Each composed trace gets its own choice of executor when ACE is enabled
and execution starts at the trace head. Checkpoints at every backedge,
compact execution and callback-only memory keep their existing dispatch
rules.

Traces with no token candidates always take the scalar loop. For other
traces the first four visits use ACE to warm the plan cache. After that,
the initial preference is scalar. The engine periodically measures the
two executors on separate visits, alternating which runs first. Each
visit executes the guest exactly once.

Only visits with enough budget for the entire trace enter a comparison.
Both must complete the same prefix of whole blocks and reach the same
exit PC. A matching early branch qualifies. Faults, invalidations and
timings outside the range of 1 ns to 1 ms discard a trial. After a pair
or a discarded trial the engine skips 15 eligible visits before trying
again. ACE must run at least 5% faster in four of five matched pairs to
win the next window. The engine waits 127 eligible visits after each
decision before reassessing. Replacing the trace resets this history.

Scalar visits count the blocks entered and any negative hints. They skip
plan lookups for candidate blocks, so only visits using the ACE executor
can warm those plans.

### Timing comparable visits

| Measurement | Current policy |
| --- | --- |
| Lookup alone | Approximately 1 in 256 eligible lookups, including misses |
| Whole block | A separate approximately 1 in 128 eligible lookups |
| Execution mode | Choose the less sampled arm of an active plan, scalar on ties |
| Timing window | At least eight accepted visits in each mode |
| Valid elapsed time | Greater than zero and at most 1 ms |
| Demotion | Mean fused time strictly greater than 1.05 × mean scalar time |

A timed visit executes the guest **once**. The reference and fused timings
come from different visits. Both paths perform the lookup, but the scalar
timer starts after selection. The fused timer includes selection. A miss
can contribute to separate overhead statistics.

Only complete block traversals contribute to the timing comparison.
The first accepted sample fixes the relative exit PC (exit PC minus entry PC)
and whether execution was inside a trace. A different outcome is excluded.
For example, a taken branch and a fall-through usually have different exits.
After 16 consecutive mismatches ACE drops the unmatched window so a change
in execution mode cannot leave it waiting indefinitely.

Matching exits reduces measurement bias. Different inputs, cache state or
host scheduling can still affect the result. The runtime samples guide local
choices. Measuring the overall cost of running ACE requires a separate
end-to-end comparison.

### Updating token costs

ACE updates a token's cost only when one token covers the whole block.
For a mixed plan the engine can evaluate the plan as a whole, but cannot
reliably assign the measured time to one step.

```text
measured = clamp(round((mean_fused / mean_scalar) × 8 × N), 1, 255)
previous = learned cost if available, otherwise the dictionary cost
new_cost = ceil((previous + measured) / 2)
```

For example, synthetic timings of 94 ns fused and 100 ns scalar for
token 1 yield a measured cost of 15. Averaging that with its initial cost
of 9 gives 12. Future plan builds in that context see the revised estimate.
Already built plans retain their selected steps.

### Dispatch savings and retry delays

Over 32 feedback observations, ACE compares retired guest instructions
with estimated dispatches. It demotes the plan if the total savings are
**16 dispatches or fewer**. Repeated short slices can trigger this check
even when the complete executions look fast. Partial traversals can
contribute here even though they are excluded from the timing comparison.

Either demotion path clears the measurement window and resets the visit
count. Each penalty level doubles the wait, capped at level eight.

| Penalty level | 1 | 2 | 3 | 4 | 5 | 6 | 7 | 8 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Visits before retry | 16 | 32 | 64 | 128 | 256 | 512 | 1,024 | 2,048 |

A successful dispatch window reduces a nonzero penalty by one. A retained
plan can therefore recover as the workload changes.

## What survives a restart

The [snapshot writer](Sources/ARM64VizNative/ace/ace_plan_store.h)
serializes **active decisions**. A separate profile records samples for
offline analysis. The following table assumes a fresh execution context and
a successful host-managed save and restore.

| State | Saved on disk | Used on the next launch |
| --- | --- | --- |
| Active plans, guest words and token IDs | Plan snapshot | Yes, after validation |
| Dictionary fingerprint | Snapshot header | Yes, to check compatibility |
| Folded constants and operand fields | No | Recomputed from the words |
| Sampled guest blocks | Separate profile if exported | No automatic import |
| Learned per-token costs | No | Dictionary defaults |
| Scalar and fused timings, sample counts | No | Fresh measurement windows |
| Rejected plans, penalties and retry delays | No | Previously poor plans can be tried again |
| Visit counts, probation and trace hints | No | Rebuilt while running |
| Trace executor preferences and trial pairs | No | Reassessed for each composed trace |
| Guest registers, RAM and execution position | Outside ACE | Managed separately by the host |

For example, suppose the cache holds an active token 41 plan and a
demoted token 1 plan whose cost changed from 9 to 12. After a save and
load into a fresh context, the token 41 plan can run immediately on a
matching block. The token 1 block must qualify again. If rebuilt before
any new cost observations, it starts with cost 9.

### Host integration

| Environment | ACE behavior |
| --- | --- |
| Pinecone64 Swift [Interpreter engine](Sources/ARM64Interpreter/NativeEngine.swift) | Creates a full-system context. Plans remain in memory for that context's lifetime. |
| Pinecone full-system Alpine host and CLI | Allocate an ACE cache per vCPU and manage plan files. |
| Pinecone's separate native-kernel C adapter | Uses the basic context constructor, which does not allocate ACE. |

The last two rows describe the consuming [Pinecone project](https://github.com/guillermo-moran/Pinecone).
They depend on the host's choice of constructor and storage policy.
For a host using the [native C API](Sources/ARM64VizNative/include/ARM64VizNative.h),
use the following sequence.

1. Create the context with `avz_native_execution_context_create_full_system()`.
   Check `avz_native_execution_context_ace_statistics(ctx).cache_bytes` for
   a nonzero allocation.
2. Before running, call `avz_native_execution_context_load_ace_cache(ctx, path)`
   if a snapshot exists. A fresh context can run cold if the load fails.
3. On the owning thread between execution slices or after stopping the
   worker, call `avz_native_execution_context_save_ace_cache(ctx, path)`.
   Export the optional profile separately with
   `avz_native_execution_context_save_ace_profile(ctx, profile_path)`.
   Check each return value. Zero indicates failure.
4. Release the context with `avz_native_execution_context_destroy(ctx)`.
   Destruction alone does not save anything.

Pinecone normally stores Alpine files under
`me.gmoran.pinecone/ACE/alpine/` in the host cache directory, with a
temporary directory fallback. Other workloads can use separate namespaces.
Each vCPU owns a file such as `vcpu0.plans` and a companion
`vcpu0.plans.profile`. Cache files can disappear, and changes since the
last successful save can be lost if the process exits abruptly.

The profile keeps the most recent 256 sampled blocks in chronological
order, sampled at a 4,096-visit interval in the hot-PC profiler. Each
line contains hexadecimal instruction words. A sampled block can exit
early, so its words do not prove that every instruction retired. Treat
the files as guest code when sharing diagnostics.

### Snapshot format and validation

The version 1 file is little-endian. It contains no host pointers, native
code, timing estimates or serialized C structures.

| Field | Size | Contents |
| --- | --- | --- |
| Format signature | 8 bytes | ASCII `PNACE` followed by bytes `01 00 00` |
| Dictionary fingerprint | 8 bytes | `ACE_DICTIONARY_VERSION` |
| Record count | 2 bytes | Number of active plans, at most 512 |
| Per-record lengths | 2 bytes | Instruction count N and step count S, one byte each |
| Guest words | 4 × N bytes | Exact AArch64 instructions in order |
| Step IDs | 2 × S bytes | Token IDs, including zero for scalar steps |

A snapshot with only the four-word token 41 example occupies 38 bytes
(18 + 2 + 16 + 2). The writer uses an exclusive temporary file, syncs
and closes it, then renames it over the destination. The plan and profile
are separate writes.

The loader builds a temporary cache. It checks the signature, dictionary,
lengths, slot availability, token matches, complete coverage and end of file.
It reconstructs operands and folded constants from the saved words.
Only a complete valid load replaces the entries and clears trace hints.
Normal code validation still applies when the guest runs. Loading entries
into a live context does not restore or overwrite its learned-cost table.

## How to evaluate ACE

Use `avz_native_execution_context_ace_statistics(ctx)` to take before
and after snapshots for each vCPU. Compare counter differences over the
same guest workload.

Use `avz_native_execution_context_ace_trace_statistics(ctx)` for the
trace selector. The `ace_dispatches` and `scalar_dispatches` counters
include warmup and timed visits. The `matched_pairs` counter counts
accepted comparisons. The `ace_selections` and `scalar_selections`
counters record the winner of each completed five-pair window.

| Question | Counters or calculation |
| --- | --- |
| Did visits find usable plans? | `cache_hits / cache_lookups` |
| How many dispatches did fusion and loop batching avoid? | `fused_steps - token_dispatches` |
| How often did the engine build and discard plans? | `constructions`, `promotions`, `demotions`, `evictions` |
| Which demotions came from timing? | `timing_demotions` |
| Did trace hints help? | `hint_hits`, `negative_hint_hits` |
| How much work went into planning? | `construction_ns`, `lookup_ns / lookup_samples` |
| How much work used the separate loop shortcut? | `loop_iterations` |

The counted-loop shortcut contributes to both `fused_steps` and
`token_dispatches`. Use `token_counts[id]` for the number of times a
specific dictionary token ran. To isolate dictionary savings, sum
`token_counts[id] × (pattern_length[id] − 1)` over IDs 1 through 93.

Skip ratios with a zero denominator. A plan hit can still produce a
scalar reference sample or a partial execution. Aggregate sample means
can mix different blocks and do not reproduce the per-plan decision.

For a controlled evaluation, compare identical guest inputs, build flags,
vCPU counts, slice budgets and checkpoint settings. Measure cold and
restored starts separately. A useful experiment compares a scalar baseline,
fixed-cost fusion and adaptive fusion in instrumented builds. These comparisons require
a test build. Verify matching
guest state before interpreting wall time, guest steps per second and
dispatch savings. Report lookup and planning overhead alongside wins.

The [Pinecone ACE tools](https://github.com/guillermo-moran/Pinecone/tree/main/scripts/ace)
include dictionary generation, planner and persistence checks, boundary
tests and differential comparisons. The [Pinecone64 README](README.md)
covers the library's build and test commands.

## Proposed cross-run learning

**Design proposal only.** The current snapshot format stores active
plans. The following extensions would preserve evidence about their
performance as well.

| Layer | Proposed contents | Purpose |
| --- | --- | --- |
| Execution cache | Existing validated active plans | Keep fast startup for known code |
| Performance model | Per-token estimates, sample weights, timing summaries and age | Start future planning with estimates from comparable runs |
| Optimization history | Bounded records of poor plans, reasons and retry penalties | Avoid repeating expensive failures on every launch |

A future implementation could keep a separately versioned model beside
the plan snapshot. Scope the model by hardware, workload, engine build
and dictionary version. Discard incompatible data and reduce the weight
of older measurements so new evidence can reverse previous decisions.
Limit the size and age of failure records. Checkpoint changed data at
safe vCPU boundaries and retain the last complete files if a write fails.

Validate the extension by comparing cold starts, plan-only restores and
plan-plus-model restores on held-out workloads. Include changes in slice
budget and workload phase to test how quickly stale decisions recover.
Require identical architectural results and measure the extra I/O and
memory cost.

Runtime discovery of new patterns, cross-block fusion, general loop
compression and ACE integration in the native-kernel adapter are separate
research directions. Saving a performance model alone would not implement
any of them.
