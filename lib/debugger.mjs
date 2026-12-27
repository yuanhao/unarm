// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li

const version = 'unarm/replay/1';
// The project name changed, but the launch and state checks remain identical.
const previousVersion = 'unoarm/replay/1';
const maxCount = BigInt(Number.MAX_SAFE_INTEGER);
const utf8 = new TextEncoder();
const encode = value => utf8.encode(JSON.stringify(value));
async function digest(bytes) {
  const hash = await globalThis.crypto.subtle.digest('SHA-256', bytes);
  return Array.from(new Uint8Array(hash), x => x.toString(16).padStart(2, '0')).join('');
}
function count(value) {
  if (!Number.isSafeInteger(value) || value <= 0) throw new RangeError('instruction budget');
  return value;
}
function checkedAddress(pc) {
  if (typeof pc !== 'bigint' || pc < 0n || pc >= 1n << 48n || pc % 4n) throw new RangeError('breakpoint');
  return pc;
}

// The input fingerprint covers the complete immutable launch, including file
// contents. The save file contains neither guest code nor a host file name.
async function fingerprint(elf, options) {
  const hash = data => digest(typeof data === 'string' ? utf8.encode(data) : data);
  const files = [];
  for (const [name, data] of Object.entries(options.files ?? {})) files.push([name, await hash(data)]);
  return digest(encode([await hash(elf), options.argv ?? ['guest'], Object.entries(options.env ?? {}),
    options.env === undefined, await hash(options.stdin ?? ''), files, options.maxOutput ?? 1048576]));
}
async function evidence(state, output) {
  const {pc, sp, x, nzcv, instructions, syscalls, exitCode} = state;
  return digest(encode([...[pc, sp, ...x, instructions, syscalls].map(String), nzcv, exitCode,
    await digest(output.stdout), await digest(output.stderr)]));
}

/** Deterministic, instruction-indexed replay for a single standalone guest.
 *  Reverse execution boots a fresh instance, including its initial files, and
 *  runs the same prefix. No host memory, JIT pointers or live VM are serialized.
 */
export function createDebugger(engine, elf, options = {}) {
  if (!(elf instanceof Uint8Array)) throw new TypeError('Expected Uint8Array');
  const program = new Uint8Array(elf);
  const launch = structuredClone({mode: 'decoded', ...options, deterministic: true});
  const boot = () => engine.load(program, structuredClone(launch));
  // structuredClone keeps SharedArrayBuffer backing stores shared. Snapshot
  // binary inputs into ordinary, private buffers before the first boot.
  if (launch.stdin instanceof Uint8Array) launch.stdin = new Uint8Array(launch.stdin);
  for (const [key, value] of Object.entries(launch.files ?? {}))
    if (value instanceof Uint8Array) launch.files[key] = new Uint8Array(value);
  let guest = boot(), identity, stoppedAt;
  const points = new Set();
  function seek(target) {
    if (typeof target !== 'bigint' || target < 0n || target > maxCount) throw new RangeError('instruction index');
    const before = guest.state();
    const candidate = target < before.instructions ? boot() : guest;
    const here = candidate.state();
    const state = target === here.instructions || here.exitCode !== null
      ? here : candidate.step(Number(target - here.instructions));
    stoppedAt = undefined;
    guest = candidate;
    return state;
  }
  function restart() {
    stoppedAt = undefined;
    guest = boot();
    return guest.state();
  }
  function resume(budget = 1_000_000) {
    count(budget);
    let s = guest.state();
    if (s.exitCode !== null) return s;
    if (!points.size) return guest.step(budget);
    // Continue past a stop once, including a one-instruction loop to itself.
    if (stoppedAt === s.pc && points.has(s.pc)) {
      stoppedAt = undefined;
      s = guest.step();
      --budget;
    }
    if (budget && s.exitCode === null) s = guest.runUntil(budget, [...points]);
    stoppedAt = s.exitCode === null && points.has(s.pc) ? s.pc : undefined;
    return s;
  }
  const input = () => identity ??= fingerprint(program, launch);
  return {
    state: () => guest.state(),
    output: () => guest.output(),
    readMemory: (address, length) => guest.readMemory(address, length),
    step(budget = 1) {
      stoppedAt = undefined;
      return guest.step(count(budget));
    },
    seek, restart, resume,
    back(n = 1) {
      const current = guest.state().instructions, delta = BigInt(count(n));
      return seek(delta >= current ? 0n : current - delta);
    },
    setBreakpoint(pc, on = true) {
      checkedAddress(pc);
      if (!on) {
        if (stoppedAt === pc) stoppedAt = undefined;
        return points.delete(pc);
      }
      if (points.has(pc)) return false;
      if (points.size === 256) throw new RangeError('Too many breakpoints');
      points.add(pc);
      return true;
    },
    breakpoints: () => [...points],
    async save() {
      const state = guest.state(), output = guest.output();
      if (state.instructions > maxCount) throw new RangeError('instruction index');
      return {format: version, instructions: Number(state.instructions),
        input: await input(), state: await evidence(state, output)};
    },
    async restore(record, limit = 10_000_000) {
      count(limit);
      const {format, instructions, input: expected, state} = record ?? {};
      if ((format !== version && format !== previousVersion) ||
          !Number.isSafeInteger(instructions) || instructions < 0 || instructions > limit ||
          typeof state !== 'string' || !/^[a-f0-9]{64}$/.test(state)) throw new RangeError('Invalid or over-budget replay');
      const original = guest, position = original.state().instructions;
      if (expected !== await input()) throw new Error('Replay requires the same program and inputs');
      const copy = boot();
      const reached = instructions ? copy.step(instructions) : copy.state();
      if (reached.instructions !== BigInt(instructions) || state !== await evidence(reached, copy.output()))
        throw new Error('Replay diverged');
      if (guest !== original || guest.state().instructions !== position) throw new Error('Guest changed during restore');
      stoppedAt = undefined;
      guest = copy;
      return reached;
    },
  };
}
