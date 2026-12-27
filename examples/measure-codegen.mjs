// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
// Offline measurement only. Translate file-backed A64 code without running
// it. Only trusted, locally built translator modules may be instantiated.
import assert from 'node:assert/strict';
import {readFileSync as read} from 'node:fs';

const policy = process.argv[2] === '--policy';
const [path, list, ...rest] = process.argv.slice(policy ? 3 : 2);
if (!path || rest.length) throw Error('Usage: npm run bench:compiler -- program.elf [offsets.json]');
const elf = read(path);
const valid = n => Number.isSafeInteger(n) && n >= 0;
const u64 = at => {
  const n = Number(elf.readBigUInt64LE(at));
  if (!valid(n)) throw Error('ELF offset or address exceeds safe integer range');
  return n;
};
if (elf.length < 64 || elf.readUInt32LE(0) !== 0x464c457f ||
    elf[4] !== 2 || elf[5] !== 1 || elf.readUInt16LE(18) !== 183) {
  throw Error('Expected little-endian ELF64 for AArch64');
}
const start = u64(32), width = elf.readUInt16LE(54), count = elf.readUInt16LE(56);
if (width < 56 || start + count * width > elf.length) throw Error('Invalid ELF program headers');
const loads = [];
for (let i = 0; i < count; i++) {
  const p = start + i * width;
  if (elf.readUInt32LE(p) !== 1 || !(elf.readUInt32LE(p + 4) & 1)) continue;
  const off = u64(p + 8), va = u64(p + 16), size = u64(p + 32);
  if (off + size > elf.length || va + size + 0x40000000 >= 2 ** 48 ||
      off % 4096 !== va % 4096) throw Error('Invalid or unaligned executable segment');
  loads.push({off, va, end:off + size});
}
if (!loads.length) throw Error('Missing executable segment');

// With explicit file offsets, require complete executable pages. For a
// small fixture, zero-pad only the bytes outside the selected segment.
let offsets = [];
if (list) {
  const raw = JSON.parse(read(list, 'utf8'));
  if (!Array.isArray(raw) || raw.length > 8192 || !raw.every(n => valid(n) && n % 4 === 0)) {
    throw Error('Pass up to 8192 aligned, nonnegative numeric file offsets');
  }
  offsets = [...new Set(raw)];
} else {
  for (const seg of loads) {
    for (let off = Math.ceil(seg.off / 4) * 4; off + 4 <= seg.end && offsets.length < 256; off += 4) offsets.push(off);
  }
}
const pages = new Map(), probes = [];
for (const off of offsets) {
  const base = off - off % 4096;
  const seg = loads.find(s => list ? s.off <= base && base + 4096 <= s.end : s.off <= off && off + 4 <= s.end);
  if (!seg) continue;
  const key = seg.off + '/' + base;
  if (!pages.has(key)) {
    const page = Buffer.alloc(4096);
    const lo = Math.max(seg.off, base);
    elf.copy(page, lo - base, lo, Math.min(seg.end, base + 4096));
    pages.set(key, page);
  }
  probes.push({page:pages.get(key), pc:BigInt(0x40000000 + seg.va + (off - seg.off))});
}
if (!probes.length) throw Error('No eligible code samples');

function translator(tag) {
  const url = new URL('../zig-out/codegen/' + tag + '/bin/a64-precompile.wasm', import.meta.url);
  const deny = () => { throw Error('Offline probe attempted to modify live JIT slots'); };
  const {exports:r} = new WebAssembly.Instance(new WebAssembly.Module(read(url)), {
    unkernel: {
      kw_host_jit_caps: () => 1 | 2 | 8 | 16 | 32 | 64 | 128 | 512,
      kw_host_jit_compile:deny, kw_host_jit_free:deny,
    },
  });
  const emit = ({page,pc}) => {
    new Uint8Array(r.memory.buffer, Number(r.inputPage()), 4096).set(page);
    const n = Number(r.translate(pc));
    return Buffer.from(new Uint8Array(r.memory.buffer, Number(r.outputBytes()), n));
  };
  const guard = () => new Uint32Array(r.memory.buffer, Number(r.guardWords()), Number(r.guardLength())).slice();
  return {tag, emit, guard, bytes:0, translated:0, smaller:0, larger:0, changed:0, ms:[]};
}
const modes = policy ? ['opt','proven','ir','selective'] : ['baseline','opt','compact','proven','ir','selective'];
const rows = modes.map(translator);
for (const probe of probes) {
  let original, words;
  for (const row of rows) {
    const code = row.emit(probe);
    original ??= code;
    words ??= row.guard();
    assert.deepEqual(row.guard(), words);
    assert.equal(code.length === 0, original.length === 0);
    if (!code.length) continue;
    assert(WebAssembly.validate(code), 'Invalid generated module');
    row.translated++;
    row.bytes += code.length;
    if (code.length < original.length) row.smaller++;
    if (code.length > original.length) row.larger++;
    if (!code.equals(original)) row.changed++;
  }
}
assert(rows[0].translated > 0, 'No blocks translated');
const iterations = 20;
for (let round = 0; round < 12; round++) {
  for (const row of round % 2 ? [...rows].reverse() : rows) {
    let n = 0;
    const t = performance.now();
    for (let i = 0; i < iterations; i++) for (const probe of probes) n += row.emit(probe).length;
    const elapsed = performance.now() - t;
    assert.equal(n, row.bytes * iterations);
    if (round >= 2) row.ms.push(+elapsed.toFixed(3));
  }
}
function median(samples) {
  const times = [...samples].sort((a,b) => a-b);
  const mid = times.length / 2;
  return (times[mid - 1] + times[mid]) / 2;
}
for (const row of rows) {
  row.medianMs = median(row.ms);
  row.pairedPct = median(row.ms.map((ms, i) => 100 * (ms / rows[0].ms[i] - 1)));
}
console.log(JSON.stringify({pages:pages.size, sites:probes.length, excluded:offsets.length-probes.length, iterations, rows}));
