// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
// One fresh, disposable guest per invocation. Use the same host and image
// for both kernels. All checksums are from the fixed inputs below.
import {readFile} from 'node:fs/promises';
import {resolve} from 'node:path';
import {pathToFileURL} from 'node:url';
import assert from 'node:assert/strict';

const [host, image, pack, ...options] = process.argv.slice(2);
if (!pack || new Set(options).size !== options.length ||
    options.some(flag => !['--reverse', '--focus', '--git-python'].includes(flag)) ||
    (options.includes('--focus') && options.includes('--git-python')))
  throw Error('Usage: node --experimental-wasm-jspi scripts/linux-regression.mjs host/js/node.ts image.erofs kernel.pack [--reverse] [--focus | --git-python]');
const reverse = options.includes('--reverse');
const focus = options.includes('--focus') ? ['shell-sort', 'vim-edit']
  : options.includes('--git-python') ? ['git-batch', 'python-batch'] : null;
const {createKernel} = await import(pathToFileURL(resolve(host)));
const kernel = new Uint8Array(await readFile(pack));
const vm = await createKernel({
  kernel, distro:resolve(image), worker:true, shm:true, cpus:4, memoryMiB:2048
});

async function sh(command) {
  const script = 'set -o pipefail; export XDG_RUNTIME_DIR=/tmp/xdg LC_ALL=C; cd /tmp; ' + command;
  const r = await vm.exec('bash', ['-ec', script], {signal:AbortSignal.timeout(120000)});
  if (r.exitCode) throw Error(String(r.stderr).slice(-600) + ' ' + command.slice(0, 100));
  return String(r.stdout).trim();
}

function repeat(name, count, command, answer) {
  return [name, 'for i in {1..'+count+'}; do ( '+command+' ) || exit 1; done',
    Array(count).fill(String(answer)).join('\n')];
}

const jobs = [
  repeat('shell-sort', 4, "awk '{print $4}' rows | sort | uniq -c | awk '$1==2048 {n++} END{print n}'", 32),
  repeat('vim-edit', 4, "vim -Nu NONE -i NONE -n -es rows -c '%s/value17$/edited/g' -c 'w! edited' -c 'qa!' && grep -c 'edited$' edited", 2048),
  repeat('sqlite', 4, "sqlite3 :memory: 'CREATE TABLE t AS WITH RECURSIVE n(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM n WHERE i<50000) SELECT i,i%100 AS k FROM n; CREATE INDEX idx ON t(k); SELECT sum(i) FROM t WHERE k=0;'", 12525000),
  repeat('gzip', 6, 'gzip -c rows | gzip -dc | cmp - rows && echo ok', 'ok'),
  ['git-batch', "for i in {1..12}; do git -C corpus grep -h -F 'value17' -- '*.txt' || exit 1; done | wc -l", '24576'],
  ['python-batch', "for i in {1..4}; do python3 -c 'print(sum((i*37)^i for i in range(200000)))' || exit 1; done",
    Array(4).fill('739441442944').join('\n')],
  ['image-batch', 'for i in {1..3}; do convert -size 1024x768 gradient: -blur 0x2 -resize 512x384 -depth 8 gray:- || exit 1; done | cksum',
    '2395035422 589824']
];

const results = [];
try {
  await sh(`mkdir -m700 xdg corpus
git init -q corpus
python3 - <<'PY'
from pathlib import Path
for i in range(64):
    Path(f"corpus/{i:02}.txt").write_text("".join(f"row {j} key{i} value{j%32}\\n" for j in range(1024)))
PY
git -C corpus add .
cat corpus/*.txt >rows`);
  const selected = focus ? jobs.filter(([name]) => focus.includes(name)) : jobs;
  if (reverse) selected.reverse();
  for (let round = 1; round <= (focus ? 3 : 1); round++) {
    for (const [name, command, expected] of selected) {
      const before = vm.stats().jit;
      const cpu = process.cpuUsage();
      const start = performance.now();
      const actual = await sh(command);
      const ms = performance.now() - start;
      const usage = process.cpuUsage(cpu);
      assert.equal(actual, expected, name);
      const after = vm.stats().jit;
      results.push({name, round, ms, cpuMs:(usage.user + usage.system) / 1000,
        compiled:after.compiled - before.compiled, compileMs:after.compileMs - before.compileMs});
    }
  }
} finally {
  await vm.stop();
}
const {cpus, jit, jitCpus} = vm.stats();
assert.equal(cpus, 4, "Expected four active guest CPUs");
const {compiled, failed, refused} = jit;
if (jitCpus) {
  assert.equal(jitCpus.length, 4);
  assert.equal(jitCpus.reduce((n, cpu) => n + cpu.compiled, 0), compiled);
  for (const cpu of jitCpus) assert.ok(cpu.failed === 0 && cpu.refused === 0);
}
assert.ok(compiled > 0 && failed === 0 && refused === 0, 'Expected successful JIT compilations and zero failed/refused translations');
console.log(JSON.stringify({reverse, compiled, failed, refused, jobs:results}));
