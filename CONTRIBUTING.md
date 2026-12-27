# Contributing to UnARM

For a suspected vulnerability, follow [the security reporting instructions](SECURITY.md). For other questions, use the [issue forms](https://github.com/yuanhao/unarm/issues/new/choose). Include only examples you can share.

Build with Zig 0.16.0 and Node 24. Run `npm run build`, `npm test` and `npm run test:cpu`. For CPU changes, run the differential checks with qemu-aarch64 and wasm-opt installed. Include your host CPU, Node version and any skipped checks. Keep upstream SPDX notices intact.

For a new instruction, add a reference test first. Exercise decoded and JIT paths, including a budget ending mid-block, unexpected branch destinations and mapping changes. A translation hint can influence compilation. It cannot authorize execution or waive memory checks.

For performance work, keep a control build, alternate order and verify identical guest results. Include regressions and report interpreter-only, JIT and application timings separately. Keep live websites optional. Use synthetic, redistributable fixtures in issues and tests. Never include a browser profile, credentials, private image or raw browsing history.

Small contributions are welcome. Good places to begin include a minimal static ELF example, a failing instruction sequence, a browser compatibility report or a new checksum-verified workload.

## Release checks

Build 422 (tag `build-422`) is the control for the ABI 7 engine. Keep a separate checkout with its own build outputs. Use the same Zig and Node versions in both. The release branch adds a correction for stale shared exit hints when exit learning is enabled. The standard SDK and kernel builds leave this option off.

```sh
npm run build
npm test
npm run test:compiler -- -Dkwemu-learn-exit=true
npm run test:compiler -- -Dkwemu-atomics=true
npm run test:compiler -- -Dunarm-compact=true
npm run test:cpu
npm run build:release
npm pack --dry-run
```

Compare the two SDKs using the [fixed-work tests](docs/engine.md#regression-benchmarks). Record failed and refused translations. Check exact register, flag, memory, PC, event and budget agreement before interpreting timings. A skipped external comparison does not count as a pass.

When the Linux integration environment is available, relink **only** the CPU archive. Use the same ABI, kernel, initrd, data disk, root image and host runtime for each arm. Run the guest CPU tests first. Alternate control and candidate order on fresh guest boots. Report each workload and the median of paired differences. Investigate repeatable losses before changing defaults.

- **Linux** uses four guest CPUs. Check shell sorting, Vim substitution, SQLite, gzip round trip, Git, Python and ImageMagick. Reverse job order between pairs and verify each output, including the image checksum.
- **Desktop** uses six guest CPUs and unchanged Chromium at 1058 × 629. With a disposable signed-out profile, reject optional cookies and visit the [uploads feed](https://www.youtube.com/@YouTube/videos). Measure from navigation to HTTP 200, at least 30 cards and three confirmed thumbnails. Record setup time, reloads and DNS warnings separately. Discard failed loads from timings and report the failures.

The live site and Linux image are external integration checks. Keep the build, replay and CPU tests runnable without either. Do not tune compilation based on site or process identity.

## Compiler changes

Use `zig build inspect-ir -- 12800000 3100041f 9a820023 54000042` to inspect a small program before writing a test. Keep the lifter independent of the Wasm backend and the optimization passes independent of the ARM64 decoder. Extend [the IR tests](src/a64/compiler/tests.zig) when adding a transformation. Also exercise the actual generated code in [the differential tests](src/a64/jit/tests.zig). Include both branch outcomes, W/X aliases, budget boundaries and faults where applicable.

The default SDK uses [proof-based IR selection](src/a64/compiler/proven.zig). Keep a local integer control with `npm run build:control` (`-Dunarm-ir=false`). Use the historical tag for an exact reference build. Run `npm run test:default` for the focused compiler and SDK tests, the generated predicate comparison, both seeded program suites and fault and resume checks. It builds both SDKs first. The preview test commands rebuild each SDK before testing its output.

```sh
npm run build
npm run build:control
npm test
npm run test:ir
npm run test:compiler-fuzz -- --traps zig-out/ir/unarm.wasm
npm run test:cpu -- -Dunarm-ir=true
npm run test:selective
npm run test:cpu -- -Dunarm-selective=true
npm run bench:policy
node examples/compare-compiler.mjs zig-out/integer-control/unarm.wasm predicates zig-out/ir/unarm.wasm
```

`test:ir` runs the focused compiler tests with exit learning enabled, the SDK tests and the normal seeded suite using the preview. The explicit trap command adds the second seeded suite. To check the default optimizer, omit the Wasm path as shown below. Each generates 8,000 programs by default, compiles on first entry and compares the full register file, remaining budget, retired count and event with the reference interpreter. The second suite also includes unallocated instruction encodings.

```sh
npm run test:compiler-fuzz
npm run test:compiler-fuzz -- --traps
node test/compiler-boundaries.mjs zig-out/unarm.wasm
```

`test:selective` runs the focused compiler suite, SDK tests, both seeded suites and [boundary checks](test/compiler-boundaries.mjs). The boundary checks sweep W/X aliases, budget and resume points, faults, all 16 conditions and prefixes around the 12-value window limit. To run a quick check with another SDK, use `node test/compiler-boundaries.mjs --smoke path/to/unarm.wasm`.

When changing [the default](src/a64/compiler/proven.zig) or [heuristic selection](src/a64/compiler/policy.zig), add direct decision tests in [compiler/tests.zig](src/a64/compiler/tests.zig) and exercise the selected and rejected cases against the interpreter. Keep decisions independent of application identity. Compare identical ELF offsets with `npm run bench:policy -- program.elf offsets.json` before running the Linux and desktop checks. A smaller module alone does not establish a speedup.

Use the reported `caseSeed` with `SEED=<caseSeed> PROGRAMS=1` for one failing case. To reproduce prior code replacements, use the original `seed` and reported `programs` count. Keep the same trap setting.

## Verify multicore translation sharing

```sh
npm run test:multicore
npm run test:cpu -- -Dunarm-selective=true -Dunarm-multicore=true
npm run build:selective
node test/multicore.mjs --control zig-out/selective/unarm.wasm
```

The [SDK test](test/multicore.mjs) alternates two ABI 7 CPU contexts, compares them with the reference interpreter, and repeats in an independent worker VM. A deliberate block-set collision moves a region guard. The test compares the consumer’s installed Wasm with a cold compilation, including every relocated operand. A guest store through a writable alias changes the executable code and then restores it. Keep the two-CPU Linux rewrite and permission tests as the concurrent check.

For diagnostics, count successful `kw_host_jit_compile` calls and byte lengths separately by flag. Bit 0 retains the warmup contract. In the multicore build, masks `0x02`, `0x04`, `0x08`, `0x10` and `0x20` mark a cache hit, a hit from a different CPU, a region, a busy bypass and a publication. A hit still requires a host install. Measure elapsed time with the standard host. Compare against both selective IR and build 422 with matched app order.

When adding an instruction or emitter optimization, account for every new code generation input in the template key. Record every new CPU-local immediate in the emitter or require it to match exactly. Preserve the deterministic collision test and the unchanged single-CPU outputs.

## Linux application runner

Use [the paired comparator](docs/linux-regression.md) to alternate kernels and workload order. For example, `npm run bench:linux -- host/js/node.ts image.erofs control.pack candidate.pack --cycles 2` collects eight pairs from each suite. Inspect the first and later Vim and shell batches separately. Use `--git-python --cycles 2` for eight additional pairs of Git and Python workloads.

Run the application suite in a disposable four-CPU guest with a trusted unkernel Node host, compatible SMP kernel pack and matching distro image. It uses Bash, coreutils, awk, grep, Vim, SQLite, gzip, Git, Python 3 and ImageMagick. The image checksum is tied to the reference distro. A mismatch fails the run. A successful invocation prints JSON after verifying all seven outputs and the final compiler counters.

```sh
npm run test:linux -- /path/to/unkernel/js/node.ts image.erofs control.pack
npm run test:linux -- /path/to/unkernel/js/node.ts image.erofs candidate.pack
npm run test:linux -- /path/to/unkernel/js/node.ts image.erofs candidate.pack --reverse
npm run test:linux -- /path/to/unkernel/js/node.ts image.erofs control.pack --reverse
```

To distinguish first use from repeated execution, add `--focus` to each invocation. This runs the same shell sorting and Vim substitution commands for three rounds in one guest. Use `--reverse` to run Vim first. Each command still checks all four outputs. Pair fresh boots, keep the first round separate and treat the two later rounds as repeated observations within that boot.

```sh
npm run test:linux -- /path/to/unkernel/js/node.ts image.erofs control.pack --focus
npm run test:linux -- /path/to/unkernel/js/node.ts image.erofs candidate.pack --focus
npm run test:linux -- /path/to/unkernel/js/node.ts image.erofs candidate.pack --focus --reverse
npm run test:linux -- /path/to/unkernel/js/node.ts image.erofs control.pack --focus --reverse
```

`ms` measures elapsed time. `cpuMs` sums user and system CPU time for the host process, including workers, and can exceed elapsed time. Workers publish JIT statistics periodically, so per-job compile deltas are approximate. The final totals are collected after shutdown. Host `compileMs` measures Wasm installation. Use `bench:policy` to measure ARM64 translation separately.

The runner only needs the guest for local computation. Run the separate live desktop check under the conditions in [Release checks](#release-checks).

## Browser checks

The optional browser smoke test uses Playwright. After `npm run build:release`, install it locally with `npm install --no-save --package-lock=false playwright`. Run `npx playwright install chromium` and `npm run test:browser`, or use `CHROME_CHANNEL=chrome npm run test:browser` with an existing Chrome installation. The test opens the offline page, runs all five examples, checks memory and reverse execution, round-trips a checkpoint, loads a local ELF, rejects malformed input and asserts zero network requests.
