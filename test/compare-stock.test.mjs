// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
import test from 'node:test';
import assert from 'node:assert/strict';
import {checkRuns,parseOptions} from '../scripts/compare-stock.mjs';

test('stock benchmark refuses missing controls and ambiguous schedules', () => {
  const valid = parseOptions(['a','b','--pairs','8','--reverse','--only','mem']);
  assert.deepEqual(valid.workloads,['mem']);
  assert.equal(valid.rounds,8);
  assert.equal(valid.reverse,true);
  for (const flags of [['--pairs','0'],['--pairs','17'],['--only','other'],
    ['--only','mem','--only','fp'],['--reverse','--reverse']])
    assert.throws(() => parseOptions(['a','b',...flags]), /Usage/);
  assert.throws(() => parseOptions(['a']), /Usage/);
});

test('stock benchmark rejects different work within and between arms', () => {
  const a = ['cold','warm','warm'].map(phase => ({phase,checksum:'a',instructions:12}));
  const expected = checkRuns(a);
  assert.deepEqual(checkRuns(a,expected),expected);
  assert.throws(() => checkRuns(a.slice(1)), /unordered/);
  assert.throws(() => checkRuns(a.toReversed()), /unordered/);
  for (const change of [{checksum:'b'},{instructions:13}]) {
    assert.throws(() => checkRuns(a.with(1,{...a[1],...change})), /differs/);
    assert.throws(() => checkRuns(a.map(r => ({...r,...change})),expected), /differs/);
  }
});
