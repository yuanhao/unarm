// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
import {makeJit} from './jit.mjs';

const MiB = 1024 * 1024;
function checkedInteger(value, name, min = 1) {
  if (!Number.isSafeInteger(value) || value < min) throw new RangeError(name);
  return value;
}

// Reject unsupported files before copying guest bytes or calling the ELF loader.
// This runner is intended for trusted, statically linked test programs.
function checkElf(bytes) {
  if (!(bytes instanceof Uint8Array)) throw new TypeError('Expected Uint8Array');
  const v = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
  if (bytes.length < 64 || v.getUint32(0) !== 0x7f454c46 ||
      bytes[4] !== 2 || bytes[5] !== 1 || v.getUint16(18, true) !== 183 ||
      ![2, 3].includes(v.getUint16(16, true))) throw new Error('Expected little-endian AArch64 ELF64');
  const start = Number(v.getBigUint64(32, true));
  const size = v.getUint16(54, true), count = v.getUint16(56, true);
  if (start < 64 || size !== 56 || !count || start + size * count > bytes.length)
    throw new Error('Invalid ELF program header table');
  let loadable = false, total = 0n;
  for (let i = 0; i < count; i++) {
    const p = start + i * size;
    const type = v.getUint32(p, true);
    if (type === 3) throw new Error('Dynamic loader unsupported. Use a static ELF');
    if (type !== 1) continue;
    const off = v.getBigUint64(p + 8, true), va = v.getBigUint64(p + 16, true);
    const file = v.getBigUint64(p + 32, true), mem = v.getBigUint64(p + 40, true);
    total += mem;
    if (file > mem || off + file > BigInt(bytes.length) || va + mem > 0xfffff0000000n ||
        total > 512n * 1024n * 1024n) throw new Error('Invalid ELF load segment');
    if (mem && (v.getUint32(p + 4, true) & 1)) loadable = true;
  }
  if (!loadable) throw new Error('Missing executable segment');
}

/** Compile once, then create an isolated Wasm instance for each guest. */
export async function createEngine(source) {
  const module = source instanceof WebAssembly.Module ? source : await WebAssembly.compile(source);
  function load(elf, {argv = ['guest'], mode = 'jit', chain = false, maxOutput = MiB} = {}) {
    checkElf(elf);
    checkedInteger(maxOutput, 'maxOutput', 0);
    if (!['jit', 'decoded', 'reference'].includes(mode)) throw new RangeError('mode');
    if (!Array.isArray(argv) || !argv.length || argv.length > 1021 ||
        argv.some(a => typeof a !== 'string' || a.includes('\0'))) throw new TypeError('argv');
    const args = new TextEncoder().encode(argv.join('\0') + '\0');
    if (args.length > MiB || args.length + elf.length > 48 * MiB) throw new RangeError('Input too large');
    if (typeof chain !== 'boolean') throw new TypeError('chain');
    const jit = makeJit(mode === 'jit', chain);
    const output = [[], []];
    let written = 0, failed = false, exitCode = null;
    const env = {
      host_now_ns: () => performance.now() * 1e6,
      host_write(fd, ptr, len) {
        const count = Number(len);
        if (count > maxOutput - written) throw new RangeError('Guest output limit reached');
        if (count === 0) return;
        written += count;
        output[fd === 1 ? 0 : 1].push(new Uint8Array(api.memory.buffer, Number(ptr), count).slice());
      },
    };
    const {exports: api} = new WebAssembly.Instance(module, {env, unkernel: jit.imports});
    jit.attach(api);
    const address = Number(api.kwh_buf(BigInt(elf.length + args.length)));
    if (!address) throw new RangeError('Input too large');
    const memory = new Uint8Array(api.memory.buffer);
    memory.set(elf, address);
    memory.set(args, address + elf.length);
    function stream(i) {
      const chunks = output[i];
      const result = new Uint8Array(chunks.reduce((n, c) => n + c.length, 0));
      let offset = 0;
      for (const c of chunks) { result.set(c, offset); offset += c.length; }
      return result;
    }
    const loaded = api.uno_load(BigInt(elf.length), BigInt(args.length), mode === 'reference' ? 4 : 0);
    if (loaded) throw new Error(new TextDecoder().decode(stream(1)).trim() || 'Guest load failed ' + loaded);
    const read = index => BigInt.asUintN(64, api.uno_state(index));
    function state() {
      if (failed) throw new Error('Guest stopped after an error');
      return {exitCode, instructions: read(33), syscalls: read(34), pc: read(32), sp: read(31),
        nzcv: Number(read(35)), x: Array.from({length: 31}, (_, i) => read(i)), jit: {...jit.stats}};
    }
    return {
      state,
      step(budget = 1) {
        checkedInteger(budget, 'instruction budget');
        if (failed || exitCode !== null) throw new Error('Guest stopped');
        try {
          const status = api.uno_step(BigInt(budget));
          if (status < -1) throw new Error('Guest not loaded');
          if (status >= 0) exitCode = status;
          return state();
        } catch (e) { failed = true; throw e; }
      },
      output() { return {stdout: stream(0), stderr: stream(1)}; },
    };
  }
  return {
    load,
    run(elf, {budget = 100_000_000, ...options} = {}) {
      const guest = load(elf, options);
      return {...guest.step(budget), ...guest.output()};
    },
  };
}
