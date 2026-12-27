// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
// Bundle the same worker and frontend as the development server. No fetch,
// dynamic imports, remote fonts or service worker when opened via file://.
import {readFileSync, writeFileSync, mkdirSync} from 'node:fs';
import {strict as assert} from 'node:assert';
import {Script} from 'node:vm';
const root = new URL('../', import.meta.url);
const read = path => readFileSync(new URL(path, root));
const source = path => read(path).toString('utf8');
const inline = (code, anchor, replacement) => {
  assert(code.includes(anchor), 'Cannot find ' + anchor);
  return code.replace(anchor, () => replacement);
};
const assets = Object.fromEntries(['unoarm.wasm', 'sum.elf', 'integer.elf', 'predicates.elf',
  'countdown.elf', 'linux-filter.elf'].map(name => [name, read('zig-out/' + name).toString('base64')]));
const workerFiles = ['lib/jit.mjs','lib/code-cache.mjs','lib/index.mjs','lib/debugger.mjs','examples/disasm.mjs','examples/worker.mjs'];
const parts = workerFiles.map(path => source(path).replace(/^import \{.*?\} from '.*?';$/gm, '').replace(/^export /gm, ''));
const worker = parts.join('\n').replace(/const bytes = async name => \{[^]*?\n\};/,
  'const bytes = name => Uint8Array.from(atob((' + JSON.stringify(assets) + ')[name]), c => c.charCodeAt(0));');
assert(!worker.includes('fetch('));
new Script(worker);
const blob = 'URL.createObjectURL(new Blob([' + JSON.stringify(worker) + '], {type:"text/javascript"}))';
const ui = inline(source('examples/ui.mjs'), "new URL('./worker.mjs', import.meta.url), {type: 'module'}", blob);
assert(!/<\/script/i.test(ui));
let html = inline(source('index.html'), 'src="examples/ui.mjs">', '>' + ui);
html = inline(html, '<link rel="stylesheet" href="examples/style.css">', '<style>\n' + source('examples/style.css') + '</style>');
mkdirSync(new URL('dist/', root), {recursive:true});
writeFileSync(new URL('dist/unoarm.html', root), html);
console.log('Open dist/unoarm.html in a browser with WebAssembly memory64 and table64.');
