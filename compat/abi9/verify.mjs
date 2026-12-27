// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
// Exercise the actual archive linked into unkernel's CPU harness.
// node compat/abi9/verify.mjs <pair-directory>
import assert from 'node:assert/strict';
import {readFile} from 'node:fs/promises';
import {join} from 'node:path';
import {makeJit} from '../../lib/jit.mjs';
import {prepareWindow} from '../../test/window-replay.mjs';
import {loop} from '../../test/replay-fixtures.mjs';

const module = await WebAssembly.compile(await readFile(join(process.argv[2], 'up/bin/kwemu-harness-jit.wasm')));
const jit = makeJit(true, true);
let emitted;
const unkernel = {
  ...jit.imports,
  kw_host_jit_caps: () => jit.imports.kw_host_jit_caps() | 4,
  kw_host_jit_compile(ptr, len, slot, flags) {
    emitted = Buffer.from(mem.subarray(Number(ptr), Number(ptr + len)));
    return jit.imports.kw_host_jit_compile(ptr, len, slot, flags);
  },
};
const env = {host_write() { assert.fail('unexpected output'); }, host_now_ns() { return 0; }};
const {exports: api} = new WebAssembly.Instance(module, {env, unkernel});
jit.attach(api);
assert.equal(api.kw_abi_version(), 9);
assert.equal(api.kw_cpu_init.length, 2);
const mem = Buffer.from(api.memory.buffer);
const start = Number(api.kwh_buf(32n << 20n));
const cpu = Math.ceil(start / 16) * 16;
const regs = cpu + (24 << 20);
const ram = Math.ceil((regs + 800) / 4096) * 4096;
const code = ram + (512 << 12);
assert(start > 0 && code + 4096 <= start + (32 << 20));
mem.set(new Uint8Array(prepareWindow(loop()).tables.buffer), ram);

function execute(run, sp = 4096n) {
  mem.fill(0, regs, regs + 800);
  mem.writeBigUInt64LE(4096n, regs + 256);
  mem.writeBigUInt64LE(sp, regs + 248);
  mem.writeBigUInt64LE(64n, cpu + 24);
  mem.writeBigUInt64LE(0n, cpu + 32);
  api.kw_set_pgd(BigInt(cpu), 0n);
  const event = run(BigInt(cpu), BigInt(regs));
  assert.equal(event, mem.readUInt32LE(cpu + 40));
  return Buffer.concat([mem.subarray(regs, regs + 800), mem.subarray(cpu + 24, cpu + 64)]);
}

for (const size of [9n, 24n]) {
  api.kw_cpu_init(BigInt(cpu), size << 20n);
  mem.writeBigUInt64LE(BigInt(ram), cpu);
  // MOV X0,#5 ; CMP X0,#5 ; CSET X1,EQ ; ADD X1,X1,#0x345 ; SVC #0.
  // Change the compare at the same PC and check the new predicate.
  for (const [compare, expected] of [[5, 0x346n], [6, 0x345n]]) {
    const words = [0xd28000a0, 0xf100001f | (compare << 10), 0x9a9f17e1, 0x910d1421, 0xd4000001];
    words.forEach((op, k) => mem.writeUInt32LE(op >>> 0, code + k * 4));
    emitted = undefined;
    const ref = execute(api.kw_debug_run_ref);
    assert.deepEqual(execute(api.kw_run), ref);
    assert.equal(mem.readBigUInt64LE(regs + 8), expected);
    assert.equal(mem.readUInt32LE(cpu + 40), 1);
    // A passing interpreter run would miss a disconnected compiler. The
    // folded result must occur as i64.const 0x346 (or 0x345), local.set.
    const folded = Buffer.from([0x42, compare === 5 ? 0xc6 : 0xc5, 0x06, 0x21]);
    assert(emitted?.includes(folded), 'missing folded CSET and ADD result');
  }
  // LDR X0,[SP] on a misaligned SP must fault before the memory access.
  mem.writeUInt32LE(0xf94003e0, code);
  const ref = execute(api.kw_debug_run_ref, 4097n);
  assert.deepEqual(execute(api.kw_run, 4097n), ref);
  assert.equal(mem.readUInt32LE(cpu + 40), 5);
  assert.equal(mem.readUInt32LE(cpu + 44), 1);
  assert.equal(mem.readBigUInt64LE(cpu + 48), 4097n);
}
assert.equal(jit.stats.failures, 0);
console.log('UnoARM ABI 9 CPU checks passed', jit.stats);
