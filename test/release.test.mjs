// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
import test from 'node:test';
import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';

const text = path => readFileSync(new URL('../' + path, import.meta.url), 'utf8');
const pkg = JSON.parse(text('package.json'));

test('candidate identity agrees across SDK, debugger, source and install guide', () => {
  assert.equal(pkg.private, true);
  assert.equal(pkg.name, 'unarm');
  assert.equal(pkg.repository.url, 'git+https://github.com/yuanhao/unarm.git');
  assert.equal(pkg.exports['./engine.wasm'], './zig-out/unarm.wasm');
  assert.ok(text('build.zig.zon').includes('.name = .unarm,'));
  assert.match(pkg.version, /^\d+\.\d+\.\d+-rc\.\d+$/);
  assert.ok(text('build.zig.zon').includes('.version = "' + pkg.version + '"'));
  assert.ok(text('index.html').includes('UnARM ' + pkg.version + ' ·'));
  assert.ok(text('README.md').includes('unarm-' + pkg.version + '.tgz'));
  assert.ok(text('CHANGELOG.md').includes('## ' + pkg.version + ' '));
  for (const file of ['SECURITY.md','CHANGELOG.md','LICENSE','LICENSE-MIT','NOTICE.md']) {
    assert.ok(pkg.files.includes(file));
    assert.ok(text(file).length > 0);
  }
});

test('production SDK has no dependencies or install hooks', () => {
  for (const key of ['dependencies', 'optionalDependencies', 'peerDependencies'])
    assert.deepEqual(Object.keys(pkg[key] ?? {}), []);
  for (const key of ['preinstall', 'install', 'postinstall']) assert.equal(pkg.scripts[key], undefined);
  assert.equal(pkg.bin.unarm, './examples/run.mjs');
});
