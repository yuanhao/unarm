// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
// Build from a commit, never from untracked or previously generated files.
import assert from 'node:assert/strict';
import {execFileSync, spawnSync} from 'node:child_process';
import {createHash} from 'node:crypto';
import {copyFileSync, existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync,
  rmSync, symlinkSync, writeFileSync} from 'node:fs';
import {tmpdir} from 'node:os';
import {join, resolve} from 'node:path';
import {gzipSync} from 'node:zlib';
import {isReleaseVersion} from './release-version.mjs';

const [mode, path, ...extra] = process.argv.slice(2);
if (extra.length || !(mode === 'check' ? !path : ['local','verify'].includes(mode) && path))
  throw Error('Usage: node scripts/release.mjs check | local NEW_DIRECTORY | verify EXISTING_DIRECTORY');
const output = path && resolve(path);
if (mode === 'local' && existsSync(output)) throw Error('Choose a new output directory');
const text = (cmd, ...args) => execFileSync(cmd, args, {encoding:'utf8'}).trim();
assert.equal(text('git','status','--porcelain'), '', 'Commit changes before preparing a release build');
const commit = text('git','rev-parse','--verify','HEAD^{commit}');
const {version, private: isPrivate} = JSON.parse(text('git','show',commit + ':package.json'));
assert.equal(isPrivate, true, 'Keep registry publishing disabled');
assert.ok(isReleaseVersion(version), 'Expected X.Y.Z or X.Y.Z-rc.N');
assert.equal(process.versions.node.split('.')[0], '24', 'Use Node 24 for release checks');
assert.equal(text('zig','version'), '0.16.0');
const base = 'unarm-' + version;
const source = base + '-source.tar.gz', sdk = base + '.tgz';
const ts = resolve(process.env.UNARM_TS_MODULES || 'node_modules');
const playwright = resolve(process.env.UNARM_PLAYWRIGHT || 'node_modules/playwright');
const env = {...process.env, npm_config_offline:'true', PROGRAMS:'8000', SEED:'70091',
  UNARM_TEST_IR:'0', UNARM_SOURCE_COMMIT:commit};
if (mode !== 'verify') {
  for (const file of [join(ts,'typescript/bin/tsc'), join(ts,'@types/node/package.json'),
    join(playwright,'package.json'), env.WASM_OPT])
    assert.ok(file && existsSync(file), 'Missing release test tools. See docs/release.md');
  env.WASM_OPT = resolve(env.WASM_OPT);
  text(env.QEMU_AARCH64 || 'qemu-aarch64','--version');
}
const work = mkdtempSync(join(tmpdir(), 'unarm-release-'));
env.npm_config_cache = join(work,'npm-cache');
const tree = join(work, base);
const run = (cwd, cmd, ...args) => execFileSync(cmd, args, {cwd, env, stdio:'inherit'});
const npm = (...args) => run(tree, 'npm', ...args);

async function regressions() {
  npm('run','test:default');
  npm('run','test:compiler','--','-Dkwemu-atomics=true');
  npm('run','test:selective');
  npm('run','test:tiers');
  npm('run','test:compiler','--','-Dunarm-region-reuse=false','-Dunarm-full-pairs=true');
  npm('run','test:compiler','--','-Dunarm-compact=true');
  // Exercise the same collision with sharing off and with both policies.
  // These optional engines stay out of the shipped package.
  run(tree,process.execPath,'test/multicore.mjs','--control','zig-out/unarm.wasm');
  npm('run','test:multicore');
  npm('run','test:compiler','--','-Dunarm-multicore=true','-Dkwemu-learn-exit=true');
  run(tree,'sh','scripts/engine.sh','sdk','-Dunarm-multicore=true','--prefix','zig-out/multicore-default');
  run(tree,process.execPath,'test/multicore.mjs','zig-out/multicore-default/unarm.wasm');
  const prefix = env.UNARM_CPU_PREFIX ? ['--prefix', resolve(env.UNARM_CPU_PREFIX)] : [];
  const cpu = spawnSync('sh', ['scripts/engine.sh','test','-j2','--summary','all', ...prefix],
    {cwd:tree, env, encoding:'utf8', maxBuffer:16*1024*1024});
  const log = cpu.stdout + cpu.stderr;
  // An uncaught assertion can end Node before a piped stdout has drained.
  // Wait for the complete CPU diagnostics, including the final Zig summary.
  await new Promise((done, fail) => process.stdout.write(log, error => error ? fail(error) : done()));
  if (cpu.error) throw cpu.error;
  assert.equal(cpu.status, 0, 'CPU tests failed');
  assert.doesNotMatch(log, /skipped a64 (qemu|wasm32)/);
  for (const target of ['native','wasm32+jit','wasm64+jit','lockstep'])
    assert.ok(log.split('\n').some(line => line.split(/\s+/)[2] === target && line.includes('= qemu')),
      'Missing QEMU comparison for ' + target);
  npm('run','offline');
}

function consumers() {
  const project = join(work,'consumer');
  mkdirSync(project);
  writeFileSync(join(project,'package.json'), '{"type":"module","private":true}');
  copyFileSync(join(tree,'test/release-consumer.mts'), join(project,'check.mts'));
  run(project,'npm','install','--offline','--ignore-scripts','--no-package-lock','--no-audit','--no-fund',join(work,sdk));
  run(project,process.execPath,join(ts,'typescript/bin/tsc'),'--noEmit','--strict','--module','nodenext',
    '--target','es2023','--types','node','--typeRoots',join(ts,'@types'),'check.mts');
  run(project,process.execPath,'check.mts');
  mkdirSync(join(tree,'node_modules'), {recursive:true});
  symlinkSync(playwright, join(tree,'node_modules/playwright'), 'dir');
  npm('run','test:browser');
}

try {
  const tar = execFileSync('git',['-c','tar.umask=0022','archive','--format=tar','--prefix='+base+'/',commit],
    {maxBuffer:64*1024*1024});
  // RFC 1952 byte 9 records the host OS. Match npm's portable gzip output
  // so identical source trees can also be compared across build hosts.
  const archive = gzipSync(tar,{level:9});
  archive[9] = 255;
  writeFileSync(join(work,source), archive);
  run(work,'tar','-xzf',source);
  if (mode === 'verify') npm('run','build:release');
  else await regressions();
  npm('pack','--loglevel','error','--pack-destination',work);
  const files = text('tar','-tzf',join(work,sdk)).split('\n');
  for (const name of ['LICENSE','LICENSE-MIT','NOTICE.md','SECURITY.md','CHANGELOG.md',
    'docs/licenses/zig.txt','docs/licenses/musl.txt',
    'src/a64/compiler/proven.zig','src/a64/compiler/region_inputs.zig',
    'src/a64/compiler/baseline.zig','src/a64/compiler/adaptive.zig','examples/cache-storage.mjs','lib/code-cache.mjs','build.zig','examples/run.mjs','lib/index.d.mts','lib/debugger.d.mts'])
    assert.ok(files.includes('package/' + name), 'Missing package entry ' + name);
  const binaries = ['unarm.wasm','selective/unarm.wasm','countdown.elf','integer.elf',
    'predicates.elf','sum.elf','linux-filter.elf','linux-probe.elf'];
  assert.deepEqual(files.filter(f => f.startsWith('package/zig-out/')).sort(),
    binaries.map(f => 'package/zig-out/' + f).sort());
  if (mode !== 'verify') consumers();
  copyFileSync(join(tree,'dist/unarm.html'), join(work,'unarm.html'));
  writeFileSync(join(work,'BUILD.json'), JSON.stringify({version, commit, node:process.version,
    npm:text('npm','--version'), zig:text('zig','version')}, null, 2) + '\n');
  const assets = [source, sdk, 'unarm.html', 'BUILD.json'];
  const hash = file => createHash('sha256').update(readFileSync(file)).digest('hex');
  const sums = assets.map(name => hash(join(work,name)) + '  ' + name + '\n').join('');
  writeFileSync(join(work,'SHA256SUMS'), sums);
  assets.push('SHA256SUMS');
  if (mode === 'local') {
    mkdirSync(output);
    for (const name of assets) copyFileSync(join(work,name),join(output,name));
  } else if (mode === 'verify') {
    assert.deepEqual(readdirSync(output).sort(), assets.slice().sort(), 'Unexpected release contents');
    for (const name of assets) assert.equal(hash(join(output,name)), hash(join(work,name)), name + ' differs');
  }
  console.log(mode + ' passed for ' + commit + '\n' + sums);
} finally {
  rmSync(work, {recursive:true, force:true});
}
