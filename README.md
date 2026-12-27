<div align="center">

# UnARM

**Run ARM64 code in your browser. Step forward. Rewind a store.**

[Try the debugger](#try-the-debugger) · [Run a Linux CLI](docs/linux.md) · [Embed the SDK](#embed-the-engine) · [Release notes](CHANGELOG.md)

</div>

UnARM is an ARM64 CPU emulator and WebAssembly compiler for browsers and Node.js. Its standalone runner accepts small, trusted, **statically linked ARM64 Linux executables**. You can debug them offline without booting Linux or sending code to a server.

[![UnARM paused after STRB writes the character 5 to the stack. The next instruction is SUBS, X1 has advanced and memory at SP starts with 35.](docs/countdown.png)](docs/debugger.md)

*Five instructions in. The first byte at SP is now `35` in hex, the ASCII character `5`. Choose **Back** and watch it return to `00`.*

## Try the debugger

Open the **0.2.0-rc.4** copy of `unarm.html` in desktop Chrome or Chromium. Use the file from your preview bundle. If the matching version is missing from [Releases](https://github.com/yuanhao/unarm/releases), [build from source](#build-from-source). The standalone HTML includes the CPU, five examples and license notices. It works offline.

1. In **Countdown**, click the first `strb` on line five. Choose **Run**. Execution stops before the store, after four instructions. The first memory byte at `sp` is `00`.
2. Choose **Step**. The first byte becomes `35`, the hexadecimal code for the character `5`. The console is still empty.
3. Choose **Back**. The byte returns to `00`. Choose **Clear 1 stop** and **Save replay** to download `unarm-4.json`.
4. Choose **Run**. After 33 instructions the console shows `54321`. Choose **Restore** and open your saved file. **Replay verified** takes you back to instruction four.

Use your own replay with the same executable and inputs. See [how replay works](docs/debugger.md).

## Build from source

Use Node.js 24, Zig 0.16.0 and a POSIX shell. For the debugger, use desktop Chrome with WebAssembly memory64 and table64.

```sh
npm run build
npm start
```

Open [localhost on port 8024](http://127.0.0.1:8024/) and [try the walkthrough](#try-the-debugger). To build the offline file, run `npm run offline` after building and open `dist/unarm.html` directly.

## What can I run?

| I want to… | Start here |
| --- | --- |
| Inspect instructions, registers, flags and memory | [Set breakpoints and replay execution](docs/debugger.md) |
| Pass stdin, environment variables and virtual files to a C program | [Run a static musl executable](docs/linux.md) |
| Run a program inside my app | [Use the JavaScript and TypeScript SDK](docs/sdk.md) |
| See which ARM64 sequences become Wasm | [Follow a compiler example](docs/engine.md#inspect-a-compilation) |
| Supply the CPU for a Linux system | [Integrate ABI 7](docs/engine.md#use-unarm-in-unkernel) or [build the ABI 9 adapter](compat/abi9/README.md) |

The standalone runner supports one little-endian AArch64 ELF and a [subset of Linux system calls](docs/linux.md#compatibility-limits). Dynamic linking, a general shell environment, network access and desktop apps require more OS support. For a full Linux system, pair the CPU with a compatible kernel such as [unkernel](https://github.com/pithings/unkernel).

> [!IMPORTANT]
> Use trusted inputs only. The runner reserves 512 MiB of guest physical memory per instance. Instruction limits alone cannot bound host memory or elapsed time. Run guests in a disposable worker or process with a timeout.

## Install the SDK

With Node.js 24, install the local **developer preview** tarball from the bundle. You can skip the build and pack commands if you already have the tarball. No registry package is required. If you used an earlier build, see [migration notes](CHANGELOG.md#migrating-from-unoarm).

```sh
npm run build:release
npm pack
```

From your Node.js project, install the local package. The CLI with no arguments runs the [assembly sum](examples/sum.S) and prints `500000500000`.

```sh
npm install /path/to/unarm-0.2.0-rc.4.tgz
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

## Inside UnARM

The decoded interpreter groups common instructions while code warms up. The [optimizing compiler](src/a64/compiler) proves when it can simplify integer operations and branches. A separate [baseline compiler](src/a64/compiler/baseline.zig) can emit short loops directly. Earlier compilation and sharing between CPU workers are opt-in.

- [Understand the execution tiers](docs/engine.md#choosing-an-execution-tier) and [cross-CPU reuse](docs/multicore-reuse.md).
- [Compare the CPU with upstream](docs/compare-stock.md) using the same ARM64 programs and instruction counts.
- [Contribute a change](CONTRIBUTING.md), [report a security concern](SECURITY.md) or [verify a build](docs/release.md) with QEMU and the offline browser tests.

UnARM derives from **kwemu**, the CPU in [unkernel](https://github.com/pithings/unkernel). It retains the upstream decoder, interpreter, memory model and Wasm runtime. UnARM develops the compiler, execution policies, standalone SDK and replay debugger here. See [provenance](NOTICE.md), [GPL-2.0-or-later](LICENSE) and [retained MIT notices](LICENSE-MIT).
