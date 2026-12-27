// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
//! Color read-only integer inputs whose live ranges are confined to
//! different blocks of the same Wasm function. A member can be entered
//! from the host or any predecessor. Its first instruction reloads its
//! private inputs in either case, so no edge needs a parallel move.
const std = @import("std");

/// Consume each block's read set and replace it with its private inputs.
/// Registers that can be stored on ANY exit keep a unique home throughout.
pub fn partition(reads: []u32, writes: u32) u32 {
    var seen: u32 = 0;
    var excluded = writes;
    for (reads) |mask| {
        excluded |= seen & mask;
        seen |= mask;
    }
    const private = seen & ~excluded;
    if (@popCount(private) < 2) return 0;
    for (reads) |*mask| {
        mask.* &= private;
        // A single owner for all candidates saves no physical locals.
        if (mask.* == private) return 0;
    }
    return private;
}

/// First-fit is optimal here. Each block needs distinct colors for its
/// inputs, while the colors of all other blocks are available at entry.
pub fn assign(reads: []const u32, slots: []u8, next: *u8) void {
    const start = next.*;
    for (reads) |mask| {
        var rest = mask;
        var id = start;
        while (rest != 0) : (rest &= rest - 1) {
            const slot = &slots[@ctz(rest)];
            std.debug.assert(slot.* == 0);
            slot.* = id;
            id += 1;
        }
        next.* = @max(next.*, id);
    }
}

test "a64 jit optimizing compiler: region inputs preserve shared and written registers, including SP" {
    var reads = [_]u32{ 0b11011, 0b101010, 0x80000002 };
    try std.testing.expectEqual(@as(u32, 0x80000031), partition(&reads, 0b1000));
    try std.testing.expectEqualSlices(u32, &.{ 0b10001, 0b100000, 0x80000000 }, &reads);
    var slots: [32]u8 = @splat(0);
    var next: u8 = 4;
    assign(&reads, &slots, &next);
    try std.testing.expectEqual(@as(u8, 6), next);
    try std.testing.expect(slots[0] == 4 and slots[4] == 5 and slots[5] == 4 and slots[31] == 4);
    try std.testing.expect(slots[1] == 0 and slots[3] == 0);
    var common = [_]u32{ 7, 1, 1 };
    try std.testing.expectEqual(@as(u32, 0), partition(&common, 0));
}
