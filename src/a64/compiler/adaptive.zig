// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
//! Reconsider an active self-loop after a batch of interpreted passes.
//! A fresh decode always gets the ordinary countdown so short loops do
//! not start with artificial heat or change block replacement priority.
const O = @import("../ops.zig");
const baseline = @import("baseline.zig");
const jc = @import("../../emu/jitcore.zig");
const Block = @import("../../emu/kwemu.zig").Block;

pub const interval = 8192;

/// No credit for decoding, hitting the same virtual address, or leaving a
/// loop. On a real back edge, request compilation at the next safe entry.
/// This never runs halfway through a block or on a compiled hand-back.
pub noinline fn observe(st: *const jc.State, b: *Block, all: []const O.Op, comptime original: anytype) void {
    const s = b.jx.st;
    if (s == jc.never or s >= jc.compiled) return;
    const spent = st.threshold -| s;
    if (spent < interval) return;
    const target = budget(st, b, all, original);
    if (target < st.threshold and spent >= target) b.jx.st = 1;
}

pub fn budget(st: *const jc.State, b: *const Block, all: []const O.Op, comptime original: anytype) u32 {
    const normal = st.threshold;
    // Preserve forced eager, interpreter-only and low-threshold test hosts.
    if (normal <= 8192 or st.caps & (jc.cap_available | jc.cap_eager) != jc.cap_available or
        all.len < 2 or all.len > baseline.limit or all[all.len - 1].imm != b.pc) return normal;
    if (!baseline.accepts(all, original)) return normal;
    return admission(normal, all.len, st.compiles, st.evictions, st.entries, st.handbacks);
}

// Use existing cumulative per-CPU feedback. When code churn or hand-backs dominate,
// stop admitting new modules early. Existing countdowns never move backwards.
// The normal threshold already reflects host compilation cost.
pub fn admission(normal: u32, length: usize, installed: u64, evicted: u64, entries: u64, returned: u64) u32 {
    if (installed >= 32 and evicted > installed / 4) return normal;
    if (entries >= 64 and returned > entries / 2) return normal;
    const shift: u5 = if (length <= 6) 4 else if (length <= 12) 3 else 2;
    return @min(normal, @max(8192, normal >> shift));
}
