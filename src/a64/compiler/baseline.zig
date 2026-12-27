// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
//! Direct Wasm lowering for short, closed integer loops. One bounded
//! eligibility scan, one emission pass, no IR graph or register allocator.
//! The caller owns prologue, local mapping, epoch, budget and interrupt
//! guards. No instruction here can fault or leave before the terminator.
const O = @import("../ops.zig");
const cm = @import("../jit/common.zig");
const jit = @import("../jit/emit.zig");
const Block = @import("../../emu/kwemu.zig").Block;
const W = @import("../../emu/jitcore.zig").W;
pub const limit = 24;
pub var test_emissions: usize = 0;

pub fn eligible(all: []const O.Op) bool {
    return accepts(all, null);
}

/// When considering a new block for early admission, inspect the original
/// operation under each dispatch tag without mutating its interpreter plan.
pub fn accepts(all: []const O.Op, comptime original: anytype) bool {
    if (all.len < 2 or all.len > limit) return false;
    const tail = all[all.len - 1].h;
    switch (tail) {
        .bcond, .cbz, .tbz, .b => {},
        else => return false,
    }
    for (all[0 .. all.len - 1], 0..) |o, i| {
        const h = if (@TypeOf(original) == @TypeOf(null)) o.h else original(o.h);
        switch (h) {
            .nop => {},
            .movi, .mov, .add_i, .add_rr, .logic_i => {
                if (o.a >= O.zr or (h != .movi and o.b > O.zr)) return false;
            },
            // Only a final flag producer. Delegate its lazy NZCV model
            // and all branch tests and exits to the architectural emitter.
            .adds_i, .adds_rr => if (i + 2 != all.len or tail != .bcond) return false,
            else => return false,
        }
    }
    return true;
}

fn consumesLeft(h: O.H) bool {
    return switch (h) {
        .mov, .add_i, .add_rr, .logic_i => true,
        else => false,
    };
}

fn narrow(e: *jit.Emit) void {
    e.op(W.i32_wrap);
    e.op(W.i64_ext_u);
}

/// Only for a complete self-loop. A forwarded operand remains on the
/// Wasm stack for exactly one instruction. tee also materializes the
/// destination for reads on the right, the next iteration and all exits.
pub fn emit(e: *jit.Emit, all: []const O.Op, b: *const Block) u64 {
    if (@import("builtin").is_test) test_emissions += 1;
    var forwarded = false;
    var pc = b.pc;
    for (all, 0..) |o, k| {
        if (consumesLeft(o.h) and !forwarded) cm.get(e, o.b);
        forwarded = false;
        switch (o.h) {
            .movi => e.k64(o.imm),
            .mov => if (o.imm != ~@as(u64, 0)) narrow(e),
            .add_i, .logic_i => {
                e.k64(o.imm);
                e.op(if (o.h == .add_i) W.i64_add else switch (o.e) {
                    1 => W.i64_and,
                    2 => W.i64_xor,
                    3 => W.i64_or,
                    else => unreachable,
                });
                if (o.d != 0) narrow(e);
            },
            .add_rr => {
                cm.get(e, o.c);
                e.op(if (o.g & 1 == 0) W.i64_add else W.i64_sub);
                if (o.g & 8 != 0) narrow(e);
            },
            .nop => {
                pc +%= 4;
                continue;
            },
            else => {
                jit.emitOp(e, o, k, pc, b, true);
                pc = jit.nextPc(o, pc);
                continue;
            },
        }
        const next = all[k + 1];
        forwarded = consumesLeft(next.h) and o.a == next.b;
        if (forwarded) e.tee(cm.local(o.a)) else cm.set(e, o.a);
        pc +%= 4;
    }
    return pc;
}
