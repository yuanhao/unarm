// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
//! Connect UnoARM's compiler to the ABI 9 JIT. Each call sees only the
//! prefix of one block or region member approved by upstream.
const options = @import("kwemu_options");
const jit = @import("../jit/emit.zig");
const optimizer = @import("../jit/optimizer.zig");
const proven = @import("proven.zig");
const baseline = @import("baseline.zig");
const pipeline = @import("pipeline.zig");
const policy = @import("policy.zig");
const Block = @import("../../emu/kwemu.zig").Block;

pub fn emitSlice(e: *jit.Emit, all: []const jit.Op, b: *const Block, self_loop: bool) u64 {
    if (options.baseline and self_loop and e.rg == null and !e.x.fp_checked and baseline.eligible(all))
        return baseline.emit(e, all, b);
    var pc = b.pc;
    var k: usize = 0;
    while (k < all.len) {
        // Upstream owns FP check segments and their precise hand-back
        // points. Leave the entire member on its normal path in that case.
        if (!e.x.fp_checked) {
            const tail = all[k..];
            const at = jit.At{ .k = k, .pc = pc, .b = b, .self_loop = self_loop };
            const n = if (options.full_ir) 0 else optimizer.window(tail);
            const used = if (options.proven_ir)
                proven.compile(e, tail, n, at)
            else if (options.full_ir or (options.selective_ir and policy.choose(tail, n) != .fallback))
                pipeline.compile(e, tail, at)
            else
                0;
            if (used != 0) {
                // A lifted interval can end at a conditional side exit.
                pc = jit.nextPc(tail[used - 1], pc +% (used - 1) * 4);
                k += used;
                continue;
            }
            if (n >= 2) {
                jit.prepareRegisters(e);
                if (options.selective_ir and n == 2 and policy.independent(tail[0..2])) {
                    jit.alu.emit(e, tail[0], at);
                    jit.alu.emit(e, tail[1], .{ .k = k + 1, .pc = pc +% 4, .b = b, .self_loop = self_loop });
                } else {
                    optimizer.compile(e, tail[0..n]);
                }
                pc +%= n * 4;
                k += n;
                continue;
            }
        }
        jit.emitOp(e, all[k], k, pc, b, self_loop);
        pc = jit.nextPc(all[k], pc);
        k += 1;
    }
    return pc;
}
