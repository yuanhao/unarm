// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
// One opt-in store per caller. No instance, memory, imports or slots survive.
let cacheConstructors;
const cacheMagic = 0x43434155; // UACC, little endian
const headerSize = 12, digestSize = 32;

function equalCode(a, b) {
  if (a.length !== b.length) return false;
  for (let i = 0; i < a.length; i++) if (a[i] !== b[i]) return false;
  return true;
}

function emptyCache() {
  return {ordered:new Set(), index:new Map(), bytes:0, resident:0};
}

// Same-shape blocks often have identical lengths. The index limits the
// candidates to compare, but only equalCode can authorize a module hit.
function codeKey(bytes) {
  const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.length);
  let key = bytes.length, i = 0;
  for (; i + 4 <= bytes.length; i += 4) key = Math.imul(key ^ view.getUint32(i, true), 0x9e3779b1);
  for (; i < bytes.length; i++) key = Math.imul(key ^ bytes[i], 0x9e3779b1);
  return key;
}

function findCode(store, key, bytes) {
  const bucket = store.index.get(key);
  if (bucket) for (const entry of bucket) if (equalCode(entry.bytes, bytes)) return entry;
}

function addCode(store, key, bytes, module) {
  const entry = {key, bytes, module};
  store.ordered.add(entry);
  if (!store.index.has(key)) store.index.set(key, new Set());
  store.index.get(key).add(entry);
  store.bytes += bytes.length;
  if (module) store.resident++;
}

// Both JIT layouts emit a single function export "f" at index zero.
// Call only after validation or compilation. Walk whole sections so bytes
// inside a data/custom section cannot masquerade as an export.
function checkEntry(code) {
  for (let i = 8; i < code.length;) {
    const section = code[i++];
    let size = 0, shift = 0;
    do {
      size += (code[i] & 127) * 2 ** shift;
      shift += 7;
    } while (code[i++] & 128);
    if (section === 7) {
      if (size === 5 && code[i] === 1 && code[i+1] === 1 && code[i+2] === 102 &&
          code[i+3] === 0 && code[i+4] === 0) return;
      break;
    }
    i += size;
  }
  throw Error('Missing JIT entry');
}

function warmupLimits({maxModules = 8, maxBytes = 64 * 1024} = {}) {
  if (!Number.isSafeInteger(maxModules) || maxModules < 0 || maxModules > 8192) throw RangeError('maxModules');
  if (!Number.isSafeInteger(maxBytes) || maxBytes < 0 || maxBytes > 64 * 1024 * 1024) throw RangeError('maxBytes');
  return {maxModules, maxBytes};
}

function warmupPlan(store, {maxModules, maxBytes}) {
  const plan = [];
  if (!maxModules || !maxBytes || store.resident === store.ordered.size) return plan;
  for (const entry of [...store.ordered].reverse()) {
    if (entry.module || entry.bytes.length > maxBytes) continue;
    plan.push(entry);
    maxBytes -= entry.bytes.length;
    if (plan.length === maxModules || !maxBytes) break;
  }
  return plan;
}

async function codeDigest(bytes) {
  if (!globalThis.crypto?.subtle) throw Error('Code snapshots require Web Crypto');
  return new Uint8Array(await globalThis.crypto.subtle.digest('SHA-256', bytes));
}

export function newCodeCache({maxEntries = 512, maxBytes = 4 * 1024 * 1024} = {}) {
  if (!Number.isSafeInteger(maxEntries) || maxEntries < 1 || maxEntries > 8192) throw RangeError('maxEntries');
  if (!Number.isSafeInteger(maxBytes) || maxBytes < 1 || maxBytes > 64 * 1024 * 1024) throw RangeError('maxBytes');
  let store = emptyCache(), revision = 0;
  let hits = 0, misses = 0, evictions = 0, bypassed = 0, precompiled = 0, lazyCompiles = 0;
  let warming = false;

  // This constructor replaces WebAssembly.Module only in opted-in engines.
  // Source views point into the guest's reusable emitter scratch buffer.
  function CachedModule(source) {
    revision++;
    if (source.length > maxBytes) {
      misses++;
      bypassed++;
      return new WebAssembly.Module(source);
    }
    const key = codeKey(source);
    const entry = findCode(store, key, source);
    if (entry) {
      if (entry.module) hits++;
      else {
        misses++;
        entry.module = new WebAssembly.Module(entry.bytes);
        store.resident++;
        lazyCompiles++;
      }
      store.ordered.delete(entry);
      store.ordered.add(entry);
      return entry.module;
    }
    misses++;
    const bytes = new Uint8Array(source);
    const module = new WebAssembly.Module(bytes);
    while (store.ordered.size >= maxEntries || store.bytes + bytes.length > maxBytes) {
      const oldest = store.ordered.values().next().value;
      store.ordered.delete(oldest);
      const size = oldest.bytes.length;
      const bucket = store.index.get(oldest.key);
      bucket.delete(oldest);
      if (!bucket.size) store.index.delete(oldest.key);
      store.bytes -= size;
      if (oldest.module) store.resident--;
      evictions++;
    }
    addCode(store, key, bytes, module);
    return module;
  }

  async function snapshot() {
    const end = headerSize + store.ordered.size * 4 + store.bytes;
    const bytes = new Uint8Array(end + digestSize);
    const view = new DataView(bytes.buffer);
    view.setUint32(0, cacheMagic, true);
    view.setUint32(4, 1, true);
    view.setUint32(8, store.ordered.size, true);
    let offset = headerSize;
    for (const entry of store.ordered) {
      view.setUint32(offset, entry.bytes.length, true);
      bytes.set(entry.bytes, offset + 4);
      offset += 4 + entry.bytes.length;
    }
    bytes.set(await codeDigest(bytes.subarray(0, end)), end);
    return bytes;
  }

  async function restore(input, budget) {
    const start = revision;
    const limits = warmupLimits(budget);
    if (!(input instanceof Uint8Array)) throw TypeError('Expected Uint8Array snapshot');
    const end = input.length - digestSize;
    if (end < headerSize || end > headerSize + 4 * maxEntries + maxBytes) throw RangeError('Snapshot size');
    const bytes = new Uint8Array(input); // Also copies Node Buffer inputs before the first await.
    const view = new DataView(bytes.buffer);
    if (view.getUint32(0, true) !== cacheMagic || view.getUint32(4, true) !== 1)
      throw Error('Unsupported code cache format');
    const count = view.getUint32(8, true);
    if (count > maxEntries || end - headerSize - 4 * count > maxBytes) throw RangeError('Snapshot exceeds limits');
    if (!equalCode(await codeDigest(bytes.subarray(0, end)), bytes.subarray(end)))
      throw Error('Invalid code cache checksum');
    if (start !== revision) throw Error('Cache changed during restore');
    const next = emptyCache();
    let offset = headerSize;
    for (let i = 0; i < count; i++) {
      if (offset + 4 > end) throw Error('Truncated code cache');
      const size = view.getUint32(offset, true);
      offset += 4;
      if (!size || offset + size > end) throw Error('Invalid code length');
      const code = bytes.slice(offset, offset + size);
      offset += size;
      const key = codeKey(code);
      if (findCode(next, key, code)) throw Error('Duplicate code');
      // Re-importing an unchanged snapshot need not compile resident code.
      addCode(next, key, code, findCode(store, key, code)?.module ?? null);
    }
    if (offset !== end) throw Error('Trailing code cache bytes');
    const plan = new Set(warmupPlan(next, limits));
    for (const entry of next.ordered) {
      if (entry.module || plan.has(entry)) continue;
      if (!WebAssembly.validate(entry.bytes)) throw Error('Invalid cached Wasm');
      checkEntry(entry.bytes);
    }
    for (const entry of plan) {
      entry.module = await WebAssembly.compile(entry.bytes);
      if (start !== revision) throw Error('Cache changed during restore');
      checkEntry(entry.bytes);
      next.resident++;
    }
    store = next;
    precompiled += plan.size;
    revision++;
  }

  async function warmup(budget) {
    if (warming) throw Error('Warmup already running');
    const target = store;
    const plan = warmupPlan(target, warmupLimits(budget));
    let modules = 0, bytes = 0;
    warming = true;
    try {
      for (const entry of plan) {
        if (target !== store) break;
        if (entry.module || !target.ordered.has(entry)) continue;
        const module = await WebAssembly.compile(entry.bytes);
        // A guest may have used or evicted this entry while we yielded.
        if (target !== store || entry.module || !target.ordered.has(entry)) continue;
        entry.module = module;
        target.resident++;
        revision++;
        precompiled++;
        modules++;
        bytes += entry.bytes.length;
      }
      return {modules, bytes};
    } finally { warming = false; }
  }

  const cache = Object.freeze({
    snapshot, restore, warmup,
    clear() { store = emptyCache(); revision++; },
    stats() { return {entries:store.ordered.size, bytes:store.bytes, resident:store.resident,
      hits, misses, evictions, bypassed, precompiled, lazyCompiles}; },
  });
  cacheConstructors ??= new WeakMap();
  cacheConstructors.set(cache, CachedModule);
  return cache;
}

export function cacheConstructor(cache) {
  const Module = cacheConstructors?.get(cache);
  if (!Module) throw TypeError('Expected a cache from createCodeCache()');
  return Module;
}
