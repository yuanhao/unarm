// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
// Compare the work, including intermediate state. Use counters rather than
// a timing assertion to prove the admission policy actually changed.
import assert from 'node:assert/strict';
import {readFile} from 'node:fs/promises';
import {createEngine} from '../lib/index.mjs';

const read = file => readFile(new URL('../zig-out/' + file, import.meta.url));
const engines = new Map();
for (const name of ['default', 'baseline', 'adaptive']) {
  engines.set(name, await createEngine(await read((name === 'default' ? '' : name + '/') + 'unoarm.wasm')));
}
for (const fixture of ['sum', 'integer', 'predicates']) {
  const elf = await read(fixture + '.elf');
  const checkpoints = [8_000, 32_000, 178_000, 4_000_000];
  let expected;
  for (const [name, engine] of engines) {
    const guest = engine.load(elf, {deterministic:true});
    const states = [], modules = [];
    let prior = 0;
    for (const limit of checkpoints) {
      const {jit, ...state} = guest.step(limit - prior);
      assert.equal(jit.failures, 0);
      if (limit !== checkpoints.at(-1)) {
        assert.equal(state.instructions, BigInt(limit));
        assert.equal(state.exitCode, null);
      } else {
        assert.equal(state.exitCode, 0);
        assert.ok(jit.compiled > 0);
      }
      modules.push(jit.compiled);
      states.push({...state, ...guest.output()});
      prior = limit;
    }
    expected ??= states;
    assert.deepEqual(states, expected, fixture + ' state in ' + name);
    assert.equal(modules[0], 0);
    assert.equal(modules[1], fixture === 'sum' && name === 'adaptive' ? 1 : 0);
    console.log(fixture, name, 'compiled modules at', checkpoints.join('/'), 'instructions:', modules.join('/'));
  }
}
