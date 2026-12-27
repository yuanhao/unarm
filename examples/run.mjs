#!/usr/bin/env node
// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
import { readFile } from 'node:fs/promises';
import { createEngine } from '../lib/index.mjs';

const engine = await createEngine(await readFile(new URL('../zig-out/unoarm.wasm', import.meta.url)));
const argv = process.argv.slice(2);
const program = await readFile(argv[0] ?? new URL('../zig-out/sum.elf', import.meta.url));
const result = engine.run(program, {argv: argv.length ? argv : ['sum']});
process.stdout.write(result.stdout);
process.stderr.write(result.stderr);
console.error(result.instructions + ' instructions, ' + result.syscalls + ' syscalls, ' +
  result.jit.compiled + ' compiled module' + (result.jit.compiled === 1 ? '' : 's'));
if (result.exitCode === null) console.error('Instruction budget exhausted');
process.exitCode = result.exitCode ?? 124;
