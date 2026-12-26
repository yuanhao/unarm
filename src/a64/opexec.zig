// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
//! Semantics of the decoded-op tier's ops (ops.zig) and their dispatch: one
//! central `while (true) switch` over the op kinds (kwemu.md, Interpreter:
//! threaded dispatch and tail calls lost under V8).
//!
//! Register slots are u64 indexes from `x` = &regs.x (ops.zig). While ops
//! run, slot 32 (regs.pc) holds 0 and serves as XZR: `run` stores 0 there
//! before it runs a block, a `generic` op puts the real pc there for the
//! reference interpreter and 0 back after it, and every way out of
//! `runOps` (a branch, a side exit, a fault, a trap) leaves pc set or has
//! `run` set it. NZCV stays architectural in regs.nzcv: flag-setting ops
//! write all four bits, condition tests read them through a 16-bit mask
//! (`ops.condMask`).

const std = @import("std");
const c = @import("common.zig");
const ops = @import("ops.zig");
const decode = @import("decode.zig");
const tier = @import("tier.zig");
const kwemu = @import("../emu/kwemu.zig");
const Op = ops.Op;
const H = ops.H;
const Cpu = kwemu.Cpu;
const Regs = c.Regs;

/// How an op left the block.
pub const Next = enum(u8) {
    /// Continue with the next op.
    cont,
    /// The block's terminator ran; pc is set.
    done,
    /// This op faulted (no effect; earlier ops retired).
    fault,
    /// This (generic) op trapped (Hart.trap says why); pc is on it.
    trap,
    /// This op retired and the block must stop after it (a store hit
    /// decoded code, IC IVAU).
    stop,
    /// This (generic) op is MRS CNTVCT_EL0; `run` supplies the count
    /// (branch.finishCounter) and resumes after it.
    counter,
    /// This side exit was taken; pc is set.
    side,
};

/// How `runOps` ended: the op that did not continue, and the extra
/// instructions executed by self-loop passes.
pub const Exit = struct { next: Next, op: [*]const Op, extra: u64, target: u64 };

const ones: u64 = std.math.maxInt(u64);

/// Field byte k of the op word (1 = a ... 7 = g).
inline fn fld(w: u64, comptime k: u6) u64 {
    return (w >> (8 * k)) & 0xff;
}
/// A shift count from field k.
inline fn sh(w: u64, comptime k: u6) u6 {
    return @truncate(w >> (8 * k));
}
/// The register slot named by field byte k.
inline fn slot(x: [*]u64, w: u64, comptime k: u6) *u64 {
    const off: usize = @intCast((w >> (8 * k - 3)) & (0xff << 3));
    return @ptrFromInt(@intFromPtr(x) + off);
}
inline fn nzcvPtr(x: [*]u64) *u32 {
    return @ptrCast(x + ops.nzcv_slot);
}
/// 0 -> 0, else all ones.
inline fn all(v: u64) u64 {
    return 0 -% v;
}
// The decoder encodes AND, EOR and ORR as 1, 2 and 3. Select
// between full results instead of constructing two 64-bit masks.
inline fn logical(a: u64, b: u64, mode: u64) u64 {
    const op = mode & 3;
    return if (op == 1) a & b else if (op == 2) a ^ b else a | b;
}
inline fn condTaken(x: [*]u64, mask: u64) bool {
    return (mask >> @intCast(nzcvPtr(x).* >> 28)) & 1 != 0;
}

/// Result and NZCV of a + b + cin (cin 0 or 1) on 64-bit operands; a 32-bit
/// operation passes its operands shifted left by 32, which gives the same
/// flags, and its result is r >> 32.
inline fn addFlags(a: u64, b: u64, cin: u64) struct { r: u64, f: u32 } {
    const s1 = a +% b;
    const r = s1 +% cin;
    const cy: u64 = @intFromBool(s1 < a) | @intFromBool(r < s1);
    const n = r >> 63;
    const z: u64 = @intFromBool(r == 0);
    const v = ((a ^ r) & (b ^ r)) >> 63;
    return .{ .r = r, .f = @truncate((n << 31) | (z << 30) | (cy << 29) | (v << 28)) };
}
/// NZ of a logical result shifted left by 0 or 32 (C = V = 0).
inline fn logicFlags(r: u64) u32 {
    return @truncate(((r >> 63) << 31) | (@as(u64, @intFromBool(r == 0)) << 30));
}
/// Operand 2: ((v << s1) >>a s2) & mask.
inline fn op2(v: u64, s1: u6, s2: u6, mask: u64) u64 {
    const t: i64 = @bitCast(v << s1);
    return @as(u64, @bitCast(t >> s2)) & mask;
}
/// Load result: sign extension by d (0 = none) and a 32-bit mask by g.
inline fn ext(value: anytype, w: u64) u64 {
    const v: u64 = value;
    const s = sh(w, 4);
    const t: i64 = @bitCast(v << s);
    const result: u64 = @bitCast(t >> s);
    // Word loads are either LDR Wt (already zero extended) or
    // LDRSW Xt. Only byte and halfword forms can sign extend to Wt.
    if (@TypeOf(value) == u32) return result;
    return result & (ones >> @intCast((w >> 51) & 32));
}

inline fn Width(comptime h: H) type {
    return switch (h) {
        .ldr8_i, .ldr8_w, .ldr8_r, .str8_i, .str8_w, .str8_r => u8,
        .ldr16_i, .ldr16_w, .ldr16_r, .str16_i, .str16_w, .str16_r => u16,
        .ldr32_i, .ldr32_w, .ldr32_r, .str32_i, .str32_w, .str32_r, .ldp32, .ldp32_w, .stp32, .stp32_w => u32,
        else => u64,
    };
}

// ---- memory accesses ------------------------------------------------------------
//
// No error unions cross a call here: on wasm, the result of a non-inlined
// function returning one goes through a shadow-stack slot, and the slots
// gave runOps a stack frame set up on every call. Loads return null on a
// fault (the slow path flags it in a64.fault); stores return st_ok,
// st_smc (done, and it hit decoded code: the block must stop) or st_fault
// (nothing written). Faults record their address as the reference does.

const st_ok: u32 = 0;
const st_smc: u32 = 1;
const st_fault: u32 = 2;

inline fn ld(comptime T: type, cpu: *Cpu, va: u64) ?T {
    if (cpu.readFast(va, @sizeOf(T))) |hst| return Cpu.hostRead(T, hst);
    const v = ldSlow(T, cpu, va);
    if (cpu.priv.a64.fault != 0) {
        cpu.priv.a64.fault = 0;
        return null;
    }
    return v;
}
noinline fn ldSlow(comptime T: type, cpu: *Cpu, va: u64) T {
    return cpu.load(T, va) catch {
        cpu.priv.a64.fault = 1;
        return 0;
    };
}
inline fn st(comptime T: type, cpu: *Cpu, va: u64, v: T) u32 {
    if (cpu.writeFast(va, @sizeOf(T))) |hst| {
        Cpu.hostWrite(T, hst, v);
        return st_ok;
    }
    return stSlow(T, cpu, va, v);
}
noinline fn stSlow(comptime T: type, cpu: *Cpu, va: u64, v: T) u32 {
    const smc = cpu.storeChk(T, va, v) catch return st_fault;
    return @intFromBool(smc);
}

/// Two T at va, va + size (a pair, or the halves of a Q register): one TLB
/// check when both lie in one page, else two accesses in the reference
/// order (the first fault wins).
const Two = struct { a: u64, b: u64 };
inline fn ld2(comptime T: type, cpu: *Cpu, va: u64) ?Two {
    if (cpu.readFast(va, 2 * @sizeOf(T))) |hst|
        return .{ .a = Cpu.hostRead(T, hst), .b = Cpu.hostRead(T, hst + @sizeOf(T)) };
    const a = ld(T, cpu, va) orelse return null;
    const b = ld(T, cpu, va +% @sizeOf(T)) orelse return null;
    return .{ .a = a, .b = b };
}
/// Store the low T of v[0..n] at va, va + size, ..., all or nothing.
inline fn stN(comptime T: type, comptime n: usize, cpu: *Cpu, va: u64, v0: u64, v1: u64, v2: u64, v3: u64) u32 {
    const v = [4]u64{ v0, v1, v2, v3 };
    if (cpu.writeFast(va, n * @sizeOf(T))) |hst| {
        inline for (0..n) |i| Cpu.hostWrite(T, hst + i * @sizeOf(T), @truncate(v[i]));
        return st_ok;
    }
    return stNSlow(T, n, cpu, va, v0, v1, v2, v3);
}
noinline fn stNSlow(comptime T: type, comptime n: usize, cpu: *Cpu, va: u64, v0: u64, v1: u64, v2: u64, v3: u64) u32 {
    // As the reference (c.probeWrite, then each store through the path
    // that tracks stores into decoded code).
    cpu.probe(va, .write) catch return st_fault;
    const last = va +% (n * @sizeOf(T) - 1);
    if (last >> 12 != va >> 12) cpu.probe(last, .write) catch return st_fault;
    const v = [4]u64{ v0, v1, v2, v3 };
    var smc = false;
    inline for (0..n) |i| smc = (cpu.storeChk(T, va +% i * @sizeOf(T), @truncate(v[i])) catch return st_fault) or smc;
    return @intFromBool(smc or cpu.priv.smc != 0);
}
/// The op's exit after a store.
inline fn stored(r: u32) Next {
    return switch (r) {
        st_ok => .cont,
        st_smc => .stop,
        else => .fault,
    };
}

// Use the same sufficient conditions as the compiled FP fast path
// (jit/generic.zig). Wasm gives round-to-nearest and gradual underflow.
// With FZ off, a result strictly inside the normal range rules out all
// exceptions except inexact. Its sticky bit must already be set. Never
// write a tentative value: NaNs and edge cases go to the original code.
inline fn tryScalar(comptime U: type, s: c.St, raw: u32) bool {
    @setFloatMode(.strict);
    const F = if (U == u32) f32 else f64;
    const mantissa = if (U == u32) 23 else 52;
    const exponent_mask = if (U == u32) 255 else 2047;
    const a: F = @bitCast(@as(U, @truncate(c.vq(s, c.rn(raw)))));
    const b: F = @bitCast(@as(U, @truncate(c.vq(s, c.rm(raw)))));
    const bits: U = @bitCast(switch (@as(u2, @truncate(raw >> 12))) {
        0 => a * b,
        1 => a / b,
        2 => a + b,
        3 => a - b,
    });
    const exp = (bits >> mantissa) & exponent_mask;
    if (exp < 2 or exp == exponent_mask) return false;
    c.setVq(s, c.rd(raw), bits);
    return true;
}

// Handle simple wrapping integer arithmetic with one lane operation.
// Clearing the unused upper half after computing all lanes is safe for
// these independent, non-saturating operations.
inline fn addLanes(comptime U: type, s: c.St, raw: u32) void {
    const V = @Vector(128 / @bitSizeOf(U), U);
    const a: V = @bitCast(c.vq(s, c.rn(raw)));
    const b: V = @bitCast(c.vq(s, c.rm(raw)));
    const v: u128 = @bitCast(if (c.bit(raw, 29)) a -% b else a +% b);
    c.setVq(s, c.rd(raw), if (c.bit(raw, 30)) v else @as(u64, @truncate(v)));
}

// The same guard as the scalar fast path must hold for every active
// lane. Check before committing, including when Vd aliases an input.
inline fn fpLanes(comptime U: type, s: c.St, raw: u32, op: u2) bool {
    @setFloatMode(.strict);
    const F = if (U == u32) f32 else f64;
    const V = @Vector(128 / @bitSizeOf(U), F);
    const a: V = @bitCast(c.vq(s, c.rn(raw)));
    const b: V = @bitCast(c.vq(s, c.rm(raw)));
    const v: V = switch (op) {
        0 => a * b,
        1 => a / b,
        2 => a + b,
        3 => a - b,
    };
    const q = c.bit(raw, 30);
    const lanes: [128 / @bitSizeOf(U)]U = @bitCast(v);
    const mantissa = if (U == u32) 23 else 52;
    const mask = if (U == u32) 255 else 2047;
    inline for (lanes, 0..) |bits, i| {
        if (q or i < 64 / @bitSizeOf(U)) {
            const exp = (bits >> mantissa) & mask;
            if (exp < 2 or exp == mask) return false;
        }
    }
    const result: u128 = @bitCast(v);
    c.setVq(s, c.rd(raw), if (q) result else @as(u64, @truncate(result)));
    return true;
}

inline fn tryVector(s: c.St, raw: u32) bool {
    if (raw & 0x9f20_fc00 == 0x0e20_8400) {
        const size: u2 = @truncate(raw >> 22);
        if (size == 3 and !c.bit(raw, 30)) return false;
        switch (size) {
            inline else => |k| addLanes(c.Elem(k), s, raw),
        }
        return true;
    }
    const op: u2 = switch (raw & 0xbfa0_fc00) {
        0x2e20_dc00 => 0,
        0x2e20_fc00 => 1,
        0x0e20_d400 => 2,
        0x0ea0_d400 => 3,
        else => return false,
    };
    if (s.r.fpcr & ((3 << c.FPCR_RMODE_SHIFT) | c.FPCR_FZ) != 0 or s.r.fpsr & c.FPSR_IXC == 0) return false;
    if (c.bit(raw, 22)) return c.bit(raw, 30) and fpLanes(u64, s, raw, op);
    return fpLanes(u32, s, raw, op);
}

// Keep the full reference decoder out of the hot call path for groups
// frequently left by the integer decoder. Only exact bit transfers are
// local. All arithmetic and ordered accesses retain the group semantics.
inline fn fallback(s: c.St, raw: u32) c.Error!c.Exit {
    const n = c.rn(raw);
    const d = c.rd(raw);
    const e: c.Exit = switch (raw & 0x3fff_fc00) {
        0x08df_fc00 => try @import("excl.zig").loadAcquire(s, @intCast(raw >> 30), n, d),
        0x089f_fc00 => try @import("excl.zig").storeRelease(s, @intCast(raw >> 30), n, d),
        else => switch (decode.route(raw)) {
            .fp => fp: {
                // Scalar FMUL / FDIV / FADD / FSUB only, S and D forms.
                if (comptime @import("builtin").cpu.arch.isWasm()) {
                    if (raw & 0xffa0_cc00 == 0x1e20_0800 and
                        s.r.fpcr & ((3 << c.FPCR_RMODE_SHIFT) | c.FPCR_FZ) == 0 and
                        s.r.fpsr & c.FPSR_IXC != 0)
                    {
                        const ok = if (c.bit(raw, 22)) tryScalar(u64, s, raw) else tryScalar(u32, s, raw);
                        if (ok) break :fp .next;
                    }
                }
                switch (raw & 0xffff_fc00) {
                    0x1e26_0000 => c.setX(s, d, c.vs(s, n)),
                    0x1e27_0000 => c.setVs(s, d, c.wr(s, n)),
                    0x9e66_0000 => c.setX(s, d, c.vd(s, n)),
                    0x9e67_0000 => c.setVd(s, d, c.xr(s, n)),
                    else => break :fp try @call(.never_inline, @import("fp.zig").exec, .{ s, raw }),
                }
                break :fp .next;
            },
            .simd_arith => simd: {
                if (comptime @import("builtin").cpu.arch.isWasm()) {
                    if (tryVector(s, raw)) break :simd .next;
                }
                break :simd try @call(.never_inline, @import("simd_arith.zig").exec, .{ s, raw });
            },
            .simd_move => move: {
                switch (raw & 0xffff_ffe0) {
                    0x6f00_e400 => c.setVq(s, d, 0),
                    0x6f07_e7e0 => c.setVq(s, d, std.math.maxInt(u128)),
                    else => break :move try @call(.never_inline, @import("simd_move.zig").exec, .{ s, raw }),
                }
                break :move .next;
            },
            else => return @call(.never_inline, decode.exec, .{ s, raw }),
        },
    };
    if (e == .next) s.r.pc +%= 4;
    return e;
}

noinline fn execGeneric(cpu: *Cpu, x: [*]u64, raw: u32, pc: u64) Next {
    kwemu.count(cpu, "generic_ops", 1);
    if (kwemu.stats_on) cpu.priv.stats.jit.hb_gen[tier.Ax.gen_class + tier.genClass(raw)] += 1;
    if (kwemu.stats_on) cpu.priv.stats.op_hist[tier.fp_base + tier.fpForm(raw)] += 1;
    if (kwemu.stats_on) kwemu.countGenWord(cpu, raw, false);
    const regs: *Regs = @ptrCast(@alignCast(x));
    regs.pc = pc;
    const s: c.St = .{ .r = regs, .h = &cpu.priv.hart, .m = cpu };
    const e = fallback(s, raw) catch return .fault;
    return switch (e) {
        .next => blk: {
            if (cpu.priv.smc != 0) break :blk .stop;
            x[ops.zr] = 0;
            break :blk .cont;
        },
        .jump => unreachable, // every A64 branch has its own op
        .trap => if (cpu.priv.hart.trap == .counter) .counter else .trap,
    };
}

/// A `generic` op called from compiled code (jit/emit.zig, `generic`;
/// through the kernel's function table, so it has the type of a compiled
/// function): x = &regs.x, with the registers written back; returns 0
/// (retired), 1 (not executed: a fault, a trap, MRS CNTVCT_EL0; the
/// interpreter runs it again) or 2 (retired, the block must end: a store
/// into decoded code, IC IVAU).
pub fn jitGeneric(x: u64, cpu: u64, raw: u64, pc: u64) callconv(.c) u64 {
    const cp: *Cpu = @ptrFromInt(@as(usize, @intCast(cpu)));
    if (kwemu.stats_on) kwemu.countGenWord(cp, @truncate(raw), true);
    return switch (execGeneric(cp, @ptrFromInt(@as(usize, @intCast(x))), @truncate(raw), pc)) {
        .cont => 0,
        .stop => blk: {
            cp.priv.smc = 0;
            break :blk 2;
        },
        else => 1,
    };
}

/// jitGeneric for the scalar FP and AdvSIMD arithmetic groups (fp.zig,
/// simd_arith.zig): the FP forms compiled code calls past their fast
/// paths (jit/generic.zig `fpSlow`, jit/vec.zig `vecFpSlow`: NaN, infinite
/// and tiny operands, FZ, DN, a directed rounding mode) and the call-only
/// words of those groups (jit/emit.zig `generic`). The group file is
/// entered directly instead of through execGeneric's decode of every group
/// (an FADD .2d with a NaN lane 59-66 ns per call there, 31-34 ns here;
/// a64/jit.md). The same results, return values and statistics as
/// jitGeneric; other words go to jitGeneric.
pub fn jitFp(x: u64, cpu: u64, raw: u64, pc: u64) callconv(.c) u64 {
    const cp: *Cpu = @ptrFromInt(@as(usize, @intCast(cpu)));
    const inst: u32 = @truncate(raw);
    const g = decode.route(inst);
    if (g != .fp and g != .simd_arith) return jitGeneric(x, cpu, raw, pc);
    if (kwemu.stats_on) {
        kwemu.countGenWord(cp, inst, true);
        kwemu.count(cp, "generic_ops", 1);
        cp.priv.stats.jit.hb_gen[tier.Ax.gen_class + tier.genClass(inst)] += 1;
        cp.priv.stats.op_hist[tier.fp_base + tier.fpForm(inst)] += 1;
        kwemu.countGenWord(cp, inst, false);
    }
    const xs: [*]u64 = @ptrFromInt(@as(usize, @intCast(x)));
    const regs: *Regs = @ptrCast(@alignCast(xs));
    regs.pc = pc;
    const s: c.St = .{ .r = regs, .h = &cp.priv.hart, .m = cp };
    // vector three same, opcode 11xxx: the FP forms (simd_arith.exec's own
    // route to them, skipped)
    const e = (if (inst & 0x9f20_c400 == 0x0e20_c400)
        @call(.never_inline, @import("simd_fp.zig").threeSame, .{ s, inst })
    else if (g == .fp)
        @call(.never_inline, @import("fp.zig").exec, .{ s, inst })
    else
        @call(.never_inline, @import("simd_arith.zig").exec, .{ s, inst })) catch return 1;
    if (e != .next) return 1;
    regs.pc +%= 4; // as decode.exec
    if (cp.priv.smc != 0) {
        cp.priv.smc = 0;
        return 2;
    }
    xs[ops.zr] = 0;
    return 0;
}

// Keep the frequent scalar D loads on a single read-TLB hit. A miss
// returns before any effect and ldrV handles it in the usual order.
inline fn tryLdrD(w: u64, imm: u64, x: [*]u64, cpu: *Cpu) bool {
    if (sh(w, 4) != 3) return false;
    const offset = switch (fld(w, 5)) {
        0 => imm,
        2 => op2(slot(x, w, 3).*, sh(w, 6), sh(w, 7), imm),
        else => return false,
    };
    const addr = cpu.readFast(slot(x, w, 2).* +% offset, 8) orelse return false;
    const d: [*]u64 = @ptrCast(slot(x, w, 1));
    d[0] = Cpu.hostRead(u64, addr);
    d[1] = 0;
    return true;
}

noinline fn ldrV(cpu: *Cpu, x: [*]u64, w: u64, imm: u64) Next {
    const b = slot(x, w, 2);
    const base = b.*;
    const va = switch (fld(w, 5)) {
        0 => base +% imm,
        1 => base +% (imm & all(fld(w, 6))),
        else => base +% op2(slot(x, w, 3).*, sh(w, 6), sh(w, 7), imm),
    };
    const v: u64 = switch (sh(w, 4)) {
        0 => cpu.load(u8, va) catch return .fault,
        1 => cpu.load(u16, va) catch return .fault,
        2 => cpu.load(u32, va) catch return .fault,
        else => cpu.load(u64, va) catch return .fault,
    };
    if (fld(w, 5) == 1) b.* = base +% imm;
    const d = slot(x, w, 1);
    d.* = v;
    @as([*]u64, @ptrCast(d))[1] = 0;
    return .cont;
}

/// RBIT, REV16, REV32, REV, CLZ, CLS (dp_reg's semantics).
noinline fn rev1(x: [*]u64, w: u64) void {
    const dp = @import("dp_reg.zig");
    const sf = fld(w, 5) == 0;
    const a = slot(x, w, 2).*;
    slot(x, w, 1).* = switch (fld(w, 4)) {
        0 => if (sf) @bitReverse(a) else @bitReverse(@as(u32, @truncate(a))),
        1 => dp.rev16(a) & (ones >> sh(w, 5)),
        2 => if (sf) dp.rev32(a) else @byteSwap(@as(u32, @truncate(a))),
        3 => @byteSwap(a),
        4 => if (sf) @clz(a) else @clz(@as(u32, @truncate(a))),
        else => dp.cls(sf, a),
    };
}

/// Execute op `o` (kind `h`, comptime; `w` its first 8 bytes). `end_pc`: the
/// block's fall-through.
pub inline fn doOp(comptime h: H, w: u64, o: [*]const Op, x: [*]u64, cpu: *Cpu, end_pc: u64, target: *u64) Next {
    const imm = o[0].imm;
    switch (h) {
        .nop => return .cont,
        .movi => {
            slot(x, w, 1).* = imm;
            return .cont;
        },
        .movk => {
            const d = slot(x, w, 1);
            d.* = (d.* & imm) | (((w >> 40) & 0xffff) << sh(w, 4));
            return .cont;
        },
        .mov => {
            slot(x, w, 1).* = slot(x, w, 2).* & imm;
            return .cont;
        },
        .add_i => {
            slot(x, w, 1).* = (slot(x, w, 2).* +% imm) & (ones >> sh(w, 4));
            return .cont;
        },
        .adds_i => {
            const cw = sh(w, 4);
            const r = addFlags(slot(x, w, 2).* << cw, imm, fld(w, 5));
            nzcvPtr(x).* = r.f;
            slot(x, w, 1).* = (r.r >> cw) & all(fld(w, 6));
            return .cont;
        },
        .logic_i => {
            const a = slot(x, w, 2).*;
            const e = fld(w, 5);
            slot(x, w, 1).* = logical(a, imm, e) & (ones >> sh(w, 4));
            return .cont;
        },
        .ands_i => {
            const r = slot(x, w, 2).* & imm;
            nzcvPtr(x).* = logicFlags(r << sh(w, 4));
            slot(x, w, 1).* = r & all(fld(w, 6));
            return .cont;
        },
        .addsub_r => {
            const g = fld(w, 7);
            const b = op2(slot(x, w, 3).*, sh(w, 4), sh(w, 5), imm);
            const a = slot(x, w, 2).*;
            slot(x, w, 1).* = (if (g & 1 == 0) a +% b else a -% b) & (ones >> @intCast((g & 8) << 2));
            return .cont;
        },
        .addsubs_r => {
            const g = fld(w, 7);
            const cw: u6 = @intCast((g & 8) << 2);
            const b = (op2(slot(x, w, 3).*, sh(w, 4), sh(w, 5), imm) << cw) ^ all(g & 1);
            const r = addFlags(slot(x, w, 2).* << cw, b, g & 1);
            nzcvPtr(x).* = r.f;
            slot(x, w, 1).* = (r.r >> cw) & all((g >> 1) & 1);
            return .cont;
        },
        .add_rr => {
            const g = fld(w, 7);
            const b = slot(x, w, 3).*;
            const a = slot(x, w, 2).*;
            slot(x, w, 1).* = (if (g & 1 == 0) a +% b else a -% b) & (ones >> @intCast((g & 8) << 2));
            return .cont;
        },
        .adds_rr => {
            const g = fld(w, 7);
            const cw: u6 = @intCast((g & 8) << 2);
            const r = addFlags(slot(x, w, 2).* << cw, (slot(x, w, 3).* << cw) ^ all(g & 1), g & 1);
            nzcvPtr(x).* = r.f;
            slot(x, w, 1).* = (r.r >> cw) & all((g >> 1) & 1);
            return .cont;
        },
        .logic_r => {
            const g = fld(w, 7);
            const a = slot(x, w, 2).*;
            const b = op2(slot(x, w, 3).*, sh(w, 4), sh(w, 5), imm) ^ all((g >> 2) & 1);
            slot(x, w, 1).* = logical(a, b, g) & (ones >> @intCast((g & 8) << 2));
            return .cont;
        },
        .logic_ror => {
            const g = fld(w, 7);
            const cw: u6 = @intCast((g & 8) << 2);
            const m = ones >> cw;
            const v = slot(x, w, 3).*;
            const b = std.math.rotr(u64, (v & m) | ((v << cw) & ~m), sh(w, 4)) ^ all((g >> 2) & 1);
            const a = slot(x, w, 2).*;
            slot(x, w, 1).* = logical(a, b, g) & m;
            return .cont;
        },
        .ands_r => {
            const g = fld(w, 7);
            const cw: u6 = @intCast((g & 8) << 2);
            const b = op2(slot(x, w, 3).*, sh(w, 4), sh(w, 5), imm) ^ all((g >> 2) & 1);
            const r = (slot(x, w, 2).* & b) << cw;
            nzcvPtr(x).* = logicFlags(r);
            slot(x, w, 1).* = (r >> cw) & all((g >> 1) & 1);
            return .cont;
        },
        .ubfm => {
            slot(x, w, 1).* = ((slot(x, w, 2).* << sh(w, 4)) >> sh(w, 5)) << sh(w, 6);
            return .cont;
        },
        .sbfm => {
            const t: i64 = @bitCast(slot(x, w, 2).* << sh(w, 4));
            slot(x, w, 1).* = (@as(u64, @bitCast(t >> sh(w, 5))) << sh(w, 6)) & (ones >> sh(w, 7));
            return .cont;
        },
        .bfm => {
            const d = slot(x, w, 1);
            const v = ((slot(x, w, 2).* << sh(w, 4)) >> sh(w, 5)) << sh(w, 6);
            d.* = ((d.* & ~imm) | v) & (ones >> sh(w, 7));
            return .cont;
        },
        .extr => {
            const lsb = sh(w, 4);
            const cw = sh(w, 5);
            const m = ones >> cw;
            const hi = slot(x, w, 2).*;
            const lo = (slot(x, w, 3).* & m) | ((hi << cw) & ~m);
            slot(x, w, 1).* = ((lo >> lsb) | (hi << @intCast(64 - @as(u7, lsb)))) & m;
            return .cont;
        },
        .lslv, .lsrv, .asrv, .rorv => {
            const cw = sh(w, 4);
            const m = ones >> cw;
            const a = slot(x, w, 2).*;
            const s: u6 = @truncate(slot(x, w, 3).* & (@as(u64, 63) >> @intCast(cw >> 5)));
            slot(x, w, 1).* = switch (h) {
                .lslv => (a << s) & m,
                .lsrv => (a & m) >> s,
                .asrv => @as(u64, @bitCast(@as(i64, @bitCast(a << cw)) >> @intCast(@as(u7, s) + cw))) & m,
                .rorv => blk: {
                    const t = (a & m) | ((a << cw) & ~m);
                    break :blk std.math.rotr(u64, t, s) & m;
                },
                else => comptime unreachable,
            };
            return .cont;
        },
        .csel => {
            const r = if (condTaken(x, imm)) slot(x, w, 2).* else (slot(x, w, 3).* ^ all((imm >> 17) & 1)) +% ((imm >> 16) & 1);
            slot(x, w, 1).* = r & (ones >> @intCast(((imm >> 18) & 1) << 5));
            return .cont;
        },
        .ccmp => {
            const cw = sh(w, 4);
            const sub = (imm >> 20) & 1;
            const b = ((slot(x, w, 3).* +% (imm >> 24)) << cw) ^ all(sub);
            const f = addFlags(slot(x, w, 2).* << cw, b, sub).f;
            nzcvPtr(x).* = if (condTaken(x, imm)) f else @as(u32, @truncate((imm >> 16) & 15)) << 28;
            return .cont;
        },
        .madd => {
            const sub = fld(w, 5);
            const p = (slot(x, w, 2).* *% slot(x, w, 3).*) ^ all(sub);
            slot(x, w, 1).* = (slot(x, w, 4).* +% p +% sub) & (ones >> sh(w, 6));
            return .cont;
        },
        .maddl => {
            const sub = fld(w, 5);
            const em = ones >> @intCast((fld(w, 6) ^ 1) << 5);
            const n = @as(u64, @bitCast(@as(i64, @bitCast(slot(x, w, 2).* << 32)) >> 32)) & em;
            const m = @as(u64, @bitCast(@as(i64, @bitCast(slot(x, w, 3).* << 32)) >> 32)) & em;
            slot(x, w, 1).* = slot(x, w, 4).* +% ((n *% m) ^ all(sub)) +% sub;
            return .cont;
        },
        .umulh => {
            slot(x, w, 1).* = c.fpu.mul64(slot(x, w, 2).*, slot(x, w, 3).*).hi;
            return .cont;
        },
        .smulh => {
            slot(x, w, 1).* = c.fpu.mulh(slot(x, w, 2).*, slot(x, w, 3).*);
            return .cont;
        },
        .udiv => {
            const m = ones >> sh(w, 4);
            const b = slot(x, w, 3).* & m;
            slot(x, w, 1).* = if (b == 0) 0 else (slot(x, w, 2).* & m) / b;
            return .cont;
        },
        .sdiv => {
            // W operands are the low halves (dp_reg.sdiv tests the divisor
            // for 0 before it narrows it).
            const m = ones >> sh(w, 4);
            slot(x, w, 1).* = sdiv(sh(w, 4) == 0, slot(x, w, 2).* & m, slot(x, w, 3).* & m);
            return .cont;
        },
        .ldr8_i, .ldr16_i, .ldr32_i, .ldr64_i => {
            slot(x, w, 1).* = loadImmediate(h, cpu, x, w, imm) orelse return .fault;
            return .cont;
        },
        .ldr8_w, .ldr16_w, .ldr32_w, .ldr64_w => {
            const b = slot(x, w, 2);
            const base = b.*;
            const v = ld(Width(h), cpu, base +% (imm & all(fld(w, 6)))) orelse return .fault;
            b.* = base +% imm;
            slot(x, w, 1).* = if (h == .ldr64_w) v else ext(v, w);
            return .cont;
        },
        .ldr8_r, .ldr16_r, .ldr32_r, .ldr64_r => {
            const va = slot(x, w, 2).* +% op2(slot(x, w, 3).*, sh(w, 5), sh(w, 6), imm);
            const v = ld(Width(h), cpu, va) orelse return .fault;
            slot(x, w, 1).* = if (h == .ldr64_r) v else ext(v, w);
            return .cont;
        },
        .str8_i, .str16_i, .str32_i, .str64_i => {
            return stored(st(Width(h), cpu, slot(x, w, 2).* +% imm, @truncate(slot(x, w, 1).*)));
        },
        .str8_w, .str16_w, .str32_w, .str64_w => {
            const b = slot(x, w, 2);
            const base = b.*;
            const r = st(Width(h), cpu, base +% (imm & all(fld(w, 6))), @truncate(slot(x, w, 1).*));
            if (r == st_fault) return .fault;
            b.* = base +% imm;
            return stored(r);
        },
        .str8_r, .str16_r, .str32_r, .str64_r => {
            const va = slot(x, w, 2).* +% op2(slot(x, w, 3).*, sh(w, 5), sh(w, 6), imm);
            return stored(st(Width(h), cpu, va, @truncate(slot(x, w, 1).*)));
        },
        .ldp32, .ldp64, .ldp32_w, .ldp64_w => {
            const T = Width(h);
            const wb = h == .ldp32_w or h == .ldp64_w;
            const b = slot(x, w, 2);
            const base = b.*;
            const va = if (wb) base +% (imm & all(fld(w, 5))) else base +% imm;
            const v = ld2(T, cpu, va) orelse return .fault;
            if (wb) b.* = base +% imm;
            if (T == u64) {
                slot(x, w, 1).* = v.a;
                slot(x, w, 3).* = v.b;
            } else {
                // LDPSW: d = 32
                const s = sh(w, 4);
                slot(x, w, 1).* = @bitCast(@as(i64, @bitCast(v.a << s)) >> s);
                slot(x, w, 3).* = @bitCast(@as(i64, @bitCast(v.b << s)) >> s);
            }
            return .cont;
        },
        .stp32, .stp64, .stp32_w, .stp64_w => {
            const T = Width(h);
            const wb = h == .stp32_w or h == .stp64_w;
            const b = slot(x, w, 2);
            const base = b.*;
            const va = if (wb) base +% (imm & all(fld(w, 5))) else base +% imm;
            const r = stN(T, 2, cpu, va, slot(x, w, 1).*, slot(x, w, 3).*, 0, 0);
            if (r == st_fault) return .fault;
            if (wb) b.* = base +% imm;
            return stored(r);
        },
        .ldr_v => {
            if (tryLdrD(w, imm, x, cpu)) return .cont;
            return ldrV(cpu, x, w, imm);
        },
        .rev1 => {
            rev1(x, w);
            return .cont;
        },
        .adc => {
            const g = fld(w, 7);
            const cw: u6 = @intCast((g & 8) << 2);
            const nz = nzcvPtr(x);
            const cin: u64 = (nz.* >> 29) & 1;
            // Carry in at bit cw: the W form's low halves must stay zero.
            const r = addFlags(slot(x, w, 2).* << cw, (slot(x, w, 3).* ^ all(g & 1)) << cw, cin << cw);
            if (g & 2 != 0) nz.* = r.f;
            slot(x, w, 1).* = (r.r >> cw) & all((g >> 2) & 1);
            return .cont;
        },
        .ldr_q_i, .ldr_q_w, .ldr_q_r => {
            const b = slot(x, w, 2);
            const base = b.*;
            const va = switch (h) {
                .ldr_q_i => base +% imm,
                .ldr_q_w => base +% (imm & all(fld(w, 6))),
                else => base +% op2(slot(x, w, 3).*, sh(w, 5), sh(w, 6), imm),
            };
            const v = ld2(u64, cpu, va) orelse return .fault;
            if (h == .ldr_q_w) b.* = base +% imm;
            const d: [*]u64 = @ptrCast(slot(x, w, 1));
            d[0] = v.a;
            d[1] = v.b;
            return .cont;
        },
        .str_q_i, .str_q_w, .str_q_r => {
            const b = slot(x, w, 2);
            const base = b.*;
            const va = switch (h) {
                .str_q_i => base +% imm,
                .str_q_w => base +% (imm & all(fld(w, 6))),
                else => base +% op2(slot(x, w, 3).*, sh(w, 5), sh(w, 6), imm),
            };
            const s: [*]u64 = @ptrCast(slot(x, w, 1));
            const r = stN(u64, 2, cpu, va, s[0], s[1], 0, 0);
            if (r == st_fault) return .fault;
            if (h == .str_q_w) b.* = base +% imm;
            return stored(r);
        },
        .ldp_q, .ldp_q_w => {
            const b = slot(x, w, 2);
            const base = b.*;
            const va = if (h == .ldp_q_w) base +% (imm & all(fld(w, 5))) else base +% imm;
            const lo = ld2(u64, cpu, va) orelse return .fault;
            const hi = ld2(u64, cpu, va +% 16) orelse return .fault;
            if (h == .ldp_q_w) b.* = base +% imm;
            const d1: [*]u64 = @ptrCast(slot(x, w, 1));
            d1[0] = lo.a;
            d1[1] = lo.b;
            const d2: [*]u64 = @ptrCast(slot(x, w, 3));
            d2[0] = hi.a;
            d2[1] = hi.b;
            return .cont;
        },
        .stp_q, .stp_q_w => {
            const b = slot(x, w, 2);
            const base = b.*;
            const va = if (h == .stp_q_w) base +% (imm & all(fld(w, 5))) else base +% imm;
            const s1: [*]u64 = @ptrCast(slot(x, w, 1));
            const s2: [*]u64 = @ptrCast(slot(x, w, 3));
            const r = stN(u64, 4, cpu, va, s1[0], s1[1], s2[0], s2[1]);
            if (r == st_fault) return .fault;
            if (h == .stp_q_w) b.* = base +% imm;
            return stored(r);
        },
        .bcond_x, .cbz_x, .tbz_x, .bcond, .cbz, .tbz => {
            const taken = switch (h) {
                .bcond, .bcond_x => condTaken(x, w >> 32),
                .cbz, .cbz_x => ((slot(x, w, 1).* & (ones >> sh(w, 5))) == 0) != (fld(w, 4) != 0),
                .tbz, .tbz_x => (slot(x, w, 1).* >> sh(w, 4)) & 1 == fld(w, 5),
                else => comptime unreachable,
            };
            switch (h) {
                .bcond, .cbz, .tbz => {
                    target.* = if (taken) imm else end_pc;
                    return .done;
                },
                else => {
                    if (!taken) return .cont;
                    target.* = imm;
                    return .side;
                },
            }
        },
        .b_f => return .cont,
        .bl_f => {
            x[30] = (imm & ~@as(u64, 0xfff)) +% ((w >> 32) & 0xffff);
            return .cont;
        },
        .b => {
            target.* = imm;
            return .done;
        },
        .bl => {
            x[30] = end_pc;
            target.* = imm;
            return .done;
        },
        .br => {
            target.* = c.untag(slot(x, w, 2).*);
            return .done;
        },
        .blr => {
            const t = c.untag(slot(x, w, 2).*);
            x[30] = end_pc;
            target.* = t;
            return .done;
        },
        .goto => {
            target.* = imm;
            return .done;
        },
        .generic => return execGeneric(cpu, x, @truncate(w >> 32), imm),
        _ => unreachable,
    }
}

/// SDIV at 32 (sf = false) or 64 bits: towards zero, 0 for a zero divisor,
/// MIN / -1 = MIN (dp_reg.sdiv).
fn sdiv(sf: bool, a: u64, b: u64) u64 {
    return @import("dp_reg.zig").sdiv(sf, a, b);
}

inline fn loadImmediate(comptime h: H, cpu: *Cpu, x: [*]u64, w: u64, imm: u64) ?u64 {
    const v = ld(Width(h), cpu, slot(x, w, 2).* +% imm) orelse return null;
    return if (h == .ldr64_i) v else ext(v, w);
}

inline fn compare(comptime immediate: bool, x: [*]u64, left: u64, w: u64, o: [*]const Op) void {
    // W operands use the upper half so the signed and unsigned
    // relations below are identical at either architectural width.
    const width = if (immediate) sh(w, 4) else @as(u6, @intCast((fld(w, 7) & 8) << 2));
    const a = left << width;
    const b = if (immediate) ~o[0].imm else slot(x, w, 3).* << width;
    // For CMP, signed less-than is N xor V. Obtain V from that
    // relation and the wrapped sign, and C from unsigned ordering.
    // N contributes to bits 3 and 0 before the xor with signed LT.
    const n: u32 = @intCast((a -% b) >> 63);
    const less: u32 = @intFromBool(@as(i64, @bitCast(a)) < @as(i64, @bitCast(b)));
    const zero: u32 = @intFromBool(a == b);
    const carry: u32 = @intFromBool(a >= b);
    nzcvPtr(x).* = ((n * 9 ^ less) | (zero << 2) | (carry << 1)) << 28;
}

/// The first 8 bytes of an op in one load.
inline fn word(o: [*]const Op) u64 {
    return @as(*const u64, @ptrCast(o)).*;
}

// Statistics use logical handlers even when one dispatch covers several
// slots. op_hist[144..150] is reserved below tier.Ar.base.
inline fn countOp(cpu: *Cpu, comptime h: H) void {
    if (!kwemu.stats_on) return;
    cpu.priv.stats.op_hist[@intFromEnum(h)] += 1;
    const g = &cpu.priv.stats.jit.hb_gen;
    if (h != .goto) g[@intCast(g[tier.Ax.cur])] += 1;
}
inline fn groupStat(cpu: *Cpu, comptime index: usize) void {
    if (kwemu.stats_on) cpu.priv.stats.op_hist[144 + index] += 1;
}

/// Run the ops from `o0` until one does not return .cont. A block of `n`
/// instructions that branches back to its own start (pc0) runs again
/// here, each pass charged to `left0` while it covers the pass, no
/// interrupt is pending and no other CPU invalidated code (the poll at
/// every block end); anything that could invalidate the block itself (a
/// store into decoded code, IC IVAU) ends it with .stop.
pub inline fn runOps(o0: [*]const Op, x: [*]u64, cpu: *Cpu, block: *const kwemu.Block, left0: u64) Exit {
    // The shared-memory kernel lowers its Wasm64 object after linking.
    // Inline here so LLVM can forward the exit fields into the tier loop.
    // For standalone Wasm, keep the smaller call boundary instead.
    if (c.smp) return @call(.always_inline, dispatch, .{ o0, x, cpu, block, left0 });
    // One Wasm i64. Bits 0..2 are the exit, bits 4..10 the final
    // op index (including a possible goto after word 64). Only the
    // extra work of a self loop occupies the remaining high bits.
    const result = @call(.never_inline, dispatch, .{ o0, x, cpu, block, left0 });
    return .{
        .next = @enumFromInt(result & 7),
        .op = o0 + @as(usize, @intCast((result >> 4) & 127)),
        .extra = result >> 11,
        .target = 0, // Packed dispatch already published the PC.
    };
}

comptime {
    std.debug.assert(@sizeOf(Op) == 16);
    std.debug.assert(tier.max_block < 128);
    for (@typeInfo(Next).@"enum".fields) |field| std.debug.assert(field.value < 8);
}

fn dispatch(o0: [*]const Op, x: [*]u64, cpu: *Cpu, block: *const kwemu.Block, left0: u64) if (c.smp) Exit else u64 {
    @setEvalBranchQuota(180000);
    const end_pc = block.end_pc;
    const pc0 = block.pc;
    const size: u64 = block.ninsn;
    // A larger caller budget stays intact in the tier loop. At most
    // this much extra work fits in a single return value, so yield back
    // at a full block boundary before the delta could overflow.
    const packed_limit = @min(left0, std.math.maxInt(u53));
    var left: u64 = packed_limit;
    var extra: u64 = 0;
    var o = o0;
    const P = @import("plan.zig");
    var w = word(o);
    // One central dispatch (a plain loop around the switch); see kwemu.md.
    // What follows an op that does not continue is outside the switch, so
    // inlining handlers does not copy it into every kind that can leave
    // (a64/performance.md, Rejected designs: the smaller function runs cold
    // code 4-8% faster).
    while (true) {
        groupStat(cpu, 0);
        var destination: u64 = 0;
        const target = if (c.smp) &destination else &x[ops.zr];
        const r: Next = switch (@as(u8, @truncate(w))) {
            inline P.eq_i, P.eq_r => |id| blk: {
                const immediate = id == P.eq_i;
                if (!@import("kwemu_options").pairs) unreachable;
                const lhs = slot(x, w, 2).*;
                while (true) {
                    countOp(cpu, if (immediate) .adds_i else .adds_rr);
                    countOp(cpu, .bcond_x);
                    groupStat(cpu, 1);
                    groupStat(cpu, 2);
                    groupStat(cpu, 4);
                    const width = if (immediate) sh(w, 4) else @as(u6, @intCast((fld(w, 7) & 8) << 2));
                    const right = if (immediate) ~o[0].imm else slot(x, w, 3).* << width;
                    o += 1;
                    if ((lhs << width) == right) {
                        // Equal subtraction always leaves Z and C set.
                        nzcvPtr(x).* = 0x6000_0000;
                        target.* = o[0].imm;
                        break :blk .side;
                    }
                    // No interruption point before the next flag write.
                    if (@intFromEnum(o[1].h) != id) break :blk .cont;
                    o += 1;
                    w = word(o);
                }
            },
            inline P.cmp_i, P.cmp_r => |id| blk: {
                if (!@import("kwemu_options").pairs) unreachable;
                countOp(cpu, if (id == P.cmp_i) .adds_i else .adds_rr);
                countOp(cpu, .bcond_x);
                groupStat(cpu, 1);
                groupStat(cpu, 2);
                groupStat(cpu, 4);
                compare(id == P.cmp_i, x, slot(x, w, 2).*, w, o);
                o += 1;
                break :blk doOp(.bcond_x, word(o), o, x, cpu, end_pc, target);
            },
            inline P.forwarded...P.cmp_i - 1 => |id| blk: {
                if (!@import("kwemu_options").pairs) unreachable;
                const load = P.loads[(id - P.forwarded) / 2];
                const immediate = (id - P.forwarded) & 1 == 0;
                groupStat(cpu, 1);
                countOp(cpu, load);
                const value = loadImmediate(load, cpu, x, w, o[0].imm) orelse break :blk .fault;
                // Commit first. The register RHS may name this same
                // register. A load fault returns with o still on the load.
                slot(x, w, 1).* = value;
                o += 1;
                groupStat(cpu, 2);
                countOp(cpu, if (immediate) .adds_i else .adds_rr);
                compare(immediate, x, value, word(o), o);
                groupStat(cpu, 3);
                groupStat(cpu, 4);
                countOp(cpu, .bcond_x);
                o += 1;
                break :blk doOp(.bcond_x, word(o), o, x, cpu, end_pc, target);
            },
            inline P.kinds...P.kinds + P.pairs.len - 1 => |id| blk: {
                if (!@import("kwemu_options").pairs) unreachable;
                const pair = P.pairs[id - P.kinds];
                groupStat(cpu, 1);
                countOp(cpu, pair[0]);
                const r0 = doOp(pair[0], w, o, x, cpu, end_pc, target);
                if (r0 != .cont) break :blk r0;
                o += 1;
                groupStat(cpu, 2);
                countOp(cpu, pair[1]);
                if ((pair[0] == .adds_rr or pair[0] == .adds_i) and pair[1] == .bcond_x) groupStat(cpu, 4);
                const r1 = doOp(pair[1], word(o), o, x, cpu, end_pc, target);
                if (pair[1] == .adds_rr or pair[1] == .adds_i or pair[1] == .ands_i) {
                    const id1 = @intFromEnum(o[0].h);
                    if ((id1 >= P.kinds and id1 < P.kinds + 3) or id1 >= P.cmp_i) {
                        o += 1;
                        groupStat(cpu, 3);
                        countOp(cpu, .bcond_x);
                        if (pair[1] == .adds_rr or pair[1] == .adds_i) groupStat(cpu, 4);
                        break :blk doOp(.bcond_x, word(o), o, x, cpu, end_pc, target);
                    }
                }
                break :blk r1;
            },
            else => unreachable,
            inline 0...P.kinds - 1 => |id| blk: {
                const h: H = @enumFromInt(id);
                countOp(cpu, h);
                if (h == .generic and !kwemu.stats_on) {
                    // A final generic op is followed by a synthetic goto.
                    // Keep the single-op callback and its trap handling.
                    // Advance the cursor only after normal retirement.
                    while (true) {
                        const step = doOp(h, w, o, x, cpu, end_pc, target);
                        if (step != .cont or o[1].h != h) break :blk step;
                        o += 1;
                        w = word(o);
                    }
                }
                if (@import("kwemu_options").runs and !kwemu.stats_on and
                    (h == .ldp64 or h == .stp64 or h == .mov))
                {
                    // These are never terminators. A continuing op has a
                    // successor, possibly a synthetic goto. Advance only
                    // after success so faults and code writes still report
                    // the exact slot, even on a mid-block JIT hand-back.
                    while (true) {
                        const step = doOp(h, w, o, x, cpu, end_pc, target);
                        if (step != .cont or o[1].h != h) break :blk step;
                        o += 1;
                        w = word(o);
                    }
                }
                const next = doOp(h, w, o, x, cpu, end_pc, target);
                if (@import("kwemu_options").fuse and !kwemu.stats_on and (h == .adds_i or h == .adds_rr)) {
                    // Both operations always have a successor. Leave the
                    // two op slots intact for JIT entries, budgets and
                    // exact side-exit refunds.
                    if (o[1].h == .bcond_x) {
                        o += 1;
                        break :blk doOp(.bcond_x, word(o), o, x, cpu, end_pc, target);
                    }
                }
                break :blk next;
            },
        };
        if (r != .cont) {
            if (!c.smp) {
                if (r == .done and x[ops.zr] == pc0 and left >= size and tier.quiet(cpu)) {
                    left -= size;
                    x[ops.zr] = 0;
                    o = o0;
                    w = word(o);
                    continue;
                }
                const bytes: u32 = @intCast(@intFromPtr(o) - @intFromPtr(o0));
                const result = bytes | @intFromEnum(r);
                return result | ((packed_limit - left) << 11);
            }
            if (r == .done and destination == block.pc) {
                // A hand-back has left0 == 0. Only self-loops can use
                // additional countdown credit, so limit them here.
                const jc = @import("../emu/jitcore.zig");
                const limit: u64 = if (jc.enabled and block.jx.st != jc.never)
                    @min(left0, block.jx.st)
                else
                    left0;
                const n = block.ninsn;
                if (limit - extra >= n and tier.quiet(cpu)) {
                    extra += n;
                    o = o0;
                    w = word(o);
                    continue;
                }
            }
            // The caller publishes the PC for branch exits. On a
            // trap or fault it computes the exact PC from the op index.
            return .{ .next = r, .op = o, .extra = extra, .target = destination };
        }
        o += 1;
        w = word(o);
    }
}

comptime {
    std.debug.assert(@import("builtin").cpu.arch.endian() == .little); // word() field layout
}
