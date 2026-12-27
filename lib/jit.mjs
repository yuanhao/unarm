// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
// Copyright (C) 2026 Yuanhao Li
// Uses kwemu's feature probes and slot ABI. Each guest owns a separate table.
const SIMD_PROBE = new Uint8Array([0, 97, 115, 109, 1, 0, 0, 0, 1, 5, 1, 96, 0, 1, 123, 3, 2, 1, 0, 10, 10, 1, 8, 0, 65, 0, 253, 15, 253, 98, 11]);
const TAIL_PROBE = new Uint8Array([0, 97, 115, 109, 1, 0, 0, 0, 1, 4, 1, 96, 0, 0, 3, 2, 1, 0, 10, 6, 1, 4, 0, 18, 0, 11]);
export function makeJit(enabled, chain, Module = WebAssembly.Module) {
  let memory, table;
  const stubs = new Map();
  const simd = enabled && WebAssembly.validate(SIMD_PROBE);
  const tail = enabled && WebAssembly.validate(TAIL_PROBE);
  const chaining = tail && chain;
  const stats = { compiled: 0, failures: 0, bytes: 0, chaining };
  const caps = enabled ? 1 | 16 | (simd ? 32 : 0) | (tail ? 128 : 0) |
    (chaining ? 512 : 0) | (simd && fusedFma() ? 64 : 0) |
    (WebAssembly.validate(WIDE_MUL_PROBE) ? 1024 : 0) : 0;
  return {
    attach(exports) {
      memory = exports.memory;
      table = exports.__indirect_function_table;
    },
    stats,
    imports: {
      kw_host_jit_caps: () => caps,
      kw_host_jit_compile(ptr, length, slot) {
        try {
          const index = typeof table.length === 'bigint' ? BigInt(slot) : slot;
          const source = new Uint8Array(memory.buffer, Number(ptr), Number(length));
          const code = new Module(source);
          const fn = new WebAssembly.Instance(code, {env: {memory, table}}).exports.f;
          const stub = table.get(index);
          table.set(index, fn);
          if (!stubs.has(slot)) stubs.set(slot, {index, stub});
          stats.compiled++;
          stats.bytes += Number(length);
          return 0;
        } catch {
          stats.failures++;
          return -1;
        }
      },
      kw_host_jit_free(slot) {
        const original = stubs.get(slot);
        if (!original) return;
        table.set(original.index, original.stub);
        stubs.delete(slot);
      },
    },
  };
}

// A function that uses both wide multiplies and drops both results of each.
const WIDE_MUL_PROBE = new Uint8Array([
  0, 97, 115, 109, 1, 0, 0, 0,
  1, 4, 1, 96, 0, 0,
  3, 2, 1, 0,
  10, 20, 1, 18, 0,
  66, 0, 66, 0, 0xfc, 0x15, 26, 26,
  66, 0, 66, 0, 0xfc, 0x16, 26, 26, 11,
]);

// f64x2/f32x4 relaxed_madd and relaxed_nmadd of three scalars splatted, lane
// 0 out: exports a (f64 madd), b (f64 nmadd), c (f32 madd), d (f32 nmadd).
// The same probe as js/core/jit.ts's jitFma.
function fmaBody(t, op) {
  const splat = t === 0x7c ? 0x14 : 0x13, lane = t === 0x7c ? 0x21 : 0x1f;
  const b = [0, 0x20, 0, 0xfd, splat, 0x20, 1, 0xfd, splat, 0x20, 2, 0xfd, splat, 0xfd, op, 2, 0xfd, lane, 0, 0x0b];
  return [b.length, ...b];
}
const FMA_PROBE = new Uint8Array([0, 97, 115, 109, 1, 0, 0, 0, 1, 15, 2, 0x60, 3, 0x7c, 0x7c, 0x7c, 1, 0x7c, 0x60, 3, 0x7d, 0x7d, 0x7d, 1, 0x7d,
  3, 5, 4, 0, 0, 1, 1, 7, 17, 4, 1, 97, 0, 0, 1, 98, 0, 1, 1, 99, 0, 2, 1, 100, 0, 3,
  10, 85, 4, ...fmaBody(0x7c, 0x87), ...fmaBody(0x7c, 0x88), ...fmaBody(0x7d, 0x85), ...fmaBody(0x7d, 0x86)]);

/** Whether the engine compiles relaxed SIMD with fused multiply-adds (x * x - y is 2^-54 and 2^-24 fused, 0 unfused). */
export function fusedFma() {
  try {
    const { a, b, c, d } = new WebAssembly.Instance(new WebAssembly.Module(FMA_PROBE)).exports;
    const x = 1 + 2 ** -27, y = 1 + 2 ** -26, fx = 1 + 2 ** -12, fy = 1 + 2 ** -11;
    return a(x, x, -y) === 2 ** -54 && b(x, x, y) === -(2 ** -54) && c(fx, fx, -fy) === 2 ** -24 && d(fx, fx, fy) === -(2 ** -24);
  } catch {
    return false;
  }
}
