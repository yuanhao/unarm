// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
// Each arm starts a fresh process. Warm repetitions stay in that process.
import assert from 'node:assert/strict';
import {execFileSync} from 'node:child_process';
import {createHash} from 'node:crypto';
import {readFileSync as read} from 'node:fs';
import {fileURLToPath, pathToFileURL} from 'node:url';

function setting(name, fallback, min, max) {
  const n = Number(process.env[name] ?? fallback);
  if (!Number.isInteger(n) || n < min || n > max) throw RangeError(name);
  return n;
}
const repeats = setting('REPEATS', 3, 2, 10);
const rounds = setting('ROUNDS', 5, 2, 20);
const fill = setting('FILL', 32, 0, 128);
const stale = setting('STALE', 0, 0, 1);
const arm = process.env.UNOARM_CACHE_TRIAL;
const args = process.argv.slice(2);
const kbench = args[0] === '--kbench';
if (kbench) args.shift();
if (args.length && (args.length !== 2 || args[0] !== '--baseline'))
  throw Error('Usage: node examples/measure-code-cache.mjs [--kbench] [--baseline path/to/rc1/lib/index.mjs]');
const baseline = args[1] && pathToFileURL(args[1]);
const host = arm === 'eager' && baseline ? baseline : new URL('../lib/index.mjs', import.meta.url);
const {createCodeCache, createEngine} = await import(host);
const file = name => read(new URL('../zig-out/' + name, import.meta.url));
const wasm = file('unoarm.wasm'), sum = file('sum.elf');
const module = await WebAssembly.compile(wasm);
const jobs = [];
if (kbench) {
  const elf = file('guest/a64/kbench.elf');
  for (const [name, value] of Object.entries({mem:'4dfffff921d3', fib:'cb228', fp:'c04a8f',
    sha:'e407a0e350162d1a', interp:'825bde13e5b06581'})) {
    jobs.push({name, elf, argv:['kbench',name], output:name + ': ' + value});
  }
} else {
  for (const name of ['sum','integer','predicates'])
    jobs.push({name, elf:file(name + '.elf'), argv:[name], output:name === 'sum' ? '500000500000' : ''});
}

const hash = data => createHash('sha256').update(data).digest('hex');
function run(engine, job, mode = 'jit') {
  return engine.run(job.elf, {argv:job.argv, budget:10_000_000_000, deterministic:true, mode});
}
function check(results) {
  return results.map(({jit,...state}, i) => {
    assert.equal(state.exitCode, 0);
    assert.equal(jit.failures, 0);
    assert.equal(state.stderr.length, 0);
    assert.equal(new TextDecoder().decode(state.stdout).trim(), jobs[i].output);
    return hash(JSON.stringify(state, (_, v) => typeof v === 'bigint' ? String(v) : v));
  });
}
async function seed() {
  const cache = createCodeCache(), engine = await createEngine(module, {cache});
  const reference = check(jobs.map(job => run(engine,job,'decoded')));
  const populate = () => {
    // Controlled unrelated translations. Same address and code shape, different ADD immediates.
    const at = sum.indexOf(Buffer.from([0x73, 0x02, 0x14, 0x8b]));
    assert.ok(at >= 0);
    for (let n = 1; n <= fill; n++) {
      const elf = Buffer.from(sum);
      elf.writeUInt32LE(0x91000273 + 1024*n, at);
      const result = engine.run(elf);
      assert.equal(result.exitCode, 0);
      assert.equal(result.jit.failures, 0);
      assert.equal(result.x[19], 1_000_000n * BigInt(n));
    }
  };
  if (!stale) populate();
  assert.deepEqual(check(jobs.map(job => run(engine, job))), reference);
  if (stale) populate();
  assert.equal(cache.stats().evictions, 0);
  assert.ok(cache.stats().entries > fill);
  return {reference, snapshot:await cache.snapshot(), entries:cache.stats().entries};
}

function timer() {
  const cpu = process.cpuUsage(), start = performance.now();
  return () => {
    const ms = performance.now() - start, used = process.cpuUsage(cpu);
    return {ms, cpuMs:(used.user + used.system)/1000};
  };
}
async function trial() {
  const input = read(0);
  const cache = arm === 'off' ? undefined : createCodeCache();
  const engine = await createEngine(module,{cache});
  const end = timer();
  if (arm === 'eager') await cache.restore(input, {maxModules:8192, maxBytes:64*1024*1024});
  if (arm === 'bounded') await cache.restore(input);
  if (arm === 'lazy') await cache.restore(input,{maxModules:0});
  const restore = input.length ? end() : {ms:0,cpuMs:0};
  const before = cache?.stats();
  const batches = [];
  let reference;
  for (let i = 0; i < repeats; i++) {
    const stop = timer();
    const results = jobs.map(job => run(engine,job));
    const elapsed = stop();
    const state = check(results);
    reference ??= state;
    assert.deepEqual(state, reference);
    const installed = results.reduce((n,r) => n + r.jit.compiled, 0);
    assert.ok(installed > 0);
    batches.push({...elapsed, installed, cache:cache?.stats()});
  }
  return {reference, restore, before, batches};
}

function median(values) {
  values.sort((a,b) => a-b);
  return (values[(values.length-1)>>1] + values[values.length>>1]) / 2;
}
function summarize(trials, arms) {
  const rows = [];
  for (const key of ['ms','cpuMs']) {
    for (const phase of ['restore','first','startup','repeat','total']) {
      function value({restore, batches}) {
        const first = batches[0][key], total = batches.reduce((n,r) => n + r[key], 0);
        return {restore:restore[key], first, startup:restore[key]+first,
          repeat:(total-first)/(repeats-1), total:restore[key]+total}[phase];
      }
      for (const name of arms) {
        const values = trials.map(t => value(t[name]));
        rows.push({key, phase, name, median:median([...values]),
          pairedDeltaVsEager:median(trials.map((t,i) => values[i]-value(t.eager))),
          pairedDeltaVsOff:median(trials.map((t,i) => values[i]-value(t.off)))});
      }
    }
  }
  return rows;
}
if (arm) {
  console.log(JSON.stringify(await trial()));
} else {
  const {reference, snapshot, entries} = await seed();
  const arms = ['off','cold','eager','bounded','lazy'];
  const trials = [];
  for (let i = 0; i < rounds; i++) {
    const shift = i % arms.length;
    const order = arms.slice(shift).concat(arms.slice(0, shift));
    if (Math.floor(i / arms.length) % 2) order.reverse();
    const round = {order};
    for (const name of order) {
      const data = execFileSync(process.execPath,[fileURLToPath(import.meta.url), ...process.argv.slice(2)], {
        input:['off','cold'].includes(name) ? Buffer.alloc(0) : snapshot,
        env:{...process.env,UNOARM_CACHE_TRIAL:name}, timeout:300_000,
      });
      const result = JSON.parse(data);
      assert.deepEqual(result.reference, reference);
      if (name === 'eager') assert.equal(result.before.precompiled, entries);
      if (name === 'bounded') assert.ok(result.before.precompiled <= 8);
      if (name === 'lazy') assert.equal(result.before.precompiled, 0);
      round[name] = result;
    }
    trials.push(round);
  }
  console.log(JSON.stringify({node:process.version, arch:process.arch, platform:process.platform,
    sdk:hash(wasm), eagerHost:hash(read(new URL('code-cache.mjs',baseline || host))),
    currentHost:hash(read(new URL('code-cache.mjs',host))), jobs:jobs.map(j => j.name),
    rounds, repeats, fill, stale, entries, snapshotBytes:snapshot.length,
    summary:summarize(trials,arms),trials}, null, 2));
}
