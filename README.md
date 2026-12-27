<div align="center">

# UnARM

**A high-performance ARM64 execution engine built for the Web.**

[Run the browser demo](#run-the-browser-demo) · [Embed the SDK](#embed-the-engine) · [Explore the compiler](docs/engine.md) · [Release notes](CHANGELOG.md)

</div>

UnARM runs ARM64 machine code locally in a browser worker. It interprets instructions while a program starts, then compiles hot paths to WebAssembly. You can embed the engine in a web app or run the same program in Node.js 24.

## Run the browser demo

Open the **0.2.0** copy of `unarm.html` in desktop Chrome or Chromium with WebAssembly memory64 and table64. Use the file from your release bundle. If the matching download is unavailable in [Releases](https://github.com/yuanhao/unarm/releases), [build from source](#build-from-source). The file works offline.

1. Choose **Run comparison**. UnARM runs the same [ARM64 Linux binary](examples/sum.S) with its decoded interpreter and its Wasm JIT.
2. Check the output. Adding the integers from 1 to 1,000,000 produces `500000500000`. Both modes must execute 3,000,089 guest instructions and exit successfully.
3. Open **Method and samples**. Compare the median time per mode, then choose **Run again** to see how much the result varies on your machine.

[![UnARM browser demo with the sum.elf loop, a Run comparison button and timing rows for the decoded interpreter and Wasm JIT.](docs/engine-demo.png)](docs/engine.md#browser-execution-demo)

Each mode gets one warmup and six timed runs. The timer includes JIT work inside the guest execution call. It excludes worker startup, engine setup and ELF loading. This is a small integer loop. Use [application comparisons](docs/linux-regression.md) to evaluate a kernel integration.

## Build from source

Use Node.js 24, Zig 0.16.0 and a POSIX shell. For the browser demo, use desktop Chrome with WebAssembly memory64 and table64.

```sh
npm run build
npm start
```

Open [localhost on port 8024](http://127.0.0.1:8024/) and [run the comparison](#run-the-browser-demo). To build the offline file, run `npm run offline` after building and open `dist/unarm.html` directly.

## What can I run?

| I want to… | Start here |
| --- | --- |
| Pass stdin, environment variables and virtual files to a C program | [Run a static musl executable](docs/linux.md) |
| Run a program inside my app | [Use the JavaScript and TypeScript SDK](docs/sdk.md) |
| See which ARM64 sequences become Wasm | [Follow a compiler example](docs/engine.md#inspect-a-compilation) |
| Supply the CPU for a Linux system | [Integrate ABI 7](docs/engine.md#use-unarm-in-unkernel) or [build the ABI 9 adapter](compat/abi9/README.md) |
| Inspect instructions, registers, flags and memory | [Set breakpoints and replay execution](docs/debugger.md) |

The standalone runner supports one little-endian AArch64 ELF and a [subset of Linux system calls](docs/linux.md#compatibility-limits). Dynamic linking, a general shell environment, network access and desktop apps require more OS support. For a full Linux system, pair the CPU with a compatible kernel such as [unkernel](https://github.com/pithings/unkernel).

> [!IMPORTANT]
> Use trusted inputs only. The runner reserves 512 MiB of guest physical memory per instance. Instruction limits alone cannot bound host memory or elapsed time. Run guests in a disposable worker or process with a timeout.

## Install the SDK

With Node.js 24, install the local SDK tarball from the bundle. You can skip the build and pack commands if you already have the tarball. No registry package is required. If you used an earlier build, see [migration notes](CHANGELOG.md#migrating-from-unoarm).

```sh
npm run build:release
npm pack
```

From your Node.js project, install the local package. The CLI with no arguments runs the [assembly sum](examples/sum.S) and prints `500000500000`.

```sh
npm install --offline --ignore-scripts /path/to/unarm-0.2.0.tgz
npx --no-install unarm
```

Pass a file and arguments to run your own executable. [Build a small guest with Zig](docs/sdk.md#run-your-own-program).

## Embed the engine

Save this as `demo.mjs` in the consuming project and run `node demo.mjs`.

```js
import {readFile} from 'node:fs/promises';
import {createEngine} from 'unarm';

const read = id => readFile(new URL(import.meta.resolve(id)));
const engine = await createEngine(await read('unarm/engine.wasm'));
const guest = engine.load(await read('unarm/examples/sum.elf'));

console.log(guest.step(2).x[20]);                  // 1000000n
console.log(guest.step(4_000_000).exitCode);       // 0
console.log(new TextDecoder().decode(guest.output().stdout)); // 500000500000
```

For the web, [run the engine in a module worker](docs/sdk.md#browser-workers). To reuse generated Wasm across sessions, opt in to the [code cache](docs/code-cache.md). The SDK writes nothing to storage by default.

## Try the debugger

Choose **Debugger** in the top navigation to inspect a program, set a breakpoint or restore a replay. Start with the [Countdown walkthrough](docs/debugger.md#watch-a-loop-write-to-memory). Choose **Engine demo** to return to the timing comparison. Changing views starts a new session.

## Inside UnARM

The decoded interpreter groups common instructions while code warms up. The [optimizing compiler](src/a64/compiler) proves when it can simplify integer operations and branches. A separate [baseline compiler](src/a64/compiler/baseline.zig) can emit short loops directly. Earlier compilation and sharing between CPU workers are opt-in.

- [Understand the execution tiers](docs/engine.md#choosing-an-execution-tier) and [cross-CPU reuse](docs/multicore-reuse.md).
- [Compare the CPU with upstream](docs/compare-stock.md) using the same ARM64 programs and instruction counts.
- [Contribute a change](CONTRIBUTING.md), [report a security concern](SECURITY.md) or [verify a build](docs/release.md) with QEMU and the offline browser tests.

UnARM derives from **kwemu**, the CPU in [unkernel](https://github.com/pithings/unkernel). It retains the upstream decoder, interpreter, memory model and Wasm runtime. UnARM develops the compiler, execution policies, standalone SDK and replay debugger here. See [provenance](NOTICE.md), [GPL-2.0-or-later](LICENSE) and [retained MIT notices](LICENSE-MIT).
