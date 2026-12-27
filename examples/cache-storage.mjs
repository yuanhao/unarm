// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
// Optional browser example. One explicit slot per origin, last writer wins.
// Only the SDK's checked byte snapshot goes into IndexedDB.
function transaction(mode, action) {
  return new Promise((resolve, reject) => {
    const open = indexedDB.open('unoarm-code-v1', 1);
    open.onupgradeneeded = () => open.result.createObjectStore('code');
    open.onerror = () => reject(open.error);
    open.onsuccess = () => {
      const db = open.result;
      try {
        const tx = db.transaction('code', mode);
        const request = action(tx.objectStore('code'));
        tx.oncomplete = () => resolve(request.result);
        tx.onabort = () => reject(tx.error ?? Error('Storage aborted'));
      } catch (error) {
        reject(error);
      } finally {
        db.close(); // queued transactions finish before the connection closes
      }
    };
  });
}

function checkBuild(build) {
  if (typeof build !== 'string' || !build.length || build.length > 128) throw TypeError('Expected a build identifier');
}

export async function saveCode(cache, build) {
  checkBuild(build);
  const bytes = await cache.snapshot();
  await transaction('readwrite', store => store.put({build, bytes}, 'current'));
}

export async function loadCode(cache, build, budget) {
  checkBuild(build);
  const saved = await transaction('readonly', store => store.get('current'));
  if (saved?.build !== build) return false;
  await cache.restore(saved.bytes, budget);
  return true;
}

export async function forgetCode() {
  await transaction('readwrite', store => store.delete('current'));
}
