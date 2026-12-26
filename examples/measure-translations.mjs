// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
// Match all visible results for each layout and execution mode. The
// conflict case intentionally maps three pages into two ways on the
// 256-set control. Use application tests for end-to-end effects.
import { readFile } from 'node:fs/promises';
import { strict as assert } from 'node:assert';
import { createEngine } from '../lib/index.mjs';

const read = file => readFile(new URL('../zig-out/' + file, import.meta.url));
const rounds = Number(process.env.ROUNDS ?? 8);
assert(Number.isSafeInteger(rounds) && rounds >= 2 && rounds % 2 === 0, 'Use an even number of ROUNDS');
if (!process.argv[2]) throw Error('Provide the path to the control Wasm module');
const engines = [
  ['control', await createEngine(await readFile(process.argv[2]))],
  ['candidate', await createEngine(await read('unoarm.wasm'))],
];
const loops = 1n << 20n;
for (const mode of ['decoded', 'jit']) {
  for (const layout of ['spread', 'conflict']) {
    const name = mode + '-' + layout;
    const instructions = 8n * loops + 4n;
    const elf = await read('translations-' + layout + '.elf');
    let first;
    const ratios = [];
    for (let round = -1; round < rounds; round++) {
      const times = {};
      for (const [label, engine] of round % 2 ? engines.toReversed() : engines) {
        const guest = engine.load(elf, { argv: ['translations'], mode, chain: true });
        const start = performance.now();
        const state = guest.step(Number(instructions));
        times[label] = performance.now() - start;
        assert.equal(state.exitCode, 0);
        assert.equal(state.instructions, instructions);
        assert.equal(state.x[19], loops * 7n);
        assert.equal(state.jit.compiled > 0, mode === 'jit');
        assert.equal(state.jit.failures, 0);
        const {jit, ...regs} = state;
        const snapshot = {...regs, ...guest.output()};
        first ??= snapshot;
        assert.deepEqual(snapshot, first);
      }
      if (round < 0) continue;
      console.log(JSON.stringify({name, round, ...times}));
      ratios.push(times.candidate / times.control);
    }
    ratios.sort((a, b) => a - b);
    const mid = ratios.length / 2;
    console.log(JSON.stringify({name, pairedElapsedChangePct: 100 * ((ratios[mid - 1] + ratios[mid]) / 2 - 1)}));
  }
}
