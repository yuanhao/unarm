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
const assets = Object.fromEntries(['unarm.wasm', 'sum.elf', 'integer.elf', 'predicates.elf',
  'countdown.elf', 'linux-filter.elf'].map(name => [name, read('zig-out/' + name).toString('base64')]));
const workerFiles = ['lib/jit.mjs','lib/code-cache.mjs','lib/index.mjs','lib/debugger.mjs','examples/disasm.mjs','examples/worker.mjs'];
const parts = workerFiles.map(path => source(path).replace(/^import \{.*?\} from '.*?';$/gm, '').replace(/^export /gm, ''));
const worker = parts.join('\n').replace(/const bytes = async name => \{[^]*?\n\};/,
  'const bytes = name => Uint8Array.from(atob((' + JSON.stringify(assets) + ')[name]), c => c.charCodeAt(0));');
assert(!worker.includes('fetch('));
new Script(worker);
const blob = 'URL.createObjectURL(new Blob([' + JSON.stringify(worker) + '], {type:"text/javascript"}))';
// Reuse a single page-scoped URL when the visitor starts another fresh worker.
const ui = 'const bundledWorker = ' + blob + ';\n' +
  inline(source('examples/ui.mjs'), "new URL('./worker.mjs', import.meta.url), {type: 'module'}", 'bundledWorker');
assert(!/<\/script/i.test(ui));
let html = inline(source('index.html'), 'src="examples/ui.mjs">', '>' + ui);
html = inline(html, '<link rel="stylesheet" href="examples/style.css">', '<style>\n' + source('examples/style.css') + '</style>');
// Keep the notices readable from file://, even without the source archive.
const revision = process.env.UNARM_SOURCE_COMMIT;
if (revision !== undefined) assert.match(revision, /^[a-f0-9]{40}$/);
const {version} = JSON.parse(source('package.json'));
const escapeText = text => text.replaceAll('&', '&amp;').replaceAll('<', '&lt;').replaceAll('>', '&gt;');
const files = ['NOTICE.md', 'LICENSE', 'LICENSE-MIT', 'docs/licenses/musl.txt', 'docs/licenses/zig.txt'];
const notes = files.map(name => '<h2>' + name + '</h2><pre>' + escapeText(source(name)) + '</pre>').join('\n');
const origin = 'https://github.com/yuanhao/unarm';
const build = revision
  ? 'Source for this build · <a href="' + origin + '/tree/' + revision + '">' + revision +
    '</a> · unarm-' + escapeText(version) + '-source.tar.gz'
  : 'Local build · Keep this file with the source tree used to build it.';
if (revision) html = html.replaceAll(origin + '/blob/main/', origin + '/blob/' + revision + '/');
html = inline(html, '<!-- offline-notices -->',
  '<details id="notices"><summary>Source and license notices</summary><p>' + build + '</p>' + notes + '</details>');
mkdirSync(new URL('dist/', root), {recursive:true});
writeFileSync(new URL('dist/unarm.html', root), html);
console.log('Open dist/unarm.html in a browser with WebAssembly memory64 and table64.');
