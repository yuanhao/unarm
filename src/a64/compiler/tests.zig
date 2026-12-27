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

test "a64 jit optimizing compiler: masked counts, extracts and partial bit proofs" {
    const shift = [_]u32{
        0xd280_0421, // MOV X1,#33
        0x1ac1_2002, // LSL W2,W0,W1 (a shift by one)
        0x3600_0042, // TBZ W2,#0,+8
    };
    const w = plan(&shift);
    try t.expectEqual(ir.Kind.lsl, w.code[1].kind);
    try t.expectEqual(1, w.code[1].imm);
    try t.expectEqual(ir.zr, w.code[1].rhs);
    try t.expectEqual(true, w.taken.?);
    try t.expectEqual(policy.Reason.forwarding, decision(&shift));
    const varying = plan(&.{ shift[1], shift[2] });
    try t.expectEqual(null, varying.taken);
    const high = plan(&.{ shift[1], 0xb7f8_0042 }); // TBNZ X2,#63
    try t.expectEqual(false, high.taken.?);
    const rotate = plan(&.{0x93c1_4022}); // EXTR X2,X1,X1,#16
    try t.expectEqual(ir.Kind.ror, rotate.code[0].kind);
    try t.expectEqual(16, rotate.code[0].imm);
    const mixed = plan(&.{ 0x1280_0000, 0x5280_0001, 0x1380_0422 }); // EXTR W2,W1,W0,#1
    try t.expectEqual(ir.Kind.literal, mixed.code[2].kind);
    try t.expectEqual(0x7fff_ffff, mixed.code[2].imm);
    const cleared = plan(&.{ 0xd280_0000, 0xb378_1c20, 0x3600_0040 }); // zero, BFI X0,X1,#8,#8, TBZ #0
    try t.expect(!cleared.code[0].keep);
    try t.expectEqual(ir.Kind.ubfm, cleared.code[1].kind);
    try t.expectEqual(true, cleared.taken.?);
    const partial = plan(&.{ 0xf280_0020, 0xb378_1c20, 0xb500_0040 }); // MOVK X0,#1; BFI; CBNZ
    try t.expectEqual(true, partial.taken.?);
    try t.expectEqual(ir.Kind.bfm, partial.code[1].kind);
    try t.expectEqual(null, plan(&.{ 0xf280_0020, 0xb378_1c20, 0x3740_0040 }).taken); // bit 8 unknown
    try t.expectEqual(null, plan(&.{ 0xf280_0020, 0x8b02_0020, 0xb500_0040 }).taken); // X0 replaced
}

test "a64 jit optimizing compiler: three-source products and signed extensions" {
    // W0 = -1, X1 = 2, X2 = 3. Long products extend W0 before multiplying.
    for ([_]u32{ 0x1b01_0803, 0x1b01_8803, 0x9b21_0803, 0x9b21_8803, 0x9ba1_0803, 0x9ba1_8803 }, [_]u64{ 1, 5, 1, 5, 0x2_0000_0001, 0xffff_fffe_0000_0005 }) |word, expected| {
        const folded = plan(&.{ 0x1280_0000, 0xd280_0041, 0xd280_0062, word });
        try t.expectEqual(ir.Kind.literal, folded.code[3].kind);
        try t.expectEqual(expected, folded.code[3].imm);
    }
    const versions = plan(&.{
        0x9b01_0803, 0x9b01_0804, // MADD X3 and X4,X0,X1,X2
        0x9100_0421, 0x9b01_0805, // new factor X1, MADD X5
        0x9100_0442, 0x9b01_0806, // new accumulator X2, MADD X6
    });
    try t.expectEqual(ir.Kind.copy, versions.code[1].kind);
    try t.expectEqual(3, versions.code[1].lhs);
    try t.expectEqual(ir.Kind.madd, versions.code[3].kind);
    try t.expectEqual(ir.Kind.madd, versions.code[5].kind);
    const reduced = plan(&.{ 0x5280_0101, 0x9b01_7c02 }); // MUL X2,X0,8
    try t.expectEqual(ir.Kind.lsl, reduced.code[1].kind);
    try t.expectEqual(3, reduced.code[1].imm);
    const zero = plan(&.{ 0xd2c0_0021, 0x9ba1_0803 }); // X1 = 1<<32, UMADDL reads W1
    try t.expectEqual(ir.Kind.copy, zero.code[1].kind);
    try t.expectEqual(2, zero.code[1].lhs);
}

test "a64 jit optimizing compiler: logical flags restrict predicates but retain N and Z" {
    const tst = 0xea01_001f; // TST X0,X1
    for ([_]u32{ 2, 3, 6, 7, 8, 9 }, [_]bool{ false, true, false, true, false, true }) |cc, taken| {
        const pair = [_]u32{ tst, 0x5400_0040 | cc };
        try t.expectEqual(policy.Reason.predicate, decision(&pair));
        const b = plan(&pair);
        try t.expectEqual(ir.Flags.dynamic, b.code[0].flags);
        try t.expectEqual(taken, b.taken.?);
    }
    const csel = plan(&.{ tst, 0x9a81_2003, 0x5400_0040 }); // CSEL CS folds, B.EQ still reads Z
    try t.expectEqual(ir.Kind.copy, csel.code[1].kind);
    try t.expectEqual(1, csel.code[1].lhs);
    try t.expectEqual(null, csel.taken);
    const later = plan(&.{ tst, 0xeb02_001f, 0x5400_0042 }); // CMP X0,X2 replaces carry
    try t.expectEqual(null, later.taken);
    try t.expect(!later.code[0].keep);
}

test "a64 jit optimizing compiler: fused products, shifts and bit tests agree with runRef across side exits" {
    const std = @import("std");
    const jc = @import("../../emu/jitcore.zig");
    const machine = @import("../machine.zig");
    var ms = [_]machine.Machine{ try machine.Machine.init(t.allocator), try machine.Machine.init(t.allocator) };
    defer for (&ms) |*m| m.deinit();
    const base = 0x10000;
    var words: [1024]u32 = undefined;
    var prng = std.Random.DefaultPrng.init(0x9abc_d513_b02f_2cc1);
    const random = prng.random();
    for (0..64) |case| {
        const code = words[case * 16 ..][0..16];
        const sf: u32 = if (case & 1 != 0) 0x8000_0000 else 0;
        // X0 is the forwarded accumulator and the last multiplicand.
        // Omitting its tee silently reads the stale register value.
        code[0] = 0x9100_0420; // ADD X0,X1,#1
        code[1] = ([_]u32{ 0x1b00_0040 | sf, 0x9b20_0040, 0x9ba0_0040 })[case % 3] |
            (if (case & 2 != 0) @as(u32, 0x8000) else 0);
        code[2] = sf | 0x1ac7_2000 | (@as(u32, @intCast(case / 4 % 4)) << 10); // shift by W7/X7
        for (code[3..10]) |*slot| {
            const wide = random.boolean();
            const width: u32 = if (wide) 64 else 32;
            const flag: u32 = if (wide) 0x8000_0000 else 0;
            const n: u32 = @as(u32, random.int(u2)) << 5;
            const rm: u32 = @as(u32, random.int(u2)) << 16;
            const a: u32 = @as(u32, random.int(u2)) << 10;
            const d: u32 = random.int(u2);
            const shift = random.uintLessThan(u32, width) << 10;
            const sub: u32 = if (random.boolean()) 0x8000 else 0;
            slot.* = n | d | switch (random.int(u3)) {
                0 => flag | 0x1ac0_2000 | rm | a,
                1 => flag | 0x1380_0000 | (flag >> 9) | rm | shift,
                2 => flag | 0x3300_0000 | (flag >> 9) | (random.uintLessThan(u32, width) << 16) | shift,
                3 => flag | 0x1b00_0000 | rm | a | sub,
                4 => 0x9b20_0000 | (flag >> 8) | rm | a | sub,
                5 => flag | 0x5280_0000 | shift,
                6 => flag | 0x7200_0000 | (flag >> 9) | (shift % ((width - 1) << 10)),
                7 => flag | 0x1100_0000 | shift,
            };
        }
        code[10] = sf | 0x6a01_001f; // TST X0,X1 or W0,W1
        code[11] = switch (case / 16) {
            0 => 0x5400_0060 | @as(u32, @intCast(case)), // every B.cond
            1 => 0xb7f8_0060, // TBNZ X0,#63
            2 => sf | 0x3400_0060, // CBZ
            else => 0x3600_0060, // TBZ W0,#0
        };
        code[12] = 0x9a81_2004; // CSEL X4,X0,X1,CS
        code[13] = 0xf100_0485; // SUBS X5,X4,#1
        code[14] = 0x9a01_0006; // ADC observes flags along either edge
        code[15] = machine.svc0;
    }
    for (&ms) |*m| {
        m.code(base, &words);
        if (jc.enabled) m.cpu.priv.jit.threshold = 1;
    }
    for (0..64) |case| for ([_]u64{ 0, 31, 32, 63, 64, ir.full }) |count| {
        for (&ms) |*m| {
            m.regs = .{ .pc = base + case * 64, .nzcv = 0xf000_0000 };
            m.regs.x[7] = count;
        }
        for (0..4) |r| {
            const x = random.int(u64);
            for (&ms) |*m| m.regs.x[r] = x;
        }
        const initial = ms[0].regs;
        for ([_]u64{ 32, 2, 10, 11, 12, 13, 14, 15 }) |budget| {
            for (&ms) |*m| m.regs = initial;
            try t.expectEqual(ms[1].runRef(budget), ms[0].run(budget));
            try t.expectEqual(ms[1].cpu.icount, ms[0].cpu.icount);
            try t.expectEqual(ms[1].cpu.budget, ms[0].cpu.budget);
            try t.expectEqualSlices(u8, std.mem.asBytes(&ms[1].regs), std.mem.asBytes(&ms[0].regs));
        }
    };
    if (jc.enabled) {
        try t.expect(ms[0].cpu.priv.jit.entries >= 64);
        try t.expectEqual(0, ms[0].cpu.priv.jit.fails);
    }
}

test "a64 jit optimizing compiler: register modifiers are part of the value and the flags" {
    const b = plan(&.{
        0x8b02_0821, // ADD X1,X1,X2,LSL #2
        0x8b02_0823, // ADD X3,X1,X2,LSL #2
        0x8b02_0c24, // ADD X4,X1,X2,LSL #3
        0x8b02_0825, // ADD X5,X1,X2,LSL #2
        0xeb00_041f, // CMP X0,X0,LSL #1
        0x5400_0040, // B.EQ
    });
    try t.expectEqual(6, b.count());
    try t.expectEqual(ir.Kind.add, b.code[1].kind); // X1 redefined
    try t.expectEqual(ir.Kind.add, b.code[2].kind); // distinct shift
    try t.expectEqual(ir.Kind.copy, b.code[3].kind);
    try t.expectEqual(3, b.code[3].lhs);
    try t.expectEqual(null, b.taken);
    try t.expectEqual(ir.Flags.dynamic, b.code[4].flags);
    const overflow = plan(&.{ 0x12b0_0000, 0x5280_0041, 0x2b41_0402, 0x5400_0046 }); // W: INT_MAX + (2 >> 1)
    try t.expect(overflow.taken.?);
    try t.expectEqual(0b1001, overflow.code[2].nzcv);
    const carry = plan(&.{ 0x9280_0000, 0xd280_0041, 0xab21_0002, 0x5400_0042 }); // X: -1 + UXTB(2)
    try t.expect(carry.taken.?);
    try t.expectEqual(0b0010, carry.code[2].nzcv);
    const rotate = plan(&.{ 0xd280_0021, 0x4ae1_07e0 }); // EON W0,WZR,W1,ROR #1
    try t.expectEqual(0x7fff_ffff, rotate.code[1].imm);
    // Unknown carry or borrow from bit 0 can flip bit 1. Extrema of
    // the numeric result on their own would not prove any interior bit.
    for ([_]u32{ 0x9100_0400, 0xd100_0400 }) |op| {
        try t.expectEqual(null, plan(&.{ 0x9240_0020, op, 0x3608_0040 }).taken);
        try t.expect(plan(&.{ 0x9240_0020, op, 0x3610_0040 }).taken == (if (op == 0x9100_0400) @as(?bool, true) else null));
    }
}

test "a64 jit optimizing compiler: shifted and extended register code agrees with runRef" {
    const std = @import("std");
    const jc = @import("../../emu/jitcore.zig");
    const machine = @import("../machine.zig");
    var ms = [_]machine.Machine{ try machine.Machine.init(t.allocator), try machine.Machine.init(t.allocator) };
    defer for (&ms) |*m| m.deinit();
    const base = 0x10000;
    var words: [1024]u32 = undefined;
    for (0..64) |case| {
        const code = words[case * 16 ..][0..16];
        const k: u32 = @intCast(case);
        const sf = (k & 1) << 31;
        const extend = ((k >> 1) & 7) << 13 | (k % 5) << 10;
        const shift = (if (sf != 0) @as(u32, 63) else 31) << 10;
        const sub = (k & 16) << 26;
        code[0] = 0x9100_0423; // ADD X3,X1,#1
        code[1] = sf | sub | 0x0b22_0063 | extend; // ADD/SUB R3,R3,R2,extend
        code[2] = sf | 0x0b22_03ff | extend; // SP or WSP, not ZR
        code[3] = sf | 0x4ae2_0064 | shift; // EON R4,R3,R2,ROR
        code[4] = sf | 0x0a62_0084 | shift; // BIC R4,R4,R2,LSR
        code[5] = sf | 0x2aa2_0085 | shift; // ORN R5,R4,R2,ASR
        code[6] = sf | sub | 0x0b85_00a6 | shift; // ADD/SUB R6,R5,R5,ASR
        code[7] = 0xd280_0067; // MOV X7,#3
        code[8] = sf | sub | 0x0b02_0ce8; // ADD/SUB R8,R7,R2,LSL #3
        code[9] = if (k & 32 == 0) 0x3700_0048 else 0x3718_0048; // bit 0 fixed, bit 3 varies
        code[10] = 0x9100_04a5; // observable fallthrough
        code[11] = sf | (if (k & 32 == 0) sub | 0x2b22_00c9 | extend else 0x6a22_00c9 | shift);
        code[12] = 0x5400_0040 | (k & 15); // all B.cond predicates
        code[13] = 0x9a81_212a; // CSEL X10,X9,X1,CS
        code[14] = 0x9a01_012b; // ADC observes outgoing carry
        code[15] = machine.svc0;
    }
    for (&ms) |*m| {
        m.code(base, &words);
        if (jc.enabled) m.cpu.priv.jit.threshold = 1;
    }
    for (0..64) |case| for ([_]u64{ 0, 1, 0x80, 0x8000_8000, 0x8000_1000_8000_0001, ir.full }) |x| {
        for (&ms) |*m| {
            m.regs = .{ .pc = base + case * 64, .sp = 0xabcd_0000_1234_5678, .nzcv = 0xf000_0000 };
            m.regs.x[1] = ~x;
            m.regs.x[2] = x;
        }
        const initial = ms[0].regs;
        for ([_]u64{ 32, 2, 3, 9, 10, 11, 12, 13, 14 }) |budget| {
            for (&ms) |*m| m.regs = initial;
            try t.expectEqual(ms[1].runRef(budget), ms[0].run(budget));
            try t.expectEqual(ms[1].cpu.icount, ms[0].cpu.icount);
            try t.expectEqual(ms[1].cpu.budget, ms[0].cpu.budget);
            try t.expectEqualSlices(u8, std.mem.asBytes(&ms[1].regs), std.mem.asBytes(&ms[0].regs));
        }
    };
    if (jc.enabled) {
        try t.expect(ms[0].cpu.priv.jit.entries >= 64);
        try t.expectEqual(0, ms[0].cpu.priv.jit.fails);
    }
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
    const options = @import("kwemu_options");
    if (!options.selective_ir and !options.proven_ir) return error.SkipZigTest;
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
    const options = @import("kwemu_options");
    if (!options.selective_ir and !options.proven_ir and !options.compact_a64) return error.SkipZigTest;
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

test "a64 jit optimizing compiler: scalar packing and forwarding are function-local" {
    if (!@import("kwemu_options").proven_ir) return error.SkipZigTest;
    const jc = @import("../../emu/jitcore.zig");
    const W = jc.W;
    const jit = @import("../jit/emit.zig");
    const cm = @import("../jit/common.zig");
    const buf = try t.allocator.create([jc.buf_size]u8);
    defer t.allocator.destroy(buf);
    var e: jit.Emit = .{ .buf = buf, .mem32 = false, .simd = true, .v2 = true };
    const last = cm.l_vbase - 1;
    jit.locals(&e, true);
    const first = e.x.locals_at;
    const start = e.pos;
    e.get(jc.l_jl);
    e.set(last); // uses physical 4
    e.get(cm.l_npc); // logical 4 must get another local
    e.tee(cm.l_npc);
    e.set(last);
    e.get(last); // a real adjacent pair folds to tee 4
    e.set(cm.l_npc);
    jit.emitHelpers(&e);
    try t.expectEqualSlices(u8, &.{
        W.local_get, 3, W.local_set, 4, W.local_get, 5,
        W.local_tee, 5, W.local_tee, 4, W.local_set, 5,
    }, buf[start..e.pos]);
    try t.expectEqual(5, e.top);
    try t.expectEqual(e.pos, e.set_end);
    try t.expectEqual(0x82, buf[first]); // padded count of two i64s
    try t.expectEqual(0x80, buf[first + 6]);
    try t.expectEqual(0x80, buf[first + 12]);

    // Reuse the emitter for a second cluster. Its first use of logical
    // 4 now maps to physical 4, with no pending set from the first body.
    jit.locals(&e, true);
    try t.expectEqual(0, e.top);
    try t.expectEqual(0, e.set_end);
    e.get(cm.l_npc);
    jit.emitHelpers(&e);
    try t.expectEqual(4, e.top);
    try t.expectEqual(4, buf[e.pos - 1]);
    try t.expectEqual(0x81, buf[e.x.locals_at]);
    try t.expectEqual(0x82, buf[first]);
    try t.expect(e.ok);
}

test "a64 jit optimizing compiler: scalar packing stops before vectors and i32 scratch" {
    if (!@import("kwemu_options").proven_ir) return error.SkipZigTest;
    const jc = @import("../../emu/jitcore.zig");
    const jit = @import("../jit/emit.zig");
    const cm = @import("../jit/common.zig");
    const buf = try t.allocator.create([jc.buf_size]u8);
    defer t.allocator.destroy(buf);
    for ([_]bool{ false, true }) |simd| {
        var e: jit.Emit = .{ .buf = buf, .mem32 = false, .simd = simd };
        jit.locals(&e, false);
        const first = jc.l_jl + 1;
        const count = cm.l_vbase - first;
        for (0..count) |i| {
            e.get(cm.l_vbase - 1 - @as(u32, @intCast(i)));
            try t.expectEqual(first + i, buf[e.pos - 1]);
        }
        for (0..count) |i| {
            e.tee(first + @as(u32, @intCast(i)));
            try t.expectEqual(cm.l_vbase - 1 - i, buf[e.pos - 1]);
        }
        e.get(cm.l_vbase);
        try t.expectEqual(cm.l_vbase, buf[e.pos - 1]);
        const end = if (simd) cm.n_locals_simd else cm.n_locals;
        e.set(end - 1);
        e.get(end - 1);
        const low: u8 = @intCast((end - 1) & 127 | 128);
        try t.expectEqualSlices(u8, &.{ jc.W.local_set, low, 1, jc.W.local_get, low, 1 }, buf[e.pos - 6 .. e.pos]);
        jit.emitHelpers(&e);
        try t.expectEqual(end - 1, e.top);
        const at = e.x.locals_at;
        if (simd) {
            try t.expectEqual(0x80 | count, buf[at]);
            try t.expectEqual(0x80 | (cm.l_w - cm.l_vbase), buf[at + 6]);
            try t.expectEqual(0x80 | cm.n_w, buf[at + 12]);
        } else {
            try t.expectEqual(end - first, @as(u32, buf[at] & 127) | (@as(u32, buf[at + 1] & 127) << 7));
        }
        try t.expect(e.ok);
    }
}

test "a64 jit optimizing compiler: direct baseline has a closed register-only domain" {
    const baseline = @import("baseline.zig");
    var seq = [_]O.Op{ .{ .h = .mov, .a = 1, .b = 2 }, .{ .h = .add_i }, .{ .h = .cbz } };
    try t.expect(baseline.eligible(&seq));
    for ([_]O.H{ .ldr64_i, .str64_i, .cbz_x, .b_f, .generic, .adds_i }) |op| {
        seq[1].h = op;
        try t.expect(!baseline.eligible(&seq));
    }
    seq[1].h = .adds_rr;
    seq[2].h = .bcond;
    try t.expect(baseline.eligible(&seq));
    seq[0].b = O.tpidr_slot;
    try t.expect(!baseline.eligible(&seq));
}

test "a64 jit optimizing compiler: direct loops agree with reference at every budget boundary" {
    const std = @import("std");
    const jc = @import("../../emu/jitcore.zig");
    const machine = @import("../machine.zig");
    const baseline = @import("baseline.zig");
    var ms = [_]machine.Machine{ try machine.Machine.init(t.allocator), try machine.Machine.init(t.allocator) };
    defer for (&ms) |*m| m.deinit();
    const base = 0x10000;
    const cases = [_][8]u32{
        // Add both inputs from the forwarded result. CBZ reads W3 only.
        .{ 0x9100_0400, 0x8b00_0001, 0x2a01_03e2, 0x1100_0442, 0xcb02_0020, 0x5100_0463, 0x35ff_ff43, machine.svc0 },
        // W and X logical immediates, MOVZ and flag-producing SUBS.
        .{ 0xd280_00a2, 0x9240_1c41, 0xb240_0021, 0x5200_0020, 0x0b00_0000, 0xf100_0463, 0x54ff_ff41, machine.svc0 },
        // SP as a source and destination, W wrapping, XZR, and a bit test.
        .{ 0x9100_43ff, 0x9100_03e0, 0xd100_43ff, 0x4b00_03e1, 0xd503_201f, 0xd100_0463, 0x3707_ff43, machine.svc0 },
    };
    for (&ms) |*m| {
        m.code(base, @as(*const [8 * cases.len]u32, @ptrCast(&cases)));
        if (jc.enabled) m.cpu.priv.jit.threshold = 1;
    }
    const before = baseline.test_emissions;
    for (cases, 0..) |words, i| {
        var items: [7]O.Op = undefined;
        for (&items, 0..) |*o, j| o.* = O.decode(words[j], base + i * 32 + j * 4).op();
        try t.expect(baseline.eligible(&items));
        for ([_]u64{ 1, 2, 3, 0xffff_ffff_0000_0002 }) |n| {
            for (1..33) |budget| {
                for (&ms) |*m| {
                    m.regs = .{ .pc = base + 32 * i, .nzcv = 0xf000_0000 };
                    m.regs.x[0] = 0x7fff_ffff_ffff_ffff;
                    m.regs.x[3] = n;
                }
                try t.expectEqual(ms[1].runRef(budget), ms[0].run(budget));
                try t.expectEqual(ms[1].cpu.icount, ms[0].cpu.icount);
                try t.expectEqual(ms[1].cpu.budget, ms[0].cpu.budget);
                try t.expectEqualSlices(u8, std.mem.asBytes(&ms[1].regs), std.mem.asBytes(&ms[0].regs));
            }
        }
    }
    if (jc.enabled and @import("kwemu_options").baseline) {
        try t.expect(baseline.test_emissions >= before + cases.len);
        try t.expect(ms[0].cpu.priv.jit.entries >= cases.len);
        try t.expectEqual(0, ms[0].cpu.priv.jit.fails);
    } else try t.expectEqual(before, baseline.test_emissions);
}

test "a64 jit optimizing compiler: warmup admission backs off under cache and exit pressure" {
    const feedback = @import("adaptive.zig");
    const normal = 131072;
    try t.expectEqual(8192, feedback.admission(normal, 6, 0, 0, 0, 0));
    try t.expectEqual(16384, feedback.admission(2 * normal, 6, 0, 0, 0, 0));
    try t.expectEqual(16384, feedback.admission(normal, 7, 0, 0, 0, 0));
    try t.expectEqual(32768, feedback.admission(normal, 13, 0, 0, 0, 0));
    try t.expectEqual(normal, feedback.admission(normal, 6, 32, 9, 0, 0));
    try t.expectEqual(normal, feedback.admission(normal, 6, 31, 4, 64, 33));
    try t.expectEqual(8192, feedback.admission(normal, 6, 32, 8, 64, 32));
}

test "a64 jit optimizing compiler: new loops see host feedback without disturbing decoded tags" {
    const jc = @import("../../emu/jitcore.zig");
    if (!jc.enabled) return error.SkipZigTest;
    const mach = @import("../machine.zig");
    const tier = @import("../tier.zig");
    const feedback = @import("adaptive.zig");
    const plan_tags = @import("../plan.zig");
    var m = try mach.Machine.init(t.allocator);
    defer m.deinit();
    const st = &m.cpu.priv.jit;
    const base = 0x10000;
    m.code(base, &.{ 0x9100_0400, 0x9100_0400, 0xd100_0421, 0xb5ff_ffa1, mach.svc0 });
    st.caps &= ~jc.cap_eager;
    st.threshold = 131072;
    const b = try m.cpu.lookupIn(tier.Blocks, base);
    const items = m.cpu.opArena(O.Op)[m.cpu.opIndex(b.op)..][0..b.n];
    try t.expectEqual(4, items.len);
    const first = items[0].h;
    try t.expectEqual(st.threshold, b.jx.st);
    b.jx.st -= 8191;
    feedback.observe(st, b, items, plan_tags.canonical);
    try t.expectEqual(st.threshold - 8191, b.jx.st);
    b.jx.st -= 1;
    feedback.observe(st, b, items, plan_tags.canonical);
    try t.expectEqual(1, b.jx.st);
    try t.expectEqual(8192, feedback.budget(st, b, items, plan_tags.canonical));
    try t.expectEqual(first, items[0].h);
    var copy = items[0..4].*;
    copy[3].imm += 4;
    try t.expectEqual(st.threshold, feedback.budget(st, b, &copy, plan_tags.canonical));
    copy[3].imm -= 4;
    copy[1].h = .ldr64_i;
    try t.expectEqual(st.threshold, feedback.budget(st, b, &copy, plan_tags.canonical));
    st.caps |= jc.cap_eager;
    try t.expectEqual(st.threshold, feedback.budget(st, b, items, plan_tags.canonical));
    st.threshold = jc.never;
    try t.expectEqual(jc.never, feedback.budget(st, b, items, plan_tags.canonical));
}
