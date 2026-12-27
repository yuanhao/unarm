// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
//! Connect UnoARM's local compiler to kwemu's ABI 9 JIT. Each call
//! receives just the part of a single member authorized for translation.
const jit = @import("../jit/emit.zig");
const optimizer = @import("../jit/optimizer.zig");
const policy = @import("policy.zig");
const pipeline = @import("pipeline.zig");
const Block = @import("../../emu/kwemu.zig").Block;

pub fn emitSlice(e: *jit.Emit, all: []const jit.Op, b: *const Block, self_loop: bool) u64 {
    var pc = b.pc;
    var k: usize = 0;
    while (k < all.len) {
        // Upstream owns FP check segments and their precise hand-back
        // points. Leave the entire member on its normal path in that case.
        if (!e.x.fp_checked) {
            const tail = all[k..];
            const n = optimizer.window(tail);
            if (policy.choose(tail, n) != .fallback) {
                const used = pipeline.compile(e, tail, .{ .k = k, .pc = pc, .b = b, .self_loop = self_loop });
                if (used != 0) {
                    pc = jit.nextPc(tail[used - 1], pc +% (used - 1) * 4);
                    k += used;
                    continue;
                }
            }
            if (n >= 2 and !(n == 2 and policy.independent(tail[0..2]))) {
                jit.prepareRegisters(e);
                optimizer.compile(e, tail[0..n]);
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
