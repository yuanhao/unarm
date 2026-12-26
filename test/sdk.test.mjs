// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
import test from 'node:test';
import assert from 'node:assert/strict';
import {readFile} from 'node:fs/promises';
import {createEngine} from '../lib/index.mjs';

const read = file => readFile(new URL('../zig-out/' + file, import.meta.url));
const wasm = await read(process.env.UNOARM_TEST_IR === '1' ? 'ir/unoarm.wasm' : 'unoarm.wasm');
const engine = await createEngine(wasm);
const sum = await read('sum.elf');
const answer = 500000500000n;

test('all tiers agree on retired instructions, output and final state', () => {
  let baseline;
  for (const mode of ['jit', 'decoded', 'reference']) {
    const {jit, ...result} = engine.run(sum, {mode});
    assert.equal(result.exitCode, 0);
    assert.equal(result.syscalls, 2n);
    assert.equal(result.x[19], answer);
    assert.equal(result.x[20], 0n);
    assert.equal(new TextDecoder().decode(result.stdout), answer + '\n');
    assert.equal(result.stderr.length, 0);
    assert.equal(jit.failures, 0);
    assert.equal(jit.compiled > 0, mode === 'jit');
    baseline ??= result;
    assert.deepEqual(result, baseline);
  }
});
test('a guest can pause inside compiled code and resume independently', async () => {
  const instance = await createEngine(await WebAssembly.compile(wasm));
  const a = instance.load(sum), b = instance.load(sum);
  assert.equal(a.step().instructions, 1n);
  assert.equal(a.step().x[20], 1000000n);
  assert.equal(b.state().instructions, 0n);
  assert.equal(a.step(999998).instructions, 1000000n);
  assert.equal(a.state().exitCode, null);
  assert(a.state().jit.compiled > 0);
  assert.equal(b.step(4).x[19], 1000000n);
  assert.equal(a.step(3000000).x[19], answer);
  assert.equal(a.state().exitCode, 0);
  assert.equal(b.state().instructions, 4n);
  assert.throws(() => a.step(), /stopped/);
  const out = a.output();
  out.stdout.fill(0);
  assert.equal(a.output().stdout[0], 53);
});
test('budget and output caps', () => {
  const result = engine.run(sum, {budget: 4097});
  assert.equal(result.exitCode, null);
  assert.equal(result.instructions, 4097n);
  const g = engine.load(sum, {maxOutput: 4});
  for (const n of [0, -1, 0.1, Infinity, NaN]) assert.throws(() => g.step(n), RangeError);
  assert.throws(() => g.step(4000000), /output limit/);
  assert.throws(() => g.step(), /stopped/);
});
test('reject invalid inputs before execution', () => {
  assert.throws(() => engine.load(sum.subarray(0, 60)), /ELF/);
  const bad = Buffer.from(sum);
  bad.writeBigUInt64LE(0xffffffffffffffffn, 32);
  assert.throws(() => engine.load(bad), /header/);
  assert.throws(() => engine.load(sum, {argv:['x\0y']}), /argv/);
  assert.throws(() => engine.load(sum, {mode:'fast'}), /mode/);
  assert.throws(() => engine.load(sum, {maxOutput:-1}), /maxOutput/);
});

test('chained execution preserves instruction budgets and output', () => {
  const guest = engine.load(sum, {chain:true});
  for (const n of [700001, 999999, 300003, 1, 2000000]) guest.step(n);
  const {jit, ...result} = guest.state();
  const control = engine.load(sum);
  control.step(4000000);
  const {jit: plain, ...expected} = control.state();
  assert.equal(plain.chaining, false);
  assert.equal(jit.failures, 0);
  assert.deepEqual(result, expected);
  assert.deepEqual(guest.output(), control.output());
  assert.equal(engine.load(sum, {mode:'decoded', chain:true}).state().jit.chaining, false);
  assert.throws(() => engine.load(sum, {chain:1}), /chain/);
});

test('integer chains preserve full state across JIT, decoded and reference execution', async () => {
  const elf = await read('integer.elf');
  let expected;
  for (const mode of ['jit', 'decoded', 'reference']) {
    const {jit, ...result} = engine.run(elf, {mode});
    assert.equal(result.exitCode, 0);
    assert.equal(result.instructions, 2555910n);
    assert.equal(result.x[1], 0xfedccdefabcd8001n);
    assert.equal(result.x[20], 0n);
    assert.equal(jit.failures, 0);
    assert.equal(jit.compiled > 0, mode === 'jit');
    expected ??= result;
    assert.deepEqual(result, expected);
  }
});

test('folded predicates keep branch charges and the runtime loop exit', async () => {
  const elf = await read('predicates.elf');
  let expected;
  for (const mode of ['reference', 'decoded', 'jit']) {
    const {jit, ...result} = engine.run(elf, {mode});
    assert.equal(result.exitCode, 0);
    assert.equal(result.x[19], 3n * 65536n * 65537n / 2n);
    assert.equal(result.instructions, 2n + 9n * 65536n + 3n);
    assert.equal(jit.failures, 0);
    assert.equal(jit.compiled > 0, mode === 'jit');
    expected ??= result;
    assert.deepEqual(result, expected);
  }
});
