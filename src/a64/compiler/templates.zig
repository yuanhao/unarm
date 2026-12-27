// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
//! VM-local A64 -> Wasm translation rendezvous. Shared kernel instances
//! see the same bank in linear memory. Neither guest addresses nor a hash
//! authorize execution. A hit substitutes only for a successful emission.
//! The caller still tenures, relocates, binds and validates on its own CPU.
const std = @import("std");
const opts = @import("kwemu_options");
const jc = @import("../../emu/jitcore.zig");
const kw = @import("../../emu/kwemu.zig");
const path = @import("../../emu/path.zig");
const a64 = @import("../jit/emit.zig");
const Cpu = kw.Cpu;
const Block = kw.Block;

const Context = struct {
    isa: u64,
    caps: u32,
    base: u32,
    maximum: u32,
    count: u8,
    limit: u8,
    closed: bool,
    chain: bool,
    table: bool,
    simd: bool,
    fma: bool,

    fn init(cpu: *Cpu, rg: ?*jc.Region, limit: usize, closed: bool) Context {
        const st = &cpu.priv.jit;
        return .{
            .isa = cpu.priv.a64.isa,
            .caps = st.caps,
            .base = st.slot_base,
            .maximum = st.region_max,
            .count = if (rg) |r| @intCast(r.n) else 1,
            .limit = if (rg == null) @intCast(limit) else 0,
            .closed = closed,
            .chain = st.chain,
            .table = jc.table_ok,
            .simd = jc.simd_ok,
            .fma = jc.fma_ok,
        };
    }
};

const Member = struct {
    pc: u64,
    end: u64,
    index: u32,
    hint: u32,
    n: u8,
    instructions: u8,

    fn init(b: *const Block, rg: ?*jc.Region, i: usize) Member {
        // Only the stable target fragment and side exit affect emission.
        // Never compare the run length, compiled slot or local arena offset.
        // Stable direct exits do not specialize code. The region has
        // already been ordered and any trace truncation is in the ops.
        const observed = if (rg) |r| path.learns and b.jx.st < jc.compiled and path.stable(b.jx.hits) and
            (path.sideIndex(b.jx.hits) != 0 or a64.indirect(a64.ops(r.cpu, b)[b.n - 1])) else false;
        return .{
            .pc = b.pc,
            .end = b.end_pc,
            .index = if (rg) |r| r.idx[i] else 0,
            .hint = if (observed) (b.jx.hits & 0x03ff_ffff) | 0x8000_0000 |
                (if (b.jx.st == jc.never) @as(u32, 0x4000_0000) else 0) else 0,
            .n = b.n,
            .instructions = b.ninsn,
        };
    }
};

// Preserve the original Wasm length, including every enclosing section.
// If the CPU-local load offset changes ULEB width, just emit locally.
fn writeOffset(bytes: []u8, at: usize, value: u64) bool {
    var v = value;
    for (bytes[at..]) |*byte| {
        const more = byte.* & 0x80;
        byte.* = @as(u8, @truncate(v & 127)) | more;
        v >>= 7;
        if (more == 0) return v == 0;
        if (v == 0) return false;
    }
    return false;
}

fn rebase(bytes: []u8, sites: jc.Region.Sites, old: u32, new: u32) bool {
    // All four ways in a block set have the same signed LEB width.
    // Only the two low bits of the i64.const differ.
    if (old >> 2 != new >> 2) return false;
    bytes[sites.index] = (bytes[sites.index] & 0xfc) | @as(u8, @truncate(new & 3));
    const at = jc.blocks_off + @as(u64, new) * @sizeOf(Block);
    return writeOffset(bytes, sites.op, at + @offsetOf(Block, "op")) and
        writeOffset(bytes, sites.generation, at + @offsetOf(Block, "tgen"));
}

const count = 256;
const capacity = 8192;
const Cell = struct {
    owner: u32 align(128) = 0,
    size: u16 = 0,
    prefix: u8 = 0,
    producer: usize = 0,
    context: Context = undefined,
    members: [jc.max_members]Member = undefined,
    reloc: [jc.max_members]u16 = undefined,
    sites: [jc.max_members]jc.Region.Sites = undefined,
    // Normalized, padding-free Op bytes followed by a Wasm template.
    data: [capacity]u8 = undefined,

    const Claim = enum { acquired, retry, bypass };

    fn acquire(self: *Cell, token: u32, may_retry: bool) Claim {
        const busy = @cmpxchgStrong(u32, &self.owner, 0, token, .acquire, .monotonic) orelse return .acquired;
        // One contender at most can mark an outstanding emission. Even if
        // its owner is suspended, all subsequent contenders proceed locally.
        if (may_retry and busy == token and
            @cmpxchgStrong(u32, &self.owner, token, token | 1, .monotonic, .monotonic) == null)
            return .retry;
        return .bypass;
    }

    fn release(self: *Cell) void {
        @atomicStore(u32, &self.owner, 0, .release);
    }

    fn restore(self: *const Cell, cpu: *Cpu, head: *const Block, rg: ?*jc.Region, ctx: Context, limit: *usize) ?usize {
        if (self.size == 0 or !std.meta.eql(self.context, ctx)) return null;
        var pos: usize = 0;
        for (0..ctx.count) |i| {
            const b = if (rg) |r| r.block(i) else head;
            var key = Member.init(b, rg, i);
            // Only v1 records every reference to the block index. v2 can
            // also emit curV2 on individual exits and requires exact indices.
            if (rg != null and ctx.caps & jc.cap_v2 == 0) key.index = self.members[i].index;
            if (!std.meta.eql(self.members[i], key)) return null;
            const bytes = std.mem.sliceAsBytes(a64.ops(cpu, b));
            if (!std.mem.eql(u8, self.data[pos..][0..bytes.len], bytes)) return null;
            pos += bytes.len;
        }
        @memcpy(cpu.priv.jit.buf[0..self.size], self.data[pos..][0..self.size]);
        if (rg) |r| {
            for (0..r.n) |i| {
                r.op_patch[i] = self.reloc[i];
                if (r.idx[i] == self.members[i].index) continue;
                if (!rebase(cpu.priv.jit.buf[0..self.size], self.sites[i], self.members[i].index, r.idx[i])) return null;
            }
        }
        limit.* = self.prefix;
        return self.size;
    }

    fn publish(self: *Cell, cpu: *Cpu, head: *const Block, rg: ?*jc.Region, ctx: Context, limit: usize, size: usize) bool {
        var needed = size;
        for (0..ctx.count) |i| {
            const b = if (rg) |r| r.block(i) else head;
            needed += @as(usize, b.n) * @sizeOf(a64.Op);
        }
        // Overflow never displaces a usable entry or saves a partial key.
        if (needed > capacity) return false;
        var pos: usize = 0;
        for (0..ctx.count) |i| {
            const b = if (rg) |r| r.block(i) else head;
            self.members[i] = Member.init(b, rg, i);
            const bytes = std.mem.sliceAsBytes(a64.ops(cpu, b));
            @memcpy(self.data[pos..][0..bytes.len], bytes);
            pos += bytes.len;
        }
        @memcpy(self.data[pos..][0..size], cpu.priv.jit.buf[0..size]);
        if (rg) |r| {
            for (r.op_patch[0..r.n], 0..) |at, i| {
                self.reloc[i] = @intCast(at);
                if (ctx.caps & jc.cap_v2 == 0) self.sites[i] = r.sites[i];
                // Keep the worker's op number out of the shared template.
                // install() patches every operand after local tenure.
                @memset(self.data[pos + at ..][0..5], 0);
            }
        }
        self.producer = @intFromPtr(cpu);
        self.context = ctx;
        self.prefix = @intCast(limit);
        self.size = @intCast(size);
        return true;
    }
};

var bank: [count]Cell align(128) = @splat(.{});

fn mix(pc: u64, members: u64) u64 {
    return (pc ^ (pc >> 32) ^ members) *% 0x9e3779b97f4a7c15;
}

// Keep the original primary. A different byte chooses a distinct
// alternate in the same bank, even for aligned guest PCs. Neither
// index nor the contention token is evidence of a matching translation.
fn index(mixed: u64, way: usize) u8 {
    const primary: u8 = @truncate(mixed >> 56);
    if (way == 0) return primary;
    const step: u8 = @truncate(mixed >> 48);
    return primary ^ (step | 1);
}

fn claimToken(mixed: u64) u32 {
    return (@as(u32, @truncate(mixed >> 16)) | 2) & ~@as(u32, 1);
}

/// Zero is a one-pass deferral, never a length sent to the host. A busy
/// cell cannot block execution, growth, or an eager host's first entry.
pub fn translate(cpu: *Cpu, b: *const Block, rg: ?*jc.Region, limit: *usize, closed: bool, may_defer: bool, flags: *u32, comptime emit: anytype) jc.Error!usize {
    flags.* = if (rg == null) 1 else 1 | 8;
    const mixed = mix(b.pc, if (rg) |r| r.n else 0);
    const token = claimToken(mixed);
    const delay = may_defer and !closed and cpu.priv.jit.caps & jc.cap_eager == 0;
    for (0..2) |way| {
        const cell = &bank[index(mixed, way)];
        switch (cell.acquire(token, way == 0 and delay)) {
            .retry => return 0,
            .bypass => {
                flags.* |= 16;
                return emit(cpu, b, rg, limit, closed);
            },
            .acquired => {},
        }
        defer cell.release();
        const ctx = Context.init(cpu, rg, limit.*, closed);
        if (cell.restore(cpu, b, rg, ctx, limit)) |size| {
            flags.* |= 2;
            if (cell.producer != @intFromPtr(cpu)) flags.* |= 4;
            return size;
        }
        // A primary miss with a resident entry leaves it intact. The
        // loop scope releases that claim before trying the alternate.
        // On an alternate miss, replace only after a successful emission.
        if (way == 0 and cell.size != 0) continue;
        const size = try emit(cpu, b, rg, limit, closed);
        if (cell.publish(cpu, b, rg, ctx, limit.*, size)) flags.* |= 32;
        return size;
    }
    unreachable;
}

test "a64 jit optimizing compiler: a suspended producer can defer only one contender" {
    const t = std.testing;
    const c = try t.allocator.create(Cell);
    defer t.allocator.destroy(c);
    c.* = .{};
    try t.expectEqual(Cell.Claim.acquired, c.acquire(42, true));
    try t.expectEqual(Cell.Claim.bypass, c.acquire(44, true));
    try t.expectEqual(Cell.Claim.bypass, c.acquire(42, false));
    try t.expectEqual(Cell.Claim.retry, c.acquire(42, true));
    try t.expectEqual(Cell.Claim.bypass, c.acquire(42, true));
    c.release();
    try t.expectEqual(Cell.Claim.acquired, c.acquire(44, false));
    c.release();
    try t.expect(@sizeOf(@TypeOf(bank)) <= 2304 * 1024);
}

test "a64 jit optimizing compiler: block relocation must preserve the Wasm operand width" {
    const t = std.testing;
    var bytes = [_]u8{ 0xaa, 0x80, 1, 0xbb };
    try t.expect(writeOffset(&bytes, 1, 16383));
    try t.expectEqualSlices(u8, &.{ 0xaa, 0xff, 0x7f, 0xbb }, &bytes);
    try t.expect(!writeOffset(&bytes, 1, 16384));
    try t.expect(!writeOffset(&bytes, 1, 127));
    try t.expect(!rebase(&bytes, .{ .index = 0, .op = 1, .generation = 2 }, 3, 4));
}

test "a64 jit optimizing compiler: exact template inputs, failed emission and overflow" {
    if (!opts.multicore or !jc.enabled) return error.SkipZigTest;
    const t = std.testing;
    const Machine = @import("../machine.zig").Machine;
    var m = try Machine.init(t.allocator);
    defer m.deinit();
    const cpu = m.cpu;
    var block = Block{ .pc = 0x24000, .end_pc = 0x24004, .tgen = 1, .host = 0, .op = 0, .n = 1, .ninsn = 1, .mask = 1 };
    const op = &cpu.opArena(a64.Op)[0];
    op.* = @import("../ops.zig").decode(0x91000400, block.pc).op();
    const cell = try t.allocator.create(Cell);
    defer t.allocator.destroy(cell);
    cell.* = .{};
    const ctx = Context.init(cpu, null, 1, false);
    const buf = &cpu.priv.jit.buf;
    var limit: usize = 1;
    buf[0] = 77;
    try t.expect(cell.publish(cpu, &block, null, ctx, 1, 1));
    try t.expect(!cell.publish(cpu, &block, null, ctx, 1, capacity));
    buf[0] = 0;
    inline for (@typeInfo(Context).@"struct".fields) |field| {
        var changed = ctx;
        const p = &@field(changed, field.name);
        p.* = if (field.type == bool) !p.* else p.* ^ 1;
        try t.expect(cell.restore(cpu, &block, null, changed, &limit) == null);
    }
    op.imm ^= 1;
    try t.expect(cell.restore(cpu, &block, null, ctx, &limit) == null);
    op.imm ^= 1;
    block.pc += 4;
    try t.expect(cell.restore(cpu, &block, null, ctx, &limit) == null);
    block.pc -= 4;
    try t.expectEqual(0, buf[0]);
    try t.expectEqual(@as(?usize, 1), cell.restore(cpu, &block, null, ctx, &limit));
    try t.expectEqual(77, buf[0]);

    const fail = struct {
        fn emit(_: *Cpu, _: *const Block, _: ?*jc.Region, _: *usize, _: bool) jc.Error!usize {
            return error.Overflow;
        }
    };
    var flags: u32 = 1;
    // Both attempts must acquire the slot and return the actual error.
    for (0..2) |_| {
        try t.expectError(error.Overflow, translate(cpu, &block, null, &limit, false, true, &flags, fail.emit));
        try t.expectEqual(1, flags);
    }
}

test "a64 jit optimizing compiler: two versions at one PC reuse distinct cells and never wait" {
    if (!opts.multicore or !jc.enabled) return error.SkipZigTest;
    const t = std.testing;
    const Machine = @import("../machine.zig").Machine;
    var m = try Machine.init(t.allocator);
    defer m.deinit();
    const cpu = m.cpu;
    // The host capabilities are part of the template key. Exercise
    // deferral with the same non-eager host throughout the test.
    cpu.priv.jit.caps &= ~jc.cap_eager;
    const block = Block{ .pc = 0x26000, .end_pc = 0x26004, .tgen = 1, .host = 0, .op = 0, .n = 1, .ninsn = 1, .mask = 1 };
    const op = &cpu.opArena(a64.Op)[0];
    op.* = @import("../ops.zig").decode(0x91000400, block.pc).op();
    const mixed = mix(block.pc, 0);
    const primary = &bank[index(mixed, 0)];
    const alternate = &bank[index(mixed, 1)];
    try t.expect(primary != alternate);
    primary.size = 0;
    alternate.size = 0;
    defer primary.size = 0;
    defer alternate.size = 0;
    const fake = struct {
        fn emit(c: *Cpu, b: *const Block, _: ?*jc.Region, _: *usize, _: bool) jc.Error!usize {
            // The one-byte output uniquely identifies the input in this test.
            c.priv.jit.buf[0] = @intCast(a64.ops(c, b)[0].imm);
            return 1;
        }
        fn publish(c: *Cpu, b: *const Block, r: ?*jc.Region, n: *usize, closed: bool) jc.Error!usize {
            // A second claim must never span emission, in either direction.
            const h = mix(b.pc, 0);
            const first = @atomicLoad(u32, &bank[index(h, 0)].owner, .monotonic);
            const other = @atomicLoad(u32, &bank[index(h, 1)].owner, .monotonic);
            if ((first == 0) == (other == 0)) return error.Unsupported;
            return emit(c, b, r, n, closed);
        }
        fn fail(_: *Cpu, _: *const Block, _: ?*jc.Region, _: *usize, _: bool) jc.Error!usize {
            return error.Overflow;
        }
    };
    var flags: u32 = 0;
    var limit: usize = 1;
    // Both versions have identical PCs, lengths, claim tokens and context.
    // Only the normalized op bytes distinguish them.
    for ([_]u8{ 1, 2 }) |imm| {
        op.imm = imm;
        try t.expectEqual(1, try translate(cpu, &block, null, &limit, false, false, &flags, fake.publish));
        try t.expectEqual(1 | 32, flags);
        try t.expectEqual(imm, cpu.priv.jit.buf[0]);
    }
    // A failed third variant cannot displace either previous translation.
    op.imm = 3;
    try t.expectError(error.Overflow, translate(cpu, &block, null, &limit, false, false, &flags, fake.fail));
    for ([_]u8{ 1, 2 }) |imm| {
        op.imm = imm;
        cpu.priv.jit.buf[0] = 0;
        try t.expectEqual(1, try translate(cpu, &block, null, &limit, false, false, &flags, fake.fail));
        try t.expectEqual(1 | 2, flags);
        try t.expectEqual(imm, cpu.priv.jit.buf[0]);
    }
    const token = claimToken(mixed);
    {
        try t.expectEqual(Cell.Claim.acquired, alternate.acquire(token, false));
        defer alternate.release();
        // The primary hit ignores an unavailable alternate. An alternate
        // collision immediately emits locally, even for the same token.
        op.imm = 1;
        try t.expectEqual(1, try translate(cpu, &block, null, &limit, false, true, &flags, fake.fail));
        try t.expectEqual(1 | 2, flags);
        op.imm = 2;
        try t.expectEqual(1, try translate(cpu, &block, null, &limit, false, true, &flags, fake.emit));
        try t.expectEqual(1 | 16, flags);
        try t.expectEqual(token, alternate.owner);
        try t.expectEqual(0, primary.owner);
    }
    try t.expectEqual(Cell.Claim.acquired, primary.acquire(token, false));
    defer primary.release();
    // Exactly one contender can defer on a suspended primary producer.
    try t.expectEqual(0, try translate(cpu, &block, null, &limit, false, true, &flags, fake.fail));
    try t.expectEqual(1, try translate(cpu, &block, null, &limit, false, true, &flags, fake.emit));
    try t.expectEqual(1 | 16, flags);
    try t.expectEqual(token | 1, primary.owner);
    try t.expectEqual(0, alternate.owner);
}
