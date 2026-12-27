// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
import test from 'node:test';
import assert from 'node:assert/strict';
import {execFileSync} from 'node:child_process';
import {createHash} from 'node:crypto';
import {readFile} from 'node:fs/promises';
import {createCodeCache, createEngine} from '../lib/index.mjs';
import {sdkPath} from './sdk-path.mjs';

const module = await WebAssembly.compile(await readFile(sdkPath));
const sumPath = new URL('../zig-out/sum.elf', import.meta.url);
const sum = await readFile(sumPath);
const answer = 500000500000n;
function variant(opcode) {
  const elf = Buffer.from(sum);
  const at = elf.indexOf(Buffer.from([0x73, 0x02, 0x14, 0x8b])); // ADD X19,X19,X20
  assert.ok(at >= 0);
  elf[at + 3] = opcode;
  return elf;
}
const sub = variant(0xcb), xor = variant(0xca);

test('one cache serves independent engines without sharing instances or affecting guest counters', async () => {
  const cache = createCodeCache();
  const control = await createEngine(module);
  const expected = control.run(sum);
  const [a,b] = await Promise.all([createEngine(module,{cache}),createEngine(module,{cache})]);
  const paused = a.load(sum);
  const checkpoint = paused.step(1_000_000);
  assert.ok(checkpoint.jit.compiled > 0);
  assert.equal(cache.stats().misses, checkpoint.jit.compiled);
  assert.deepEqual(b.run(sum), expected);
  assert.equal(cache.stats().hits, expected.jit.compiled);
  assert.deepEqual(paused.state(), checkpoint);
  const before = cache.stats();
  for (const mode of ['decoded','reference']) assert.equal(b.run(sum,{mode}).x[19], answer);
  assert.deepEqual(cache.stats(), before);
  cache.clear();
  assert.equal(cache.stats().entries, 0);
  assert.equal(cache.stats().bytes, 0);
  assert.equal(paused.step(4_000_000).x[19], answer);
  assert.deepEqual(paused.output().stdout, expected.stdout);
});

test('a fresh Node process precompiles the saved bytecode before the first guest', async () => {
  const cache = createCodeCache();
  const cold = (await createEngine(module,{cache})).run(sum);
  assert.equal(cache.stats().misses, cold.jit.compiled);
  const snapshot = await cache.snapshot();
  const script = `
    import {readFileSync} from 'node:fs';
    import {createEngine,createCodeCache} from '${new URL('../lib/index.mjs', import.meta.url)}';
    const cache = createCodeCache();
    await cache.restore(readFileSync(0));
    const before = cache.stats();
    const engine = await createEngine(readFileSync(new URL(process.argv[1])), {cache});
    const guest = engine.run(readFileSync(new URL(process.argv[2])));
    console.log(JSON.stringify({before, after:cache.stats(), jit:guest.jit,
      exit:guest.exitCode, stdout:new TextDecoder().decode(guest.stdout)}));
  `;
  const output = execFileSync(process.execPath, ['--input-type=module','-e',script,sdkPath.href,sumPath.href],
    {input:snapshot,encoding:'utf8',timeout:30_000});
  const {before,after,jit,exit,stdout} = JSON.parse(output);
  assert.equal(before.precompiled, cache.stats().entries);
  assert.ok(before.precompiled > 0);
  assert.equal(before.hits, 0);
  assert.equal(after.hits, cold.jit.compiled);
  assert.equal(after.misses, 0);
  assert.deepEqual(jit, cold.jit);
  assert.equal(exit, 0);
  assert.equal(stdout, answer + '\n');
});

test('same PC and length cannot authorize a different translation, and LRU order survives restore', async () => {
  const cache = createCodeCache({maxEntries:2});
  const engine = await createEngine(module,{cache});
  const first = engine.run(sum);
  const changed = engine.run(sub);
  assert.equal(changed.jit.bytes, first.jit.bytes);
  assert.equal(changed.x[19], BigInt.asUintN(64, -answer));
  assert.equal(cache.stats().misses, 2);
  assert.equal(cache.stats().hits, 0);
  assert.equal(engine.run(sum).x[19], answer);
  const snapshot = await cache.snapshot();
  cache.clear();
  await cache.restore(snapshot);
  assert.equal(engine.run(xor).x[19], 1_000_000n);
  assert.deepEqual(engine.run(sum), first);
  assert.equal(cache.stats().hits, 2);
  assert.equal(cache.stats().evictions, 1);
  assert.deepEqual(engine.run(sub), changed);
  assert.equal(cache.stats().misses, 4);
  assert.equal(cache.stats().entries, 2);
});

test('byte and entry limits are independent and oversized modules still run', async () => {
  const size = (await createEngine(module)).run(sum).jit.bytes;
  const cache = createCodeCache({maxBytes:size});
  const engine = await createEngine(module,{cache});
  engine.run(sum);
  engine.run(sub);
  assert.equal(cache.stats().evictions, 1);
  assert.equal(cache.stats().bytes, size);
  const tiny = createCodeCache({maxBytes:size-1});
  assert.equal((await createEngine(module,{cache:tiny})).run(sum).x[19], answer);
  assert.equal(tiny.stats().bypassed, 1);
  assert.equal(tiny.stats().entries, 0);
  await assert.rejects(tiny.restore(await cache.snapshot()), RangeError);
  await assert.rejects(createEngine(module,{cache:{}}), TypeError);
  for (const options of [{maxBytes:0},{maxBytes:65*1024*1024},{maxEntries:8193},{maxEntries:1.5}])
    assert.throws(() => createCodeCache(options), RangeError);
});

test('invalid snapshots never replace live code, even when the framing checksum is valid', async () => {
  const cache = createCodeCache();
  const engine = await createEngine(module,{cache});
  engine.run(sum);
  const good = Buffer.from(await cache.snapshot());
  function sign(data) {
    return Buffer.concat([data, createHash('sha256').update(data).digest()]);
  }
  const frame = good.subarray(0,-32);
  const changed = Buffer.from(good);
  changed[30] ^= 1;
  const malformed = Buffer.from(frame);
  malformed[16] = 1; // invalidate Wasm magic
  const duplicate = Buffer.concat([frame, frame.subarray(12)]);
  duplicate.writeUInt32LE(2,8);
  const before = cache.stats();
  for (const bad of [null, good.subarray(0,7), good.subarray(0,-1), changed, sign(frame.subarray(0,-1)),
    sign(malformed), sign(duplicate), sign(Buffer.concat([frame, Buffer.of(0)]))])
    await assert.rejects(cache.restore(bad));
  assert.deepEqual(cache.stats(), before);
  assert.deepEqual(Buffer.from(await cache.snapshot()), good);
  assert.equal(engine.run(sum).x[19], answer);
  assert.equal(cache.stats().hits, 1);
});

test('restoration copies its input and does not race a clear or an active guest', async () => {
  const cache = createCodeCache();
  const engine = await createEngine(module, {cache});
  engine.run(sum);
  const good = await cache.snapshot();
  const mutable = Buffer.from(good);
  const restoring = cache.restore(mutable);
  mutable.fill(0);
  await restoring;
  assert.deepEqual(await cache.snapshot(), good);
  const interrupted = cache.restore(good);
  cache.clear();
  await assert.rejects(interrupted, /changed/);
  assert.equal(cache.stats().entries, 0);
  const second = cache.restore(good);
  engine.run(sub);
  await assert.rejects(second, /changed/);
  assert.equal(cache.stats().entries, 1);
  assert.equal(engine.run(sub).x[19], BigInt.asUintN(64, -answer));
  assert.equal(cache.stats().hits, 1);
});
