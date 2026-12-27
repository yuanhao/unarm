# Debug an ARM64 program

[Build the debugger locally](../README.md#build-from-source), run `npm start` and open [the local page](http://127.0.0.1:8024/) in desktop Chrome. For an offline session, open `dist/unarm.html` directly. Choose **Debugger** in the top navigation. Both versions use a browser worker. The standalone file needs no server, account, extension or Linux image.

## Watch a loop write to memory

1. Select **Countdown**. The green line marks the next instruction. Click the first `strb` to set a breakpoint.
2. Choose **Run**. Execution stops before the store. Register X3 holds `0x35`, the character **5**. The memory panel follows SP.
3. Choose **Step**. The first byte becomes `35` and X1 advances. Choose **Back** to undo the store.
4. Choose **Clear 1 stop**, then **Run**. The program writes `54321` and exits after 33 instructions. Drag the timeline to any previously reached instruction to replay the prefix.
5. Choose **Save replay**. Restart the guest and choose **Restore** to verify the checkpoint. Switch to the reference interpreter to compare the same program in another engine.

![Countdown paused after the store. The first byte at SP is 35 in hexadecimal.](countdown.png)

**Step** and **Back** use the right and left arrow keys. Press **R** to restart. Space runs or pauses when focus is outside a control. Restart keeps breakpoints. Switching programs or execution engines clears them. The toolbar's **Hex** button toggles unsigned register values between hex and decimal. The flags show Negative, Zero, Carry and Overflow.

Try **Sum to a million** with **Wasm JIT** and inspect X19. **Branch flags** and **Integer optimizer** exercise conditional operations and integer chains. **Linux file filter** uses the C library to read an environment variable, a virtual file and standard input.

## Bring a program

Use **Open ELF** for a small, trusted, statically linked little-endian AArch64 Linux executable. [Build an example with Zig](linux.md). The debugger reads local file bytes in the tab and passes them to a worker. It has no upload endpoint or analytics. The display decoder recognizes common integer, load/store and branch encodings. Unrecognized words display as `.inst`. The CPU decodes the original bytes independently.

Inspect memory at **pc**, **sp**, **x0** through **x30** or a hex address such as `0x1010120`. The view reads up to six eight-byte rows and stops at an unreadable range. The page caps each session at 10 million instructions and 64 KiB of output. Restart or rewind to run again. These limits do not protect against hostile input. Use trusted binaries and replay files only.

## Embed the debugger

Install the [SDK](../README.md#install-the-sdk). A Node 24 example follows.

```js
import {readFile} from 'node:fs/promises';
import {createEngine} from 'unarm';
import {createDebugger} from 'unarm/debugger';

const read = id => readFile(new URL(import.meta.resolve(id)));
const engine = await createEngine(await read('unarm/engine.wasm'));
const d = createDebugger(engine, await read('unarm/examples/countdown.elf'));
const store = d.state().pc + 16n;
d.setBreakpoint(store);
d.resume();
d.step();
const saved = await d.save();
console.log(d.readMemory(d.state().sp, 1)[0]); // 53
d.back();
console.log(d.readMemory(d.state().sp, 1)[0]); // 0
await d.restore(saved);
d.setBreakpoint(store, false);
d.resume();
console.log(new TextDecoder().decode(d.output().stdout));
```

| Call | Effect |
| --- | --- |
| `createDebugger(engine, elf, options)` | Copies the executable and [launch inputs](linux.md). Defaults to decoded execution. Forces deterministic guest time. |
| `setBreakpoint(pc, enabled = true)` | Adds or removes an aligned BigInt PC. Up to 256 stops. `breakpoints()` returns a copy. |
| `resume(budget = 1_000_000)` | Stops before a breakpoint, at exit or on budget exhaustion. Resuming a breakpoint executes the stopped instruction once before checking again. |
| `step(n = 1)` | Executes up to n instructions ignoring breakpoints. |
| `back(n = 1)` | Repeats execution from the beginning up to the earlier instruction, stopping at zero. |
| `seek(index)` | Advances or rewinds to a nonnegative BigInt instruction count. Stops at exit if it comes first. |
| `restart()` | Creates a fresh guest from the copied launch. |
| `save()` | Resolves to a JSON-compatible checkpoint for the current instruction. |
| `restore(record, limit = 10_000_000)` | Checks the supplied inputs, replays in a separate guest, and replaces the session only after verification. |

State inspection, output and memory reads use the [guest API](../README.md#embed-the-engine). Reverse execution costs time proportional to the replayed prefix. A checkpoint is a recipe for re-execution and verification. It contains a version, an instruction count and two SHA-256 digests. The first covers the ELF, argv, ordered environment, stdin, ordered file inputs and output cap. The second covers integer registers, SP, PC, NZCV, instruction and syscall counts, exit status, stdout and stderr. It excludes vector registers, the full contents of guest RAM and JIT counters. Replay requires the same inputs and compatible engine semantics. It uses Web Crypto, available on HTTPS and localhost and in Chrome's offline worker.

The hashes are consistency checks. They do not authenticate the author or anonymize predictable inputs. Keep checkpoints private if they describe sensitive data. This debugger covers one deterministic userspace guest. It cannot rewind a live browser, a network session or another process.
