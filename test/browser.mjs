// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
// Optional developer dependency. Run after building the single-file demo.
import {strict as assert} from 'node:assert';
import {readFileSync} from 'node:fs';
import {chromium} from 'playwright';
import {fileURLToPath} from 'node:url';

const browser = await chromium.launch({channel: process.env.CHROME_CHANNEL || undefined});
try {
  const page = await browser.newPage({acceptDownloads: true});
  const external = [], errors = [];
  page.on('pageerror', err => errors.push(err.message));
  page.on('request', request => {
    if (/^https?:/.test(request.url())) external.push(request.url());
  });
  const ready = async () => {
    await page.waitForSelector('.workbench[aria-busy="false"]');
    assert.equal(await page.isVisible('#error'), false, await page.textContent('#error'));
  };
  const wait = (id, value) => page.waitForFunction(([id, value]) =>
    document.getElementById(id).textContent.includes(value), [id, value]);
  const click = async id => { await page.click(id); await ready(); };
  await page.goto(new URL('../dist/unarm.html', import.meta.url).href);
  assert.equal(await page.title(), 'UnARM · ARM64 execution in the browser');
  assert.equal(await page.isVisible('#inspector'), false);
  assert.equal(await page.textContent('#answer'), '—');
  const compare = async () => {
    await page.click('#compare');
    await page.waitForFunction(() => !document.querySelector('#compare').disabled);
    assert.equal(await page.textContent('#summary'), 'Verified · 3,000,089 instructions per run');
    assert.equal(await page.textContent('#answer'), '500000500000');
    await page.click('#samples summary');
    const samples = await page.locator('#raw div').allTextContents();
    assert.equal(samples.length, 2);
    for (const [i, mode] of ['decoded', 'jit'].entries()) {
      const row = samples[i].split(' · ')[1].split(', ').map(Number).sort((a, b) => a - b);
      assert.equal(row.length, 6);
      assert.ok(row.every(ms => Number.isFinite(ms) && ms >= 0));
      const time = await page.textContent('#' + mode + '-time');
      const median = (row[2] + row[3]) / 2;
      if (time === '<0.01 ms') assert.ok(median <= 0.015);
      else assert.ok(Math.abs(parseFloat(time) - median) < 0.011);
    }
    await page.click('#samples summary');
  };
  await compare();
  await compare();
  for (const width of [320, 390, 768, 1024, 1440]) {
    await page.setViewportSize({width, height:800});
    assert.equal(await page.evaluate(() => document.documentElement.scrollWidth), width);
  }
  console.log('Offline ARM64 comparison passed in Chromium', browser.version());
  await page.click('#notices summary');
  const notices = page.locator('#notices pre');
  const names = ['NOTICE.md', 'LICENSE', 'LICENSE-MIT', 'docs/licenses/musl.txt', 'docs/licenses/zig.txt'];
  assert.equal(await notices.count(), names.length);
  for (const [i, name] of names.entries()) {
    const text = readFileSync(new URL('../' + name, import.meta.url), 'utf8').replaceAll('\r\n', '\n');
    assert.equal(await notices.nth(i).textContent(), text);
  }
  if (process.env.UNARM_SOURCE_COMMIT) {
    const commit = process.env.UNARM_SOURCE_COMMIT;
    assert.equal(await page.getAttribute('#notices a', 'href'), 'https://github.com/yuanhao/unarm/tree/' + commit);
    assert.equal(await page.getAttribute('#guide', 'href'), 'https://github.com/yuanhao/unarm/blob/' + commit + '/README.md');
  }
  await page.click('#notices summary');
  await page.click('#switch');
  await ready();
  assert.equal(await page.title(), 'UnARM · ARM64 debugger');
  assert.equal(await page.isVisible('#engine'), false);
  if (process.env.UNARM_SOURCE_COMMIT)
    assert.equal(await page.getAttribute('#guide', 'href'),
      'https://github.com/yuanhao/unarm/blob/' + process.env.UNARM_SOURCE_COMMIT + '/docs/debugger.md');
  assert.equal(await page.locator('#code button').count(), 17);
  await click('#code button:nth-child(5)');
  await click('#run');
  await wait('status', 'Breakpoint');
  // Follow the README at the byte level. The address and ASCII preview
  // are separate elements in each memory row.
  const checkStore = async (index, byte) => {
    assert.equal(await page.textContent('#index'), index);
    assert.equal(await page.inputValue('#address'), 'sp');
    const bytes = await page.locator('#memory > div').first().evaluate(
      row => row.querySelector('span').nextSibling.textContent.split(' '));
    assert.equal(bytes[0], byte);
    assert.equal(await page.textContent('#console'), '');
  };
  await checkStore('4', '00');
  await click('#step');
  await checkStore('5', '35');
  await click('#back');
  await checkStore('4', '00');
  await click('#clear');
  const [file] = await Promise.all([page.waitForEvent('download'), click('#save')]);
  assert.equal(file.suggestedFilename(), 'unarm-4.json');
  await click('#run');
  await wait('status', 'Exit 0');
  assert.equal(await page.textContent('#index'), '33');
  assert.equal(await page.textContent('#console'), '54321\n');
  await page.setInputFiles('#record', await file.path());
  await wait('status', 'Replay verified');
  await checkStore('4', '00');
  await page.locator('#track').evaluate(t => {
    t.value = '1';
    t.dispatchEvent(new Event('change'));
  });
  await ready();
  await wait('index', '1');
  for (const [demo, mode, result] of [
    ['sum', 'jit', /500000500000/], ['integer', 'decoded', /status 0/],
    ['predicates', 'reference', /status 0/], ['linux-filter', 'decoded', /Inventory/],
  ]) {
    await page.selectOption('#demo', demo);
    await ready();
    await page.selectOption('#mode', mode);
    await ready();
    await click('#run');
    await wait('status', 'Exit 0');
    assert.match(await page.textContent('#console'), result);
  }
  await page.setInputFiles('#binary', fileURLToPath(new URL('../zig-out/countdown.elf', import.meta.url)));
  await wait('file', 'countdown.elf');
  await ready();
  await click('#run');
  await wait('status', 'Exit 0');
  await page.setInputFiles('#binary', {name:'invalid.elf', mimeType:'application/octet-stream', buffer:Buffer.of(1)});
  await wait('error', 'AArch64');
  await click('#reset');
  for (const width of [320, 390, 768, 1024, 1440]) {
    await page.setViewportSize({width, height:800});
    assert.equal(await page.evaluate(() => document.documentElement.scrollWidth), width);
  }
  await page.click('#switch');
  await page.waitForSelector('#compare');
  assert.equal(await page.textContent('#answer'), '—');
  assert.deepEqual(errors, []);
  assert.deepEqual(external, []);
  console.log('Offline debugger passed in Chromium', browser.version());
} finally {
  await browser.close();
}
