<h1 align="center"><img src="docs/unarm-wordmark.svg" width="300" alt="UnARM"></h1>

<p align="center"><strong>Run ARM64 binaries in your browser with a just-in-time WebAssembly compiler.</strong></p>

<p align="center">
  <a href="#run-the-browser-demo"><b>Try the demo</b></a> ·
  <a href="#inside-unarm">How it works</a> ·
  <a href="#what-can-i-run">Compatibility</a> ·
  <a href="#install-the-sdk">CLI</a> ·
  <a href="#embed-the-engine">JavaScript SDK</a> ·
  <a href="https://github.com/yuanhao/unarm/releases/tag/v0.2.0">Releases</a>
</p>

UnARM is an open source CPU emulator for browsers and Node.js. It starts by interpreting a static ARM64 Linux executable. As the program runs, UnARM detects frequently executed paths and compiles them to WebAssembly. The interpreter and compiled code share the same registers and memory.

Try it offline with a single HTML file. The demo runs a real ARM64 program in a browser worker and compares the interpreter with the compiler on your device.

![In a browser worker the decoded interpreter runs sum.elf, then the JIT compiles hot paths to Wasm. Both use the same guest registers and memory, producing 500000500000.](docs/execution.svg)

## Run the browser demo

Download [`unarm.html`](https://github.com/yuanhao/unarm/releases/download/v0.2.0/unarm.html) from UnARM **0.2.0** and open it in desktop Chrome or Chromium with WebAssembly memory64 and table64. The engine and examples are built in.

[![UnARM comparing the decoded interpreter and Wasm JIT on the same ARM64 sum loop.](docs/engine-demo.png)](#run-the-browser-demo)

1. Choose **Run comparison**. Both the decoded interpreter and the Wasm JIT run [a three-instruction loop](examples/sum.S) that adds the integers from 1 to 1,000,000.
2. Look for `500000500000` in X19 and standard output. Both modes must exit successfully after 3,000,089 instructions. The demo also checks that the JIT installed compiled code.
3. Open **Method and samples** to inspect the six timed pairs. Each mode gets one warmup. The order alternates and each sample starts a fresh guest.

The [timer](docs/engine.md#browser-execution-demo) includes compilation during execution. It excludes worker startup, engine setup and ELF loading. This measures one integer loop on your device. For broader comparisons, use the [stock CPU benchmark](docs/compare-stock.md) or [Linux application suite](docs/linux-regression.md).

## Inside UnARM

The [interpreter](src/a64/plan.zig) decodes blocks of instructions and groups common pairs so one dispatch can run both. The [optimizing compiler](src/a64/compiler) uses the paths a program actually takes to simplify integer operations and branches. It can link neighboring blocks into larger regions.

- [Follow a compilation](docs/engine.md#inspect-a-compilation) from ARM64 instructions to the compiler's intermediate representation.
- [Explore execution tiers](docs/engine.md#choosing-an-execution-tier). The baseline compiler for short loops, earlier compilation and [reuse across CPU workers](docs/multicore-reuse.md) are opt-in.
- [Integrate the ABI 7 CPU](docs/engine.md#use-unarm-in-unkernel) with a matching kernel. For ABI 9, use the separate [source adapter](compat/abi9/README.md) with its pinned unkernel revision. The two CPU archives are incompatible.

## What can I run?

The standalone engine runs one trusted, statically linked, little-endian AArch64 Linux executable. It supports [a subset of Linux system calls](docs/linux.md#compatibility-limits) including standard input, output and reads from virtual files. You supply the arguments, environment and file contents.

Dynamic linking, shell sessions, networking and desktop apps require more OS support. To run a full Linux system, pair the CPU with a compatible kernel such as [unkernel](https://github.com/pithings/unkernel) and a Linux image.

> [!IMPORTANT]
> Use trusted binaries and replay files only. Each instance reserves 512 MiB of guest physical memory. An instruction budget cannot bound host memory or elapsed time. Use a disposable worker or process with a timeout.

## Install the SDK

With Node.js 24, download [`unarm-0.2.0.tgz`](https://github.com/yuanhao/unarm/releases/download/v0.2.0/unarm-0.2.0.tgz) into your project directory. Install the local archive and run the included CLI.

```sh
npm install --offline --ignore-scripts ./unarm-0.2.0.tgz
npx --no-install unarm
```

With no arguments the CLI prints `500000500000`. Pass a path and arguments to run [your own executable](docs/sdk.md#run-your-own-program). Coming from UnoARM? See the [migration notes](CHANGELOG.md#migrating-from-unoarm).

## Embed the engine

Run a [C program linked with musl](examples/linux-filter.c) that reads a label, a virtual file and standard input. Save this as `demo.mjs` in the project where you installed the SDK and run `node demo.mjs`.

```js
import {readFile} from 'node:fs/promises';
import {createEngine} from 'unarm';

const read = id => readFile(new URL(import.meta.resolve(id)));
const engine = await createEngine(await read('unarm/engine.wasm'));
const filter = await read('unarm/examples/linux-filter.elf');
const result = engine.run(filter, {
  argv: ['filter', '/data/header.txt'],
  env: {LABEL: 'Inventory'},
  files: {'/data/header.txt': 'Item,quantity\n'},
  stdin: 'Pears,4\nApples,2\n',
});
if (result.exitCode === null) throw new Error('Instruction budget exhausted');
if (result.exitCode !== 0) throw new Error(new TextDecoder().decode(result.stderr));
console.log(new TextDecoder().decode(result.stdout));
```

```text
Inventory
Item,quantity
Pears,4
Apples,2
```

The [JavaScript and TypeScript SDK](docs/sdk.md) also supports single stepping and [browser workers](docs/sdk.md#browser-workers). To reuse generated Wasm across sessions, opt in to the [code cache](docs/code-cache.md). The SDK writes nothing to storage by default.

## Try the debugger

To see exactly what a program did, open **Debugger** in the demo and select **Countdown**. Click the first `strb` and choose **Run**. Use **Step** to watch the program write the digit `5` to memory, then **Back** to replay up to the write.

[Inspect registers, save a replay or open your own ELF](docs/debugger.md).

## Build from source

From a checkout with Node.js 24, Zig 0.16.0 and a POSIX shell, run

```sh
npm run build
npm start
```

Open [the local demo](http://127.0.0.1:8024/). To build the offline file, run `npm run offline` after building and open `dist/unarm.html`. For a local SDK archive, run `npm run build:release` followed by `npm pack`.

[Verify a release](docs/release.md) · [Contribute](CONTRIBUTING.md) · [Report a security concern](SECURITY.md) · [Changelog](CHANGELOG.md)

## Origins and license

UnARM derives from **kwemu**, the userspace ARM64 CPU in [unkernel](https://github.com/pithings/unkernel) by Pooya Parsa and contributors. It retains the upstream decoder, interpreter, memory model and Wasm runtime. This project develops the optimizing compiler, execution policies, standalone SDK and replay debugger.

[Provenance](NOTICE.md) · [GPL-2.0-or-later](LICENSE) · [Retained MIT notices](LICENSE-MIT)
