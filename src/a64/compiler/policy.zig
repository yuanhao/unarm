// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
//! Decide whether a window is worth lifting, before reserving IR scratch.
//! This is a cost estimate only. It never proves a register value, removes
//! an operation or authorizes a transfer. The ordinary lifter owns the bounds.
const O = @import("../ops.zig");
const ir = @import("ir.zig");

pub const Reason = enum { fallback, predicate, constant_guard, forwarding, overwrite };

fn literal(prev: ?*const O.Op, r: u8) bool {
    if (r == O.zr) return true;
    const def = prev orelse return false;
    return def.h == .movi and def.a == r;
}

// The extended operation can feed a neighboring value on the Wasm stack.
// Check only immediate neighbors. Register aliases and width are resolved
// later by the value pass. Do not treat unused operand bytes as registers.
fn feeds(r: u8, next: *const O.Op) bool {
    if (r >= O.zr) return false;
    return switch (next.h) {
        .mov => next.a <= O.zr and next.b == r,
        .ubfm, .sbfm, .add_i, .logic_i, .add_rr, .csel => next.b == r,
        .madd => next.d == O.zr and next.e == 0 and next.b == r,
        .logic_r => next.b == r and next.d == 0 and next.e == 0 and next.imm == ir.full and next.g & 4 == 0,
        else => false,
    };
}

/// n is the length returned by the release integer optimizer's window scan.
/// Inspect its boundary once. A 13th instruction may be a guard, never a value.
pub fn choose(ops: []const O.Op, n: usize) Reason {
    if (ops.len < 2 or n == ops.len) return .fallback;
    const op = &ops[n];
    const prev = if (n != 0) &ops[n - 1] else null;
    switch (op.h) {
        .tbz, .tbz_x, .cbz, .cbz_x => return if (n != 0 and literal(prev, op.a)) .constant_guard else .fallback,
        .adds_i, .ands_i, .adds_rr, .ands_r, .csel, .ubfm, .sbfm, .madd => {},
        else => return .fallback,
    }
    if (n >= ir.limit) return .fallback;
    switch (op.h) {
        .adds_i, .ands_i => return if (literal(prev, op.b)) .predicate else .fallback,
        .adds_rr, .ands_r => {
            if (op.h == .ands_r and (op.d != 0 or op.e != 0 or op.imm != ir.full or op.g & 4 != 0)) return .fallback;
            if (op.h == .adds_rr and op.g & 1 != 0 and op.b == op.c) return .predicate;
            return if (literal(prev, op.b) and literal(prev, op.c)) .predicate else .fallback;
        },
        .madd => if (op.d != O.zr or op.e != 0) return .fallback,
        .csel => if (op.b == op.c and op.imm & (3 << 16) == 0) return .predicate,
        else => {},
    }
    if (prev) |p| {
        if (feeds(p.a, op)) return .forwarding;
        if (p.a == op.a and p.a < O.zr) return .overwrite;
    }
    if (n + 1 < ir.limit and n + 1 < ops.len and feeds(op.a, &ops[n + 1])) return .forwarding;
    return .fallback;
}

// Keep constants, aliases and immediate identities with the optimizer.
// Field c names a source only in register-register operations here.
fn simple(op: *const O.Op) bool {
    if (op.a >= O.zr) return false;
    return switch (op.h) {
        .movi => true,
        .mov => op.b < O.zr and op.a != op.b,
        .add_i, .logic_i => op.b < O.zr and op.imm != 0,
        .add_rr, .logic_r => op.b < O.zr and op.c < O.zr and op.b != op.c,
        else => false,
    };
}

/// Only for a pair already recognized by the release integer scan.
/// Prefer direct ALU emission if there is no forwarding, common expression
/// or overwritten register for the value pass to exploit.
pub fn independent(pair: []const O.Op) bool {
    const a = &pair[0];
    const b = &pair[1];
    if (a.a == b.a or !simple(a) or !simple(b)) return false;
    if (b.h != .movi and b.b == a.a) return false;
    if ((b.h == .add_rr or b.h == .logic_r) and b.c == a.a) return false;
    return a.h != b.h or a.b != b.b or a.c != b.c;
}
