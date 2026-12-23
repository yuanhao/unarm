// SPDX-License-Identifier: GPL-2.0-or-later
// Compare short and sustained paths without a browser, network or page data.
// Run with npm run bench:warmup -- path/to/control.wasm after an SDK build.
import { readFile } from 'node:fs/promises';
import { strict as assert } from 'node:assert';
import { createEngine } from '../lib/index.mjs';

const read = file => readFile(new URL('../zig-out/' + file, import.meta.url));
const rounds = Number(process.env.ROUNDS ?? 6);
assert(Number.isSafeInteger(rounds) && rounds >= 2 && rounds % 2 === 0, 'Use an even number of ROUNDS');
if (process.argv.length !== 3) throw Error('Provide the control Wasm module path');
const control = await createEngine(await readFile(process.argv[2]));
const engines = [['control', control], ['candidate', await createEngine(await read('unoarm.wasm'))]];
const elf = await read('trace-warmup.elf');
const budget = 50_000_000;
const lengths = [512, 1088, 2048, 2112, 3072, 4096, 4224, 6144, 8192, 8448, 16384];
const median = values => {
  const sorted = values.toSorted((a, b) => a - b);
  return (sorted[(sorted.length >> 1) - 1] + sorted[sorted.length >> 1]) / 2;
};
for (const [index, iterations] of lengths.entries()) {
  // Select a row by argc. No code bytes are changed between cases.
  const argv = Array(index + 1).fill('guest');
  const { jit: unused, ...expected } = control.run(elf, { argv, mode: 'reference', budget });
  assert.equal(expected.exitCode, 0);
  assert.equal(expected.x[12], BigInt(iterations * 32));
  const records = [];
  for (let round = -1; round < rounds; round++) {
    const pair = {};
    for (const [label, engine] of round % 2 ? engines.toReversed() : engines) {
      const guest = engine.load(elf, { argv, mode: 'jit', chain: true });
      const start = performance.now();
      const { jit, ...state } = guest.step(budget);
      const ms = performance.now() - start;
      assert.equal(jit.failures, 0);
      assert.deepEqual({ ...state, ...guest.output() }, expected);
      pair[label] = { ms, compiled: jit.compiled, bytes: jit.bytes };
    }
    if (round >= 0) records.push(pair);
  }
  const ratio = median(records.map(({ candidate, control }) => candidate.ms / control.ms));
  console.log(JSON.stringify({
    iterations, instructions: Number(expected.instructions),
    medianPairedChangePct: Math.round(10000 * (ratio - 1)) / 100, records,
  }));
}
