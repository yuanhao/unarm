// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
//! Local integer compiler. The IR covers only side-effect-free GPR operations.
//! A memory access, flag producer/consumer, vector op, helper or branch ends
//! the window. Every register is observable at that boundary. Decoded ops
//! remain immutable, including when a region has multiple entry points.

const compact = @import("kwemu_options").compact_a64;
const O = @import("../ops.zig");
const cm = @import("common.zig");
const Emit = @import("emit.zig").Emit;
const W = @import("../../emu/jitcore.zig").W;
const zr = O.zr;
const full = ~@as(u64, 0);
const word = 0xffff_ffff;
const limit = 12;

pub fn window(all: []const O.Op) usize {
    var n: usize = 0;
    for (all[0..@min(limit, all.len)]) |o| {
        switch (o.h) {
            .movi, .movk, .mov, .add_i, .logic_i, .add_rr => {},
            .logic_r => if (o.d != 0 or o.e != 0 or o.imm != full or o.g & 4 != 0) break,
            else => break,
        }
        // MOV also represents TPIDR_EL0 transfers. Only integer slots have
        // entries in the version table and GPR liveness mask.
        if (o.a > zr or o.b > zr or o.c > zr) break;
        n += 1;
    }
    return n;
}

const Kind = enum { literal, copy, insert, add, sub, band, bor, bxor };
fn logic(g: u8) Kind {
    return switch (g & 3) {
        1 => .band,
        2 => .bxor,
        3 => .bor,
        else => unreachable,
    };
}
fn bit(r: u8) u32 {
    return if (r == zr) 0 else @as(u32, 1) << @intCast(r);
}

// A missing right register denotes an immediate. W results are always
// zero-extended, including moves that alias the destination.
const Value = struct {
    imm: u64 = 0,
    dst: u8,
    lhs: u8 = zr,
    rhs: u8 = zr,
    kind: Kind,
    narrow: bool = false,
    left_version: u8 = 0,
    right_version: u8 = 0,
    keep: bool = false,

    fn literal(dst: u8, imm: u64) Value {
        return .{ .dst = dst, .kind = .literal, .imm = imm };
    }
    fn decode(o: O.Op) Value {
        return switch (o.h) {
            .movi => literal(o.a, o.imm),
            // MOVK holds the preservation mask. Its inserted bits are kept
            // in the original op, also available at instruction selection.
            .movk => .{ .dst = o.a, .lhs = o.a, .kind = .insert, .imm = o.imm },
            .mov => .{ .dst = o.a, .lhs = o.b, .kind = .band, .imm = o.imm },
            .add_i, .logic_i => .{ .dst = o.a, .lhs = o.b, .kind = if (o.h == .add_i) .add else logic(o.e), .imm = o.imm, .narrow = o.d != 0 },
            .add_rr, .logic_r => .{ .dst = o.a, .lhs = o.b, .rhs = o.c, .kind = if (o.h == .logic_r) logic(o.g) else if (o.g & 1 != 0) .sub else .add, .narrow = o.g & 8 != 0 },
            else => unreachable,
        };
    }
    fn mask(v: Value) u64 {
        return if (v.narrow) word else full;
    }
    fn inserted(o: O.Op) u64 {
        return (@as(u64, o.e) | (@as(u64, o.f) << 8)) << @intCast(o.d);
    }
    fn eval(v: Value, l: u64, r: u64, o: O.Op) u64 {
        return (switch (v.kind) {
            .literal => v.imm,
            .copy => l,
            .insert => (l & r) | inserted(o),
            .add => l +% r,
            .sub => l -% r,
            .band => l & r,
            .bor => l | r,
            .bxor => l ^ r,
        }) & v.mask();
    }
    // No instruction may inspect the intermediate result. A W write
    // followed by an X operation truncates in the middle and cannot merge.
    fn combine(v: *Value, next: Value) bool {
        if (!next.keep or next.lhs != v.dst or next.dst != v.dst or
            next.kind != v.kind or next.rhs != zr or v.rhs != zr or
            (v.narrow and !next.narrow)) return false;
        v.imm = switch (v.kind) {
            .add => v.imm +% next.imm,
            .sub => v.imm +% next.imm,
            .band => v.imm & next.imm,
            .bor => v.imm | next.imm,
            .bxor => v.imm ^ next.imm,
            else => return false,
        };
        v.narrow = next.narrow;
        v.imm &= v.mask();
        return true;
    }
    fn reads(v: Value) u32 {
        return bit(v.lhs) | bit(v.rhs);
    }
    fn emit(v: Value, e: *Emit, o: O.Op, forwarded: bool) void {
        if (v.kind == .literal) return e.k64(v.imm);
        if (!forwarded) cm.get(e, v.lhs);
        if (v.kind != .copy) {
            if (v.rhs == zr) e.k64(v.imm) else cm.get(e, v.rhs);
            e.op(switch (v.kind) {
                .add => W.i64_add,
                .sub => W.i64_sub,
                .insert, .band => W.i64_and,
                .bor => W.i64_or,
                .bxor => W.i64_xor,
                else => unreachable,
            });
            if (v.kind == .insert) {
                e.k64(inserted(o));
                e.op(W.i64_or);
            }
        }
        if (v.narrow) {
            e.op(W.i32_wrap);
            e.op(W.i64_ext_u);
        }
    }
};

const IR = struct {
    code: [limit]Value = undefined,
    // Zero denotes an input. Subsequent versions name the defining op + 1.
    version: [zr + 1]u8 = @splat(0),

    fn constant(ir: *const IR, r: u8) ?u64 {
        if (r == zr) return 0;
        const id = ir.version[r];
        if (id == 0) return null;
        const def = ir.code[id - 1];
        return if (def.kind == .literal) def.imm else null;
    }
    fn simplify(ir: *const IR, o: O.Op, i: usize) Value {
        var v = Value.decode(o);
        if (v.kind == .literal) return v;
        const left = ir.constant(v.lhs);
        const right = if (v.rhs == zr) v.imm else ir.constant(v.rhs);
        if (left != null and right != null) return Value.literal(v.dst, v.eval(left.?, right.?, o));
        if (v.kind == .insert) return v;
        // Preserve the cheap local.get when substituting a wide literal
        // would duplicate a multi-byte constant already resident in a local.
        if (right != null and (v.rhs == zr or !compact or right.? +% 64 < 128)) {
            v.rhs = zr;
            v.imm = right.? & v.mask();
        } else if (left != null and v.kind != .sub and (!compact or left.? +% 64 < 128)) {
            v.lhs = v.rhs;
            v.rhs = zr;
            v.imm = left.? & v.mask();
        }
        if (v.rhs == zr) {
            if (v.kind == .band and v.imm == 0) return Value.literal(v.dst, 0);
            if (v.kind == .bor and v.imm == v.mask()) return Value.literal(v.dst, v.imm);
            if (v.imm == (if (v.kind == .band) v.mask() else @as(u64, 0))) v.kind = .copy;
            if (v.kind == .band and v.imm <= word) v.narrow = false;
        } else if (v.lhs == v.rhs) {
            if (v.kind == .sub or v.kind == .bxor) return Value.literal(v.dst, 0);
            if (v.kind == .band or v.kind == .bor) {
                v.kind = .copy;
                v.rhs = zr;
            }
        }
        v.left_version = ir.version[v.lhs];
        v.right_version = ir.version[v.rhs];
        // Reuse a result only while both source versions AND its physical
        // destination still match. No virtual spill slots or parallel copies.
        if (v.kind != .copy) {
            for (ir.code[0..i], 0..) |p, j| {
                if (p.kind == v.kind and p.lhs == v.lhs and p.rhs == v.rhs and
                    p.left_version == v.left_version and p.right_version == v.right_version and
                    p.imm == v.imm and p.narrow == v.narrow and ir.version[p.dst] == j + 1)
                    return .{ .dst = v.dst, .kind = .copy, .lhs = p.dst };
            }
        }
        return v;
    }
    fn build(ir: *IR, ops: []const O.Op) void {
        for (ops, 0..) |o, i| {
            const v = ir.simplify(o, i);
            ir.code[i] = v;
            if (v.dst != zr) ir.version[v.dst] = @intCast(i + 1);
        }
        var live: u32 = 0xffff_ffff;
        var k = ops.len;
        while (k != 0) {
            k -= 1;
            const v = &ir.code[k];
            if (live & bit(v.dst) == 0 or (v.kind == .copy and v.lhs == v.dst and !v.narrow)) continue;
            v.keep = true;
            live = (live & ~bit(v.dst)) | v.reads();
        }
    }
};

// Fixed storage, off the recursive emission path. A single-use result can
// stay on the Wasm operand stack. Tee when its local remains observable.
pub noinline fn compile(e: *Emit, ops: []const O.Op) void {
    var ir: IR = .{};
    ir.build(ops);
    var forwarded = false;
    var i: usize = 0;
    while (i < ops.len) : (i += 1) {
        var v = ir.code[i];
        if (!v.keep) continue;
        if (compact) {
            while (i + 1 < ops.len and v.combine(ir.code[i + 1])) i += 1;
        }
        v.emit(e, ops[i], forwarded);
        forwarded = false;
        if (i + 1 < ops.len) {
            const next = ir.code[i + 1];
            if (next.keep and next.lhs == v.dst) {
                if (next.dst != v.dst or next.rhs == v.dst) e.tee(cm.local(v.dst));
                forwarded = true;
                continue;
            }
        }
        cm.set(e, v.dst);
    }
}
