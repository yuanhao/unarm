// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
//! Unit tests of the A64 JIT core (emit.zig, the JIT parts of tier.zig and
//! jitcore.zig as A64 uses it): hand-backs resume at op k with XZR = 0,
//! compiled self-loops keep the budget exact and poll *irq_pending and the
//! code epoch at their back edges, regions across pages, a flush asked for
//! during a compile. Each test also runs natively (the tier alone) where it
//! does not depend on compiled code. The per-kind tests are in the family
//! files (kindtest.zig), the block fuzz in tier_tests.zig.

const std = @import("std");
const t = std.testing;
const c = @import("../common.zig");
const kwemu = @import("../../emu/kwemu.zig");
const jc = @import("../../emu/jitcore.zig");
const mach = @import("../machine.zig");
const tier = @import("../tier.zig");
const Machine = mach.Machine;
const Cpu = kwemu.Cpu;

/// The JIT host calls `kwemu_test_compile_hook` (tests_a64_wasm.zig) after
/// every compile, inside kwemu's compile window: what "another CPU" does
/// then.
pub const Hook = struct {
    /// Set this word to 1 (an interrupt raised during the compile).
    irq: ?*u32 = null,
    /// Ask this CPU for a full flush during every `flush_every`-th compile
    /// (0: never), as a CPU flushing TLBs would (jitcore.zig, windowClose).
    cpu: ?*Cpu = null,
    flush_every: u32 = 0,
    compiles: u32 = 0,
    flushes: u32 = 0,
    /// Called after every compile (after the above), with the compile's
    /// number (1, 2, ...): a family test's own stand-in for another CPU.
    call: ?*const fn (n: u32) void = null,
};
pub var hook: Hook = .{};

pub fn compileHook() void {
    hook.compiles += 1;
    if (hook.irq) |p| p.* = 1;
    if (hook.cpu) |cpu| {
        if (hook.flush_every != 0 and hook.compiles % hook.flush_every == 0) {
            // Another CPU sees the window open and asks instead of waiting.
            if (@atomicLoad(u32, &cpu.jit_busy, .seq_cst) == 1) {
                @atomicStore(u32, &cpu.flush_all, 1, .seq_cst);
                hook.flushes += 1;
            }
        }
    }
    if (hook.call) |f| f(hook.compiles);
}

const movz_x0_1: u32 = 0xd280_0020;
const movz_x0_7: u32 = 0xd280_00e0;
const movz_x1_5: u32 = 0xd280_00a1;
const movz_x2_3: u32 = 0xd280_0062;
const add_x4_x1_xzr: u32 = 0x8b1f_0024; // add x4, x1, xzr (shifted register): reads slot 32
const svc = mach.svc0;

fn b(from: u64, to: u64) u32 {
    return 0x1400_0000 | (@as(u32, @truncate((to -% from) >> 2)) & 0x3ff_ffff);
}

fn jitStats(m: *Machine) if (jc.enabled) *jc.State else void {
    if (jc.enabled) return &m.cpu.priv.jit;
}

test "a64 jit: a hand-back resumes at op k of the same decode with XZR = 0" {
    var m = try Machine.init(t.allocator);
    defer m.deinit();
    // movi, movi (compiled), a load missing the data TLB (handed back),
    // add_rr reading XZR (run by the ops after it), svc.
    const ldr_x6_x5: u32 = 0xf940_00a6; // ldr x6, [x5]
    m.mapData(0x40000, 1);
    m.regs.x[5] = 0x40000;
    m.regs.x[6] = 9;
    m.code(0x10000, &.{ movz_x0_1, movz_x1_5, ldr_x6_x5, add_x4_x1_xzr, svc });
    try t.expectEqual(@as(u32, mach.EV_SYSCALL), m.run(100));
    try t.expectEqual(@as(u64, 5), m.regs.x[4]);
    try t.expectEqual(@as(u64, 1), m.regs.x[0]);
    try t.expectEqual(@as(u64, 0), m.regs.x[6]);
    try t.expectEqual(@as(u64, 0x10014), m.regs.pc);
    try t.expectEqual(@as(u64, 5), m.cpu.icount);
    if (jc.enabled) {
        const st = jitStats(&m);
        try t.expect(st.compiles >= 1);
        try t.expect(st.handbacks >= 1);
    }
}

test "a64 jit: fused multiply-add flushes subnormal inputs and sets IDC" {
    const scale: u64 = @bitCast(@as(f64, 0x1p1000));
    const unflushed: u64 = @bitCast(@as(f64, 0x1p-74));
    const one: u128 = @as(u64, @bitCast(@as(f64, 1)));
    const cases = [_]struct { word: u32, result: u64 }{
        .{ .word = 0x1f42_0c20, .result = unflushed }, // fmadd d0, d1, d2, d3
        .{ .word = 0x4e62_cc20, .result = unflushed }, // fmla v0.2d, v1.2d, v2.2d
        .{ .word = 0x4fc2_5020, .result = unflushed | (1 << 63) }, // fmls v0.2d, v1.2d, v2.d[0]
    };
    for (cases) |case| {
        for ([_]u32{ 0, c.FPCR_FZ }) |fpcr| {
            var m = try Machine.init(t.allocator);
            defer m.deinit();
            m.code(0x10000, &.{ case.word, svc });
            m.regs.fpcr = fpcr;
            m.regs.fpsr = c.FPSR_IXC;
            m.regs.v[1] = (one << 64) | 1;
            m.regs.v[2] = (one << 64) | scale;
            try t.expectEqual(@as(u32, mach.EV_SYSCALL), m.run(100));
            const result = if (fpcr != 0) 0 else case.result;
            try t.expectEqual(result, @as(u64, @truncate(m.regs.v[0])));
            try t.expectEqual(c.FPSR_IXC | (if (fpcr != 0) c.FPSR_IDC else 0), m.regs.fpsr);
            if (jc.enabled) try t.expect(jitStats(&m).compiles >= 1);
        }
    }
}

test "a64 jit: double FMLA and FMLS fuse with IXC set without host FMA" {
    // Cancellation leaves an in-range, non-power-of-two product error.
    // Separate multiply and add rounds that error away.
    const unit = 0x1p-28;
    const a: f64 = 1 + 3 * unit;
    const b0: f64 = 1 + 5 * unit;
    const b1: f64 = 1 + 7 * unit;
    const cases = [_]struct { word: u32, subtract: bool, lanes: [2]usize }{
        .{ .word = 0x4e62_cc20, .subtract = false, .lanes = .{ 0, 1 } }, // fmla v0.2d, v1.2d, v2.2d
        .{ .word = 0x4ee2_cc20, .subtract = true, .lanes = .{ 0, 1 } }, // fmls v0.2d, v1.2d, v2.2d
        .{ .word = 0x4fc2_1820, .subtract = false, .lanes = .{ 1, 1 } }, // fmla v0.2d, v1.2d, v2.d[1]
        .{ .word = 0x4fc2_5020, .subtract = true, .lanes = .{ 0, 0 } }, // fmls v0.2d, v1.2d, v2.d[0]
    };
    for (cases) |case| {
        var m = try Machine.init(t.allocator);
        defer m.deinit();
        m.code(0x10000, &.{ case.word, svc });
        m.regs.fpsr = c.FPSR_IXC;
        m.regs.v[1] = @bitCast([2]f64{ a, a });
        m.regs.v[2] = @bitCast([2]f64{ b0, b1 });
        const sign: f64 = if (case.subtract) -1 else 1;
        const rounded = [2]f64{ 1 + 8 * unit, 1 + 10 * unit };
        const residue = [2]f64{ 15 * unit * unit, 21 * unit * unit };
        m.regs.v[0] = @bitCast([2]f64{ -sign * rounded[case.lanes[0]], -sign * rounded[case.lanes[1]] });
        try t.expectEqual(@as(u32, mach.EV_SYSCALL), m.run(100));
        try t.expectEqual([2]f64{ sign * residue[case.lanes[0]], sign * residue[case.lanes[1]] }, @as([2]f64, @bitCast(m.regs.v[0])));
        try t.expectEqual(c.FPSR_IXC, m.regs.fpsr);
        if (jc.enabled) try t.expect(jitStats(&m).compiles >= 1);
        if (jc.enabled and kwemu.stats_on and jc.simd_ok and !jc.fma_ok) {
            const generic = &m.cpu.priv.stats.jit.gen_words;
            for (0..kwemu.gen_words_n) |entry| {
                const key = @as(u64, case.word & 0xffff_fc00) | (1 << 32);
                if (generic[3 * entry] == key) try t.expectEqual(@as(u64, 0), generic[3 * entry + 1]);
            }
        }
    }
}

test "a64 jit: vector FADDP preserves pair order and clears inactive lanes" {
    const cases = [_]struct { word: u32, n: u128, m: u128, result: u128 }{
        .{ // faddp v1.2s, v1.2s, v2.2s, with a subnormal and NaN in inactive lanes
            .word = 0x2e22_d421,
            .n = @bitCast([4]u32{ 0x3f80_0000, 0x4000_0000, 1, 0x7f80_0001 }),
            .m = @bitCast([4]f32{ 10, 20, 30, 40 }),
            .result = @bitCast([4]f32{ 3, 30, 0, 0 }),
        },
        .{ // faddp v2.4s, v1.4s, v2.4s
            .word = 0x6e22_d422,
            .n = @bitCast([4]f32{ 1, 2, 3, 4 }),
            .m = @bitCast([4]f32{ 10, 20, 30, 40 }),
            .result = @bitCast([4]f32{ 3, 7, 30, 70 }),
        },
        .{ // faddp v0.2d, v1.2d, v2.2d
            .word = 0x6e62_d420,
            .n = @bitCast([2]f64{ 1, 2 }),
            .m = @bitCast([2]f64{ 10, 20 }),
            .result = @bitCast([2]f64{ 3, 30 }),
        },
    };
    for (cases) |case| {
        var m = try Machine.init(t.allocator);
        defer m.deinit();
        m.code(0x10000, &.{ case.word, svc });
        m.regs.v[1] = case.n;
        m.regs.v[2] = case.m;
        m.regs.fpcr = c.FPCR_FZ;
        m.regs.fpsr = c.FPSR_IXC;
        try t.expectEqual(@as(u32, mach.EV_SYSCALL), m.run(100));
        try t.expectEqual(case.result, m.regs.v[case.word & 31]);
        try t.expectEqual(c.FPSR_IXC, m.regs.fpsr);
        if (jc.enabled) try t.expect(jitStats(&m).compiles >= 1);
        if (jc.enabled and jc.simd_ok and kwemu.stats_on) {
            const key = @as(u64, case.word & 0xffff_fc00) | (1 << 32);
            const generic = &m.cpu.priv.stats.jit.gen_words;
            for (0..kwemu.gen_words_n) |entry| {
                if (generic[3 * entry] == key) try t.expectEqual(@as(u64, 0), generic[3 * entry + 1]);
            }
        }
    }
}

test "a64 jit: vector FADDP respects flush-to-zero and rounding flags" {
    const cases = [_]struct { fpcr: u32, tiny: u32, result: u32, flags: u32 }{
        .{ .fpcr = c.FPCR_FZ, .tiny = 1, .result = 0x3f80_0000, .flags = c.FPSR_IDC },
        .{ .fpcr = 0, .tiny = 0x3300_0000, .result = 0x3f80_0000, .flags = c.FPSR_IXC },
        .{ .fpcr = 1 << c.FPCR_RMODE_SHIFT, .tiny = 0x3300_0000, .result = 0x3f80_0001, .flags = c.FPSR_IXC },
    };
    for (cases) |case| {
        var m = try Machine.init(t.allocator);
        defer m.deinit();
        m.code(0x10000, &.{ 0x6e22_d422, svc }); // faddp v2.4s, v1.4s, v2.4s
        m.regs.fpcr = case.fpcr;
        m.regs.fpsr = if (case.fpcr == c.FPCR_FZ) c.FPSR_IXC else 0;
        const want_flags = m.regs.fpsr | case.flags;
        m.regs.v[1] = @bitCast([4]u32{ 0x3f80_0000, case.tiny, 0x8000_0000, 0x8000_0000 });
        m.regs.v[2] = @bitCast([4]f32{ 10, 20, 30, 40 });
        try t.expectEqual(@as(u32, mach.EV_SYSCALL), m.run(100));
        const want = [4]u32{ case.result, 0x8000_0000, @bitCast(@as(f32, 30)), @bitCast(@as(f32, 70)) };
        try t.expectEqual(want, @as([4]u32, @bitCast(m.regs.v[2])));
        try t.expectEqual(want_flags, m.regs.fpsr);
    }
}

test "a64 jit: FCVTA preserves ties, saturation and exception flags" {
    for ([_]u32{ 0x3eff_ffff, 0x3f00_0000, 0xbf00_0000, 0xc020_0000, 0x4020_0000, 0x4eff_ffff, 0x4f00_0000, 0x4f80_0000, 0x7f80_0001, 1 }) |bits| {
        for ([_]u32{ 0x1e24_0020, 0x1e25_0020 }) |word| { // FCVTAS/U W0, S1
            var m = try Machine.init(t.allocator);
            defer m.deinit();
            m.code(0x10000, &.{ word, svc });
            m.regs.v[1] = bits;
            m.regs.fpcr = c.FPCR_FZ | (2 << c.FPCR_RMODE_SHIFT);
            const saved = m.regs;
            try t.expectEqual(@as(u32, mach.EV_SYSCALL), m.runRef(100));
            const expected = m.regs;
            m.regs = saved;
            try t.expectEqual(@as(u32, mach.EV_SYSCALL), m.run(100));
            try t.expectEqual(expected.x[0], m.regs.x[0]);
            try t.expectEqual(expected.fpsr, m.regs.fpsr);
        }
    }
}

test "a64 jit: conditional FP compare only signals on the taken arm" {
    for ([_]u32{ 0, c.Z }) |initial| {
        var m = try Machine.init(t.allocator);
        defer m.deinit();
        m.code(0x10000, &.{ 0x1e22_0435, svc }); // FCCMPE S1, S2, #5, EQ
        m.regs.v[1] = 0x7fc0_0001;
        m.regs.nzcv = initial;
        try t.expectEqual(@as(u32, mach.EV_SYSCALL), m.run(100));
        try t.expectEqual(if (initial == 0) @as(u32, 5 << 28) else c.C | c.V, m.regs.nzcv);
        try t.expectEqual(if (initial == 0) @as(u32, 0) else c.FPSR_IOC, m.regs.fpsr);
    }
}

test "a64 jit: exact widened integers and power-of-two scaling leave IXC clear" {
    var m = try Machine.init(t.allocator);
    defer m.deinit();
    const words = [_]u32{ 0x4e21_d821, 0x4e22_cc20 }; // SCVTF V1.4S,V1.4S; FMLA V0.4S,V1.4S,V2.4S
    m.code(0x10000, &.{ words[0], words[1], svc });
    m.regs.v[1] = @bitCast([4]i32{ -32768, 0, 32767, 1 << 24 });
    m.regs.v[2] = @bitCast([4]f32{ 1, -1, 2, 0.5 });
    m.regs.fpcr = c.FPCR_FZ;
    try t.expectEqual(@as(u32, mach.EV_SYSCALL), m.run(100));
    try t.expectEqual([4]f32{ -32768, 0, 65534, 1 << 23 }, @as([4]f32, @bitCast(m.regs.v[0])));
    try t.expectEqual(@as(u32, 0), m.regs.fpsr);
    if (jc.enabled and jc.fma_ok and kwemu.stats_on) {
        const generic = &m.cpu.priv.stats.jit.gen_words;
        for (words) |word| {
            const key = @as(u64, word & 0xffff_fc00) | (1 << 32);
            for (0..kwemu.gen_words_n) |entry| {
                if (generic[3 * entry] == key) try t.expectEqual(@as(u64, 0), generic[3 * entry + 1]);
            }
        }
    }
}

test "a64 jit: adjacent vector adds and multiply-adds match per-instruction rounding" {
    var m = try Machine.init(t.allocator);
    defer m.deinit();
    m.code(0x10000, &.{
        0x4e22_d423, // FADD V3.4S,V1.4S,V2.4S
        0x6e23_d463, // FADDP V3.4S,V3.4S,V3.4S
        0x4e22_cc23, // FMLA V3.4S,V1.4S,V2.4S
        0x4e22_cc63, // FMLA V3.4S,V3.4S,V2.4S (uses an intermediate as a factor)
        svc,
    });
    const initial = m.regs;
    for ([_][4]u32{
        .{ 0x2f80_0000, 0x4f7f_ffff, 0x8000_0000, 0x3f80_0001 },
        .{ 0xaf80_0001, 0xaf80_0000, 0x3f7f_ffff, 0x8000_0000 },
        .{ 0x2f7f_ffff, 0x4f80_0000, 1, 0x8000_0001 },
        .{ 0x7f80_0001, 0x7f80_0000, 0xff7f_ffff, 0x7fc0_0001 },
    }) |lanes| {
        for ([_]u32{ 0, c.FPCR_FZ, c.FPCR_FZ | (1 << c.FPCR_RMODE_SHIFT) }) |fpcr| {
            for ([_]u32{ 0, c.FPSR_IXC }) |fpsr| {
                m.regs = initial;
                m.regs.v[1] = @bitCast(lanes);
                m.regs.v[2] = @bitCast([4]u32{ 0xaf80_0000, 0x2f80_0000, 0xbf7f_ffff, 0x8000_0000 });
                m.regs.fpcr = fpcr;
                m.regs.fpsr = fpsr;
                const saved = m.regs;
                try t.expectEqual(@as(u32, mach.EV_SYSCALL), m.runRef(100));
                const expected = m.regs;
                m.regs = saved;
                try t.expectEqual(@as(u32, mach.EV_SYSCALL), m.run(100));
                try t.expectEqual(expected.v, m.regs.v);
                try t.expectEqual(expected.fpsr, m.regs.fpsr);
            }
        }
    }
}

test "a64 jit: mixed-precision min/max retains exact register widths and FPSR" {
    var m = try Machine.init(t.allocator);
    defer m.deinit();
    m.code(0x10000, &.{
        0x1e22_c042, // FCVT D2,S2
        0x1e22_c108, // FCVT D8,S8
        0x1e68_7808, // FMINNM D8,D0,D8
        0x1e62_6800, // FMAXNM D0,D0,D2
        0x1e62_4108, // FCVT S8,D8
        0x1e62_4002, // FCVT S2,D0 (D0 is also observable)
        svc,
    });
    const initial = m.regs;
    for ([_]u64{ 0, 1 << 63, 0xc021_0000_0000_0000, 0x3ff0_0000_0000_0001, 1, 0x7ff0_0000_0000_0000, 0x7ff0_0000_0000_0001 }) |d0| {
        for ([_]u32{ 0, 0x8000_0000, 0x4280_0042, 1, 0x7f80_0001 }) |single| {
            for ([_]u32{ 0, c.FPCR_FZ | c.FPCR_DN, 1 << c.FPCR_RMODE_SHIFT }) |fpcr| {
                m.regs = initial;
                m.regs.v[0] = d0;
                m.regs.v[2] = single;
                m.regs.v[8] = single ^ 0x8000_0000;
                m.regs.fpcr = fpcr;
                m.regs.fpsr = c.FPSR_DZC;
                const saved = m.regs;
                try t.expectEqual(@as(u32, mach.EV_SYSCALL), m.runRef(100));
                const expected = m.regs;
                m.regs = saved;
                try t.expectEqual(@as(u32, mach.EV_SYSCALL), m.run(100));
                try t.expectEqual(expected.v, m.regs.v);
                try t.expectEqual(expected.fpsr, m.regs.fpsr);
            }
        }
    }
}

test "a64 jit: exact FADDP cancellation with IXC clear ignores inactive lanes" {
    var m = try Machine.init(t.allocator);
    defer m.deinit();
    m.code(0x10000, &.{ 0x2e22_d423, svc }); // FADDP V3.2S,V1.2S,V2.2S
    m.regs.fpcr = c.FPCR_FZ;
    m.regs.v[1] = @bitCast([4]u32{ 0xbf80_0000, 0x3f80_0000, 0x7f80_0001, 1 });
    m.regs.v[2] = @bitCast([4]u32{ 0x8000_0000, 0x8000_0000, 1, 0x7f80_0001 });
    try t.expectEqual(@as(u32, mach.EV_SYSCALL), m.run(100));
    try t.expectEqual([4]u32{ 0, 0x8000_0000, 0, 0 }, @as([4]u32, @bitCast(m.regs.v[3])));
    try t.expectEqual(@as(u32, 0), m.regs.fpsr);
}

test "a64 jit: grouped zero products preserve signs and exceptional factors" {
    var m = try Machine.init(t.allocator);
    defer m.deinit();
    m.code(0x10000, &.{
        0x4e22_cc23, // FMLA V3.4S,V1.4S,V2.4S
        0x4ea2_cc24, // FMLS V4.4S,V1.4S,V2.4S
        0x6e24_d465, // FADDP V5.4S,V3.4S,V4.4S
        svc,
    });
    const initial = m.regs;
    for ([_]u32{ 0x3f40_0000, 0xbf40_0000, 1, 0x7f80_0000, 0x7f80_0001 }) |factor| {
        m.regs = initial;
        m.regs.fpcr = c.FPCR_FZ;
        m.regs.v[1] = @bitCast([4]u32{ 0, 0x8000_0000, 0x8000_0000, 0 });
        m.regs.v[2] = @bitCast([_]u32{factor} ** 4);
        m.regs.v[3] = m.regs.v[1];
        const saved = m.regs;
        try t.expectEqual(@as(u32, mach.EV_SYSCALL), m.runRef(100));
        const expected = m.regs;
        m.regs = saved;
        try t.expectEqual(@as(u32, mach.EV_SYSCALL), m.run(100));
        try t.expectEqual(expected.v, m.regs.v);
        try t.expectEqual(expected.fpsr, m.regs.fpsr);
    }
}

/// movz x0, #7; b . - 4: a self-loop of two instructions at 0x10000.
fn selfLoop(m: *Machine) void {
    m.code(0x10000, &.{ movz_x0_7, b(0x10004, 0x10000) });
}

test "a64 jit: a compiled self-loop retires exactly its budget" {
    for ([_]u64{ 1, 2, 3, 999, 1000, 1001 }) |budget| {
        var m = try Machine.init(t.allocator);
        defer m.deinit();
        selfLoop(&m);
        try t.expectEqual(@as(u32, mach.EV_BUDGET), m.run(budget));
        try t.expectEqual(budget, m.cpu.icount);
        try t.expectEqual(@as(u64, if (budget % 2 == 0) 0x10000 else 0x10004), m.regs.pc);
        try t.expectEqual(@as(u64, 7), m.regs.x[0]);
        if (jc.enabled and budget >= 1000) try t.expect(jitStats(&m).entries <= 2);
    }
}

test "a64 jit: a compiled self-loop polls *irq_pending at its back edge" {
    if (!jc.enabled) return error.SkipZigTest;
    var m = try Machine.init(t.allocator);
    defer m.deinit();
    var irq: u32 = 0;
    m.cpu.irq_pending = &irq;
    selfLoop(&m);
    hook = .{ .irq = &irq };
    defer hook = .{};
    // The interrupt is raised during the compile: the first pass runs, the
    // back edge sees it.
    try t.expectEqual(@as(u32, mach.EV_INTERRUPT), m.run(100_000));
    try t.expectEqual(@as(u64, 2), m.cpu.icount);
    try t.expectEqual(@as(u64, 0x10000), m.regs.pc);
}

test "a64 jit: a compiled self-loop polls the code epoch at its back edge" {
    if (!jc.enabled) return error.SkipZigTest;
    for ([_]bool{ false, true }) |changed| {
        var m = try Machine.init(t.allocator);
        defer m.deinit();
        selfLoop(&m);
        // A stand-in for the global epoch that another CPU bumped: compiled
        // code reads it through epoch_ptr; `run` reads the real one (which
        // did not change), so each stop resumes at the next lookup.
        var fake: u64 = m.cpu.priv.a64.seen_epoch +% @intFromBool(changed);
        m.cpu.priv.a64.epoch_ptr = @intFromPtr(&fake);
        try t.expectEqual(@as(u32, mach.EV_BUDGET), m.run(1000));
        try t.expectEqual(@as(u64, 1000), m.cpu.icount);
        try t.expectEqual(@as(u64, 0x10000), m.regs.pc);
        const entries = jitStats(&m).entries;
        if (changed) try t.expect(entries >= 450) else try t.expectEqual(@as(u64, 1), entries);
    }
}

test "a64 jit: two blocks on two pages that branch to each other form a region" {
    // Every budget from 1 to 40 stops at some member boundary or inside a
    // member (single-stepped); registers start nonzero, so a member's
    // registers written back without having been loaded would show.
    var budgets: [44]u64 = undefined;
    for (0..40) |i| budgets[i] = i + 1;
    budgets[40..].* = .{ 1000, 9999, 10000, 10001 };
    // Without chaining and with it where the host offers it (`chainOut`
    // counts the exits, and sends the one that grows the region to `run`).
    for ([_]bool{ false, true }) |chain| for (budgets) |budget| {
        var ms: [2]Machine = .{ try Machine.init(t.allocator), try Machine.init(t.allocator) };
        defer for (&ms) |*m| m.deinit();
        for (&ms) |*m| {
            m.code(0x20000, &.{ movz_x1_5, b(0x20004, 0x10000) });
            m.code(0x10000, &.{ movz_x0_1, movz_x2_3, b(0x10008, 0x20000) });
            for (0..3) |k| m.regs.x[k] = 0x1111 * (k + 7);
            if (jc.enabled) {
                m.cpu.priv.jit.grow_threshold = 1;
                m.cpu.priv.jit.chain = chain and m.cpu.priv.jit.chain;
            }
        }
        const kt = ms[0].run(budget);
        const kr = ms[1].runRef(budget);
        try t.expectEqual(kr, kt);
        try t.expectEqual(ms[1].cpu.icount, ms[0].cpu.icount);
        try t.expect(std.mem.eql(u8, std.mem.asBytes(&ms[0].regs), std.mem.asBytes(&ms[1].regs)));
        if (jc.enabled and budget >= 1000) {
            const st = jitStats(&ms[0]);
            // The first region grew along its exit to the other page.
            try t.expect(st.exit_grows >= 1);
            try t.expect(st.entries < 100);
        }
    };
}

test "a64 jit: a flush asked for during a compile looks the block up again" {
    if (!jc.enabled) return error.SkipZigTest;
    var m = try Machine.init(t.allocator);
    defer m.deinit();
    m.code(0x10000, &.{ movz_x0_1, movz_x1_5, svc });
    hook = .{ .cpu = m.cpu, .flush_every = 1 };
    defer hook = .{};
    try t.expectEqual(@as(u32, mach.EV_SYSCALL), m.run(100));
    try t.expectEqual(@as(u64, 5), m.regs.x[1]);
    try t.expectEqual(@as(u64, 3), m.cpu.icount);
    try t.expect(hook.flushes >= 1);
}

/// ADDs per chain page: with the branch, one block (`tier.max_block`).
const chain_adds = @min(40, tier.max_block - 1);

/// An outer loop of `iters` passes over a self-loop at 0x10000 (x1 counts
/// down from 100) and a chain of 19 pages from 0x40000, each `chain_adds`
/// ADDs of x3 and a branch to the next; a 20th page counts x2 down and
/// branches back to 0x10000, then SVC. Each pass decodes 800 to 1000 arena
/// slots.
fn chainProgram(m: *Machine, iters: u16) void {
    const add_x0_1: u32 = 0x9100_0400; // add x0, x0, #1
    const add_x3_1: u32 = 0x9100_0463; // add x3, x3, #1
    const subs_x1_1: u32 = 0xf100_0421; // subs x1, x1, #1
    const subs_x2_1: u32 = 0xf100_0442; // subs x2, x2, #1
    const bne_back3: u32 = 0x5400_0000 | ((@as(u32, @bitCast(@as(i32, -2))) & 0x7ffff) << 5) | 1; // b.ne . - 8
    const movz_x1_100: u32 = 0xd280_0c81;
    m.code(0x10000, &.{ add_x0_1, subs_x1_1, bne_back3, movz_x1_100, b(0x10010, 0x40000) });
    var w: [chain_adds + 1]u32 = undefined;
    for (0..chain_adds) |i| w[i] = add_x3_1;
    for (0..19) |p| {
        const va = 0x40000 + p * 4096;
        w[chain_adds] = b(va + 4 * chain_adds, va + 4096);
        m.code(va, &w);
    }
    const last = 0x40000 + 19 * 4096;
    m.code(last, &.{ subs_x2_1, 0x5400_0000 | ((@as(u32, @truncate((0x10000 -% (last + 4)) >> 2)) & 0x7ffff) << 5) | 1, svc });
    m.regs.x[1] = 100;
    m.regs.x[2] = iters;
    m.regs.pc = 0x10000;
}

fn shrinkArena(m: *Machine, nursery: u64, tenured: u64) void {
    m.cpu.priv.nursery = nursery;
    m.cpu.priv.ten_mask = tenured - 1;
    m.cpu.resetCache();
}

test "a64 jit: nursery resets and the tenured ring keep running the right code" {
    // Nursery of 600 slots (a reset every pass); tenured rings that hold
    // less than everything compiled (the oldest go), or all of it.
    for ([_]u64{ 2048, 4096, 65536 }) |ten| {
        var ms: [2]Machine = .{ try Machine.init(t.allocator), try Machine.init(t.allocator) };
        defer for (&ms) |*m| m.deinit();
        for (&ms) |*m| {
            chainProgram(m, 6);
            shrinkArena(m, 600, ten);
        }
        const kt = ms[0].run(1 << 30);
        const kr = ms[1].runRef(1 << 30);
        try t.expectEqual(@as(u32, mach.EV_SYSCALL), kr);
        try t.expectEqual(kr, kt);
        try t.expectEqual(ms[1].cpu.icount, ms[0].cpu.icount);
        try t.expect(std.mem.eql(u8, std.mem.asBytes(&ms[0].regs), std.mem.asBytes(&ms[1].regs)));
        try t.expectEqual(@as(u64, 6 * 19 * chain_adds), ms[0].regs.x[3]);
        if (jc.enabled and ten >= 4096) {
            // Everything is compiled once (eager host: at its first pass) and
            // stays compiled across the nursery resets of later passes.
            const st = jitStats(&ms[0]);
            try t.expect(st.compiles <= 23);
            if (!st.chain) try t.expect(st.entries >= 6 * 20);
        }
    }
}

test "a64 jit: a block decoded again after a nursery reset goes on counting" {
    if (!jc.enabled) return error.SkipZigTest;
    var m = try Machine.init(t.allocator);
    defer m.deinit();
    chainProgram(&m, 5);
    shrinkArena(&m, 600, 60000);
    m.cpu.priv.jit.threshold = 1000;
    try t.expectEqual(@as(u32, mach.EV_SYSCALL), m.run(1 << 30));
    // The first chain page (one block) ran 5 times, each pass decoded anew
    // after a reset: 5 passes charged in all, not just the last pass.
    const pc: u64 = 0x40000;
    const set = kwemu.blockSet(pc);
    const blk = for (m.cpu.priv.blocks[set..][0..kwemu.block_ways]) |*x| {
        if (x.pc == pc) break x;
    } else return error.TestUnexpectedResult;
    try t.expectEqual(@as(u32, 1000 - 5 * (chain_adds + 1)), blk.jx.st);
}

test "a64 jit: a host's compile cost raises the threshold of new blocks, one step at most" {
    if (!jc.enabled) return error.SkipZigTest;
    var m = try Machine.init(t.allocator);
    defer m.deinit();
    const st = &m.cpu.priv.jit;
    const caps = st.caps;
    const base = @import("kwemu_options").jit_threshold;
    // The unit tests' host is eager: its threshold stays 1 whatever it says.
    jc.costShift(st, 2);
    try t.expectEqual(@as(u32, 1), st.threshold);
    // A host that compiles at the threshold.
    st.caps = caps & ~jc.cap_eager;
    st.threshold = base;
    jc.costShift(st, 0); // old hosts, the test host: nothing
    try t.expectEqual(base, st.threshold);
    jc.costShift(st, 2);
    try t.expectEqual(base << 1, st.threshold);
    jc.costShift(st, 9); // bounded by max_cost_shift
    try t.expectEqual(base << jc.max_cost_shift, st.threshold);
    jc.costShift(st, 1); // the built-in one again
    try t.expectEqual(base, st.threshold);
    jc.costShift(st, -1); // a failure says nothing
    try t.expectEqual(base, st.threshold);
    // A block decoded now counts down from the threshold in force.
    jc.costShift(st, 2);
    try t.expectEqual(base << 1, jc.newBlock(m.cpu).st);
    st.caps = caps & ~jc.cap_available; // no JIT: never
    st.threshold = jc.never;
    jc.costShift(st, 2);
    try t.expectEqual(jc.never, st.threshold);
    st.caps = caps;
    st.threshold = 1;
}

/// Four blocks on four pages in a loop, each a module of its own (regions of
/// one member, no growth): A, B, C (which rings a doorbell when x5 = 1 by
/// storing x5 at [x6]), D, back to A. Every transfer is between modules.
fn modulesLoop(m: *Machine) void {
    const addi_x0: u32 = 0x9100_0400; // add x0, x0, #1
    const str_w5: u32 = 0xb900_00c5; // str w5, [x6]
    for (0..4) |k| {
        const va: u64 = 0x10000 + k * 0x1000;
        const next: u64 = 0x10000 + ((k + 1) % 4) * 0x1000;
        if (k == 2) m.code(va, &.{ str_w5, addi_x0, b(va + 8, next) }) else m.code(va, &.{ addi_x0, b(va + 4, next) });
    }
    m.mapData(0x40000, 1);
    m.regs.x[6] = 0x40000;
    m.regs.pc = 0x10000;
    if (jc.enabled) {
        m.cpu.priv.jit.region_max = 1;
        m.cpu.priv.jit.grow_threshold = std.math.maxInt(u32);
    }
}

test "a64 jit: modules entered by compiled code (chaining): budgets, interrupts" {
    var ms: [2]Machine = .{ try Machine.init(t.allocator), try Machine.init(t.allocator) };
    defer for (&ms) |*m| m.deinit();
    for (&ms) |*m| modulesLoop(m);
    const T = &ms[0];
    const R = &ms[1];
    try t.expectEqual(@as(u32, mach.EV_BUDGET), T.run(20000));
    // Chaining: the loop stays in compiled code, `run` enters it about once
    // per kw_run (cap_chain; else once per block).
    if (jc.enabled and T.cpu.priv.jit.chain) {
        const e0 = T.cpu.priv.jit.entries;
        try t.expectEqual(@as(u32, mach.EV_BUDGET), T.run(20000));
        try t.expect(T.cpu.priv.jit.entries - e0 < 10);
    }
    // Every budget ends exactly where the reference loop's does.
    for (1..80) |budget| {
        for (&ms) |*m| {
            m.regs.pc = 0x10000;
            m.regs.x[0] = 0;
            m.cpu.icount = 0;
        }
        const et = T.run(budget);
        const er = R.runRef(budget);
        try t.expectEqual(er, et);
        try t.expectEqual(R.cpu.icount, T.cpu.icount);
        try t.expect(std.mem.eql(u8, std.mem.asBytes(&T.regs), std.mem.asBytes(&R.regs)));
    }
    // Open regions (room for members, the default growth threshold): the
    // exits are counted towards growth in compiled code and still chained,
    // apart from the few that grow a region.
    // (T again: the machines of one test instance share its slots.)
    if (jc.enabled and T.cpu.priv.jit.chain) {
        T.cpu.resetCache();
        T.cpu.flushAll();
        T.regs.pc = 0x10000;
        T.cpu.priv.jit.region_max = jc.max_members;
        T.cpu.priv.jit.grow_threshold = 1000;
        try t.expectEqual(@as(u32, mach.EV_BUDGET), T.run(20000));
        const e0 = T.cpu.priv.jit.entries;
        try t.expectEqual(@as(u32, mach.EV_BUDGET), T.run(20000));
        try t.expect(T.cpu.priv.jit.entries - e0 < 40);
        T.cpu.priv.jit.region_max = 1;
        T.cpu.priv.jit.grow_threshold = std.math.maxInt(u32);
    }
    // A doorbell rung in C is seen before D runs: at D's start, after A, B
    // and C (2 + 2 + 3 instructions), as the interpreter sees it at C's end.
    const bell: *volatile u32 = @ptrCast(@alignCast(T.at(0x40000).ptr));
    bell.* = 0;
    T.cpu.irq_pending = bell;
    T.regs.x[5] = 1;
    T.regs.pc = 0x10000;
    T.cpu.icount = 0;
    try t.expectEqual(@as(u32, mach.EV_INTERRUPT), T.run(100000));
    try t.expectEqual(@as(u64, 0x13000), T.regs.pc);
    try t.expectEqual(@as(u64, 7), T.cpu.icount);
    bell.* = 0;
    T.cpu.irq_pending = null;
}

test "a64 jit: a million nested guest calls between modules keep the host stack flat" {
    // A (0x10000): subs x0, x0, #1; b.eq D; bl B. B (0x20000): bl A. D:
    // svc. Two million calls that never return, each into another module:
    // with chaining every one is a tail call (no wasm frame stays behind),
    // without it each returns to `run`. Either way the result is exact.
    var ms: [2]Machine = .{ try Machine.init(t.allocator), try Machine.init(t.allocator) };
    defer for (&ms) |*m| m.deinit();
    for (&ms) |*m| {
        m.code(0x10000, &.{ 0xf100_0400, 0x5400_0040, 0x9400_0000 | @as(u32, (0x20000 - 0x10008) >> 2), svc }); // b.eq +8
        m.code(0x20000, &.{0x9400_0000 | (@as(u32, @truncate((0x10000 -% @as(u64, 0x20000)) >> 2)) & 0x3ff_ffff)});
        m.regs.x[0] = 1_000_000;
        m.regs.pc = 0x10000;
        if (jc.enabled) {
            m.cpu.priv.jit.region_max = 1;
            m.cpu.priv.jit.grow_threshold = std.math.maxInt(u32);
        }
    }
    const et = ms[0].run(1 << 40);
    const er = ms[1].runRef(1 << 40);
    try t.expectEqual(@as(u32, mach.EV_SYSCALL), er);
    try t.expectEqual(er, et);
    try t.expectEqual(ms[1].cpu.icount, ms[0].cpu.icount);
    try t.expect(std.mem.eql(u8, std.mem.asBytes(&ms[0].regs), std.mem.asBytes(&ms[1].regs)));
    if (jc.enabled and ms[0].cpu.priv.jit.chain) try t.expect(ms[0].cpu.priv.jit.entries < 100);
}

test "a64 jit: code a module stores into the next module's page runs at once (chaining)" {
    // A (0x10000): str w5, [x6]; b B. B (0x20000, writable): movz x0, #1;
    // svc. A's store into B's page goes to the interpreter (the write TLB
    // marks code pages) and retires B's generation, so the transfer to B
    // runs the new instruction, compiled or not.
    const movz_x0_2: u32 = 0xd280_0040;
    var ms: [2]Machine = .{ try Machine.init(t.allocator), try Machine.init(t.allocator) };
    defer for (&ms) |*m| m.deinit();
    for (&ms) |*m| {
        const pb = m.frame();
        @memcpy(m.bytes(pb)[0..8], std.mem.sliceAsBytes(&[_]u32{ movz_x0_1, svc }));
        m.map(0x20000, pb, 2 | 4 | 8); // R W X
        m.code(0x10000, &.{ 0xb900_00c5, b(0x10004, 0x20000) }); // str w5, [x6]
        m.regs.x[6] = 0x20000;
        if (jc.enabled) {
            m.cpu.priv.jit.region_max = 1;
            m.cpu.priv.jit.grow_threshold = std.math.maxInt(u32);
        }
    }
    for (0..40) |i| {
        for (&ms) |*m| {
            m.regs.x[5] = if (i < 30) movz_x0_1 else if (i % 2 == 0) movz_x0_2 else movz_x0_7;
            m.regs.x[0] = 0;
            m.regs.pc = 0x10000;
            m.cpu.icount = 0;
        }
        const et = ms[0].run(1000);
        const er = ms[1].runRef(1000);
        try t.expectEqual(er, et);
        try t.expectEqual(ms[1].cpu.icount, ms[0].cpu.icount);
        try t.expect(std.mem.eql(u8, std.mem.asBytes(&ms[0].regs), std.mem.asBytes(&ms[1].regs)));
        try t.expectEqual(@as(u64, if (i < 30) 1 else if (i % 2 == 0) 2 else 7), ms[0].regs.x[0]);
    }
}

test "a64 jit: LD2-4/ST2-4 24-byte, register wrap past V31, post-index and .1D illegal" {
    // LD3 {v30.8b, v31.8b, v0.8b}, [x0], #24 (24 bytes, wraps past V31, zeroes high halves)
    // ST3 {v30.8b, v31.8b, v0.8b}, [x1], x2
    // LD4 {v30.4s, v31.4s, v0.4s, v1.4s}, [x3], #64 (64 bytes, wraps past V31)
    // ST4 {v30.4s, v31.4s, v0.4s, v1.4s}, [x4]
    const ld3_wrap_post: u32 = 0x0cdf_401e; // Q=0 L=1 post=1 Rm=31 opcode=0100 size=00 Rn=0 Rt=30
    const st3_wrap_reg: u32 = 0x0c82_403e; // Q=0 L=0 post=1 Rm=2  opcode=0100 size=00 Rn=1 Rt=30
    const ld4_wrap_post: u32 = 0x4cdf_087e; // Q=1 L=1 post=1 Rm=31 opcode=0000 size=10 Rn=3 Rt=30
    const st4_wrap: u32 = 0x4c00_089e; // Q=1 L=0 post=0 Rm=0  opcode=0000 size=10 Rn=4 Rt=30
    {
        var ms: [2]Machine = .{ try Machine.init(t.allocator), try Machine.init(t.allocator) };
        defer for (&ms) |*m| m.deinit();
        var pas: [2]u64 = undefined;
        for (&ms, 0..) |*m, mi| {
            const pa = m.frame();
            pas[mi] = pa;
            m.map(0x40000, pa, 2 | 4); // R W
            m.code(0x10000, &.{ ld3_wrap_post, st3_wrap_reg, ld4_wrap_post, st4_wrap, svc });
            const page = m.bytes(pa);
            for (0..128) |i| page[i] = @truncate(i * 3 + 7);
            m.regs.x[0] = 0x40000;
            m.regs.x[1] = 0x40100;
            m.regs.x[2] = 24;
            m.regs.x[3] = 0x40020;
            m.regs.x[4] = 0x40200;
            m.regs.v[30] = ~@as(u128, 0);
            m.regs.v[31] = ~@as(u128, 0);
            m.regs.v[0] = ~@as(u128, 0);
            m.regs.v[1] = ~@as(u128, 0);
            // A warm data TLB, so that the ops run compiled: from a cold
            // one the first hands back and the rest run in the tier.
            m.cpu.probe(0x40000, .read) catch unreachable;
            m.cpu.probe(0x40000, .write) catch unreachable;
        }
        try t.expectEqual(ms[1].runRef(100), ms[0].run(100));
        try t.expectEqual(ms[1].cpu.icount, ms[0].cpu.icount);
        try t.expect(std.mem.eql(u8, std.mem.asBytes(&ms[0].regs), std.mem.asBytes(&ms[1].regs)));
        try t.expect(std.mem.eql(u8, ms[0].bytes(pas[0]), ms[1].bytes(pas[1])));
    }

    // LD2 {v0.1d, v1.1d}, [x0] (Q=0, size=3) is illegal and must raise EV_ILLEGAL.
    var m = try Machine.init(t.allocator);
    defer m.deinit();
    m.mapData(0x40000, 1);
    m.regs.x[0] = 0x40000;
    m.code(0x10000, &.{ 0x0c40_8c00, svc });
    try t.expectEqual(@as(u32, mach.EV_ILLEGAL), m.run(100));
}

/// SVC #imm16.
fn svcImm(imm: u16) u32 {
    return 0xd400_0001 | (@as(u32, imm) << 5);
}

/// Two machines, kw_run (`ms[0]`) and the reference loop, on the same code:
/// `p0` at 0x10000, `p1` at 0x20000 (the rest of both pages `fill`).
const TrapPair = struct {
    ms: [2]Machine,

    fn init(p0: []const u32, p1: []const u32, fill: u32) !TrapPair {
        var p: TrapPair = .{ .ms = .{ try Machine.init(t.allocator), try Machine.init(t.allocator) } };
        for (&p.ms) |*m| {
            for ([_]u64{ 0x10000, 0x20000 }, [_][]const u32{ p0, p1 }) |va, w| {
                const pa = m.frame();
                const words: []align(1) u32 = std.mem.bytesAsSlice(u32, m.bytes(pa));
                @memset(words, fill);
                @memcpy(words[0..w.len], w);
                m.map(va, pa, 2 | 8); // R X
            }
            m.regs.pc = 0x10000;
            // Regions grow along the first exit towards another block.
            if (jc.enabled) m.cpu.priv.jit.grow_threshold = 1;
            // What the trap path must overwrite (the reference sets it).
            m.cpu.priv.hart.trap = .interrupt;
        }
        return p;
    }
    fn deinit(p: *TrapPair) void {
        for (&p.ms) |*m| m.deinit();
    }
    /// Both run on from where they stopped; event, icount, every register
    /// (pc too), the event's fields and Hart.trap/trap_val must match.
    fn go(p: *TrapPair) !u32 {
        const T = &p.ms[0];
        const Rf = &p.ms[1];
        const et = T.run(1000);
        const er = Rf.runRef(1000);
        var bad = et != er or T.cpu.icount != Rf.cpu.icount or !std.mem.eql(u8, std.mem.asBytes(&T.regs), std.mem.asBytes(&Rf.regs));
        if (!std.mem.eql(u8, std.mem.asBytes(&T.cpu.ev), std.mem.asBytes(&Rf.cpu.ev))) bad = true;
        if (T.cpu.priv.hart.trap != Rf.cpu.priv.hart.trap or T.cpu.priv.hart.trap_val != Rf.cpu.priv.hart.trap_val) bad = true;
        if (bad) {
            std.debug.print("kw_run event {d} icount {d} pc 0x{x} ev {any} trap {any}, reference {d} icount {d} pc 0x{x} ev {any} trap {any}\n", .{
                et, T.cpu.icount, T.regs.pc, T.cpu.ev, T.cpu.priv.hart.trap, er, Rf.cpu.icount, Rf.regs.pc, Rf.cpu.ev, Rf.cpu.priv.hart.trap,
            });
            return error.TestUnexpectedResult;
        }
        return et;
    }
};

test "a64 jit: SVC in compiled code leaves with the reference's state, without a call or a hand-back" {
    const cmp_x0_x1: u32 = 0xeb01_001f; // subs xzr, x0, x1: lazy NZCV at the exit
    const frecpe_d1_d2: u32 = 0x5ee1_d841; // a call of the interpreter: stale locals
    const movi_v3: u32 = 0x6f07_e7e3; // movi v3.2d, #0xff..ff
    const add_x0_1: u32 = 0x9100_0400; // add x0, x0, #1
    const cbz_x9_8: u32 = 0xb400_0049; // cbz x9, . + 8
    for ([_]u16{ 0, 1, 0x1234, 0xffff }) |imm| {
        const s = svcImm(imm);
        const Shape = struct { p0: []const u32, p1: []const u32 = &.{}, rounds: u32 = 3, x9: bool = false };
        const shapes = [_]Shape{
            // the last instruction of a block, after lazy flags, a call and a V write
            .{ .p0 = &.{ movz_x0_1, movz_x1_5, cmp_x0_x1, frecpe_d1_d2, movi_v3, s } },
            .{ .p0 = &.{ movz_x0_7, frecpe_d1_d2, s } },
            .{ .p0 = &.{ movz_x0_1, movz_x1_5, cmp_x0_x1, s } },
            // first in a block (the entry is the SVC)
            .{ .p0 = &.{s} },
            // a branch target in the same page: the side exit's target joins
            // the region, so the SVC is first in a region member
            .{ .p0 = &.{ cbz_x9_8, movz_x2_3, s }, .rounds = 6, .x9 = true },
            // first in a block on another page (region across pages, chaining)
            .{ .p0 = &.{ movz_x0_1, b(0x10004, 0x20000) }, .p1 = &.{s} },
            // in a loop, entered again after each syscall: L: add; svc; b L
            .{ .p0 = &.{ add_x0_1, s, b(0x10008, 0x10000) }, .rounds = 40 },
        };
        for (shapes) |sh| {
            var p = try TrapPair.init(sh.p0, sh.p1, svc);
            defer p.deinit();
            for (0..sh.rounds) |r| {
                if (sh.x9) for (&p.ms) |*m| {
                    m.regs.x[9] = r & 1;
                };
                try t.expectEqual(@as(u32, mach.EV_SYSCALL), try p.go());
            }
            if (jc.enabled) {
                const st = jitStats(&p.ms[0]);
                try t.expect(st.entries >= 1);
                // A call of the interpreter for the SVC returned "not
                // executed" and handed it back; none is left.
                try t.expectEqual(@as(u64, 0), st.handbacks);
            }
        }
    }
}

test "a64 jit: BRK, HVC, UDF and unallocated words in compiled code are handed back" {
    const words = [_]u32{
        0xd420_7d00, // brk #0x3e8
        0xd43f_ffe0, // brk #0xffff
        0xd400_0002, // hvc #0
        0xd400_0003, // smc #0
        0xd440_0000, // hlt #0
        0xd4a0_0001, // dcps1
        0xd4e0_0000, // reserved in exception generation
        0xd420_0001, // SVC's LL with BRK's opc: unallocated
        0xd400_0005, // SVC's LL with op2 = 1: unallocated
        0xd440_0001, // SVC's LL with HLT's opc: unallocated

        0x0000_0000, // udf #0
        0x0400_1234, // unallocated (SME space)
        0x2500_0000, // SVE
    };
    for (words) |w| {
        for ([_][]const u32{ &.{ movz_x0_1, movz_x1_5, w }, &.{w} }) |p0| {
            var p = try TrapPair.init(p0, &.{}, svc);
            defer p.deinit();
            const ev = try p.go();
            try t.expect(ev == mach.EV_BREAKPOINT or ev == mach.EV_ILLEGAL);
            if (jc.enabled) {
                const st = jitStats(&p.ms[0]);
                try t.expect(st.entries >= 1);
                try t.expect(st.handbacks >= 1);
            }
        }
    }
}

test "a64 jit: use every slot before evicting, including the upper half of the dense pool" {
    if (!jc.enabled or !@import("kwemu_options").jit_dense) return;
    var m = try Machine.init(t.allocator);
    defer m.deinit();
    const st = jitStats(&m);
    st.region_max = 1;
    st.threshold = 1;
    // Each two-instruction block returns its index. The last one is on
    // an extra page so it forces a replacement after a full cache hit pass.
    const base = 0x10000;
    for (0..jc.npool / 512) |page| {
        var words: [1024]u32 = undefined;
        for (0..512) |i| {
            const id: u32 = @intCast(page * 512 + i);
            words[2 * i] = 0xd280_0000 | (id << 5); // movz x0, #id
            words[2 * i + 1] = svc;
        }
        m.code(base + 4096 * page, &words);
    }
    const last = base + 8 * jc.npool;
    m.code(last, &.{ movz_x0_7, svc });
    for (0..2) |_| {
        for (0..jc.npool) |i| {
            m.regs.pc = base + 8 * i;
            try t.expectEqual(@as(u32, mach.EV_SYSCALL), m.run(10));
            try t.expectEqual(@as(u64, i), m.regs.x[0]);
        }
        try t.expectEqual(@as(u64, jc.npool), st.compiles);
        try t.expectEqual(@as(u64, 0), st.evictions);
    }
    m.regs.pc = last;
    try t.expectEqual(@as(u32, mach.EV_SYSCALL), m.run(10));
    try t.expectEqual(@as(u64, 7), m.regs.x[0]);
    try t.expectEqual(@as(u64, 1), st.evictions);
    try t.expectEqual(@as(u64, 4 * jc.npool + 2), m.cpu.icount);
}

test "a64 jit path: change direction and indirect destination after compiling a four-page path" {
    if (!@import("../../emu/path.zig").active) return error.SkipZigTest;
    var ms: [2]Machine = .{ try Machine.init(t.allocator), try Machine.init(t.allocator) };
    defer for (&ms) |*m| m.deinit();
    const inc = 0x9100_0400; // add x0, x0, #1
    for (&ms) |*m| {
        // A -> B via a taken side exit, B -> C via x11, C -> D -> A.
        m.code(0x13000, &.{ inc, inc, inc, inc, inc, b(0x13014, 0x10000) });
        m.code(0x12000, &.{ inc, inc, inc, inc, inc, b(0x12014, 0x13000) });
        m.code(0x11000, &.{ inc, inc, inc, inc, inc, 0xd61f_0160 });
        // x19 is used only on the omitted tail. A hand-back must
        // preserve its input value and let the interpreter update it.
        m.code(0x10000, &.{ 0xb400_8005, 0x9100_0673, inc, inc, inc, inc, svc });
        m.regs.x[19] = 123;
        m.regs.x[11] = 0x12000;
        m.regs.x[5] = 0;
        if (jc.enabled) m.cpu.priv.jit.threshold = 4096;
    }
    for (0..100) |i| {
        for (&ms) |*m| {
            m.regs.pc = 0x10000 + (i % 4) * 4096;
            // Redirect B to D or A, then turn the trained side exit around.
            m.regs.x[11] = if (i < 25) 0x12000 else if (i < 50) 0x13000 else 0x10000;
            m.regs.x[5] = @intFromBool(i >= 75);
        }
        const budget: u64 = if (i == 0) 30001 else i % 25 + 1;
        const actual = ms[0].run(budget);
        const expected = ms[1].runRef(budget);
        try t.expectEqual(expected, actual);
        try t.expectEqual(ms[1].cpu.icount, ms[0].cpu.icount);
        try t.expectEqualSlices(u8, std.mem.asBytes(&ms[1].regs), std.mem.asBytes(&ms[0].regs));
    }
    if (jc.enabled and ms[0].cpu.priv.jit.threshold != jc.never) {
        try t.expect(jitStats(&ms[0]).entries > 0);
        try t.expectEqual(@as(u64, 0), ms[0].cpu.priv.jit.fails);
    }
}

test "a64 jit path: forward skips, interior back edges and page replacement" {
    if (!@import("../../emu/path.zig").active) return error.SkipZigTest;
    var ms: [2]Machine = .{ try Machine.init(t.allocator), try Machine.init(t.allocator) };
    defer for (&ms) |*m| m.deinit();
    const inc = 0x9100_0400;
    for (&ms) |*m| {
        m.code(0x13000, &.{ inc, b(0x13004, 0x10000) });
        // C can go backwards to B and A can skip directly to C.
        m.code(0x12000, &.{ 0xb4ff_8006, inc, b(0x12008, 0x13000) });
        m.code(0x11000, &.{ inc, b(0x11004, 0x12000) });
        m.code(0x10000, &.{ 0xb401_0005, inc, b(0x10008, 0x11000) });
        if (jc.enabled) m.cpu.priv.jit.threshold = 512;
    }
    for (0..64) |i| {
        for (&ms) |*m| {
            if (i == 48) {
                m.code(0x12000, &.{ movz_x0_7, svc });
                m.cpu.flushAll();
            }
            m.regs.pc = 0x10000;
            m.regs.x[5] = @intFromBool(i < 12);
            m.regs.x[6] = @intFromBool(i < 30);
        }
        const budget: u64 = if (i == 0) 20000 else 1 + (i * 13) % 119;
        const actual = ms[0].run(budget);
        try t.expectEqual(ms[1].runRef(budget), actual);
        try t.expectEqual(ms[1].cpu.icount, ms[0].cpu.icount);
        try t.expectEqualSlices(u8, std.mem.asBytes(&ms[1].regs), std.mem.asBytes(&ms[0].regs));
    }
}

test "a64 jit path: a closing edge does not double count the last block" {
    const opts = @import("kwemu_options");
    if (!@import("../../emu/path.zig").learns or opts.path_shift != 2 or opts.jit_region < 4) return error.SkipZigTest;
    for ([_]bool{ false, true }) |eligible| {
        var m = try Machine.init(t.allocator);
        defer m.deinit();
        const inc = 0x9100_0400;
        // A -> B -> C -> A totals 15 or 16 instructions. There is
        // room for four members, so the planner sees the closing edge.
        m.code(0x10000, &.{ inc, inc, inc, inc, b(0x10010, 0x11000) });
        m.code(0x11000, &.{ inc, inc, inc, inc, b(0x11010, 0x12000) });
        if (eligible) {
            m.code(0x12000, &.{ inc, inc, inc, inc, inc, b(0x12014, 0x10000) });
        } else {
            m.code(0x12000, &.{ inc, inc, inc, inc, b(0x12010, 0x10000) });
        }
        m.regs.pc = 0x10000;
        const st = jitStats(&m);
        st.threshold = 4096;
        // All three blocks cross the early mark, none reaches 4096.
        _ = m.run(if (eligible) 4800 else 4500);
        try t.expectEqual(@as(u64, if (eligible) 3900 else 3600), m.regs.x[0]);
        try t.expectEqual(eligible, st.compiles > 0);
    }
}

test "a64 jit: vector loads across a page end run on in compiled code, a fault still hands back" {
    const words = [_]u32{
        0x3dc0_00a0, // ldr q0, [x5]
        0xad40_08c1, // ldp q1, q2, [x6]
        0xfd40_00e3, // ldr d3, [x7]
        0x4c40_a0a4, // ld1 {v4.16b, v5.16b}, [x5]
        0x7d40_0128, // ldr h8, [x9]
        svc,
    };
    // Both pages mapped: every load straddles, none is handed back.
    // Second page unmapped: the first load faults as in the reference.
    for ([_]usize{ 2, 1 }) |pages| {
        var ms = [2]Machine{ try Machine.init(t.allocator), try Machine.init(t.allocator) };
        defer for (&ms) |*m| m.deinit();
        for (&ms) |*m| {
            m.mapData(0x40000, pages);
            for (0..pages * 4096) |i| m.at(0x40000 + i)[0] = @truncate(i *% 7 +% 3);
            m.regs.x[5] = 0x40ff8;
            m.regs.x[6] = 0x40ff0;
            m.regs.x[7] = 0x40ffc;
            m.regs.x[9] = 0x40fff;
            m.code(0x10000, &words);
        }
        for (0..3) |_| {
            for (&ms) |*m| m.regs.pc = 0x10000;
            const et = ms[0].run(100);
            const er = ms[1].runRef(100);
            try t.expectEqual(er, et);
            try t.expectEqual(if (pages == 2) @as(u32, mach.EV_SYSCALL) else et, et);
            try t.expect(std.mem.eql(u8, std.mem.asBytes(&ms[0].regs), std.mem.asBytes(&ms[1].regs)));
            try t.expectEqual(ms[1].cpu.icount, ms[0].cpu.icount);
        }
        if (jc.enabled) {
            const st = jitStats(&ms[0]);
            try t.expect(st.entries >= 1);
            if (pages == 2) try t.expectEqual(@as(u64, 0), st.handbacks) else try t.expect(st.handbacks >= 1);
        }
    }
}

test "a64 jit: checkedEntry stop must not inherit previous member's pending AES state" {
    if (!jc.enabled or !jc.simd_ok) return error.SkipZigTest;

    var m = try Machine.init(t.allocator);
    defer m.deinit();
    const saved_table = jc.table_ok;
    jc.table_ok = false;
    defer jc.table_ok = saved_table;
    m.cpu.priv.jit.caps &= ~(jc.cap_table | jc.cap_v2 | jc.cap_chain);
    m.cpu.priv.jit.chain = false;

    const aese_v0_v1: u32 = 0x4e28_4820; // aese v0.16b, v1.16b
    const msr_fpsr_x0: u32 = 0xd51b_4420; // generic, unsupported without cap_table
    const add_x0_1: u32 = 0x9100_0400; // add x0, x0, #1
    const add_x1_1: u32 = 0x9100_0421; // add x1, x1, #1
    m.code(0x10000, &.{ aese_v0_v1, msr_fpsr_x0, b(0x10008, 0x20000) });
    m.code(0x20000, &.{ add_x0_1, b(0x20004, 0x30000) });
    m.code(0x30000, &.{ add_x1_1, b(0x30004, 0x20000) });

    // Pre-decode targets so 0x10000 compiles all three blocks into one region:
    // member 0 ends in a hand-back right after AESE (leaving vec.pend = 0),
    // immediately followed by member 1's checkedEntry.
    _ = try m.cpu.lookupIn(tier.Blocks, 0x20000);
    _ = try m.cpu.lookupIn(tier.Blocks, 0x30000);
    m.regs.pc = 0x10000;
    try t.expectEqual(@as(u32, mach.EV_BUDGET), m.run(3));
    const st = jitStats(&m);
    try t.expectEqual(@as(u64, 1), st.compiles);
    try t.expectEqual(@as(u64, 3), st.members_total);

    // Enter member 2 with exact budget 2: it retires its 2 ops and transfers
    // to member 1's checkedEntry, which stops on jl == 0. Member 0 never ran
    // in this call, so V0 must be untouched.
    const sentinel: u128 = 0x11223344_55667788_99aabbcc_ddeeff00;
    m.regs.pc = 0x30000;
    m.regs.v[0] = sentinel;
    try t.expectEqual(@as(u32, mach.EV_BUDGET), m.run(2));
    try t.expectEqual(@as(u64, 0x20000), m.regs.pc);
    try t.expectEqual(sentinel, m.regs.v[0]);
}

test "a64 jit: scalar FP loads zero upper lanes and FMADD ignores upper lanes" {
    const ldr_s0_x0: u32 = 0xbd40_0000;
    const ldr_d0_x0: u32 = 0xfd40_0000;
    for ([_]u32{ ldr_s0_x0, ldr_d0_x0 }) |word| {
        var ms: [2]Machine = .{ try Machine.init(t.allocator), try Machine.init(t.allocator) };
        defer for (&ms) |*m| m.deinit();
        for (&ms) |*m| {
            m.mapData(0x40000, 1);
            @memcpy(m.at(0x40000)[0..8], &std.mem.toBytes(@as(f64, -3.25)));
            m.code(0x10000, &.{ word, svc });
            m.regs.x[0] = 0x40000;
            m.regs.v[0] = ~@as(u128, 0);
            m.cpu.probe(0x40000, .read) catch unreachable;
        }
        try t.expectEqual(ms[1].runRef(100), ms[0].run(100));
        try t.expectEqual(ms[1].regs.v[0], ms[0].regs.v[0]);
        if (jc.enabled) try t.expect(jitStats(&ms[0]).compiles >= 1);
    }

    const fmadd_s0: u32 = 0x1f02_0c20;
    const fmsub_s0: u32 = 0x1f02_8c20;
    const fnmadd_s0: u32 = 0x1f22_0c20;
    const fnmsub_s0: u32 = 0x1f22_8c20;
    const fmadd_d0: u32 = 0x1f42_0c20;
    const fmsub_d0: u32 = 0x1f42_8c20;
    const fnmadd_d0: u32 = 0x1f62_0c20;
    const fnmsub_d0: u32 = 0x1f62_8c20;
    const fma_cases = [_]struct { word: u32, dbl: bool }{
        .{ .word = fmadd_s0, .dbl = false },
        .{ .word = fmsub_s0, .dbl = false },
        .{ .word = fnmadd_s0, .dbl = false },
        .{ .word = fnmsub_s0, .dbl = false },
        .{ .word = fmadd_d0, .dbl = true },
        .{ .word = fmsub_d0, .dbl = true },
        .{ .word = fnmadd_d0, .dbl = true },
        .{ .word = fnmsub_d0, .dbl = true },
    };
    for (fma_cases) |case| {
        for ([_]u32{ 0, c.FPSR_IXC }) |fpsr| {
            var m = try Machine.init(t.allocator);
            defer m.deinit();
            m.code(0x10000, &.{ case.word, svc });
            m.regs.fpsr = fpsr;
            if (case.dbl) {
                const sNaN: u128 = 0x7ff0_0000_0000_0001;
                m.regs.v[1] = (sNaN << 64) | @as(u64, @bitCast(@as(f64, 1.5)));
                m.regs.v[2] = (@as(u128, 1) << 64) | @as(u64, @bitCast(@as(f64, -2.25)));
                m.regs.v[3] = (@as(u128, 0xfff8_0000_0000_0001) << 64) | @as(u64, @bitCast(@as(f64, 0.75)));
            } else {
                m.regs.v[1] = (@as(u128, 0x7f80_0001) << 96) | (@as(u128, 1) << 32) | @as(u32, @bitCast(@as(f32, 1.5)));
                m.regs.v[2] = (@as(u128, 0xffc0_0001) << 96) | @as(u32, @bitCast(@as(f32, -2.25)));
                m.regs.v[3] = (@as(u128, 0x7fff_ffff) << 64) | @as(u32, @bitCast(@as(f32, 0.75)));
            }
            const saved = m.regs;
            try t.expectEqual(@as(u32, mach.EV_SYSCALL), m.runRef(100));
            const expected = m.regs;
            m.regs = saved;
            try t.expectEqual(@as(u32, mach.EV_SYSCALL), m.run(100));
            try t.expectEqual(expected.v[0], m.regs.v[0]);
            try t.expectEqual(expected.fpsr, m.regs.fpsr);
            if (jc.enabled) try t.expect(jitStats(&m).compiles >= 1);
        }
    }
}

test "a64 jit: scalar FP lane stores and double fmaFused zero high lane" {
    {
        const store_prog = [_]u32{
            0x2d01_0400, // stp s0, s1, [x0, #8]
            0xbd00_1001, // str s1, [x0, #16]
            0xfd00_0c02, // str d2, [x0, #24]
            0xbc22_6800, // str s0, [x0, x2]
            0xfc22_7802, // str d2, [x0, x2, lsl #3]
            0xfc01_0423, // str d3, [x1], #16
            0xbc1f_cc21, // str s1, [x1, #-4]!
            0x6d81_0c22, // stp d2, d3, [x1, #16]!
            svc,
        };
        var sms: [2]Machine = .{ try Machine.init(t.allocator), try Machine.init(t.allocator) };
        defer for (&sms) |*m| m.deinit();
        for (&sms) |*m| {
            m.mapData(0x20000, 1);
            m.code(0x10000, &store_prog);
            m.regs.x[0] = 0x20000;
            m.regs.x[1] = 0x20040;
            m.regs.x[2] = 4;
            m.regs.v[0] = (@as(u128, 0xaaaa_bbbb_cccc_dddd) << 64) | 0x1111_2222_3f80_0000;
            m.regs.v[1] = (@as(u128, 0x5555_6666_7777_8888) << 64) | 0x3333_4444_4000_0000;
            m.regs.v[2] = (@as(u128, 0xdead_beef_cafe_babe) << 64) | 0x4009_21fb_5444_2d18;
            m.regs.v[3] = (@as(u128, 0x9999_0000_1111_2222) << 64) | 0xc014_0000_0000_0000;
        }
        try t.expectEqual(sms[1].runRef(100), sms[0].run(100));
        try t.expectEqualSlices(u8, sms[1].at(0x20000)[0..0x80], sms[0].at(0x20000)[0..0x80]);
        try t.expectEqualSlices(u8, std.mem.asBytes(&sms[1].regs), std.mem.asBytes(&sms[0].regs));
    }

    const fma_prog = [_]u32{
        0x1f42_0c20, // fmadd  d0, d1, d2, d3
        0x1f42_8c24, // fmsub  d4, d1, d2, d3
        0x1f62_0c25, // fnmadd d5, d1, d2, d3
        0x1f62_8c26, // fnmsub d6, d1, d2, d3
        svc,
    };
    const FmaCase = struct { d1: u64, d2: u64, d3: u64, fpsr: u32, fpcr: u32 };
    const cases = [_]FmaCase{
        .{ .d1 = @bitCast(@as(f64, 1.5)), .d2 = @bitCast(@as(f64, 2.25)), .d3 = @bitCast(@as(f64, -0.5)), .fpsr = c.FPSR_IXC, .fpcr = 0 },
        .{ .d1 = @bitCast(@as(f64, 0.0)), .d2 = @bitCast(@as(f64, 3.5)), .d3 = @bitCast(@as(f64, -0.0)), .fpsr = c.FPSR_IXC, .fpcr = 0 },
        .{ .d1 = @bitCast(@as(f64, 1.0 + 1e-16)), .d2 = @bitCast(@as(f64, 1.0 - 1e-16)), .d3 = @bitCast(@as(f64, 0.25)), .fpsr = 0, .fpcr = c.FPCR_FZ },
        .{ .d1 = 0x7ff8_0000_0000_0001, .d2 = @bitCast(@as(f64, 2.0)), .d3 = @bitCast(@as(f64, 1.0)), .fpsr = c.FPSR_IXC, .fpcr = 0 },
    };
    for (cases) |fc| {
        var fms: [2]Machine = .{ try Machine.init(t.allocator), try Machine.init(t.allocator) };
        defer for (&fms) |*m| m.deinit();
        const hi: u128 = @as(u128, 0xfeed_face_caf0_beef) << 64;
        for (&fms) |*m| {
            m.code(0x10000, &fma_prog);
            m.regs.fpsr = fc.fpsr;
            m.regs.fpcr = fc.fpcr;
            m.regs.v[1] = hi | fc.d1;
            m.regs.v[2] = hi | fc.d2;
            m.regs.v[3] = hi | fc.d3;
            for ([_]usize{ 0, 4, 5, 6 }) |r| m.regs.v[r] = hi | 0x3ff0_0000_0000_0000;
        }
        try t.expectEqual(fms[1].runRef(100), fms[0].run(100));
        try t.expectEqual(fms[1].regs.fpsr, fms[0].regs.fpsr);
        try t.expectEqualSlices(u128, fms[1].regs.v[0..8], fms[0].regs.v[0..8]);
    }
}

test "a64 jit: scalar FP chains from loads through arithmetic and FMA to stores match the interpreter" {
    // Loads (S and D; immediate, register, post- and pre-index), FADD, FSUB,
    // FMUL, FNMUL, FDIV, FSQRT, the four FMAs, FMULX, FRECPS, FRSQRTS (scalar,
    // vector, by element), stores (STR, STP; every addressing form), with Vd
    // aliasing Vn, Vm and Va, and v20 a Q register whose upper lanes reach
    // scalar FMAs and FADD as operands.
    const prog = [_]u32{
        0xfd40_0001, // ldr d1, [x0]
        0xfd40_0402, // ldr d2, [x0, #0x8]
        0xfd40_0803, // ldr d3, [x0, #0x10]
        0xbd40_1804, // ldr s4, [x0, #0x18]
        0xbd40_1c05, // ldr s5, [x0, #0x1c]
        0xfc62_7817, // ldr d23, [x0, x2, lsl #3]
        0xbc40_4478, // ldr s24, [x3], #0x4
        0xfc40_4c79, // ldr d25, [x3, #0x4]!
        0x1e62_2820, // fadd d0, d1, d2
        0x1e63_0806, // fmul d6, d0, d3
        0x1e61_88c6, // fnmul d6, d6, d1
        0x1e62_18c7, // fdiv d7, d6, d2
        0x1e61_c028, // fsqrt d8, d1
        0x1f42_00e9, // fmadd d9, d7, d2, d0
        0x1f63_a529, // fnmsub d9, d9, d3, d9
        0x1f41_8a9a, // fmsub d26, d20, d1, d2
        0x1f74_0c3b, // fnmadd d27, d1, d20, d3
        0x1e25_388a, // fsub s10, s4, s5
        0x1e24_894b, // fnmul s11, s10, s4
        0x1f05_116c, // fmadd s12, s11, s5, s4
        0x1f24_169c, // fnmadd s28, s20, s4, s5
        0x1e21_c08d, // fsqrt s13, s4
        0x1e25_1884, // fdiv s4, s4, s5
        0x1e24_2a96, // fadd s22, s20, s4
        0x1e61_883d, // fnmul d29, d1, d1
        0x5e62_dc2e, // fmulx d14, d1, d2
        0x5e62_fc2f, // frecps d15, d1, d2
        0x5ea5_fc90, // frsqrts s16, s4, s5
        0x4e62_dc31, // fmulx v17.2d, v1.2d, v2.2d
        0x4e25_fc92, // frecps v18.4s, v4.4s, v5.4s
        0x0ea5_ff13, // frsqrts v19.2s, v24.2s, v5.2s
        0x7f85_909e, // fmulx s30, s4, v5.s[0]
        0x6f8c_909f, // fmulx v31.4s, v4.4s, v12.s[0]
        0x1e79_3ae1, // fsub d1, d23, d25
        0x1e2d_0b05, // fmul s5, s24, s13
        0x6c81_2420, // stp d0, d9, [x1], #0x10
        0xbc00_4c2c, // str s12, [x1, #0x4]!
        0xfd00_0426, // str d6, [x1, #0x8]
        0x2d02_2c24, // stp s4, s11, [x1, #0x10]
        0xfd00_0c2e, // str d14, [x1, #0x18]
        0xbc22_7830, // str s16, [x1, x2, lsl #2]
        0x6d82_7421, // stp d1, d29, [x1, #0x20]!
        0xbd00_1025, // str s5, [x1, #0x10]
        0xfd00_0c3b, // str d27, [x1, #0x18]
        0x3d80_0831, // str q17, [x1, #0x20]
        svc,
    };
    const ed = [_]u64{
        0,                     0x8000_0000_0000_0000, 0x3ff0_0000_0000_0000, 0xbff8_0000_0000_0000,
        0x4000_0000_0000_0000, 0x7ff0_0000_0000_0000, 0xfff0_0000_0000_0000, 0x7ff8_0000_0000_0001,
        0x7ff0_0000_0000_0001, 1,                     0x000f_ffff_ffff_ffff, 0x0010_0000_0000_0000,
        0x7fef_ffff_ffff_ffff, 0x3fb9_9999_9999_999a, 0xc00c_cccc_cccc_cccd, 0x3fe0_0000_0000_0001,
    };
    const es = [_]u32{
        0,           0x8000_0000, 0x3f80_0000, 0xbfc0_0000, 0x4000_0000, 0x7f80_0000, 0xff80_0000, 0x7fc0_0001,
        0x7f80_0001, 1,           0x007f_ffff, 0x0080_0000, 0x7f7f_ffff, 0x3dcc_cccd, 0xc066_6666, 0x3f00_0001,
    };
    const fpcrs = [_]u32{ 0, c.FPCR_FZ, 3 << 22, 1 << 25 };
    var ms: [2]Machine = .{ try Machine.init(t.allocator), try Machine.init(t.allocator) };
    defer for (&ms) |*m| m.deinit();
    for (&ms) |*m| {
        m.mapData(0x40000, 1);
        m.code(0x10000, &prog);
    }
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const r = prng.random();
    for (0..600) |round| {
        // Mostly random normal numbers (the hot paths), else edge values.
        var d: [5]u64 = undefined;
        var s: [4]u32 = undefined;
        for (&d) |*x| x.* = if (r.uintLessThan(u8, 3) != 0)
            @bitCast(@as(f64, (r.float(f64) * 8 - 4)) * std.math.pow(f64, 2, @floatFromInt(r.intRangeAtMost(i32, -8, 8))))
        else
            ed[r.uintLessThan(usize, ed.len)];
        for (&s) |*x| x.* = if (r.uintLessThan(u8, 3) != 0)
            @bitCast(@as(f32, @floatCast(r.float(f64) * 8 - 4)))
        else
            es[r.uintLessThan(usize, es.len)];
        const fpcr = fpcrs[round % fpcrs.len];
        const fpsr: u32 = if ((round / fpcrs.len) % 2 == 0) c.FPSR_IXC else 0;
        // Single: random bits 32..127; double: random bits 64..127.
        const v20: u128 = if (r.boolean())
            (@as(u128, r.int(u96)) << 32) | s[3]
        else
            (@as(u128, r.int(u64)) << 64) | d[4];
        for (&ms) |*m| {
            const mem = m.at(0x40000);
            @memset(mem[0..0x200], 0xa5);
            @memcpy(mem[0..8], std.mem.asBytes(&d[0]));
            @memcpy(mem[8..16], std.mem.asBytes(&d[1]));
            @memcpy(mem[16..24], std.mem.asBytes(&d[2]));
            @memcpy(mem[24..28], std.mem.asBytes(&s[0]));
            @memcpy(mem[28..32], std.mem.asBytes(&s[1]));
            @memcpy(mem[40..48], std.mem.asBytes(&d[3]));
            @memcpy(mem[0x40..0x44], std.mem.asBytes(&s[2]));
            @memcpy(mem[0x48..0x50], std.mem.asBytes(&d[4]));
            m.regs.pc = 0x10000;
            m.regs.x[0] = 0x40000;
            m.regs.x[1] = 0x40100;
            m.regs.x[2] = 5;
            m.regs.x[3] = 0x40040;
            for (&m.regs.v, 0..) |*v, i| v.* = ~@as(u128, 0) / 0xff * @as(u128, @intCast(i + 1));
            m.regs.v[20] = v20;
            m.regs.fpcr = fpcr;
            m.regs.fpsr = fpsr;
        }
        try t.expectEqual(@as(u32, mach.EV_SYSCALL), ms[1].runRef(1000));
        try t.expectEqual(@as(u32, mach.EV_SYSCALL), ms[0].run(1000));
        try t.expectEqualSlices(u8, ms[1].at(0x40000)[0..0x200], ms[0].at(0x40000)[0..0x200]);
        try t.expectEqual(ms[1].regs.fpsr, ms[0].regs.fpsr);
        try t.expectEqualSlices(u64, ms[1].regs.x[0..4], ms[0].regs.x[0..4]);
        for (0..32) |i| if (ms[1].regs.v[i] != ms[0].regs.v[i]) {
            std.debug.print("round {d} fpcr {x} fpsr {x}: v{d} {x:0>32} (ref {x:0>32})\n", .{ round, fpcr, fpsr, i, ms[0].regs.v[i], ms[1].regs.v[i] });
            return error.TestUnexpectedResult;
        };
    }
    if (jc.enabled) try t.expect(jitStats(&ms[0]).compiles >= 1);
}

test "a64 jit path: register dispatch across eight cases, short budgets and an unknown target" {
    if (!@import("../../emu/path.zig").learns) return error.SkipZigTest;
    var ms: [2]Machine = .{ try Machine.init(t.allocator), try Machine.init(t.allocator) };
    defer for (&ms) |*m| m.deinit();
    for (&ms) |*m| {
        // Eight distinct cases. Each writes the next address to x11 and
        // branches back to the same BR x11. Vary x0 to detect wrong edges.
        var page = [_]u32{0} ** 514;
        for (0..8) |i| {
            const pc = 0x10100 + 16 * i;
            const next: u32 = @intCast(0x100 + 16 * ((i + 3) % 8));
            const delta: u32 = @intCast(i + 1);
            page[64 + 4 * i] = 0x9100_0000 | (delta << 10);
            page[65 + 4 * i] = 0x9100_018b | (next << 10);
            page[66 + 4 * i] = b(pc + 8, 0x10000);
        }
        page[512] = 0x9101_0000;
        page[513] = svc;
        page[0] = 0xd61f_0160;
        m.code(0x10000, &page);
        m.regs.x[11] = 0x10100;
        m.regs.x[12] = 0x10000;
        if (jc.enabled) m.cpu.priv.jit.threshold = 2048;
    }
    for (0..65) |i| {
        if (i == 64) for (&ms) |*m| {
            m.regs.pc = 0x10000;
            m.regs.x[11] = 0x10800;
        };
        const budget: u64 = if (i == 0) 65536 else i % 17 + 1;
        const actual = ms[0].run(budget);
        try t.expectEqual(ms[1].runRef(budget), actual);
        if (i == 64) try t.expectEqual(@as(u32, mach.EV_SYSCALL), actual);
        try t.expectEqual(ms[1].cpu.icount, ms[0].cpu.icount);
        try t.expectEqualSlices(u8, std.mem.asBytes(&ms[1].regs), std.mem.asBytes(&ms[0].regs));
    }
    if (jc.enabled and ms[0].cpu.priv.jit.threshold != jc.never) {
        try t.expect(jitStats(&ms[0]).entries > 0);
        try t.expectEqual(@as(u64, 0), ms[0].cpu.priv.jit.fails);
    }
}

test "a64 jit optimizing compiler: aliases, W truncation, stack forwarding and precise exits" {
    var ms: [2]Machine = .{ try Machine.init(t.allocator), try Machine.init(t.allocator) };
    defer for (&ms) |*m| m.deinit();
    // The first sequence exceeds the 12-op capacity. Both compilers stop
    // before TPIDR transfers and a load from an unmapped address.
    const words = [_]u32{
        0xd282_4680, 0xf2aa_cf00, 0xf2d5_79a0, 0xf2ff_ffe0, // constant x0
        0x8b00_0022, 0x8b00_0023, 0x8b02_0042, // duplicate, then x2+x2
        0x9100_0421, 0x8b00_0024, 0x1100_0084, // invalidates duplicate, narrow in place
        0xd100_43ff, 0x9100_03e5, 0x9100_43ff, // SP roundtrip
        0xf100_009f, 0xca03_0066, 0x9100_04c6, // cmp, eor, add
        0xd51b_d046, 0xd53b_d049, 0x9100_0529, // MSR/MRS TPIDR_EL0, add
        0xf940_0168, 0x9100_0463, 0x9100_0463,
        svc,
    };
    for (&ms) |*m| {
        m.code(0x10000, &words);
        m.regs.sp = 0x30000;
        if (jc.enabled) m.cpu.priv.jit.threshold = 1;
    }
    for (0..words.len + 2) |i| {
        for (&ms) |*m| {
            m.regs.pc = 0x10000;
            m.regs.x[1] = ~@as(u64, 0) - i;
        }
        const budget = if (i == 0) 100 else i;
        try t.expectEqual(ms[1].runRef(budget), ms[0].run(budget));
        try t.expectEqual(ms[1].cpu.icount, ms[0].cpu.icount);
        try t.expectEqualSlices(u8, std.mem.asBytes(&ms[1].regs), std.mem.asBytes(&ms[0].regs));
    }
    if (jc.enabled) {
        try t.expect(jitStats(&ms[0]).entries > 0);
        try t.expectEqual(@as(u64, 0), jitStats(&ms[0]).fails);
    }
}

test "a64 jit optimizing compiler: 64 mixed-width integer programs against runRef" {
    var ms: [2]Machine = .{ try Machine.init(t.allocator), try Machine.init(t.allocator) };
    defer for (&ms) |*m| m.deinit();
    var words: [1024]u32 = undefined;
    var prng = std.Random.DefaultPrng.init(0x219f_012d_b79a_5ae2);
    const rand = prng.random();
    for (&words, 0..) |*w, i| {
        const d: u32 = rand.int(u3);
        const n: u32 = rand.int(u3);
        const r: u32 = rand.int(u3);
        const sf = rand.int(u32) & 0x8000_0000;
        const imm: u32 = rand.int(u16);
        const regs = d | (n << 5) | (r << 16);
        w.* = if (i % 16 == 15) svc else sf | switch (rand.int(u3)) {
            0 => 0x5280_0000 | (imm << 5) | d,
            1 => 0x72a0_0000 | (imm << 5) | d,
            2 => 0x1100_0000 | ((imm & 4095) << 10) | (n << 5) | d,
            3 => 0x0b00_0000 | regs,
            4 => 0x4b00_0000 | regs,
            5 => 0x4a00_0000 | regs,
            6 => 0x2a00_0000 | regs,
            7 => 0x0a00_0000 | regs,
        };
    }
    for (&ms) |*m| {
        m.code(0x10000, &words);
        if (jc.enabled) m.cpu.priv.jit.threshold = 1;
    }
    for (0..128) |i| {
        for (0..8) |r| {
            const x = rand.int(u64);
            for (&ms) |*m| m.regs.x[r] = x;
        }
        for (&ms) |*m| m.regs.pc = 0x10000 + (i % 64) * 64;
        try t.expectEqual(ms[1].runRef(64), ms[0].run(64));
        try t.expectEqual(ms[1].cpu.icount, ms[0].cpu.icount);
        try t.expectEqualSlices(u8, std.mem.asBytes(&ms[1].regs), std.mem.asBytes(&ms[0].regs));
    }
    if (jc.enabled) {
        try t.expect(jitStats(&ms[0]).entries >= 64);
        try t.expectEqual(@as(u64, 0), jitStats(&ms[0]).fails);
    }
}

test "a64 jit optimizing compiler: shared BR, BLR and RET targets, budget and distant aliases" {
    if (!@import("../../emu/path.zig").learns) return error.SkipZigTest;
    var ms: [2]Machine = .{ try Machine.init(t.allocator), try Machine.init(t.allocator) };
    defer for (&ms) |*m| m.deinit();
    const start = 0x10000;
    const distant = 0x1_0001_0000;
    for (&ms) |*m| {
        // Four indirect sites. Reuse the same low 32 bits for the distant
        // target. A truncated PC match would loop instead of taking the SVC.
        m.code(distant, &.{ 0x9101_0000, svc });
        m.code(start, &.{
            0x9100_0400, 0x9100_0401, 0xd61f_0160, // A -> BR x11
            0x9100_0800, 0x9100_0402, 0xd63f_0180, // B -> BLR x12
            0x9100_1000, 0x9100_0403, 0xd61f_01a0, // C -> BR x13
            0x9100_2000, 0x9100_0404, 0xd65f_01c0, // D -> RET x14
        });
        if (jc.enabled) m.cpu.priv.jit.threshold = 768;
    }
    for (0..96) |i| {
        for (&ms) |*m| {
            m.regs.pc = start + (i % 4) * 12;
            m.regs.x[11] = start + (if (i < 32) @as(u64, 12) else 24);
            m.regs.x[12] = start + 24;
            m.regs.x[13] = if (i < 64) start + 36 else distant;
            m.regs.x[14] = start;
        }
        const budget: u64 = if (i == 0) 30001 else 50 + i;
        try t.expectEqual(ms[1].runRef(budget), ms[0].run(budget));
        try t.expectEqual(ms[1].cpu.icount, ms[0].cpu.icount);
        try t.expectEqualSlices(u8, std.mem.asBytes(&ms[1].regs), std.mem.asBytes(&ms[0].regs));
    }
    if (jc.enabled) {
        try t.expect(jitStats(&ms[0]).entries > 0);
        try t.expectEqual(@as(u64, 0), jitStats(&ms[0]).fails);
    }
}

test "a64 jit optimizing compiler: mixed-width immediate chains and repeated operand" {
    var ms: [2]Machine = .{ try Machine.init(t.allocator), try Machine.init(t.allocator) };
    defer for (&ms) |*m| m.deinit();
    for (&ms) |*m| {
        m.code(0x10000, &.{
            0x9100_0420, 0x9100_0800, 0x1100_1000, // x0=x1+1+2, w0+=4
            0xd100_0400, 0xd100_0800, // x0-=3, retain the W truncation above
            0x9100_1002, 0x9100_0842, 0x8b02_0042, // x2=(x0+4+2)*2
            0x9100_0443, 0x9100_0483, // overwrite with a different source
            0x9100_0463, 0x9100_0463,
            svc,
        });
        if (jc.enabled) m.cpu.priv.jit.threshold = 1;
    }
    for (0..32) |i| {
        for (&ms) |*m| {
            m.regs.pc = 0x10000;
            m.regs.x[1] = 0xffff_ffff_ffff_fff0 +% @as(u64, i);
            m.regs.x[4] = 0x1_0000_0000 + i;
        }
        try t.expectEqual(ms[1].runRef(64), ms[0].run(64));
        try t.expectEqual(ms[1].cpu.icount, ms[0].cpu.icount);
        try t.expectEqualSlices(u8, std.mem.asBytes(&ms[1].regs), std.mem.asBytes(&ms[0].regs));
    }
    if (jc.enabled) {
        try t.expect(jitStats(&ms[0]).entries > 0);
        try t.expectEqual(@as(u64, 0), jitStats(&ms[0]).fails);
    }
}

test "a64 jit optimizing compiler: subtract flags on both widths, conditional arms and exits" {
    var ms: [2]Machine = .{ try Machine.init(t.allocator), try Machine.init(t.allocator) };
    defer for (&ms) |*m| m.deinit();
    const vals = [_]u64{ 0, 1, 7, 0x7fff_ffff, 0x8000_0000, 0xffff_ffff, 0x7fff_ffff_ffff_ffff, 0x8000_0000_0000_0000, ~@as(u64, 0) };
    // CMP, SUBS, CCMP EQ with a default of 5, and shifted immediate.
    const insns = [_]u32{ 0xeb02_001f, 0x6b02_001f, 0xeb02_0004, 0x6b02_0004, 0xfa42_0005, 0x7a42_0005, 0xf140_1c1f, 0x7140_1c1f };
    for (&ms) |*m| {
        if (jc.enabled) m.cpu.priv.jit.threshold = 1;
    }
    for (insns, 0..) |op, i| {
        const pc = 0x10000 + i * 4096;
        for (&ms) |*m| m.code(pc, &.{ op, svc });
        for (vals) |left| for (vals) |right| {
            for ([_]u32{ 0, 0x40000000 }) |nzcv| {
                for (&ms) |*m| {
                    m.regs = .{};
                    m.regs.pc = pc;
                    m.regs.x[0] = left;
                    m.regs.x[2] = right;
                    m.regs.nzcv = nzcv;
                    m.cpu.icount = 0;
                }
                try t.expectEqual(ms[1].runRef(8), ms[0].run(8));
                try t.expectEqual(ms[1].cpu.icount, ms[0].cpu.icount);
                try t.expectEqualSlices(u8, std.mem.asBytes(&ms[1].regs), std.mem.asBytes(&ms[0].regs));
            }
        };
        if (jc.enabled) {
            const compiled_block = try ms[0].cpu.lookupIn(tier.Blocks, pc);
            try t.expect(compiled_block.jx.st >= jc.compiled);
            try t.expectEqual(@as(u64, 0), jitStats(&ms[0]).fails);
        }
    }
}

test "a64 jit optimizing compiler: folded operands, aliased flag writes and conditional side exits" {
    var ms: [2]Machine = .{ try Machine.init(t.allocator), try Machine.init(t.allocator) };
    defer for (&ms) |*m| m.deinit();
    const pc = 0x10000;
    const inputs = [_]u64{ 0, 1, 0x7fff_ffff, 0x8000_0000, 0xffff_ffff, 0x7fff_ffff_ffff_ffff, 0x8000_0000_0000_0000, ~@as(u64, 0) };
    const dynamic = 0xca03_0480; // EOR x0, x4, x3, LSL #1
    for ([_]u32{ 0, 0x8000_0000 }) |sf| {
        // MOVN/MOVZ with bit 15 in the highest halfword of W0 or X0.
        const top: u32 = if (sf == 0) 0x0030_0000 else 0x0070_0000;
        const max_signed = 0x1280_0000 | top;
        const min_signed = 0x5280_0000 | top;
        const cases = [_]struct { op: u32, cond: u4, literal: u32 }{
            .{ .op = 0x3100_0400, .cond = 6, .literal = max_signed }, // ADDS r0,r0,#1, VS
            .{ .op = 0x3100_041f, .cond = 2, .literal = 0x1280_0000 }, // CMN r0,#1, CS
            .{ .op = 0x7100_0400, .cond = 3, .literal = 0x5280_0000 }, // SUBS r0,r0,#1, CC
            .{ .op = 0x7100_041f, .cond = 0, .literal = 0x5280_0020 }, // CMP r0,#1, EQ
            .{ .op = 0x2b02_0002, .cond = 2, .literal = 0x1280_0000 }, // ADDS r2,r0,r2, CS
            .{ .op = 0x2b02_001f, .cond = 6, .literal = max_signed }, // CMN r0,r2, VS
            .{ .op = 0x6b02_0000, .cond = 6, .literal = min_signed }, // SUBS r0,r0,r2, VS
            .{ .op = 0x6b02_001f, .cond = 11, .literal = min_signed }, // CMP r0,r2, LT
        };
        // Each case's literal takes the branch. MOVZ #2 forces fallthrough.
        // The shifted EOR exercises both outcomes in the same compiled block.
        for (cases) |case| for ([_]u32{ dynamic, sf | case.literal, sf | 0x5280_0040 }) |first| {
            // The taken edge observes the first NZCV. Fallthrough reads both
            // operands after the aliased write and then replaces the flags.
            for (&ms) |*m| {
                m.code(pc, &.{
                    first, 0xd280_0062, 0xd100_0842, // x2 = 3 - 2
                    sf | case.op, 0x5400_0060 | @as(u32, case.cond), // B.cond +12
                    0x8b02_0001, 0xeb01_003f, svc, // ADD x1,x0,x2; CMP x1,x1
                });
                if (jc.enabled) m.cpu.priv.jit.threshold = 1;
            }
            // Warm the full block, then stop before and after the compare,
            // at the exit itself, and inside the fallthrough arm.
            for (inputs) |left| {
                for ([_]u64{ 16, 3, 4, 5, 6, 7 }) |budget| {
                    for (&ms) |*m| {
                        m.regs = .{ .pc = pc, .nzcv = 0xf000_0000 };
                        m.regs.x[3] = 3;
                        m.regs.x[4] = left ^ 6;
                        m.cpu.icount = 0;
                    }
                    try t.expectEqual(ms[1].runRef(budget), ms[0].run(budget));
                    try t.expectEqual(ms[1].cpu.icount, ms[0].cpu.icount);
                    try t.expectEqual(ms[1].cpu.budget, ms[0].cpu.budget);
                    try t.expectEqualSlices(u8, std.mem.asBytes(&ms[1].regs), std.mem.asBytes(&ms[0].regs));
                }
                if (first != dynamic) break;
            }
            if (jc.enabled) {
                try t.expect((try ms[0].cpu.lookupIn(tier.Blocks, pc)).jx.st >= jc.compiled);
                try t.expectEqual(@as(u64, 0), jitStats(&ms[0]).fails);
            }
        };
    }
}

test "a64 jit optimizing compiler: region growth scale for every module length" {
    for (0..jc.buf_size + 1) |n| {
        const expected = @max(1, n / 1024 + @as(usize, @intFromBool(n % 1024 >= 512)));
        try t.expectEqual(@as(u8, @intCast(expected)), jc.growthUnits(n));
    }
}

test "a64 jit optimizing compiler: resume at every member across chained region exits" {
    var ms: [2]Machine = .{ try Machine.init(t.allocator), try Machine.init(t.allocator) };
    defer for (&ms) |*m| m.deinit();
    const fast = &ms[0];
    const ref = &ms[1];
    // Choose distinct increments so starting at a wrong member is visible
    // even if the exit lands at the expected PC after a full circuit.
    const count = 8;
    for (&ms) |*m| {
        for (0..count) |i| {
            const pc: u64 = 0x10000 + i * 0x1000;
            const dest: u64 = 0x10000 + ((i + 1) % count) * 0x1000;
            const add: u32 = 0x9100_0000 | (@as(u32, @intCast(i + 1)) << 10);
            m.code(pc, &.{ add, b(pc + 4, dest) });
        }
        m.regs.pc = 0x10000;
        if (jc.enabled) {
            m.cpu.priv.jit.region_max = 2;
            m.cpu.priv.jit.grow_threshold = 1;
        }
    }
    try t.expectEqual(@as(u32, mach.EV_BUDGET), fast.run(20000));
    for (0..count) |from| {
        if (from == count / 2) fast.cpu.flushAll();
        for (1..38) |limit| {
            for (&ms) |*m| {
                m.regs.pc = 0x10000 + from * 0x1000;
                m.regs.x[0] = 123;
                m.cpu.icount = 0;
            }
            const result = fast.run(limit);
            try t.expectEqual(ref.runRef(limit), result);
            try t.expectEqual(ref.cpu.icount, fast.cpu.icount);
            try t.expectEqual(ref.cpu.budget, fast.cpu.budget);
            try t.expectEqualSlices(u8, std.mem.asBytes(&ref.regs), std.mem.asBytes(&fast.regs));
            if (jc.enabled and limit % 2 == 0) {
                const last = jc.lastBlock(fast.cpu);
                try t.expectEqual(@as(u64, 0x10000 + ((from + limit / 2 - 1) % count) * 0x1000), last.pc);
                // A region may execute a guest member whose home slot
                // belongs to a different region. Check the actual owner
                // list of the module that returned to the tier loop.
                const slot = jc.lastSlot(fast.cpu);
                try t.expect(slot < jc.npool);
                const state = &fast.cpu.priv.jit;
                try t.expect(state.owner[slot] != 0);
                const found = for (state.members[slot]) |index| {
                    if (index == 0) break false;
                    if (&fast.cpu.priv.blocks[index - 1] == last) break true;
                } else false;
                try t.expect(found);
            }
        }
    }
}

test {
    _ = @import("../compiler/tests.zig");
    _ = @import("../compiler/proven.zig");
}

test "a64 jit optimizing compiler: multiply, bitfields and all conditional select variants" {
    var ms: [2]Machine = .{ try Machine.init(t.allocator), try Machine.init(t.allocator) };
    defer for (&ms) |*m| m.deinit();
    const pc = 0x10000;
    for ([_]u32{ 0, 0x8000_0000 }) |sf| {
        for ([_]u32{ 0x1a80_0000, 0x1a80_0400, 0x5a80_0000, 0x5a80_0400 }) |select| {
            for ([_]u32{ 0xeb04_009f, 0xea05_009f, 0xf100_04bf }) |compare| {
                for (&ms) |*m| {
                    m.code(pc, &.{
                        0xd280_0061, // MOV X1, #3
                        0x9340_1c82, // SXTB X2, W4
                        sf | 0x1b01_7c42, // MUL R2, R2, R1
                        0xd341_fc43, // LSR X3, X2, #1
                        compare, // CMP X4,X4 / TST X4,X5 / CMP X5,#1
                        sf | select | 0x0003_1042, // R2 <- R2 or transformed R3, NE
                        0xb7f8_0042, // TBNZ X2,#63,+8
                        0x9100_0463, // ADD X3,X3,#1
                        svc,
                    });
                    if (jc.enabled) m.cpu.priv.jit.threshold = 1;
                }
                for ([_]u64{ 0, 1, 0x80, 0xff, 0x8000_0000_0000_0001 }) |x| {
                    for ([_]u64{ 16, 5, 6, 7, 8 }) |budget| {
                        for (&ms) |*m| {
                            m.regs = .{ .pc = pc, .nzcv = 0x9000_0000 };
                            m.regs.x[4] = x;
                            m.regs.x[5] = x & 1;
                            m.cpu.icount = 0;
                        }
                        try t.expectEqual(ms[1].runRef(budget), ms[0].run(budget));
                        try t.expectEqual(ms[1].cpu.icount, ms[0].cpu.icount);
                        try t.expectEqual(ms[1].cpu.budget, ms[0].cpu.budget);
                        try t.expectEqualSlices(u8, std.mem.asBytes(&ms[1].regs), std.mem.asBytes(&ms[0].regs));
                    }
                }
                if (jc.enabled) {
                    try t.expect((try ms[0].cpu.lookupIn(tier.Blocks, pc)).jx.st >= jc.compiled);
                    try t.expectEqual(@as(u64, 0), jitStats(&ms[0]).fails);
                }
            }
        }
    }
}

test "a64 jit optimizing compiler: a proven branch after a dynamic select skips a fault" {
    var ms: [2]Machine = .{ try Machine.init(t.allocator), try Machine.init(t.allocator) };
    defer for (&ms) |*m| m.deinit();
    const pc = 0x10000;
    for (&ms) |*m| {
        m.code(pc, &.{
            0xea01_001f, 0x9a82_0023, // TST X0,X1 and CSEL X3,X1,X2,EQ
            0x5400_0043, 0xf940_0085, // B.CC +8 skips LDR X5,[X4] at address 0
            0x9100_0466, svc, // ADD X6,X3,#1
        });
        if (jc.enabled) m.cpu.priv.jit.threshold = 1;
    }
    for ([_]u64{ 0, 1, 0x8000_0000_0000_0000 }) |input| {
        for ([_]u64{ 16, 1, 2, 3, 4, 5, 16 }) |budget| {
            for (&ms) |*m| {
                m.regs = .{ .pc = pc, .nzcv = 0xf000_0000 };
                m.regs.x[0] = input;
                m.regs.x[1] = ~@as(u64, 0);
                m.regs.x[2] = 41;
                m.cpu.icount = 0;
            }
            try t.expectEqual(ms[1].runRef(budget), ms[0].run(budget));
            try t.expectEqual(ms[1].cpu.icount, ms[0].cpu.icount);
            try t.expectEqual(ms[1].cpu.budget, ms[0].cpu.budget);
            try t.expectEqualSlices(u8, std.mem.asBytes(&ms[1].regs), std.mem.asBytes(&ms[0].regs));
            if (budget >= 4) try t.expectEqual(@as(u64, if (input == 0) 0 else 42), ms[0].regs.x[6]);
        }
    }
    if (jc.enabled) {
        try t.expect((try ms[0].cpu.lookupIn(tier.Blocks, pc)).jx.st >= jc.compiled);
        try t.expectEqual(@as(u64, 0), jitStats(&ms[0]).fails);
    }
}
