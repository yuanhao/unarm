// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
// Compile the engine with npm run build, then run zig build for the test ELFs.
import { readFile } from 'node:fs/promises';
import { strict as assert } from 'node:assert';
import { createEngine } from '../lib/index.mjs';

const read = path => readFile(new URL('../zig-out/' + path, import.meta.url));
const chain = process.env.CHAIN === '1';
const rounds = Number(process.env.ROUNDS ?? 4);
if (!Number.isSafeInteger(rounds) || rounds < 2) throw new RangeError('ROUNDS must be at least two');
const engines = [['unoarm', await createEngine(await read('unoarm.wasm'))]];
if (process.argv[2]) engines.push(['baseline', await createEngine(await readFile(process.argv[2]))]);
const check = {mem:'4dfffff921d3', fib:'cb228', fp:'c04a8f', sha:'e407a0e350162d1a', interp:'825bde13e5b06581'};
const elf = await read('guest/a64/kbench.elf');
const reference = new Map();
for (let round = 0; round < rounds; round++) {
  for (const [label, engine] of round % 2 ? [...engines].reverse() : engines) {
    for (const [name, expected] of Object.entries(check)) {
      const guest = engine.load(elf, {argv:['kbench', name], chain});
      const start = performance.now();
      const state = guest.step(10_000_000_000);
      const ms = performance.now() - start;
      const stdout = new TextDecoder().decode(guest.output().stdout).trim();
      assert.equal(state.exitCode, 0);
      assert.equal(stdout, name + ': ' + expected);
      assert.equal(state.jit.failures, 0);
      if (!reference.has(name)) reference.set(name, state.instructions);
      assert.equal(state.instructions, reference.get(name));
      console.log(JSON.stringify({round, label, name, ms, instructions:String(state.instructions),
        chaining:state.jit.chaining, compiled:state.jit.compiled, bytes:state.jit.bytes, arch:process.arch, node:process.version}));
    }
  }
}
