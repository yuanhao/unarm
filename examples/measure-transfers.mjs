// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
import assert from 'node:assert/strict';
import {readFile} from 'node:fs/promises';
import {createReplay, prepareWindow} from '../test/window-replay.mjs';
import {transferRing} from '../test/replay-fixtures.mjs';

const local = new URL('../zig-out/unoarm.wasm', import.meta.url);
const args = process.argv.slice(2);
assert(args.length <= 2, 'Expected optional control and candidate SDK paths');
const modules = await Promise.all([args[0] ?? local, args[1] ?? local].map(async path =>
  WebAssembly.compile(await readFile(path))));
const rounds = Number(process.env.ROUNDS ?? 8);
assert(Number.isInteger(rounds) && rounds >= 2 && rounds <= 100 && rounds % 2 === 0,
  'Use an even number of rounds between 2 and 100');
function measure(module, plan) {
  const engine = createReplay(module);
  try {
    assert(engine.chaining, 'This benchmark requires Wasm tail calls');
    let installed = 0;
    for (let i = 0; i < 10; ++i) installed = engine.step(plan).modules;
    assert(installed > 0, 'No ARM64 translations installed during warmup');
    let ms = 0, instructions = 0, compiled = 0;
    for (let i = 0; i < 12; ++i) {
      const r = engine.step(plan);
      ms += r.ms;
      instructions += r.instructions;
      compiled = r.modules;
    }
    return {ms, instructions, installed, additional: compiled - installed};
  } finally { engine.close(); }
}
const layouts = [[8, 4, 'direct', 0], [8, 4, 'register', 3], [16, 8, 'mixed', 19],
  [16, 4, 'register', 0], [24, 4, 'mixed', 5], [24, 12, 'direct', 25], [24, 16, 'register', 55]];
for (const layout of layouts) {
  const plan = prepareWindow(transferRing(...layout));
  for (const module of modules) {
    const reference = createReplay(module, 'reference');
    try { reference.step(plan); } finally { reference.close(); }
  }
  const pairs = [];
  for (let r = -2; r < rounds; ++r) {
    const row = [];
    for (const i of (r % 2 ? [1, 0] : [0, 1])) row[i] = measure(modules[i], plan);
    assert.equal(row[0].instructions, row[1].instructions);
    if (r >= 0) pairs.push(row);
  }
  const ratios = pairs.map(([a, b]) => b.ms / a.ms).sort((a, b) => a - b);
  const median = (ratios[rounds / 2 - 1] + ratios[rounds / 2]) / 2;
  console.log(JSON.stringify({layout, pairedPercent: 100 * (median - 1), pairs}));
}
