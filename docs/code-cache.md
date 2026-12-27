# Reuse generated Wasm across guests

The standalone SDK can reuse a compiled `WebAssembly.Module` when two runs produce **identical Wasm bytes**. Each guest keeps its own instances, memory, imports and function table. This host cache accepts the generated Wasm after ARM64 translation. A hit avoids a host compilation. It does not replace the guest's instruction and memory checks.

No cache is created by default. You choose which engines share one store and whether any bytes leave memory.

## Try it in Node.js 24

After [installing the SDK](../README.md#install-the-sdk), save this as `repeat.mjs` and run `node repeat.mjs` twice in a private directory. The first invocation creates the file. The next precompiles the saved bytecode before running the guest.

```js
import {readFile, writeFile} from 'node:fs/promises';
import {createCodeCache, createEngine} from 'unoarm';

const load = name => readFile(new URL(import.meta.resolve('unoarm/' + name)));
const cache = createCodeCache({maxEntries: 128, maxBytes: 1024 * 1024});
const path = './sum-code.bin';
try {
  await cache.restore(await readFile(path));
} catch (error) {
  if (error.code !== 'ENOENT') throw error;
}
const engine = await createEngine(await load('engine.wasm'), {cache});
const result = engine.run(await load('examples/sum.elf'));
console.log(result.x[19], cache.stats());
await writeFile(path, await cache.snapshot(), {mode: 0o600});
```

## Control startup work

The version 1 byte snapshot is compatible with the earlier SDK. On a new store, `restore` validates every entry and compiles **at most eight modules and 64 KiB of input** by default. It considers the most recently used entries first and skips any that do not fit. For short sessions with changing code, defer compilation until a guest asks for the same bytes. For a recurring workload, prepare small batches during idle time.

```js
await cache.restore(snapshot, {maxModules: 0});  // validate now, compile on first use
const batch = await cache.warmup({maxModules: 2, maxBytes: 16 * 1024});
console.log(batch.modules, batch.bytes);
```

Both operations accept `maxModules` from 0 to 8,192 and `maxBytes` from 0 to 64 MiB. Zero for either stops precompilation. Set both to the store's capacity for the previous eager behavior. These bounds cover compilation. Copying, parsing, checksumming and validating remain proportional to snapshot size. Use a worker if the UI must remain responsive.

The SDK can retain already compiled, identical entries during a restore. A guest that reaches a deferred entry first compiles it synchronously. An outstanding warmup never overwrites that result or restores an evicted entry. Await each `warmup` before starting another. Warming entries preserves recency order.

## Persist in a browser

Copy [the optional IndexedDB helper](../examples/cache-storage.mjs) into your app. It has one slot per origin. Choose a public build identifier that changes when the engine or application changes. A different identifier is treated as an empty slot. The last completed write wins.

```js
import {createCodeCache, createEngine} from 'unoarm';
import {loadCode, saveCode, forgetCode} from './cache-storage.mjs';

const cache = createCodeCache();
const build = 'demo-v1';
await loadCode(cache, build, {maxModules: 2});
const engine = await createEngine(engineBytes, {cache});
const result = engine.run(elf);
await saveCode(cache, build);
// For a user-requested reset, call await forgetCode() and cache.clear().
```

Handle storage denial, quota limits and an invalid snapshot in your application. A rejected restore leaves the existing store intact. Continue with an empty store when persistence is unavailable. Snapshots require Web Crypto and a secure context. The in-memory cache works without storage or Web Crypto. One live cache can serve multiple engines and paused guests in the same JavaScript realm. For a separate worker or process, restore a snapshot into a new store.

## Semantics and limits

- `createCodeCache()` defaults to 512 entries and 4 MiB of Wasm bytecode. Choose 1 to 8,192 entries and 1 byte to 64 MiB. The store evicts least recently used modules until both bounds hold. Oversized modules run uncached. Host machine code, engine metadata, temporary buffers and active guest instances can use additional memory.
- `await cache.snapshot()` returns a new Uint8Array. It contains a versioned header, length-prefixed generated Wasm modules in recency order and a SHA-256 checksum. Native machine code, the original ELF, the guest memory image, register state and JIT slots are excluded. Generated code may reveal sensitive constants and addresses. Keep snapshots private.
- `await cache.restore(bytes, budget)` copies the input and checks the format, limits, checksum and Wasm modules. It replaces entries only after the entire snapshot passes. Invalid, truncated, unsupported or oversized data rejects the promise. A concurrent clear, guest lookup, successful warmup or restore prevents a pending restore from overwriting newer activity. Await restoration before starting guests.
- A short fingerprint limits the candidates to compare. Every byte must match the new translation before reuse. Changing guest instructions, compiler settings or Wasm features can result in a miss even at the same guest address. No invalidation signal from the caller is required.
- `cache.clear()` drops the store's entries. Active guest instances continue running. `cache.stats()` returns current `entries`, `bytes` and `resident` (already compiled entries). Lifetime counters include `hits` (compilation avoided), `misses` (synchronous compilation needed), `evictions` and `precompiled` (modules prepared by restore and warmup). `bypassed` and `lazyCompiles` are subsets of misses for oversized modules and first use of deferred bytes. The guest's `jit.compiled` counts successful installations, including cache hits.

Only restore trusted snapshots. The checksum detects corruption and provides no authentication. Recompiling persisted Wasm costs time and may be slower than a cold run for small or changing programs. Measure restoration, first execution and subsequent executions separately. This API applies to the standalone SDK. Full Linux kernel workers use a separate execution path.

## Compare recurring workloads

After `npm run build`, run the SDK checks and the [benchmark](../examples/measure-code-cache.mjs). With Playwright and Chromium installed, the browser check exercises three separate pages in a temporary profile. It intercepts all requests locally.

```sh
node --test test/code-cache.test.mjs
node test/code-cache-browser.mjs
node examples/measure-code-cache.mjs > comparison.json
STALE=1 node examples/measure-code-cache.mjs --baseline ../rc1/lib/index.mjs > stale.json
```

The benchmark runs the bundled sum, integer and predicate fixtures. After building the additional guest programs with `zig build`, use `--kbench` for five longer checksum-verified workloads. The optional `--baseline` path points to a trusted earlier SDK host. Only the eager arm imports it. All arms use the same SDK Wasm and guest files.

Each round starts a fresh Node process for each of five cases, rotating their order. The default five rounds balance positions. `off` runs without a cache, `cold` starts with an empty store, `eager` prepares every stored module, `bounded` uses the default budget and `lazy` defers every compilation. Every batch checks output and final architectural state against decoded execution. By default the snapshot includes 32 unrelated synthetic translations before the recurring work. Set `FILL=0` for an exact working set or `STALE=1` to put the unrelated translations last. Limits are 0–128 for `FILL`, 2–20 for `ROUNDS` and 2–10 batches per process for `REPEATS` (default 3).

The JSON report lists wall and process CPU milliseconds. `startup` adds restore and the first batch. `repeat` averages later batches within each process. `total` includes restore and every batch. SDK compilation, file I/O, process startup and result checking are outside the timed work. The paired deltas subtract the comparison arm within each round before taking the median. Negative means faster. Compare with `off` as well as `eager` to decide if persistence pays for the workload.
