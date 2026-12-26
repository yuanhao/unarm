// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
// Alternate decoded engines on identical ELF inputs and compare architectural
// state and output after each instruction budget, including the warm-up.
import { readFile } from 'node:fs/promises';
import { strict as assert } from 'node:assert';
import { createEngine } from '../lib/index.mjs';

const read = file => readFile(new URL('../zig-out/' + file, import.meta.url));
const budget = Number(process.env.STEPS ?? 30_000_000);
const rounds = Number(process.env.ROUNDS ?? 6);
assert(Number.isSafeInteger(budget) && budget > 0, 'STEPS must be a positive integer');
assert(Number.isSafeInteger(rounds) && rounds >= 2 && rounds % 2 === 0, 'Use an even number of ROUNDS');
if (!process.argv[2]) throw Error('Provide the path to the control Wasm module');
const engines = [
  ['control', await createEngine(await readFile(process.argv[2]))],
  ['candidate', await createEngine(await read('unoarm.wasm'))],
];
const elf = await read('guest/a64/kbench.elf');
const median = xs => {
  const values = xs.toSorted((a, b) => a - b);
  return (values[values.length / 2 - 1] + values[values.length / 2]) / 2;
};
const names = ['mem', 'fib', 'fp', 'sha', 'interp'];
const observations = Object.fromEntries(names.map(name => [name, []]));
for (let round = -1; round < rounds; round++) {
  for (const name of names) {
    let first;
    const trial = {};
    for (const [label, engine] of round % 2 ? engines.toReversed() : engines) {
      const guest = engine.load(elf, { argv: ['kbench', name], mode: 'decoded' });
      const start = performance.now();
      const { jit, ...regs } = guest.step(budget);
      trial[label] = performance.now() - start;
      const state = { ...regs, ...guest.output() };
      assert.equal(jit.failures, 0);
      assert.equal(jit.compiled, 0);
      if (regs.exitCode === null) assert.equal(regs.instructions, BigInt(budget));
      else assert.equal(regs.exitCode, 0);
      first ??= state;
      assert.deepEqual(state, first, name + ' has divergent state');
    }
    if (round < 0) continue;
    observations[name].push(trial.candidate / trial.control);
    console.log(JSON.stringify({ round, name, instructions: Number(first.instructions), ...trial }));
  }
}
const ratios = names.map(name => median(observations[name]));
const overall = Math.exp(ratios.reduce((sum, r) => sum + Math.log(r), 0) / ratios.length);
console.log(JSON.stringify({
  pairedElapsedChangePct: Object.fromEntries(names.map((name, i) => [name, 100 * (ratios[i] - 1)])),
  geometricMeanChangePct: 100 * (overall - 1),
}));
