// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
import {createEngine} from '../lib/index.mjs';
import {createDebugger} from '../lib/debugger.mjs';
import {instruction} from './disasm.mjs';

const bytes = async name => {
  const reply = await fetch(new URL('../zig-out/' + name, import.meta.url));
  if (!reply.ok) throw new Error('Build the SDK with npm run build first');
  return new Uint8Array(await reply.arrayBuffer());
};
const examples = ['countdown', 'sum', 'integer', 'predicates', 'linux-filter'];
const limit = 10_000_000;
let engine, session, entry, range, memory = 'sp', high = 0, running = false, token = 0;
const stop = () => { running = false; token++; };
const decode = data => new TextDecoder().decode(data);
function disassemble(state) {
  // For a large guest follow the PC. Never disassemble the exit return address.
  const at = state.exitCode === null ? state.pc : state.pc - 4n;
  const fixed = range && at >= entry && at < entry + BigInt(range);
  const start = fixed ? entry : at > 32n ? at - 32n : 0n;
  const rows = [];
  for (let i = 0; i < (fixed ? range : 128); i += 4) {
    const pc = start + BigInt(i);
    try {
      const word = new DataView(session.readMemory(pc, 4).buffer).getUint32(0, true);
      rows.push({pc, word, asm: instruction(word, pc)});
    } catch (e) { if (!(e instanceof RangeError)) throw e; }
  }
  return rows;
}
function inspectMemory(state) {
  const addr = memory === 'sp' ? state.sp : memory === 'pc' ? state.pc :
    /^x([0-9]|[12][0-9]|30)$/.test(memory) ? state.x[Number(memory.slice(1))] : BigInt(memory);
  const rows = [];
  for (let i = 0n; i < 48n; i += 8n) {
    try { rows.push({address: addr + i, data: session.readMemory(addr + i, 8)}); }
    catch (e) { if (e instanceof RangeError) break; throw e; }
  }
  return rows;
}
function snapshot(reason) {
  const state = session.state();
  const output = session.output();
  high = Math.max(high, Number(state.instructions));
  postMessage({state, reason, high, running, entry, memory, cells: inspectMemory(state),
    rows: disassemble(state), points: session.breakpoints(), out: decode(output.stdout), err: decode(output.stderr)});
}
function fail(error) {
  stop();
  postMessage({error: error.message || String(error)});
}
function tick(ticket) {
  if (ticket !== token) return;
  try {
    const left = limit - Number(session.state().instructions);
    const s = left ? session.resume(Math.min(left, 50_000)) : session.state();
    const hit = session.breakpoints().includes(s.pc);
    if (s.exitCode !== null || hit || s.instructions >= BigInt(limit)) {
      stop();
      snapshot(hit ? 'Breakpoint' : 'Budget reached');
    } else {
      setTimeout(() => tick(ticket), 0);
    }
  } catch (error) { fail(error); }
}
// Compare identical guest work in a dedicated worker, outside debugger ticks.
async function measureSum() {
  const program = await bytes('sum.elf');
  const cpu = await createEngine(await bytes('unarm.wasm'));
  const samples = {decoded: [], jit: []};
  function once(mode) {
    const guest = cpu.load(program, {mode, deterministic: true, maxOutput: 64});
    const start = performance.now();
    const state = guest.step(4_000_000);
    const ms = performance.now() - start;
    const {stdout, stderr} = guest.output();
    if (state.exitCode !== 0 || state.instructions !== 3_000_089n || state.syscalls !== 2n ||
        state.x[19] !== 500000500000n || state.x[20] !== 0n || stderr.length ||
        decode(stdout) !== '500000500000\n' || state.jit.failures ||
        (mode === 'jit' ? !state.jit.compiled : state.jit.compiled !== 0))
      throw new Error('Verification failed in ' + mode + ' mode');
    return {ms, output: decode(stdout).trim(), instructions: Number(state.instructions)};
  }
  for (const mode of ['decoded', 'jit']) once(mode);
  for (let pair = 0; pair < 6; pair++) {
    for (const mode of (pair % 2 ? ['jit', 'decoded'] : ['decoded', 'jit']))
      samples[mode].push(once(mode));
  }
  postMessage({samples});
}

self.onmessage = async ({data: {action, value}}) => {
  try {
    stop();
    if (action === 'compare') return await measureSum();
    if (action === 'load') {
      const {example, elf, mode} = value;
      if (!elf && !examples.includes(example)) throw new Error('Unknown example');
      const program = elf || await bytes(example + '.elf');
      engine ??= await createEngine(await bytes('unarm.wasm'));
      const opts = {mode, maxOutput: 65536};
      if (!elf && example === 'linux-filter') Object.assign(opts, {
        argv: ['filter','/header'], env: {LABEL: 'Inventory'}, files: {'/header':'Item   Qty\n'}, stdin: 'Bolt    12\nNut     24\n',
      });
      const next = createDebugger(engine, program, opts);
      const start = next.state().pc;
      // Use the executable segment size, excluding the ELF headers and padding.
      const elfView = new DataView(program.buffer, program.byteOffset, program.byteLength);
      range = 0;
      for (let i = 0, off = Number(elfView.getBigUint64(32, true)); i < elfView.getUint16(56, true); i++, off += 56) {
        if (elfView.getUint32(off, true) !== 1 || !(elfView.getUint32(off+4, true) & 1)) continue;
        const end = elfView.getBigUint64(off+16, true) + elfView.getBigUint64(off+32, true);
        if (start >= elfView.getBigUint64(off+16, true) && end > start && end - start <= 256n)
          range = Number(end - start);
      }
      entry = start; session = next; high = 0; memory = 'sp';
      return snapshot('Ready');
    }
    switch (action) {
      case 'run':
        running = true;
        snapshot('Running');
        return tick(token);
      case 'pause': break;
      case 'reset': session.restart(); break;
      case 'step':
        if (session.state().instructions < BigInt(limit)) session.step();
        break;
      case 'back': session.back(); break;
      case 'seek':
        if (!Number.isSafeInteger(value) || value < 0 || value > high) throw new Error('Invalid timeline position');
        session.seek(BigInt(value));
        break;
      case 'break': session.setBreakpoint(value, !session.breakpoints().includes(value)); break;
      case 'clear': for (const point of session.breakpoints()) session.setBreakpoint(point, false); break;
      case 'memory':
        if (!/^(sp|pc|x([0-9]|[12][0-9]|30)|0x[0-9a-f]{1,12}|\d{1,15})$/.test(value))
          throw new Error('Enter sp, pc, x0–x30, or a hex address');
        memory = value;
        break;
      case 'save': return postMessage({record: await session.save()});
      case 'restore': await session.restore(value, limit); return snapshot('Replay verified');
      default: throw new Error('Unknown command');
    }
    snapshot(action === 'reset' ? 'Ready' : 'Paused');
  } catch (error) { fail(error); }
};
