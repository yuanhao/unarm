// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
import assert from 'node:assert/strict';
import {readFile} from 'node:fs/promises';
import {createReplay, prepareWindow} from '../test/window-replay.mjs';
import {compareScan} from '../test/replay-fixtures.mjs';

const local = new URL('../zig-out/unoarm.wasm', import.meta.url);
const args = process.argv.slice(2);
assert(args.length <= 2, 'Expected optional control and candidate SDK paths');
const modules = await Promise.all([args[0] ?? local, args[1] ?? local].map(async path =>
  WebAssembly.compile(await readFile(path))));
const rounds = Number(process.env.ROUNDS ?? 8);
assert(Number.isInteger(rounds) && rounds >= 2 && rounds <= 100 && rounds % 2 === 0,
  'Use an even number of rounds between 2 and 100');
const layouts = [[1, 'mixed'], [5, 'early'], [5, 'mixed'], [5, 'miss'],
  [12, 'mixed'], [12, 'miss'], [24, 'mixed'], [24, 'miss']];

function measure(engine, plan) {
  let ms = 0, instructions = 0;
  for (let i = 0; i < 8; ++i) {
    const r = engine.step(plan);
    assert.equal(r.modules, 0);
    ms += r.ms;
    instructions += r.instructions;
  }
  return {ms, instructions};
}

for (const [width, pattern] of layouts) {
  const plan = prepareWindow(compareScan(width, pattern));
  for (const module of modules) {
    const reference = createReplay(module, 'reference');
    try { reference.step(plan); } finally { reference.close(); }
  }
  const engines = modules.map(module => createReplay(module, 'decoded'));
  const pairs = [];
  try {
    for (let r = -2; r < rounds; ++r) {
      const row = [];
      for (const i of (r % 2 ? [1, 0] : [0, 1])) row[i] = measure(engines[i], plan);
      assert.equal(row[0].instructions, row[1].instructions);
      if (r >= 0) pairs.push(row);
    }
  } finally {
    for (const engine of engines) engine.close();
  }
  const ratios = pairs.map(([a, b]) => b.ms / a.ms).sort((a, b) => a - b);
  const median = (ratios[rounds / 2 - 1] + ratios[rounds / 2]) / 2;
  console.log(JSON.stringify({width, pattern, pairedPercent: 100 * (median - 1), pairs}));
}
