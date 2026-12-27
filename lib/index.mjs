// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
import {makeJit} from './jit.mjs';
import {newCodeCache, cacheConstructor} from './code-cache.mjs';

/** Reuse generated Wasm modules. Storage and restoration are always explicit. */
export function createCodeCache(options) {
  return newCodeCache(options);
}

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

// Build a bounded input image without introducing host imports. Only explicitly
// supplied values travel into the guest, never process.env or a host path.
function guestInput(elf, argv, stdin, env, files) {
  const encoder = new TextEncoder();
  const encode = (value, name) => {
    if (typeof value !== 'string' || value.includes('\0')) throw new TypeError(name);
    return value;
  };
  const entries = (obj, name) => {
    if (!obj || typeof obj !== 'object' ||
        ![null, Object.prototype].includes(Object.getPrototypeOf(obj))) throw new TypeError(name);
    return Object.entries(obj);
  };
  const variables = env === undefined ? null : entries(env, 'env').map(([key, value]) => {
    if (!key || key.includes('=')) throw new TypeError('env key');
    return encode(key, 'env key') + '=' + encode(value, 'env value');
  });
  if (!Array.isArray(argv) || !argv.length || argv.length + (variables?.length ?? 3) > 1024)
    throw new TypeError('argv and env count');
  const strings = items => encoder.encode(items.map(item => encode(item, 'argv') + '\0').join(''));
  const args = strings(Array.from(argv));
  const environment = variables && strings(variables);
  const argBytes = args.length + (environment?.length ?? 0);
  let length = elf.length + argBytes;
  if (argBytes > MiB || length > 48 * MiB) throw new RangeError('Input too large');
  const inputs = [];
  function add(path, value) {
    const name = encoder.encode(path);
    if (name.length >= 4096) throw new RangeError('File path too long');
    const data = typeof value === 'string' ? encoder.encode(value) : value;
    if (!(data instanceof Uint8Array)) throw new TypeError('Expected string or Uint8Array input');
    const offset = length;
    length += name.length + data.length;
    if (length > 48 * MiB) throw new RangeError('Input too large');
    inputs.push({offset, name, data});
  }
  if (stdin !== undefined) add('', stdin);
  if (files !== undefined) {
    const list = entries(files, 'files');
    if (list.length > 64) throw new RangeError('Too many files');
    for (const [path, content] of list) {
      if (!encode(path, 'file path').startsWith('/') ||
          path.slice(1).split('/').some(s => !s || s === '.' || s === '..'))
        throw new TypeError('Expected absolute guest file path');
      add(path, content);
    }
  }
  return {args, environment, inputs, length};
}

const addressLimit = 1n << 48n;
function guestAddress(address) {
  if (typeof address !== 'bigint' || address < 0n || address >= addressLimit)
    throw new RangeError('Guest address');
  return address;
}

/** Compile once, then create an isolated Wasm instance for each guest. */
export async function createEngine(source, {cache} = {}) {
  const Module = cache === undefined ? WebAssembly.Module : cacheConstructor(cache);
  const module = source instanceof WebAssembly.Module ? source : await WebAssembly.compile(source);
  function load(elf, {argv = ['guest'], mode = 'jit', chain = false, maxOutput = MiB,
    stdin, files, env: variables, deterministic = false} = {}) {
    checkElf(elf);
    checkedInteger(maxOutput, 'maxOutput', 0);
    if (!['jit', 'decoded', 'reference'].includes(mode)) throw new RangeError('mode');
    if (typeof deterministic !== 'boolean') throw new TypeError('deterministic');
    const {args, environment, inputs, length} = guestInput(elf, argv, stdin, variables, files);
    if (typeof chain !== 'boolean') throw new TypeError('chain');
    const jit = makeJit(mode === 'jit', chain, Module);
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
    if ((deterministic || environment || inputs.length) && !api.uno_input)
      throw new Error('Rebuild UnoARM Wasm for Linux input and deterministic execution');
    const address = Number(api.kwh_buf(BigInt(length)));
    if (!address) throw new RangeError('Input too large');
    const memory = new Uint8Array(api.memory.buffer);
    memory.set(elf, address);
    memory.set(args, address + elf.length);
    if (environment) memory.set(environment, address + elf.length + args.length);
    for (const {offset, name, data} of inputs) {
      memory.set(name, address + offset);
      memory.set(data, address + offset + name.length);
    }
    function stream(i) {
      const chunks = output[i];
      const result = new Uint8Array(chunks.reduce((n, c) => n + c.length, 0));
      let offset = 0;
      for (const c of chunks) { result.set(c, offset); offset += c.length; }
      return result;
    }
    const flags = (mode === 'reference' ? 4 : 0) | (deterministic ? 8 : 0);
    const loaded = environment
      ? api.uno_load_env(BigInt(elf.length), BigInt(args.length), flags, BigInt(environment.length))
      : api.uno_load(BigInt(elf.length), BigInt(args.length), flags);
    if (loaded) throw new Error(new TextDecoder().decode(stream(1)).trim() || 'Guest load failed ' + loaded);
    for (const {offset, name, data} of inputs) {
      if (api.uno_input(BigInt(offset), BigInt(name.length), BigInt(data.length)))
        throw new Error('Could not register guest input');
    }
    const read = index => BigInt.asUintN(64, api.uno_state(index));
    function state() {
      if (failed) throw new Error('Guest stopped after an error');
      return {exitCode, instructions: read(33), syscalls: read(34), pc: read(32), sp: read(31),
        nzcv: Number(read(35)), x: Array.from({length: 31}, (_, i) => read(i)), jit: {...jit.stats}};
    }
    function advance(budget, points) {
      checkedInteger(budget, 'instruction budget');
      if (failed || exitCode !== null) throw new Error('Guest stopped');
      if (points?.length) {
        if (!api.uno_until) throw new Error('Rebuild UnoARM Wasm for breakpoints');
        const view = new DataView(api.memory.buffer, Number(api.uno_debug_buf()), points.length * 8);
        for (let i = 0; i < points.length; ++i) {
          const pc = guestAddress(points[i]);
          if (pc % 4n) throw new RangeError('Unaligned breakpoint');
          view.setBigUint64(i * 8, pc, true);
        }
      }
      try {
        const status = points?.length ? api.uno_until(BigInt(budget), BigInt(points.length)) : api.uno_step(BigInt(budget));
        if (status < -1) throw new Error('Guest not loaded');
        if (status >= 0) exitCode = status;
        return state();
      } catch (e) { failed = true; throw e; }
    }
    return {
      state,
      step(budget = 1) { return advance(budget); },
      runUntil(budget, breakpoints) {
        if (!Array.isArray(breakpoints) || breakpoints.length > 256) throw new RangeError('breakpoints');
        return advance(budget, breakpoints);
      },
      readMemory(address, length) {
        if (failed) throw new Error('Guest stopped after an error');
        guestAddress(address);
        checkedInteger(length, 'length', 0);
        if (length > MiB || address + BigInt(length) > addressLimit) throw new RangeError('Guest memory range');
        if (!api.uno_read) throw new Error('Rebuild UnoARM Wasm for memory inspection');
        const result = new Uint8Array(length);
        const buffer = new Uint8Array(api.memory.buffer, Number(api.uno_debug_buf()), 4096);
        for (let i = 0; i < length; i += buffer.length) {
          const n = Math.min(buffer.length, length - i);
          if (api.uno_read(address + BigInt(i), BigInt(n))) throw new RangeError('Unreadable guest memory');
          result.set(buffer.subarray(0, n), i);
        }
        return result;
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
