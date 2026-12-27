// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
import test from 'node:test';
import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import {isReleaseVersion} from '../scripts/release-version.mjs';

const text = path => readFileSync(new URL('../' + path, import.meta.url), 'utf8');
const pkg = JSON.parse(text('package.json'));

test('release filenames accept final and RC versions only', () => {
  for (const version of ['0.2.0', '0.2.0-rc.4', '10.20.30', '10.20.30-rc.12'])
    assert.equal(isReleaseVersion(version), true, version);
  for (const version of [undefined, null, ['0.2.0'], '', 'v0.2.0', '0.2', '00.2.0', '0.02.0',
    '0.2.00', '0.2.0-rc', '0.2.0-rc.01', '0.2.0-beta.1', '0.2.0+build', '0.2.0/extra'])
    assert.equal(isReleaseVersion(version), false, String(version));
});

test('release identity agrees across SDK, debugger, source and install guide', () => {
  assert.equal(pkg.private, true);
  assert.equal(pkg.name, 'unarm');
  assert.equal(pkg.repository.url, 'git+https://github.com/yuanhao/unarm.git');
  assert.equal(pkg.exports['./engine.wasm'], './zig-out/unarm.wasm');
  assert.ok(text('build.zig.zon').includes('.name = .unarm,'));
  assert.ok(isReleaseVersion(pkg.version));
  assert.ok(text('build.zig.zon').includes('.version = "' + pkg.version + '"'));
  assert.ok(text('index.html').includes('UnARM ' + pkg.version + ' ·'));
  assert.ok(text('README.md').includes('**' + pkg.version + '**'));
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
