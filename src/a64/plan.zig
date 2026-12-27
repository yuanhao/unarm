// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
//! Dispatch plan built once per decoded block. Every operation keeps an
//! independent entry point for hand-backs, side exits and exact faults.
const ops = @import("ops.zig");
const H = ops.H;
pub const kinds = @typeInfo(H).@"enum".fields.len;
// Limit the set to frequent integer, memory and branch combinations.
// No guest addresses or instruction bytes are part of the selection.
pub const Pair = struct { H, H };
// Two inline handlers per pair can make this switch the most expensive
// function in the engine to compile. Budget specialization here, before
// building the decoder table. A miss then costs one ordinary dispatch,
// with no runtime pair test, helper call, or loss of a legal entry point.
const shared = @import("common.zig").smp;
pub const pairs = if (@import("kwemu_options").full_pairs)
    primary ++ shared_pairs ++ extended
else if (shared)
    primary ++ shared_pairs
else
    primary;
const primary = [_]Pair{
    .{ .adds_i, .bcond_x },
    .{ .adds_rr, .bcond_x },
    .{ .ands_i, .bcond_x },
    .{ .ands_r, .bcond_x },
    .{ .addsubs_r, .bcond_x },
    .{ .ldr64_i, .ldr64_i },
    .{ .ldp64, .ldp64 },
    .{ .mov, .mov },
    .{ .movi, .ldr64_i },
    .{ .ldr64_i, .add_i },
    .{ .add_i, .adds_rr },
    .{ .ldr64_i, .cbz_x },
    .{ .nop, .br },
    .{ .add_i, .add_i },
    .{ .stp64, .stp64 },
    .{ .ldr64_i, .adds_rr },
    .{ .mov, .bl },
    .{ .cbz_x, .ldr64_i },
    .{ .add_i, .adds_i },
    .{ .ldr64_i, .movi },
    .{ .stp64, .add_i },
    .{ .str64_i, .ldr64_i },
    .{ .str64_i, .str64_i },
    .{ .movi, .movi },
    .{ .mov, .movi },
    .{ .tbz_x, .ldr64_i },
    .{ .bcond_x, .ldr64_i },
    .{ .movi, .mov },
    .{ .nop, .movi },
    .{ .cbz_x, .movi },
    .{ .ldr64_i, .adds_i },
    .{ .movi, .movk },
    .{ .add_i, .logic_r },
    .{ .tbz_x, .movi },
    .{ .movi, .bl },
    .{ .mov, .br },
};
// Kernel builds inline dispatch into the tier loop. Cover common flag,
// branch, load and store sequences without widening the standalone loop.
const shared_pairs = [_]Pair{
    .{ .adds_i, .ccmp },
    .{ .ldr64_i, .add_rr },
    .{ .adds_rr, .bcond },
    .{ .adds_i, .bcond },
    .{ .ubfm, .adds_i },
    .{ .ldr8_i, .adds_i },
    .{ .add_i, .str64_i },
    .{ .ldr32_i, .cbz_x },
    .{ .stp64, .mov },
    .{ .add_i, .str32_i },
    .{ .ldr64_i, .str64_i },
    .{ .add_i, .stp64 },
    .{ .adds_rr, .movi },
    .{ .add_i, .mov },
    .{ .cbz_x, .ldr32_i },
    .{ .add_i, .br },
    .{ .str64_i, .movi },
    .{ .ldp64, .ldp64_w },
    .{ .mov, .add_i },
    .{ .movi, .add_i },
    .{ .ldr64_i, .mov },
    .{ .add_i, .movi },
    .{ .ldr64_i, .ldr32_i },
    .{ .ldr8_i, .tbz_x },
    .{ .ldr8_i, .cbz_x },
    .{ .ldr32_i, .ldr64_i },
    .{ .nop, .ldr64_i },
    .{ .ldr32_i, .add_i },
};
const extended = [_]Pair{
    .{ .mov, .ldr64_i },
    .{ .ldr32_i, .logic_r },
    .{ .adds_rr, .ldr64_i },
    .{ .nop, .add_i },
    .{ .adds_i, .ldr64_i },
    .{ .ldp64, .add_i },
    .{ .ldr64_i, .ldr8_i },
    .{ .logic_i, .adds_i },
    .{ .adds_rr, .ldr32_i },
    .{ .add_i, .nop },
    .{ .add_i, .ldr64_i },
    .{ .ldr32_i, .adds_rr },
    .{ .adds_i, .add_i },
    .{ .adds_i, .adds_i },
    .{ .ldr32_i, .adds_i },
    .{ .ldr64_i, .blr },
    .{ .nop, .stp64_w },
    .{ .adds_rr, .add_i },
    .{ .ldr32_i, .ldr32_i },
    .{ .ldr64_i, .ldp64 },
    .{ .adds_i, .movi },
    .{ .tbz_x, .ldr32_i },
    .{ .ldr64_i, .logic_i },
    .{ .ldr32_i, .tbz_x },
    .{ .mov, .stp64 },
    .{ .adds_rr, .mov },
    .{ .str64_i, .add_i },
    .{ .ldp64, .ldr64_i },
    .{ .ldr64_i, .logic_r },
    .{ .ldr64_i, .tbz_x },
    .{ .logic_r, .ldr32_i },
    .{ .adds_i, .csel },
    .{ .adds_i, .ldr32_i },
    .{ .ldr32_i, .ands_i },
    .{ .cbz_x, .add_i },
    .{ .cbz_x, .mov },
    .{ .ubfm, .add_i },
    .{ .mov, .ldp64 },
    .{ .adds_rr, .csel },
    .{ .cbz_x, .ldr8_i },
    .{ .logic_r, .logic_r },
    .{ .ldr64_i, .stp64 },
    .{ .add_rr, .adds_rr },
    .{ .add_rr, .add_rr },
    .{ .add_rr, .add_i },
    .{ .adds_i, .mov },
    .{ .add_i, .logic_i },
    .{ .logic_i, .adds_rr },
    .{ .add_rr, .adds_i },
    .{ .add_i, .bl },
    .{ .ldr64_i, .ubfm },
    .{ .add_i, .ldr32_r },
    .{ .str64_i, .cbz_x },
    .{ .add_i, .add_rr },
    .{ .mov, .logic_r },
    .{ .movi, .adds_rr },
    .{ .movi, .ldr8_i },
    .{ .movi, .ldr32_i },
    .{ .ldr32_i, .logic_i },
    .{ .mov, .str64_i },
    .{ .mov, .cbz_x },
    .{ .logic_i, .ldr64_i },
    .{ .ldr16_i, .adds_i },
    .{ .str32_i, .ldr64_i },
    .{ .logic_r, .bl },
    .{ .str64_i, .mov },
    .{ .mov, .bcond_x },
    .{ .add_i, .ldr32_i },
    .{ .logic_i, .addsub_r },
    .{ .movi, .stp64 },
    .{ .movi, .str32_i },
    .{ .add_i, .cbz_x },
    .{ .str32_i, .bcond_x },
    .{ .ands_i, .bcond },
    .{ .add_i, .bcond_x },
    .{ .ldr32_i, .movi },
    .{ .movi, .str64_i },
    .{ .movi, .ldr32_r },
};
const tags = blk: {
    @setEvalBranchQuota(16000);
    var result: [kinds][kinds]u8 = undefined;
    for (0..kinds) |i| result[i] = @splat(i);
    for (pairs, 0..) |pair, k| {
        // PC reconstruction and code validation must see folded jumps.
        switch (pair[0]) {
            .b_f, .bl_f, .goto, .generic, .b, .bl, .br, .blr, .bcond, .cbz, .tbz => @compileError("invalid dispatch group leader"),
            else => {},
        }
        const entry = &result[@intFromEnum(pair[0])][@intFromEnum(pair[1])];
        if (entry.* != @intFromEnum(pair[0])) @compileError("duplicate dispatch group");
        entry.* = kinds + k;
    }
    break :blk result;
};
// A compare (SUBS with a discarded result) before a conditional exit.
comptime {
    if (pairs[0][0] != .adds_i or pairs[1][0] != .adds_rr or pairs[2][0] != .ands_i)
        @compileError("missing flag group");
    for (pairs[0..3]) |p| if (p[1] != .bcond_x) @compileError("missing conditional exit");
}
// A load can feed the left operand of a subsequent CMP directly.
// Each load has two tags, one for each comparison operand form.
pub const loads = [_]H{ .ldr64_i, .ldr32_i, .ldr8_i };
pub const forwarded = kinds + pairs.len;
pub const cmp_i = forwarded + 2 * loads.len;
pub const cmp_r = cmp_i + 1;
pub const eq_i = cmp_r + 1;
pub const eq_r = eq_i + 1;
/// Only newly decoded, nonempty blocks. A pair still occupies both
/// original slots. At a stop, the cursor points at the exact faulting
/// instruction, including when the preceding slot also starts a pair.
pub fn plan(items: []ops.Op) void {
    build(items, false);
}

// A compiler scan restores the architectural tags. If the interpreter
// later resumes this block, rebuild its groups once for the current
// stream. It may now be shorter or start in the tenured ring.
pub noinline fn restore(items: []ops.Op) void {
    build(items, true);
}

inline fn build(items: []ops.Op, comptime restoring: bool) void {
    var prev = @intFromEnum(items[0].h);
    for (1..items.len) |i| {
        const cur = @intFromEnum(items[i].h);
        const first = &items[i - 1];
        var t = tags[prev][cur];
        if (t == kinds and first.a == ops.zr and first.e == 1) t = cmp_i;
        if (t == kinds + 1 and first.a == ops.zr and first.g & 1 != 0) t = cmp_r;
        if (t >= cmp_i and i >= 2) {
            // A failed B.EQ falls directly into another CMP. Both kinds
            // of CMP overwrite all flags without reading them or faulting.
            // Mark the earlier pair only while both pairs are in this plan.
            if (i >= 3) {
                const earlier = &items[i - 3];
                const producer = @intFromEnum(earlier.h);
                if (producer >= cmp_i and producer <= cmp_r and @as(u16, @truncate(items[i - 2].aux())) == ops.condMask(0) and first.b == earlier.b)
                    earlier.h = @enumFromInt(eq_i + (producer - cmp_i));
            }
            const load = &items[i - 2];
            if (load.a == first.b and load.a != ops.zr) {
                const producer = original[@intFromEnum(load.h)];
                inline for (loads, 0..) |h, k| {
                    if (producer == @intFromEnum(h)) load.h = @enumFromInt(forwarded + 2 * k + (t - cmp_i));
                }
            }
        }
        // The decoder knows the position of a followed branch. On
        // re-entry find it by its displacement instead. Validation and
        // precise fault recovery need to see the branch at that slot.
        if (restoring and ops.isSide(first.h) and (first.f | first.g) != 0) t = prev;
        first.h = @enumFromInt(t);
        prev = cur;
    }
}
const original = blk: {
    var base: [eq_r + 1]u8 = undefined;
    for (0..kinds) |i| base[i] = i;
    for (pairs, 0..) |pair, k| base[kinds + k] = @intFromEnum(pair[0]);
    for (loads, 0..) |h, k| {
        base[forwarded + k * 2] = @intFromEnum(h);
        base[forwarded + k * 2 + 1] = @intFromEnum(h);
    }
    base[cmp_i] = @intFromEnum(H.adds_i);
    base[cmp_r] = @intFromEnum(H.adds_rr);
    base[eq_i] = @intFromEnum(H.adds_i);
    base[eq_r] = @intFromEnum(H.adds_rr);
    break :blk base;
};
pub fn canonical(h: H) H {
    return @enumFromInt(original[@intFromEnum(h)]);
}

/// Expansion is idempotent. Only handler bytes are restored. The raw
/// instruction guard, operands and instruction indices stay unchanged.
pub noinline fn expand(items: []ops.Op) void {
    for (items) |*op| op.h = @enumFromInt(original[@intFromEnum(op.h)]);
}
