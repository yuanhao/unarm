// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
// node test/multicore.mjs [--control] [path/to/unoarm.wasm]
// The SDK owns its memory. Alternate two ABI CPUs in that memory, then
// repeat in an independently instantiated worker VM. This tests template
// ownership and patching, not simultaneous publication by racing threads.
import assert from 'node:assert/strict';
import {readFile} from 'node:fs/promises';
import {Worker, isMainThread, parentPort, workerData} from 'node:worker_threads';
import {once} from 'node:events';
import {fileURLToPath} from 'node:url';
import {makeJit} from '../lib/jit.mjs';
import {prepareWindow} from './window-replay.mjs';
import {loop} from './replay-fixtures.mjs';

const hit = 2, foreign = 4, region = 8;
const page = 4096, work = 524288;

async function exercise({path, control, cold = false}) {
  const module = await WebAssembly.compile(await readFile(path));
  let active;
  const installs = [], regions = [], consumer = [];
  const env = {
    host_write() { throw Error('unexpected guest output'); },
    host_now_ns() { throw Error('unexpected guest time request'); },
  };
  // The SDK exposes one table. Swap the occupied slots on each CPU switch
  // so an old install from another CPU can never satisfy a call by accident.
  const unkernel = {
    kw_host_jit_caps: () => active.jit.imports.kw_host_jit_caps(),
    kw_host_jit_compile(ptr, len, slot, flags) {
      const index = typeof table.length === 'bigint' ? BigInt(slot) : slot;
      const stub = active.slots.get(slot)?.stub ?? table.get(index);
      const rc = active.jit.imports.kw_host_jit_compile(ptr, len, slot, flags);
      assert.equal(rc, 0, 'Wasm compilation or installation failed');
      assert(!(flags & foreign) || (flags & hit), 'foreign without a template hit');
      active.slots.set(slot, {index, stub, fn: table.get(index)});
      installs.push(flags);
      if (active === b) consumer.push(mem.slice(Number(ptr), Number(ptr) + Number(len)).toString('hex'));
      if (flags & region) regions.push(Buffer.from(mem.subarray(Number(ptr), Number(ptr) + Number(len))));
      return rc;
    },
    kw_host_jit_free(slot) {
      assert(active.slots.delete(slot), 'free of unowned slot');
      active.jit.imports.kw_host_jit_free(slot);
    },
  };
  const {exports: api} = new WebAssembly.Instance(module, {env, unkernel});
  const table = api.__indirect_function_table;
  const mem = Buffer.from(api.memory.buffer);
  assert.equal(api.kw_abi_version(), 7);
  const bytes = 36 << 20;
  const start = Number(api.kwh_buf(BigInt(bytes)));
  const fixture = loop();
  fixture.map.set(2, [0, 0xd7]); // Writable alias of the executable frame.
  fixture.map.set(3, [1, 0xd7]);
  fixture.map.set(9, [2, 0x5b]); // Colliding code at 0x9004, separate frame.
  fixture.pages.push({start: new Uint8Array(page)}, {start: new Uint8Array(page)});
  const tables = new Uint8Array(prepareWindow(fixture).tables.buffer);
  function select(cpu) {
    if (active === cpu) return;
    if (active) for (const s of active.slots.values()) table.set(s.index, s.stub);
    for (const s of cpu.slots.values()) table.set(s.index, s.fn);
    active = cpu;
  }

  function processor(id) {
    const addr = Math.ceil(start / page) * page + id * (12 << 20);
    const regs = addr + (9 << 20); // KW_CPU_SIZE, include/kw_emu.h
    const ram = regs + page, code = ram + 512 * page, data = code + page;
    const end = code + fixture.pages.length * page;
    assert(start && end <= start + bytes && end <= mem.length);
    // Feature probes also update VM-wide state. Give the reference CPU
    // identical caps and bypass its JIT via kw_debug_run_ref below.
    const cpu = {addr, regs, code, data, end, jit: makeJit(true, true), slots: new Map()};
    cpu.jit.attach(api);
    select(cpu);
    api.kw_cpu_init(BigInt(addr));
    mem.writeBigUInt64LE(BigInt(ram), addr);
    mem.set(tables, ram);
    api.kw_set_pgd(BigInt(addr), 0n);
    const put = (off, ...words) => words.forEach((op, i) => mem.writeUInt32LE(op, code + off + 4 * i));
    // Two hot blocks. BR X10 and BR X11 keep the decoder from following
    // either edge. Each lap increments this CPU's private data word.
    put(0, 0xf9400020, 0x91000400, 0xf9000020, 0xd61f0140); // LDR, ADD #1, STR, BR
    put(32, 0x8b000084, 0xca0000a5, 0xf10004c6, 0xd61f0160); // ADD, EOR, SUBS, BR
    put(128, 0xb9000043, 0x17ffffdf); // STR W3,[X2] through the alias, B to entry
    put(256, 0x910004e7, 0x17ffffff); // ADD X7,X7,#1 and loop
    put(0x5c4, 0x91000d29, 0x17ffffff); // ADD X9,X9,#3 and loop
    put(2 * page + 4, 0x91000908, 0x17ffffff); // unrelated ADD X8,X8,#2 and loop
    mem.writeBigUInt64LE(BigInt(id * 123 + 7), data);
    return cpu;
  }

  const a = processor(0), b = processor(1), ref = processor(2);
  function execute(cpu, n) {
    select(cpu);
    mem.writeBigUInt64LE(BigInt(n), cpu.addr + 24);
    mem.writeBigUInt64LE(123n, cpu.addr + 32);
    const run = cpu === ref ? api.kw_debug_run_ref : api.kw_run;
    assert.equal(run(BigInt(cpu.addr), BigInt(cpu.regs)), 0, 'expected budget stop');
    assert.equal(mem.readBigUInt64LE(cpu.addr + 24), 0n);
    assert.equal(mem.readBigUInt64LE(cpu.addr + 32), 123n + BigInt(n));
    return Buffer.concat([mem.subarray(cpu.regs, cpu.regs + 800),
      mem.subarray(cpu.addr + 40, cpu.addr + 64), mem.subarray(cpu.code, cpu.end)]);
  }

  function check(name, cpu, pc, n = work, patch = 0) {
    const old = installs.length;
    const data = mem.readBigUInt64LE(cpu.data);
    const reg = (i, value) => mem.writeBigUInt64LE(BigInt(value), cpu.regs + 8 * i);
    reg(32, 4096 + pc);
    reg(1, 12288);
    reg(2, 8196);
    reg(3, patch);
    reg(10, 4128);
    reg(11, 4096);
    mem.copy(mem, ref.regs, cpu.regs, cpu.regs + 800);
    mem.copy(mem, ref.code, cpu.code, cpu.end);
    api.kw_set_pgd(BigInt(ref.addr), 0n);
    const expected = execute(ref, n);
    assert.equal(installs.length, old, 'reference path compiled code');
    const actual = execute(cpu, n);
    const diff = actual.findIndex((byte, i) => byte !== expected[i]);
    assert.equal(diff, -1, name + ': register, event or RAM mismatch at byte ' + diff);
    if (patch) assert.equal(mem.readUInt32LE(cpu.code + 4), patch, name);
    if (pc === 0 || patch) {
      // STR is instruction three of an eight-instruction lap. A patch
      // executes its two-instruction store/branch before the first lap.
      const stores = Math.floor((n - (patch ? 2 : 0) + 5) / 8);
      const add = mem.readUInt32LE(cpu.code + 4) === 0x91000400 ? 1 : 7;
      assert.equal(mem.readBigUInt64LE(cpu.data), data + BigInt(stores * add), name);
    }
    return installs.slice(old);
  }

  // A stale guard can silently return to the dispatcher and still produce
  // correct results. Inspect checkedEntry's two actual guards in this SDK
  // fixture: i32.load align=2 offset ; i32.const (5 bytes) ; i32.ne.
  function guards(cpu, bytes) {
    const values = [];
    const read = (lo, hi) => bytes.subarray(lo, hi).reduceRight((n, b) => (n << 7) | (b & 127), 0) >>> 0;
    for (let i = 0; i < bytes.length; i++) {
      if (bytes[i] !== 0x28 || bytes[i + 1] !== 2) continue;
      let end = i + 2;
      while (bytes[end++] & 128) {}
      if (bytes[end] !== 0x41 || bytes[end + 6] !== 0x47) continue;
      const offset = read(i + 2, end);
      const op = read(end + 1, end + 6);
      assert.equal(op, mem.readUInt32LE(cpu.addr + offset), 'stale local op number');
      values.push({offset, op});
    }
    assert.equal(values.length, 2, 'expected two checked region entries');
    return values;
  }

  // Both independent loops have primary template index 175. They must
  // coexist before CPU B has compiled either one. A direct-mapped bank
  // would evict the first loop when the second one is published.
  const primary = pc => Number(BigInt.asUintN(64, BigInt(pc) * 0x9e3779b97f4a7c15n) >> 56n);
  assert.equal(primary(0x1100), primary(0x15c4));
  if (!cold) {
    for (const pc of [256, 0x5c4]) {
      const first = check('producer', a, pc);
      assert(first.length && !(first[0] & (hit | foreign)), 'expected a cold first install');
    }
  }
  // blockSet hashes (pc >> 2 ^ pc >> 15) & 8191. Only B warms 0x9004
  // first, occupying the way A used for 0x1000 and shifting B's op arena.
  const unrelated = check('same-set consumer warmup', b, 0x9004 - 0x1000);
  assert(unrelated.length && unrelated.every(f => !(f & hit)), 'unrelated code reused a template');
  const single = check('consumer', b, 256);
  const colliding = check('colliding consumer', b, 0x5c4);
  const producer = cold ? [] : check('producer region', a, 0);
  const original = regions.at(-1);
  const multi = check('consumer region', b, 0);
  const relocated = regions.at(-1);
  if (cold) {
    assert([...single, ...colliding, ...multi].every(f => !(f & hit)), 'consumer-only VM had a warm entry');
    return consumer;
  }
  if (!control) {
    for (const flags of [single, colliding]) {
      assert(flags.some(f => (f & foreign) && !(f & region)), 'no cross-CPU single-block reuse: ' + flags);
    }
    assert(producer.some(f => (f & region) && !(f & hit)), 'no cold producer region: ' + producer);
    // The consumer had already tenured an extra block. Both local entry
    // guards must be patched to different op indices before installation.
    const source = guards(a, original), target = guards(b, relocated);
    assert(target.some(t => source.every(s => t.offset !== s.offset)), 'block collision did not move a guard');
    assert(target.every((t, i) => t.op !== source[i].op), 'producer op numbers survived relocation');
    assert(multi.some(f => (f & foreign) && (f & region)), 'no cross-CPU region reuse: ' + multi);
  }
  // The receiving CPU must get exactly the same Wasm, down to every
  // generation offset, as an independent VM with no producer at all.
  if (!control) assert.deepEqual(consumer, await exercise({path, control, cold: true}));
  // Perform a guest store and re-enter the compiled code without a host flush.
  const changed = check('rewrite #1 to #7', b, 128, work + 2, 0x91001c00);
  assert(changed.length && !(changed[0] & hit), 'modified region reused the old template');
  assert.equal(mem.readUInt32LE(a.code + 4), 0x91000400, 'peer code changed');
  check('original after peer rewrite', a, 0, 4099);
  check('patched after CPU switch', b, 0, 4103);
  check('restore #1', b, 128, work + 2, 0x91000400);
  check('original after peer restore', a, 0, 4101);
  assert(single.length && colliding.length && multi.length, 'all consumer cases must reach the JIT');
  if (control) {
    assert(installs.every(f => !(f & (hit | foreign))), 'unexpected template reuse in control');
  }
  return {installs: installs.length, foreign: installs.filter(f => f & foreign).length,
    regions: installs.filter(f => f & region).length, a: mem.readBigUInt64LE(a.data), b: mem.readBigUInt64LE(b.data)};
}

if (isMainThread) {
  const control = process.argv.includes('--control');
  const args = process.argv.slice(2).filter(s => s !== '--control');
  assert(args.length <= 1, 'Usage: node test/multicore.mjs [--control] [path/to/unoarm.wasm]');
  const sdk = control ? '../zig-out/unoarm.wasm' : '../zig-out/multicore/unoarm.wasm';
  const path = args[0] ?? fileURLToPath(new URL(sdk, import.meta.url));
  const result = await exercise({path, control});
  const worker = new Worker(new URL(import.meta.url), {workerData: {path, control}});
  let isolated;
  worker.once('message', row => { isolated = row; });
  assert.equal((await once(worker, 'exit'))[0], 0);
  assert.deepEqual(isolated, result, 'fresh worker VM differed');
  console.log(control ? 'multicore control' : 'multicore translation reuse', result, 'two isolated VMs');
} else {
  parentPort.postMessage(await exercise(workerData));
}
