// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
import {readFile} from 'node:fs/promises';
import assert from 'node:assert/strict';
import {createEngine} from '../lib/index.mjs';

if (!process.argv[2]) throw Error('Pass the baseline unoarm.wasm built with -Dunoarm-optimize=false');
const built = file => readFile(new URL('../zig-out/' + file, import.meta.url));
const elf = await built('integer.elf');
const results = {};
let expected;
for (const [name, wasm] of [['baseline', await readFile(process.argv[2])], ['optimized', await built('unoarm.wasm')]]) {
  const {jit, ...result} = (await createEngine(wasm)).run(elf);
  assert.equal(result.exitCode, 0);
  assert.equal(jit.failures, 0);
  assert.ok(jit.compiled > 0);
  expected ??= result;
  assert.deepEqual(result, expected);
  results[name] = {modules:jit.compiled, bytes:jit.bytes};
}
assert.equal(results.baseline.modules, results.optimized.modules);
assert.ok(results.optimized.bytes < results.baseline.bytes);
console.log(JSON.stringify(results));
