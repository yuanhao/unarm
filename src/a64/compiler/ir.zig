// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
//! UnoARM's local IR. One slot per guest instruction, including eliminated
//! writes. A flag producer can have two results even when Rd is XZR.
//! Only the lifter and backend know how the decoder packs operands.

pub const limit = 12;
pub const zr = 32; // 31 is SP, never an alias for XZR.
pub const full = ~@as(u64, 0);
pub const word = 0xffff_ffff;
pub const Kind = enum { literal, copy, insert, add, sub, mul, band, bor, bxor, ubfm, sbfm, select };
pub const Flags = enum { none, dynamic, known };

pub fn bit(r: u8) u32 {
    return if (r == zr) 0 else @as(u32, 1) << @intCast(r);
}

pub fn holds(mask: u16, nzcv: u4) bool {
    return mask & (@as(u16, 1) << nzcv) != 0;
}

pub const Value = struct {
    imm: u64 = 0,
    dst: u8,
    lhs: u8 = zr,
    // XZR also denotes the zero immediate in binary operations.
    rhs: u8 = zr,
    kind: Kind,
    narrow: bool = false,
    left_version: u8 = 0,
    right_version: u8 = 0,
    keep: bool = false,
    flags: Flags = .none,
    nzcv: u4 = 0,
    // MOVK inserts a halfword. Bitfields use pre-normalized left,
    // right and final left shifts. Select uses a truth mask in imm.
    half: u16 = 0,
    pre: u6 = 0,
    right: u6 = 0,
    post: u6 = 0,
    invert: bool = false,
    increment: bool = false,

    pub fn literal(dst: u8, imm: u64) Value {
        return .{ .dst = dst, .kind = .literal, .imm = imm };
    }
    pub fn mask(v: Value) u64 {
        return if (v.narrow) word else full;
    }
    pub fn inserted(v: Value) u64 {
        return @as(u64, v.half) << v.pre;
    }
    pub fn reads(v: Value) u32 {
        return bit(v.lhs) | bit(v.rhs);
    }
    pub fn eval(v: Value, l: u64, r: u64) u64 {
        return (switch (v.kind) {
            .literal => v.imm,
            .copy => l,
            .insert => (l & v.imm) | v.inserted(),
            .add => l +% r,
            .sub => l -% r,
            .mul => l *% r,
            .band => l & r,
            .bor => l | r,
            .bxor => l ^ r,
            .ubfm => ((l << v.pre) >> v.right) << v.post,
            .sbfm => @as(u64, @bitCast(@as(i64, @bitCast(l << v.pre)) >> v.right)) << v.post,
            .select => unreachable, // resolved by the flag dataflow pass
        }) & v.mask();
    }

    /// ARM subtraction sets C on *no* borrow. All sign tests use guest
    /// width, including a W result observed later through an X register.
    pub fn conditionCodes(v: Value, left: u64, right: u64, result: u64) u4 {
        const a = left & v.mask();
        const b = right & v.mask();
        const sign = (v.mask() >> 1) + 1;
        const carry = switch (v.kind) {
            .add => result < a,
            .sub => a >= b,
            .band => false,
            else => unreachable,
        };
        const overflow = switch (v.kind) {
            .add => ~(a ^ b) & (a ^ result) & sign != 0,
            .sub => (a ^ b) & (a ^ result) & sign != 0,
            .band => false,
            else => unreachable,
        };
        return (@as(u4, @intFromBool(result & sign != 0)) << 3) |
            (@as(u4, @intFromBool(result == 0)) << 2) |
            (@as(u4, @intFromBool(carry)) << 1) | @as(u4, @intFromBool(overflow));
    }
};

/// A conditional exit always ends a window. Even when its direction is
/// proven, the region dispatcher owns PC selection, polling and refunds.
pub const Guard = union(enum) {
    condition: u16,
    zero: struct { reg: u8, narrow: bool, nonzero: bool },
    bit_test: struct { reg: u8, index: u6, set: bool },
};

pub const Block = struct {
    code: [limit]Value = undefined,
    len: usize = 0,
    guard: ?Guard = null,
    taken: ?bool = null,

    pub fn count(b: *const Block) usize {
        return b.len + @as(usize, @intFromBool(b.guard != null));
    }
};

comptime {
    // The Linux embedding has a 16 KiB stack shared with the caller.
    if (@sizeOf(Block) > 512) @compileError("review compiler scratch space");
}
