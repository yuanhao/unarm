# Prepare and verify a local UnARM release

[UnARM releases](../CHANGELOG.md) use downloadable files. The scripts only build and verify local files. They leave Git refs, repository visibility and registries unchanged. The SDK keeps `private: true` to prevent registry publishing. You can still install its tarball. Use `X.Y.Z` for a final version or `X.Y.Z-rc.N` for a release candidate. Keep the leading `v` for Git tags only. Rebuild from the final commit so the manifest and embedded source link match the files.

## Supported configurations

| Surface | Scope |
| --- | --- |
| Standalone SDK and CLI | Node.js 24, ES modules, TypeScript declarations, static little-endian AArch64 Linux ELF files. The CLI is part of the SDK tarball. |
| Browser demo and debugger | Desktop Chrome or Chromium with WebAssembly memory64 and table64. Open `unarm.html` directly. Other browsers and mobile devices are unverified. |
| Guest inputs | Arguments, environment, fixed stdin and read-only virtual files. See [supported Linux operations and limits](linux.md#compatibility-limits). |
| Full Linux | Requires [unkernel](https://github.com/pithings/unkernel) and a compatible kernel and distro image. The standalone SDK and its tests are independent of these inputs. The [ABI 9 adapter](../compat/abi9/README.md) has separate checks. |

Use only trusted programs, replay records and Wasm modules. Instruction and output limits cannot guarantee bounded host memory or wall time. Use an isolated worker or process with a timeout. The debugger can replay one deterministic guest. Keep sensitive input out of public examples and [replay records](debugger.md).

## Prepare once

Use a POSIX host with Git, tar, Node.js 24, npm, Zig 0.16.0 and `qemu-aarch64` on PATH. The full check requires Playwright, Chromium, TypeScript, Node declarations and Binaryen with memory64 and table64 lowering. These tools are development-only. You can install them in the checkout without updating the package or creating a lockfile.

```sh
npm install --ignore-scripts --no-save --no-package-lock --no-audit --no-fund \
  typescript@5.9.3 @types/node@24.19.5 playwright@1.65.2 binaryen@132.0.0
./node_modules/.bin/playwright install chromium
install -m 755 node_modules/binaryen/bin/wasm-opt node_modules/wasm-opt.cjs
export WASM_OPT="$PWD/node_modules/wasm-opt.cjs"
```

Binaryen 132 ships a CommonJS CLI. The `.cjs` copy tells Node how to load it. A native `wasm-opt` also works. Set `WASM_OPT` to the executable. With an existing desktop Chrome, set `CHROME_CHANNEL=chrome` instead of installing Chromium.

For an offline run, point `UNARM_TS_MODULES` to a directory containing `typescript` and `@types/node`, and `UNARM_PLAYWRIGHT` to the Playwright package directory. If needed, set `QEMU_AARCH64` to an absolute executable path. `UNARM_CPU_PREFIX` selects a dedicated Zig test output directory for a QEMU wrapper that requires a fixed guest path. The default keeps test builds inside the temporary workspace.

## Check a commit

Commit the source changes first. Check out the commit or tag to test. Ensure `git status --porcelain` is empty. The script exports HEAD with `git archive` and builds from that clean snapshot. The SDK and guest examples are rebuilt from source. Ignored build outputs and local environment files stay outside the source archive. Use the same file creation mask for both builds. For comparison with Linux CI, use a private parent directory and a shell with `umask 022` so npm packs the same file permissions.

```sh
# Full checks, with temporary results only
npm run release:check
```

To keep the release files, run the following **instead**. Choose a new directory outside the checkout with an existing parent directory. Use the same checkout and toolchain for both commands.

```sh
npm run release:local -- ../unarm-bundle
npm run release:verify -- ../unarm-bundle
(cd ../unarm-bundle && shasum -a 256 -c SHA256SUMS)
```

The first command performs the full check and writes five files only after all checks pass.

| File | Contents |
| --- | --- |
| `unarm-<version>-source.tar.gz` | Committed sources, tests, build scripts, documentation, notices and workflow. |
| `unarm-<version>.tgz` | Installable SDK, CLI, default and selective Wasm engines, six example executables, source and notices. |
| `unarm.html` | Offline execution demo, debugger, default engine, examples, source revision and license notices. |
| `BUILD.json` | Version, commit ID and Node, npm and Zig versions. |
| `SHA256SUMS` | Digests of the other four files. |

The second command independently rebuilds the package and offline demo from the same commit, runs SDK tests and compares the SHA-256 digest of every file, including the checksum list. It rejects missing and extra files. Use the same machine and tool versions. Reproducibility across different platforms or toolchains is unverified. Checksums check equality. They do not authenticate the producer.

Keep all five files from the same build together. For a first-use check, open `unarm.html` offline and [run the comparison](../README.md#run-the-browser-demo). Verify both sample sets and the sum. Choose **Debugger** for the [Countdown walkthrough](debugger.md). Expand **Source and license notices**. The source revision should match `BUILD.json`. A development build created with `npm run offline` identifies itself as local. The release commands add the exact revision automatically.

## Required checks

1. Run the default and selective compiler and SDK suites, predicate comparison, seeded normal and trap programs, boundary and resume tests, and compact compiler tests. Run the [three execution policies](engine.md#choosing-an-execution-tier) and the extended dispatch control. Verify the optional [code cache](code-cache.md) across fresh processes and [multicore reuse](multicore-reuse.md) under both policies. The SDK collision tests alternate CPU contexts. A separate SMP kernel test exercises concurrent workers.
2. Run the CPU suite. Missing QEMU comparisons or a skipped Wasm32 lowering fail the check. Review the log for architecture-specific test skips.
3. Build the offline demo. Pack the SDK and verify the source, license and binary entries. Install it offline in a fresh consumer project with install scripts disabled. Type-check and run [the consumer](../test/release-consumer.mts) against both engines. Confirm the installed CLI prints `500000500000`.
4. Open the offline file in Chromium using [the browser test](../test/browser.mjs). Verify the decoded and JIT results and the reported medians without requiring a timing winner. Check examples, breakpoints, memory, rewind, replay, ELF handling and zero HTTP requests. Check IndexedDB persistence in an [isolated browser context](../test/code-cache-browser.mjs) using intercepted local files.
5. Rebuild and compare the release files. Keep the corresponding source archive with the binaries.

[CI](../.github/workflows/check.yml) runs these checks on pull requests and manual dispatch with read-only repository access. It keeps no release artifacts. Installation of test tools needs network access. The regression workloads use local fixtures. Changes affecting kernel execution also require separate [Linux application comparisons](linux-regression.md) and [desktop checks](../CONTRIBUTING.md#release-checks) on an appropriate host. Record those outcomes separately, including errors and skipped checks. CI cannot establish a full-system performance claim.

## Check the reporting route

For an invitation-only build, give each tester a direct way to reach the maintainer. Confirm a private reply with a harmless test message before accepting details. Follow the [reporting policy](../SECURITY.md#invited-preview-testers). Keep the recipient and all reports out of the bundle.

For a public release, verify [private vulnerability reporting](https://docs.github.com/en/code-security/how-tos/report-and-fix-vulnerabilities/configure-vulnerability-reporting/configure-for-a-repository) on the intended repository. Confirm that a non-maintainer can open the private advisory form and that the maintainer receives notifications. A successful build or an ordinary issue form cannot establish delivery. If using another confidential route, document and test that route before announcing it. Never send sensitive details in a public test.
