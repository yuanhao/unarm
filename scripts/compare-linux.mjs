// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
// One unmodified Linux application run per child. Keep each pair adjacent.
import {execFileSync} from 'node:child_process';
import {createHash} from 'node:crypto';
import {createReadStream, statSync} from 'node:fs';
import {resolve} from 'node:path';
import {fileURLToPath} from 'node:url';

const runner = fileURLToPath(new URL('./linux-regression.mjs', import.meta.url));
const jobs = ['shell-sort', 'vim-edit', 'sqlite', 'gzip', 'git-batch', 'python-batch', 'image-batch'];
const usage = 'Usage: node scripts/compare-linux.mjs HOST IMAGE CONTROL CANDIDATE [--cycles 1..8] [--full | --focus | --git-python] [--reverse]';

export function parseComparison(args) {
  const [host, image, control, candidate, ...flags] = args;
  const paths = {host, image, control, candidate};
  if (Object.values(paths).some(path => !path || path.startsWith('--'))) throw Error(usage);
  let cycles = 1, reverse = false, suite;
  const seen = new Set();
  for (let i = 0; i < flags.length; i++) {
    const flag = flags[i];
    if (seen.has(flag)) throw Error(usage);
    seen.add(flag);
    if (flag === '--cycles' && /^[1-8]$/.test(flags[i+1])) cycles = Number(flags[++i]);
    else if (flag === '--reverse') reverse = true;
    else if (!suite && ['--full', '--focus', '--git-python'].includes(flag)) suite = flag.slice(2);
    else throw Error(usage);
  }
  return {paths, cycles, reverse, suites: suite ? [suite] : ['full', 'focus']};
}

export function schedule({cycles, reverse, suites}) {
  const plan = [];
  for (let cycle = 1; cycle <= cycles; cycle++) {
    for (const suite of suites) {
      for (const [i, order] of ['AB', 'BA', 'BA', 'AB'].entries()) {
        plan.push({cycle, suite, order, reverse: reverse !== Boolean(i % 2)});
      }
    }
  }
  return plan;
}

function jobNames(suite) {
  if (suite === 'git-python') return ['git-batch', 'python-batch'];
  return suite === 'focus' ? jobs.slice(0, 2) : jobs.slice();
}

// Keep the final, post-shutdown compilation audit. Worker snapshots sampled
// around individual commands can include compilation from neighboring jobs.
export function readResult(result, {suite, reverse}) {
  const {compiled, failed, refused} = result;
  if (!Number.isSafeInteger(compiled) || compiled <= 0 || failed !== 0 || refused !== 0)
    throw Error('Invalid final JIT audit');
  const names = jobNames(suite);
  if (reverse) names.reverse();
  const count = names.length * (suite === 'full' ? 1 : 3);
  if (result.reverse !== reverse || !Array.isArray(result.jobs) || result.jobs.length !== count)
    throw Error('Unexpected job count or order');
  const entries = result.jobs.map(({round, name, ms, cpuMs}, i) => {
    if (round !== 1 + Math.floor(i / names.length) || name !== names[i % names.length])
      throw Error('Unexpected job or round');
    if (![ms, cpuMs].every(t => Number.isFinite(t) && t > 0)) throw Error('Invalid job time');
    return {round, name, ms, cpuMs};
  });
  return {compiled, failed, refused, jobs:entries};
}

function median(values) {
  values.sort((a,b) => a-b);
  const mid = Math.floor(values.length / 2);
  return values.length % 2 ? values[mid] : (values[mid-1] + values[mid]) / 2;
}

function differences(samples) {
  return {
    controlMs: median(samples.map(([a]) => a)),
    candidateMs: median(samples.map(([,b]) => b)),
    deltaMs: median(samples.map(([a,b]) => b-a)),
    deltaPct: median(samples.map(([a,b]) => 100*(b-a)/a)),
    wins: samples.filter(([a,b]) => b < a).length,
  };
}

export function summarize(pairs, suite) {
  const runs = pairs.filter(pair => pair.suite === suite);
  if (!runs.length) throw Error('No matching pairs');
  const rows = [];
  const groups = suite === 'full' ? ['all'] : ['all', 'first', 'later'];
  for (const group of groups) {
    for (const job of [...jobNames(suite), 'suite']) {
      function total(run, key) {
        return run.jobs.filter(j => (job === 'suite' || j.name === job) &&
          (group === 'all' || (group === 'first' ? j.round === 1 : j.round > 1)))
          .reduce((sum,j) => sum + j[key], 0);
      }
      const compare = key => differences(runs.map(({A,B}) => [total(A,key), total(B,key)]));
      rows.push({group, job, wall:compare('ms'), cpu:compare('cpuMs')});
    }
  }
  const modules = arm => runs.reduce((n, pair) => n + pair[arm].compiled, 0);
  return {suite, pairs:runs.length, finalCompiled:{A:modules('A'), B:modules('B')}, rows};
}

function stamp(path) {
  const s = statSync(path, {bigint:true});
  if (!s.isFile() || !s.size) throw Error('Expected nonempty regular file');
  return [s.dev, s.ino, s.size, s.mtimeNs, s.ctimeNs].join('/');
}

async function digest(path) {
  const hash = createHash('sha256');
  for await (const chunk of createReadStream(path)) hash.update(chunk);
  return hash.digest('hex');
}

async function compareLinux(options) {
  const {host, image, control, candidate} = options.paths;
  const kernels = {A:control, B:candidate};
  const files = Object.entries({...options.paths, runner});
  const stamps = files.map(([,path]) => stamp(path));
  const sha256 = {};
  for (const [name,path] of files) sha256[name] = await digest(path);
  function verifyInputs() {
    files.forEach(([name,path],i) => {
      if (stamp(path) !== stamps[i]) throw Error('Changed input: ' + name);
    });
  }
  const pairs = [];
  for (const pair of schedule(options)) {
    for (const arm of pair.order) {
      verifyInputs();
      const args = ['--experimental-wasm-jspi', runner, resolve(host), resolve(image), resolve(kernels[arm])];
      if (pair.reverse) args.push('--reverse');
      if (pair.suite !== 'full') args.push('--' + pair.suite);
      console.error(pair.suite, 'cycle', pair.cycle, 'pair', pairs.length + 1, arm, pair.reverse ? 'reverse' : 'forward');
      const output = execFileSync(process.execPath, args, {
        encoding:'utf8', stdio:['ignore','pipe','inherit'], maxBuffer:256*1024, timeout:600_000, killSignal:'SIGKILL',
      });
      pair[arm] = readResult(JSON.parse(output), pair);
    }
    pairs.push(pair);
  }
  verifyInputs();
  const summary = options.suites.map(suite => summarize(pairs,suite));
  return {node:process.version, arch:process.arch, platform:process.platform, sha256, summary, pairs};
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const result = await compareLinux(parseComparison(process.argv.slice(2)));
  console.log(JSON.stringify(result, null, 2));
}
