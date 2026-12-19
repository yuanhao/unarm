# Contributing to UnoARM

Build with Zig 0.16.0 and Node 24. Run `npm run build`, `npm test` and `npm run test:cpu`. For CPU changes, run the differential checks with qemu-aarch64 and wasm-opt installed. Include your host CPU, Node version and any skipped checks. Keep upstream SPDX notices intact.

For a new instruction, add a reference test first. Exercise decoded and JIT paths, including a budget ending mid-block, unexpected branch destinations and mapping changes. A translation hint can influence compilation. It cannot authorize execution or waive memory checks.

For performance work, keep a control build, alternate order and verify identical guest results. Include regressions and report interpreter-only, JIT and application timings separately. Keep live websites optional. Use synthetic, redistributable fixtures in issues and tests. Never include a browser profile, credentials, private image or raw browsing history.

Small contributions are welcome. Good places to begin include a minimal static ELF example, a failing instruction sequence, a browser compatibility report or a new checksum-verified workload.
