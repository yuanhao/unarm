# UnARM compiler for unkernel ABI 9

This source adapter targets [pithings/unkernel at
9778918b710f532ae86d45bea5eb0da45ffb9049](https://github.com/pithings/unkernel/tree/9778918b710f532ae86d45bea5eb0da45ffb9049).
Build both CPU archives from this same revision for a comparison with stock kwemu.
The adapter requires the memory32 and packed member changes from
[unkernel #485](https://github.com/pithings/unkernel/pull/485). The
standalone UnARM SDK uses ABI 7 and its archives are incompatible with ABI 9.

## Build and check

Use trusted local source trees, Zig 0.16.0, Node 24 and `patch`. Run
these commands from UnARM with a fresh output directory for each build.

```sh
sh scripts/build-abi9.sh ../unkernel zig-out/abi9
node compat/abi9/verify.mjs zig-out/abi9
sh scripts/build-abi9.sh --test --adaptive --multicore ../unkernel zig-out/abi9-shared
```

The script copies unkernel's CPU sources into a temporary directory,
applies `compiler.patch`, copies the UnARM compiler sources, and applies
`templates.patch` to the shared template implementation. It leaves the
input trees untouched. The result includes `up/lib/libkwemu.a`,
`smp/lib/libkwemu.a` with Wasm atomics, the original `include/kw_emu.h`,
two linked CPU harnesses and `policy.json`. Set `JOBS=1` to limit Zig
parallelism. In a kernel tree with `KWEMU_PAIR` support, set it to the
absolute output directory and follow `kernel/README.md`.

## Compiler choices

The default uses the proof compiler. The other modes each select one
alternative for comparing generated code.

| Mode | Integer compilation |
| --- | --- |
| Default | Lift a window when a simplification can be proven. Fall back to the integer optimizer and ordinary emitter. |
| `--control` | Use the build 422 integer optimizer inside ABI 9. |
| `--compact` | Combine compatible immediate operations and avoid duplicating wide constants. |
| `--selective` | Use the broader IR selection policy, including register forwarding and predicate candidates. |
| `--ir` | Try full IR on every eligible window. |

In every mode, the compiler only sees the prefix authorized by the
upstream JIT. FP entry checks keep the whole member on the upstream
instruction path. ABI 9 owns the decoder, SP alignment checks, precise
faults, invalidation, atomic operations, variable cache layouts and slot
lifetime. The build 422 control selects an optimizer, leaving the ABI 9
interpreter and host intact.

The first two Wasm locals after the four parameters are i32 address
temporaries. The default packs scalar i64 locals per function after them.
The slot and region member share the upstream `cur_slot` field. Chained
transfers retain both values, including entry into a non-head member. In a v1 region,
read-only inputs used by different members can share a slot. Inputs
needed again through a cycle stay in distinct locals. The memory planner
can reuse a checked indexed address when its base and index are invariant
and the index extension and shift match. It preserves ABI 9's narrow
checks and loop page windows. V2 clusters have separate functions and
local maps. The vector, FP and page-window locals retain their original
indices. Compile-time state stays outside the CPU layout and the original
8 KiB emitter bound remains enforced.

Three independent switches can be combined with a compiler mode.

* `--baseline` lowers eligible short integer self-loops directly. The
  upstream code still owns budget, interrupt and code validity checks.
* `--adaptive` enables the baseline compiler and can admit eligible loops
  earlier after a batch of interpreted back edges. It uses existing CPU
  counters and preserves the initial countdown on a fresh decode.
* `--multicore` enables translation coordination in the SMP archive only.
  The UP archive and unshared harnesses keep local compilation.

## What workers share

The optional bank lives in one VM's shared linear memory. A hit requires
matching decoded operations, addresses, ISA, cache layout, capabilities,
FP policy and memory-check policy. The hash only chooses a cell. The
receiver computes FP metadata locally. Templates keep CPU state, block
records, TLB entries and chained transfer lookups relative to the executing
CPU. Local-only modules retain the upstream absolute-address shortcuts. Self-loop modules stay local so that ABI 9 learns each CPU's
induction windows and trip counts during emission.

In v1, the consumer relocates the current-block displacement, op load and
generation load using emitter-recorded offsets, including any branch-hint
section shift. A replacement that cannot fit the Wasm operand falls back
to local emission. V2 requires identical block indices. Both versions use
the receiver's op numbers after local tenure. Each worker compiles, binds
and frees its own table entries. This adapter does not install the SDK's
JavaScript code cache, change the upstream host or replace the ABI 9
interpreter with the ABI 7 dispatch engine.

## Verification scope

Every build links the actual archives into separate UP and SMP harnesses
and compares their execution with the upstream reference interpreter.
Checks cover 9 and 24 MiB CPU reservations, the selected lowering and loop
admission, v1/v2 entry, short budgets, precise stores across a page fault,
misaligned SP, and guest code changes through a writable alias. The larger
reservation starts with a 9 MiB active cache. These harness cases do not
force a cache growth event.

The shared test alternates CPUs with distinct guest data and occupied
table slots. It forces a block-set collision, checks live op guards, and
compares the consumer's installed Wasm with a cold VM byte for byte.
This exercises relocation and isolation. Concurrent worker scheduling,
Linux boot and application performance require separate integration tests.

The verification command checks `checksums.json` before rerunning the
harnesses. It detects accidental changes to local files. The checksums
do not authenticate third-party builds. The optional `--test` flag also
runs upstream's `zig build test` with the selected policy in the staged
tree. Its QEMU and memory32 comparisons need `QEMU_AARCH64` and
`WASM_OPT` or the tools in their upstream locations.

To test the lowered memory32 modules, run the following command against
either CPU pair (default or shared) with Binaryen available.

```sh
WASM_OPT=/path/to/wasm-opt node compat/abi9/packed.mjs zig-out/abi9
```

The check runs both region formats at distinct CPU bases, compares guest
state with the interpreter and checks the packed slot on direct and
indirect entry. A code edit invalidates one member on one CPU. The
test also checks that a shared template reads the receiving CPU's state.
