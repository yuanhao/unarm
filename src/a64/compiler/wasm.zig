// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
//! Select Wasm operations from the optimized IR. Keep original member
//! indices for lazy NZCV, side exits, loop polls and instruction charges.
const ir = @import("ir.zig");
const jit = @import("../jit/emit.zig");
const cm = @import("../jit/common.zig");
const jc = @import("../../emu/jitcore.zig");
const W = jc.W;
const Emit = jit.Emit;

// Combining is legal only before any observer of the intermediate value.
// A W write followed by X arithmetic would lose the middle truncation.
fn combine(v: *ir.Value, next: ir.Value) bool {
    if (!next.keep or next.flags != .none or v.flags != .none or
        v.operand.key() != 0 or next.operand.key() != 0 or
        next.lhs != v.dst or next.dst != v.dst or next.kind != v.kind or
        next.rhs != ir.zr or v.rhs != ir.zr or (v.narrow and !next.narrow)) return false;
    v.imm = switch (v.kind) {
        .add, .sub => v.imm +% next.imm,
        .band => v.imm & next.imm,
        .bor => v.imm | next.imm,
        .bxor => v.imm ^ next.imm,
        else => return false,
    };
    v.narrow = next.narrow;
    v.imm &= v.mask();
    return true;
}

fn shift(e: *Emit, opcode: u8, amount: u6) void {
    if (amount == 0) return;
    e.k64(amount);
    e.op(opcode);
}

fn emitOperand(e: *Emit, m: ir.Operand, narrow: bool) void {
    if (m.key() == 0) return;
    if (m.rotate) {
        if (narrow) {
            e.op(W.i32_wrap);
            e.k32(m.right);
            e.op(W.i32_rotr);
            e.op(W.i64_ext_u);
        } else shift(e, W.i64_rotr, m.right);
    } else if (m.left == 32 and m.right >= 28 and m.right <= 32) {
        // SXTW/UXTW and optional post-shift.
        e.op(W.i32_wrap);
        e.op(if (m.signed) W.i64_ext_s else W.i64_ext_u);
        shift(e, W.i64_shl, 32 - m.right);
    } else {
        shift(e, W.i64_shl, m.left);
        shift(e, if (m.signed) W.i64_shr_s else W.i64_shr_u, m.right);
    }
    if (m.invert) {
        e.k64(ir.full);
        e.op(W.i64_xor);
    }
}

fn emitValue(e: *Emit, v: ir.Value, forwarded: bool) void {
    if (v.kind == .literal) return e.k64(v.imm);
    // SMULL and UMULL have a zero addend. A zero minuend for MNEG
    // must still be below the product when the subtraction executes.
    const omit_zero = v.kind.product() and v.lhs == ir.zr and !v.kind.subtract();
    if (!forwarded and !omit_zero) cm.get(e, v.lhs);
    switch (v.kind) {
        .literal => unreachable,
        .copy => {},
        .bfm, .ubfm, .sbfm => {
            if (v.kind == .bfm) {
                e.k64(~v.field());
                e.op(W.i64_and);
                cm.get(e, v.rhs);
            }
            shift(e, W.i64_shl, v.pre);
            shift(e, if (v.kind == .sbfm) W.i64_shr_s else W.i64_shr_u, v.right);
            shift(e, W.i64_shl, v.post);
            if (v.kind == .bfm) e.op(W.i64_or);
        },
        .extr => {
            shift(e, W.i64_shl, v.highShift());
            cm.get(e, v.rhs);
            // W-form EXTR must discard the high half before shifting.
            if (v.narrow) {
                e.op(W.i32_wrap);
                e.op(W.i64_ext_u);
            }
            shift(e, W.i64_shr_u, v.right);
            e.op(W.i64_or);
        },
        .lsl, .lsr, .asr, .ror => {
            // Wasm shifts mask the count to the lane width, as A64 does.
            if (v.narrow) e.op(W.i32_wrap);
            if (v.rhs == ir.zr) {
                if (v.narrow) e.k32(@intCast(v.imm)) else e.k64(v.imm);
            } else {
                cm.get(e, v.rhs);
                if (v.narrow) e.op(W.i32_wrap);
            }
            e.op(switch (v.kind) {
                .lsl => if (v.narrow) W.i32_shl else W.i64_shl,
                .lsr => if (v.narrow) W.i32_shr_u else W.i64_shr_u,
                .asr => if (v.narrow) W.i32_shr_s else W.i64_shr_s,
                .ror => if (v.narrow) W.i32_rotr else W.i64_rotr,
                else => unreachable,
            });
            if (v.narrow) e.op(W.i64_ext_u);
            return;
        },
        .madd, .msub, .smaddl, .smsubl, .umaddl, .umsubl => {
            for ([_]u8{ v.rhs, v.factor }) |src| {
                cm.get(e, src);
                if (v.kind.signedLong() or v.kind.unsignedLong()) {
                    e.op(W.i32_wrap);
                    e.op(if (v.kind.signedLong()) W.i64_ext_s else W.i64_ext_u);
                }
            }
            e.op(W.i64_mul);
            if (!omit_zero) e.op(if (v.kind.subtract()) W.i64_sub else W.i64_add);
        },
        .select => {
            cm.get(e, v.rhs);
            if (v.invert) {
                e.k64(ir.full);
                e.op(W.i64_xor);
            }
            if (v.increment) {
                e.k64(1);
                e.op(W.i64_add);
            }
            jit.alu.cond(e, @truncate(v.imm));
            e.op(W.select);
        },
        else => {
            if (v.rhs == ir.zr) e.k64(v.imm) else cm.get(e, v.rhs);
            emitOperand(e, v.operand, v.narrow);
            e.op(switch (v.kind) {
                .add => W.i64_add,
                .sub => W.i64_sub,
                .mul => W.i64_mul,
                .band, .insert => W.i64_and,
                .bor => W.i64_or,
                .bxor => W.i64_xor,
                else => unreachable,
            });
            if (v.kind == .insert) {
                e.k64(v.inserted());
                e.op(W.i64_or);
            }
        },
    }
    if (v.narrow) {
        e.op(W.i32_wrap);
        e.op(W.i64_ext_u);
    }
}

fn location(start: jit.At, offset: usize) jit.At {
    var at = start;
    at.k += offset;
    at.pc +%= 4 * offset;
    return at;
}

/// A constant edge still goes through the same runtime checks and side
/// exit accounting. A false side exit continues with the next decoded op.
fn resolved(e: *Emit, o: jit.Op, at: jit.At, taken: bool) void {
    if (@import("../ops.zig").isSide(o.h)) {
        if (!taken) return;
        if (e.rg) |rg| return e.regionSide(rg, o.imm, at.k, at.b);
        e.exit(o.imm, jc.code_side + at.k);
        e.brExit();
        return;
    }
    if (taken and at.self_loop) return e.backEdge(at.b);
    const pc = if (taken) o.imm else at.b.end_pc;
    if (e.rg) |rg| {
        if (rg.memberAt(pc)) |target| return e.toMember(rg, target);
    }
    e.exit(pc, jc.code_done);
}

pub fn emit(e: *Emit, block: *const ir.Block, original: []const jit.Op, start: jit.At, compact: bool) void {
    const code = block.code[0..block.len];
    var forwarded = false;
    var i: usize = 0;
    while (i < code.len) : (i += 1) {
        var v = code[i];
        if (!v.keep) continue;
        switch (v.flags) {
            .dynamic => {
                jit.alu.emit(e, original[i], location(start, i));
                continue;
            },
            .known => {
                e.k64(@as(u64, v.nzcv) << 28);
                e.set(cm.l_nzcv);
                jit.alu.exactNow(e);
                if (v.dst == ir.zr) continue;
            },
            .none => {},
        }
        if (compact) {
            while (i + 1 < code.len and combine(&v, code[i + 1])) i += 1;
        }
        emitValue(e, v, forwarded);
        forwarded = false;
        if (i + 1 < code.len) {
            const next = code[i + 1];
            if (next.keep and next.flags != .dynamic and next.lhs == v.dst) {
                if (next.dst != v.dst or next.rhs == v.dst or next.factor == v.dst) e.tee(cm.local(v.dst));
                forwarded = true;
                continue;
            }
        }
        cm.set(e, v.dst);
    }
    if (block.guard != null) {
        const at = location(start, block.len);
        const o = original[block.len];
        if (block.taken) |taken| resolved(e, o, at, taken) else jit.branch.emit(e, o, at);
    }
}
