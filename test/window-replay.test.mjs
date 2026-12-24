// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
import test from 'node:test';
import assert from 'node:assert/strict';
import {readFile} from 'node:fs/promises';
import {createReplay, prepareWindow} from './window-replay.mjs';
import {alias, fault, loop, syscall, spanLoop} from './replay-fixtures.mjs';

const module = await WebAssembly.compile(await readFile(new URL('../zig-out/unoarm.wasm', import.meta.url)));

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
