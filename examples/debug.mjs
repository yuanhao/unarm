// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
import {readFile} from 'node:fs/promises';
import {createEngine} from '../lib/index.mjs';
import {createDebugger} from '../lib/debugger.mjs';

const read = name => readFile(new URL('../zig-out/' + name, import.meta.url));
const engine = await createEngine(await read('unoarm.wasm'));
const d = createDebugger(engine, await read('countdown.elf'));
const store = d.state().pc + 16n;
d.setBreakpoint(store);
d.resume();
console.log('Before the store', d.state().x[3]);
d.step();
const saved = await d.save();
console.log('Stored byte', d.readMemory(d.state().sp, 1)[0]);
d.back();
console.log('Rewound byte', d.readMemory(d.state().sp, 1)[0]);
await d.restore(saved);
d.setBreakpoint(store, false);
d.resume();
process.stdout.write(d.output().stdout);
