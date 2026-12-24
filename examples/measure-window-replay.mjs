// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
import assert from 'node:assert/strict';
import {readFile} from 'node:fs/promises';
import {createReplay, prepareWindow} from '../test/window-replay.mjs';
import {alias, dispatchRing, fault, fixedRing, mixedRing, spanLoop, syscall} from '../test/replay-fixtures.mjs';

const local = new URL('../zig-out/unoarm.wasm', import.meta.url);
const load = async path => WebAssembly.compile(await readFile(path));
const dispatch = process.argv[2] === '--dispatch';
const args = process.argv.slice(dispatch ? 3 : 2);
assert(args.length <= 2, 'Expected optional control and candidate SDK paths');
const engines = [await load(args[0] ?? local), await load(args[1] ?? local)];
const rounds = Number(process.env.ROUNDS ?? 8);
assert(Number.isSafeInteger(rounds) && rounds >= 2 && rounds <= 100 && rounds % 2 === 0,
  'Use an even number of rounds between 2 and 100');
const median = xs => {
  const values = xs.slice().sort((a, b) => a - b);
  return (values[values.length / 2 - 1] + values[values.length / 2]) / 2;
};

function measure(module, mode, plans, passes) {
  const engine = createReplay(module, mode);
  try {
    let ms = 0, instructions = 0, modules = 0;
    for (let i = 0; i < passes; ++i) {
      for (const plan of plans) {
        const sample = engine.step(plan);
        ms += sample.ms;
        instructions += sample.instructions;
        modules = sample.modules;
      }
    }
    return {ms, instructions, modules};
  } finally { engine.close(); }
}

function benchmark(cases, repeats, label = {}) {
  const plans = cases.map(prepareWindow);
  // Verify the fixture against both reference interpreters before timing.
  for (const module of engines) measure(module, 'reference', plans, 1);
  for (const mode of ['decoded', 'jit']) {
    for (const passes of repeats) {
      const pairs = [];
      for (let i = -1; i < rounds; ++i) {
        const row = [];
        for (const j of i % 2 ? [1, 0] : [0, 1]) row[j] = measure(engines[j], mode, plans, passes);
        assert.equal(row[0].instructions, row[1].instructions);
        if (i >= 0) pairs.push(row);
      }
      console.log(JSON.stringify({
        ...label, mode, passes, rounds, instructions: pairs[0][0].instructions,
        medianMs: [0, 1].map(j => median(pairs.map(row => row[j].ms))),
        modules: [0, 1].map(j => median(pairs.map(row => row[j].modules))),
        pairedPercent: median(pairs.map(([a, b]) => 100 * (b.ms / a.ms - 1))),
        wins: pairs.filter(([a, b]) => b.ms < a.ms).length
      }));
    }
  }
}

if (dispatch) {
  for (const pages of [16, 256]) benchmark([dispatchRing(pages)], [4, 48], {pages});
  for (const length of [1, 2, 4, 8, 16, 32]) {
    benchmark([fixedRing(length)], [5], {pages: 16, length, blocks: 131072 / length});
  }
  benchmark([mixedRing()], [4, 48], {pages: 256, mixed: true});
} else {
  const cases = [alias(), fault(), syscall()];
  for (let i = 0; i < 32; ++i) cases.push(spanLoop(3 + 29 * i, 2 + i * 2, 1024));
  benchmark(cases, [3, 12]);
}
