<div align="center">

# UnoARM

**Run ARM64 code in your browser. Step forward. Rewind a store.**

[Try the debugger](#build-from-source) · [Run a Linux CLI](docs/linux.md) · [Embed the SDK](#embed-the-engine) · [Explore the compiler](docs/engine.md)

</div>

UnoARM is an ARM64 CPU emulator and WebAssembly compiler for browsers and Node.js. Its standalone runner accepts small, trusted, **statically linked ARM64 Linux executables**. You can debug them offline without booting Linux or sending code to a server.

[![UnoARM paused after STRB writes the character 5 to the stack. The next instruction is SUBS, X1 has advanced and memory at SP starts with 35.](docs/countdown.png)](docs/debugger.md)

*Five instructions in. The first byte at SP is now `35` in hex, the ASCII character `5`. Choose **Back** and watch it return to `00`.*

## Build from source

Use Node.js 24, Zig 0.16.0 and a POSIX shell. For the debugger, use desktop Chrome with WebAssembly memory64 and table64.

```sh
npm run build
npm start
```

Open [localhost on port 8024](http://127.0.0.1:8024/). In **Countdown**, click the first `strb` to set a breakpoint. Choose **Run**, then **Step** to reach the state above. Choose **Back** to undo the store. Clear the breakpoint and run to the end. You should see `54321` after 33 instructions.

**Offline** · Run `npm run offline` after building, then open `dist/unoarm.html` directly. If you have the [private bundle](docs/release.md), open its `unoarm.html` without installing any tools.

## What can I run?

| I want to… | Start here |
| --- | --- |
| Inspect instructions, registers, flags and memory | [Set breakpoints and replay execution](docs/debugger.md) |
| Pass stdin, environment variables and virtual files to a C program | [Run a static musl executable](docs/linux.md) |
| Run a program inside my app | [Use the JavaScript and TypeScript SDK](docs/sdk.md) |
| See which ARM64 sequences become Wasm | [Follow a compiler example](docs/engine.md#inspect-a-compilation) |
| Supply the CPU for a Linux system | [Integrate ABI 7](docs/engine.md#use-unoarm-in-unkernel) or [build the ABI 9 adapter](compat/abi9/README.md) |

The standalone runner supports one little-endian AArch64 ELF and a [subset of Linux system calls](docs/linux.md#compatibility-limits). Dynamic linking, a general shell environment, network access and desktop apps require more OS support. For a full Linux system, pair the CPU with a compatible kernel such as [unkernel](https://github.com/pithings/unkernel).

> [!IMPORTANT]
> Use trusted inputs only. The runner reserves 512 MiB of guest physical memory per instance. Instruction limits alone cannot bound host memory or elapsed time. Run guests in a disposable worker or process with a timeout.

## Install the SDK

This is a **private preview**. Use the SDK tarball from the bundle or create it in the checkout.

```sh
npm run build:release
npm pack
```

From your Node.js project, install the local package. The CLI with no arguments runs the [assembly sum](examples/sum.S) and prints `500000500000`.

```sh
npm install /path/to/unoarm-0.2.0-rc.2.tgz
npx --no-install unoarm
```

Pass a file and arguments to run your own executable. [Build a small guest with Zig](docs/sdk.md#run-your-own-program).

## Embed the engine

Save this as `demo.mjs` in the consuming project and run `node demo.mjs`.

```js
import {readFile} from 'node:fs/promises';
import {createEngine} from 'unoarm';

const read = id => readFile(new URL(import.meta.resolve(id)));
const engine = await createEngine(await read('unoarm/engine.wasm'));
const guest = engine.load(await read('unoarm/examples/sum.elf'));

console.log(guest.step(2).x[20]);                  // 1000000n
console.log(guest.step(4_000_000).exitCode);       // 0
console.log(new TextDecoder().decode(guest.output().stdout)); // 500000500000
```

For the web, [run the engine in a module worker](docs/sdk.md#browser-workers). To reuse generated Wasm across sessions, opt in to the [code cache](docs/code-cache.md). The SDK writes nothing to storage by default.

## Inside UnoARM

The decoded interpreter groups common instructions while code warms up. The [optimizing compiler](src/a64/compiler) proves when it can simplify integer operations and branches. A separate [baseline compiler](src/a64/compiler/baseline.zig) can emit short loops directly. Earlier compilation and sharing between CPU workers are opt-in.

- [Understand the execution tiers](docs/engine.md#choosing-an-execution-tier) and [cross-CPU reuse](docs/multicore-reuse.md).
- [Compare the CPU with upstream](docs/compare-stock.md) using the same ARM64 programs and instruction counts.
- [Contribute a change](CONTRIBUTING.md) or [verify a private build](docs/release.md) with QEMU and the offline browser tests.

UnoARM derives from **kwemu**, the CPU in [unkernel](https://github.com/pithings/unkernel). It retains the upstream decoder, interpreter, memory model and Wasm runtime. UnoARM develops the compiler, execution policies, standalone SDK and replay debugger here. See [provenance](NOTICE.md), [GPL-2.0-or-later](LICENSE) and [retained MIT notices](LICENSE-MIT).
