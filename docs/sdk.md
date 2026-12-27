# Embed the ARM64 engine

[Install](../README.md#install-the-sdk) · [Node.js](#run-from-nodejs) · [Browser](#browser-workers) · [API](#api-reference) · [File and stdin examples](linux.md)

Start with the [local browser demo](../README.md#run-the-browser-demo) to see the decoded interpreter and Wasm JIT execute the same binary. Use a [browser worker](#browser-workers) in a web application. The Node example below checks the same sum and also shows how to pause a guest.

## Run from Node.js

[Install the SDK](../README.md#install-the-sdk). Save the following as `demo.mjs` and run `node demo.mjs`. The two setup instructions load a 64-bit register in halves. After the second instruction, X20 holds the upper limit for the sum.

```js
import {readFile} from 'node:fs/promises';
import {createEngine} from 'unarm';

const read = id => readFile(new URL(import.meta.resolve(id)));
const engine = await createEngine(await read('unarm/engine.wasm'));
const guest = engine.load(await read('unarm/examples/sum.elf'), {argv: ['sum']});
const paused = guest.step(2);
console.log(paused.x[20]); // 1000000n
const finished = guest.step(4_000_000);
console.log(finished.exitCode); // 0
console.log(new TextDecoder().decode(guest.output().stdout));
```

Use `unarm/selective.wasm` to try the broader selective policy with the same API. For breakpoints and reverse execution, import `createDebugger` from `unarm/debugger`. The [debugger guide](debugger.md) includes a complete example.

To reuse generated Wasm modules across guests, pass an explicit [code cache](code-cache.md) to `createEngine`. You can save the bytecode yourself and precompile it in another session. By default guests use separate JITs and write nothing to storage.

## Browser workers

In a browser, pass an ArrayBuffer from `fetch` to `createEngine` and a Uint8Array to `load`. Use a worker to keep the page responsive. [The example worker](../examples/worker.mjs) shows how to start a guest and send snapshots back to the page.

For a minimal example, serve the unmodified `lib/` and `zig-out/` directories alongside a module worker named `sum-worker.mjs`. Use a web server that serves `.mjs` files as JavaScript. The repository’s development server only serves its own example files.

```js
import {createEngine} from './lib/index.mjs';

async function read(path) {
  const response = await fetch(new URL(path, import.meta.url));
  if (!response.ok) throw new Error(path + ' returned ' + response.status);
  return new Uint8Array(await response.arrayBuffer());
}

const engine = await createEngine(await read('./zig-out/unarm.wasm'));
const result = engine.run(await read('./zig-out/sum.elf'));
postMessage({exitCode: result.exitCode, text: new TextDecoder().decode(result.stdout)});
```

In a script on the same origin, start the worker and listen for the answer.

```js
const worker = new Worker('./sum-worker.mjs', {type: 'module'});
worker.onmessage = ({data}) => {
  console.log(data.exitCode, data.text);
  worker.terminate();
};
worker.onerror = event => {
  console.error(event.message);
  worker.terminate();
};
```

## API reference

| Operation | Behavior |
|---|---|
| `createEngine(bytesOrModule, {cache}?)` | Compiles the SDK engine once. The result can create several independent guests. |
| `createCodeCache({maxEntries, maxBytes}?)` | Creates a bounded in-memory cache of generated Wasm modules. Storage is opt-in. |
| `engine.load(elf, options)` | Creates a fresh Wasm instance and maps a static little-endian AArch64 ELF. Pass the entire argument list including argv[0]. |
| `guest.step(n)` | Advances by up to n retired instructions, default one. A null exit code means execution can resume. |
| `guest.runUntil(n, pcs)` | Stop before any of up to 256 aligned PCs or when the instruction budget runs out. |
| `guest.readMemory(address, length)` | Copy up to 1 MiB from readable guest memory. |
| `guest.state()` | Returns a snapshot of x0–x30, SP, PC, NZCV, instruction and syscall counts, exit status and JIT counters. Registers and instruction counts use BigInt. |
| `guest.output()` | Returns copies of stdout and stderr as Uint8Array values. |
| `engine.run(elf, options)` | Runs once with a default budget of 100 million instructions and returns state plus output. A null exit code means the budget ran out. The result has no resumable handle. Start with `load` when you need to continue execution. |

The [type definitions](../lib/index.d.mts) describe all options. Choose `mode` from `jit`, `decoded` or `reference`. With `chain: true`, the JIT can transfer directly between compiled modules on hosts that support Wasm tail calls. Check `state.jit.chaining` for availability. Chaining is opt-in. The output cap defaults to 1 MiB across both streams. Exceeding it stops the guest and raises an error. When JIT compilation fails, inspect the failure count and compare with decoded mode.

## Run your own program

```sh
zig cc -target aarch64-linux-musl -static -O2 test/guest/a64/hello.c -o zig-out/hello.elf
node examples/run.mjs zig-out/hello.elf hello "two words"
```

This guest deliberately exits with status 42. The command-line runner propagates the guest status and uses 124 when its instruction budget runs out.

**Scope and limits.** This is an experimental ARMv8-A userspace CPU with a small syscall implementation for static programs. It has no dynamic linker, complete Linux environment, real filesystem, network or multi-process browser. The embedded host uses a 48 MiB input area and reserves 512 MiB of guest physical memory per instance. Use small trusted programs. Instruction and output limits do not bound host memory, time spent in a syscall or total wall time. Use a disposable worker or process with an independent timeout. Keep untrusted binaries out of this development runner.
