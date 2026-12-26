// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
//! Compile a single-entry interval. Zero leaves the current instruction
//! to the ordinary emitter. Scratch storage never lives across a recursive
//! region emission or in the persistent CPU layout.
const jit = @import("../jit/emit.zig");
const compact = @import("kwemu_options").compact_a64;
const lift = @import("lift.zig");
const optimize = @import("optimize.zig");
const wasm = @import("wasm.zig");
const ir = @import("ir.zig");

pub noinline fn compile(e: *jit.Emit, ops: []const jit.Op, at: jit.At) usize {
    var block: ir.Block = .{};
    lift.lift(&block, ops);
    if (block.count() < 2) return 0;
    optimize.run(&block, compact);
    jit.prepareRegisters(e);
    wasm.emit(e, &block, ops, at, compact);
    return block.count();
}
