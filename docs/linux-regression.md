# Compare two ARM64 engines in Linux

Use [compare-linux.mjs](../scripts/compare-linux.mjs) to check how a CPU change affects ordinary applications. Each run starts a new Node process with the unmodified [Linux runner](../scripts/linux-regression.mjs). Both arms use the same host entry point and read-only distro image. **A** is the control kernel pack, **B** is the candidate.

## Run a comparison

Use native Node 24, a trusted unkernel host, two compatible SMP packs and a matching distro image. For CPU comparisons, keep the kernel configuration, initrd, data disk, runtime, and compiler flags constant except for the change under test. The runner requests four guest CPUs and 2 GiB of memory. It checks the active CPU count after shutdown and rejects a fallback to a single CPU. It needs Bash, coreutils, awk, grep, Vim, SQLite, gzip, Git, Python 3 and ImageMagick. The image checksum in the test depends on the reference distro.

```sh
node scripts/compare-linux.mjs host/js/node.ts image.erofs control.pack candidate.pack > comparison.json
```

The comparator prints progress on stderr. It writes one JSON report to stdout after every boot has passed the output and JIT checks. Missing files, changed inputs, invalid results, failed or refused translations and child failures abort the comparison. Each child has a ten-minute timeout and a 256 KiB output limit. A failed comparison has no valid performance report.

| Option | Effect |
| --- | --- |
| Default | Run the full suite and the shell/Vim focus suite once, with four pairs per suite and 16 guest boots overall. |
| `--cycles N` | Repeat the complete schedule 1 to 8 times. Two cycles give eight pairs per suite. |
| `--full` | Run only the seven application jobs. |
| `--focus` | Run only repeated shell sorting and Vim substitution. |
| `--git-python` | Run only repeated Git searches and Python calculations. |
| `--reverse` | Start each cycle with reversed application order. |

Choose at most one of `--full`, `--focus` and `--git-python`. Each suite cycles through **AB, BA, BA, AB**. Both guests in a pair run applications in the same order. Adjacent pairs alternate forward and reverse order. Each kernel goes first and second once in each application order. Runs are sequential.

For a noise check, supply the same pack twice. Start a separate comparison with a new report filename for the candidate. Keep other high-load work idle and record any changes in background load, thermal state or swapping.

```sh
node scripts/compare-linux.mjs host/js/node.ts image.erofs control.pack control.pack --focus > noise.json
node scripts/compare-linux.mjs host/js/node.ts image.erofs control.pack candidate.pack --focus --cycles 2 > repeat.json
node scripts/compare-linux.mjs host/js/node.ts image.erofs control.pack candidate.pack --git-python --cycles 2 > git-python.json
```

## Read the report

- `sha256` records the contents of the host entry file, runner, distro image and both packs. The comparator checks file identity, size and timestamps across boots. Pin imported host dependencies separately and keep the same Node installation and environment throughout. The report includes the Node version, architecture and platform.
- `pairs` preserves kernel order, job order, individual rounds and final JIT audits. Each arm's `compiled` count covers the whole guest, including setup and shutdown. Per-job compilation snapshots can lag a command by a worker reporting interval. The comparator leaves them out. Use an instrumented host in separate diagnostic runs to attribute compilations.
- `summary` groups rows by suite and job. The full suite includes shell sorting, Vim, SQLite, gzip, Git search, Python and ImageMagick. A suite total is the sum of job times within each boot.
- Each focused suite repeats two jobs for three rounds in one guest, using the same commands and output checks as the full suite. Each round of `--focus` runs four shell sorts and four Vim edits. Each round of `--git-python` runs 12 Git searches and four Python calculations.
- `first` is the first batch after setup, `later` sums rounds two and three, and `all` sums all three. Every group counts each pair once. The initial corpus setup already used Git, Python and shell commands.
- `wall` measures elapsed time around the guest command. `cpu` measures process CPU time across Node and its worker threads. CPU time can exceed elapsed time. Boot and corpus setup are outside the measured commands.

For both metrics, `controlMs` and `candidateMs` are separate medians. `deltaMs` is the median of B minus A calculated within each pair. `deltaPct` is the median of `100 × (B − A) / A` across pairs. **Positive values indicate a slowdown.** `wins` counts pairs in which B took less time. Review individual jobs and repeat uncertain comparisons. A small suite gain can hide a regression in an application.

Run the comparator's synthetic tests without Linux, a compiler or guest images.

```sh
node --test test/linux-pairs.test.mjs
```
