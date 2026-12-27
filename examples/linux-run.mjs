// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
// Run the same static musl program with a different virtual input in each guest.
import {readFile} from 'node:fs/promises';
import {createEngine} from '../lib/index.mjs';

const read = file => readFile(new URL('../zig-out/' + file, import.meta.url));
const engine = await createEngine(await read('unoarm.wasm'));
const filter = await read('linux-filter.elf');
const {exitCode, stdout, stderr} = engine.run(filter, {
  argv: ['filter', '/data/header.txt'],
  files: {'/data/header.txt': 'Item,quantity\n'},
  env: {LABEL: 'Inventory'},
  stdin: 'Pears,4\nApples,2\n',
});
process.stdout.write(stdout);
process.stderr.write(stderr);
process.exitCode = exitCode ?? 124;
