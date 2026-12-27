// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
// Copied into a separate project after installing the actual SDK tarball.
import assert from 'node:assert/strict';
import {execFileSync} from 'node:child_process';
import {readFile} from 'node:fs/promises';
import {createEngine, createCodeCache, type CodeCache, type Engine, type Options, type State} from 'unarm';
import {createDebugger, type Replay} from 'unarm/debugger';

const bytes = (asset: string) => readFile(new URL(import.meta.resolve('unarm/' + asset)));
const countdown = await bytes('examples/countdown.elf');
const options: Options = {mode:'jit', argv:['countdown']};
for (const name of ['engine.wasm', 'selective.wasm']) {
  const cache: CodeCache = createCodeCache();
  const engine: Engine = await createEngine(await bytes(name), {cache});
  const guest = createDebugger(engine, countdown, options);
  const point = guest.state().pc + 16n;
  guest.setBreakpoint(point);
  assert.equal(guest.resume().instructions, 4n);
  assert.equal(guest.step().instructions, 5n);
  const record: Replay = await guest.save();
  assert.equal(record.format, 'unarm/replay/1');
  const before: State = guest.back();
  assert.equal(guest.readMemory(before.sp, 1)[0], 0);
  assert.equal((await guest.restore(record)).instructions, 5n);
  guest.restart();
  assert.equal((await guest.restore({...record, format: 'unoarm/replay/1'})).instructions, 5n);
  guest.setBreakpoint(point, false);
  assert.equal(guest.resume().exitCode, 0);
  assert.equal(new TextDecoder().decode(guest.output().stdout), '54321\n');
  const sum = engine.run(await bytes('examples/sum.elf'));
  assert.equal(sum.exitCode, 0);
  assert.equal(sum.x[19], 500000500000n);
  assert.ok(sum.jit.compiled > 0 && sum.jit.failures === 0);
  const saved = await cache.snapshot();
  cache.clear();
  await cache.restore(saved);
  assert.deepEqual(engine.run(await bytes('examples/sum.elf')), sum);
  assert.ok(cache.stats().hits >= sum.jit.compiled);
}
assert.equal(execFileSync('./node_modules/.bin/unarm', {encoding:'utf8'}), '500000500000\n');
console.log('Installed SDK, debugger, both engines and CLI passed.');
