// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
import test from 'node:test';
import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import {createEngine} from '../lib/index.mjs';
import {createDebugger} from '../lib/debugger.mjs';
import {instruction} from '../examples/disasm.mjs';
const binary = name => readFileSync(new URL('../zig-out/' + name, import.meta.url));
import {sdkPath} from './sdk-path.mjs';
const engine = await createEngine(readFileSync(sdkPath));
const text = data => new TextDecoder().decode(data);

for (const mode of ['reference', 'decoded', 'jit']) {
  test(mode + ' stops before a breakpoint, re-enters it and reverses stores and writes', async () => {
    const d = createDebugger(engine, binary('countdown.elf'), {mode});
    const {pc, sp} = d.state(), store = pc + 16n;
    assert.equal(d.setBreakpoint(store), true);
    assert.equal(d.setBreakpoint(store), false);
    assert.equal(d.resume().instructions, 4n);
    assert.equal(d.state().pc, store);
    assert.equal(d.resume().instructions, 8n);
    assert.equal(d.readMemory(sp - 16n, 1)[0], 53);
    assert.equal(d.state().x[2], 4n);
    assert.equal(d.back(4).instructions, 4n);
    assert.equal(d.readMemory(sp - 16n, 1)[0], 0);
    d.setBreakpoint(store, false);
    const exit = d.resume();
    assert.equal(exit.exitCode, 0);
    assert.equal(exit.instructions, 33n);
    assert.equal(text(d.output().stdout), '54321\n');
    const record = JSON.parse(JSON.stringify(await d.save()));
    assert.equal(d.back(4).exitCode, null);
    assert.equal(text(d.output().stdout), '');
    assert.equal((await d.restore(record)).pc, exit.pc);
    assert.equal(text(d.output().stdout), '54321\n');
    assert.equal(d.back(100).sp, sp);
    assert.equal(d.seek(99n).instructions, 33n);
    assert.equal(d.restart().pc, pc);
  });
}
test('immutable Linux launch and portable proof with bounded, transactional restore', async () => {
  const elf = binary('linux-filter.elf'), input = new Uint8Array([33, 10]);
  const options = {argv: ['filter','/banner'], stdin: input, env: {LABEL: 'private label'}, files: {'/banner':'private bytes'}};
  const d = createDebugger(engine, elf, options);
  const other = createDebugger(engine, elf, {...options, mode: 'reference'});
  const mismatch = createDebugger(engine, elf, {...options, stdin: 'different'});
  elf.fill(0); input.fill(0); options.argv.length = 0; options.files['/banner'] = '';
  d.restart();
  assert.equal(d.resume().exitCode, 0);
  assert.equal(text(d.output().stdout), 'private label\nprivate bytes!\n');
  const save = await d.save();
  assert.equal(save.format, 'unarm/replay/1');
  const previous = {...save, format: 'unoarm/replay/1'};
  await assert.rejects(other.restore({...previous, format: 'unarm/replay/2'}), /Invalid/);
  await assert.rejects(mismatch.restore(previous), /inputs/);
  await assert.rejects(other.restore({...previous, state: '0'.repeat(64)}), /diverged/);
  await assert.rejects(other.restore(previous, 1), /budget/);
  assert.equal((await other.restore(previous)).exitCode, 0);
  assert.deepEqual(await other.save(), save);
  other.restart();
  assert.doesNotMatch(JSON.stringify(save), /private|banner|filter/);
  const zero = other.state();
  await assert.rejects(other.restore(save, 1), /budget/);
  await assert.rejects(other.restore({...save, instructions: 0}), /diverged/);
  await assert.rejects(other.restore({...save, state:'0'.repeat(64)}), /diverged/);
  await assert.rejects(mismatch.restore(save), /inputs/);
  assert.deepEqual(other.state(), zero);
  assert.equal((await other.restore(save)).exitCode, 0);
  assert.deepEqual(other.output(), d.output());
});
test('replay refuses unsafe bounds and stale asynchronous restores', async () => {
  const d = createDebugger(engine, binary('countdown.elf'));
  for (const n of [-1n, 2n ** 54n, 1.5]) assert.throws(() => d.seek(n), RangeError);
  for (const pc of [-4n, 1n, 1n << 48n]) assert.throws(() => d.setBreakpoint(pc), RangeError);
  for (let i = 0n; i < 256n; i++) d.setBreakpoint(i * 4n);
  assert.throws(() => d.setBreakpoint(1024n), RangeError);
  const record = await d.save();
  const restoring = d.restore(record);
  d.step();
  await assert.rejects(restoring, /changed/);
  assert.equal(d.state().instructions, 1n);
  assert.equal((await d.restore(record)).instructions, 0n);
});
test('display decoder reads real guest words and keeps unknown encodings explicit', () => {
  const g = engine.load(binary('countdown.elf')), {pc} = g.state();
  const v = new DataView(g.readMemory(pc, 68).buffer);
  const line = i => instruction(v.getUint32(i * 4, true), pc + BigInt(4 * i));
  assert.deepEqual(line(0), ['sub', 'sp, sp, #16']);
  assert.deepEqual(line(4), ['strb', 'w3, [x1], #1']);
  assert.deepEqual(line(6), ['b.ne', '0x' + (pc + 12n).toString(16)]);
  assert.deepEqual(instruction(0, pc), ['.inst', '0x00000000']);
});
test('entry breakpoint stops on first resume and clears on restart', () => {
  const d = createDebugger(engine, binary('countdown.elf'));
  d.setBreakpoint(d.state().pc);
  assert.equal(d.resume().instructions, 0n);
  assert.equal(d.resume(1).instructions, 1n);
  d.restart();
  assert.equal(d.resume().instructions, 0n);
});
test('mutating shared input buffers after loading cannot change a replay', async () => {
  const input = new Uint8Array(new SharedArrayBuffer(1));
  input[0] = 65;
  const d = createDebugger(engine, binary('linux-filter.elf'), {
    argv:['filter', '/a'], files:{'/a':input}, stdin: input,
  });
  assert.equal(d.resume().exitCode, 0);
  input[0] = 66;
  const proof = await d.save();
  d.restart();
  await d.restore(proof);
  assert.equal(text(d.output().stdout), 'AA');
});
