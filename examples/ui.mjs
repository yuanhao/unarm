// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
const $ = id => document.getElementById(id);
const buttons = ['run', 'step', 'jump'];
const busy = locked => { for (const id of buttons) $(id).disabled = locked; };
const source = await (await fetch('examples/sum.S')).text();
const instructions = source.split('\n').map(line => line.replace(/^\d+:|\/\/.*/g, '').trim())
  .filter(line => line && !line.startsWith('.') && !line.endsWith(':'));
const lines = instructions.map(() => $('trace').appendChild(document.createElement('span')));
let worker;
function restart() {
  worker?.terminate();
  busy(true);
  $('status').textContent = 'Loading';
  worker = new Worker(new URL('./worker.mjs', import.meta.url), {type: 'module'});
  worker.onerror = event => { $('status').textContent = event.message; };
  worker.onmessage = ({data: {state: s, start, elapsed, result, error}}) => {
    if (error) { $('status').textContent = error; return; }
    const done = s.exitCode !== null;
    busy(done);
    $('status').textContent = done ? 'Exited ' + s.exitCode : s.instructions ? 'Paused' : 'Ready';
    $('pc').textContent = 'PC 0x' + s.pc.toString(16);
    $('total').textContent = s.x[19].toLocaleString('en-US');
    $('left').textContent = s.x[20].toLocaleString('en-US');
    $('count').textContent = s.instructions.toLocaleString('en-US');
    $('time').textContent = elapsed.toFixed(2) + ' ms';
    $('calls').textContent = s.syscalls;
    $('compiled').textContent = s.jit.compiled;
    $('result').textContent = result || '—';
    lines.forEach((line, i) => {
      const addr = start + BigInt(4 * i);
      line.textContent = addr.toString(16) + '   ' + instructions[i];
      line.classList.toggle('active', !done && addr === s.pc);
    });
    const target = done ? lines.at(-1) : $('trace').querySelector('.active');
    if (target) $('trace').scrollTop = Math.max(0, target.offsetTop - lines[0].offsetTop - 4 * lines[0].getBoundingClientRect().height);
  };
  worker.postMessage({mode: $('mode').value});
}
$('mode').onchange = $('reset').onclick = restart;
for (const [i, id] of buttons.entries()) $(id).onclick = () => {
  busy(true);
  $('status').textContent = 'Running';
  worker.postMessage({steps: [4_000_000, 1, 100_000][i]});
};
restart();
