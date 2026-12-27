# Running static ARM64 Linux programs in UnoARM

The standalone SDK runs a single trusted, statically linked little-endian AArch64 executable. It builds a Linux-style initial stack, translates the program's instructions and handles a subset of system calls. A browser worker and Node use the same Wasm module. There is no Linux image to download for this example.

## Try a real musl program

From the checkout, with Zig 0.16.0 and Node 24, run

```sh
npm run build
node examples/linux-run.mjs
node --test test/linux-sdk.test.mjs
```

[linux-filter.c](../examples/linux-filter.c) uses `getenv`, `fopen`, `fread`, and `fwrite`. It copies a virtual header file and standard input to standard output. [linux-run.mjs](../examples/linux-run.mjs) supplies the following data.

```js
const result = engine.run(filterElf, {
  argv: ['filter', '/data/header.txt'],
  files: {'/data/header.txt': 'Item,quantity\n'},
  env: {LABEL: 'Inventory'},
  stdin: 'Pears,4\nApples,2\n',
});
if (result.exitCode === null) throw new Error('Instruction budget exhausted');
if (result.exitCode !== 0) throw new Error(new TextDecoder().decode(result.stderr));
console.log(new TextDecoder().decode(result.stdout));
```

The program prints

```text
Inventory
Item,quantity
Pears,4
Apples,2
```

To build your own guest, use a command such as `zig cc -target aarch64-linux-musl -static -O2 -s program.c -o program.elf`. Pass the bytes of that ELF to `engine.load` for interactive execution or `engine.run` for a single budget. Supply both the engine and program bytes yourself. The guest has no API to fetch them.

## Input and isolation

| Option | Behavior |
| --- | --- |
| `argv` | Complete argument list, including the executable name. Defaults to `['guest']`. |
| `stdin` | A UTF-8 string or `Uint8Array`. The finite byte stream ends at EOF. Defaults to empty. |
| `env` | A record of string keys and values. Omission supplies `HOME=/`, `PATH=/bin`, and `TERM=dumb`. An explicit record replaces all defaults. Use `{}` for no environment. |
| `files` | A record from absolute guest paths to UTF-8 strings or `Uint8Array` contents. Each open gets an independent offset. |
| `deterministic` | Set to `true` for a virtual `clock_gettime` that advances 10 ns per retired instruction. By default the guest uses the host's monotonic clock. |
| `maxOutput` | Combined stdout and stderr byte cap. Defaults to 1 MiB. Exceeding it raises an error and stops the guest. |

Inputs are copied when the guest loads. Guest files are read-only and local to that guest. A path such as `/data/header.txt` names the supplied bytes only. The runner never looks up an OS file, inherits a host environment variable or waits for interactive host input. The working directory is `/`. Guest programs may use `data/header.txt` or `./data/header.txt` to open the same file. Directory traversal, symlinks, directory handles and directory enumeration are unsupported.

Use at most 64 files and 32 simultaneously open regular-file descriptors. Each supplied file name must be an absolute path shorter than 4,096 UTF-8 bytes with no empty, `.` or `..` component. Argument strings, environment strings and paths cannot contain NUL bytes. Environment names must be nonempty and cannot contain `=`. The combined argument and environment count is limited to 1,024 entries. Encoded arguments and explicit environment strings including terminators share a 1 MiB cap. The ELF, arguments, explicit environment, stdin, file names and file contents together fit in a 48 MiB buffer.

## Inspect a paused program

```js
const guest = engine.load(filterElf, {deterministic: true});
const {pc} = guest.state();
const bytes = guest.readMemory(pc, 4);
const stopped = guest.runUntil(1000, [pc + 4n]);
```

`readMemory(address, length)` copies up to 1 MiB from a readable guest virtual range. It accepts a bigint address below 2⁴⁸, rejects unreadable or unmapped pages with `RangeError`, and returns zeros for reserved readable pages that have no physical frame yet. It leaves the page tables, counters and guest data unchanged. The returned array is independent of later execution. Memory remains inspectable after normal exit.

`runUntil(budget, breakpoints)` accepts a positive integer instruction budget and up to 256 aligned bigint PCs. It stops before the instruction at a matching PC, including the initial PC. Use `step()` once to advance past a current breakpoint. An empty list follows the regular fast step path. A nonempty list checks every instruction in Wasm and is intended for debugging. Inspect the returned PC, instruction count and exit code to determine why execution stopped.

## Compatibility limits

[linux-probe.c](../examples/linux-probe.c) checks stat metadata, access modes, descriptor lifetimes, positioning and guest page permissions. The file layer handles read-only `openat`, `faccessat`, `getcwd`, `close`, `read`, `readv`, `pread64`, `lseek`, `fstat` and `newfstatat` for the supported inputs. Regular files have fixed read-only mode, stable per-guest inode numbers and zero timestamps. Output uses `write` and `writev` on stdout and stderr.

A static executable may still require unsupported Linux facilities. The runner lacks a dynamic loader, writable filesystem, file-backed mmap, threads, subprocesses, sockets and a real terminal. Some system calls are stubs. For full Linux applications, use the separate kernel integration. Treat this development runner as suitable for trusted programs only. Run it in a disposable worker or process with an independent timeout. Keep secrets out of guest inputs and shared examples.
