// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
import {readFile} from 'node:fs/promises';
import assert from 'node:assert/strict';
import {createEngine} from '../lib/index.mjs';

const fixture = process.argv[3] ?? 'integer';
if (!process.argv[2] || process.argv.length > 5 || !['integer', 'predicates'].includes(fixture))
  throw Error('Usage: node examples/compare-compiler.mjs control.wasm [integer|predicates] [candidate.wasm]');
const built = file => readFile(new URL('../zig-out/' + file, import.meta.url));
const elf = await built(fixture + '.elf');
const candidate = process.argv[4] ? await readFile(process.argv[4]) : await built('unoarm.wasm');
const results = {};
let expected;
for (const [name, wasm] of [['baseline', await readFile(process.argv[2])], ['optimized', candidate]]) {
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
