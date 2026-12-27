# Inside UnARM

[Getting started](../README.md) · [Compiler](#aarch64-optimizing-compiler) · [CPU integration](#cpu-integration-and-verification) · [Benchmarks](#regression-benchmarks)

The engine runs decoded ARM64 instructions while programs warm up. It compiles hot blocks and links compatible neighbors into regions. The SDK exposes three execution modes. The optional baseline compiler is a build choice inside JIT mode.

## Browser execution demo

Open [the demo](../README.md#run-the-browser-demo) and choose **Run comparison**. The browser executes the bundled `sum.elf` directly through the [SDK](sdk.md) in a dedicated worker. The decoded mode interprets the guest. The JIT mode can translate hot code to Wasm as the guest runs. Both use the same engine build.

Each click creates a new worker. It prepares the engine and program, runs each mode once to warm up, then measures six pairs, alternating which mode goes first. Each sample has a fresh guest and no explicit SDK code cache. The browser may still reuse compiled host code. You can inspect every measured duration in **Method and samples**.

The [worker](../examples/worker.mjs) measures elapsed time around `guest.step(4_000_000)` using `performance.now()`. This includes the call, guest execution, any JIT work and the returned state. It excludes worker creation, engine initialization, ELF loading, result checks and rendering. Values are rounded for display. Browser timer resolution, host compilation and other work on the machine affect short samples.

Every warmup and measured run must exit with status zero after 3,000,089 instructions and two system calls, produce the expected sum in X19 and stdout, leave X20 at zero and emit no stderr. The JIT must install at least one compiled module. The decoded mode must install none. A failed check rejects the comparison. The bars show the two medians relative to the longer time. There is no required winner.

This comparison isolates two modes within one build on one loop. Use the [stock CPU comparison](compare-stock.md) for a matched implementation comparison and the [Linux suite](linux-regression.md) for full applications. The [debugger](debugger.md) runs separately and yields between batches so you can pause. Its wall time is unsuitable for this measurement.

## Choosing an execution tier

| When | Action |
| --- | --- |
| A block is new or runs briefly | Interpret its decoded operations. |
| A short integer loop repeats and the baseline compiler is enabled | Lower it directly to Wasm, forwarding adjacent register results on the Wasm stack. |
| A complex loop or multi-block region gets hot | Use the optimizing compiler and its normal fallback handlers. |

The [baseline emitter](../src/a64/compiler/baseline.zig) accepts complete self-loops of 2–24 operations. It handles register moves, add, subtract, immediate logic and a final branch. An optional final flag producer uses the existing NZCV emitter. A memory operation, intermediate exit or unknown instruction routes the whole block through the ordinary compiler. Both paths use the same PC, poll, budget and invalidation machinery. A loop that fits the direct emitter can stay there. There is no forced recompilation of already installed loops.

Enable `-Dunarm-baseline=true` for direct emission at the normal threshold. Use `-Dunarm-adaptive=true` to enable it with [earlier admission](../src/a64/compiler/adaptive.zig). Both options default to off. With the standard 131,072 instruction threshold, an eligible loop of up to 6, 12 or 24 operations can enter after a budget of 8,192, 16,384 or 32,768 instructions respectively. The engine rechecks at a completed batch of back edges, so a call can cross the target before promotion. Short or single-step runs may never reach a check. Host cost increases these budgets. An eager host or a disabled JIT keeps its existing behavior.

The feedback is cumulative per CPU. After 32 installations, more than one eviction per four installations stops early admission. After 64 entries, more than half returning to the interpreter also stops early admission. The compiler counts entries into installed modules, including chained execution as one call. Feedback changes when to compile. It never authorizes reuse of code or bypasses a guest check.

Run `npm run test:tiers` to compare the SDK, baseline and adaptive modes. [The test](../test/tiers.mjs) checks the same guest state at three instruction budgets and exit. It also verifies that the sum loop enters compiled code earlier while the other two programs keep their normal schedule. Use [the stock comparison](compare-stock.md) to measure elapsed time and compiler memory separately.

## Decoded instruction groups

The [dispatch planner](../src/a64/plan.zig) specializes 36 frequent instruction pairs in the standalone engine. Shared-memory Wasm builds inline the dispatcher into the block loop and specialize 28 additional pairs, for 64 in total. These include loads followed by arithmetic and comparisons followed by a branch. All other combinations use the ordinary handlers. The decoder selects pairs by opcode, independent of the program being run. Use `-Dunarm-full-pairs=true` to cover all 142 pairs for comparison. That switch changes the set of pair tags. Use the `build-422` tag for the historical implementation.

The decoded interpreter recognizes common pairs of adjacent ARM64 operations when it first decodes a block. For example, two loads can share one dispatch. A flag-setting second instruction can also include a following conditional exit. No Wasm module is generated for a group. This works in decoded mode and while JIT mode waits for a block to get hot.

The [dispatch table](../src/a64/plan.zig) uses operation kinds only. Each instruction retains its 16-byte slot, operands and original position. A fault or a code write stops execution at its own instruction. The JIT restores ordinary handler bytes before compiling. This keeps the block validation rules, compilation threshold and CPU ABI unchanged.

Build a control with the same compiler and use the paired benchmark to isolate decoded execution.

```sh
npm run build
sh scripts/engine.sh
sh scripts/engine.sh sdk -Dunarm-pairs=false --prefix zig-out/decoded-control
ROUNDS=8 STEPS=50000000 npm run bench:decoded -- zig-out/decoded-control/unarm.wasm
```

The benchmark alternates run order on five guest programs after a warm-up. It checks registers, status, instruction counts and output at the same budget with the JIT off. A negative elapsed change means the grouped interpreter took less time. Use the full guest to measure application startup separately.

With `-Dkwemu-stats=true`, the harness prints logical operation counts and a separate `[unarm-dispatch]` line. The extra counters occupy `op_hist[144..149]` in the Zig half-open range convention. They count dispatches, groups entered, second and third operations reached, and additions or subtractions with flags followed by a conditional side exit in a group. A group can stop after its first operation. The existing `-Dkwemu-fuse` shortcut runs only with statistics disabled. Use uninstrumented builds for timing.

### Forwarding a load into a comparison

The [dispatch planner](../src/a64/plan.zig) recognizes an immediate-offset byte, word or doubleword load followed by a comparison of the loaded register and a conditional side exit. The interpreter writes the architectural register and passes the same value to the comparison. If the load faults, the comparison never runs. If the comparison reads that register twice, both operands see the value just loaded.

The instructions keep their own slots. A hand-back can still enter at the comparison, and the compiler expands the dispatch tags to the original operations. The focused tests cover signed and unsigned loads, a faulting address, register aliases, instruction limits, unrelated comparison inputs and lossless expansion.

### Reusing the decoded instruction buffer

The decoded tier fills a fixed buffer called the nursery. With predecode enabled, the first pass records the owner and length of each allocation. When it reaches the end, the decoder starts over and retires only the old allocations that might be overwritten by its next block. Later blocks stay usable until the cursor approaches them. An entry that has moved to the compiled ring or been replaced by another block keeps its current allocation.

The second pass ends with a complete nursery reset. This bounds the lifetime of code marks and keeps the existing full validation of saved instruction words. A full reset also handles overflow of the 32,768-record log. The 131,088 bytes for the log and cursors come from 8,193 nursery slots. The CPU still occupies 9 MiB. Start a fresh guest after changing builds because the internal buffer layout changed.

Run `npm run test:compiler` to exercise buffer wrap, instruction changes, exact stopping positions and promotion to compiled code. The optional predecode setting controls this experiment. Without it, the decoder retains the full reset on every wrap.

## AArch64 optimizing compiler

The SDK and ABI 7 libraries built from this checkout use UnARM’s [proof-based compiler](../src/a64/compiler/proven.zig) by default. It runs inside the existing JIT and uses an [intermediate representation (IR)](../src/a64/compiler/ir.zig) to reason about registers and condition flags. The older v0.1.0 archives still use the [build 422 integer optimizer](../src/a64/jit/optimizer.zig).

The compiler checks the boundary of each integer run for a value, select or branch it might simplify. It analyzes at most twelve values and one conditional exit. It emits IR only when analysis resolves a branch or simplifies the operation at the boundary. For example, `CMP X5, X5` makes the following equality branch predictable. With `CMP X5, X6`, both inputs usually remain unknown. A failed proof leaves the emitter untouched so the integer optimizer or ordinary instruction emitter can handle the original instructions.

The default keeps the build 422 handling of 32-bit results. The Wasm emitter uses short encodings and normally assigns scalar locals in order of first use. A short function using a high-numbered register can declare just the scalar locals it touches. Function parameters and the vector and 32-bit scratch ranges stay fixed. A function using a later range still fills the preceding groups. The mapping resets at each function boundary.

The proof compiler understands shifted, extended, rotated and inverted operands. For a known unsigned shift it can discard a redundant bit mask. When a comparison proves a carry or borrow, it can also resolve the following branch.

The default ABI 7 build optimizes register and memory access across blocks.

- **Register allocation across blocks.** In a single-function region, [the allocator](../src/a64/compiler/region_inputs.zig) finds read-only inputs used in just one member. Different members can share the same Wasm local. Each member loads its own inputs on entry. Written registers and inputs read from multiple members keep separate locals. A loop between members can repeat loads, so code size alone cannot establish a speedup.
- **Memory access checks.** When a register offset is a known integer, [the memory planner](../src/a64/jit/mem.zig) applies the decoded shifts and mask before grouping accesses. A shared guard checks the whole range with the required permissions. On failure, execution returns to the interpreter before the first access. Unknown values retain the usual per-access path.

During a cycle, loading a read-only register once can save a load on each lap. The [region planner](../src/a64/compiler/region_inputs.zig) keeps such values in the prologue. Acyclic members can still share local slots. A constant offset or an invariant register index with LSL, UXTW or SXTW can reuse a checked address where the memory planner proves it safe. The first actual access still checks the address. A write to the base or index, a possible change to translation state or an ambiguous access prevents reuse. The default proof-based compiler enables this optimization for standalone builds. Shared-memory builds with `-Dkwemu-atomics=true` leave it off because the added entry work can cost more than it saves on short paths. Compare either setting with `-Dunarm-region-reuse=true` or `-Dunarm-region-reuse=false`.

The compiler also replaces adjacent `local.set` and `local.get` of the same short local with `local.tee` when the emitter recorded the exact end of the store. JIT admission, the CPU ABI and worker sharing defaults stay the same. The decision uses only decoded instructions and operands.

| Compiler | Build | Output |
| --- | --- | --- |
| Default | `npm run build` | `zig-out/unarm.wasm` |
| Build 422 integer policy | `npm run build:control` | `zig-out/integer-control/unarm.wasm` |
| Direct baseline and adaptive admission | `npm run build:tiers` | `zig-out/baseline/unarm.wasm` and `zig-out/adaptive/unarm.wasm` |
| Full IR | `npm run build:ir` | `zig-out/ir/unarm.wasm` |
| Selective IR | `npm run build:selective` | `zig-out/selective/unarm.wasm` |
| Selective IR with CPU sharing | `npm run build:multicore` | `zig-out/multicore/unarm.wasm` |

New local packages and the offline demo use the default SDK. Pass the bytes of any optional SDK to `createEngine` to try it. All builds can coexist in one checkout.

For a CPU comparison against unmodified upstream kwemu, see [the stock benchmark](compare-stock.md). It records instruction counts, output checksums, compilation latency and memory alongside timings. Measure applications separately using the [Linux comparison](linux-regression.md).

### Optional selective compilation

The [policy](../src/a64/compiler/policy.zig) runs when the JIT has already chosen a block for compilation. It chooses how to translate instructions inside that block. It uses decoded operations and operands, with no knowledge of the application, URL or process.

1. Reuse the integer optimizer's scan of up to twelve operations. Look for useful relationships between neighbors, such as a shift with a known count, a comparison such as `CMP X5, X5`, or an accumulator feeding a multiply.
2. Send promising sequences to the [IR pipeline](../src/a64/compiler/pipeline.zig). The lifter and optimizer independently check every transformation. An incorrect cost estimate can miss a saving or spend extra translation time.
3. For the remaining runs, emit simple independent pairs directly and keep the release optimizer for dependent integer runs. Isolated instructions use the normal emitter. In selective builds, common zero extensions use Wasm's `i32.wrap_i64` and `i64.extend_i32_u` directly.

The default and selective backends batch short local indices, constants and memory operands into a single checked write. Both support local forwarding. Only the default packs scalar locals. The integer control and full IR keep their original backends.

For simple multiplies the direct path skips the zero addend. A negated product still needs subtraction from zero. Logical instructions that write both the result and condition flags can share one stack value. The W form clears the high word before storing the destination and shifting the result for flag evaluation.

For example, `CMP X5, X5` makes the following equality branch predictable. Comparing X5 with X6 normally needs both runtime inputs. Compare the decisions with these commands.

```sh
zig build inspect-ir -Dunarm-selective=true -- eb0500bf 54000040
zig build inspect-ir -Dunarm-selective=true -- eb0600bf 54000040
```

Compare generated code and final state against the integer control. The preview tests rebuild their respective SDKs.

```sh
npm run build
npm run build:control
node examples/compare-compiler.mjs zig-out/integer-control/unarm.wasm predicates
npm run test:ir
npm run test:selective
node examples/compare-compiler.mjs zig-out/integer-control/unarm.wasm predicates zig-out/ir/unarm.wasm
node examples/compare-compiler.mjs zig-out/integer-control/unarm.wasm predicates zig-out/selective/unarm.wasm
npm run bench:policy
```

Use `-Dunarm-ir=false` to restore the build 422 policy. Passing `-Dunarm-selective=false` alone also selects that policy. Passing `-Dunarm-compact=true` alone selects the earlier compact experiment. Leave these flags unset for the default. In Zig, `-Dunarm-selective=true` enables IR and the policy together. For full IR use `-Dunarm-ir=true` alone. Both require window optimization. Skipping IR analysis does not bypass guard checks, alter JIT thresholds or change the CPU ABI.

### Reuse translations across CPU workers

On an SMP kernel, CPU workers can encounter the same guest instructions with different block indices and op numbers. The [translation cache](../src/a64/compiler/templates.zig) shares the ARM64-to-Wasm work through the VM’s own linear memory. Each worker still compiles the Wasm in its host, creates an instance, warms it and owns its function table and eviction policy. There is no disk cache or cross-VM channel.

The compiler checks for reuse after choosing and ordering a region. A hash picks a primary cell in a 256-cell bank. If the occupied cell holds a different translation, the worker releases it and tries [one alternate](multicore-reuse.md). Only the primary can defer another worker. A match requires the same normalized instructions and operands, guest PCs, block boundaries, emission limits, applicable branch predictions, CPU features and host configuration. A cell holds up to 8 KiB of decoded operations and Wasm combined. The bank takes at most 2.25 MiB per VM including metadata. Larger modules compile locally. Workers never wait for the bank. For one outstanding claim, a single contender can interpret a pass and retry. Eager compilation and region growth always proceed immediately.

While compilation is in progress, another CPU can change guest mappings. The shared compiler checks return targets against a bounded list of decoded members without reading the instruction before a possible return site.

A v1 region records the byte offsets of its block index, op guard and generation load. A receiving CPU can bind another way of the same block set if every encoding still fits. Otherwise it emits locally. V2 requires identical block indices. After local tenure, the CPU writes the full op numbers and runs the normal page generation, invalidation, permission, interrupt and budget checks. No cache claim spans a host call.

Build the SDK with `npm run build:multicore` or run `npm run test:multicore`. This SDK exercises multiple CPU contexts within one Wasm instance. Separate calls to `createEngine` have independent memory. For concurrent workers, build the shared-memory kernel archive with `sh scripts/unkernel.sh "$kernel" --multicore`. It enables selective IR in both archives and adds `-Dunarm-multicore=true` only to SMP. Sharing remains opt-in.

### Inspect a compilation

The inspector follows the same proof checks as the default compiler. Pass `-Dunarm-ir=true` for full IR, `-Dunarm-selective=true` for the heuristic policy or `-Dunarm-ir=false` for the integer control. It does not execute the words or require a guest image.

```sh
zig build inspect-ir -- 12800000 3100041f 9a820023 54000042
```

```text
proven IR  window +0000  4 guest instructions
+0000 12800000  movi -> x0 = literal 0xffffffff
+0004 3100041f  adds_i -> NZCV = 0110
+0008 9a820023  csel -> x3 = copy x1
+000c 54000042  bcond -> taken
```

The example writes −1 to W0 and compares by adding 1. The 32-bit sum wraps to zero and sets carry. The select picks X1 and the branch tests carry. Change the second word to `b100041f` to compare at 64 bits. The same register holds zero-extended 0xffffffff, so the sum now fits. The select picks X2 and the branch falls through.

The compiler can also prove a branch when the register value is unknown. This example shifts W0 left by the amount in W1, then tests bit zero of W2.

```sh
zig build inspect-ir -- d2800421 1ac12002 36000042
```

```text
proven IR  window +0000  3 guest instructions
+0000 d2800421  movi -> x1 = literal 0x21
+0004 1ac12002  lslv -> x2 = lsl x0, 0x1 (W)
+0008 36000042  tbz -> taken
```

W shifts use the low five bits of the count, so 33 becomes 1. The low bit of the result must be zero for every W0. Omit the first word and the count becomes unknown, so the test stays dynamic.

The inspector treats its arguments as a linear sequence at PC zero. Each word must contain eight hex digits. It shows local decisions before Wasm instruction selection. Actual region boundaries depend on the execution path.

### How the pipeline works

| Stage | Responsibility |
| --- | --- |
| [Lift](../src/a64/compiler/lift.zig) | Normalize W/X operations, SP, XZR, immediates, bitfield shifts and conditional exits from decoded ARM64 instructions. |
| [Represent](../src/a64/compiler/ir.zig) | Preserve one slot per instruction. Represent register results, the four NZCV flags and the optional final branch separately. |
| [Optimize](../src/a64/compiler/optimize.zig) | Track register definitions, fold constants, reuse expressions, narrow the possible NZCV values and eliminate dead writes. |
| [Prove bit tests](../src/a64/compiler/known_bits.zig) | Track which bits must or may be set when a zero or bit test remains unresolved. |
| [Emit](../src/a64/compiler/wasm.zig) | Select Wasm operations, forward consecutive values on the operand stack and route exits through checked runtime transfers. |

A window holds up to twelve integer operations and one conditional exit. An isolated instruction uses the usual per-instruction emitter. The IR supports moves, immediate and unshifted arithmetic and logic, common flag producers and the CSEL family. It also handles the following operations.

- Register shifts and rotates (`LSLV`, `LSRV`, `ASRV`, `RORV`), bitfield extracts and inserts (`UBFM`, `SBFM`, `BFM`) and two-register extraction (`EXTR`). Extracting from two copies of a register becomes a rotate.
- Multiply, multiply-add and multiply-subtract, including signed and unsigned widening forms. The compiler tracks the accumulator and both factors independently. A later write to any of them invalidates the previous expression. Multiplication by a known power of two can become a shift.
- Conditional exits (`B.cond`, `CBZ`, `CBNZ`, `TBZ`, `TBNZ`). For example, `TST` clears carry and overflow, so a following `B.CC` always branches. The negative and zero flags still reflect the runtime result.

The [compiler tests](../src/a64/compiler/tests.zig) inspect the IR directly and compare generated code with the reference interpreter. The mixed-operation test uses 64 seeded programs, six shift counts and eight instruction budgets. It checks the full register file, PC, NZCV, remaining budget, retired count and stop reason.

Memory operations, system registers, vector instructions, helpers and other unsupported operations end a window. Every register and the flags remain observable on exit. The backend uses the existing lazy flag emitter for unknown arithmetic results. Even a proven branch must preserve interrupt polls, instruction charges, code validity and precise side exits. No guest values flow across an independently enterable region member. The original decoded operations stay immutable.

The compiler shares kwemu's decoder, register layout, region builder and Wasm runtime. The reference interpreter continues to provide an independent oracle. For a comparison with all window optimizations disabled, use `-Dunarm-optimize=false` with both IR options off. The release control is documented in [CONTRIBUTING.md](../CONTRIBUTING.md#release-checks).

In a learned region with several indirect branch sites, a shared sequence of full-width PC comparisons can replace separate target lists. Each matching address branches to the ordinary checked entry. A miss returns to the host dispatcher. Hints predict a target but cannot authorize a transfer. Regions in the v2 format and the nested path layout keep their existing dispatch strategy.

Build an otherwise identical baseline to check code size and run alternating measurements.

```sh
npm run build
npm test
npm run test:compiler
npm run test:compiler -- -Dunarm-compact=true
sh scripts/engine.sh sdk -Dunarm-optimize=false --prefix zig-out/control
node examples/compare-compiler.mjs zig-out/control/unarm.wasm
npm run test:compiler-fuzz
sh scripts/engine.sh
ROUNDS=4 node examples/bench.mjs zig-out/control/unarm.wasm
CHAIN=1 ROUNDS=4 node examples/bench.mjs zig-out/control/unarm.wasm
```

The [integer fixture](../examples/integer.S) deliberately repeats calculations. The [predicate fixture](../examples/predicates.S) includes a constant conditional exit and a runtime loop branch. Both size comparisons check that the optimizer changes generated code and preserves final state. Measure application speed separately. The CPU test suite compares generated code with the reference interpreter at instruction budgets and fault boundaries, checks changing branch targets, and runs seeded mixed-width programs.

The optional `-Dunarm-compact=true` selector combines consecutive immediate operations on the same destination when the width permits it. It also keeps wide constants in locals when cheaper, uses short Wasm encodings and replaces adjacent local.set / local.get pairs with local.tee. This experiment requires the optimizer. Leave it off to reproduce the regular optimizing build.

### Replay compiler inputs

Run `npm run bench:compiler` for the integer fixture or `npm run bench:compiler -- /path/to/arm64.elf` for up to 256 aligned locations in executable segments. Add a second argument pointing to a JSON array of numeric, four-byte-aligned ELF file offsets to sample specific sites. With that list, the probe excludes sites outside whole 4 KiB executable pages. With the fixture it zero-pads partial pages. Use trusted ELF inputs and locally built translators.

Use `npm run bench:policy` with the same arguments to compare the build 422 integer policy, default compiler, full IR and selective IR. The `smaller`, `larger` and `changed` counts compare each row with the first. The `pairedPct` field is the median percentage change in translation time within each trial against that first row. Negative values mean faster translation.

The full `bench:compiler` probe includes the per-instruction emitter as the first row and also measures compact selection. It checks the original instruction guards, validates generated Wasm and reports byte counts and median time over ten alternating trials after two warm-ups. Each trial copies and translates the sampled pages twenty times. The probe never executes the sampled guest code. The timings include buffer copies and exclude Wasm validation, engine compilation and guest execution.

## Cross-CPU instruction cache

An ARM64 CPU can modify instructions that another CPU has already decoded or compiled. After an IC IVAU instruction the CPU publishes the physical page number with a sequence number. Each CPU still polls the same shared counter at block boundaries and on entry. If every change since its last poll is available, the CPU retires the executable mappings of the affected physical pages, including aliases. It clears cached JIT transfers when a generation is retired. Unrelated translated code can remain valid. The local code-write and raw instruction checks still apply.

The shared log holds 64 atomic words (512 bytes) outside the CPU structure. A 40-bit ticket and a 24-bit physical page number fit in the same word. A stale record cannot be accepted for a different ticket. If a reader overtakes publication, misses a record, sees more than 64 changes, or encounters an unmapped address or a physical page outside the first 64 GiB, it invalidates every executable generation as before. After the ticket range runs out, full invalidation continues. The code checks every mapping again before reusing a stale block. CPU ABI 7 and the JIT module format stay unchanged.

Run `npm run test:compiler` for the targeted alias, missed-history and unmapped-address tests. Run `npm run test:cpu` for the full suite including a second native thread modifying instructions while the first CPU is running. Use an SMP build to measure this in an application. A single-CPU microbenchmark has no remote changes to process.

### Instruction translations and process switches

The CPU caches executable mappings in a two-way instruction TLB. Each set has two possible page translations. The cache uses 1,024 sets for 2,048 pages. Both the interpreter and generated Wasm check the current mapping generation before entering a cached block. The permission checks stay the same.

Each fill marks one bit for the set. A full flush walks that bitmap, clears both ways in every marked set, then resets its bits. A range flush can leave extra bits, which only cause redundant clears. Initialization sets every bit before the first full flush, since all-zero memory would otherwise look like a mapping for virtual page zero. The 48 KiB of extra translations and 128-byte bitmap use 3,080 slots from the decoded instruction arena. The public CPU size stays at 9 MiB. Use a fresh guest or snapshots made with the same build because the internal offsets of cached blocks have changed.

To isolate mapping conflicts, save the previous SDK Wasm from the control checkout, then run these commands in the current checkout.

```sh
npm run build
ROUNDS=10 npm run bench:translations -- /path/to/control/unarm.wasm
```

The [three-page loop](../examples/translations.S) executes the same eight instructions per lap except on the last lap. Spacing the pages by 64 KiB gives each a different set. Spacing them by 1 MiB maps all three pages to one two-way set in the previous engine. Each layout runs in decoded mode and JIT mode. The test checks the final sum, exact retired instruction count, all exposed registers, status and output, then reports paired elapsed changes after a warm-up. Negative values mean less elapsed time. The conflict layout deliberately isolates one cost. Measure application startup separately.

## CPU integration and verification

```sh
npm run build
npm run test:cpu
npm run bench
```

The first command builds the SDK and its example programs. The CPU test builds the native and Wasm libraries, test runners and ARM64 guests with the same path settings as the SDK. It compares generated programs and static ELFs across tiers. Put `qemu-aarch64` on PATH for an independent reference and set `WASM_OPT` to the path of Binaryen's wasm-opt for the memory32 check. The runner reports missing optional tools.

The benchmark runs five checksum-verified workloads. It times execution after loading each guest, including any JIT compilation. To compare engines, pass a second SDK-compatible Wasm file with `npm run bench -- /path/to/control.wasm`. The script alternates run order. Use `CHAIN=1 npm run bench` to measure chained transfers. Record the machine, Node architecture and version along with the JSON lines.

## Use UnARM in unkernel

For **unkernel ABI 9**, follow the [source adapter guide](../compat/abi9/README.md). It builds UnARM’s compiler into a staged copy of the newer upstream CPU, retaining the upstream memory layout, faults and atomics.

The standalone CPU and the commands below target **CPU ABI 7**. The kernel tree, both CPU archives and the JavaScript host must agree on the CPU interface. See [NOTICE.md](../NOTICE.md) for the source revision. The [C interface](../include/kw_emu.h) covers guest memory, registers, event handling and invalidation. The embedding kernel supplies the page tables, handles traps and owns scheduling. The standalone syscall runner is separate from the archive.

With a compatible unkernel checkout and its normal kernel toolchain, run these commands from UnARM on the kernel build machine.

```sh
kernel=/path/to/unkernel
unarm="$PWD"
sh scripts/unkernel.sh "$kernel"
export KWEMU="$unarm/zig-out/up/lib/libkwemu.a"
export KWEMU_SMP="$unarm/zig-out/smp/lib/libkwemu.a"
cd "$kernel"
kernel/build.sh kernel
kernel/build.sh smp
```

Use `sh scripts/unkernel.sh "$kernel" --control` for a build 422 policy comparison in `zig-out/integer-control`. For selective compilation, run `sh scripts/unkernel.sh "$kernel" --selective` from UnARM. For full IR use `--ir`. Set both variables to the paths the helper prints before building the kernel. The preview archives live under `zig-out/selective`, `zig-out/ir` and `zig-out/multicore`, separate from the release archives.

The helper compares both C headers before building. It writes the two libraries under UnARM and leaves the kernel checkout alone. The following kernel builds use the normal external CPU hooks and update unkernel's build outputs. The SMP library uses atomics. Both builds expose the optional interaction hint, which starts at zero and requires an explicit host call to change. Rebuild both variants together when changing engines. Run `unset KWEMU KWEMU_SMP` and rebuild both to switch back. Desktop application tests also require a Linux guest image.

## Regression benchmarks

See [the release checks](../CONTRIBUTING.md#release-checks) and [paired Linux benchmarks](linux-regression.md) for running the application tests against build 422.

### Replay identical ARM64 work

After `npm run build`, use `npm run bench:replay` for a same-build control.
Supply `npm run bench:replay -- /path/to/control/unarm.wasm` to compare a
second trusted ABI 7 SDK build with the local engine. The control appears
first in each output array. A negative paired percentage means the local
engine completed the same work in less time.

The synthetic workload visits 32 different loop lengths and exercises a
page alias, a fault and a system call. Each window starts at exception
return with a fresh mapping and a cleared reservation. Within a pass and
across repeated passes, each CPU retains its own decoded blocks and JIT
state. Each round creates fresh CPUs and alternates their timing order.
One preliminary round warms the host and is excluded.

Both reference interpreters check the fixtures. Every timed call must match
all 800 register bytes, the 24-byte event, the remaining budget, the
instruction counter and every byte of the mapped frames. Timings cover
`kw_run`, including compilation. Setup and checking happen outside that
interval. The standalone SDK and the browser kernel use different Wasm
memory layouts. Use an application benchmark to confirm a speedup.

The helper in `test/window-replay.mjs` accepts trusted in-memory fixtures
only. It never needs a browser profile or guest snapshot. Keep the fixture
bytes unchanged until the last replay. Call `close()` in a `finally` block
to clear the CPU, registers and guest RAM in the SDK scratch area.

Run `npm run bench:dispatch` to exercise shorter blocks. It also accepts
a separate control SDK after `--`. Both benchmarks accept a second SDK
path to use as the candidate in place of the local SDK. Only use trusted
builds. The first two cases run a ring of 256 ARM64 blocks 50 times, retiring 163,200 instructions across 12,800 unconditional
branches. The block lengths average 12.75 instructions, and 188 of the 256
blocks have fewer than 16 instructions. The two layouts put identical
amounts of work on 16 and 256 pages. Every branch crosses a page boundary
so the decoder cannot fold the entire ring into a single trace.

This is a deterministic stress test for block lookup, mapping changes and
dispatch. Instruction lengths approximate an aggregate warmup histogram.
All code is synthetic. The test omits the data traffic, conditional exits,
operating system and scheduling seen in an application.

The fixed-length cases use the same 256 entry addresses on 16 pages.
Each pass retires 131,072 instructions. The blocks contain 1, 2, 4, 8, 16
or 32 instructions, including the final branch. The output gives the
length and number of blocks executed per pass. Shorter blocks replace
adds with branches. Comparing the same case across builds highlights
changes in the cost of crossing a block boundary.

The dispatch benchmark also runs a mixed 256-page workload with integer
operations, loads, stores and taken conditional branches. Each conditional
branch skips a system call. The reference checks include the expected data
page, final registers and exact instruction count. The reported page count
covers code pages only. The mixed test uses one additional data page.

### Measure interpreted ARM64 comparisons

After building the SDK, use `npm run bench:comparisons` for a same-build
control or `npm run bench:comparisons -- /path/to/control.wasm /path/to/candidate.wasm`
to compare builds. Set `ROUNDS` to an even number from 2 through 100.
The default is eight measured pairs per layout.

Each scan reads 12,288 input words from a circular table. A match skips
the rest of the equality tests. Misses update a rolling checksum. The
test varies the number of comparisons and the distribution of matches.
The expected flags, instruction count and register values are calculated
directly from the input. The reference interpreter checks each layout.
The timed engines use the decoded tier with guest compilation disabled.
They alternate order, discard two warmup pairs and check every pass.
The reported percentage is the median change in time within pairs.
Negative values mean the candidate ran faster. Each layout exercises
different guest code, so compare builds within the same layout.

### Measure compiled ARM64 transfers

After building the SDK, run `npm run bench:transfers` as a same-build control.
Use `npm run bench:transfers -- /path/to/control.wasm /path/to/candidate.wasm`
to compare two SDKs on a Wasm host with tail calls. Set `ROUNDS` to an even
number from 2 through 100. The default is eight measured pairs per layout.

Each fixture puts one block on each of 8 to 24 pages. It varies direct and
register branches, block length and the final instruction budget. Both
reference engines check the hand-computed result. Each timed engine starts
fresh, warms for ten passes, then measures twelve passes with the same
compilation history. Every pass checks the architectural state, memory,
event and remaining budget. The output records warmup installs, additional
compiles during timing and paired time changes. Negative values mean less
time. A region can contain several blocks, so a guest branch need not cross
a Wasm module boundary.
