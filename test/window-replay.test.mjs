// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
import test from 'node:test';
import assert from 'node:assert/strict';
import {readFile} from 'node:fs/promises';
import {createReplay, prepareWindow} from './window-replay.mjs';
import {alias, compareScan, dispatchRing, fault, fixedRing, loop, mixedRing, syscall, spanLoop, transferRing} from './replay-fixtures.mjs';

const sdk = process.env.UNOARM_TEST_IR === '1' ? '../zig-out/ir/unoarm.wasm' : '../zig-out/unoarm.wasm';
const module = await WebAssembly.compile(await readFile(new URL(sdk, import.meta.url)));

for (const mode of ['reference', 'decoded', 'jit']) {
  test(mode + ' reproduces page aliases, faults, system calls and exact budgets', () => {
    const engine = createReplay(module, mode);
    try {
      const wrapped = loop(11);
      wrapped.ic = 0xffffffffffffffffn;
      const windows = [loop(), loop(), loop(127), alias(), fault(), syscall(), wrapped, spanLoop(2049, 64, 2100), spanLoop(2049, 33, 241), spanLoop(2 ** 35, 7, 57)].map(prepareWindow);
      let result;
      for (const w of windows) {
        result = engine.step(w);
        assert.equal(result.instructions, w.n);
      }
      assert.equal(result.modules > 0, mode === 'jit');
    } finally {
      engine.close();
    }
    assert.throws(() => engine.step(prepareWindow(alias())), /closed/);
  });
}

test('mismatches are rejected without logging guest bytes', () => {
  const engine = createReplay(module, 'reference');
  try {
    for (const [field, damage] of [
      ['register', w => { w.after[319] ^= 1; }],
      ['budget', w => { --w.n; }],
      ['exit', w => { w.event[16] ^= 1; }],
      ['page', w => { w.pages[1].end[12] ^= 1; }],
      ['page', w => { w.pages[0].end = new Uint8Array(4096); }]
    ]) {
      const w = alias();
      damage(w);
      assert.throws(() => engine.step(prepareWindow(w)), new RegExp(field + ' mismatch'));
    }
  } finally { engine.close(); }
});

test('reject invalid frame references, permissions and virtual addresses', () => {
  for (const [key, frame, flags, reason] of [[2, 2, 0x53, /frame index/], [2, 1, 0x55, /permissions/],
    [2, 1, 0x43, /permissions/], [2 ** 36, 1, 0x53, /virtual page/]]) {
    const w = alias();
    w.map.set(key, [frame, flags]);
    assert.throws(() => prepareWindow(w), reason);
  }
  const sparse = loop();
  for (let i = 0; i < 384; ++i) sparse.map.set(i * 2 ** 27, [0, 0x53]);
  assert.throws(() => prepareWindow(sparse), /window size/);
  sparse.map.delete(1);
  assert.throws(() => prepareWindow(sparse), /page tables/);
});

test('cross-page dispatch rings agree across layouts and execution tiers', () => {
  for (const mode of ['reference', 'decoded', 'jit']) {
    const engine = createReplay(module, mode);
    try {
      for (const pages of [16, 256, 16]) {
        const plan = prepareWindow(dispatchRing(pages));
        assert.equal(plan.frames.length, pages);
        assert.equal(engine.step(plan).instructions, 163200);
      }
    } finally { engine.close(); }
  }
  for (const args of [[15, 1], [16, 0], [256, 307], [256, 1.5]]) {
    assert.throws(() => dispatchRing(...args), /ring dimensions/);
  }
});

test('each ring visits all 256 blocks with the same length distribution', () => {
  for (const pages of [16, 256]) {
    const w = dispatchRing(pages, 1);
    const seen = new Set(), bands = Array(7).fill(0);
    let pc = 4096;
    for (let i = 0; i < 256; ++i) {
      assert(!seen.has(pc));
      seen.add(pc);
      const vpn = Math.floor(pc / 4096);
      const data = new DataView(w.pages[w.map.get(vpn)[0]].start.buffer);
      let n = 1;
      while (data.getUint32(pc % 4096, true) === 0x91000400) {
        ++n;
        pc += 4;
        assert(n <= 64 && Math.floor(pc / 4096) === vpn);
      }
      const branch = data.getUint32(pc % 4096, true);
      assert.equal(branch >>> 26, 5);
      pc += (branch << 6) >> 4;
      assert.notEqual(Math.floor(pc / 4096), vpn);
      bands[Math.floor(Math.log2(n))] += n;
    }
    assert.equal(pc, 4096);
    assert.deepEqual(bands, [13, 95, 391, 744, 934, 703, 384]);
  }
});

test('mixed ring preserves the data page and never executes the untaken syscall', () => {
  for (const mode of ['reference', 'decoded', 'jit']) {
    const engine = createReplay(module, mode);
    try {
      for (const turns of [1, 50, 3]) {
        const plan = prepareWindow(mixedRing(turns));
        assert.equal(plan.frames.length, 257);
        assert.equal(engine.step(plan).instructions, 3264 * turns);
      }
    } finally { engine.close(); }
  }
  assert.throws(() => mixedRing(307), /ring dimensions/);
});

test('fixed ring changes block count at the same PCs and retired instruction count', () => {
  for (const mode of ['reference', 'decoded', 'jit']) {
    const engine = createReplay(module, mode);
    try {
      for (const length of [1, 2, 4, 8, 16, 32]) {
        const w = fixedRing(length);
        assert.equal(new DataView(w.after.buffer).getBigUint64(0, true), BigInt(131072 - 131072 / length));
        assert.equal(engine.step(prepareWindow(w)).instructions, 131072);
      }
    } finally { engine.close(); }
  }
  for (const length of [0, 3, 64, 1.5]) assert.throws(() => fixedRing(length), /fixed ring length/);
});

test('compiled transfers preserve register targets, page changes and partial budgets', () => {
  for (const kind of ['direct', 'register', 'mixed']) {
    for (const mode of ['reference', 'decoded', 'jit']) {
      const engine = createReplay(module, mode);
      try {
        for (const offset of [0, 1, 3, 4, 17, 31]) {
          const w = transferRing(8, 4, kind, offset);
          const got = engine.step(prepareWindow(w));
          assert.equal(got.instructions, w.n);
          if (mode === 'jit' && offset === 31) assert(got.modules > 0);
        }
      } finally { engine.close(); }
    }
  }
  for (const args of [[1, 4, 'direct'], [25, 4, 'register'], [8, 33, 'mixed'],
    [8, 0, 'register'], [8, 4, 'other'], [8, 4, 'mixed', 32], [8, 4, 'direct', -1]]) {
    assert.throws(() => transferRing(...args), /transfer ring parameters/);
  }
});

test('comparison chains keep flags, totals and the exact loop budget across tiers', () => {
  for (const mode of ['reference', 'decoded', 'jit']) {
    const engine = createReplay(module, mode);
    try {
      for (const pattern of ['early', 'mixed', 'miss']) {
        for (const width of [1, 7, 24]) {
          for (const count of [1, 2, 255, 257, 12288]) {
            const w = compareScan(width, pattern, count);
            const result = engine.step(prepareWindow(w));
            assert.equal(result.instructions, w.n);
            if (mode !== 'jit') assert.equal(result.modules, 0);
          }
        }
      }
    } finally { engine.close(); }
  }
  assert.throws(() => compareScan(25, 'mixed'), RangeError);
  assert.throws(() => compareScan(2, 'other'), RangeError);
  assert.throws(() => compareScan(1, 'miss', 16385), RangeError);
});
