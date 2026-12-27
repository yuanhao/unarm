// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
import {readFileSync} from 'node:fs';
import {createEngine} from '../lib/index.mjs';
import {createDebugger} from '../lib/debugger.mjs';
import {strict as assert} from 'node:assert';
for (const name of ['unoarm.wasm', 'selective/unoarm.wasm']) {
  const engine = await createEngine(readFileSync('zig-out/' + name));
  const guest = createDebugger(engine, readFileSync('zig-out/countdown.elf'));
  assert.equal(guest.resume().exitCode, 0);
  assert.equal(new TextDecoder().decode(guest.output().stdout), '54321\n');
  assert.equal(guest.back().exitCode, null);
}
for (const file of ['linux-filter','linux-probe','sum','integer','predicates'])
  assert(readFileSync('zig-out/' + file + '.elf').length);
