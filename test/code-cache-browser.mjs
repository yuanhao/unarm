// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
// Optional Playwright smoke check. No real network or persistent profile.
import assert from 'node:assert/strict';
import {readFile} from 'node:fs/promises';
import {chromium} from 'playwright';

const origin = 'https://unoarm.test';
const assets = new Set(['lib/index.mjs','lib/jit.mjs','lib/code-cache.mjs',
  'examples/cache-storage.mjs','zig-out/unoarm.wasm','zig-out/sum.elf']);
const browser = await chromium.launch({channel:process.env.CHROME_CHANNEL || undefined});
try {
  const context = await browser.newContext({serviceWorkers:'block'});
  const unexpected = [];
  await context.route('**/*', async route => {
    const url = new URL(route.request().url());
    const path = url.pathname.slice(1);
    if (url.origin !== origin || (path && !assets.has(path))) {
      unexpected.push(url.href);
      return route.abort();
    }
    if (!path) return route.fulfill({contentType:'text/html', body:'<!doctype html><link rel="icon" href="data:,"><title>Cache test</title>'});
    const contentType = path.endsWith('.mjs') ? 'text/javascript' : 'application/octet-stream';
    await route.fulfill({contentType, body:await readFile(new URL('../' + path, import.meta.url))});
  });
  for (const phase of ['save','load','absent']) {
    const page = await context.newPage();
    await page.goto(origin);
    const result = await page.evaluate(async phase => {
      const {createCodeCache, createEngine} = await import('/lib/index.mjs');
      const {saveCode, loadCode, forgetCode} = await import('/examples/cache-storage.mjs');
      const bytes = async path => new Uint8Array(await (await fetch('/zig-out/' + path)).arrayBuffer());
      const cache = createCodeCache();
      const stale = await loadCode(cache, 'different-build');
      const loaded = await loadCode(cache, 'test-build', {maxModules:0});
      const before = cache.stats();
      const batch = await cache.warmup({maxModules:1});
      const engine = await createEngine(await bytes('unoarm.wasm'), {cache});
      const guest = engine.run(await bytes('sum.elf'));
      if (phase === 'save') await saveCode(cache, 'test-build');
      if (phase === 'load') await forgetCode();
      return {stale, loaded, before, batch, after:cache.stats(), output:String(guest.x[19]),
        status:guest.exitCode, failures:guest.jit.failures};
    }, phase);
    assert.equal(result.stale, false);
    assert.equal(result.loaded, phase === 'load');
    assert.equal(result.before.resident, 0);
    assert.equal(result.batch.modules, Number(result.loaded));
    assert.equal(result.after.hits, Number(result.loaded));
    assert.equal(result.status, 0);
    assert.equal(result.failures, 0);
    assert.equal(result.output, '500000500000');
    await page.close();
  }
  assert.deepEqual(unexpected, []);
  console.log('IndexedDB save, lazy restore, warmup and removal passed in Chromium', browser.version());
} finally {
  await browser.close();
}
