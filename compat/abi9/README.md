# UnoARM compiler for unkernel ABI 9

This optional source adapter targets [pithings/unkernel at
2d127d104f67c6ae2314f5c6373b79afcd90d12d](https://github.com/pithings/unkernel/tree/2d127d104f67c6ae2314f5c6373b79afcd90d12d).
Its upstream CPU owns the ABI 9 layout, variable cache sizes, instruction
decoder, stack alignment faults, memory system, atomics and JIT slots.
The standalone UnoARM build uses ABI 7. Its archive cannot be linked into
this kernel.

The builder stages a copy of unkernel's CPU sources and applies
`compiler.patch` there. For each translated block or region member,
`abi9.zig` runs UnoARM's default proof compiler on the prefix authorized
by upstream. The compiler can fold a predicate or simplify a shifted
or extended operand. A failed proof leaves the integer optimizer and
ordinary emitter in charge. Members with FP entry checks stay on
upstream's instruction path to preserve precise hand-back points.

The adapter packs scalar Wasm locals per function and forwards adjacent
stores and reads through `local.tee`. It keeps ABI 9's vector, FP and
page-window locals at their original indices. The map lives only for the
duration of module emission, preserving upstream's 8 KiB emitter bound
and CPU layout checks. The adapter keeps upstream's member loads, memory planner and
worker coordination. Cross-block register allocation, indexed address
grouping and the optional template bank are specific to UnoARM's ABI 7
engine. Ordinary builds in both projects stay unchanged.

## Build and check

Use trusted local source trees, Zig 0.16.0, Node 24 and `patch`. From
UnoARM, choose a new output directory and run

```sh
sh scripts/build-abi9.sh --test ../unkernel zig-out/abi9
node compat/abi9/verify.mjs zig-out/abi9
```

Every build links the finished UP and SMP archives into separate
upstream harnesses. The SMP harness uses shared Wasm memory. For each
archive, the checks compare JIT execution with the reference interpreter
at 9 and 24 MiB CPU sizes. They inspect generated code for a folded
conditional select, forwarding, scalar packing and signed extension.
They also cover changing code at the same PC, dynamic conditions, short
budgets, skipped loads and the exact misaligned-SP fault.

The second command checks the header, archives and harnesses against
the build's `checksums.json` before rerunning these checks. This detects
accidental changes to a local pair. It does not authenticate a third-party
build. The optional `--test` flag also runs upstream's `zig build test` in
the staged tree. Its QEMU and memory32 comparisons need `QEMU_AARCH64`
and `WASM_OPT` or the tools in their upstream locations.

The output includes `up/lib/libkwemu.a`, `smp/lib/libkwemu.a` (with Wasm
atomics) and the original `include/kw_emu.h`. In an unkernel tree with
`KWEMU_PAIR` support, set it to the absolute output directory and follow
`kernel/README.md` to build and boot both kernels. CPU harness checks
alone do not validate Linux boot, concurrent execution or performance.
