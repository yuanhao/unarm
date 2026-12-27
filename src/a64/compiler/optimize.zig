// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
//! Forward value numbering and predicate evaluation, then backwards
//! liveness. No instruction reads, emitter state or host calls here.
const ir = @import("ir.zig");
const Value = ir.Value;
const zr = ir.zr;
const bits = @import("known_bits.zig");

const Facts = struct {
    // Version zero denotes an input, n denotes the result of slot n-1.
    version: [zr + 1]u8 = @splat(0),
    // Bit n denotes a possible NZCV value n. A logical test always
    // clears C and V and cannot set N and Z at the same time.
    possible: u16 = 0xffff,

    fn constant(f: *const Facts, code: []const Value, r: u8) ?u64 {
        if (r == zr) return 0;
        const id = f.version[r];
        if (id == 0) return null;
        const def = code[id - 1];
        return if (def.kind == .literal) def.imm else null;
    }

    fn direction(f: *const Facts, code: []const Value, guard: ir.Guard) ?bool {
        return switch (guard) {
            .condition => |mask| if (mask & f.possible == 0) false else if (mask & f.possible == f.possible) true else null,
            .zero => |z| blk: {
                const x = f.constant(code, z.reg) orelse return null;
                const m: u64 = if (z.narrow) ir.word else ir.full;
                break :blk (x & m != 0) == z.nonzero;
            },
            .bit_test => |b| blk: {
                const x = f.constant(code, b.reg) orelse return null;
                break :blk (x & (@as(u64, 1) << b.index) != 0) == b.set;
            },
        };
    }

    fn select(f: *const Facts, v: Value) Value {
        const take = f.direction(&.{}, .{ .condition = @truncate(v.imm) }) orelse {
            if (v.lhs == v.rhs and !v.invert and !v.increment)
                return .{ .kind = .copy, .dst = v.dst, .lhs = v.lhs, .narrow = v.narrow };
            return v;
        };
        if (take) return .{ .kind = .copy, .dst = v.dst, .lhs = v.lhs, .narrow = v.narrow };
        if (v.invert and v.increment) return .{ .kind = .sub, .dst = v.dst, .rhs = v.rhs, .narrow = v.narrow };
        if (v.invert) return .{ .kind = .bxor, .dst = v.dst, .lhs = v.rhs, .imm = ir.full, .narrow = v.narrow };
        return .{ .kind = .add, .dst = v.dst, .lhs = v.rhs, .imm = @intFromBool(v.increment), .narrow = v.narrow };
    }

    fn simplify(f: *const Facts, code: []const Value, original: Value, compact: bool) Value {
        var v = if (original.kind == .select) f.select(original) else original;
        if (v.kind == .literal or v.kind == .select) return v;
        const left = f.constant(code, v.lhs);
        const raw = if (v.rhs == zr) v.imm else f.constant(code, v.rhs);
        const right = if (raw) |x| v.operand.apply(x, v.narrow) else null;
        const factor = f.constant(code, v.factor);
        if (left != null and right != null and factor != null) {
            const result = v.eval(left.?, right.?, factor.?);
            var folded = Value.literal(v.dst, result);
            if (v.flags == .dynamic) {
                folded.flags = .known;
                folded.nzcv = v.conditionCodes(left.?, right.?, result);
            }
            return folded;
        }
        // CMP Rx,Rx is independent of Rx, including W aliases.
        if (v.kind == .sub and v.lhs == v.rhs and v.rhs != zr and v.operand.key() == 0) {
            var zero = Value.literal(v.dst, 0);
            if (v.flags == .dynamic) {
                zero.flags = .known;
                zero.nzcv = 0b0110;
            }
            return zero;
        }
        // BIC(S) Rn,Rn is zero. ORN and EON yield all ones. A shifted
        // alias, even with identical register numbers, is a different value.
        if (v.lhs == v.rhs and v.operand.invert and v.operand.left == 0 and v.operand.right == 0) {
            var folded = Value.literal(v.dst, if (v.kind == .band) 0 else v.mask());
            if (v.flags == .dynamic) {
                folded.flags = .known;
                folded.nzcv = 0b0100;
            }
            return folded;
        }
        // A live dynamic producer is emitted by the lazy-flag backend.
        // Keep both original sources live and in their physical locals.
        if (v.flags == .dynamic or v.kind == .insert or v.kind == .copy) return v;
        if (v.operand.key() != 0 and right != null) {
            v.rhs = zr;
            v.imm = right.? & v.mask();
            v.operand = .{};
        }
        if (v.kind.product()) {
            // MADD Xd,Xn,Xm,Xa has three independent input versions.
            // W multiplicands of a long product ignore their high halves.
            const m: u64 = if (v.kind.signedLong() or v.kind.unsignedLong()) ir.word else v.mask();
            if ((right != null and right.? & m == 0) or (factor != null and factor.? & m == 0)) {
                if (left) |x| return Value.literal(v.dst, x & v.mask());
                return .{ .kind = .copy, .dst = v.dst, .lhs = v.lhs, .narrow = v.narrow };
            }
            if (right != null and factor != null) {
                const delta = v.eval(0, right.?, factor.?);
                v = .{ .kind = .add, .dst = v.dst, .lhs = v.lhs, .narrow = v.narrow, .imm = delta };
            }
        } else if (v.kind.shift()) {
            if (left != null and left.? & v.mask() == 0) return Value.literal(v.dst, 0);
            if (right) |count| {
                v.rhs = zr;
                v.imm = v.amount(count);
                if (v.imm == 0) v.kind = .copy;
            }
        } else if (v.kind == .bfm) {
            // A BFI into a cleared field no longer reads its destination.
            if (left != null and left.? & v.mask() & ~v.field() == 0) {
                v.kind = .ubfm;
                v.lhs = v.rhs;
                v.rhs = zr;
            } else if (right) |source| {
                const x = v.eval(0, source, 0);
                if (x == 0 or x == v.field()) {
                    v = .{ .kind = if (x == 0) .band else .bor, .dst = v.dst, .lhs = v.lhs, .imm = if (x == 0) ~v.field() else x, .narrow = v.narrow };
                }
            }
        } else if (v.operand.key() == 0 and v.kind != .ubfm and v.kind != .sbfm and v.kind != .extr) {
            if (right != null and (v.rhs == zr or !compact or right.? +% 64 < 128)) {
                v.rhs = zr;
                v.imm = right.? & v.mask();
            } else if (left != null and v.kind != .sub and (!compact or left.? +% 64 < 128)) {
                v.lhs = v.rhs;
                v.rhs = zr;
                v.imm = left.? & v.mask();
            }
            if (v.rhs == zr) {
                if ((v.kind == .band or v.kind == .mul) and v.imm == 0) return Value.literal(v.dst, 0);
                if (v.kind == .bor and v.imm == v.mask()) return Value.literal(v.dst, v.imm);
                const identity: u64 = switch (v.kind) {
                    .band => v.mask(),
                    .mul => 1,
                    else => 0,
                };
                if (v.imm == identity) v.kind = .copy;
                if (v.kind == .mul and v.imm & (v.imm - 1) == 0) {
                    v.kind = .lsl;
                    v.imm = @ctz(v.imm);
                }
                if (v.kind == .band and v.imm <= ir.word) v.narrow = false;
            } else if (v.lhs == v.rhs) {
                if (v.kind == .bxor) return Value.literal(v.dst, 0);
                if (v.kind == .band or v.kind == .bor) {
                    v.kind = .copy;
                    v.rhs = zr;
                }
            }
        }
        if (v.kind == .copy) return v;
        v.left_version = f.version[v.lhs];
        v.right_version = f.version[v.rhs];
        v.factor_version = f.version[v.factor];
        for (code, 0..) |p, j| {
            if (p.kind == v.kind and p.lhs == v.lhs and p.rhs == v.rhs and
                p.operand.key() == v.operand.key() and
                p.factor == v.factor and p.factor_version == v.factor_version and
                p.left_version == v.left_version and p.right_version == v.right_version and
                p.imm == v.imm and p.narrow == v.narrow and p.pre == v.pre and p.right == v.right and p.post == v.post and
                p.flags == .none and f.version[p.dst] == j + 1)
                return .{ .dst = v.dst, .kind = .copy, .lhs = p.dst };
        }
        return v;
    }
};

/// First identify flag writes that can be treated as ordinary arithmetic.
/// A conditional read between two producers keeps the earlier flags live.
fn markFlags(code: []Value) void {
    var live = true;
    var k = code.len;
    while (k != 0) {
        k -= 1;
        const v = &code[k];
        if (v.flags != .none) {
            if (!live) v.flags = .none;
            live = false;
        }
        if (v.kind == .select) live = true;
    }
}

pub fn run(block: *ir.Block, compact: bool) void {
    const code = block.code[0..block.len];
    markFlags(code);
    var facts: Facts = .{};
    for (code, 0..) |*slot, i| {
        const v = facts.simplify(code[0..i], slot.*, compact);
        slot.* = v;
        if (v.dst != zr) facts.version[v.dst] = @intCast(i + 1);
        switch (v.flags) {
            .dynamic => facts.possible = if (v.kind == .band) ir.logical_flags else 0xffff,
            .known => facts.possible = @as(u16, 1) << v.nzcv,
            .none => {},
        }
    }
    if (block.guard) |guard| {
        block.taken = facts.direction(code, guard);
        if (block.taken == null and guard != .condition) block.taken = bits.prove(code, guard);
    }
    // Every architectural output is observable on both outgoing edges.
    // Once selects have folded an earlier flag write may also be dead.
    markFlags(code);
    var live: u32 = 0xffff_ffff;
    var k = code.len;
    while (k != 0) {
        k -= 1;
        const v = &code[k];
        if (v.flags == .none and (live & ir.bit(v.dst) == 0 or
            (v.kind == .copy and v.lhs == v.dst and !v.narrow))) continue;
        v.keep = true;
        live = (live & ~ir.bit(v.dst)) | v.reads();
    }
}
