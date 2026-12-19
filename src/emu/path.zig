// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
//! Alternative control-flow compiler for kwemu. All entries use the same
//! slot ABI as the reference compiler. The instruction emitters, interrupt
//! polls, executable generation checks and fault hand-back are shared.
//! The planner only chooses a layout. Its observations never validate code.
const opts = @import("kwemu_options");
const jc = @import("jitcore.zig");
const W = jc.W;

pub const active = jc.enabled and opts.path_engine != .off;
pub const learns = active and opts.path_learn;
pub const selective = learns and opts.path_selective;
pub const nested = active and opts.path_engine == .structured;

// An interpreted block's unused growth counter holds a target fragment,
// position of a taken side exit (zero for a terminator) and a saturating
// run length. Never consulted on a compiled or discarded block.
const pc_mask = (1 << 20) - 1;
const weight = 1 << 26;
const key_mask = weight - 1;

pub inline fn observe(previous: u32, dest: u64, side: usize) u32 {
    const key = @as(u32, @truncate(dest >> 2)) & pc_mask | (@as(u32, @intCast(side)) << 20);
    if ((previous & key_mask) != key) return weight | key;
    return if (previous >> 26 == 63) previous else previous + weight;
}

pub inline fn stable(hint: u32) bool {
    return hint >= 8 * weight;
}

pub fn prediction(pc: u64, hint: u32) ?u64 {
    if (!stable(hint)) return null;
    return (pc & ~@as(u64, 0x3fffff)) | (@as(u64, hint & pc_mask) << 2);
}

pub inline fn sideIndex(hint: u32) u32 {
    return (hint >> 20) & 63;
}

// The side exit is still evaluated. If the branch goes the other way,
// the common hand-back mechanism resumes at the next op with an exact PC.
pub fn prefix(hint: u32, n: usize) usize {
    if (!stable(hint)) return n;
    const k = sideIndex(hint);
    return if (k > 0 and k + 3 < n) k else n;
}

/// Each member encloses every later member in a loop. The labels of
/// earlier members therefore remain in scope. Odd selectors enter from
/// the kernel (already charged). Even selectors are internal edges and
/// always pass through checkedEntry. Zero is also the fall-through value.
pub fn emit(e: anytype, cpu: anytype, rg: *jc.Region, next: u32, comptime check: anytype, comptime body: anytype) void {
    rg.top = e.nest;
    for (0..rg.n) |m| {
        e.open(W.loop, W.void_t);
        e.open(W.block, W.void_t);
        if (m + 1 < rg.n) {
            e.get(next);
            e.k64(m * 2 + 1);
            e.op(W.i64_gt_u);
            e.op(W.br_if);
            e.uleb(0);
        }
        e.get(next);
        e.k64(m * 2 + 1);
        e.op(W.i64_ne);
        e.open(W.@"if", W.void_t);
        check(e, rg, m);
        e.close();
        e.k64(0);
        e.set(next);
        body(e, cpu, rg, m);
        e.close();
    }
    for (0..rg.n) |_| e.close();
}

/// Resolve a checked edge at compile time. In the compact layout the
/// existing table remains available for back edges and the initial entry.
pub fn jump(e: anytype, rg: *jc.Region, t: usize, next: u32, comptime sync: anytype) bool {
    if (!active or e.v2) return false;
    const label = if (nested) blk: {
        if (t < rg.cur) break :blk rg.top + t + 1;
        if (t != rg.cur + 1) {
            e.k64(2 * t);
            e.set(next);
        }
        break :blk rg.top + rg.cur + 2;
    } else blk: {
        if (t <= rg.cur) return false;
        break :blk rg.top + 2 * (rg.n - t);
    };
    e.site = 2;
    sync(e);
    e.op(W.br);
    e.uleb(e.nest - label);
    return true;
}

test "a64 jit path: observations follow the current run and saturate" {
    const t = @import("std").testing;
    var hint: u32 = 0;
    for (0..7) |_| hint = observe(hint, 0x800000, 63);
    try t.expectEqual(null, prediction(0x801000, hint));
    for (0..128) |_| hint = observe(hint, 0x800000, 63);
    try t.expectEqual(@as(?u64, 0x800000), prediction(0x801000, hint));
    try t.expectEqual(@as(usize, 64), prefix(hint, 64));
    try t.expectEqual(@as(u32, 63), hint >> 26);
    hint = observe(hint, 0x800008, 1);
    try t.expect(!stable(hint));
    for (0..7) |_| hint = observe(hint, 0x800008, 1);
    try t.expectEqual(@as(usize, 1), prefix(hint, 64));
    try t.expect(!stable(observe(hint, 0x800008, 2)));
}
