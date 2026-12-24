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
  const lengths = [];
  for (const [blocks, words] of [[13, 13], [35, 95], [73, 391], [67, 744], [43, 934], [19, 703], [6, 384]]) {
    for (let i = 0; i < blocks; ++i) {
      lengths.push(Math.floor(words / blocks) + Number(i < words % blocks));
    }
  }
  const w = windowFor([], 3264 * turns);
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
    const length = lengths[(i * 137) % lengths.length];
    const word = offsets[frame];
    offsets[frame] += length;
    if (offsets[frame] > 1024) throw new RangeError('ring crosses page');
    return {frame, word, length, pc: (frame + 1) * 1024 + word};
  });
  for (const [i, block] of path.entries()) {
    const {frame, word, length, pc} = block;
    const page = new DataView(w.pages[frame].start.buffer);
    for (let j = 0; j < length - 1; ++j) page.setUint32((word + j) * 4, 0x91000400, true);
    const target = path[(i + 1) % path.length].pc;
    const displacement = target - (pc + length - 1);
    page.setUint32((word + length - 1) * 4, 0x14000000 | (displacement & 0x03ffffff), true);
  }
  new DataView(w.after.buffer).setBigUint64(0, 3008n * BigInt(turns), true);
  return w;
}
