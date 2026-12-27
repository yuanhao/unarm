// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
//! Inspect the optimizer directly. A successful interpreter fallback
//! cannot make these checks pass.
const t = @import("std").testing;
const ir = @import("ir.zig");
const O = @import("../ops.zig");
const lift = @import("lift.zig").lift;
const optimize = @import("optimize.zig").run;

fn plan(words: []const u32) ir.Block {
    var ops: [ir.limit + 1]O.Op = undefined;
    for (words, 0..) |w, i| ops[i] = O.decode(w, 0x10000 + 4 * i).op();
    var b: ir.Block = .{};
    lift(&b, ops[0..words.len]);
    optimize(&b, false);
    return b;
}

test "a64 jit optimizing compiler: inspect flag and branch folding at W and X widths" {
    const words = [_]u32{
        0x1280_0000, // MOV W0, #-1
        0x3100_041f, // CMN W0, #1
        0x9a82_0023, // CSEL X3, X1, X2, EQ
        0x5400_0042, // B.CS +8
    };
    const b = plan(&words);
    try t.expectEqual(4, b.count());
    try t.expectEqual(ir.Flags.known, b.code[1].flags);
    try t.expectEqual(0b0110, b.code[1].nzcv);
    try t.expectEqual(ir.Kind.copy, b.code[2].kind);
    try t.expectEqual(1, b.code[2].lhs);
    try t.expectEqual(true, b.taken.?);
    var wide = words;
    wide[1] |= 1 << 31; // CMN X0, #1, same input now fits
    const x = plan(&wide);
    try t.expectEqual(0, x.code[1].nzcv);
    try t.expectEqual(2, x.code[2].lhs);
    try t.expectEqual(false, x.taken.?);

    const same = plan(&.{ 0xeb05_00bf, 0x5400_0040 }); // CMP X5,X5 then B.EQ
    try t.expectEqual(true, same.taken.?);
    const unknown = plan(&.{ 0xeb06_00bf, 0x5400_0040 });
    try t.expectEqual(ir.Flags.dynamic, unknown.code[0].flags);
    try t.expectEqual(null, unknown.taken);
}

test "a64 jit optimizing compiler: guard widths, bit 63 and register redefinition" {
    // MOVZ X0,#0x8000,LSL #48 followed by each guard.
    const top = 0xd2f0_0000;
    try t.expectEqual(true, plan(&.{ top, 0x3400_0040 }).taken.?); // CBZ W0
    try t.expectEqual(false, plan(&.{ top, 0xb400_0040 }).taken.?); // CBZ X0
    try t.expectEqual(true, plan(&.{ top, 0xb7f8_0040 }).taken.?); // TBNZ #63
    try t.expectEqual(false, plan(&.{ top, 0xb6f8_0040 }).taken.?); // TBZ #63
    const b = plan(&.{ top, 0x8b02_0020, 0xb7f8_0040 }); // ADD X0,X1,X2
    try t.expect(!b.code[0].keep);
    try t.expectEqual(null, b.taken);
}

test "a64 jit optimizing compiler: distinct flag lifetimes and opaque boundaries" {
    const b = plan(&.{
        0xeb00_001f, // CMP X0, X0
        0xda82_1423, // CSNEG X3, X1, X2, NE
        0xf100_047f, // CMP X3, #1
        0x5400_0042, // B.CS
    });
    try t.expect(!b.code[0].keep);
    try t.expectEqual(ir.Kind.sub, b.code[1].kind);
    try t.expectEqual(ir.zr, b.code[1].lhs);
    try t.expectEqual(2, b.code[1].rhs);
    try t.expectEqual(ir.Flags.dynamic, b.code[2].flags);
    try t.expectEqual(null, b.taken);
    for ([_]u32{ 0xf940_0020, 0xf900_0020, 0xd51b_d040, 0xd400_0001, 0x1400_0001 }) |barrier| {
        const before = plan(&.{ 0x9280_0000, 0xeb00_001f, barrier, 0x9100_0400 });
        try t.expectEqual(2, before.count());
        try t.expect(before.code[0].keep and before.code[1].keep);
    }
}

const policy = @import("policy.zig");
const integer = @import("../jit/optimizer.zig");

fn decision(words: []const u32) policy.Reason {
    var ops: [ir.limit + 2]O.Op = undefined;
    for (words, 0..) |w, i| ops[i] = O.decode(w, 4 * i).op();
    const seq = ops[0..words.len];
    return policy.choose(seq, integer.window(seq));
}

test "a64 jit optimizing compiler: select facts, never assume a dynamic predicate" {
    const Reason = policy.Reason;
    try t.expectEqual(Reason.fallback, decision(&.{}));
    try t.expectEqual(Reason.fallback, decision(&.{0xeb05_00bf}));
    try t.expectEqual(Reason.predicate, decision(&.{ 0xeb05_00bf, 0x5400_0040 })); // CMP X5,X5
    try t.expectEqual(Reason.fallback, decision(&.{ 0xeb06_00bf, 0x5400_0040 }));
    try t.expectEqual(Reason.predicate, decision(&.{ 0x1280_0000, 0x3100_041f, 0x9a82_0023, 0x5400_0042 }));
    try t.expectEqual(Reason.fallback, decision(&.{ 0x1280_0000, 0x3100_07ff, 0x5400_0042 })); // CMN WSP
    try t.expectEqual(Reason.fallback, decision(&.{ 0x1280_0000, 0xeb06_001f, 0x5400_0040 }));
    for ([_]u32{ 0x3400_0040, 0xb400_0040, 0xb7f8_0040, 0xb6f8_0040 }) |guard| {
        try t.expectEqual(Reason.constant_guard, decision(&.{ 0xd2f0_0000, guard }));
        try t.expectEqual(Reason.fallback, decision(&.{ 0xd2f0_0000, 0x8b02_0020, guard }));
        try t.expectEqual(Reason.fallback, decision(&.{ 0xd2f0_0000, 0xf940_0020, guard }));
    }
}

test "a64 jit optimizing compiler: select extended data flow, reject opaque operations" {
    // CSEL X3,X1,X2,EQ feeding ADD X0,X3,#1. The converse sequence
    // feeds the first CSEL operand or overwrites an unrelated X3.
    const Reason = policy.Reason;
    try t.expectEqual(Reason.forwarding, decision(&.{ 0x9a82_0023, 0x9100_0460 }));
    try t.expectEqual(Reason.forwarding, decision(&.{ 0x9100_0401, 0x9a82_0023 }));
    try t.expectEqual(Reason.overwrite, decision(&.{ 0x9100_0403, 0x9a82_0023 }));
    try t.expectEqual(Reason.fallback, decision(&.{ 0x9a82_0023, 0x9100_0480 }));
    for ([_]u32{ 0xd51b_d040, 0xd53b_d040, 0xf940_0060, 0xf900_0060, 0xd400_0001, 0x1400_0001 }) |op| {
        try t.expectEqual(Reason.fallback, decision(&.{ 0x9a82_0023, op, 0x9100_0460 }));
    }
}

test "a64 jit optimizing compiler: direct pair keeps aliases and expressions with value pass" {
    const add = O.decode(0x9100_0420, 0).op(); // ADD X0,X1,#1
    const independent = O.decode(0x9100_0462, 4).op(); // ADD X2,X3,#1
    try t.expect(policy.independent(&.{ add, independent }));
    for ([_]u32{ 0x9100_0402, 0x8b00_0062, 0x9100_0460, 0x9100_0422, 0xf280_0022 }) |word| {
        const pair = [_]O.Op{ add, O.decode(word, 4).op() };
        try t.expectEqual(2, integer.window(&pair));
        try t.expect(!policy.independent(&pair));
    }
}

test "a64 jit optimizing compiler: thirteenth guard and followed exit preserve PC" {
    var seq = [_]O.Op{O.decode(0x9100_0401, 0).op()} ** (ir.limit + 1);
    seq[ir.limit - 1] = O.decode(0xd2f0_0000, 44).op();
    seq[ir.limit] = O.decode(0x3100_041f, 48).op();
    try t.expectEqual(ir.limit, integer.window(&seq));
    try t.expectEqual(policy.Reason.fallback, policy.choose(&seq, ir.limit));
    var branch = O.decode(0xb7f8_0080, 48); // TBNZ #63, +16
    const target = O.followTaken(&branch, .tbz_x, 52);
    seq[ir.limit] = branch.op();
    try t.expectEqual(policy.Reason.constant_guard, policy.choose(&seq, ir.limit));
    var b: ir.Block = .{};
    lift(&b, &seq);
    optimize(&b, false);
    try t.expectEqual(ir.limit + 1, b.count());
    try t.expectEqual(false, b.taken.?);
    try t.expectEqual(target, O.nextPc(seq[ir.limit], 48));
}

test "a64 jit optimizing compiler: selective encodings respect LEB boundaries and buffer limits" {
    if (!@import("kwemu_options").selective_ir) return error.SkipZigTest;
    const jc = @import("../../emu/jitcore.zig");
    const W = jc.W;
    const Emit = @import("../jit/emit.zig").Emit;
    const buf = try t.allocator.create([jc.buf_size]u8);
    defer t.allocator.destroy(buf);
    var e: Emit = .{ .buf = buf, .mem32 = false };
    e.k32(-64);
    e.k32(64);
    e.k64(63);
    e.k64(@bitCast(@as(i64, -65)));
    e.mem(W.i64_load, 3, 127);
    e.mem(W.i64_load, 3, 128);
    try t.expectEqualSlices(u8, &.{
        W.i32_const, 0x40, W.i32_const, 0xc0,       0,
        W.i64_const, 63,   W.i64_const, 0xbf,       0x7f,
        W.i64_load,  3,    127,         W.i64_load, 3,
        0x80,        1,
    }, buf[0..e.pos]);
    try t.expect(e.ok);

    e.pos = jc.buf_size - 2;
    e.mem(W.i64_load, 3, 0);
    try t.expect(!e.ok);
    try t.expectEqual(jc.buf_size, e.pos);
    try t.expectEqualSlices(u8, &.{ W.i64_load, 3 }, buf[jc.buf_size - 2 ..]);
}

test "a64 jit optimizing compiler: forward only an adjacent store to the same short local" {
    if (!@import("kwemu_options").selective_ir) return error.SkipZigTest;
    const jc = @import("../../emu/jitcore.zig");
    const W = jc.W;
    const Emit = @import("../jit/emit.zig").Emit;
    const buf = try t.allocator.create([jc.buf_size]u8);
    defer t.allocator.destroy(buf);
    var e: Emit = .{ .buf = buf, .mem32 = false };
    e.set(127);
    e.get(127);
    e.get(127);
    e.set(3);
    e.get(4);
    e.set(128);
    e.get(128);
    e.set(7);
    e.k64(7); // The immediate ends with the local number, but is not a set.
    e.get(7);
    try t.expectEqualSlices(u8, &.{
        W.local_tee, 127,  W.local_get, 127,
        W.local_set, 3,    W.local_get, 4,
        W.local_set, 0x80, 1,           W.local_get,
        0x80,        1,    W.local_set, 7,
        W.i64_const, 7,    W.local_get, 7,
    }, buf[0..e.pos]);
    try t.expect(e.ok);
}
