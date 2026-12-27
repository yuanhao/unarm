# Compare the stock ABI 7 CPU with UnoARM

[compare-stock.mjs](../scripts/compare-stock.mjs) measures decoded interpretation and JIT execution on the same AArch64 executable. Use this test to spot changes in translation cost, execution speed and memory. Run the [Linux application comparison](linux-regression.md) separately before drawing conclusions about application performance. This test has no browser, Linux kernel, display or network.

## Prepare matching builds

Use Zig 0.16.0 and native Node 24. The control is the source tree from [unkernel 580e63d](https://github.com/pithings/unkernel/commit/580e63d925668f3bd7c76a6a65b7dadba471d7f6) with its ABI 7 header. Both builds need the single-threaded Wasm64 JIT harness. The example uses a fresh temporary copy for the candidate so the stock harness can replace the SDK front end without modifying your checkout. Run this from the UnoARM root with `STOCK` pointing to the trusted, unmodified upstream tree.

```sh
set -eu
STOCK=$(cd "$STOCK" && pwd)
WORK=$(mktemp -d)
mkdir "$WORK/candidate"
cp -R build.zig build.zig.zon src include test scripts "$WORK/candidate/"
cmp include/kw_emu.h "$STOCK/include/kw_emu.h"
cmp test/kwemu-jit-host.mjs "$STOCK/test/kwemu-jit-host.mjs"
cp "$STOCK/src/emu/harness.zig" "$STOCK/src/emu/harness_wasm.zig" "$WORK/candidate/src/emu/"
(cd "$STOCK" && zig build -Dkwemu-jit=true -Dkwemu-atomics=false --prefix "$WORK/A")
(cd "$WORK/candidate" && sh scripts/engine.sh -Dkwemu-jit=true -Dkwemu-atomics=false --prefix "$WORK/B")
node scripts/compare-stock.mjs "$WORK/A" "$WORK/B" > "$WORK/stock-comparison.json"
```

The candidate uses the UnoARM engine profile. To isolate one compiler change, use two UnoARM builds with identical settings except for that change. To estimate noise, pass the same prefix twice. The runner always takes `guest/a64/kbench.elf` from the first prefix and loads each prefix's `bin/kwemu-harness-jit.wasm`. Each sample records whether the harness exposes additional SDK functions. For the matched build above, `sdk` should be false on both arms.

## Workloads and schedule

The guest sees `kbench` and the workload name as its only arguments. Stock defaults determine the amount of work.

| Name | Operation |
| --- | --- |
| `mem` | Six passes of reads, writes and copies over 8 MiB buffers |
| `fib` | Recursive Fibonacci at 30 |
| `fp` | Twenty rounds of double-precision matrix multiplication and particle updates |
| `interp` | A switch-based bytecode interpreter with 800,000 loop iterations |

Each workload runs twice, first with JIT availability off and then with normal JIT thresholds. The interpreter tier uses the decoded engine. The default four adjacent pairs per workload and tier run in order **AB, BA, BA, AB**, with A as stock and B as the candidate. `--pairs N` accepts 1 through 16 and repeats this order as needed. `--reverse` swaps the starting arms. For a quick functionality check add `--only fib --pairs 1`.

Each arm starts in a fresh Node process. The first guest launch is **cold**. The next two launches use the same host process and instantiated Wasm harness. These are **warm host** measurements. Each launch still resets the emulated CPU and guest memory and recompiles eligible guest blocks. This measures neither a persistent guest code cache nor the execution speed of a continuously running guest.

## Read the report

Progress goes to stderr. The runner writes one JSON report after all checks pass. It requires identical guest output checksums and retired instruction counts across all runs of a workload. A failed translation, an unexpected compilation in interpreter mode, zero compilations in JIT mode, changed inputs or host capabilities, a nonzero exit or a two-minute child timeout aborts the comparison.

- `checks` records each workload's checksum and instruction count. `sha256` identifies both harnesses, the common guest, the JS JIT host and the runner.
- `summary` groups measurements by workload, tier and phase. Each arm contributes one cold observation and the median of two warm launches per pair. `stock` and `candidate` give separate medians. `deltaPct` is the median of the paired percentage changes relative to stock, or null for a zero baseline.
- Higher `mips` means higher guest throughput, as reported by the harness for the execution loop. Lower `runMs` means less time inside the complete `kwh_run` call, including CPU and guest initialization. Initial host Wasm module construction appears separately as `moduleMs` in the raw `pairs`.
- `compiles` and `compileBytes` count guest Wasm modules and their total emitted bytes per launch. `compileMs` covers the synchronous host import, including copying bytes, Wasm compilation, instantiation, installation and the first probe call. `meanCompileUs` divides that cost by module count. The emulator's own code generation contributes to guest execution time.
- `linearBytes` measures addressable Wasm memory after each launch. `rssBytes` samples the entire child's resident memory at that point. `peakRssKiB` is the process high-water mark since startup, so a warm sample can include an earlier peak. `pairs` also records starting RSS, initial linear memory and harness size. Review these quantities separately because reserved guest address space may never become resident.

## Isolate instruction dispatch

Build both arms from the same commit with the same frontend. On Node.js 24, use V8’s compilation trace separately from wall-clock measurements. The control enables all 142 pair specializations. The default keeps 36.

```sh
WORK=$(mktemp -d)
sh scripts/engine.sh -Dkwemu-jit=true -Dunoarm-full-pairs=true --prefix "$WORK/full"
sh scripts/engine.sh -Dkwemu-jit=true --prefix "$WORK/default"
for arm in full default
do
  node --trace-wasm-compilation-times scripts/compare-stock.mjs --measure \
    "$WORK/$arm/bin/kwemu-harness-jit.wasm" "$WORK/full/guest/a64/kbench.elf" \
    fib interpreter > "$WORK/$arm.log" 2>&1
  grep 'using TurboFan' "$WORK/$arm.log" | sort -nrk10 | head -3
done
node scripts/compare-stock.mjs "$WORK/full" "$WORK/default" > "$WORK/dispatch.json"
```

Look for the largest function compiled on this decoded workload. In the V8 trace, `bodysize` is the Wasm body size. The first number before `max/total bytes` is the peak reported by a single compiler invocation. Process RSS and guest memory are separate measurements. Function numbers and trace formatting can change with V8 or different builds. Use `dispatch.json` for throughput and cold versus warm comparisons, and repeat before drawing conclusions from a small difference.
