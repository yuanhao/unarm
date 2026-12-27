// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
// Exact-state regression corpus. No network, guest images or I/O.
// node test/compiler-boundaries.mjs [--smoke] [path/to/sdk.wasm]
import assert from 'node:assert/strict';
import {readFile} from 'node:fs/promises';
import {makeJit} from '../lib/jit.mjs';
import {prepareWindow} from './window-replay.mjs';
import {loop} from './replay-fixtures.mjs';

const smoke = process.argv.includes('--smoke');
const paths = process.argv.slice(2).filter(s => s !== '--smoke');
assert(paths.length <= 1, 'Usage: node test/compiler-boundaries.mjs [--smoke] [path/to/sdk.wasm]');
const sdk = paths[0] ?? new URL('../zig-out/unoarm.wasm', import.meta.url);
const module = await WebAssembly.compile(await readFile(sdk));
const jit = makeJit(true, true);
const env = {
  host_write() { throw new Error('unexpected guest output'); },
  host_now_ns() { throw new Error('unexpected guest time request'); },
};
// Force compilation at the first whole-block entry. Reuse the CPU through
// every mapping change, including the branch-target and resume cases.
const unkernel = {...jit.imports, kw_host_jit_caps: () => jit.imports.kw_host_jit_caps() | 4};
const {exports: api} = new WebAssembly.Instance(module, {env, unkernel});
jit.attach(api);
assert.equal(api.kw_abi_version(), 7);
const scratch = 32 << 20;
const start = Number(api.kwh_buf(BigInt(scratch)));
const cpu = Math.ceil(start / 16) * 16;
const regs = cpu + (9 << 20);
const ram = Math.ceil((regs + 800) / 4096) * 4096;
const code = ram + (512 * 4096);
const mem = Buffer.from(api.memory.buffer);
assert(start > 0 && code + 4096 <= start + scratch && code + 4096 <= mem.length);
api.kw_cpu_init(BigInt(cpu));
mem.writeBigUInt64LE(BigInt(ram), cpu);
mem.set(new Uint8Array(prepareWindow(loop()).tables.buffer), ram);

function execute(fn, before, n) {
  mem.set(before.subarray(0, 800), regs);
  mem.writeBigUInt64LE(BigInt(n), cpu + 24);
  const count = before.readBigUInt64LE(808);
  mem.writeBigUInt64LE(count, cpu + 32);
  api.kw_set_pgd(BigInt(cpu), 0n);
  const event = fn(BigInt(cpu), BigInt(regs));
  assert.equal(event, mem.readUInt32LE(cpu + 40));
  assert([0, 1, 2].includes(event), 'unexpected event ' + event);
  const left = mem.readBigUInt64LE(cpu + 24);
  assert(left <= BigInt(n));
  assert.equal(mem.readBigUInt64LE(cpu + 32), BigInt.asUintN(64, count + BigInt(n) - left));
  return Buffer.concat([mem.subarray(regs, regs + 800), mem.subarray(cpu + 24, cpu + 64)]);
}

const edges = {budget: 0, svc: 0, fault: 0};
let programs = 0, checks = 0, resumes = 0;
const hex = n => '0x' + (n >>> 0).toString(16).padStart(8, '0');
function compare(before, n) {
  const ref = execute(api.kw_debug_run_ref, before, n);
  const actual = execute(api.kw_run, before, n);
  assert.equal(jit.stats.failures, 0, 'host compilation failure');
  const i = ref.findIndex((byte, i) => byte !== actual[i]);
  if (i !== -1) {
    const word = i & ~7;
    const describe = state => ({
      pc: state.readBigUInt64LE(256).toString(16),
      nzcv: hex(state.readUInt32LE(264)),
      value: state.readBigUInt64LE(word).toString(16),
      left: Number(state.readBigUInt64LE(800)), event: state.readUInt32LE(816),
    });
    throw new Error(JSON.stringify({n, byteOffset: i, ref: describe(ref), actual: describe(actual)}));
  }
  ++edges[['budget', 'svc', 'fault'][ref.readUInt32LE(816)]];
  checks++;
  return ref;
}

// Each suffix is a little ARM64 program. Operands stay fixed while the
// arithmetic prefix moves across the 12-value local IR window boundary.
const svc = 0xd4000001, cmpSame = 0xeb00001f; // CMP X0, X0
const cmp = 0xf100041f; // CMP X0, #1
const tst = 0x6a01003f; // TST W1, W1
const movn = 0x12800002; // MOVN W2, #0
const wraps = 0x31000442; // ADDS W2, W2, #1
const sub = 0xf1000400; // SUBS X0, X0, #1
const adc = 0x9a010043; // ADC X3, X2, X1
const ccmp = 0xfa41000a; // CCMP X0, X1, #10, EQ
const add = 0x91000484; // ADD X4, X4, #1
const load = 0xf9400107; // LDR X7, [X8], unmapped
const eq = delta => 0x54000000 | ((delta & 0x7ffff) << 5);
const csel = (cond, op = 0) => 0x9a810002 | (cond << 12) | op; // X2 <- X0 or f(X1)
const plain = [
  0x91000484, // ADD X4, X4, #1
  0x11000885, // ADD W5, W4, #2
  0xca0400a6, // EOR X6, X5, X4
  0x8b060084, // ADD X4, X4, X6
  0xf2a24684, // MOVK X4, #0x1234, LSL #16
];
function* suffixes(pad, condition) {
  const br = eq(2) | condition;
  const sel = csel(condition, [0, 0x400, 0x40000000, 0x40000400][condition % 4]);
  // The cut index is the branch or NZCV consumer to stop around.
  // Products with zero and nonzero accumulators. X0 is also a source.
  yield ['products', [0x9b017c00, 0x1b017c02, 0x9b217c03, 0x9ba17c04, adc], 2];
  yield ['subtract-products', [0x9b01fc02, 0x1b01fc03, 0x9b21fc04, 0x9ba1fc05, adc], 1];
  yield ['accumulate', [0x9b010800, 0x9b210803, 0x9ba18804, 0x2a1f03e5, adc], 1];
  // ANDS must leave both the narrow result and the exact live flags.
  yield ['logical-flags', [0x6a000003, sel, 0xea010004, br, adc], 1];
  yield ['arithmetic', [add, ...plain, add], 3];
  yield ['known-self-cmp', [cmpSame, br, add, adc], 1];
  yield ['known-wrap', [movn, wraps, sel, br, adc, add], 3];
  yield ['unknown', [cmp, br, adc, add], 1];
  yield ['live-through-select', [cmp, sel, wraps, br, adc, add], 3];
  yield ['dynamic-known', [sub, adc, cmpSame, sel, br, add, adc], 4];
  yield ['known-dynamic', [movn, wraps, adc, tst, sel, br, add, adc], 5];
  yield ['two-destinations', [movn, wraps, sub, sel, adc, br, add, tst], 5];
  yield ['external-consumer', [cmpSame, ccmp, sel, br, add, adc], 3];
  yield ['external-producer', [cmp, ccmp, br, sel, adc], 2];
  yield ['same-register-W-X', [movn, wraps, 0x8b020042, 0xb4000042, load, add], 3];
  yield ['alias-select', [cmp, 0x1a810000 | (condition << 12), 0x8b000003, 0xb5000040, add, adc], 3];
  yield ['bit63-constant', [0xd2f00002, 0xb7f80042, load, add], 1];
  yield ['bit31-runtime', [0x37f80040, add, adc], 0];
  yield ['zero-runtime', [0x34000040, add, adc], 0];
  yield ['width-sensitive', [0xd2c00022, 0x34000042, load, 0xb5000042, load, adc], 1];
  yield ['known-fault-edge', [cmpSame, br, load, adc], 1];
  yield ['dynamic-fault-edge', [cmp, br, load, adc], 1];
  yield ['known-loop', [cmpSame, eq(-(pad + 1)) | condition, adc], 1];
  yield ['runtime-loop', [0xf10004c6, eq(-(pad + 1)) | 1, adc], 1];
}

const values = [0n, 1n, 0x7fff_ffffn, 0x8000_0000n, 0x1_0000_0000n,
  0x7fff_ffff_ffff_ffffn, 0x8000_0000_0000_0000n, 0xffff_ffff_ffff_ffffn];
const pads = smoke ? [0, 11] : [0, 1, 2, 8, 10, 11, 12, 13, 23, 24];
const conditions = smoke ? [0] : Array.from({length: 16}, (_, i) => i);
for (const pad of pads) for (const cond of conditions) {
  const prefix = Array.from({length: pad}, (_, i) => plain[i % plain.length]);
  for (const [name, suffix, position] of suffixes(pad, cond)) {
    // Branch-free suffixes do not benefit from repeated condition sweeps.
    if (cond && !['known-self-cmp', 'known-wrap', 'unknown', 'live-through-select',
      'dynamic-known', 'logical-flags', 'known-dynamic', 'two-destinations', 'external-consumer',
      'external-producer', 'alias-select', 'known-fault-edge', 'dynamic-fault-edge',
      'known-loop'].includes(name)) continue;
    const words = [...prefix, ...suffix, svc];
    words.forEach((v, i) => mem.writeUInt32LE(v >>> 0, code + i * 4));
    programs++;
    const k = pad + position, warm = words.length * 3 + 5;
    const limits = new Set([warm, k, k + 1, k + 2, Math.max(k - 1, 0),
      words.length - 1, words.length, 2 * (k + 1), 2 * (k + 1) + 1]);
    for (const x of smoke ? [0n, 1n] : values) {
      const state = Buffer.alloc(840);
      state.writeBigUInt64LE(x, 0);
      state.writeBigUInt64LE(x ^ 0xffff_ffffn, 8);
      state.writeBigUInt64LE(x ^ 0x8000_0000_0000_0000n, 16);
      state.writeBigUInt64LE(0xfeed_beef_0123_4567n, 32);
      state.writeBigUInt64LE(2n, 48);
      state.writeBigUInt64LE(4096n, 256);
      state.writeUInt32LE(Number(x & 15n) * 2 ** 28, 264);
      state.writeBigUInt64LE(0xffff_ffff_ffff_fff8n, 808);
      for (const n of limits) {
        try {
          const stopped = compare(state, n);
          if (stopped.readUInt32LE(816) === 0 && (n === k || n === k + 1)) {
            compare(stopped, warm);
            resumes++;
          }
        } catch (error) {
          console.error(JSON.stringify({name, pad, cond, input: x.toString(16), n, words: words.map(hex)}));
          throw error;
        }
      }
    }
  }
}
assert(jit.stats.compiled > 0 && Object.values(edges).every(n => n > 0));
console.log(JSON.stringify({smoke, programs, checks, resumes, edges, ...jit.stats}));
