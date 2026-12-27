// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
// Each adjacent pair runs exactly the same stock ELF in two fresh processes.
import {execFileSync} from 'node:child_process';
import {createHash} from 'node:crypto';
import {readFileSync} from 'node:fs';
import {join, resolve} from 'node:path';
import {fileURLToPath} from 'node:url';
import {createJitHost} from '../test/kwemu-jit-host.mjs';

const script = fileURLToPath(import.meta.url);
const host = fileURLToPath(new URL('../test/kwemu-jit-host.mjs', import.meta.url));
const jobs = ['mem', 'fib', 'fp', 'interp'];
const tiers = ['interpreter', 'jit'];
const usage = 'Usage: node scripts/compare-stock.mjs STOCK_PREFIX CANDIDATE_PREFIX [--pairs 1..16] [--only mem|fib|fp|interp] [--reverse]';
const digest = bytes => createHash('sha256').update(bytes).digest('hex');
const now = process.hrtime.bigint;
const ms = ns => Number(ns) / 1e6;

export function parseOptions([stock, candidate, ...flags]) {
  if ([stock, candidate].some(p => !p || p.startsWith('--'))) throw Error(usage);
  let rounds = 4, only, reverse = false;
  const seen = new Set();
  for (let i = 0; i < flags.length; i++) {
    const flag = flags[i];
    if (seen.has(flag)) throw Error(usage);
    seen.add(flag);
    if (flag === '--pairs' && /^(?:[1-9]|1[0-6])$/.test(flags[i+1])) rounds = Number(flags[++i]);
    else if (flag === '--only' && jobs.includes(flags[i+1])) only = flags[++i];
    else if (flag === '--reverse') reverse = true;
    else throw Error(usage);
  }
  return {stock: resolve(stock), candidate: resolve(candidate), rounds, workloads: only ? [only] : jobs, reverse};
}

// Use the common kwh_run entry point. Every invocation resets the emulated
// CPU and guest memory. Only the Node process and Wasm instance stay warm.
function measure(wasmPath, elfPath, job, tier) {
  if (!jobs.includes(job) || !tiers.includes(tier)) throw Error(usage);
  if (process.env.KWEMU_JIT_DUMP) throw Error('Disable KWEMU_JIT_DUMP during measurements');
  const rssStartBytes = process.memoryUsage.rss();
  const wasm = readFileSync(wasmPath);
  const elf = readFileSync(elfPath);
  const args = Buffer.from('kbench\0' + job + '\0');
  const jit = createJitHost({available:tier === 'jit'});
  const caps = jit.imports.kw_host_jit_caps();
  let stdout, stderr;
  const env = {
    host_now_ns: () => Number(now()),
    host_write(fd, ptr, len) {
      const text = Buffer.from(ex.memory.buffer, Number(ptr), Number(len)).toString();
      if (fd === 2) stderr += text;
      else stdout += text;
    },
  };
  const start = now();
  const module = new WebAssembly.Module(wasm);
  const moduleMs = ms(now() - start);
  const ex = new WebAssembly.Instance(module, {env, unkernel:jit.imports}).exports;
  jit.attach(ex);
  const abi = ex.kw_abi_version();
  if (abi !== 7 || !ex.__indirect_function_table) throw Error('Expected ABI 7 JIT harness');
  const initialLinearBytes = ex.memory.buffer.byteLength;
  const ptr = Number(ex.kwh_buf(BigInt(elf.length + args.length)));
  if (!ptr) throw Error('Guest exceeds harness buffer');
  new Uint8Array(ex.memory.buffer, ptr, elf.length).set(elf);
  new Uint8Array(ex.memory.buffer, ptr + elf.length, args.length).set(args);
  const runs = [];
  for (const phase of ['cold', 'warm', 'warm']) {
    stdout = stderr = '';
    const before = {...jit.stats};
    const t0 = now();
    const status = ex.kwh_run(BigInt(elf.length), BigInt(args.length), 1);
    const runMs = ms(now() - t0);
    const rssBytes = process.memoryUsage.rss();
    const peakRssKiB = process.resourceUsage().maxRSS;
    const stats = jit.stats;
    const compiles = stats.compiles - before.compiles;
    const compileBytes = stats.bytes - before.bytes;
    const compileMs = ms(stats.compileNs - before.compileNs);
    const summary = [...stderr.matchAll(/^\[kwemu\] instret=(\d+) time=\d+ms MIPS=([\d.]+) /gm)];
    const output = /^([a-z]+): ([0-9a-f]+)\n?$/.exec(stdout);
    if (status !== 0 || output?.[1] !== job || summary.length !== 1)
      throw Error(`${job} exited ${status}\n${stdout}\n${stderr}`);
    const instructions = Number(summary[0][1]), mips = Number(summary[0][2]);
    if (!Number.isSafeInteger(instructions) || instructions <= 0 || !Number.isFinite(mips) || mips <= 0 || !(runMs > 0))
      throw Error('Invalid harness timings or instruction count');
    if (stats.failures || stats.errors.length || (tier === 'jit' ? !compiles || !compileBytes : compiles !== 0))
      throw Error(`Invalid ${tier} host activity: ${compiles} compiles, ${stats.errors.join(', ')}`);
    runs.push({phase, checksum:output[2], instructions, mips, runMs, compiles, compileBytes, compileMs,
      meanCompileUs: compiles ? compileMs * 1000 / compiles : null,
      linearBytes:ex.memory.buffer.byteLength, rssBytes, peakRssKiB});
  }
  return {abi, caps, moduleMs, initialLinearBytes, rssStartBytes, wasmBytes:wasm.length,
    wasm:digest(wasm), elf:digest(elf), sdk:typeof ex.uno_load === 'function', runs};
}

export function checkRuns(runs, expected) {
  if (runs.length !== 3 || runs.some((run,i) => run.phase !== (i === 0 ? 'cold' : 'warm')))
    throw Error('Missing or unordered runs');
  const {checksum, instructions} = expected ?? runs[0];
  if (runs.some(r => r.checksum !== checksum || r.instructions !== instructions))
    throw Error('Guest checksum or instruction count differs from the control');
  return {checksum, instructions};
}

function median(values) {
  const v = values.toSorted((a,b) => a-b);
  const i = v.length >> 1;
  return v.length % 2 ? v[i] : (v[i-1] + v[i]) / 2;
}

// Give each pair equal weight. Collapse the two warm guest launches before
// comparing arms, so they cannot double the number of independent samples.
function summarize(pairs, phase) {
  const metrics = ['mips', 'runMs', 'compiles', 'compileBytes', 'compileMs', 'linearBytes', 'rssBytes', 'peakRssKiB'];
  if (pairs[0].tier === 'jit') metrics.push('meanCompileUs');
  const row = {job:pairs[0].job, tier:pairs[0].tier, phase, pairs:pairs.length};
  for (const metric of metrics) {
    const value = arm => median(arm.runs.filter(r => r.phase === phase).map(r => r[metric]));
    const samples = pairs.map(p => [value(p.A), value(p.B)]);
    row[metric] = {
      stock:median(samples.map(([a]) => a)),
      candidate:median(samples.map(([,b]) => b)),
      deltaPct:samples.every(([a]) => a > 0) ? median(samples.map(([a,b]) => 100*(b-a)/a)) : null,
    };
  }
  return row;
}

function compare({stock, candidate, workloads, rounds, reverse}) {
  const elf = join(stock, 'guest/a64/kbench.elf');
  const harness = 'bin/kwemu-harness-jit.wasm';
  const files = {A:join(stock, harness), B:join(candidate, harness), elf, host, script};
  const hashes = () => Object.fromEntries(Object.entries(files).map(([k,path]) => [k, digest(readFileSync(path))]));
  const sha256 = hashes();
  const pairs = [], summary = [], checks = {}, caps = {};
  for (const job of workloads) for (const tier of tiers) {
    const group = [];
    for (let i = 0; i < rounds; i++) {
      const order = ((i % 4 === 1 || i % 4 === 2) !== reverse) ? 'BA' : 'AB';
      const pair = {job, tier, order, round:i+1};
      for (const arm of order) {
        console.error(job, tier, i+1, arm);
        const out = execFileSync(process.execPath, [script, '--measure', files[arm], elf, job, tier], {
          encoding:'utf8', stdio:['ignore','pipe','inherit'], timeout:120_000, killSignal:'SIGKILL', maxBuffer:64*1024,
        });
        const sample = JSON.parse(out);
        if (sample.elf !== sha256.elf || sample.wasm !== sha256[arm]) throw Error('Benchmark input changed');
        caps[tier] ??= sample.caps;
        if (sample.caps !== caps[tier]) throw Error('JIT host capabilities changed');
        checks[job] = checkRuns(sample.runs, checks[job]);
        pair[arm] = sample;
      }
      group.push(pair);
      pairs.push(pair);
    }
    for (const phase of ['cold','warm']) summary.push(summarize(group, phase));
  }
  const final = hashes();
  for (const key of Object.keys(sha256)) if (sha256[key] !== final[key]) throw Error('Changed input: ' + key);
  return {node:process.version, arch:process.arch, platform:process.platform, sha256, caps, checks, summary, pairs};
}

if (process.argv[1] && resolve(process.argv[1]) === script) {
  const args = process.argv.slice(2);
  if (args[0] === '--measure') console.log(JSON.stringify(measure(...args.slice(1))));
  else console.log(JSON.stringify(compare(parseOptions(args)), null, 2));
}
