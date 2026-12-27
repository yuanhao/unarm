// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
//! UnoARM's local IR. One slot per guest instruction, including eliminated
//! writes. A flag producer can have two results even when Rd is XZR.
//! Only the lifter and backend know how the decoder packs operands.

pub const limit = 12;
pub const zr = 32; // 31 is SP, never an alias for XZR.
pub const full = ~@as(u64, 0);
pub const word = 0xffff_ffff;
pub const logical_flags: u16 = (1 << 0) | (1 << 4) | (1 << 8);
pub const Kind = enum {
    literal,
    copy,
    insert,
    add,
    sub,
    mul,
    band,
    bor,
    bxor,
    ubfm,
    sbfm,
    select,
    bfm,
    extr,
    lsl,
    lsr,
    asr,
    ror,
    madd,
    msub,
    smaddl,
    smsubl,
    umaddl,
    umsubl,

    pub fn shift(k: Kind) bool {
        return switch (k) {
            .lsl, .lsr, .asr, .ror => true,
            else => false,
        };
    }

    pub fn product(k: Kind) bool {
        return switch (k) {
            .madd, .msub, .smaddl, .smsubl, .umaddl, .umsubl => true,
            else => false,
        };
    }

    pub fn subtract(k: Kind) bool {
        return k == .msub or k == .smsubl or k == .umsubl;
    }

    pub fn signedLong(k: Kind) bool {
        return k == .smaddl or k == .smsubl;
    }

    pub fn unsignedLong(k: Kind) bool {
        return k == .umaddl or k == .umsubl;
    }
};
pub const Flags = enum { none, dynamic, known };

pub fn bit(r: u8) u32 {
    return if (r == zr) 0 else @as(u32, 1) << @intCast(r);
}

pub fn holds(mask: u16, nzcv: u4) bool {
    return mask & (@as(u16, 1) << nzcv) != 0;
}

/// A register operand can be shifted, extended or rotated before the
/// binary operation. A logical complement applies after the transform.
/// Keep it on the consuming instruction so fault/exit indices stay exact.
pub const Operand = packed struct(u16) {
    left: u6 = 0,
    right: u6 = 0,
    signed: bool = false,
    rotate: bool = false,
    invert: bool = false,
    reserved: u1 = 0,

    pub fn key(m: Operand) u16 {
        return @bitCast(m);
    }

    pub fn apply(m: Operand, x: u64, narrow: bool) u64 {
        if (m.key() == 0) return x;
        const shifted = if (m.rotate) blk: {
            const mask: u64 = if (narrow) word else full;
            const back: u6 = (0 -% m.right) & (if (narrow) @as(u6, 31) else 63);
            break :blk (((x & mask) >> m.right) | (x << back)) & mask;
        } else if (m.signed)
            @as(u64, @bitCast(@as(i64, @bitCast(x << m.left)) >> m.right))
        else
            (x << m.left) >> m.right;
        return if (m.invert) ~shifted else shifted;
    }
};

pub const Value = struct {
    imm: u64 = 0,
    dst: u8,
    lhs: u8 = zr,
    // XZR also denotes the zero immediate in binary operations.
    rhs: u8 = zr,
    operand: Operand = .{},
    // Three-source products are lhs +/- rhs * factor. Keep the
    // accumulator first so it can arrive on the Wasm operand stack.
    factor: u8 = zr,
    kind: Kind,
    narrow: bool = false,
    left_version: u8 = 0,
    right_version: u8 = 0,
    factor_version: u8 = 0,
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
        return bit(v.lhs) | bit(v.rhs) | bit(v.factor);
    }
    pub fn field(v: Value) u64 {
        return ((full << v.pre) >> v.right) << v.post;
    }
    pub fn amount(v: Value, count: u64) u6 {
        return @truncate(if (v.narrow) count & 31 else count);
    }
    // EXTR is decoded only for a nonzero offset smaller than the width.
    pub fn highShift(v: Value) u6 {
        return v.amount(0 -% @as(u64, v.right));
    }
    pub fn extend(k: Kind, x: u64) u64 {
        if (k.signedLong()) return @bitCast(@as(i64, @as(i32, @bitCast(@as(u32, @truncate(x))))));
        if (k.unsignedLong()) return x & word;
        return x;
    }
    /// r is the transformed operand, also used to calculate carry and
    /// overflow. Known-bit analysis transforms bounds before this step.
    pub fn eval(v: Value, l: u64, r: u64, factor: u64) u64 {
        return (switch (v.kind) {
            .literal => v.imm,
            .copy => l,
            .insert => (l & v.imm) | v.inserted(),
            .add => l +% r,
            .sub => l -% r,
            .mul => l *% r,
            .madd, .msub, .smaddl, .smsubl, .umaddl, .umsubl => blk: {
                const p = extend(v.kind, r) *% extend(v.kind, factor);
                break :blk if (v.kind.subtract()) l -% p else l +% p;
            },
            .band => l & r,
            .bor => l | r,
            .bxor => l ^ r,
            .ubfm => ((l << v.pre) >> v.right) << v.post,
            .sbfm => @as(u64, @bitCast(@as(i64, @bitCast(l << v.pre)) >> v.right)) << v.post,
            .bfm => (l & ~v.field()) | (((r << v.pre) >> v.right) << v.post),
            .extr => (l << v.highShift()) | ((r & v.mask()) >> v.right),
            .lsl => l << v.amount(r),
            .lsr => (l & v.mask()) >> v.amount(r),
            .asr => blk: {
                const x = if (v.narrow) extend(.smaddl, l) else l;
                break :blk @as(u64, @bitCast(@as(i64, @bitCast(x)) >> v.amount(r)));
            },
            .ror => ((l & v.mask()) >> v.amount(r)) | (l << v.amount(0 -% r)),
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
