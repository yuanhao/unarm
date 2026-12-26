// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
// After npm run build: PROGRAMS=8000 SEED=70091 node test/compiler-fuzz.mjs [sdk.wasm]
// Add --traps to replay the original corpus with unallocated compare encodings.
import assert from 'node:assert/strict';
import {readFile} from 'node:fs/promises';
import {makeJit} from '../lib/jit.mjs';
import {loop} from './replay-fixtures.mjs';
import {prepareWindow} from './window-replay.mjs';

const programs = Number(process.env.PROGRAMS ?? 8000);
const seed = Number(process.env.SEED ?? 70091);
assert(Number.isSafeInteger(programs) && programs > 0, 'PROGRAMS must be a positive integer');
assert(Number.isInteger(seed) && seed > 0 && seed <= 0xffff_ffff, 'SEED must be a nonzero uint32');
const args = process.argv.slice(2);
const traps = args.includes('--traps');
const paths = args.filter(arg => arg !== '--traps');
assert(paths.length <= 1 && !paths[0]?.startsWith('-'), 'Usage: node test/compiler-fuzz.mjs [--traps] [sdk.wasm]');

// Keep the generator and its call order stable so a failure can be replayed
// either in isolation or after the exact same sequence of code replacements.
let state = seed;
function random(limit) {
  state ^= state << 13;
  state ^= state >>> 17;
  state ^= state << 5;
  return (state >>> 0) % limit;
}

// Reusing a small set of registers encourages aliases, overwritten definitions
// and chains of W and X reads. Register 31 selects SP or ZR by instruction.
const reg = () => random(6) === 0 ? 31 : random(5);
function instruction() {
  const sf = random(2), base = sf << 31, op = random(23);
  const rd = reg(), rn = reg() << 5, rm = reg() << 16, width = 32 + sf * 32;
  if (op < 3) { // MOVN, MOVZ, MOVK
    return base | [0x12800000, 0x52800000, 0x72800000][op] |
      (random(width / 16) << 21) | (random(65536) << 5) | rd;
  }
  // ADD/SUB with optional NZCV, register logic, SBFM/UBFM, CSEL family, MUL.
  if (op < 6) return base | 0x11000000 | (random(4) << 29) | (random(2) << 22) | (random(4096) << 10) | rn | rd;
  if (op < 10) return base | 0x0b000000 | (random(4) << 29) | rm | rn | rd;
  if (op < 13) return base | 0x0a000000 | (random(4) << 29) | rm | rn | rd;
  if (op < 15) return base | 0x13000000 | (random(2) << 30) | (sf << 22) |
    (random(width) << 16) | (random(width) << 10) | rn | rd;
  if (op < 18) return base | 0x1a800000 | (random(2) << 30) | rm |
    (random(16) << 12) | (random(2) << 10) | rn | rd;
  if (op < 20) return base | 0x1b007c00 | rm | rn | rd;
  if (op === 20) return base | 0x12000000 | (random(4) << 29) |
    (random(width - 1) << 10) | (sf << 22) | rn | rd;
  // Exercise the transition to the existing CCMP/CCMN and ADC/SBC emitters.
  // Clearing S in a conditional compare tests a precise illegal instruction.
  if (op === 21) return base | (traps ? 0x1a400000 : 0x3a400000) |
    (random(2) << 30) | rm | (random(16) << 12) | rn | random(16);
  return base | 0x1a000000 | (random(4) << 29) | rm | rn | rd;
}

function branch(delta) {
  const form = random(3);
  if (form === 0) return 0x54000000 | ((delta & 0x7ffff) << 5) | random(16);
  if (form === 1) return 0x34000000 | (random(2) << 31) | (random(2) << 24) |
    ((delta & 0x7ffff) << 5) | reg();
  return 0x36000000 | (random(2) << 31) | (random(2) << 24) |
    (random(32) << 19) | ((delta & 0x3fff) << 5) | reg();
}

const module = await WebAssembly.compile(await readFile(paths[0] ?? new URL('../zig-out/unoarm.wasm', import.meta.url)));
const jit = makeJit(true, true);
const env = {
  host_write() { throw new Error('unexpected guest output'); },
  host_now_ns() { throw new Error('unexpected guest time request'); },
};
// cap_eager makes even a single visit eligible for compilation.
const unkernel = {...jit.imports, kw_host_jit_caps: () => jit.imports.kw_host_jit_caps() | 4};
const {exports: api} = new WebAssembly.Instance(module, {env, unkernel});
jit.attach(api);
assert.equal(api.kw_abi_version(), 7);

// Follow the ABI 7 layout in include/kw_emu.h. Use the same one-page RX
// mapping as the replay tests, with no guest stores or syscall handling.
const scratch = 32 << 20, page = 4096;
const start = Number(api.kwh_buf(BigInt(scratch)));
const cpu = Math.ceil(start / 16) * 16;
const registers = cpu + (9 << 20);
const ram = Math.ceil((registers + 800) / page) * page;
const code = ram + 512 * page;
const memory = Buffer.from(api.memory.buffer);
assert(start > 0 && code + page <= start + scratch && code + page <= memory.length, 'SDK scratch space');
api.kw_cpu_init(BigInt(cpu));
memory.writeBigUInt64LE(BigInt(ram), cpu);
memory.set(new Uint8Array(prepareWindow(loop()).tables.buffer), ram);

function run(execute, initial, budget) {
  memory.set(initial, registers);
  memory.writeBigUInt64LE(BigInt(budget), cpu + 24);
  memory.writeBigUInt64LE(0n, cpu + 32);
  api.kw_set_pgd(BigInt(cpu), 0n);
  const reason = execute(BigInt(cpu), BigInt(registers));
  assert.equal(reason, memory.readUInt32LE(cpu + 40), 'event kind');
  assert(reason === 0 || reason === 1 || (traps && reason === 3), 'unexpected event ' + reason);
  // Copy the whole register file, remaining budget, retired count and event
  // before the next engine executes on the same mapping.
  return Buffer.concat([memory.subarray(registers, registers + 800), memory.subarray(cpu + 24, cpu + 64)]);
}

for (let i = 0; i < programs; ++i) {
  const caseSeed = state >>> 0;
  const ops = Array.from({length: 6 + random(24)}, instruction);
  if (random(2)) ops[4] = branch(ops.length - 4);
  if (random(2)) ops.push(branch(-ops.length));
  ops.push(0xd4000001); // SVC #0
  ops.forEach((op, j) => memory.writeUInt32LE(op >>> 0, code + 4 * j));
  const initial = Buffer.alloc(800);
  for (let j = 0; j < 64; ++j) initial.writeUInt32LE(random(2 ** 32), 4 * j);
  initial.writeUInt32LE(random(16) * 2 ** 28, 264);
  initial.writeBigUInt64LE(BigInt(page), 256);
  const budget = ops.length * 3 + random(36);
  try {
    const ref = run(api.kw_debug_run_ref, initial, budget);
    const actual = run(api.kw_run, initial, budget);
    assert.equal(jit.stats.failures, 0, 'Wasm compilation failure');
    const offset = ref.findIndex((byte, j) => byte !== actual[j]);
    if (offset >= 0) {
      const field = offset < 800 ? 'regs' : offset < 808 ? 'budget' : offset < 816 ? 'icount' : 'event';
      throw new Error(`${field} differs at byte ${offset}: reference ${ref[offset]}, JIT ${actual[offset]}`);
    }
  } catch (error) {
    console.error(JSON.stringify({seed, programs: i + 1, caseSeed, traps, budget,
      words: ops.map(op => '0x' + (op >>> 0).toString(16).padStart(8, '0')), ...jit.stats}));
    throw error;
  }
}
assert(jit.stats.compiled > 0, 'No Wasm code compiled');
console.log(JSON.stringify({seed, programs, traps, ...jit.stats}));
