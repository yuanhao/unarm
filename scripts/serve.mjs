// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
import {createServer} from 'node:http';
import {readFile} from 'node:fs/promises';
const assets = new Set(['index.html', 'examples/sum.S', 'examples/worker.mjs', 'examples/ui.mjs',
  'examples/style.css', 'examples/disasm.mjs', 'lib/debugger.mjs', 'lib/index.mjs', 'lib/jit.mjs', 'lib/code-cache.mjs', 'zig-out/unarm.wasm', 'zig-out/sum.elf', 'zig-out/predicates.elf', 'zig-out/integer.elf',
  'zig-out/countdown.elf', 'zig-out/linux-filter.elf', 'LICENSE']);
const port = Number(process.env.PORT ?? 8024);
const server = createServer(async (req, res) => {
  const path = req.url.split('?', 1)[0];
  const file = path === '/' ? 'index.html' : path.slice(1);
  if (!assets.has(file)) return res.writeHead(404).end();
  const type = file.endsWith('.css') ? 'text/css' : file.endsWith('html') ? 'text/html' : file.endsWith('mjs') ? 'text/javascript' :
    file.endsWith('wasm') ? 'application/wasm' : file.endsWith('elf') ? 'application/octet-stream' : 'text/plain';
  try {
    const bytes = await readFile(new URL('../' + file, import.meta.url));
    res.writeHead(200, {'Content-Type': type, 'Cache-Control': 'no-store'}).end(bytes);
  } catch { res.writeHead(404).end('Build the SDK first'); }
});
server.listen(port, '127.0.0.1', () => console.log('UnARM at http://127.0.0.1:' + server.address().port));
