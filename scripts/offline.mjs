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
const assets = {'unoarm.wasm':data('zig-out/unoarm.wasm','application/wasm'),
  'sum.elf':data('zig-out/sum.elf','application/octet-stream')};
worker = inline(worker, "new URL('../zig-out/' + name, import.meta.url)", '(' + JSON.stringify(assets) + ')[name]');
let ui = inline(source('examples/ui.mjs'), "await (await fetch('examples/sum.S')).text()", JSON.stringify(source('examples/sum.S')));
ui = 'const workerURL = URL.createObjectURL(new Blob([' + JSON.stringify(worker) + '], {type:"text/javascript"}));\n' +
  inline(ui, "new URL('./worker.mjs', import.meta.url)", 'workerURL');
assert(!/<\/script/i.test(ui));
let html = inline(source('index.html'), 'src="examples/ui.mjs">', '>' + ui);
for (const path of ['examples/sum.S','lib/index.mjs','LICENSE']) {
  html = inline(html, 'href="' + path + '"', 'download="' + path.split('/').pop() + '" href="' + data(path) + '"');
}
mkdirSync(new URL('dist/', root), {recursive:true});
writeFileSync(new URL('dist/unoarm.html', root), html);
console.log('Open dist/unoarm.html in a browser with WebAssembly memory64 and table64.');
