// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
import test from 'node:test';
import assert from 'node:assert/strict';
import {readFile} from 'node:fs/promises';
import {createEngine} from '../lib/index.mjs';
import {sdkPath} from './sdk-path.mjs';

const read = file => readFile(new URL('../zig-out/' + file, import.meta.url));
const engine = await createEngine(await readFile(sdkPath));
const filter = await read('linux-filter.elf');
const probe = await read('linux-probe.elf');
const sum = await read('sum.elf');
const modes = ['reference', 'decoded', 'jit'];
const text = data => new TextDecoder().decode(data);
const addressLimit = 1n << 48n;

test('static musl stdio copies binary data across pages in all tiers', () => {
  const header = Buffer.from('a\0b\n');
  const bytes = Uint8Array.from({length: 16387}, (_, i) => i & 255);
  const expected = Buffer.concat([Buffer.from('κόσμος\n'), header, bytes]);
  let control;
  for (const mode of modes) {
    const {jit, ...result} = engine.run(filter, {
      mode, stdin: bytes, argv: ['filter', 'α/input'], env: {LABEL:'κόσμος'}, files: {'/α/input': header},
    });
    assert.equal(result.exitCode, 0);
    assert.deepEqual(Buffer.from(result.stdout), expected);
    assert.equal(result.stderr.length, 0);
    assert.equal(jit.failures, 0);
    control ??= result;
    assert.deepEqual(result, control);
  }
});

test('static POSIX reader checks stat, access, independent offsets, errno and guest permissions', () => {
  for (const mode of modes) {
    const result = engine.run(probe, {mode, argv:['probe','files'], stdin:'input', files:{'/dir/file':'abcdef'}});
    assert.equal(result.exitCode, 0, 'See failing source line in examples/linux-probe.c');
    assert.equal(text(result.stdout), 'ok\n');
    assert.equal(result.stderr.length, 0);
  }
});

test('input data is private across guests and survives debugger use', () => {
  const args = {argv:['filter','/a'], files:{'/a':Buffer.from('one')}, stdin:Buffer.from('!')};
  const first = engine.load(filter, args);
  args.files['/a'].fill(65);
  args.stdin.fill(66);
  const second = engine.load(filter, args);
  const {pc, sp} = first.state();
  first.runUntil(10, [pc+8n]);
  first.readMemory(sp - 16384n, 8192);
  first.step(1_000_000);
  second.step(1_000_000);
  assert.equal(text(first.output().stdout), 'one!');
  assert.equal(text(second.output().stdout), 'AAAB');
  const missing = engine.run(filter, {argv:['filter','/a']});
  assert.equal(missing.exitCode, 1);
  assert.match(text(missing.stderr), /No such file/);
  const empty = engine.run(filter, {argv:['filter','/a'], files:{'/a':''}});
  assert.equal(empty.exitCode, 0);
  assert.equal(empty.stdout.length, 0);
});

test('explicit environment replaces defaults, including an empty environment', () => {
  assert.equal(text(engine.run(probe).stdout), '/\n');
  assert.equal(text(engine.run(probe, {env:{}}).stdout), 'unset\n');
  assert.equal(text(engine.run(probe, {env:{HOME:'/custom'}}).stdout), '/custom\n');
});

test('virtual clock uses retired instructions across execution and pause modes', () => {
  let expected;
  for (const mode of modes) {
    const guest = engine.load(probe, {mode, argv:['probe','clock'], deterministic:true});
    const {pc} = guest.state();
    guest.runUntil(100, [pc+4n]);
    const state = guest.step(100_000);
    assert.equal(state.exitCode, 0);
    const output = text(guest.output().stdout);
    assert.match(output, /^0 [1-9]\d*0\n$/);
    assert(BigInt(output.split(' ')[1]) <= 10n * state.instructions);
    expected ??= output;
    assert.equal(output, expected);
  }
});

test('readMemory copies across pages, reads demand-zero pages and rejects protected pages', () => {
  const guest = engine.load(probe, {argv:['probe','pages']});
  const final = guest.step(100_000);
  assert.equal(final.exitCode, 0);
  const start = BigInt(text(guest.output().stdout));
  const result = guest.readMemory(start, 8192);
  assert.equal(result[4095], 42);
  assert(result.subarray(4096).every(b => b === 0));
  result[4095] = 7;
  assert.deepEqual(guest.readMemory(start+4095n, 2), new Uint8Array([42, 0]));
  assert.throws(() => guest.readMemory(start+8191n, 2), RangeError);
  assert.throws(() => guest.readMemory(start+8192n, 1), RangeError);
  assert.deepEqual(guest.state(), final);
});

test('guest address validation and memory inspection leave execution state untouched', () => {
  const guest = engine.load(sum);
  const initial = guest.state();
  const pc = initial.pc;
  assert.equal(guest.readMemory(pc, 4).length, 4);
  assert.equal(guest.readMemory(pc, 0).length, 0);
  for (const [address, length] of [[0n, 1],[-1n, 2],[pc+addressLimit, 4],[addressLimit-1n, 2],
    [0, 4],[pc, 0.1],[pc, -1],[pc, 1048577]]) {
    assert.throws(() => guest.readMemory(address, length), RangeError);
  }
  assert.deepEqual(guest.state(), initial);
  assert.equal(guest.step().instructions, 1n);
});

test('runUntil checks the initial PC and loop back-edges before execution', () => {
  for (const mode of modes) {
    const guest = engine.load(sum, {mode});
    const initial = guest.state(), {pc} = initial;
    assert.deepEqual(guest.runUntil(10, [pc]), initial);
    assert.equal(guest.runUntil(2, [pc+12n]).instructions, 2n);
    assert.equal(guest.runUntil(200, [pc, pc+12n]).instructions, 3n);
    assert.equal(guest.step().instructions, 4n);
    const repeat = guest.runUntil(200, [pc+12n]);
    assert.equal(repeat.pc, pc+12n);
    assert.equal(repeat.instructions, 6n);
    for (const points of [[1n], [-1n], [24], [addressLimit], new Array(257).fill(pc)]) {
      assert.throws(() => guest.runUntil(10, points), RangeError);
    }
    assert.throws(() => guest.runUntil(0, []), RangeError);
    assert.deepEqual(guest.state(), repeat);
    assert.equal(guest.runUntil(4_000_000, []).exitCode, 0);
    assert.throws(() => guest.runUntil(1, [pc]), /stopped/);
  }
});

test('invalid launch data and oversized file sets are rejected', () => {
  for (const options of [{stdin:4}, {files:{'/ok':12}}, {env:{A:3}}, {env:{A:'x\0y'}},
    {env:{'A=B':'x'}}, {env:{'':'x'}}, {env:null}, {deterministic:1}, {files:[]},
    {files:new Map()}, {argv:new Array(1)}]) {
    assert.throws(() => engine.load(filter, options), TypeError);
  }
  for (const path of ['relative','/','/a/','/a//b','/a/./b','/../b','/a\0b'])
    assert.throws(() => engine.load(filter, {files:{[path]:'x'}}), TypeError);
  assert.throws(() => engine.load(filter, {files:{['/'+'a'.repeat(4095)]:''}}), RangeError);
  const files = Object.fromEntries(Array.from({length:65}, (_, i) => ['/'+i,'']));
  assert.throws(() => engine.load(filter, {files}), RangeError);
  assert.throws(() => engine.load(filter, {env:{LONG:'x'.repeat(1048576)}}), RangeError);
});
