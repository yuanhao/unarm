# Reuse generated Wasm across guests

The standalone SDK can reuse a compiled `WebAssembly.Module` when two runs produce **identical Wasm bytes**. This can save host compilation work in repeated runs. Each guest still has its own instances, memory, imports and function table. The ARM64 translator still checks and emits the guest code. A cache hit skips the next host compilation.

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

In a browser worker, pass Uint8Array snapshots to your own storage layer. Snapshot creation and restoration use Web Crypto and need a secure context. The in-memory cache works without storage or Web Crypto. One live cache can serve multiple engines and paused guests in the same JavaScript realm. For a separate worker or process, restore a snapshot into a new store.

## Semantics and limits

- `createCodeCache()` defaults to 512 entries and 4 MiB of Wasm bytecode. Choose 1 to 8,192 entries and 1 byte to 64 MiB. The store evicts least recently used modules until both bounds hold. Oversized modules run uncached. Host machine code, engine metadata, temporary buffers and active guest instances can use additional memory.
- `await cache.snapshot()` returns a new Uint8Array. It contains a versioned header, length-prefixed generated Wasm modules in recency order and a SHA-256 checksum. Native machine code, the original ELF, the guest memory image, register state and JIT slots are excluded. Generated code may reveal sensitive constants and addresses. Keep snapshots private.
- `await cache.restore(bytes)` copies the input, checks the framing, limits and checksum, then compiles the modules with the current host. It replaces the entries only after the entire snapshot passes. Invalid, truncated, unsupported or oversized data rejects the promise. A concurrent clear, another successful restore or a guest cache lookup prevents a pending restore from overwriting newer activity. Await restoration before starting guests.
- Entries are candidates by size. Every byte must match the new translation before reuse. Changing guest instructions, compiler settings or Wasm features can result in a miss even at the same guest address. No invalidation signal from the caller is required.
- `cache.clear()` drops the store's entries. Active guest instances continue running. `cache.stats()` returns current `entries` and `bytes` plus cumulative `hits`, `misses`, `evictions`, `bypassed` (oversized misses) and `precompiled` (modules loaded by successful restores). The guest's `jit.compiled` counts successful installations, including cache hits.

Only restore trusted snapshots. The checksum detects corruption and provides no authentication. Recompiling persisted Wasm costs time and may be slower than a cold run for small or changing programs. Measure restoration, first execution and subsequent executions separately. This API applies to the standalone SDK. Full Linux kernel workers use a separate execution path.

Run `node --test test/code-cache.test.mjs` after `npm run build` to check a fresh-process restore, guest isolation, changed code at the same address, eviction, size limits and malformed data.
