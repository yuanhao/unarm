// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
// A deliberately small display decoder. The CPU always runs the original bytes.
// Unknown encodings stay visible as .inst, including unsupported operand forms.
const conditions = 'eq ne cs cc mi pl vs vc hi ls ge lt gt le al nv'.split(' ');
export function instruction(w, pc) {
  const match = (mask, value) => (w & mask) >>> 0 === value;
  const wide = w >>> 31, d = w & 31, n = w >>> 5 & 31, m = w >>> 16 & 31;
  const imm = w >>> 10 & 4095, shift = w >>> 22 & 3, amount = w >>> 10 & 63;
  const reg = (r, sp = false, x = wide) => r === 31 ? sp ? x ? 'sp' : 'wsp' : x ? 'xzr' : 'wzr' : (x ? 'x' : 'w') + r;
  const base = reg(n, true, true);
  const target = delta => '0x' + BigInt.asUintN(64, pc + BigInt(delta) * 4n).toString(16);
  const line = (op, ...args) => [op, args.join(', ')];
  if (w === 0xd503201f) return line('nop');
  if (match(0xffe0001f, 0xd4000001)) return line('svc', '#' + (w >>> 5 & 65535));
  if (match(0xfffffc1f, 0xd65f0000)) return line('ret', n === 30 ? '' : reg(n));
  if (match(0xfc000000, 0x14000000) || match(0xfc000000, 0x94000000))
    return line(wide ? 'bl' : 'b', target(w << 6 >> 6));
  if (match(0xff000010, 0x54000000)) return line('b.' + conditions[w & 15], target(w << 8 >> 13));
  if (match(0x7e000000, 0x34000000)) return line(w & 0x1000000 ? 'cbnz' : 'cbz', reg(d), target(w << 8 >> 13));
  if (match(0x7fe00c00, 0x1a800000))
    return line('csel', reg(d), reg(n), reg(m), conditions[w >>> 12 & 15]);
  if (match(0x7fe00000, 0x1b000000)) {
    const a = w >>> 10 & 31;
    if (a === 31 && !(w & 0x8000)) return line('mul', reg(d), reg(n), reg(m));
    return line(w & 0x8000 ? 'msub' : 'madd', reg(d), reg(n), reg(m), reg(a));
  }
  if (match(0x7fe0fc00, 0x1ac00800)) return line('udiv', reg(d), reg(n), reg(m));
  if (match(0x1f800000, 0x12800000)) {
    const op = ['movn', null, 'movz', 'movk'][w >>> 29 & 3], bit = (w >>> 21 & 3) * 16;
    if (op && (wide || bit < 32))
      return line(op, reg(d), '#' + (w >>> 5 & 65535) + (bit ? ', lsl #' + bit : ''));
  }
  if (match(0x1f800000, 0x11000000) || (match(0x1f200000, 0x0b000000) && !shift && !amount)) {
    const immediate = !!(w & 0x10000000), op = ['add', 'adds', 'sub', 'subs'][w >>> 29 & 3];
    const rhs = immediate ? '#' + (imm << (shift ? 12 : 0)) : reg(m);
    if (d === 31 && (w & 0x20000000)) return line(op === 'adds' ? 'cmn' : 'cmp', reg(n, immediate), rhs);
    if (op === 'add' && immediate && !imm && !shift && (n === 31 || d === 31))
      return line('mov', reg(d, true), reg(n, true));
    return line(op, reg(d, immediate), reg(n, immediate), rhs);
  }
  if (match(0x1fe0fc00, 0x0a000000)) {
    const op = ['and', 'orr', 'eor', 'ands'][w >>> 29 & 3];
    if (op === 'orr' && n === 31) return line('mov', reg(d), reg(m));
    return line(op, reg(d), reg(n), reg(m));
  }
  if (match(0x3f800000, 0x39000000) || match(0x3fa00400, 0x38000400)) {
    const size = w >>> 30, op = (w & 0x400000 ? 'ldr' : 'str') + ['b','h','',''][size];
    const addr = w & 0x1000000 ? '[' + base + (imm ? ', #' + (imm << size) : '') + ']' :
      w & 0x800 ? '[' + base + ', #' + (w << 11 >> 23) + ']!' : '[' + base + '], #' + (w << 11 >> 23);
    return line(op, reg(d, false, size === 3), addr);
  }
  return line('.inst', '0x' + w.toString(16).padStart(8, '0'));
}
