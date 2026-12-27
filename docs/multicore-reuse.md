# Reusing ARM64 translations when cache entries collide

The ABI 7 multicore preview stores complete Wasm templates in a VM's own
linear memory. Each CPU still installs its own module and owns its JIT
slots. A template hit saves translation work. It does not share a
WebAssembly.Module between JavaScript workers.

## Lookup and replacement

The original hash still selects the primary cell. A hit takes a single
claim. If the primary is empty the caller emits there. If it contains a
different translation, the caller releases it before trying one distinct
alternate derived from another byte of the hash. Both cells use the same
exact comparison of context, ordered members and normalized operations.
Two versions of the same guest PC can therefore coexist.

An alternate miss can replace its occupant only after successful
emission and a size check. A third version can still evict the second.
The bank stays at 256 cells with 8 KiB per payload and at most 2.25 MiB
including metadata. No extra storage is reserved per CPU.

There is no spin loop. A busy primary can defer one matching contender
for an interpreted pass. Growth, eager compilation and alternate lookups
never defer. Other contention falls back to local emission. At most one
claim is held during emission and none survives into the host call.

## Reproduce the collision

From the repository root with Zig 0.16.0 and Node 24, run

```sh
sh scripts/engine.sh test-compiler -Dunoarm-multicore=true -Dkwemu-learn-exit=true
sh scripts/engine.sh sdk -Dunoarm-multicore=true --prefix zig-out/multicore-default
node test/multicore.mjs zig-out/multicore-default/unoarm.wasm
```

The same tests work with the selective compiler preview via
`npm run test:multicore`. For a baseline SDK built without sharing, use
`node test/multicore.mjs --control path/to/unoarm.wasm`.

The Zig tests exercise changed instruction bytes at the same PC, failed
emission, locked cells and bounded deferral. The SDK test first publishes
two independent loops at guest PCs `0x1100` and `0x15c4`. Both select
primary cell 175. A second CPU must reuse both translations and match the
interpreter's register and memory results. A separate region case checks
relocated guards, self-modifying code and isolation across VMs.

These tests alternate CPUs and simulate held cells. Concurrent worker
throughput and Linux application timings require separate measurements.
