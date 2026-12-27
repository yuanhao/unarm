// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
//! Inspect the production lifter and optimization passes without running a
//! guest. Input is a linear sequence of AArch64 instruction words at PC 0.
const std = @import("std");
const O = @import("a64/ops.zig");
const ir = @import("a64/compiler/ir.zig");
const lift = @import("a64/compiler/lift.zig");
const opt = @import("a64/compiler/optimize.zig");
const policy = @import("a64/compiler/policy.zig");
const proven = @import("a64/compiler/proven.zig");
const integer = @import("a64/jit/optimizer.zig");
const options = @import("kwemu_options");

fn usage(io: std.Io) !u8 {
    try std.Io.File.stderr().writeStreamingAll(io, "usage: zig build inspect-ir -- 12800000 3100041f 9a820023 54000042\n");
    return 2;
}

fn register(out: *std.ArrayList(u8), gpa: std.mem.Allocator, r: u8) !void {
    switch (r) {
        ir.zr => try out.appendSlice(gpa, "xzr"),
        O.sp => try out.appendSlice(gpa, "sp"),
        else => try out.print(gpa, "x{d}", .{r}),
    }
}

fn describe(out: *std.ArrayList(u8), gpa: std.mem.Allocator, v: ir.Value) !void {
    if (v.dst != ir.zr) {
        try register(out, gpa, v.dst);
        try out.appendSlice(gpa, " = ");
    }
    if (v.flags == .known and v.dst == ir.zr) return;
    try out.print(gpa, "{s} ", .{@tagName(v.kind)});
    if (v.kind == .literal) {
        try out.print(gpa, "0x{x}", .{v.imm});
    } else {
        try register(out, gpa, v.lhs);
        switch (v.kind) {
            .copy => {},
            .insert => try out.print(gpa, ", 0x{x} at bit {d}", .{ v.half, v.pre }),
            .ubfm, .sbfm => try out.print(gpa, ", shifts ({d}, {d}, {d})", .{ v.pre, v.right, v.post }),
            .bfm, .extr => {
                try out.appendSlice(gpa, ", ");
                try register(out, gpa, v.rhs);
                if (v.kind == .bfm)
                    try out.print(gpa, ", shifts ({d}, {d}, {d})", .{ v.pre, v.right, v.post })
                else
                    try out.print(gpa, ", offset {d}", .{v.right});
            },
            .madd, .msub, .smaddl, .smsubl, .umaddl, .umsubl => {
                try out.appendSlice(gpa, if (v.kind.subtract()) " - " else " + ");
                try register(out, gpa, v.rhs);
                try out.appendSlice(gpa, " * ");
                try register(out, gpa, v.factor);
            },
            .select => {
                try out.appendSlice(gpa, ", ");
                try register(out, gpa, v.rhs);
                if (v.invert) try out.appendSlice(gpa, " inverted");
                if (v.increment) try out.appendSlice(gpa, " + 1");
                try out.print(gpa, ", mask 0x{x}", .{v.imm});
            },
            else => {
                try out.appendSlice(gpa, ", ");
                if (v.rhs == ir.zr) try out.print(gpa, "0x{x}", .{v.imm}) else try register(out, gpa, v.rhs);
                const m = v.operand;
                if (m.left != 0) try out.print(gpa, ", LSL #{d}", .{m.left});
                if (m.right != 0) try out.print(gpa, ", {s} #{d}", .{ if (m.rotate) "ROR" else if (m.signed) "ASR" else "LSR", m.right });
                if (m.invert) try out.appendSlice(gpa, " inverted");
            },
        }
    }
    if (v.narrow) try out.appendSlice(gpa, " (W)");
    if (v.flags != .none) try out.appendSlice(gpa, ", ");
}

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 2) return usage(init.io);
    const ops = try init.gpa.alloc(O.Op, args.len - 1);
    defer init.gpa.free(ops);
    for (args[1..], 0..) |arg, i| {
        if (arg.len != 8) return usage(init.io);
        for (arg) |ch| if (!std.ascii.isHex(ch)) return usage(init.io);
        const word = try std.fmt.parseInt(u32, arg, 16);
        ops[i] = O.decode(word, i * 4).op();
    }
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(init.gpa);
    try render(&out, init.gpa, args[1..], ops);
    try std.Io.File.stdout().writeStreamingAll(init.io, out.items);
    return 0;
}

fn render(out: *std.ArrayList(u8), gpa: std.mem.Allocator, words: []const [:0]const u8, ops: []const O.Op) !void {
    var i: usize = 0;
    while (i < ops.len) {
        var b: ir.Block = .{};
        if (options.proven_ir or options.selective_ir or !options.unoarm_ir) {
            const n = if (options.optimize_a64) integer.window(ops[i..]) else 0;
            const route: ?[]const u8 = blk: {
                if (options.proven_ir) {
                    if (proven.inspect(ops[i..], n)) |accepted| {
                        b = accepted;
                        try out.appendSlice(gpa, "proven IR  ");
                        break :blk null;
                    }
                } else if (options.selective_ir) {
                    const reason = policy.choose(ops[i..], n);
                    if (reason != .fallback) {
                        try out.print(gpa, "IR candidate ({s})  ", .{@tagName(reason)});
                        break :blk null;
                    }
                    if (n == 2 and policy.independent(ops[i..][0..2])) break :blk "independent ALU pair";
                }
                break :blk if (n < 2) "ordinary emitter" else "integer optimizer";
            };
            if (route) |fallback| {
                const count = @max(n, 1);
                try out.print(gpa, "+{x:0>4} {s}  {d} guest instruction{s}\n", .{ i * 4, fallback, count, if (count == 1) "" else "s" });
                i += count;
                continue;
            }
        }
        if (!options.proven_ir) {
            lift.lift(&b, ops[i..]);
            if (b.count() < 2) {
                try out.print(gpa, "+{x:0>4} {s}  {s} -> ordinary emitter\n", .{ i * 4, words[i], @tagName(ops[i].h) });
                i += 1;
                continue;
            }
            opt.run(&b, options.compact_a64);
        }
        try out.print(gpa, "window +{x:0>4}  {d} guest instructions\n", .{ i * 4, b.count() });
        for (b.code[0..b.len]) |v| {
            try out.print(gpa, "+{x:0>4} {s}  {s} -> ", .{ i * 4, words[i], @tagName(ops[i].h) });
            i += 1;
            if (!v.keep) {
                try out.appendSlice(gpa, "eliminated\n");
                continue;
            }
            try describe(out, gpa, v);
            switch (v.flags) {
                .none => {},
                .known => try out.print(gpa, "NZCV = {b:0>4}", .{v.nzcv}),
                .dynamic => try out.appendSlice(gpa, "runtime NZCV"),
            }
            try out.append(gpa, '\n');
        }
        if (b.guard != null) {
            const edge = if (b.taken) |taken| (if (taken) "taken" else "fall through") else "runtime condition";
            try out.print(gpa, "+{x:0>4} {s}  {s} -> {s}\n", .{ i * 4, words[i], @tagName(ops[i].h), edge });
            i += 1;
        }
    }
}

test "a64 jit optimizing compiler: inspector shows only proven windows and preserves fallback offsets" {
    if (!options.proven_ir) return error.SkipZigTest;
    const t = std.testing;
    const words = [_][:0]const u8{
        "eb0500bf", "54000040", // CMP X5,X5 followed by B.EQ
        "eb0600bf", "54000040", // CMP X5,X6 has no proof
        "91000420", "91000462", // the ordinary integer optimizer handles both
    };
    var ops: [words.len]O.Op = undefined;
    for (words, 0..) |word, i| ops[i] = O.decode(try std.fmt.parseInt(u32, word, 16), i * 4).op();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(t.allocator);
    try render(&out, t.allocator, &words, &ops);
    try t.expectEqualStrings(
        "proven IR  window +0000  2 guest instructions\n" ++
            "+0000 eb0500bf  adds_rr -> NZCV = 0110\n" ++
            "+0004 54000040  bcond -> taken\n" ++
            "+0008 ordinary emitter  1 guest instruction\n" ++
            "+000c ordinary emitter  1 guest instruction\n" ++
            "+0010 integer optimizer  2 guest instructions\n",
        out.items,
    );
}
