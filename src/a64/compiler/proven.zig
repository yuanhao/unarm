// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
//! Extend a release integer window only for a specific simplification.
//! The cheap screen limits how far we look. Only the optimized IR can
//! authorize emission. Misses leave all JIT state to the release path.
const std = @import("std");
const jit = @import("../jit/emit.zig");
const ir = @import("ir.zig");
const compact = @import("kwemu_options").compact_a64;
const Op = jit.Op;

fn bitTest(h: @FieldType(Op, "h")) bool {
    return h == .tbz or h == .tbz_x;
}

fn flagBranch(h: @FieldType(Op, "h")) bool {
    return h == .bcond or h == .bcond_x;
}

// Only inspect the producer adjacent to the test. The IR also checks
// operand versions, W/X aliases and any earlier contributing definitions.
fn testsValue(p: *const Op, test_op: *const Op) bool {
    if (p.a != test_op.a) return false;
    const single = bitTest(test_op.h);
    const high = single and test_op.d >= 32;
    switch (p.h) {
        .movi => return true,
        .movk => return !single or p.imm & (@as(u64, 1) << @intCast(test_op.d)) == 0,
        .logic_i => {
            if (high and p.d != 0) return true;
            const mask: u64 = if (single) @as(u64, 1) << @intCast(test_op.d) else if (test_op.e != 0) ir.word else ir.full;
            return (p.e == 1 and p.imm & mask == 0) or (p.e == 3 and p.imm & mask != 0);
        },
        .mov => return p.b == ir.zr or (high and p.imm == ir.word),
        .add_i => return high and p.d != 0,
        .add_rr => return (high and p.g & 8 != 0) or (p.b == p.c and p.g & 1 != 0),
        .logic_r => return (high and p.g & 8 != 0) or (p.b == p.c and p.g & 3 == 2),
        else => return false,
    }
}

fn flagsMayFold(p: *const Op, consumer: *const Op, prev: ?*const Op) bool {
    if (p.h == .adds_rr and p.g & 1 != 0 and p.b == p.c) return true;
    if (p.h == .ands_i or p.h == .ands_r) {
        if (p.h == .ands_r and p.d == 0 and p.e == 0 and p.g & 4 != 0 and p.b == p.c) return true;
        const mask: u16 = if (consumer.h == .csel) @truncate(consumer.imm) else @as(u16, consumer.d) | (@as(u16, consumer.e) << 8);
        if (mask & ir.logical_flags == 0 or mask & ir.logical_flags == ir.logical_flags) return true;
    }
    const imm = p.h == .adds_i or p.h == .ands_i;
    if (p.b == ir.zr and (imm or p.c == ir.zr)) return true;
    const last = prev orelse return false;
    return (last.h == .movi or last.h == .movk) and (last.a == p.b or (!imm and last.a == p.c));
}

// n comes from optimizer.window. A value may occupy slot 12 and a
// conditional exit slot 13. Never look through a conditional exit.
fn candidate(ops: []const Op, n: usize) usize {
    if (ops.len < 2 or n >= ops.len or n > ir.limit) return 0;
    const op = &ops[n];
    const prev = if (n == 0) null else &ops[n - 1];
    switch (op.h) {
        .cbz, .cbz_x, .tbz, .tbz_x => return if (prev != null and testsValue(prev.?, op)) n + 1 else 0,
        .adds_i, .adds_rr, .addsubs_r, .ands_i, .ands_r => {
            if (n >= ir.limit or n + 1 >= ops.len) return 0;
            const consumer = &ops[n + 1];
            if (!flagBranch(consumer.h) and consumer.h != .csel) return 0;
            if (consumer.h != .csel) return if (flagsMayFold(op, consumer, prev)) n + 2 else 0;
            if (n + 2 > ir.limit) return 0;
            // CSEL preserves NZCV. A branch may fold even when the select
            // needs dynamic flags (e.g. TST, CSEL EQ, B.CC).
            const branch = n + 2 < ops.len and flagBranch(ops[n + 2].h);
            if (!flagsMayFold(op, consumer, prev) and !(branch and flagsMayFold(op, &ops[n + 2], prev))) return 0;
            return if (branch) n + 3 else n + 2;
        },
        .csel => return if (n > 0 and n < ir.limit and op.b == op.c and op.imm & (3 << 16) == 0) n + 1 else 0,
        .addsub_r, .logic_r, .logic_ror => {
            if (n >= ir.limit) return 0;
            const literal = prev != null and prev.?.h == .movi and (prev.?.a == op.b or prev.?.a == op.c);
            const inverted_alias = op.h == .logic_r and op.b == op.c and op.g & 4 != 0 and op.d == 0 and op.e == 0;
            if (n + 1 < ops.len and ops[n + 1].a == op.a) {
                const test_op = &ops[n + 1];
                if (bitTest(test_op.h)) {
                    if (literal or inverted_alias or (op.g & 8 != 0 and test_op.d >= 32) or
                        (op.h == .logic_r and (op.d != 0 or op.imm != ir.full))) return n + 2;
                } else if ((test_op.h == .cbz or test_op.h == .cbz_x) and (literal or inverted_alias)) return n + 2;
            }
            // Only pay for a dynamic mask reduction at the end of an
            // existing integer window. Never start a singleton IR pass.
            if (n == 0) return 0;
            return if (literal or inverted_alias or reducesOperand(op)) n + 1 else 0;
        },
        .ubfm, .sbfm, .bfm, .extr, .lslv, .lsrv, .asrv, .rorv, .madd, .maddl => {
            if (n >= ir.limit) return 0;
            const literal = prev != null and prev.?.h == .movi and (prev.?.a == op.b or switch (op.h) {
                .ubfm, .sbfm => false,
                .bfm => prev.?.a == op.a,
                else => prev.?.a == op.c,
            });
            if (n + 1 < ops.len and bitTest(ops[n + 1].h) and ops[n + 1].a == op.a) {
                if (literal or op.h == .ubfm or ops[n + 1].d >= 32) return n + 2;
            }
            return if (literal) n + 1 else 0;
        },
        else => return 0,
    }
}

// The ordinary emitter uses an arithmetic shift plus an explicit mask
// for unsigned extensions / LSR, or two shifts for SXTW #0. The normalized
// IR uses a logical shift or wrap + extend. XZR is already cheap.
fn reducesOperand(op: *const Op) bool {
    return op.c != ir.zr and (op.h == .addsub_r or op.h == .logic_r) and
        (op.imm != ir.full or (op.d == 32 and op.e == 32));
}

// A tentative match (e.g. CMP X0,X1 with just X1 constant) is not
// sufficient. Require a proven edge or a removed operation at the boundary.
fn prove(block: *ir.Block, ops: []const Op, n: usize) bool {
    @import("lift.zig").lift(block, ops);
    if (block.count() != ops.len) return false;
    @import("optimize.zig").run(block, compact);
    if (block.taken != null) return true;
    if (block.len <= n) return false;
    const last = block.len - 1;
    const kind = block.code[last].kind;
    if (ops[last].h == .csel) return kind != .select;
    const op = &ops[last];
    if (op.h == .addsub_r or op.h == .logic_r or op.h == .logic_ror) {
        const v = &block.code[last];
        if (v.operand.key() != 0 and reducesOperand(op)) return true;
        if (v.operand.key() == 0 and v.rhs == ir.zr and op.c != ir.zr and v.imm +% 8192 < 16384) return true;
    }
    return kind == .copy or kind == .literal;
}

// Reserve the IR scratch only after screening. In particular, do not
// flush pending vectors or reload locals unless the proof succeeds.
noinline fn attempt(e: *jit.Emit, ops: []const Op, n: usize, at: jit.At) usize {
    var block: ir.Block = .{};
    if (!prove(&block, ops, n)) return 0;
    jit.prepareRegisters(e);
    @import("wasm.zig").emit(e, &block, ops, at, compact);
    return ops.len;
}

inline fn interval(ops: []const Op, n: usize) ?[]const Op {
    const count = candidate(ops, n);
    return if (count == 0) null else ops[0..count];
}

pub fn compile(e: *jit.Emit, ops: []const jit.Op, n: usize, at: jit.At) usize {
    const selected = interval(ops, n) orelse return 0;
    return attempt(e, selected, n, at);
}

/// Inspect the exact bounded plan used by compile(), without a Wasm emitter.
/// A null result delegates the original n instructions to the integer path.
pub fn inspect(ops: []const Op, n: usize) ?ir.Block {
    const selected = interval(ops, n) orelse return null;
    var block: ir.Block = .{};
    return if (prove(&block, selected, n)) block else null;
}

const t = std.testing;
const O = @import("../ops.zig");
const window = @import("../jit/optimizer.zig").window;

fn plan(words: []const u32) ?ir.Block {
    var storage: [ir.limit + 2]Op = undefined;
    for (words, 0..) |word, i| storage[i] = O.decode(word, i * 4).op();
    const ops = storage[0..words.len];
    return inspect(ops, window(ops));
}

test "a64 jit optimizing compiler: proven flags, select and branch stop at the consumer" {
    const folded = plan(&.{
        0x1280_0000, 0x3100_041f, // MOV W0,-1 and CMN W0,#1
        0x9a82_0023, 0x5400_0043, // CSEL EQ and B.CC
        0x9100_0463, // outside the consumed interval
    }).?;
    try t.expectEqual(4, folded.count());
    try t.expectEqual(false, folded.taken.?);
    try t.expectEqual(ir.Kind.copy, folded.code[2].kind);
    try t.expectEqual(1, folded.code[2].lhs);
    try t.expectEqual(0b0110, folded.code[1].nzcv);
    try t.expect(plan(&.{ 0xeb05_00bf, 0x5400_0040 }).?.taken.?); // CMP X5,X5
    try t.expect(plan(&.{ 0xeb06_00bf, 0x5400_0040 }) == null);
    try t.expect(plan(&.{ 0xd280_0021, 0xeb01_001f, 0x5400_0040 }) == null); // only X1 known
    const logical = plan(&.{ 0xea01_001f, 0x5400_0043 }).?; // TST clears C
    try t.expect(logical.taken.?);
    try t.expectEqual(ir.Flags.dynamic, logical.code[0].flags);
    const mixed = plan(&.{ 0xea01_001f, 0x9a82_0023, 0x5400_0043 }).?;
    try t.expect(mixed.taken.?);
    try t.expectEqual(ir.Kind.select, mixed.code[1].kind);
    try t.expect(plan(&.{ 0xea01_001f, 0x5400_0040 }) == null); // Z is dynamic
    try t.expect(plan(&.{ 0xeb05_00bf, 0xf940_0020, 0x5400_0040 }) == null);
}

test "a64 jit optimizing compiler: proven bits, widths and bounded windows" {
    try t.expect(plan(&.{ 0xf280_0020, 0x3700_0040 }).?.taken.?); // MOVK X0,#1, TBNZ #0
    try t.expect(plan(&.{ 0xf280_0020, 0xb7f8_0040 }) == null); // untouched bit 63
    try t.expect(plan(&.{ 0x9240_1c20, 0xb6f8_0040 }).?.taken.?); // AND X0,X1,#255
    try t.expect(plan(&.{ 0x1100_0420, 0xb6f8_0040 }).?.taken.?); // W write
    try t.expect(plan(&.{ 0x9100_0420, 0xb6f8_0040 }) == null); // X write
    try t.expect(plan(&.{ 0xd280_0421, 0x1ac1_2002, 0x3600_0042 }).?.taken.?); // W shift by 33
    try t.expect(plan(&.{ 0x1ac1_2002, 0x3600_0042 }) == null); // unknown count
    try t.expect(plan(&.{ 0x9b01_0803, 0xb400_0043 }) == null); // dynamic MADD and CBZ
    try t.expectEqual(ir.Kind.copy, plan(&.{ 0xd2c0_0021, 0x9ba1_0803 }).?.code[1].kind); // UMADDL reads W1
    var words = [_]u32{0x9100_0421} ** (ir.limit + 1);
    words[ir.limit - 1] = 0xd280_0000;
    words[ir.limit] = 0xb400_0040;
    try t.expectEqual(ir.limit + 1, plan(&words).?.count());
    words[ir.limit] = 0xeb00_001f;
    try t.expect(plan(&words) == null);
}

test "a64 jit optimizing compiler: prove transformed operands and reject unresolved shifted aliases" {
    for ([_]u32{ 0x8b02_0c20, 0xcb02_0c20 }) |op| {
        // X1 = 3. Adding or subtracting a multiple of eight preserves bit zero.
        try t.expect(plan(&.{ 0xd280_0061, op, 0x3700_0040 }).?.taken.?);
        try t.expect(plan(&.{ 0xd280_0061, op, 0x3718_0040 }) == null); // bit 3 varies
    }
    try t.expect(plan(&.{ 0x8a02_0c20, 0x3600_0040 }).?.taken.?); // AND X0,X1,X2,LSL #3
    try t.expect(plan(&.{ 0xea20_001f, 0x5400_0040 }).?.taken.?); // BICS XZR,X0,X0
    try t.expect(plan(&.{ 0xeb00_041f, 0x5400_0040 }) == null); // CMP X0,X0,LSL #1
    const scaled = plan(&.{ 0xd280_0061, 0x8b21_4c40 }).?; // ADD X0,X2,W1,UXTW #3
    try t.expectEqual(ir.zr, scaled.code[1].rhs);
    try t.expectEqual(24, scaled.code[1].imm);
    try t.expect(plan(&.{ 0x9100_0421, 0x8b22_4020 }).?.code[1].operand.key() != 0); // UXTW
    try t.expect(plan(&.{ 0x9100_0421, 0x8b02_0420 }) == null); // arbitrary LSL
}

test "a64 jit optimizing compiler: failed proof leaves emitter untouched" {
    const jc = @import("../../emu/jitcore.zig");
    // The native reference target has no JIT state or register spill area.
    if (!jc.enabled) return error.SkipZigTest;
    const buf = try t.allocator.create([jc.buf_size]u8);
    defer t.allocator.destroy(buf);
    @memset(buf, 0xa5);
    var block = std.mem.zeroes(@import("../../emu/kwemu.zig").Block);
    block.pc = 0x10000;
    block.end_pc = 0x1000c;
    block.tgen = 1;
    block.n = 3;
    block.ninsn = 3;
    block.mask = 1;
    const at = jit.At{ .b = &block, .k = 0, .pc = block.pc, .self_loop = false };
    var e = jit.Emit{ .buf = buf, .mem32 = false, .pos = 8, .top = 12 };
    // ABI 9 keeps forwarding state in module scratch to stay within the
    // fixed emitter allocation. Exercise the same sentinel on both ABIs.
    const State = if (@hasDecl(jit.Emit, "ModuleState")) jit.Emit.ModuleState else struct {};
    var state: State = .{};
    const end = if (@hasField(jit.Emit, "set_end")) &e.set_end else blk: {
        e.emission = &state;
        break :blk &state.set_end;
    };
    end.* = 8;
    e.x.stale = true;
    const ops = [_]Op{
        O.decode(0xd280_0021, 0).op(), // X1 known
        O.decode(0xeb01_001f, 4).op(), // CMP X0,X1, unknown X0
        O.decode(0x5400_0040, 8).op(),
    };
    const n = window(&ops);
    try t.expectEqual(3, candidate(&ops, n)); // exercise the post-lift rejection
    try t.expect(inspect(&ops, n) == null);
    try t.expectEqual(0, compile(&e, &ops, n, at));
    try t.expect(e.ok and e.x.stale);
    try t.expectEqual(8, e.pos);
    try t.expectEqual(8, end.*);
    if (@hasField(jit.Emit, "emission")) try t.expect(e.emission == &state);
    try t.expectEqual(12, e.top);
    for (buf) |byte| try t.expectEqual(0xa5, byte);
}
