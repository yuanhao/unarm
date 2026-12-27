# UnoARM compiler for unkernel ABI 9

This optional source adapter targets [pithings/unkernel at
2d127d104f67c6ae2314f5c6373b79afcd90d12d](https://github.com/pithings/unkernel/tree/2d127d104f67c6ae2314f5c6373b79afcd90d12d).
Its upstream CPU owns the ABI 9 layout, variable cache sizes, instruction
decoder, stack alignment faults, memory system, atomics and JIT slots.
The standalone UnoARM build uses ABI 7. Its archive cannot be linked into
this kernel.

The builder stages a copy of unkernel's CPU sources and applies
`compiler.patch` to route single blocks and region members through
`abi9.zig`. It reuses UnoARM's integer optimizer, selective IR, value
passes and Wasm emitter. Unsupported instructions and members with FP
entry checks use unkernel's normal emitter. Neither source tree is
modified. Ordinary builds in both projects stay unchanged.

## Build and check

Use trusted local source trees, Zig 0.16.0, Node 24 and `patch`. From
UnoARM, choose a new output directory and run

```sh
sh scripts/build-abi9.sh --test ../unkernel zig-out/abi9
node compat/abi9/verify.mjs zig-out/abi9
```

Every build runs the harness check against the UP archive. It compares
the JIT with the reference interpreter for both 9 and 24 MiB CPU sizes,
inspects folded predicate results in emitted Wasm and checks the ABI 9
misaligned-SP event. The second command repeats this check. `--test`
also runs upstream's `zig build test` in the staged tree. Its optional
QEMU and memory32 comparisons need `QEMU_AARCH64` and `WASM_OPT` or
the tools in their upstream locations.

The output includes `up/lib/libkwemu.a`, `smp/lib/libkwemu.a` (with
wasm atomics) and the original `include/kw_emu.h`. In an unkernel tree
with `KWEMU_PAIR` support, set it to the absolute output directory and
follow `kernel/README.md` to build and boot both kernels. CPU tests alone
do not validate a Linux boot or establish a performance improvement.
