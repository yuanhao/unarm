// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
// Inline the same frontend, SDK, guest, and Wasm used by the local web server.
import {readFileSync, writeFileSync, mkdirSync} from 'node:fs';
import {strict as assert} from 'node:assert';
const root = new URL('../', import.meta.url);
const read = path => readFileSync(new URL(path, root));
const source = path => read(path).toString('utf8');
const data = (file, type = 'text/plain') => 'data:' + type + ';base64,' + read(file).toString('base64');
const inline = (code, anchor, replacement) => {
  assert(code.includes(anchor), 'Cannot find ' + anchor);
  return code.replace(anchor, () => replacement);
};
const sdk = inline(source('lib/index.mjs'), "import {makeJit} from './jit.mjs';", source('lib/jit.mjs'));
let worker = inline(source('examples/worker.mjs'), "import {createEngine} from '../lib/index.mjs';", sdk);
// A classic blob worker works even on file: URLs, where a module worker
// can fail its origin check. Decode both assets without any fetch.
const assets = Object.fromEntries(['unoarm.wasm','sum.elf'].map(name =>
  [name, read('zig-out/' + name).toString('base64')]));
const loader = worker.slice(worker.indexOf('const bytes = async name'), worker.indexOf('let guest, start'));
assert(loader.startsWith('const bytes') && loader.endsWith('};\n'));
worker = inline(worker, loader,
  'const bytes = name => Uint8Array.from(atob((' + JSON.stringify(assets) + ')[name]), c => c.charCodeAt(0));\n')
  .replace(/^export /gm, '');
assert(!/^import /m.test(worker));
let ui = inline(source('examples/ui.mjs'), "await (await fetch('examples/sum.S')).text()", JSON.stringify(source('examples/sum.S')));
ui = 'const workerURL = URL.createObjectURL(new Blob([' + JSON.stringify(worker) + '], {type:"text/javascript"}));\n' +
  inline(ui, "new URL('./worker.mjs', import.meta.url), {type: 'module'}", 'workerURL');
assert(!/<\/script/i.test(ui));
let html = inline(source('index.html'), 'src="examples/ui.mjs">', '>' + ui);
for (const path of ['examples/sum.S','lib/index.mjs','LICENSE']) {
  html = inline(html, 'href="' + path + '"', 'download="' + path.split('/').pop() + '" href="' + data(path) + '"');
}
mkdirSync(new URL('dist/', root), {recursive:true});
writeFileSync(new URL('dist/unoarm.html', root), html);
console.log('Open dist/unoarm.html in a browser with WebAssembly memory64 and table64.');
