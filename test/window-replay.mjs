// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
// Test-only ARM64 CPU windows for the standalone memory64 SDK. The caller
// supplies trusted, in-memory fixtures. No syscall handling, I/O or snapshots.
import {makeJit} from '../lib/jit.mjs';

const pageBytes = 4096;
const cpuBytes = 9 << 20;
const regBytes = 800;
const scratchBytes = 32 << 20;
const pages = 384;
const frameStart = 512;

function check(condition, message) {
  if (!condition) throw new Error(message);
}

function bytes(value, n) {
  return value instanceof Uint8Array && value.byteLength === n;
}

function equal(actual, start, expected) {
  for (let i = 0; i < expected.length; ++i) {
    if (actual[start + i] !== expected[i]) return false;
  }
  return true;
}

// Rebuild just the four levels of translation that the window needs.
// Physical frame numbers are local. Virtual aliases share a backing frame.
export function prepareWindow(input) {
  const {regs, after, ic, want, n, event, map, pages: frames} = input;
  check(bytes(regs, regBytes) && bytes(after, regBytes) && bytes(event, 24), 'window state');
  check(typeof ic === 'bigint' && BigInt.asUintN(64, ic) === ic, 'instruction count');
  check(Number.isSafeInteger(want) && want > 0 && want <= 1_000_000 &&
    Number.isSafeInteger(n) && n >= 0 && n <= want, 'window budget');
  check(Array.isArray(frames) && frames.length <= pages && map instanceof Map && map.size <= pages, 'window size');
  for (const frame of frames) {
    check(bytes(frame.start, pageBytes) && (frame.end === undefined || bytes(frame.end, pageBytes)), 'frame size');
  }
  const words = new Uint32Array(frameStart * 1024);
  const used = new Set();
  let next = 1;
  for (const [vpn, [frame, flags]] of map) {
    check(Number.isSafeInteger(vpn) && vpn >= 0 && vpn < 2 ** 36, 'virtual page');
    check(Number.isSafeInteger(frame) && frame >= 0 && frame < frames.length, 'frame index');
    check(Number.isInteger(flags) && flags >= 0 && flags <= 255 && (flags & 81) === 81 &&
      (flags & 14) !== 0 && (flags & 6) !== 4, 'page permissions');
    used.add(frame);
    // PTEs are little-endian u64 with the low 10 bits reserved for flags.
    let table = 0;
    for (let level = 3; level > 0; --level) {
      const entry = table * 1024 + 2 * (Math.floor(vpn / 2 ** (9 * level)) % 512);
      if (words[entry] === 0) {
        check(next < frameStart, 'too many page tables');
        words[entry] = (next++ << 10) | 1;
      }
      table = words[entry] >>> 10;
    }
    words[table * 1024 + (vpn % 512) * 2] = ((frameStart + frame) << 10) | flags;
  }
  check(used.size === frames.length, 'unmapped frame');
  // Own the mapping, not the contents. Callers must keep the bytes immutable.
  return {regs, after, ic, want, n, event, frames, tables: words.slice(0, next * 1024)};
}

export function createReplay(module, mode = 'jit') {
  check(['reference', 'decoded', 'jit'].includes(mode), 'engine mode');
  const jit = makeJit(mode === 'jit', true);
  const env = {
    host_write() { throw new Error('unexpected guest output'); },
    host_now_ns() { throw new Error('unexpected guest time request'); }
  };
  const {exports: api} = new WebAssembly.Instance(module, {env, unkernel: jit.imports});
  jit.attach(api);
  check(api.kw_abi_version() === 7, 'expected CPU ABI 7');
  const start = Number(api.kwh_buf(BigInt(scratchBytes)));
  const cpu = Math.ceil(start / 16) * 16;
  const regs = cpu + cpuBytes;
  const ram = Math.ceil((regs + regBytes) / pageBytes) * pageBytes;
  const end = ram + (frameStart + pages) * pageBytes;
  const mem = new Uint8Array(api.memory.buffer);
  check(start > 0 && end <= start + scratchBytes && end <= mem.length, 'SDK scratch space');
  const state = new DataView(mem.buffer, cpu, 72);
  const processor = BigInt(cpu), registers = BigInt(regs);
  const execute = mode === 'reference' ? api.kw_debug_run_ref : api.kw_run;
  api.kw_cpu_init(processor);
  state.setBigUint64(0, BigInt(ram), true);
  let closed = false;
  return {
    get chaining() { return jit.stats.chaining; },
    step(window) {
      check(!closed, 'replay closed');
      const {frames, tables, ic, want, n, event, after} = window;
      check(tables instanceof Uint32Array && tables.byteLength <= frameStart * pageBytes &&
        frames.length <= pages && bytes(window.regs, regBytes), 'invalid plan');
      // These windows begin after exception return with no reservation.
      api.kw_set_pgd(processor, 0n);
      mem.set(new Uint8Array(tables.buffer, tables.byteOffset, tables.byteLength), ram);
      for (let i = 0; i < frames.length; ++i) {
        mem.set(frames[i].start, ram + (frameStart + i) * pageBytes);
      }
      mem.set(window.regs, regs);
      state.setBigUint64(24, BigInt(want), true);
      state.setBigUint64(32, ic, true);
      const t = performance.now();
      const reason = execute(processor, registers);
      const ms = performance.now() - t;
      check(jit.stats.failures === 0, 'Wasm compilation failure');
      check(reason === event[0] && equal(mem, cpu + 40, event), 'exit mismatch');
      check(state.getBigUint64(24, true) === BigInt(want - n) &&
        state.getBigUint64(32, true) === BigInt.asUintN(64, ic + BigInt(n)), 'budget mismatch');
      check(equal(mem, regs, after), 'register mismatch');
      for (let i = 0; i < frames.length; ++i) {
        check(equal(mem, ram + (frameStart + i) * pageBytes, frames[i].end ?? frames[i].start), 'page mismatch');
      }
      return {ms, instructions: n, modules: jit.stats.compiled};
    },
    close() {
      closed = true;
      mem.fill(0, cpu, end);
    }
  };
}
