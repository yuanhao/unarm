// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
// Hand-assembled fixtures with independently specified architectural results.
function windowFor(words, n, want = n) {
  const regs = new Uint8Array(800);
  const event = new Uint8Array(24);
  new DataView(regs.buffer).setBigUint64(256, 4096n, true);
  const start = new Uint8Array(4096);
  words.forEach((op, i) => new DataView(start.buffer).setUint32(i * 4, op, true));
  return {regs, event, n, want, after: regs.slice(), ic: 17n, pages: [{start}], map: new Map([[1, [0, 0x5b]]])};
}

export function loop(n = 200000) {
  // add x0,x0,#1 ; b .-4
  const w = windowFor([0x91000400, 0x17ffffff], n);
  const end = new DataView(w.after.buffer);
  end.setBigUint64(0, BigInt(Math.ceil(n / 2)), true);
  if (n % 2) end.setBigUint64(256, 4100n, true);
  return w;
}

export function alias() {
  // str x0,[x1] ; ldr x3,[x2] through a different VA for the same frame
  const w = windowFor([0xf9000020, 0xf9400043], 2);
  const v = new DataView(w.regs.buffer);
  v.setBigUint64(0, 321n, true);
  v.setBigUint64(8, 8192n, true);
  v.setBigUint64(16, 12288n, true);
  w.after.set(w.regs);
  new DataView(w.after.buffer).setBigUint64(24, 321n, true);
  new DataView(w.after.buffer).setBigUint64(256, 4104n, true);
  w.map.set(2, [1, 0xd7]);
  w.map.set(3, [1, 0x53]);
  const end = new Uint8Array(4096);
  new DataView(end.buffer).setBigUint64(0, 321n, true);
  w.pages.push({start: new Uint8Array(4096), end});
  return w;
}

export function fault() {
  // ldr x0,[x1] with x1 == 0, page zero unmapped
  const w = windowFor([0xf9400020], 0, 100000);
  w.event[0] = 2;
  return w;
}

export function syscall() {
  const w = windowFor([0xd4000001], 1, 100000);
  w.event[0] = 1;
  new DataView(w.after.buffer).setBigUint64(256, 4100n, true);
  return w;
}

// A closed add/branch loop at a chosen virtual page. Re-entering from
// fresh page tables exercises code validation and preserves CPU history.
export function spanLoop(vpn, length, iterations) {
  if (!Number.isInteger(length) || length < 2 || length > 64 ||
      !Number.isInteger(vpn) || vpn <= 0 || vpn >= 2 ** 36 ||
      !Number.isInteger(iterations) || iterations < 1 || iterations * length > 1_000_000) {
    throw new RangeError('span loop dimensions');
  }
  const ops = Array(length - 1).fill(0x91000400);
  ops.push(0x14000000 | ((1 - length) & 0x03ffffff));
  const w = windowFor(ops, length * iterations);
  w.map = new Map([[vpn, [0, 0x5b]]]);
  for (const regs of [w.regs, w.after]) new DataView(regs.buffer).setBigUint64(256, BigInt(vpn) * 4096n, true);
  new DataView(w.after.buffer).setBigUint64(0, BigInt(iterations * (length - 1)), true);
  return w;
}

// Each block ends with an unconditional branch to another page. The ring
// returns to its first PC without a self-loop. The histogram approximates
// the instruction-weighted length bands of a whole-browser warmup run.
// Both layouts execute exactly the same number of adds and branches.
export function dispatchRing(pageCount = 16, turns = 50) {
  if (![16, 256].includes(pageCount) || !Number.isInteger(turns) ||
      turns < 1 || turns * 3264 > 1_000_000) throw new RangeError('ring dimensions');
  return ring(pageCount, turns, false);
}

// Replace the add chains with loads, increments, XORs and stores. A taken
// CBZ has an SVC in its untaken path to exercise exact side-exit refunds.
export function mixedRing(turns = 50) {
  if (!Number.isInteger(turns) || turns < 1 || turns * 3264 > 1_000_000) {
    throw new RangeError('ring dimensions');
  }
  return ring(256, turns, true);
}

// Vary branch frequency at fixed guest work and fixed entry addresses.
// Each block is followed by a block on another executable page.
export function fixedRing(length) {
  if (![1, 2, 4, 8, 16, 32].includes(length)) throw new RangeError('fixed ring length');
  return ring(16, 512 / length, false, length);
}

function ring(pageCount, turns, mixed, fixed = 0) {
  const lengths = [];
  for (const [blocks, words] of [[13, 13], [35, 95], [73, 391], [67, 744], [43, 934], [19, 703], [6, 384]]) {
    for (let i = 0; i < blocks; ++i) {
      lengths.push(Math.floor(words / blocks) + Number(i < words % blocks));
    }
  }
  const w = windowFor([], (fixed ? 256 * fixed : 3264) * turns);
  w.map.clear();
  w.pages = [];
  const offsets = [];
  for (let i = 0; i < pageCount; ++i) {
    w.pages.push({start: new Uint8Array(4096)});
    w.map.set(i + 1, [i, 0x5b]);
    offsets.push(pageCount === 256 ? (i * 53) % 89 : 0);
  }
  // An odd stride visits each length exactly once, in a mixed order.
  const path = lengths.map((_, i) => {
    const frame = i % pageCount;
    const length = fixed || lengths[(i * 137) % lengths.length];
    const word = offsets[frame];
    offsets[frame] += fixed ? 47 : length;
    if (offsets[frame] > 1024) throw new RangeError('ring crosses page');
    return {frame, word, length, pc: (frame + 1) * 1024 + word};
  });
  // ldr x2,[x1], add x0,x0,#1, eor x3,x3,x2, str x2,[x1]
  const ops = mixed ? [0xf9400022, 0x91000400, 0xca020063, 0xf9000022] : [0x91000400];
  let increments = 0, flips = 0;
  for (const [i, block] of path.entries()) {
    const {frame, word, length, pc} = block;
    const page = new DataView(w.pages[frame].start.buffer);
    for (let j = 0; j < length - 1; ++j) {
      page.setUint32((word + j) * 4, ops[j % ops.length], true);
    }
    const body = length - 1;
    increments += mixed ? Math.floor((body + 2) / 4) : body;
    flips += Math.floor((body + 1) / 4);
    const target = path[(i + 1) % path.length].pc;
    const displacement = target - (pc + length - 1);
    const end = (word + length - 1) * 4;
    if (mixed && i % 5 < 2 && displacement >= -262144 && displacement < 262144) {
      page.setUint32(end, 0xb4000004 | ((displacement & 0x7ffff) << 5), true);
      page.setUint32(end + 4, 0xd4000001, true);
    } else {
      page.setUint32(end, 0x14000000 | (displacement & 0x03ffffff), true);
    }
  }
  const after = new DataView(w.after.buffer);
  after.setBigUint64(0, BigInt(increments * turns), true);
  if (mixed) {
    const start = new Uint8Array(4096);
    new DataView(start.buffer).setBigUint64(0, 71n, true);
    w.map.set(1024, [w.pages.length, 0xd7]);
    w.pages.push({start});
    new DataView(w.regs.buffer).setBigUint64(8, 4194304n, true);
    after.setBigUint64(8, 4194304n, true);
    after.setBigUint64(16, 71n, true);
    after.setBigUint64(24, (flips * turns) % 2 ? 71n : 0n, true);
  }
  return w;
}

// Give every block its own executable page and an independently known
// destination. BR reads X1..X24, while each non-branch increments X0.
// Stop after whole circuits plus a chosen prefix, including mid-block.
export function transferRing(count, length, kind, prefix = 0) {
  if (!Number.isInteger(count) || count < 2 || count > 24 ||
      !Number.isInteger(length) || length < 2 || length > 32 ||
      !['direct', 'register', 'mixed'].includes(kind) ||
      !Number.isInteger(prefix) || prefix < 0 || prefix >= count * length) {
    throw new RangeError('transfer ring parameters');
  }
  const circuit = count * length;
  const n = Math.ceil(524288 / circuit) * circuit + prefix;
  const regs = new Uint8Array(800);
  const event = new Uint8Array(24);
  const pages = [], map = new Map();
  const word = i => (i + 1) * 1024 + 13 * i;
  const initial = new DataView(regs.buffer);
  initial.setBigUint64(256, 4096n, true);
  for (let i = 0; i < count; ++i) {
    const start = new Uint8Array(4096);
    const code = new DataView(start.buffer);
    const base = word(i) % 1024;
    for (let j = 0; j < length - 1; ++j) code.setUint32(4 * (base + j), 0x91000400, true);
    const target = word((i + 1) % count);
    const offset = target - (word(i) + length - 1);
    let branch = 0x14000000 | (offset & 0x03ffffff);
    if (kind === 'register' || (kind === 'mixed' && i % 4 === 3)) {
      initial.setBigUint64(8 * (i + 1), BigInt(4 * target), true);
      branch = 0xd61f0000 | ((i + 1) << 5);
    }
    code.setUint32(4 * (base + length - 1), branch, true);
    pages.push({start});
    map.set(i + 1, [i, 0x5b]);
  }
  const after = regs.slice();
  const result = new DataView(after.buffer);
  result.setBigUint64(0, BigInt(n - Math.floor(n / length)), true);
  const end = word(Math.floor(prefix / length)) + prefix % length;
  result.setBigUint64(256, BigInt(4 * end), true);
  return {regs, event, n, want: n, after, ic: 17n, pages, map};
}

// Scan 256 input words. A match skips the remaining comparisons and
// the miss accumulator. Compute the expected state directly from the
// input values, without executing any of the generated instructions.
export function compareScan(width, pattern, count = 12288) {
  if (!Number.isInteger(width) || width < 1 || width > 24 ||
      !['early', 'mixed', 'miss'].includes(pattern) ||
      !Number.isInteger(count) || count < 1 || count > 16384) {
    throw new RangeError('comparison scan dimensions');
  }
  const ops = [0xb8637840]; // ldr w0, [x2, x3, lsl #2]
  const matched = 2 * width + 2;
  for (let k = 1; k <= width; ++k) {
    ops.push(0x7100001f | (k << 10)); // cmp w0, #k
    ops.push(0x54000000 | ((matched - ops.length) << 5)); // b.eq matched
  }
  ops.push(0x4ac41c04, // eor w4, w0, w4, ror #7
    0x8b0000a5,        // matched: add x5, x5, x0
    0x91000463,        // add x3, x3, #1
    0x92401c63);       // and x3, x3, #255
  ops.push(0x14000000 | (-ops.length & 0x03ffffff));
  const start = new Uint8Array(4096);
  const input = new DataView(start.buffer);
  for (let i = 0; i < 256; ++i) {
    const mixed = (Math.imul(i + 1, 0x9e3779b1) >>> 8) % (width + 4);
    const v = pattern === 'early' ? 1 : pattern === 'miss' ? (i & 1 ? 0 : width + i + 1) : mixed;
    input.setUint32(4 * i, v, true);
  }
  let n = 0, value = 0, checksum = 0, sum = 0;
  for (let i = 0; i < count; ++i) {
    value = input.getUint32(4 * (i & 255), true);
    sum += value;
    if (value > 0 && value <= width) {
      n += 5 + 2 * value;
    } else {
      n += 6 + 2 * width;
      checksum = (value ^ ((checksum >>> 7) | (checksum << 25))) >>> 0;
    }
  }
  const w = windowFor(ops, n);
  w.pages.push({start});
  w.map.set(2, [1, 0x53]);
  new DataView(w.regs.buffer).setBigUint64(16, 8192n, true);
  w.after.set(w.regs);
  const end = new DataView(w.after.buffer);
  end.setBigUint64(0, BigInt(value), true);
  end.setBigUint64(24, BigInt(count & 255), true);
  end.setBigUint64(32, BigInt(checksum), true);
  end.setBigUint64(40, BigInt(sum), true);
  // Last CMP had a negative, zero, or positive non-borrowing result.
  end.setUint32(264, (value === 0 ? 8 : value <= width ? 6 : 2) << 28, true);
  return w;
}
