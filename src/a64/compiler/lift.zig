// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
//! Translate immutable A64 operands. Unknown operations, memory and
//! system registers are hard boundaries. Never skip across a side exit.
const O = @import("../ops.zig");
const ir = @import("ir.zig");
const Value = ir.Value;

comptime {
    if (O.zr != ir.zr or O.sp != 31) @compileError("incompatible register encoding");
}

fn logic(g: u8) ir.Kind {
    return switch (g & 3) {
        1 => .band,
        2 => .bxor,
        3 => .bor,
        else => unreachable,
    };
}

fn operand(o: O.Op) ?ir.Operand {
    if (o.d > 63 or o.e > 63) return null;
    if (o.h == .logic_ror) return .{ .rotate = true, .right = @intCast(o.d), .invert = o.g & 4 != 0 };
    // The decoder expresses unsigned extension and LSR as an arithmetic
    // shift followed by exactly the mask of a logical shift. Permit only
    // that mask or an unmasked signed shift.
    const left: u6 = @intCast(o.d);
    const right: u6 = @intCast(o.e);
    if (o.imm != ir.full and o.imm != (ir.full << left) >> right) return null;
    return .{
        .left = left,
        .right = right,
        .signed = right != 0 and o.imm == ir.full,
        .invert = (o.h == .logic_r or o.h == .ands_r) and o.g & 4 != 0,
    };
}

fn value(o: O.Op) ?Value {
    // MOV is also used for TPIDR_EL0 transfers.
    if (o.a > ir.zr or o.b > ir.zr or o.c > ir.zr) return null;
    return switch (o.h) {
        .movi => Value.literal(o.a, o.imm),
        .movk => .{ .dst = o.a, .lhs = o.a, .kind = .insert, .imm = o.imm, .pre = @intCast(o.d), .half = @as(u16, o.e) | (@as(u16, o.f) << 8) },
        .mov => .{ .dst = o.a, .lhs = o.b, .kind = .band, .imm = o.imm },
        .add_i, .logic_i => .{ .dst = o.a, .lhs = o.b, .kind = if (o.h == .add_i) .add else logic(o.e), .imm = o.imm, .narrow = o.d != 0 },
        .adds_i => .{
            .dst = o.a,
            .lhs = o.b,
            .kind = if (o.e == 0) .add else .sub,
            .imm = (if (o.e == 0) o.imm else ~o.imm) >> @intCast(o.d),
            .narrow = o.d != 0,
            .flags = .dynamic,
        },
        .ands_i => .{ .dst = o.a, .lhs = o.b, .kind = .band, .imm = o.imm, .narrow = o.d != 0, .flags = .dynamic },
        .add_rr, .adds_rr, .addsub_r, .addsubs_r => .{
            .dst = o.a,
            .lhs = o.b,
            .rhs = o.c,
            .operand = if (o.h == .add_rr or o.h == .adds_rr) .{} else operand(o) orelse return null,
            .kind = if (o.g & 1 != 0) .sub else .add,
            .narrow = o.g & 8 != 0,
            .flags = if (o.h == .adds_rr or o.h == .addsubs_r) .dynamic else .none,
        },
        .logic_r, .ands_r, .logic_ror => .{
            .dst = o.a,
            .lhs = o.b,
            .rhs = o.c,
            .operand = operand(o) orelse return null,
            .kind = if (o.h == .ands_r) .band else logic(o.g),
            .narrow = o.g & 8 != 0,
            .flags = if (o.h == .ands_r) .dynamic else .none,
        },
        .ubfm, .sbfm => .{
            .dst = o.a,
            .lhs = o.b,
            .kind = if (o.h == .ubfm) .ubfm else .sbfm,
            .narrow = o.g != 0,
            .pre = @intCast(o.d),
            .right = @intCast(o.e),
            .post = @intCast(o.f),
        },
        .bfm => .{
            .dst = o.a,
            .lhs = o.a, // the untouched bits of the old destination
            .rhs = o.b,
            .kind = .bfm,
            .narrow = o.g != 0,
            .pre = @intCast(o.d),
            .right = @intCast(o.e),
            .post = @intCast(o.f),
        },
        .extr => if (o.b == o.c)
            .{ .dst = o.a, .lhs = o.b, .kind = .ror, .imm = o.d, .narrow = o.e != 0 }
        else
            .{ .dst = o.a, .lhs = o.b, .rhs = o.c, .kind = .extr, .right = @intCast(o.d), .narrow = o.e != 0 },
        .lslv, .lsrv, .asrv, .rorv => .{
            .dst = o.a,
            .lhs = o.b,
            .rhs = o.c,
            .kind = switch (o.h) {
                .lslv => .lsl,
                .lsrv => .lsr,
                .asrv => .asr,
                else => .ror,
            },
            .narrow = o.d != 0,
        },
        .madd, .maddl => if (o.h == .madd and o.d == ir.zr and o.e == 0)
            .{ .dst = o.a, .lhs = o.b, .rhs = o.c, .kind = .mul, .narrow = o.f != 0 }
        else
            .{
                .dst = o.a,
                .lhs = o.d,
                .rhs = o.b,
                .factor = o.c,
                .kind = if (o.h == .madd)
                    (if (o.e == 0) .madd else .msub)
                else if (o.f != 0)
                    (if (o.e == 0) .smaddl else .smsubl)
                else
                    (if (o.e == 0) .umaddl else .umsubl),
                .narrow = o.h == .madd and o.f != 0,
            },
        .csel => .{
            .dst = o.a,
            .lhs = o.b,
            .rhs = o.c,
            .kind = .select,
            .imm = @as(u16, @truncate(o.imm)),
            .invert = o.imm & (1 << 17) != 0,
            .increment = o.imm & (1 << 16) != 0,
            .narrow = o.imm & (1 << 18) != 0,
        },
        else => null,
    };
}

fn guard(o: O.Op) ?ir.Guard {
    return switch (o.h) {
        .bcond, .bcond_x => .{ .condition = @as(u16, o.d) | (@as(u16, o.e) << 8) },
        .cbz, .cbz_x => .{ .zero = .{ .reg = o.a, .narrow = o.e != 0, .nonzero = o.d != 0 } },
        .tbz, .tbz_x => .{ .bit_test = .{ .reg = o.a, .index = @intCast(o.d), .set = o.e != 0 } },
        else => null,
    };
}

pub fn lift(block: *ir.Block, ops: []const O.Op) void {
    while (block.len < @min(ops.len, ir.limit)) : (block.len += 1) {
        block.code[block.len] = value(ops[block.len]) orelse break;
    }
    if (block.len != 0 and block.len < ops.len) block.guard = guard(ops[block.len]);
}
