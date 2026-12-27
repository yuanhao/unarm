# Origin and license

UnARM derives from **kwemu**, the AArch64 userspace CPU in [unkernel](https://github.com/pithings/unkernel) by Pooya Parsa and contributors. The CPU implementation, C ABI, harness, tests, build rules and host capability probes retain their upstream notices. The path compiler and standalone embedding work are contributions by Yuanhao Li. This repository is independently maintained.

The initial source import is the CPU subset of the local unkernel development tree at revision `566eed66c9d8b981f83e8d4788c55c020741d9ec`. It includes changes developed on top of the [Track 3 fork](https://github.com/yuanhao/unkernel/tree/codex/track3-chromium). The imported source is in this repository's first commit. A checkout of the fork is unnecessary.

The engine and new integration code are distributed under [GPL-2.0-or-later](LICENSE). Files marked MIT retain their [MIT notice](LICENSE-MIT). The source package includes build scripts and the source of the example guest. Zig and Node.js are build tools. Linux images, Chromium, private benchmark data and cloud services are outside the distribution.

The ABI 7 port incorporates subsequent CPU changes from [unkernel 580e63d](https://github.com/pithings/unkernel/commit/580e63d925668f3bd7c76a6a65b7dadba471d7f6), including instruction address tagging, chained transfers, forward branches, scalar floating point and split memory loads. The observed-path compiler uses the shared forward branches in direct mode and its own loop layout in structured mode.

The debugger, standalone Linux input adapter, compiler IR and ABI 9 source adapter are UnARM additions. The assembly examples are freestanding. The C examples use [musl](docs/licenses/musl.txt) from the [Zig distribution](docs/licenses/zig.txt). Rebuild the public package and offline browser demo with `npm run build:release` using the tool versions in the README. The offline browser demo includes the engine, frontend, worker and example programs. Its corresponding source is in the release alongside it.
