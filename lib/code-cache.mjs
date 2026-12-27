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
  return {ordered:new Set(), lengths:new Map(), bytes:0};
}

function findCode(store, bytes) {
  const bucket = store.lengths.get(bytes.length);
  if (bucket) for (const entry of bucket) if (equalCode(entry.bytes, bytes)) return entry;
}

function addCode(store, bytes, module) {
  const entry = {bytes, module};
  store.ordered.add(entry);
  if (!store.lengths.has(bytes.length)) store.lengths.set(bytes.length, new Set());
  store.lengths.get(bytes.length).add(entry);
  store.bytes += bytes.length;
}

async function codeDigest(bytes) {
  if (!globalThis.crypto?.subtle) throw Error('Code snapshots require Web Crypto');
  return new Uint8Array(await globalThis.crypto.subtle.digest('SHA-256', bytes));
}

export function newCodeCache({maxEntries = 512, maxBytes = 4 * 1024 * 1024} = {}) {
  if (!Number.isSafeInteger(maxEntries) || maxEntries < 1 || maxEntries > 8192) throw RangeError('maxEntries');
  if (!Number.isSafeInteger(maxBytes) || maxBytes < 1 || maxBytes > 64 * 1024 * 1024) throw RangeError('maxBytes');
  let store = emptyCache(), revision = 0;
  let hits = 0, misses = 0, evictions = 0, bypassed = 0, precompiled = 0;

  // This constructor replaces WebAssembly.Module only in opted-in engines.
  // Source views point into the guest's reusable emitter scratch buffer.
  function CachedModule(source) {
    revision++;
    const entry = findCode(store, source);
    if (entry) {
      hits++;
      store.ordered.delete(entry);
      store.ordered.add(entry);
      return entry.module;
    }
    misses++;
    if (source.length > maxBytes) {
      bypassed++;
      return new WebAssembly.Module(source);
    }
    const bytes = new Uint8Array(source);
    const module = new WebAssembly.Module(bytes);
    while (store.ordered.size >= maxEntries || store.bytes + bytes.length > maxBytes) {
      const oldest = store.ordered.values().next().value;
      store.ordered.delete(oldest);
      const size = oldest.bytes.length;
      const bucket = store.lengths.get(size);
      bucket.delete(oldest);
      if (!bucket.size) store.lengths.delete(size);
      store.bytes -= size;
      evictions++;
    }
    addCode(store, bytes, module);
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

  async function restore(input) {
    const start = revision;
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
    const next = emptyCache();
    let offset = headerSize;
    for (let i = 0; i < count; i++) {
      if (offset + 4 > end) throw Error('Truncated code cache');
      const size = view.getUint32(offset, true);
      offset += 4;
      if (!size || offset + size > end) throw Error('Invalid code length');
      const code = bytes.slice(offset, offset + size);
      offset += size;
      if (findCode(next, code)) throw Error('Duplicate code');
      const module = await WebAssembly.compile(code);
      if (!WebAssembly.Module.exports(module).some(e => e.name === 'f' && e.kind === 'function'))
        throw Error('Missing JIT entry');
      addCode(next, code, module);
    }
    if (offset !== end) throw Error('Trailing code cache bytes');
    // Never overwrite activity from a concurrent guest, clear or restore.
    if (start !== revision) throw Error('Cache changed during restore');
    store = next;
    precompiled += count;
    revision++;
  }

  const cache = Object.freeze({
    snapshot, restore,
    clear() { store = emptyCache(); revision++; },
    stats() { return {entries:store.ordered.size, bytes:store.bytes, hits, misses, evictions, bypassed, precompiled}; },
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
