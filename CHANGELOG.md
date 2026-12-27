# UnARM release notes

## 0.2.0-rc.4 · Developer preview

Run a trusted static ARM64 Linux executable in a desktop browser or Node.js 24. Try [rewinding a store](README.md#try-the-debugger), then [embed the engine](docs/sdk.md) in a project.

### Changes since RC3

- ABI 7 shared-memory builds now specialize 64 common ARM64 instruction pairs. Extra reuse of register inputs and checked addresses across blocks is opt-in with `-Dunarm-region-reuse=true`. These changes address the Git and Python regressions in the Linux integration. The standalone SDK retains its 36-pair policy.
- [Linux comparisons](docs/linux-regression.md) support `--git-python` to repeat both workloads in alternating kernel order. The release checks also exercise the shared-memory compiler.
- [The debugger walkthrough](README.md#try-the-debugger) now shows how to save a checkpoint, finish a program and verify the replay.

### Changes since 0.1.0

- The [compiler](docs/engine.md) simplifies integer operations and branches when it can prove the result. It can reuse register inputs and checked memory addresses across blocks. The decoded interpreter specializes a smaller set of common instruction pairs.
- A direct compiler for short loops and an adaptive compilation policy are available as [build options](docs/engine.md#choosing-an-execution-tier). Both stay off by default. Early compilation can cost more than it saves on a short run.
- The [code cache](docs/code-cache.md) can defer compilation when restoring Wasm. You control storage and persistence. The [ABI 9 adapter](compat/abi9/README.md) also supports optional translation reuse across CPU workers.
- The offline debugger includes source information and license notices. Candidate builds test the installed CLI, TypeScript API, browser debugger and CPU against reference workloads.

### Migrating from UnoARM

| Earlier builds | UnARM |
| --- | --- |
| `yuanhao/unoarm` | [yuanhao/unarm](https://github.com/yuanhao/unarm) |
| `unoarm` CLI and JS package | `unarm` |
| `unoarm/debugger`, `unoarm/engine.wasm` | `unarm/debugger`, `unarm/engine.wasm` |
| `dist/unoarm.html`, `zig-out/unoarm.wasm` | `dist/unarm.html`, `zig-out/unarm.wasm` |
| `-Dunoarm-…` and `UNOARM_…` | `-Dunarm-…` and `UNARM_…` |

Install the matching [SDK tarball](README.md#install-the-sdk), update imports and rebuild custom integrations. The CPU's `kw_*` interface is unchanged. Check the ABI header before linking.

New replay files use `unarm/replay/1`. The debugger also reads `unoarm/replay/1` and checks the guest inputs, instruction budget and resulting state. Use the same executable and inputs. The optional IndexedDB example uses a fresh database named `unarm-code-v1`. Earlier entries are left untouched.

### Scope and known limitations

Use [trusted inputs](SECURITY.md) and a disposable worker or process with a timeout. The standalone runner implements [a subset of Linux system calls](docs/linux.md#compatibility-limits). Dynamic executables, a general shell and graphical applications require an OS integration. The browser target is desktop Chrome or Chromium with Wasm memory64 and table64. Other browsers and mobile devices remain unverified.

Performance depends on the workload. Warm recursive Fibonacci can take longer than in the previous interpreter. Compare [fixed guest workloads](docs/compare-stock.md) before choosing a compiler policy.
