// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
// Alternate CPUs in the ABI 9 harness. A table belongs to a worker, so swap
// the active CPU's installed slots too. Never share a host-compiled module.
import assert from 'node:assert/strict';
import {makeJit} from '../../lib/jit.mjs';
import {prepareWindow} from '../../test/window-replay.mjs';
import {loop} from '../../test/replay-fixtures.mjs';

const page = 4096, hit = 2, foreign = 4, region = 8, publish = 32;

// Inspect the exact encodings in this fixture. A stale op number can
// silently dispatch through the interpreter and still give correct results.
function guards(mem, cpu, bytes) {
  const values = [];
  const read = (lo, hi) => bytes.subarray(lo, hi).reduceRight((n, b) => (n << 7) | (b & 127), 0) >>> 0;
  for (let i = 0; i < bytes.length; i++) {
    // i32.load align=2 offset / i32.const (5 padded bytes) / i32.ne
    if (bytes[i] !== 0x28 || bytes[i + 1] !== 2) continue;
    let end = i + 2;
    while (bytes[end++] & 128) {}
    if (bytes[end] !== 0x41 || bytes[end + 6] !== 0x47) continue;
    const offset = read(i + 2, end);
    const op = read(end + 1, end + 6);
    assert.equal(op, mem.readUInt32LE(cpu.addr + offset), 'stale local op number');
    values.push({offset, op});
  }
  assert.equal(values.length, 2, 'expected a two-member region');
  return values;
}

function checkAllocator(bytes) {
  // local.get x / i64.load align=3 register offset / local.set home
  function home(r) {
    const at = bytes.indexOf(Buffer.from([0x20, 0, 0x29, 3, 8 * r, 0x21]));
    assert(at > 0, 'missing local load for X' + r);
    return bytes[at + 6];
  }
  assert.notEqual(home(10), home(11));
  assert.equal(home(10), home(12), 'disjoint lifetimes did not share a slot');
  assert.equal(home(11), home(13));
  // Both members consult bit 16 (first region address slot) in l_g.
  // i64.const 65536 / i64.and / i64.eqz / if void
  const guard = Buffer.from([0x42, 0x80, 0x80, 4, 0x83, 0x50, 0x04, 0x40]);
  const first = bytes.indexOf(guard);
  assert(first > 0 && bytes.indexOf(guard, first + guard.length) > first, 'no shared indexed check');
}

function exercise(module, shared, policy, v2, collide, cold = false) {
  const coordination = shared && policy.multicore;
  let active;
  const env = {host_write() { assert.fail('unexpected output'); }, host_now_ns() { return 0; }};
  const unkernel = {
    kw_host_jit_caps: () => active.jit.imports.kw_host_jit_caps() | 4 | (shared ? 8 : 0) | (v2 ? 256 : 0),
    kw_host_jit_compile(ptr, len, slot, flags) {
      const index = typeof table.length === 'bigint' ? BigInt(slot) : slot;
      const stub = active.slots.get(slot)?.stub ?? table.get(index);
      const rc = active.jit.imports.kw_host_jit_compile(ptr, len, slot, flags);
      assert.equal(rc, 0);
      assert(!(flags & foreign) || flags & hit);
      if (!coordination) assert.equal(flags, 1, 'unexpected template flag in control');
      active.slots.set(slot, {index, stub, fn: table.get(index)});
      active.installs.push({flags, bytes: Buffer.from(mem.subarray(Number(ptr), Number(ptr + len)))});
      return rc;
    },
    kw_host_jit_free(slot) {
      assert(active.slots.delete(slot));
      active.jit.imports.kw_host_jit_free(slot);
    },
  };
  const {exports: api} = new WebAssembly.Instance(module, {env, unkernel});
  const table = api.__indirect_function_table;
  const mem = Buffer.from(api.memory.buffer);
  const bytes = 36 << 20;
  const start = Number(api.kwh_buf(BigInt(bytes)));
  const fixture = loop();
  fixture.map.set(2, [0, 0xd7]); // A writable alias of the executable frame.
  fixture.map.set(3, [1, 0xd7]);
  fixture.map.set(9, [2, 0x5b]); // CPU B's same-set conflict.
  fixture.pages.push({start: new Uint8Array(page)}, {start: new Uint8Array(page)});
  const tables = new Uint8Array(prepareWindow(fixture).tables.buffer);
  function select(cpu) {
    if (active === cpu) return;
    if (active) for (const s of active.slots.values()) table.set(s.index, s.stub);
    for (const s of cpu.slots.values()) table.set(s.index, s.fn);
    active = cpu;
  }

  function processor(i) {
    const addr = Math.ceil(start / page) * page + i * (12 << 20);
    const regs = addr + (9 << 20), ram = regs + page, code = ram + 512 * page;
    const end = code + fixture.pages.length * page;
    assert(start && end <= start + bytes && end <= mem.length);
    const cpu = {addr, regs, code, end, jit: makeJit(true, false), slots: new Map(), installs: []};
    cpu.jit.attach(api);
    select(cpu);
    api.kw_cpu_init(BigInt(addr), 9n << 20n);
    mem.writeBigUInt64LE(BigInt(ram), addr);
    mem.set(tables, ram);
    api.kw_set_pgd(BigInt(addr), 0n);
    const put = (off, ...words) => words.forEach((op, k) => mem.writeUInt32LE(op, code + off + k * 4));
    // ADD X2,X10,X11 / LDR X0,[X8,X4,LSL #3] / CBNZ X14,B / B 0x4000
    // ADD X3,X12,X13 / LDR X1,[X8,X4,LSL #3] / B 0x4000
    put(0, 0x8b0b0142, 0xf8647900, 0xb50000ce, 0x14000bfd);
    put(32, 0x8b0d0183, 0xf8647901, 0x14000bf6);
    put(128, 0xb90000e5, 0x17ffffdf); // STR W5,[X7] via alias, B to A
    put(2 * page + 4, 0x91000908, 0x17fff3ff); // unrelated ADD; B 0x6000
    mem.writeBigUInt64LE(BigInt(i * 123 + 7), code + page + 8);
    return cpu;
  }
  const a = processor(0), b = processor(1), ref = processor(2);
  function run(cpu, pc, budget, index, take, patch) {
    select(cpu);
    mem.fill(0, cpu.regs, cpu.regs + 800);
    const reg = (r, value) => mem.writeBigUInt64LE(BigInt(value), cpu.regs + r * 8);
    reg(32, pc); reg(4, index); reg(5, patch); reg(7, 8192); reg(8, 12288);
    reg(10, 3); reg(11, 5); reg(12, 29); reg(13, 31); reg(14, take);
    mem.writeBigUInt64LE(BigInt(budget), cpu.addr + 24);
    mem.writeBigUInt64LE(123n, cpu.addr + 32);
    const execute = cpu === ref ? api.kw_debug_run_ref : api.kw_run;
    execute(BigInt(cpu.addr), BigInt(cpu.regs));
    return Buffer.concat([mem.subarray(cpu.regs, cpu.regs + 800), mem.subarray(cpu.addr + 24, cpu.addr + 64), mem.subarray(cpu.code, cpu.end)]);
  }
  function check(cpu, pc = 4096, budget = 6, index = 1, take = 1, patch = 0) {
    const prior = cpu.installs.length;
    mem.copy(mem, ref.code, cpu.code, cpu.end);
    api.kw_set_pgd(BigInt(ref.addr), 0n);
    const expected = run(ref, pc, budget, index, take, patch);
    const actual = run(cpu, pc, budget, index, take, patch);
    const diff = actual.findIndex((byte, i) => byte !== expected[i]);
    assert.equal(diff, -1, 'register, PC, event or RAM mismatch at byte ' + diff);
    return cpu.installs.slice(prior);
  }
  // At 9 MiB 0x1000 and 0x9004 have the same four-way set. Warming the
  // latter changes both B's block displacement and its tenured op numbers.
  if (!cold) check(a);
  if (collide) check(b, 0x9004, 2);
  const consume = check(b);
  assert.equal(consume.length, 2);
  const installed = consume.map(x => x.bytes);
  if (cold) {
    assert(b.installs.every(x => !(x.flags & hit)), 'a fresh VM reused a template');
    return installed;
  }
  const source = guards(mem, a, a.installs.at(-1).bytes);
  const target = guards(mem, b, installed[1]);
  if (!v2 && policy.mode === 'proven') checkAllocator(installed[1]);
  if (collide) {
    assert(target.some(t => source.every(s => t.offset !== s.offset)), 'block collision did not move a guard');
    assert(target.every((t, i) => t.op !== source[i].op), 'expected different local op numbers');
  }
  if (coordination) {
    assert(a.installs.every(x => x.flags & publish));
    assert(consume[0].flags & foreign, 'missing single-block reuse');
    assert(consume[1].flags & region, 'missing region');
    assert.equal(Boolean(consume[1].flags & foreign), !(v2 && collide), 'unexpected v2 index match');
    // Bindings, TLB loads, hints and generation offsets must all match
    // completely independent emission on the receiving CPU.
    assert.deepEqual(installed, exercise(module, shared, policy, v2, collide, true));
  }
  for (const pc of [4096, 4128]) {
    for (let budget = 1; budget <= 8; ++budget) check(b, pc, budget);
    check(b, pc, 8, 512); // first access is to an unmapped page
    check(b, pc, 8, 1, 0);
  }
  // Patch ADD X2's shift through guest code and re-enter without a host flush.
  const changes = check(b, 4224, 8, 1, 1, 0x8b0b0542);
  assert(changes.length && changes.every(x => !(x.flags & hit)), 'stale code survived the guest store');
  assert.equal(mem.readUInt32LE(b.code), 0x8b0b0542);
  assert.equal(mem.readUInt32LE(a.code), 0x8b0b0142);
  check(a);
}

export function verifyRegions(module, shared, policy) {
  exercise(module, shared, policy, false, true);
  exercise(module, shared, policy, true, true);
  if (shared && policy.multicore) exercise(module, shared, policy, true, false);
}
