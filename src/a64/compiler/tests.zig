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
