// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
// Exercise both finished archives through their linked upstream harnesses.
// node compat/abi9/verify.mjs <pair-directory>
import assert from 'node:assert/strict';
import {createHash} from 'node:crypto';
import {readFile, writeFile} from 'node:fs/promises';
import {join} from 'node:path';
import {makeJit} from '../../lib/jit.mjs';
import {prepareWindow} from '../../test/window-replay.mjs';
import {loop} from '../../test/replay-fixtures.mjs';
import {verifyRegions} from './regions.mjs';

const [pair, flag] = process.argv.slice(2);
assert(pair && (!flag || flag === '--record'), 'usage: verify.mjs PAIR_DIRECTORY [--record]');
const variants = ['up', 'smp'];
const harness = 'bin/kwemu-harness-jit.wasm';
const archive = 'lib/libkwemu.a';
const files = ['policy.json', 'include/kw_emu.h', ...variants.flatMap(v => [v + '/' + archive, v + '/' + harness])];
// A subsequent check must not silently run an old harness against a
// replaced archive or header. The build records these only after success.
const sums = {};
for (const name of files) {
  sums[name] = createHash('sha256').update(await readFile(join(pair, name))).digest('hex');
}
assert.notEqual(sums['up/' + archive], sums['smp/' + archive], 'identical CPU archives');
const manifest = join(pair, 'checksums.json');
if (!flag) assert.deepEqual(sums, JSON.parse(await readFile(manifest, 'utf8')), 'ABI 9 pair changed');

const policy = JSON.parse(await readFile(join(pair, 'policy.json'), 'utf8'));
assert(['proven', 'control', 'compact', 'selective', 'ir'].includes(policy.mode));
for (const k of ['baseline', 'adaptive', 'multicore']) assert.equal(typeof policy[k], 'boolean');
assert(!policy.adaptive || policy.baseline, 'adaptive admission requires the baseline compiler');

// Read the scalar group in f's local declarations. Section and body sizes
// can use padded LEBs, and a branch-hint custom section may precede code.
function scalarCount(wasm) {
  let pos = 8;
  function u32() {
    let n = 0;
    for (let shift = 0; shift <= 28; shift += 7) {
      const b = wasm[pos++];
      assert.notEqual(b, undefined);
      n += (b & 127) * 2 ** shift;
      if (!(b & 128)) return n;
    }
    assert.fail('invalid Wasm u32');
  }
  while (pos < wasm.length) {
    const id = wasm[pos++], bytes = u32();
    if (id !== 10) {
      pos += bytes;
      continue;
    }
    assert.equal(u32(), 1, 'expected a single function for the proof fixture');
    u32(); // body size
    assert(u32() >= 2);
    assert.equal(u32(), 2, 'two reserved memory32 address locals');
    assert.equal(wasm[pos++], 0x7f); // i32
    const count = u32();
    assert.equal(wasm[pos], 0x7e); // i64
    return count;
  }
  assert.fail('missing Wasm code section');
}

function checkProof(wasm, value) {
  assert(wasm, 'no compiled code for the proof fixture');
  const count = scalarCount(wasm);
  // A fixed map needs at least 46 locals just to reach X12. Leave room
  // for the dispatcher and check the actual physical local as well.
  assert(count > 0 && count < 32, 'scalar packing inactive');
  // The proven interval stops at CSINC. Its result flows into the next
  // ADD through a local.tee. A whole-window fold would hide this boundary.
  const at = wasm.indexOf(Buffer.from([0x42, 0x80 | (value & 127), value >> 7, 0x22]));
  assert(at >= 0, 'missing folded CSINC or local.tee');
  const id = wasm[at + 4];
  assert(id >= 6 && id < count + 6);
  assert.deepEqual(wasm.subarray(at + 5, at + 10), Buffer.from([0x42, 1, 0x7c, 0x21, id]));
}

function exercise(module, variant, size, eager = true) {
  const shared = variant === 'smp';
  const jit = makeJit(true, true);
  let emitted;
  const unkernel = {
    ...jit.imports,
    kw_host_jit_caps: () => jit.imports.kw_host_jit_caps() | (eager ? 4 : 0) | (shared ? 8 : 0),
    kw_host_jit_compile(ptr, len, slot, flags) {
      emitted ??= Buffer.from(mem.subarray(Number(ptr), Number(ptr + len)));
      return jit.imports.kw_host_jit_compile(ptr, len, slot, flags);
    },
  };
  const env = {host_write() { assert.fail('unexpected output'); }, host_now_ns() { return 0; }};
  const {exports: api} = new WebAssembly.Instance(module, {env, unkernel});
  jit.attach(api);
  assert.equal(api.kw_abi_version(), 9);
  assert.equal(api.kw_cpu_init.length, 2);
  assert.equal(api.memory.buffer instanceof SharedArrayBuffer, shared);
  const mem = Buffer.from(api.memory.buffer);
  const start = Number(api.kwh_buf(32n << 20n));
  const cpu = Math.ceil(start / 16) * 16;
  const regs = cpu + (24 << 20);
  const ram = Math.ceil((regs + 800) / 4096) * 4096;
  const code = ram + (512 << 12);
  assert(start > 0 && code + 4096 <= start + (32 << 20));
  const fixture = loop();
  fixture.map.set(3, [1, 0xd7]);
  fixture.pages.push({start: new Uint8Array(4096)});
  const data = code + 4096;
  assert(data + 4096 <= start + (32 << 20));
  mem.set(new Uint8Array(prepareWindow(fixture).tables.buffer), ram);
  api.kw_cpu_init(BigInt(cpu), BigInt(size) << 20n);
  mem.writeBigUInt64LE(BigInt(ram), cpu);
  assert.equal(mem.readBigUInt64LE(cpu + 72), 9n << 20n, 'wrong initial cache size');

  function execute(run, {x0 = 0n, x2 = 0n, sp = 4096n, budget = 64n}) {
    mem.fill(0, regs, regs + 800);
    mem.fill(0, data, data + 4096);
    mem.writeBigUInt64LE(x0, regs);
    mem.writeBigUInt64LE(x2, regs + 16);
    mem.writeBigUInt64LE(sp, regs + 248);
    mem.writeBigUInt64LE(4096n, regs + 256);
    mem.writeBigUInt64LE(budget, cpu + 24);
    mem.writeBigUInt64LE(0n, cpu + 32);
    api.kw_set_pgd(BigInt(cpu), 0n);
    const event = run(BigInt(cpu), BigInt(regs));
    assert.equal(event, mem.readUInt32LE(cpu + 40));
    // Include all architectural registers, PC, NZCV, remaining budget,
    // instructions retired and this ABI's full fault/exit information.
    return Buffer.concat([mem.subarray(regs, regs + 800), mem.subarray(cpu + 24, cpu + 64), mem.subarray(data, data + 4096)]);
  }
  function check(words, event, inputs = {}) {
    words.forEach((op, k) => mem.writeUInt32LE(op >>> 0, code + k * 4));
    emitted = undefined;
    const ref = execute(api.kw_debug_run_ref, inputs);
    assert.deepEqual(execute(api.kw_run, inputs), ref);
    assert.equal(mem.readUInt32LE(cpu + 40), event);
  }

  if (!eager) {
    // MOV X1,#3 / ADD X1,X1,#1 / ADD X2,X1,#1 / B to entry. Under the
    // normal host threshold the first 16K instructions stay interpreted.
    const simple = [0xd2800061, 0x91000421, 0x91000422, 0x17fffffd];
    check(simple, 0, {budget: 16384n});
    assert.equal(jit.stats.compiled, Number(policy.adaptive), 'unexpected early admission');
    if (!emitted) check(simple, 0, {budget: 131080n});
    assert.equal(mem.readBigUInt64LE(regs + 16), 5n);
    assert.equal(jit.stats.failures, 0);
    assert(emitted, 'loop did not reach the compiler');
    // Direct lowering emits both additions with forwarding. The optimizer
    // folds them to constants. This checks which path actually executed.
    const pos = emitted.indexOf(Buffer.from([0x42, 3, 0x22]));
    assert.equal(pos >= 0, policy.baseline, 'unexpected direct lowering');
    if (policy.baseline) {
      const id = emitted[pos + 3];
      assert.deepEqual(emitted.subarray(pos + 4, pos + 13),
        Buffer.from([0x42, 1, 0x7c, 0x22, id, 0x42, 1, 0x7c, 0x21]));
    }
    return;
  }

  const svc = 0xd4000001;
  // MOV X6,#k / CMP X0,X0 / CSINC X12,XZR,X6,NE / ADD X12,X12,#1 / SVC.
  // Change the literal at the same PC. Stale translations must not survive.
  const proof = k => [0xd2800006 | (k << 5), 0xeb00001f, 0x9a8617ec, 0x9100058c, svc];
  for (const k of [837, 836]) {
    check(proof(k), 1);
    assert.equal(mem.readBigUInt64LE(regs + 96), BigInt(k + 2));
    if (policy.mode === 'proven') {
      checkProof(emitted, k + 1);
    } else {
      assert(scalarCount(emitted) >= 46, 'expected fixed scalar indices outside proof mode');
      // Both broader IR policies fold through the final ADD. The integer
      // optimizer cannot lift CMP or CSINC. X12 has fixed local index 51.
      const folded = Buffer.from([0x42, 0x80 | ((k + 2) & 127), (k + 2) >> 7, 0x21, 51]);
      assert.equal(emitted.includes(folded), ['selective', 'ir'].includes(policy.mode),
        'unexpected whole-window predicate folding');
    }
  }
  // Only compact selection combines both immediates into one ADD.
  check([0x91000841, 0x91000c21, svc], 1, {x2: 31n});
  assert.equal(mem.readBigUInt64LE(regs + 8), 36n);
  assert.equal(emitted.includes(Buffer.from([0x42, 5, 0x7c, 0x21])), policy.mode === 'compact',
    'unexpected compact ADD selection');
  // A single W ADD bypasses the window compiler. The selective emitter
  // narrows it via i32.wrap_i64 and i64.extend_i32_u.
  check([0x11002440, svc], 1, {x2: 0xffffffffffffffffn});
  assert.equal(mem.readBigUInt64LE(regs), 8n);
  assert.equal(emitted.includes(Buffer.from([0x42, 9, 0x7c, 0xa7, 0xad])), policy.mode === 'selective',
    'unexpected W ADD selection');

  // With an unknown second operand the comparison is no longer a proof.
  const dynamic = proof(837);
  dynamic[1] = 0xeb02001f; // CMP X0,X2
  for (const x2 of [0n, 1n]) {
    check(dynamic, 1, {x2});
    assert.equal(mem.readBigUInt64LE(regs + 96), x2 ? 1n : 839n);
  }
  for (const budget of [1n, 2n, 3n, 4n]) check(proof(837), 0, {budget});

  // MOV X1,#3 / ADD X0,X1,W2,SXTW. A dynamic W operand with nonzero
  // upper bits must lower to wrap/extend_s and retain the correct sign.
  check([0xd2800061, 0x8b22c020, svc], 1, {x2: 0x12345678fffffffen});
  assert.equal(mem.readBigUInt64LE(regs), 1n);
  if (policy.mode === 'proven') assert(emitted?.includes(Buffer.from([0xa7, 0xac, 0x7c])), 'missing SXTW lowering');

  // ADD X0,X1,X2,LSL #3 has bit zero set when X1=3. AND with the same
  // shifted operand clears that bit. Both branches skip a faulting load.
  const fault = 0xf94000e5; // LDR X5,[X7] with X7 = 0
  check([fault, svc], 2);
  check([0xd2800061, 0x8b020c20, 0x37000040, fault, svc], 1, {x2: 5n});
  assert.equal(mem.readBigUInt64LE(regs), 43n);
  check([0x8a020c20, 0x36000040, fault, svc], 1, {x2: 5n});
  assert.equal(mem.readBigUInt64LE(regs), 0n);

  // MOV X4,#1 / STR X2,[X0] / STR X2,[X0,X4,LSL #3]. A grouped
  // check must commit the first store when the second one faults.
  const stores = [0xd2800024, 0xf9000002, 0xf8247802, svc];
  check(stores, 1, {x0: 12288n, x2: 17n});
  assert.equal(mem.readBigUInt64LE(data + 8), 17n);
  check(stores, 2, {x0: 16376n, x2: 23n});
  assert.equal(mem.readBigUInt64LE(data + 4088), 23n);
  assert.equal(mem.readBigUInt64LE(regs + 256), 4104n);
  assert.equal(mem.readBigUInt64LE(cpu + 48), 16384n);

  // Misaligned SP faults before access, with the exact PC and prior writes.
  check([0xf94003e0, svc], 5, {sp: 4097n});
  assert.equal(mem.readUInt32LE(cpu + 44), 1);
  assert.equal(mem.readBigUInt64LE(cpu + 48), 4097n);
  assert.equal(mem.readBigUInt64LE(regs + 256), 4096n);
  check([...proof(837).slice(0, 4), 0xf94003e0, svc], 5, {sp: 4097n});
  assert.equal(mem.readBigUInt64LE(regs + 256), 4112n);
  assert.equal(mem.readBigUInt64LE(regs + 96), 839n);
  assert.equal(jit.stats.failures, 0);
  console.log('UnARM ABI 9', variant, size + ' MiB CPU checks passed', jit.stats);
}

for (const variant of variants) {
  const module = await WebAssembly.compile(await readFile(join(pair, variant, harness)));
  for (const size of [9, 24]) exercise(module, variant, size);
  exercise(module, variant, 9, false);
  verifyRegions(module, variant === 'smp', policy);
}
console.log('UnARM ABI 9 v1/v2 regions, indexed checks, code invalidation and loop policy passed', policy);
if (flag) await writeFile(manifest, JSON.stringify(sums, null, 2) + '\n', {flag: 'wx'});
