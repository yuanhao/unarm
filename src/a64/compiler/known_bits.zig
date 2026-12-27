// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
//! A bit or zero test sometimes has a fixed answer even when its register
//! is not a constant. Run this pass only for unresolved CBZ/TBZ families.
const ir = @import("ir.zig");

// For each bit: one => definitely set, possible => may be set.
const Bits = struct {
    one: u64 = 0,
    possible: u64 = ir.full,

    fn constant(x: u64) Bits {
        return .{ .one = x, .possible = x };
    }

    fn transfer(v: ir.Value, a: Bits, b: Bits) Bits {
        const unknown = Bits{ .possible = v.mask() };
        switch (v.kind) {
            .literal => return constant(v.imm),
            // Each output bit is monotonic in its input bits. This
            // includes copies of the sign bit in signed bitfields.
            .copy, .band, .bor, .insert, .ubfm, .sbfm, .bfm, .extr => {},
            .lsl, .lsr, .asr, .ror => {
                if (v.amount(b.one) != v.amount(b.possible)) return unknown;
            },
            .bxor => return .{
                .one = ((a.one & ~b.possible) | (b.one & ~a.possible)) & v.mask(),
                .possible = ((a.possible & ~b.one) | (b.possible & ~a.one)) & v.mask(),
            },
            .select => {
                if (v.invert or v.increment) return unknown;
                return .{ .one = (a.one & b.one) & v.mask(), .possible = (a.possible | b.possible) & v.mask() };
            },
            // Carry propagation across unknown bits is not modeled.
            else => return unknown,
        }
        return .{
            .one = v.eval(a.one, b.one, 0),
            .possible = v.eval(a.possible, b.possible, 0),
        };
    }
};

pub noinline fn prove(code: []const ir.Value, guard: ir.Guard) ?bool {
    // At most 12 definitions. Keep scratch proportional to the window
    // rather than the size of the physical register file.
    var versions: [ir.zr + 1]u8 = @splat(0);
    var values: [ir.limit + 2]Bits = undefined;
    values[0] = .{};
    values[1] = Bits.constant(0);
    versions[ir.zr] = 1;
    for (code, 0..) |v, i| {
        if (v.dst == ir.zr) continue;
        const left = values[versions[v.lhs]];
        const right = if (v.rhs == ir.zr and v.kind != .select) Bits.constant(v.imm) else values[versions[v.rhs]];
        values[i + 2] = Bits.transfer(v, left, right);
        versions[v.dst] = @intCast(i + 2);
    }
    return switch (guard) {
        .condition => null,
        .zero => |z| blk: {
            const x = values[versions[z.reg]];
            const mask: u64 = if (z.narrow) ir.word else ir.full;
            if (x.one & mask != 0) break :blk z.nonzero;
            if (x.possible & mask == 0) break :blk !z.nonzero;
            break :blk null;
        },
        .bit_test => |b| blk: {
            const x = values[versions[b.reg]];
            const bit = @as(u64, 1) << b.index;
            if ((x.one ^ x.possible) & bit != 0) break :blk null;
            break :blk (x.one & bit != 0) == b.set;
        },
    };
}
