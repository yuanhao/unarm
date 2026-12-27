// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
import test from 'node:test';
import assert from 'node:assert/strict';
import {parseComparison, schedule, readResult, summarize} from '../scripts/compare-linux.mjs';

const args = ['host.ts', 'image', 'a', 'b'];
const plan = flags => schedule(parseComparison([...args, ...flags]));

function guest(pair, wall, cpu = wall) {
  const focus = pair.suite !== 'full';
  const names = pair.suite === 'git-python' ? ['git-batch', 'python-batch'] : ['shell-sort', 'vim-edit'];
  if (!focus) names.push('sqlite', 'gzip', 'git-batch', 'python-batch', 'image-batch');
  if (pair.reverse) names.reverse();
  const jobs = [];
  for (let round = 1; round <= (focus ? 3 : 1); round++) {
    for (const name of names) jobs.push({name, round, ms:round*wall, cpuMs:round*cpu, compiled:0, compileMs:0});
  }
  return {reverse:pair.reverse, jobs, compiled:15, failed:0, refused:0};
}

test('each suite balances both kernel and job orders within every cycle', () => {
  const pairs = plan([]);
  assert.equal(pairs.length, 8);
  for (const suite of ['full', 'focus']) {
    const rows = pairs.filter(p => p.suite === suite);
    assert.deepEqual(rows.map(p => p.order), ['AB','BA','BA','AB']);
    assert.deepEqual(rows.map(p => p.reverse), [false,true,false,true]);
  }
  const two = plan(['--focus','--reverse','--cycles','2']);
  assert.deepEqual(two.map(p => p.cycle), [1,1,1,1,2,2,2,2]);
  assert(two.every((p,i) => p.suite === 'focus' && p.reverse === (i % 2 === 0)));
  assert.equal(plan(['--full']).length, 4);
});

test('reject incomplete inputs, duplicate switches and unbounded pair counts', () => {
  assert.throws(() => parseComparison(args.slice(1)), /Usage/);
  assert.throws(() => parseComparison([...args.slice(1),'--full']), /Usage/);
  for (const flags of [['--typo'], ['--focus','--full'], ['--reverse','--reverse'], ['--cycles'],
    ['--git-python','--focus'], ['--full','--git-python'], ['--git-python','--git-python'],
    ['--cycles','1','--cycles','1'], ...['0','-1','1.5','9','999','NaN'].map(x => ['--cycles',x])])
    assert.throws(() => plan(flags), /Usage/);
});

test('reject failed or incomplete runs and ignore stale per-job JIT snapshots', () => {
  const pair = plan(['--focus'])[0];
  const result = () => guest(pair, 3);
  const valid = readResult(result(),pair);
  assert.equal(valid.compiled, 15);
  assert.equal(valid.jobs.length, 6);
  assert.equal('compiled' in valid.jobs[0], false);
  for (const change of [
    r => r.failed++, r => r.refused++, r => r.compiled = 0, r => r.reverse = true,
    r => r.jobs.pop(), r => r.jobs[0].name = 'vim-edit', r => r.jobs[1].round++,
    r => r.jobs[0].ms = Infinity, r => r.jobs[0].cpuMs = -1,
  ]) {
    const r = result();
    change(r);
    assert.throws(() => readResult(r,pair));
  }
});

test('wall and CPU changes use within-pair differences even in BA order', () => {
  const pairs = plan(['--full']).map((pair,i) => ({...pair,
    A:readResult(guest(pair,[10,20,50,100][i], 4),pair),
    B:readResult(guest(pair,[30,18,40,120][i], 3),pair),
  }));
  const {rows,finalCompiled} = summarize(pairs,'full');
  assert.deepEqual(finalCompiled,{A:60,B:60});
  assert.deepEqual(rows[0].wall,{controlMs:35,candidateMs:35,deltaMs:9,deltaPct:5,wins:2});
  assert.equal(rows[0].cpu.deltaPct,-25);
  assert.equal(rows.at(-1).wall.deltaMs,63);
  assert.equal(rows.at(-1).cpu.deltaMs,-7);
  assert.throws(() => summarize(pairs,'focus'), /No matching/);
});

test('focused rounds are summed within a boot and never counted as independent pairs', () => {
  const pairs = plan([]).map(pair => ({...pair,
    A:readResult(guest(pair,10),pair), B:readResult(guest(pair,11),pair),
  }));
  const {rows,pairs:count} = summarize(pairs,'focus');
  assert.equal(count,4);
  const suite = rows.filter(r => r.job === 'suite');
  assert.deepEqual(suite.map(r => [r.group,r.wall.deltaMs]), [['all',12],['first',2],['later',10]]);
  assert(suite.every(r => r.wall.deltaPct === 10));
});

test('Git and Python run only on request, with three checked rounds per pair', () => {
  const planRows = plan(['--git-python','--reverse']);
  assert.deepEqual(planRows.map(p => p.order), ['AB','BA','BA','AB']);
  assert.deepEqual(planRows.map(p => p.reverse), [true,false,true,false]);
  const pairs = planRows.map(pair => {
    assert.equal(pair.suite, 'git-python');
    const b = guest(pair, 10, 4);
    for (const job of b.jobs) {
      if (job.name === 'git-batch') job.ms += job.round;
      else job.cpuMs -= job.round;
    }
    return {...pair, A:readResult(guest(pair,10,4),pair), B:readResult(b,pair)};
  });
  const {rows,pairs:count} = summarize(pairs,'git-python');
  assert.equal(count,4);
  assert.deepEqual(rows.map(r => [r.group,r.job,r.wall.deltaMs,r.cpu.deltaMs]), [
    ['all','git-batch',6,0], ['all','python-batch',0,-6], ['all','suite',6,-6],
    ['first','git-batch',1,0], ['first','python-batch',0,-1], ['first','suite',1,-1],
    ['later','git-batch',5,0], ['later','python-batch',0,-5], ['later','suite',5,-5],
  ]);
  const pair = planRows[0];
  assert.throws(() => readResult(guest({...pair,suite:'focus'},10),pair), /Unexpected job/);
  const short = guest(pair,10);
  short.jobs.pop();
  assert.throws(() => readResult(short,pair), /Unexpected job count/);
});
