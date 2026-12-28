// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
// WASM_OPT=/path/to/wasm-opt node compat/abi9/packed.mjs PAIR_DIRECTORY
// Exercise the real memory32 lowering and member dispatch of kwemu 9778918.
import assert from 'node:assert/strict';
import {execFileSync} from 'node:child_process';
import {createHash} from 'node:crypto';
import {mkdtemp, readFile, rm} from 'node:fs/promises';
import {tmpdir} from 'node:os';
import {join} from 'node:path';
import {makeJit} from '../../lib/jit.mjs';
import {prepareWindow} from '../../test/window-replay.mjs';
import {loop} from '../../test/replay-fixtures.mjs';

const page = 4096, MiB = 1 << 20, hit = 2, foreign = 4, region = 8;
const [pair] = process.argv.slice(2);
assert(pair, 'usage: packed.mjs PAIR_DIRECTORY');
const sums = JSON.parse(await readFile(join(pair, 'checksums.json'), 'utf8'));
async function verified(file) {
  const bytes = await readFile(join(pair, file));
  assert.equal(createHash('sha256').update(bytes).digest('hex'), sums[file], 'changed ' + file);
  return bytes;
}

// v1: i64.load32_u / i64.const 12 / i64.shr_u
// v2: i32.load / i32.const 12 / i32.shr_u. Inspect the emitted selector
// and read the actual slot word after entry. Comparing the final state
// alone would miss a silent retreat to the interpreter.
function selector(bytes, cpu, v2) {
  const load = v2 ? 0x28 : 0x35;
  const shift = Buffer.from(v2 ? [0x41, 12, 0x76] : [0x42, 12, 0x88]);
  const found = [];
  for (let i = 2; i < bytes.length; i++) {
    if (bytes[i] !== load || bytes[i + 1] !== 2) continue;
    let end = i + 2, offset = 0;
    for (let n = 0; n < 5; n++) {
      const b = bytes[end++];
      offset += (b & 127) * 2 ** (7 * n);
      if (!(b & 128)) break;
    }
    if (!bytes.subarray(end, end + 3).equals(shift)) continue;
    const absolute = bytes[i - 2] === 0x41 && bytes[i - 1] === 0;
    if (!absolute) assert.deepEqual(bytes.subarray(i - 3, i), Buffer.from([0x20, 1, 0xa7]));
    const addr = absolute ? offset : cpu + offset;
    assert(addr >= cpu && addr + 4 <= cpu + 9 * MiB, 'selector refers to another CPU');
    found.push({addr, absolute});
  }
  assert.equal(found.length, 1, 'expected a two-member region reading packed cur_slot');
  return found[0];
}

function exercise(module, shared, v2, multicore) {
  const coordination = shared && multicore;
  let active, checks = 0;
  const unkernel = {
    kw_host_jit_caps() {
      const caps = active.jit.imports.kw_host_jit_caps() | 2 | 4 | 512 | (shared ? 8 : 0);
      // v1 returns to the host loop to follow chains, v2 uses tail calls.
      return v2 ? caps | 256 : caps & ~128;
    },
    kw_host_jit_compile(ptr, len, slot, flags) {
      assert(!active.slots.has(slot), 'overwriting an occupied host table slot');
      const stub = table.get(slot);
      assert.equal(active.jit.imports.kw_host_jit_compile(ptr, len, slot, flags), 0);
      active.installs.push({slot, flags, bytes: Buffer.from(mem.subarray(Number(ptr), Number(ptr + len)))});
      active.slots.set(slot, {stub, fn: table.get(slot)});
      return 0;
    },
    kw_host_jit_free(slot) {
      assert(active.slots.delete(slot), 'free of an uninstalled slot');
      active.jit.imports.kw_host_jit_free(slot);
    },
  };
  const env = {host_write() { assert.fail('unexpected output'); }, host_now_ns() { return 0; }};
  const {exports: api} = new WebAssembly.Instance(module, {env, unkernel});
  const table = api.__indirect_function_table;
  assert.equal(typeof table.length, 'number', 'expected a lowered table');
  assert.equal(api.kw_abi_version(), 9);
  const bytes = 36 * MiB;
  const start = Number(api.kwh_buf(BigInt(bytes)));
  const mem = Buffer.from(api.memory.buffer);
  assert.equal(mem.buffer instanceof SharedArrayBuffer, shared);
  const fixture = loop();
  fixture.map.set(2, [0, 0xd7]); // writable alias of executable page 1
  fixture.map.set(3, [1, 0xd7]); // data
  fixture.map.set(9, [2, 0x5b]); // separate indirect caller
  fixture.pages.push({start: new Uint8Array(page)}, {start: new Uint8Array(page)});
  const tables = new Uint8Array(prepareWindow(fixture).tables.buffer);
  function select(cpu) {
    if (active === cpu) return;
    if (active) for (const [k, s] of active.slots) table.set(k, s.stub);
    for (const [k, s] of cpu.slots) table.set(k, s.fn);
    active = cpu;
  }

  function processor(i) {
    const addr = Math.ceil(start / page) * page + i * 12 * MiB;
    const regs = addr + 9 * MiB, ram = regs + page, code = ram + 512 * page;
    const end = code + 3 * page;
    assert(start && end <= start + bytes && end <= mem.length);
    const cpu = {addr, regs, code, end, jit: makeJit(true, true), slots: new Map(), installs: []};
    cpu.jit.attach(api);
    select(cpu);
    api.kw_cpu_init(BigInt(addr), 9n << 20n);
    mem.writeBigUInt64LE(BigInt(ram), addr);
    mem.set(tables, ram);
    api.kw_set_pgd(BigInt(addr), 0n);
    const put = (off, ...words) => words.forEach((op, k) => mem.writeUInt32LE(op, code + off + k * 4));
    // A: ADD X2,X10,X11; LDR X0,[X8,X4,LSL #3]; CBNZ X14,B; B 0x4000
    // B: ADD X3,X12,X13; STR X3,[X8,X4,LSL #3]; B 0x4000
    put(0, 0x8b0b0142, 0xf8647900, 0xb50000ce, 0x14000bfd);
    put(32, 0x8b0d0183, 0xf8247903, 0x14000bf6);
    put(128, 0xb90000e5, 0x17ffffe7); // STR W5,[X7] via alias; B to B
    put(2 * page, 0x91000529, 0xd61f0200); // ADD X9,X9,#1; BR X16
    return cpu;
  }
  const a = processor(0), b = processor(1), ref = processor(2);
  function check(cpu, pc, budget, target = 0x1020, index = 1, patch = 0) {
    const prior = cpu.installs.length;
    const input = BigInt(cpu.addr) + 71n;
    mem.writeBigUInt64LE(input, cpu.code + page + 8);
    mem.copy(mem, ref.code, cpu.code, cpu.end);
    function run(c) {
      select(c);
      mem.fill(0, c.regs, c.regs + 800);
      const reg = (r, value) => mem.writeBigUInt64LE(BigInt(value), c.regs + r * 8);
      reg(32, pc); reg(4, index); reg(5, patch); reg(7, 8192 + 32); reg(8, 12288);
      reg(10, 3); reg(11, 5); reg(12, input); reg(13, 31); reg(14, 1); reg(16, target);
      mem.writeBigUInt64LE(BigInt(budget), c.addr + 24);
      mem.writeBigUInt64LE(123n, c.addr + 32);
      const execute = c === ref ? api.kw_debug_run_ref : api.kw_run;
      const event = execute(BigInt(c.addr), BigInt(c.regs));
      assert.equal(event, mem.readUInt32LE(c.addr + 40));
      return Buffer.concat([mem.subarray(c.regs, c.regs + 800), mem.subarray(c.addr + 24, c.addr + 64), mem.subarray(c.code, c.end)]);
    }
    const expected = run(ref), actual = run(cpu);
    const diff = actual.findIndex((byte, i) => byte !== expected[i]);
    assert.equal(diff, -1, 'reference mismatch at byte ' + diff + ' pc=' + pc + ' budget=' + budget);
    checks++;
    return cpu.installs.slice(prior);
  }
  const A = 0x1000, B = 0x1020, caller = 0x9000;
  for (const cpu of [a, b]) {
    const rows = check(cpu, A, 6);
    assert.equal(rows.length, 2, 'expected a single block followed by a region');
    const {addr, absolute} = selector(rows[1].bytes, cpu.addr, v2);
    assert.equal(absolute, !coordination, 'shared selectors must be relative, local selectors absolute');
    assert.equal(Boolean(rows[1].flags & region), coordination);
    for (const row of rows) {
      assert.equal(Boolean(row.flags & foreign), coordination && cpu === b, 'unexpected cross-CPU reuse');
    }
    const slots = new Map();
    for (const pc of [A, B]) {
      assert.equal(check(cpu, pc, 6).length, 0);
      slots.set(pc, mem.readUInt32LE(addr));
    }
    assert.equal(slots.get(A) >>> 12, 0, 'wrong entry member');
    assert.equal(slots.get(B), (1 << 12) | slots.get(A), 'member 1 must share the low 12 slot bits');
    cpu.selector = addr;
    cpu.beforeEdit = slots.get(B);
    for (const target of [B, A, B]) {
      for (let n = 0; n < 2; n++) {
        check(cpu, caller, 8, target);
        assert.equal(mem.readUInt32LE(addr), slots.get(target), 'indirect entry selected the wrong member');
      }
    }
    for (const pc of [A, B]) {
      for (let budget = 1; budget <= 8; ++budget) check(cpu, pc, budget);
      check(cpu, pc, 8, B, 512); // load or store starts on unmapped page 4
      assert.equal(mem.readBigUInt64LE(cpu.addr + 48), 0x4000n);
    }
  }
  // Patch B via a writable alias. Its previous entry and transfer must
  // stop working before execution resumes at B. The other CPU is unchanged.
  const changed = check(b, 0x1080, 5, B, 1, 0x8b0d0583);
  assert(changed.length >= 2 && changed.every(x => !(x.flags & hit)), 'a stale template survived the edit');
  assert.notEqual(mem.readUInt32LE(b.selector), b.beforeEdit, 'stale B entry after the store');
  assert.equal(mem.readUInt32LE(b.code + 32), 0x8b0d0583);
  assert.equal(mem.readUInt32LE(a.code + 32), 0x8b0d0183);
  for (const cpu of [b, a]) {
    check(cpu, A, 6); // enter through A's old checked edge to B
    check(cpu, B, 3);
    check(cpu, caller, 5);
    assert.equal(mem.readUInt32LE(cpu.selector) === cpu.beforeEdit, cpu === a, 'stale caller transfer');
    assert.equal(mem.readBigUInt64LE(cpu.regs + 24), BigInt(cpu.addr) + (cpu === b ? 133n : 102n));
    assert.equal(cpu.jit.stats.failures, 0);
  }
  return checks;
}

const policy = JSON.parse(await verified('policy.json'));
const dir = await mkdtemp(join(tmpdir(), 'unarm-packed-'));
try {
  for (const variant of ['up', 'smp']) {
    await verified(variant + '/lib/libkwemu.a');
    const file = variant + '/bin/kwemu-harness-jit.wasm';
    await verified(file);
    const out = join(dir, variant + '.wasm');
    execFileSync(process.env.WASM_OPT ?? 'wasm-opt', ['--enable-memory64', '--enable-bulk-memory',
      '--enable-sign-ext', '--enable-nontrapping-float-to-int', '--enable-mutable-globals', '--enable-threads',
      '--memory64-lowering', '--table64-lowering', join(pair, file), '-o', out]);
    const module = await WebAssembly.compile(await readFile(out));
    for (const v2 of [false, true]) {
      const n = exercise(module, variant === 'smp', v2, policy.multicore);
      console.log('UnARM ABI 9 memory32', variant, v2 ? 'v2' : 'v1', n, 'reference checks passed');
    }
  }
} finally {
  await rm(dir, {recursive: true, force: true});
}
