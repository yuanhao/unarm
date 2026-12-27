// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
const $ = id => document.getElementById(id);
const worker = new URLSearchParams(location.search).get('view') === 'debugger' ? createWorker() : null;
function createWorker() {
  return new Worker(new URL('./worker.mjs', import.meta.url), {type: 'module'});
}
const hex = (n, width = 8) => n.toString(16).padStart(width, '0');
const addr = pc => '0x' + hex(pc);
const format = n => Number(n).toLocaleString('en-US');
const element = (tag, text, cls) => {
  const node = document.createElement(tag);
  if (text !== undefined) node.textContent = text;
  if (cls) node.className = cls;
  return node;
};
let current, busy = true, decimal = false, local, pending;
function controls() {
  const running = current?.running, state = current?.state;
  for (const id of ['demo','mode','open','reset','step','run','back','track','save','import','clear'])
    $(id).disabled = busy || (running && id !== 'run') || (!state && !['demo','mode','open'].includes(id));
  if (state) {
    $('step').disabled ||= state.exitCode !== null || state.instructions >= 10000000n;
    $('run').disabled ||= $('step').disabled && !running;
    $('back').disabled ||= state.instructions === 0n;
    $('track').disabled ||= !current.high;
  }
  $('run').querySelector('span').textContent = running ? 'Pause' : 'Run';
  $('run').querySelector('path').setAttribute('d', running ? 'M6 4v16h3V4zM15 4v16h3V4z' : 'M6 4v16l13-8z');
  document.querySelector('.workbench').setAttribute('aria-busy', String(busy));
}
function error(message) {
  busy = false;
  if (current) current.running = false;
  $('error').textContent = message;
  $('error').hidden = false;
  $('status').textContent = current ? 'Paused' : 'Unavailable';
  if (pending) {
    $('demo').value = current?.example || 'countdown';
    $('mode').value = current?.mode || 'decoded';
    pending = null;
  }
  controls();
}
function send(action, value) {
  if (busy || (current?.running && action !== 'pause')) return;
  busy = true;
  $('error').hidden = true;
  controls();
  worker.postMessage({action, value});
}
function load(file = local) {
  const example = $('demo').value, mode = $('mode').value;
  pending = {example, mode, file: example === 'local' ? file : undefined};
  send('load', {example, mode, elf: pending.file?.bytes});
}
function showCode({state, points, rows}) {
  const panel = $('code'), old = panel.scrollTop, focus = document.activeElement?.dataset.pc;
  const lines = rows.map(({pc, word, asm: [mnemonic, operands]}) => {
    const here = state.exitCode === null && state.pc === pc;
    const line = element('button', undefined, here ? 'code current' : 'code');
    line.dataset.pc = String(pc);
    line.title = (points.includes(pc) ? 'Remove' : 'Set') + ' breakpoint at ' + addr(pc);
    line.setAttribute('aria-pressed', String(points.includes(pc)));
    if (here) line.setAttribute('aria-current', 'step');
    line.onclick = () => send('break', pc);
    const mark = element('span', undefined, 'mark');
    mark.append(element('i'), here ? '▶' : '');
    const op = element('span', undefined, 'ops');
    op.append(element('em', mnemonic));
    for (const part of operands.split(/(#-?[0-9]+|0x[0-9a-f]+|[wx](?:[0-9]+|zr)|sp)/))
      op.append(part.startsWith('#') || part.startsWith('0x') ? element('b', part) :
        /^(sp|[wx])/.test(part) ? element('strong', part) : part);
    line.append(mark, element('span', addr(pc)), element('span', hex(word), 'word'), op);
    return line;
  });
  panel.replaceChildren(...lines);
  panel.scrollTop = old;
  if (focus) lines.find(line => line.dataset.pc === focus)?.focus({preventScroll:true});
  const now = panel.querySelector('.current');
  if (now) {
    const rect = panel.getBoundingClientRect(), selected = now.getBoundingClientRect();
    if (selected.top < rect.top || selected.bottom > rect.bottom)
      panel.scrollTop += selected.top - rect.top - rect.height / 3;
  }
  $('clear').hidden = !points.length;
  $('clear').textContent = 'Clear ' + points.length + (points.length === 1 ? ' stop' : ' stops');
}
function registers(s, prev) {
  const values = s => [s.pc, s.sp, ...s.x], prior = prev && values(prev);
  const items = values(s).map((value, i) => {
    const label = i === 0 ? 'pc' : i === 1 ? 'sp' : 'x' + (i - 2);
    const row = element('div', label);
    const cell = element('span', decimal ? String(value) : hex(value, 16),
      prior && value !== prior[i] ? 'changed' : value || i < 2 ? 'active' : '');
    cell.title = label + ' = ' + (decimal ? addr(value) : String(value));
    row.append(cell);
    return row;
  });
  $('bank').replaceChildren(...items);
  $('flags').replaceChildren(...['Negative','Zero','Carry','Overflow'].map((name, i) => {
    const set = s.nzcv & (1 << (31 - i));
    const badge = element('span', 'NZCV'[i], set ? 'lit' : '');
    badge.title = name + (set ? ' set' : ' clear');
    badge.setAttribute('aria-label', badge.title);
    return badge;
  }));
}
function paint(d) {
  const {state: s, cells, high, reason, memory} = d;
  showCode(d);
  registers(s, pending ? null : current?.state);
  $('index').textContent = format(s.instructions);
  $('track').max = high;
  $('track').value = s.instructions;
  $('status').textContent = reason === 'Replay verified' ? reason : s.exitCode === null ? reason : 'Exit ' + s.exitCode;
  $('calls').textContent = format(s.syscalls) + (s.syscalls === 1n ? ' syscall' : ' syscalls') + ' · ' + format(s.jit.compiled) + ' JIT';
  $('console').replaceChildren(d.out);
  if (!d.out && !d.err && s.exitCode !== null) $('console').textContent = 'Exited with status ' + s.exitCode;
  if (d.err) $('console').append(element('span', d.err));
  $('address').value = memory;
  const rows = cells.map(({address, data}) => {
    const row = element('div');
    row.append(element('span', addr(address)), Array.from(data, x => hex(x, 2)).join(' '),
      element('b', Array.from(data, x => x >= 32 && x <= 126 ? String.fromCharCode(x) : '·').join('')));
    return row;
  });
  $('memory').replaceChildren(...(cells.length ? rows : ['No readable bytes at this address']));
}
if (worker) worker.onerror = event => error(event.message || 'Worker failed to load');
if (worker) worker.onmessage = ({data}) => {
  if (data.error) return error(data.error);
  busy = false;
  if (data.record) {
    const a = element('a');
    a.href = URL.createObjectURL(new Blob([JSON.stringify(data.record)], {type:'application/json'}));
    a.download = 'unarm-' + data.record.instructions + '.json';
    a.click();
    setTimeout(() => URL.revokeObjectURL(a.href), 5000);
    controls();
    return;
  }
  if (pending) {
    if (pending.file) {
      local = pending.file;
      $('local').hidden = false;
      $('local').textContent = local.name;
    }
    $('file').textContent = pending.file?.name || pending.example + '.elf';
    $('code').scrollTop = 0;
  }
  paint(data);
  current = {...data, example: $('demo').value, mode: $('mode').value};
  pending = null;
  controls();
};
for (const name of ['reset','back','step','save','clear']) $(name).onclick = () => send(name);
$('run').onclick = () => send(current.running ? 'pause' : 'run');
$('demo').onchange = $('mode').onchange = () => load();
$('track').oninput = () => $('index').textContent = format($('track').value);
$('track').onchange = () => send('seek', Number($('track').value));
$('radix').onclick = () => {
  decimal = !decimal;
  $('radix').textContent = decimal ? 'Dec' : 'Hex';
  if (current) registers(current.state);
};
$('inspect').onsubmit = e => {
  e.preventDefault();
  if (current) send('memory', $('address').value.trim().toLowerCase());
};
$('open').onclick = () => $('binary').click();
$('import').onclick = () => $('record').click();
$('binary').onchange = async () => {
  const file = $('binary').files[0];
  $('binary').value = '';
  if (!file) return;
  if (file.size > 48 * 1024 * 1024) return error('Select a static AArch64 ELF under 48 MiB');
  try {
    const bytes = new Uint8Array(await file.arrayBuffer());
    $('demo').value = 'local';
    load({name:file.name, bytes});
  } catch (e) { error(e.message); }
};
$('record').onchange = async () => {
  const file = $('record').files[0];
  $('record').value = '';
  if (!file) return;
  if (file.size > 4096) return error('Replay file too large');
  try { send('restore', JSON.parse(await file.text())); }
  catch { error('Invalid replay JSON'); }
};
if (worker) document.addEventListener('keydown', e => {
  if (e.altKey || e.ctrlKey || e.metaKey || e.target.matches('select, input')) return;
  if (e.key === ' ' && e.target.matches('button')) return;
  const key = {ArrowLeft:'back', ArrowRight:'step', r:'reset', ' ':'run'}[e.key];
  if (key) { e.preventDefault(); $(key).click(); }
});
function compare() {
  const button = $('compare');
  button.disabled = true;
  $('answer').textContent = '—';
  $('summary').className = '';
  $('summary').textContent = 'Running and verifying…';
  $('raw').replaceChildren();
  for (const mode of ['decoded', 'jit']) {
    $(mode + '-time').textContent = '—';
    $(mode + '-bar').style.width = '0%';
  }
  let runner, timer;
  function finish(problem) {
    clearTimeout(timer);
    runner?.terminate();
    button.disabled = false;
    button.querySelector('span').textContent = 'Run again';
    if (problem) {
      $('summary').textContent = problem;
      $('summary').className = 'failed';
    }
  }
  try {
    runner = createWorker();
    timer = setTimeout(() => finish('Timed out. Close busy tabs and try again.'), 30000);
    runner.onerror = e => finish(e.message || 'Worker failed to load');
    runner.onmessage = ({data: {samples, error}}) => {
      if (error) return finish(error);
      const medians = {};
      for (const mode of ['decoded', 'jit']) {
        const times = samples[mode].map(s => s.ms);
        const label = mode === 'jit' ? 'Wasm JIT' : 'Decoded';
        $('raw').append(element('div', label + ' (ms) · ' + times.map(ms => ms.toFixed(2)).join(', ')));
        const sorted = times.slice().sort((a, b) => a - b);
        medians[mode] = (sorted[2] + sorted[3]) / 2;
      }
      const longest = Math.max(medians.decoded, medians.jit);
      for (const [mode, ms] of Object.entries(medians)) {
        $(mode + '-time').textContent = ms < 0.01 ? '<0.01 ms' : ms.toFixed(2) + ' ms';
        $(mode + '-bar').style.width = (longest ? 100 * ms / longest : 0) + '%';
      }
      const first = samples.jit[0];
      $('answer').textContent = first.output;
      $('summary').textContent = 'Verified · ' + format(first.instructions) + ' instructions per run';
      finish();
    };
    runner.postMessage({action: 'compare'});
  } catch (e) { finish(e.message || 'Unable to start a worker'); }
}

if (worker) {
  $('engine').hidden = true;
  $('inspector').hidden = false;
  $('switch').href = '?view=engine';
  $('switch').textContent = 'Engine demo';
  $('guide').href = $('guide').href.replace('/README.md', '/docs/debugger.md');
  document.title = 'UnARM · ARM64 debugger';
  busy = false;
  load();
} else {
  $('compare').onclick = compare;
}
