// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
//! Unit tests of the decoded-op tier (tier.zig, ops.zig, opexec.zig) against
//! the reference loop (run.runRef): the block cache's coherence rules (stores
//! into decoded code, kernel rewrites with flushes, COW copies, aliases, set_pgd,
//! IC IVAU on this and on another CPU), exact budgets, precise faults, the
//! interrupt latency, arena resets, and a randomized block fuzz that runs
//! random instruction soups on two machines (tier and reference) in lockstep
//! (`-Dkwemu-a64-fuzz=N` programs, default 300).

const std = @import("std");
const t = std.testing;
const options = @import("kwemu_options");
const c = @import("common.zig");
const ops = @import("ops.zig");
const tier = @import("tier.zig");
const kwemu = @import("../emu/kwemu.zig");
const jc = @import("../emu/jitcore.zig");
const jit_tests = @import("jit/tests.zig");
const mach = @import("machine.zig");
const Machine = mach.Machine;
const Cpu = kwemu.Cpu;

const R: u64 = 2;
const W: u64 = 4;
const X: u64 = 8;

// ---- an A64 assembler for the few forms the tests use ---------------------------

const A = struct {
    fn movz(rd: u32, imm: u32, hw: u32) u32 {
        return 0xd280_0000 | (hw << 21) | ((imm & 0xffff) << 5) | rd;
    }
    fn movk(rd: u32, imm: u32, hw: u32) u32 {
        return 0xf280_0000 | (hw << 21) | ((imm & 0xffff) << 5) | rd;
    }
    fn addi(rd: u32, rn: u32, imm: u32) u32 {
        return 0x9100_0000 | (imm << 10) | (rn << 5) | rd;
    }
    fn subsi(rd: u32, rn: u32, imm: u32) u32 {
        return 0xf100_0000 | (imm << 10) | (rn << 5) | rd;
    }
    fn ldrx(rt: u32, rn: u32, imm12: u32) u32 {
        return 0xf940_0000 | (imm12 << 10) | (rn << 5) | rt;
    }
    fn strx(rt: u32, rn: u32, imm12: u32) u32 {
        return 0xf900_0000 | (imm12 << 10) | (rn << 5) | rt;
    }
    fn strw(rt: u32, rn: u32, imm12: u32) u32 {
        return 0xb900_0000 | (imm12 << 10) | (rn << 5) | rt;
    }
    fn b(off_words: i32) u32 {
        return 0x1400_0000 | (@as(u32, @bitCast(off_words)) & 0x3ff_ffff);
    }
    fn bl(off_words: i32) u32 {
        return 0x9400_0000 | (@as(u32, @bitCast(off_words)) & 0x3ff_ffff);
    }
    fn bcond(cond: u32, off_words: i32) u32 {
        return 0x5400_0000 | ((@as(u32, @bitCast(off_words)) & 0x7ffff) << 5) | cond;
    }
    fn cbnz(rt: u32, off_words: i32) u32 {
        return 0xb500_0000 | ((@as(u32, @bitCast(off_words)) & 0x7ffff) << 5) | rt;
    }
    fn cbz(rt: u32, off_words: i32) u32 {
        return 0xb400_0000 | ((@as(u32, @bitCast(off_words)) & 0x7ffff) << 5) | rt;
    }
    fn icivau(rt: u32) u32 {
        return 0xd50b_7520 | rt;
    }
    fn br(rn: u32) u32 {
        return 0xd61f_0000 | (rn << 5);
    }
    const ret: u32 = 0xd65f_03c0;
    const isb: u32 = 0xd503_3fdf;
    const nop: u32 = 0xd503_201f;
    const svc: u32 = mach.svc0;
};

fn expectEv(m: *Machine, want: u32, got: u32) !void {
    if (want != got) {
        std.debug.print("event {d}, want {d} (pc 0x{x}, ev addr 0x{x} insn 0x{x})\n", .{ got, want, m.regs.pc, m.cpu.ev.addr, m.cpu.ev.insn });
        return error.TestUnexpectedResult;
    }
}

// ---- coherence -------------------------------------------------------------------

test "a64 tier: a store later in the same block, and into a cached block, takes effect at the next instruction" {
    var m = try Machine.init(t.allocator);
    defer m.deinit();
    const code = 0x10000;
    // x19 = code page; the store rewrites the add at index 4 (in this block,
    // after the store) to add #2, then a second pass of a cached block.
    m.map(code, m.frame(), R | W | X);
    const words = [_]u32{
        A.movz(19, 1, 1), // x19 = 0x10000
        A.movz(1, @truncate(A.addi(0, 0, 2) & 0xffff), 0),
        A.movk(1, @truncate(A.addi(0, 0, 2) >> 16), 1),
        A.strw(1, 19, 4), // word 4
        A.addi(0, 0, 1), // replaced by add x0, x0, #2 before it runs
        A.svc,
    };
    @memcpy(m.at(code)[0 .. words.len * 4], std.mem.sliceAsBytes(&words));
    m.regs.pc = code;
    try expectEv(&m, mach.EV_SYSCALL, m.run(1000));
    try t.expectEqual(@as(u64, 2), m.regs.x[0]);
    // Run the block again from the store (cached, store writes the old
    // word back now: x1 = add #1 encoding).
    m.regs.x[1] = A.addi(0, 0, 1);
    m.regs.x[0] = 0;
    m.regs.pc = code + 12;
    try expectEv(&m, mach.EV_SYSCALL, m.run(1000));
    try t.expectEqual(@as(u64, 1), m.regs.x[0]);
}

test "a64 tier: a store through a writable alias of an exec-only mapping" {
    var m = try Machine.init(t.allocator);
    defer m.deinit();
    const pa = m.frame();
    m.map(0x10000, pa, R | X);
    m.map(0x30000, pa, R | W);
    m.code(0x50000, &.{ A.strw(3, 2, 0), A.svc });
    const words = [_]u32{ A.addi(0, 0, 1), A.svc };
    @memcpy(m.at(0x10000)[0..8], std.mem.sliceAsBytes(&words));
    m.regs.pc = 0x10000;
    try expectEv(&m, mach.EV_SYSCALL, m.run(100));
    try t.expectEqual(@as(u64, 1), m.regs.x[0]);
    // A guest store through the alias: no flush, no IC IVAU.
    m.regs.x[2] = 0x30000;
    m.regs.x[3] = A.addi(0, 0, 5);
    m.regs.pc = 0x50000;
    try expectEv(&m, mach.EV_SYSCALL, m.run(100));
    m.regs.x[0] = 0;
    m.regs.pc = 0x10000;
    try expectEv(&m, mach.EV_SYSCALL, m.run(100));
    try t.expectEqual(@as(u64, 5), m.regs.x[0]);
}

test "a64 tier: stores into code of pages that share a mark set" {
    // More code pages than a mark set has ways, all in one set (host pages
    // nmarks / mark_ways pages apart): marking the later ones evicts the
    // marks of earlier ones, whose blocks must then revalidate (and mark
    // again) before they run. Each page also has a writable alias; the last
    // page's write-TLB entry is filled before anything is marked, so marking
    // it must flag that entry. Every rewrite through an alias must be seen.
    const n = kwemu.mark_ways + 2;
    const stride: u64 = (kwemu.nmarks / kwemu.mark_ways) << 12;
    var m = try Machine.initSize(t.allocator, (n + 2) * stride + (8 << 20));
    defer m.deinit();
    const pa0 = m.frame();
    m.next = (pa0 + (n - 1) * stride - mach.pa_base) + 4096;
    for (0..n) |k| {
        m.map(0x100000 + k * 0x10000, pa0 + k * stride, R | X);
        m.map(0x800000 + k * 0x10000, pa0 + k * stride, R | W);
    }
    m.code(0x50000, &.{ A.strw(3, 2, 0), A.svc });
    const put = struct {
        fn f(mm: *Machine, va: u64, imm: u32) void {
            const w = [_]u32{ A.addi(0, 0, imm), A.svc };
            @memcpy(mm.at(va)[0..8], std.mem.sliceAsBytes(&w));
        }
    }.f;
    const go = struct {
        fn f(mm: *Machine, pc: u64) !u64 {
            mm.regs.x[0] = 0;
            mm.regs.pc = pc;
            try expectEv(mm, mach.EV_SYSCALL, mm.run(100));
            return mm.regs.x[0];
        }
    }.f;
    const store = struct {
        fn f(mm: *Machine, va: u64, v: u64) !void {
            mm.regs.x[2] = va;
            mm.regs.x[3] = v;
            mm.regs.pc = 0x50000;
            try expectEv(mm, mach.EV_SYSCALL, mm.run(100));
        }
    }.f;
    for (0..n) |k| put(&m, 0x100000 + k * 0x10000, @intCast(k + 1));
    try store(&m, 0x800000 + (n - 1) * 0x10000 + 0x800, 0); // before any mark
    for (0..n) |k| try t.expectEqual(@as(u64, k + 1), try go(&m, 0x100000 + k * 0x10000));
    // Rewrite every page through its alias, in two orders, running all
    // pages in between (so marks keep being evicted and taken again).
    for (0..2) |round| {
        for (0..n) |j| {
            const k = if (round == 0) j else n - 1 - j;
            const imm: u32 = @intCast(20 * (round + 1) + k);
            try store(&m, 0x800000 + k * 0x10000, A.addi(0, 0, imm));
            try t.expectEqual(@as(u64, imm), try go(&m, 0x100000 + k * 0x10000));
            for (0..n) |i| _ = try go(&m, 0x100000 + i * 0x10000);
        }
    }
    for (0..n) |k| try t.expectEqual(@as(u64, 40 + k), try go(&m, 0x100000 + k * 0x10000));
}

test "a64 tier: write-TLB entries cached before a page gains code, aliases and colliding host pages" {
    // Every write entry of a page must carry code_flag once the page holds
    // decoded code, also entries filled before (through two writable aliases
    // and the executable mapping's own VA), so that stores, including those
    // of compiled code's inline fast path, take the slow path. Pages whose
    // host frames are dtlb_n frames apart share a bucket of the write-TLB
    // reverse map (kwemu.zig, `WRmap`): entries of other pages in the chain
    // stay unflagged, and flushRange and a refill of the same slot by
    // another VA take entries out of the middle of a chain.
    const nb: u64 = kwemu.dtlb_n;
    var m = try Machine.initSize(t.allocator, (3 * nb + 64) * 4096);
    defer m.deinit();
    const fc = m.frame(); // the code page, with two writable aliases
    const fs = m.frame(); // a page written and run at one VA
    m.next = (fc - mach.pa_base) + nb * 4096;
    const col1 = m.frame(); // same bucket as fc
    m.next = (fc - mach.pa_base) + 2 * nb * 4096;
    const col2 = m.frame(); // same bucket as fc
    const fz = m.frame();
    const xva = 0x100000;
    const w1 = 0x200000;
    const w2 = 0x300000;
    const sva = 0x500000;
    const zva = w1 + nb * 4096; // the write-TLB slot of w1
    // Everything is mapped first: a map flushes this CPU's TLB.
    m.map(xva, fc, R | X);
    m.map(w1, fc, R | W);
    m.map(w2, fc, R | W);
    m.map(sva, fs, R | W | X);
    m.map(0x401000, col1, R | W);
    m.map(0x402000, col2, R | W);
    m.map(zva, fz, R | W);
    m.code(0x50000, &.{ A.strw(3, 2, 0), A.svc });
    const store = struct {
        fn f(mm: *Machine, va: u64, v: u64) !void {
            mm.regs.x[2] = va;
            mm.regs.x[3] = v;
            mm.regs.pc = 0x50000;
            try expectEv(mm, mach.EV_SYSCALL, mm.run(100));
            mm.cpu.rmapCheck();
        }
    }.f;
    const go = struct {
        fn f(mm: *Machine, pc: u64) !u64 {
            mm.regs.x[0] = 0;
            mm.regs.pc = pc;
            try expectEv(mm, mach.EV_SYSCALL, mm.run(100));
            mm.cpu.rmapCheck();
            return mm.regs.x[0];
        }
    }.f;
    const add = struct {
        fn f(imm: u32) u64 {
            return A.addi(0, 0, imm);
        }
    }.f;
    const put = struct {
        fn f(mm: *Machine, va: u64, imm: u32) void {
            const w = [_]u32{ A.addi(0, 0, imm), A.svc };
            @memcpy(mm.at(va)[0..8], std.mem.sliceAsBytes(&w));
        }
    }.f;
    // Fill the write entries before any code: the code page's aliases, the
    // colliding pages, the run-in-place page (twice: the store block is
    // compiled by then where the host compiles eagerly).
    for (0..2) |_| {
        for ([_]u64{ w1, w2, 0x401000, 0x402000, sva }) |va| try store(&m, va + 0x800, 0);
    }
    put(&m, xva, 1);
    put(&m, sva, 1);
    try t.expectEqual(@as(u64, 1), try go(&m, xva));
    try t.expectEqual(@as(u64, 1), try go(&m, sva));
    // Stores through every cached entry are seen at once.
    try store(&m, w1, add(5));
    try t.expectEqual(@as(u64, 5), try go(&m, xva));
    try store(&m, w2, add(7));
    try t.expectEqual(@as(u64, 7), try go(&m, xva));
    try store(&m, sva, add(9));
    try t.expectEqual(@as(u64, 9), try go(&m, sva));
    // Stores to the other pages of the chain leave the code alone.
    try store(&m, 0x401000, add(60));
    try store(&m, 0x402000, add(61));
    try t.expectEqual(@as(u64, 7), try go(&m, xva));
    // flushRange takes w2's entry out of the chain; the refill finds the
    // page marked.
    m.cpu.flushRange(w2, w2 + 4096);
    m.cpu.rmapCheck();
    try store(&m, 0x401000 + 0x800, 0);
    try store(&m, w2, add(11));
    try t.expectEqual(@as(u64, 11), try go(&m, xva));
    // Another VA takes w1's slot (its entry leaves the chain), then w1
    // takes it back.
    try store(&m, zva, 0);
    try store(&m, w1, add(13));
    try t.expectEqual(@as(u64, 13), try go(&m, xva));
    try store(&m, zva + 4, 0);
    try t.expectEqual(@as(u64, 13), try go(&m, xva));
    // A store into a chunk with no code leaves the page's code marked.
    try store(&m, w1 + 0x800, 0);
    try store(&m, w2, add(15));
    try t.expectEqual(@as(u64, 15), try go(&m, xva));
}

test "a64 tier: another CPU's write entry, cached before the page gains code there" {
    // Code tracking is per kw_cpu: each CPU flags its own write entries when
    // it decodes code of the page. CPU B fills its write entries of page P
    // (through an alias and through P's own VA) before any code, A and then
    // B decode P, and each one's stores through its cached entries are seen
    // by its own next run. B sees A's store after B's own IC IVAU.
    var m = try Machine.init(t.allocator);
    defer m.deinit();
    const pa = m.frame();
    m.map(0x100000, pa, R | W | X);
    m.map(0x200000, pa, R | W);
    m.code(0x50000, &.{ A.strw(3, 2, 0), A.svc });
    m.code(0x60000, &.{ A.movz(9, 0x10, 1), A.icivau(9), A.isb, A.svc });
    const other = try m.newCpu();
    defer m.freeCpu(other);
    other.flushAll();
    var r2: c.Regs = .{};
    const Run = struct {
        fn store(mm: *Machine, cpu: *Cpu, r: *c.Regs, va: u64, v: u64) !void {
            r.x[2] = va;
            r.x[3] = v;
            r.pc = 0x50000;
            cpu.budget = 100;
            if (cpu == mm.cpu) {
                mm.regs = r.*;
                try expectEv(mm, mach.EV_SYSCALL, mm.run(100));
                r.* = mm.regs;
            } else try expectEv(mm, mach.EV_SYSCALL, tier.run(cpu, r));
            cpu.rmapCheck();
        }
        fn go(mm: *Machine, cpu: *Cpu, r: *c.Regs, pc: u64) !u64 {
            r.x[0] = 0;
            r.pc = pc;
            cpu.budget = 100;
            if (cpu == mm.cpu) {
                mm.regs = r.*;
                try expectEv(mm, mach.EV_SYSCALL, mm.run(100));
                r.* = mm.regs;
            } else try expectEv(mm, mach.EV_SYSCALL, tier.run(cpu, r));
            cpu.rmapCheck();
            return r.x[0];
        }
    };
    var r1: c.Regs = .{};
    const w = [_]u32{ A.addi(0, 0, 1), A.svc };
    // Both CPUs fill write entries of P before it holds decoded code.
    for ([_]u64{ 0x200800, 0x100800 }) |va| {
        try Run.store(&m, other, &r2, va, 0);
        try Run.store(&m, m.cpu, &r1, va, 0);
    }
    @memcpy(m.at(0x100000)[0..8], std.mem.sliceAsBytes(&w));
    try t.expectEqual(@as(u64, 1), try Run.go(&m, m.cpu, &r1, 0x100000));
    try t.expectEqual(@as(u64, 1), try Run.go(&m, other, &r2, 0x100000));
    // B's stores through its alias entry and its same-VA entry.
    try Run.store(&m, other, &r2, 0x200000, A.addi(0, 0, 3));
    try t.expectEqual(@as(u64, 3), try Run.go(&m, other, &r2, 0x100000));
    try Run.store(&m, other, &r2, 0x100000, A.addi(0, 0, 4));
    try t.expectEqual(@as(u64, 4), try Run.go(&m, other, &r2, 0x100000));
    // A's own stores through its cached entries.
    try Run.store(&m, m.cpu, &r1, 0x200000, A.addi(0, 0, 5));
    try t.expectEqual(@as(u64, 5), try Run.go(&m, m.cpu, &r1, 0x100000));
    try Run.store(&m, m.cpu, &r1, 0x100000, A.addi(0, 0, 6));
    try t.expectEqual(@as(u64, 6), try Run.go(&m, m.cpu, &r1, 0x100000));
    // B sees A's store once B has run IC IVAU of the line.
    r2.pc = 0x60000;
    other.budget = 100;
    try expectEv(&m, mach.EV_SYSCALL, tier.run(other, &r2));
    try t.expectEqual(@as(u64, 6), try Run.go(&m, other, &r2, 0x100000));
}

/// Stale code marks: a store loop at 0x50000 (`loop: str w5, [x6]; subs x1,
/// x1, #1; b.ne loop; svc`) and a single store at 0x58000 (`str w3, [x2];
/// svc`), both on pages of their own.
const Marks = struct {
    const loop_va: u64 = 0x50000;
    const store_va: u64 = 0x58000;

    fn programs(m: *Machine) void {
        m.code(loop_va, &.{ A.strw(5, 6, 0), A.subsi(1, 1, 1), A.bcond(1, -2), A.svc });
        m.code(store_va, &.{ A.strw(3, 2, 0), A.svc });
    }
    /// `n` stores of w5 at va.
    fn stores(m: *Machine, va: u64, n: u64) !void {
        m.regs.x[1] = n;
        m.regs.x[5] = 0x5a5a_0000 + n;
        m.regs.x[6] = va;
        m.regs.pc = loop_va;
        try expectEv(m, mach.EV_SYSCALL, m.run(1 << 30));
        m.cpu.rmapCheck();
        try t.expectEqual(@as(u32, @truncate(0x5a5a_0000 + n)), std.mem.readInt(u32, m.at(va)[0..4], .little));
    }
    fn store(m: *Machine, va: u64, v: u64) !void {
        m.regs.x[2] = va;
        m.regs.x[3] = v;
        m.regs.pc = store_va;
        try expectEv(m, mach.EV_SYSCALL, m.run(100));
        m.cpu.rmapCheck();
    }
    /// `add x0, x0, #imm; svc` at va (host bytes: not a guest store).
    fn put(m: *Machine, va: u64, imm: u32) void {
        const w = [_]u32{ A.addi(0, 0, imm), A.svc };
        @memcpy(m.at(va)[0..8], std.mem.sliceAsBytes(&w));
    }
    fn go(m: *Machine, pc: u64) !u64 {
        m.regs.x[0] = 0;
        m.regs.pc = pc;
        try expectEv(m, mach.EV_SYSCALL, m.run(100));
        m.cpu.rmapCheck();
        return m.regs.x[0];
    }
    fn host(m: *Machine, pa: u64) u64 {
        return @intFromPtr(m.bytes(pa).ptr);
    }
};

test "a64 tier: stores into a frame whose code is gone stop taking the slow path (stale marks)" {
    // Code runs in four chunks of frame F, then F's mapping goes and F
    // comes back as data (as a frame of freed JIT code, or of a process
    // that exited, is handed out again). Its marks stay at first: each
    // store into it takes the slow path, and from compiled code hands
    // back. After kwemu.mark_misses of them the page is checked, no
    // exec-TLB entry maps it, and the marks go: later stores, compiled ones
    // included, take the fast path.
    var m = try Machine.init(t.allocator);
    defer m.deinit();
    Marks.programs(&m);
    const f = m.frame();
    const cva = 0x100000;
    const dva = 0x200000;
    m.map(cva, f, R | X);
    for (0..4) |k| Marks.put(&m, cva + k * 0x100, @intCast(k + 1));
    for (0..4) |k| try t.expectEqual(@as(u64, k + 1), try Marks.go(&m, cva + k * 0x100));
    try t.expect(m.cpu.isMarked(Marks.host(&m, f)));
    m.unmap(cva);
    m.map(dva, f, R | W);
    // Below the bound the marks stay (no chunk with code is written).
    try Marks.stores(&m, dva + 0x800, kwemu.mark_misses);
    try t.expect(m.cpu.isMarked(Marks.host(&m, f)));
    // The next miss checks the page and drops its marks.
    const hb0 = if (jc.enabled) m.cpu.priv.jit.handbacks else 0;
    try Marks.stores(&m, dva + 0x804, 1);
    try t.expect(!m.cpu.isMarked(Marks.host(&m, f)));
    // Compiled stores into F no longer hand back (only the one above did).
    try Marks.stores(&m, dva + 0x808, 1000);
    try Marks.stores(&m, dva + 0x40, 1000); // a chunk that held code
    if (jc.enabled) try t.expect(m.cpu.priv.jit.handbacks - hb0 <= 1);
    // Code put in F again is marked and tracked again.
    m.unmap(dva);
    m.map(cva, f, R | W | X);
    Marks.put(&m, cva + 0x400, 1);
    try t.expectEqual(@as(u64, 1), try Marks.go(&m, cva + 0x400));
    try t.expect(m.cpu.isMarked(Marks.host(&m, f)));
    try Marks.store(&m, cva + 0x400, A.addi(0, 0, 6));
    try t.expectEqual(@as(u64, 6), try Marks.go(&m, cva + 0x400));
}

test "a64 tier: a page whose code can still run keeps its marks however many stores miss them" {
    // Two pages that hold code a block was validated under (live exec-TLB
    // entries): P is written through its own executable VA, Q through a
    // writable alias of an exec-only mapping. Thousands of stores into
    // their data chunks check them again and again and must leave the marks
    // alone, so the rewrite that follows takes effect at once, in compiled
    // code too. (Dropping the marks of a page whose blocks are still
    // trusted lets the rewrite go unseen.)
    var m = try Machine.init(t.allocator);
    defer m.deinit();
    Marks.programs(&m);
    const p = m.frame();
    const q = m.frame();
    const pva = 0x100000;
    const qva = 0x200000;
    const wva = 0x300000;
    m.map(pva, p, R | W | X);
    m.map(qva, q, R | X);
    m.map(wva, q, R | W);
    Marks.put(&m, pva, 1);
    Marks.put(&m, qva, 1);
    for (0..2) |round| {
        try t.expectEqual(@as(u64, 1 + 4 * round), try Marks.go(&m, pva));
        try t.expectEqual(@as(u64, 1 + 4 * round), try Marks.go(&m, qva));
        try Marks.stores(&m, pva + 0x800, 3 * (kwemu.mark_misses + 1));
        try Marks.stores(&m, wva + 0x800, 3 * (kwemu.mark_misses + 1));
        try t.expect(m.cpu.isMarked(Marks.host(&m, p)));
        try t.expect(m.cpu.isMarked(Marks.host(&m, q)));
        try Marks.store(&m, pva, A.addi(0, 0, @intCast(5 + 4 * round)));
        try Marks.store(&m, wva, A.addi(0, 0, @intCast(5 + 4 * round)));
        try t.expectEqual(@as(u64, 5 + 4 * round), try Marks.go(&m, pva));
        try t.expectEqual(@as(u64, 5 + 4 * round), try Marks.go(&m, qva));
    }
}

test "a64 tier: a self-loop that stores into its own page many times, then rewrites itself" {
    // On a writable code page: `cmp x1, #300; csel x7, x8, x6, eq; str w9,
    // [x7]; add x0, x0, #1; subs x1, x1, #1; b.ne start; svc`. The first 300
    // passes store into a data chunk of the page (more misses than the
    // bound), the pass with x1 = 300 rewrites the add (x8) to add #2,
    // which counts from that pass on. The decoded tier runs further passes
    // of a self-loop without a lookup, so the page must stay tracked while
    // the loop runs. Same registers and icount as the reference loop.
    var ms: [2]Machine = .{ try Machine.init(t.allocator), try Machine.init(t.allocator) };
    defer for (&ms) |*m| m.deinit();
    const cva = 0x100000;
    for (&ms) |*m| {
        m.map(cva, m.frame(), R | W | X);
        const w = [_]u32{
            A.subsi(31, 1, 300),
            0x9a80_0000 | (6 << 16) | (0 << 12) | (8 << 5) | 7, // csel x7, x8, x6, eq
            A.strw(9, 7, 0),
            A.addi(0, 0, 1),
            A.subsi(1, 1, 1),
            A.bcond(1, -5),
            A.svc,
        };
        @memcpy(m.at(cva)[0 .. w.len * 4], std.mem.sliceAsBytes(&w));
        m.regs.x[1] = 600;
        m.regs.x[6] = cva + 0x800;
        m.regs.x[8] = cva + 12;
        m.regs.x[9] = A.addi(0, 0, 2);
        m.regs.pc = cva;
    }
    try expectEv(&ms[1], mach.EV_SYSCALL, ms[1].runRef(1 << 20));
    try expectEv(&ms[0], mach.EV_SYSCALL, ms[0].run(1 << 20));
    try t.expectEqual(@as(u64, 300 + 2 * 300), ms[1].regs.x[0]);
    try t.expectEqual(ms[1].cpu.icount, ms[0].cpu.icount);
    try t.expect(std.mem.eql(u8, std.mem.asBytes(&ms[0].regs), std.mem.asBytes(&ms[1].regs)));
}

test "a64 tier: a nursery reset marks only code that can still run" {
    // F's and G's blocks (tenured when compiled) were run; F's mapping
    // goes, G's block runs again. A nursery reset rebuilds the marks from
    // tenured blocks: G's (valid) are marked, so a store into G is seen at
    // once; F's (no longer valid) are not, and come back only if F's code
    // is revalidated. Without the JIT nothing is tenured: the reset drops
    // every block and every mark.
    var m = try Machine.init(t.allocator);
    defer m.deinit();
    Marks.programs(&m);
    const f = m.frame();
    const g = m.frame();
    const fva = 0x100000;
    const gva = 0x200000;
    m.map(fva, f, R | X);
    m.map(gva, g, R | W | X);
    Marks.put(&m, fva, 1);
    Marks.put(&m, gva, 1);
    try t.expectEqual(@as(u64, 1), try Marks.go(&m, fva));
    try t.expectEqual(@as(u64, 1), try Marks.go(&m, gva));
    m.unmap(fva);
    try t.expectEqual(@as(u64, 1), try Marks.go(&m, gva));
    m.cpu.resetNursery();
    m.cpu.rmapCheck();
    try t.expect(!m.cpu.isMarked(Marks.host(&m, f)));
    try t.expectEqual(jc.enabled, m.cpu.isMarked(Marks.host(&m, g)));
    try Marks.store(&m, gva, A.addi(0, 0, 3));
    try t.expectEqual(@as(u64, 3), try Marks.go(&m, gva));
    // F mapped again with its old code: revalidated, marked, tracked.
    m.map(fva, f, R | W | X);
    try t.expectEqual(@as(u64, 1), try Marks.go(&m, fva));
    try t.expect(m.cpu.isMarked(Marks.host(&m, f)));
    try Marks.store(&m, fva, A.addi(0, 0, 4));
    try t.expectEqual(@as(u64, 4), try Marks.go(&m, fva));
}

test "a64 tier: one CPU drops a page's stale marks, both go on seeing changes to its code" {
    // Both CPUs decode P's code. On CPU A a flush leaves P's block
    // unvalidated, and stores into P's data through an alias drop A's marks
    // of P; B's marks stay. B's rewrite is seen by B at once and by A (which
    // revalidates the block before it runs), A's later rewrite by A at once
    // (marked again) and by B after A's IC IVAU (the code epoch).
    var m = try Machine.init(t.allocator);
    defer m.deinit();
    Marks.programs(&m);
    const pva = 0x100000;
    const wva = 0x200000;
    const p = m.frame();
    m.map(pva, p, R | X);
    m.map(wva, p, R | W);
    m.code(0x60000, &.{ A.movz(9, 0x10, 1), A.icivau(9), A.isb, A.svc });
    const other = try m.newCpu();
    defer m.freeCpu(other);
    other.flushAll();
    var r2: c.Regs = .{};
    const B = struct {
        fn run(mm: *Machine, cpu: *Cpu, r: *c.Regs, pc: u64) !void {
            r.pc = pc;
            cpu.budget = 100;
            try expectEv(mm, mach.EV_SYSCALL, tier.run(cpu, r));
            cpu.rmapCheck();
        }
    };
    Marks.put(&m, pva, 1);
    try t.expectEqual(@as(u64, 1), try Marks.go(&m, pva));
    r2.x[0] = 0;
    try B.run(&m, other, &r2, pva);
    try t.expectEqual(@as(u64, 1), r2.x[0]);
    m.cpu.flushRange(pva, pva + 4096);
    try Marks.stores(&m, wva + 0x800, kwemu.mark_misses + 1);
    try t.expect(!m.cpu.isMarked(Marks.host(&m, p)));
    try t.expect(other.isMarked(Marks.host(&m, p)));
    // B rewrites the code through the alias.
    r2.x[2] = wva;
    r2.x[3] = A.addi(0, 0, 5);
    try B.run(&m, other, &r2, Marks.store_va);
    r2.x[0] = 0;
    try B.run(&m, other, &r2, pva);
    try t.expectEqual(@as(u64, 5), r2.x[0]);
    try t.expectEqual(@as(u64, 5), try Marks.go(&m, pva));
    try t.expect(m.cpu.isMarked(Marks.host(&m, p)));
    // A rewrites it.
    try Marks.store(&m, wva, A.addi(0, 0, 9));
    try t.expectEqual(@as(u64, 9), try Marks.go(&m, pva));
    r2.x[0] = 0;
    try B.run(&m, other, &r2, pva);
    try t.expectEqual(@as(u64, 5), r2.x[0]); // A's store is not tracked on B
    m.regs.pc = 0x60000;
    try expectEv(&m, mach.EV_SYSCALL, m.run(100));
    r2.x[0] = 0;
    try B.run(&m, other, &r2, pva);
    try t.expectEqual(@as(u64, 9), r2.x[0]);
}

test "a64 tier: kernel rewrite + flush, COW copy, set_pgd, and a rewrite made visible only by IC IVAU" {
    var m = try Machine.init(t.allocator);
    defer m.deinit();
    const pa = m.frame();
    m.map(0x10000, pa, R | X);
    // Mapped before anything is decoded: a map flushes this CPU's TLB.
    m.code(0x20000, &.{ A.movz(9, 1, 1), A.icivau(9), A.isb, A.svc });
    const put = struct {
        fn f(mm: *Machine, va: u64, imm: u32) void {
            const w = [_]u32{ A.addi(0, 0, imm), A.svc };
            @memcpy(mm.at(va)[0..8], std.mem.sliceAsBytes(&w));
        }
    }.f;
    const go = struct {
        fn f(mm: *Machine) !u64 {
            mm.regs.x[0] = 0;
            mm.regs.pc = 0x10000;
            try expectEv(mm, mach.EV_SYSCALL, mm.run(100));
            return mm.regs.x[0];
        }
    }.f;
    put(&m, 0x10000, 1);
    try t.expectEqual(@as(u64, 1), try go(&m));
    // The kernel rewrites the page and flushes it.
    put(&m, 0x10000, 2);
    m.cpu.flushRange(0x10000, 0x11000);
    try t.expectEqual(@as(u64, 2), try go(&m));
    // A COW copy with a change at a new physical page.
    const pa2 = m.frame();
    @memcpy(m.bytes(pa2), m.bytes(pa));
    m.map(0x10000, pa2, R | X); // flushes
    put(&m, 0x10000, 3);
    try t.expectEqual(@as(u64, 3), try go(&m));
    // set_pgd drops everything (same table here).
    put(&m, 0x10000, 4);
    kwemu.setPgd(m.cpu, m.root);
    try t.expectEqual(@as(u64, 4), try go(&m));
    // Without a flush, the decoded block stays (as on hardware without
    // IC IVAU); the guest's IC IVAU of the line makes it visible.
    put(&m, 0x10000, 5);
    try t.expectEqual(@as(u64, 4), try go(&m));
    m.regs.pc = 0x20000;
    try expectEv(&m, mach.EV_SYSCALL, m.run(100));
    try t.expectEqual(@as(u64, 5), try go(&m));
}

test "a64 tier: IC IVAU on another CPU makes this CPU's decoded code stale (code epoch)" {
    var m = try Machine.init(t.allocator);
    defer m.deinit();
    const other = try m.newCpu();
    defer m.freeCpu(other);
    const pa = m.frame();
    m.map(0x10000, pa, R | W | X);
    other.flushAll();
    const put = struct {
        fn f(mm: *Machine, imm: u32) void {
            const w = [_]u32{ A.addi(0, 0, imm), A.svc };
            @memcpy(mm.at(0x10000)[0..8], std.mem.sliceAsBytes(&w));
        }
    }.f;
    put(&m, 1);
    const go = struct {
        fn f(mm: *Machine) !u64 {
            mm.regs.x[0] = 0;
            mm.regs.pc = 0x10000;
            try expectEv(mm, mach.EV_SYSCALL, mm.run(100));
            return mm.regs.x[0];
        }
    }.f;
    var r2: c.Regs = .{};
    // The other CPU's program (mapped first: a map flushes this CPU).
    m.code(0x20000, &.{
        A.movz(9, 1, 1), // x9 = 0x10000
        A.movz(1, @truncate(A.addi(0, 0, 7) & 0xffff), 0),
        A.movk(1, @truncate(A.addi(0, 0, 7) >> 16), 1),
        A.strw(1, 9, 0),
        A.svc,
        A.icivau(9),
        A.svc,
    });
    try t.expectEqual(@as(u64, 1), try go(&m)); // decoded on this CPU
    // The other CPU stores new code (its stores are not tracked here)...
    other.flushAll();
    r2.pc = 0x20000;
    other.budget = 100;
    try t.expectEqual(@as(u32, mach.EV_SYSCALL), tier.run(other, &r2));
    // ...and without IC IVAU this CPU keeps running what it decoded.
    try t.expectEqual(@as(u64, 1), try go(&m));
    // IC IVAU there: here the next kw_run sees it.
    other.budget = 100;
    try t.expectEqual(@as(u32, mach.EV_SYSCALL), tier.run(other, &r2));
    try t.expectEqual(@as(u64, 7), try go(&m));
}

test "a64 tier: IC IVAU on another CPU reaches a CPU inside kw_run at its next block boundary" {
    // Needs host threads (not in the wasm64 unit tests).
    if (@import("builtin").single_threaded) return error.SkipZigTest else return crossCpuInsideRun();
}

fn crossCpuInsideRun() !void {
    // CPU A spins in one kw_run: `loop: add x5, x5, #1; str x5, [x6];
    // bl f; cbz x0, loop; svc` where f is `mov x0, #0; ret`. CPU B (another
    // thread), once A is looping, rewrites f to return 1 and executes
    // IC IVAU. A must leave the loop by the SVC, without returning to the
    // kernel in between.
    var m = try Machine.init(t.allocator);
    defer m.deinit();
    const other = try m.newCpu();
    defer m.freeCpu(other);
    m.map(0x10000, m.frame(), R | W | X);
    m.mapData(0x40000, 1);
    const f = 0x10800;
    m.code(0x20000, &.{
        A.movz(9, @truncate(f), 0),
        A.movk(9, @truncate(f >> 16), 1),
        A.movz(1, @truncate(A.movz(0, 1, 0) & 0xffff), 0),
        A.movk(1, @truncate(A.movz(0, 1, 0) >> 16), 1),
        A.strw(1, 9, 0),
        A.icivau(9),
        A.svc,
    });
    other.flushAll();
    const loop = [_]u32{ A.addi(5, 5, 1), A.strx(5, 6, 0), A.bl(@intCast((f - 0x10008) / 4)), A.cbz(0, -3), A.svc };
    @memcpy(m.at(0x10000)[0..20], std.mem.sliceAsBytes(&loop));
    const fw = [_]u32{ A.movz(0, 0, 0), A.ret };
    @memcpy(m.at(f)[0..8], std.mem.sliceAsBytes(&fw));
    m.cpu.flushAll();
    m.regs.x[6] = 0x40000;
    m.regs.pc = 0x10000;
    const counter: *volatile u64 = @ptrCast(@alignCast(m.at(0x40000).ptr));
    const B = struct {
        fn run(cpu: *Cpu, cnt: *volatile u64) void {
            while (cnt.* < 1000) std.atomic.spinLoopHint();
            var r: c.Regs = .{};
            r.pc = 0x20000;
            cpu.budget = 100;
            _ = tier.run(cpu, &r);
        }
    };
    const th = try std.Thread.spawn(.{}, B.run, .{ other, counter });
    const ev = m.run(100_000_000);
    th.join();
    try expectEv(&m, mach.EV_SYSCALL, ev);
    try t.expectEqual(@as(u64, 1), m.regs.x[0]);
}

// ---- exactness -------------------------------------------------------------------

test "a64 tier: precise fault in the second pair of a run" {
    for ([_]u32{ 0xa900_0000, 0xa940_0000 }) |pair| {
        var tiered = try Machine.init(t.allocator);
        defer tiered.deinit();
        var reference = try Machine.init(t.allocator);
        defer reference.deinit();
        for ([_]*Machine{ &tiered, &reference }) |m| {
            m.mapData(0x40000, 1);
            // x2,x3 at [x0], then x4,x5 at [x0,#16]. Only the last
            // eight bytes are unmapped. No partial register or memory
            // writes from the second operation are allowed.
            m.code(0x10000, &.{ pair | 0x0c02, pair | 0x11404, pair | 0x0c02, A.svc });
            m.regs.x[0] = 0x40fe8;
            for (2..6) |i| m.regs.x[i] = 0x100 + i;
            @memset(m.at(0x40fe8)[0..24], 0x55);
        }
        try expectEv(&reference, mach.EV_FAULT, reference.runRef(100));
        try expectEv(&tiered, mach.EV_FAULT, tiered.run(100));
        try t.expectEqual(@as(u64, 0x10004), tiered.regs.pc);
        try t.expectEqual(@as(u64, 1), tiered.cpu.icount);
        try t.expectEqual(reference.cpu.ev.addr, tiered.cpu.ev.addr);
        try t.expectEqual(reference.cpu.budget, tiered.cpu.budget);
        try t.expectEqualSlices(u64, &reference.regs.x, &tiered.regs.x);
        try t.expectEqualSlices(u8, reference.at(0x40fe8)[0..24], tiered.at(0x40fe8)[0..24]);
    }
}

test "a64 tier: first store pair replaces the next store in a run" {
    var m = try Machine.init(t.allocator);
    defer m.deinit();
    m.map(0x10000, m.frame(), R | W | X);
    const words = [_]u32{ 0xa900_0c02, 0xa900_1424, A.svc };
    @memcpy(m.at(0x10000)[0 .. words.len * 4], std.mem.sliceAsBytes(&words));
    m.regs.pc = 0x10000;
    m.regs.x[0] = 0x10004;
    m.regs.x[1] = 0x50000; // running the stale second store would fault
    m.regs.x[2] = (@as(u64, A.svc) << 32) | A.addi(6, 6, 1);
    try expectEv(&m, mach.EV_SYSCALL, m.run(100));
    try t.expectEqual(@as(u64, 1), m.regs.x[6]);
    try t.expectEqual(@as(u64, 3), m.cpu.icount);
}

test "a64 tier: dependent move runs preserve width and exact budgets" {
    var m = try Machine.init(t.allocator);
    defer m.deinit();
    // mov x1,x0 / mov w2,w1 / mov x3,x2 / svc
    m.code(0x10000, &.{ 0xaa00_03e1, 0x2a01_03e2, 0xaa02_03e3, A.svc });
    for (1..5) |limit| {
        m.regs.pc = 0x10000;
        m.regs.x[0] = 0x1234_5678_89ab_cdef;
        @memset(m.regs.x[1..4], 0);
        const before = m.cpu.icount;
        try expectEv(&m, if (limit == 4) mach.EV_SYSCALL else mach.EV_BUDGET, m.run(limit));
        try t.expectEqual(before + limit, m.cpu.icount);
        try t.expectEqual(m.regs.x[0], m.regs.x[1]);
        try t.expectEqual(@as(u64, if (limit >= 2) 0x89ab_cdef else 0), m.regs.x[2]);
        try t.expectEqual(@as(u64, if (limit >= 3) 0x89ab_cdef else 0), m.regs.x[3]);
    }
}

test "a64 tier: scalar D loads clear high bits and fault at the exact slot" {
    var tiered = try Machine.init(t.allocator);
    defer tiered.deinit();
    var reference = try Machine.init(t.allocator);
    defer reference.deinit();
    for ([_]*Machine{ &tiered, &reference }) |m| {
        m.mapData(0x40000, 1);
        m.code(0x10000, &.{
            0xfd40_0000, // ldr d0, [x0] (cold)
            0xfd40_0401, // ldr d1, [x0,#8]
            0xfc64_6802, // ldr d2, [x0,x4]
            0xfd40_00a3, // ldr d3, [x5] (second page unmapped)
            A.svc,
        });
        m.regs.x[0] = 0x40fe0;
        m.regs.x[4] = 8;
        m.regs.x[5] = 0x40ffc;
        @memset(m.regs.v[0..4], std.math.maxInt(u128));
        std.mem.writeInt(u64, m.at(0x40fe0)[0..8], 0x1111, .little);
        std.mem.writeInt(u64, m.at(0x40fe8)[0..8], 0x2222, .little);
    }
    try expectEv(&reference, mach.EV_FAULT, reference.runRef(100));
    try expectEv(&tiered, mach.EV_FAULT, tiered.run(100));
    try t.expectEqual(@as(u64, 0x1000c), tiered.regs.pc);
    try t.expectEqual(@as(u64, 3), tiered.cpu.icount);
    try t.expectEqual(reference.cpu.ev.addr, tiered.cpu.ev.addr);
    try t.expectEqual(reference.cpu.budget, tiered.cpu.budget);
    try t.expectEqualSlices(u128, &reference.regs.v, &tiered.regs.v);
    try t.expectEqual(@as(u128, 0x1111), tiered.regs.v[0]);
    try t.expectEqual(@as(u128, 0x2222), tiered.regs.v[1]);
    try t.expectEqual(@as(u128, 0x2222), tiered.regs.v[2]);
    try t.expectEqual(std.math.maxInt(u128), tiered.regs.v[3]);
}

test "a64 tier: a fault in the middle of a block is precise" {
    var m = try Machine.init(t.allocator);
    defer m.deinit();
    m.code(0x10000, &.{ A.addi(0, 0, 1), A.addi(1, 1, 1), A.ldrx(2, 3, 0), A.addi(4, 4, 1), A.svc });
    m.regs.x[3] = 0x70000; // unmapped
    try expectEv(&m, mach.EV_FAULT, m.run(1000));
    try t.expectEqual(@as(u64, 0x10008), m.regs.pc);
    try t.expectEqual(@as(u64, 2), m.cpu.icount);
    try t.expectEqual(@as(u64, 998), m.cpu.budget);
    try t.expectEqual(@as(u64, 1), m.regs.x[0]);
    try t.expectEqual(@as(u64, 0), m.regs.x[4]);
    try t.expectEqual(@as(u64, 0x70000), m.cpu.ev.addr);
    // A store pair whose second half is on an unmapped page: nothing written.
    m.mapData(0x40000, 1);
    m.code(0x11000, &.{ 0xa900_0fe2 | 0, A.svc }); // stp x2, x3, [sp]
    m.regs.sp = 0x40ff8;
    m.regs.x[2] = 0x1111;
    m.regs.x[3] = 0x2222;
    m.regs.pc = 0x11000;
    try expectEv(&m, mach.EV_FAULT, m.run(1000));
    try t.expectEqual(@as(u64, 0x11000), m.regs.pc);
    try t.expectEqual(@as(u64, 0x41007), m.cpu.ev.addr); // the last byte, as c.probeWrite
    try t.expectEqual(@as(u64, 0), std.mem.readInt(u64, m.at(0x40ff8)[0..8], .little));
}

test "a64 tier: budgets that end inside a block, and the interrupt poll at block ends" {
    var m = try Machine.init(t.allocator);
    defer m.deinit();
    var words: [40]u32 = undefined;
    for (&words) |*w| w.* = A.addi(0, 0, 1);
    words[39] = A.b(-39);
    m.code(0x10000, &words);
    for (1..200) |budget| {
        m.regs.x[0] = 0;
        m.regs.pc = 0x10000;
        const ic = m.cpu.icount;
        try expectEv(&m, mach.EV_BUDGET, m.run(budget));
        try t.expectEqual(ic + budget, m.cpu.icount);
        try t.expectEqual(@as(u64, budget - budget / 40), m.regs.x[0]);
        try t.expectEqual(0x10000 + (budget % 40) * 4, m.regs.pc);
        try t.expectEqual(@intFromEnum(tier.StopTier.budget), m.cpu.priv.a64.stop_tier);
    }
    // Interrupt: a doorbell rung by a store is seen at the end of that block.
    m.mapData(0x40000, 1);
    const bell: *volatile u32 = @ptrCast(@alignCast(m.at(0x40000).ptr));
    m.cpu.irq_pending = bell;
    var body: [64]u32 = undefined;
    for (&body) |*w| w.* = A.addi(0, 0, 1);
    body[10] = A.strw(5, 6, 0); // ring
    body[63] = A.b(-63);
    m.code(0x12000, &body);
    m.regs.x[5] = 1;
    m.regs.x[6] = 0x40000;
    m.regs.pc = 0x12000;
    const ic = m.cpu.icount;
    try expectEv(&m, mach.EV_INTERRUPT, m.run(100000));
    try t.expect(m.cpu.icount - ic <= 64);
    try t.expect(m.cpu.icount - ic >= 11);
    // The stop names the tier that saw it and the block that ran before
    // (kw_debug_last_stop): this one, decoded or compiled.
    const st = m.cpu.priv.a64.stop_tier;
    try t.expect(st == @intFromEnum(tier.StopTier.decoded) or st == @intFromEnum(tier.StopTier.compiled) or
        st == @intFromEnum(tier.StopTier.reference));
    try t.expectEqual(@as(u64, if (@import("run.zig").use_ref) 0 else 0x12000), m.cpu.priv.a64.stop_block);
    // Still pending: the next kw_run returns at its entry, having run nothing.
    const ic2 = m.cpu.icount;
    try expectEv(&m, mach.EV_INTERRUPT, m.run(100000));
    try t.expectEqual(ic2, m.cpu.icount);
    try t.expectEqual(@intFromEnum(tier.StopTier.entry), m.cpu.priv.a64.stop_tier);
    try t.expectEqual(@as(u64, 0), m.cpu.priv.a64.stop_block);
    bell.* = 0;
    m.cpu.irq_pending = null;
}

test "a64 tier: an interrupt stop inside a compiled region names the member that ran last" {
    var m = try Machine.init(t.allocator);
    defer m.deinit();
    m.mapData(0x40000, 1);
    const bell: *volatile u32 = @ptrCast(@alignCast(m.at(0x40000).ptr));
    // A chain of four blocks on one page, A -> B -> C -> D -> A, no self
    // loop; C stores x5 into the doorbell. Indirect branches end each block
    // (direct ones in the page are followed into one superblock).
    var page = [_]u32{0} ** (0x400 / 4);
    page[0x000 / 4 ..][0..3].* = .{ A.addi(0, 0, 1), A.addi(1, 1, 1), A.br(7) }; // A
    page[0x100 / 4 ..][0..2].* = .{ A.addi(0, 0, 1), A.br(8) }; // B
    page[0x200 / 4 ..][0..3].* = .{ A.strw(5, 6, 0), A.addi(0, 0, 1), A.br(9) }; // C
    page[0x300 / 4 ..][0..2].* = .{ A.addi(0, 0, 1), A.br(10) }; // D
    m.code(0x10000, &page);
    m.regs.x[6] = 0x40000;
    m.regs.x[7] = 0x10100;
    m.regs.x[8] = 0x10200;
    m.regs.x[9] = 0x10300;
    m.regs.x[10] = 0x10000;
    m.regs.pc = 0x10000;
    // Warm up with a silent doorbell: everything compiled, into one region
    // (one module per page), and the doorbell's page in the data TLB.
    m.cpu.irq_pending = bell;
    try expectEv(&m, mach.EV_BUDGET, m.run(100000));
    // Ring it: C's store raises the interrupt, D's checked entry sees it.
    m.regs.x[5] = 1;
    m.regs.pc = 0x10000;
    const entries = if (jc.enabled) m.cpu.priv.jit.entries else 0;
    try expectEv(&m, mach.EV_INTERRUPT, m.run(100000));
    try t.expectEqual(@as(u64, 0x10300), m.regs.pc);
    if (@import("run.zig").use_ref) {
        try t.expectEqual(@as(u64, 0), m.cpu.priv.a64.stop_block);
    } else {
        try t.expectEqual(@as(u64, 0x10200), m.cpu.priv.a64.stop_block);
        if (jc.enabled) {
            // Chaining or a full indirect search reaches C from A in
            // one entry. Without either, A, B and C dispatch separately.
            const delta = m.cpu.priv.jit.entries - entries;
            if (m.cpu.priv.jit.chain or (options.jit_targets >= 4 and options.jit_region >= 4)) {
                try t.expectEqual(@as(u64, 1), delta);
            } else if (options.jit_targets == 0) {
                try t.expectEqual(@as(u64, 3), delta);
            } else try t.expect(delta >= 1 and delta <= 3);
            try t.expectEqual(@intFromEnum(tier.StopTier.compiled), m.cpu.priv.a64.stop_tier);
        } else try t.expectEqual(@intFromEnum(tier.StopTier.decoded), m.cpu.priv.a64.stop_tier);
    }
    bell.* = 0;
    m.cpu.irq_pending = null;
}

test "a64 tier: arena resets keep running the right code" {
    var m = try Machine.initSize(t.allocator, 64 << 20);
    defer m.deinit();
    // 12000 pages, each a block of 40 adds and a branch to the next page:
    // more ops than the arena holds.
    const n = 12000;
    var words: [41]u32 = undefined;
    for (0..40) |i| words[i] = A.addi(0, 0, 1);
    words[40] = A.b(@intCast((4096 - 160) / 4));
    for (0..n) |p| m.code(0x100000 + p * 4096, &words);
    m.code(0x100000 + n * 4096, &.{A.svc});
    m.regs.pc = 0x100000;
    try expectEv(&m, mach.EV_SYSCALL, m.run(1 << 40));
    try t.expectEqual(@as(u64, 40 * n), m.regs.x[0]);
    try t.expect(m.cpu.priv.ops_used < 41 * n);
}

// ---- randomized block fuzz -------------------------------------------------------

const code_va: u64 = 0x10000;
const code_pages = 2;
const data_va: u64 = 0x40000; // x20, x21, x22, sp: 4 RW pages
const lazy_va: u64 = 0x44000; // x23: mapped on its first fault, unmapped at random
const ro_va: u64 = 0x45000; // x24: read only
const bell_off: u64 = 0xff0; // in the first data page

const Rng = std.Random.DefaultPrng;

/// Destination registers the generator may use (not the bases).
fn dst(r: std.Random) u32 {
    const v = r.uintLessThan(u32, 24);
    return if (v >= 19) v + 7 else v; // 0..18, 26..30 (x31 separately)
}
fn anyReg(r: std.Random) u32 {
    return r.uintLessThan(u32, 32);
}
fn base(r: std.Random) u32 {
    return switch (r.uintLessThan(u32, 6)) {
        0 => 20,
        1 => 21,
        2 => 22,
        3 => 23,
        4 => 24,
        else => 31,
    };
}

/// One random instruction (or a short sequence) at word index `i`.
fn gen(r: std.Random, out: []u32, i: usize) usize {
    const rd = dst(r);
    const rn = anyReg(r);
    const rm = if (r.uintLessThan(u32, 6) == 0) rn else anyReg(r); // equal operands now and then
    const sf: u32 = r.uintLessThan(u32, 2) << 31;
    const k = r.uintLessThan(u32, 100);
    const words_left = out.len - i;
    const off = struct {
        fn f(rr: std.Random, lo: i32, hi: i32) i32 {
            return rr.intRangeAtMost(i32, lo, hi);
        }
    }.f;
    var w: u32 = undefined;
    switch (k) {
        0...5 => w = 0x1100_0000 | sf | (r.uintLessThan(u32, 8) << 29) | (r.uintLessThan(u32, 2) << 22) | (r.uintLessThan(u32, 4096) << 10) | (rn << 5) | (if (r.boolean()) rd else 31), // add/sub imm
        6...9 => w = 0x0b00_0000 | sf | (r.uintLessThan(u32, 4) << 29) | (r.uintLessThan(u32, 4) << 22) | (rm << 16) | (r.uintLessThan(u32, 64) << 10) | (rn << 5) | (if (r.boolean()) rd else 31), // add/sub shifted
        10...12 => w = 0x0b20_0000 | sf | (r.uintLessThan(u32, 4) << 29) | (rm << 16) | (r.uintLessThan(u32, 8) << 13) | (r.uintLessThan(u32, 6) << 10) | (rn << 5) | (if (r.boolean()) rd else 31), // add/sub extended
        13...16 => w = 0x0a00_0000 | sf | (r.uintLessThan(u32, 4) << 29) | (r.uintLessThan(u32, 4) << 22) | (r.uintLessThan(u32, 2) << 21) | (rm << 16) | (r.uintLessThan(u32, 64) << 10) | (rn << 5) | (if (r.boolean()) rd else 31), // logical shifted
        17...19 => w = 0x1200_0000 | sf | (r.uintLessThan(u32, 4) << 29) | (r.uintLessThan(u32, 2) << 22) | (r.uintLessThan(u32, 4096) << 10) | (rn << 5) | (if (r.boolean()) rd else 31), // logical imm
        20...22 => w = 0x1280_0000 | sf | (r.uintLessThan(u32, 4) << 29) | (r.uintLessThan(u32, 4) << 21) | (r.uintLessThan(u32, 65536) << 5) | rd, // move wide
        23 => w = 0x1000_0000 | (r.uintLessThan(u32, 2) << 31) | (r.uintLessThan(u32, 4) << 29) | (r.uintLessThan(u32, 1 << 19) << 5) | rd, // adr, adrp
        24...27 => w = 0x1300_0000 | sf | (r.uintLessThan(u32, 4) << 29) | (if (sf != 0) @as(u32, 1) << 22 else 0) | (r.uintLessThan(u32, 64) << 16) | (r.uintLessThan(u32, 64) << 10) | (rn << 5) | rd, // bitfield
        28 => w = 0x1380_0000 | sf | (if (sf != 0) @as(u32, 1) << 22 else 0) | (rm << 16) | (r.uintLessThan(u32, 64) << 10) | (rn << 5) | rd, // extr
        29...31 => w = 0x1a40_0000 | sf | (r.uintLessThan(u32, 2) << 30) | (1 << 29) | (rm << 16) | (r.uintLessThan(u32, 16) << 12) | (r.uintLessThan(u32, 2) << 11) | (rn << 5) | r.uintLessThan(u32, 16), // ccmp/ccmn
        32...34 => w = 0x1a80_0000 | sf | (r.uintLessThan(u32, 2) << 30) | (rm << 16) | (r.uintLessThan(u32, 16) << 12) | (r.uintLessThan(u32, 2) << 10) | (rn << 5) | rd, // csel family
        35...36 => w = 0x1ac0_0000 | sf | (rm << 16) | (r.uintLessThan(u32, 16) << 10) | (rn << 5) | rd, // 2-source
        37...38 => w = 0x1b00_0000 | sf | (r.uintLessThan(u32, 8) << 21) | (rm << 16) | (r.uintLessThan(u32, 2) << 15) | (anyReg(r) << 10) | (rn << 5) | rd, // 3-source
        39 => w = switch (r.uintLessThan(u32, 4)) { // 1-source, ADC/SBC
            0 => 0x5ac0_0000 | sf | (r.uintLessThan(u32, 6) << 10) | (rn << 5) | rd,
            else => 0x1a00_0000 | sf | (r.uintLessThan(u32, 4) << 29) | (rm << 16) | (rn << 5) | rd,
        },
        40...54 => { // loads and stores, single register
            const size = r.uintLessThan(u32, 4);
            const v: u32 = if (r.uintLessThan(u32, 5) == 0) 1 else 0;
            const opc = r.uintLessThan(u32, 4);
            const rt = if (v == 1) anyReg(r) else if (opc & 1 == 0 or opc >= 2) (if (r.uintLessThan(u32, 8) == 0) 31 else dst(r)) else dst(r);
            const bn = base(r);
            w = 0x3800_0000 | (size << 30) | (v << 26) | (opc << 22) | (bn << 5) | rt;
            switch (r.uintLessThan(u32, 5)) {
                0, 1 => w |= (1 << 24) | (r.uintLessThan(u32, 64) << 10), // unsigned offset
                2 => w |= ((@as(u32, @bitCast(off(r, -256, 255))) & 0x1ff) << 12) | (r.uintLessThan(u32, 4) << 10), // unscaled, post, unpriv, pre
                3 => w |= (1 << 21) | (dst(r) << 16) | ((2 + 4 * r.uintLessThan(u32, 2) + r.uintLessThan(u32, 2)) << 13) | (r.uintLessThan(u32, 2) << 12) | (2 << 10), // register offset
                else => w |= ((@as(u32, @bitCast(off(r, -32, 32))) & 0x1ff) << 12) | (@as(u32, if (r.boolean()) 1 else 3) << 10), // pre/post small
            }
        },
        55...62 => { // pairs
            const v: u32 = if (r.uintLessThan(u32, 4) == 0) 1 else 0;
            const opc = r.uintLessThan(u32, 3);
            const l = r.uintLessThan(u32, 2);
            const t1 = if (v == 1) anyReg(r) else if (l == 1) dst(r) else anyReg(r);
            const t2 = if (v == 1) anyReg(r) else if (l == 1) dst(r) else anyReg(r);
            w = 0x2800_0000 | (opc << 30) | (v << 26) | (r.uintLessThan(u32, 4) << 23) | (l << 22) | ((@as(u32, @bitCast(off(r, -8, 8))) & 0x7f) << 15) | (t2 << 10) | (base(r) << 5) | t1;
        },
        63 => w = 0x1800_0000 | (r.uintLessThan(u32, 4) << 30) | (r.uintLessThan(u32, 2) << 26) | ((@as(u32, @bitCast(off(r, -200, 200))) & 0x7ffff) << 5) | dst(r), // literal
        64...68 => w = A.bcond(r.uintLessThan(u32, 16), off(r, -12, 24)),
        69...71 => w = (if (r.boolean()) @as(u32, 0x3400_0000) else 0xb400_0000) | (r.uintLessThan(u32, 2) << 24) | ((@as(u32, @bitCast(off(r, -12, 24))) & 0x7ffff) << 5) | anyReg(r), // cbz/cbnz
        72...73 => w = 0x3600_0000 | (r.uintLessThan(u32, 2) << 31) | (r.uintLessThan(u32, 2) << 24) | (r.uintLessThan(u32, 32) << 19) | ((@as(u32, @bitCast(off(r, -12, 24))) & 0x3fff) << 5) | anyReg(r), // tbz
        74...75 => w = A.b(off(r, -16, 40)),
        76 => w = A.bl(off(r, -16, 600)),
        77 => if (words_left >= 3) { // adr x16, target; [orr x16, x16, #tag;] br/blr x16
            const tgt: i32 = off(r, -20, 40);
            const imm: u32 = @bitCast(tgt * 4);
            out[i] = 0x1000_0000 | ((imm & 3) << 29) | (((imm >> 2) & 0x7ffff) << 5) | 16;
            var n: usize = 1;
            if (r.boolean()) {
                // bit 60, the top byte, or bit 55 (kept: faults)
                const masks = [_]u32{ 0xb244_0210, 0xb248_1e10, 0xb249_0210 };
                out[i + n] = masks[r.uintLessThan(usize, masks.len)];
                n += 1;
            }
            out[i + n] = (if (r.boolean()) @as(u32, 0xd61f_0000) else 0xd63f_0000) | (16 << 5);
            return n + 1;
        } else {
            w = A.nop;
        },
        78 => w = A.ret,
        79...80 => if (words_left >= 3) { // SMC: build a word, store it into the code
            const nw = A.addi(dst(r), dst(r), r.uintLessThan(u32, 4096));
            out[i] = A.movz(25, nw & 0xffff, 0);
            out[i + 1] = A.movk(25, nw >> 16, 1);
            out[i + 2] = 0xb900_0000 | (r.uintLessThan(u32, code_pages * 1024) << 10) | (19 << 5) | 25;
            return 3;
        } else {
            w = A.nop;
        },
        81 => w = switch (r.uintLessThan(u32, 4)) {
            0 => A.icivau(19),
            1 => A.isb,
            2 => 0xd503_3bbf, // dmb ish
            else => 0xd50b_7b20 | 19, // dc cvau, x19
        },
        82 => w = A.svc,
        83 => w = switch (r.uintLessThan(u32, 3)) {
            0 => 0xd420_0000, // brk #0
            1 => 0x0000_0000 | r.uintLessThan(u32, 65536), // udf
            else => r.int(u32),
        },
        84...87 => w = switch (r.uintLessThan(u32, 10)) { // FP and AdvSIMD
            0 => 0x1e60_2800 | (r.uintLessThan(u32, 32) << 16) | (r.uintLessThan(u32, 32) << 5) | r.uintLessThan(u32, 32), // fadd d
            1 => 0x9e67_0000 | (rn << 5) | r.uintLessThan(u32, 32), // fmov d, x
            2 => 0x6f00_e400 | r.uintLessThan(u32, 32), // movi v.2d, #0
            3 => 0x4ea0_1c00 | (r.uintLessThan(u32, 32) << 16) | (r.uintLessThan(u32, 32) << 5) | r.uintLessThan(u32, 32), // mov v.16b
            4 => 0x4ea0_8400 | (r.uintLessThan(u32, 32) << 16) | (r.uintLessThan(u32, 32) << 5) | r.uintLessThan(u32, 32), // add v.4s
            5 => 0x1e62_0000 | (rn << 5) | r.uintLessThan(u32, 32), // scvtf d, w
            6 => 0x1e60_2000 | (r.uintLessThan(u32, 32) << 16) | (r.uintLessThan(u32, 32) << 5), // fcmp d
            8 => 0x5e21_d800 | (r.uintLessThan(u32, 2) << 29) | (r.uintLessThan(u32, 2) << 22) | (r.uintLessThan(u32, 32) << 5) | r.uintLessThan(u32, 32), // scvtf/ucvtf s|d, s|d
            9 => 0x5ea1_b800 | (r.uintLessThan(u32, 2) << 29) | (r.uintLessThan(u32, 2) << 22) | (r.uintLessThan(u32, 32) << 5) | r.uintLessThan(u32, 32), // fcvtzs/fcvtzu s|d, s|d
            else => 0x9e66_0000 | (r.uintLessThan(u32, 32) << 5) | rd, // fmov x, d
        },
        88...89 => w = switch (r.uintLessThan(u32, 6)) { // system registers
            0 => 0xd53b_4200 | rd, // mrs nzcv
            1 => 0xd51b_4200 | rn, // msr nzcv
            2 => 0xd53b_d040 | rd, // mrs tpidr_el0
            3 => 0xd51b_d040 | rn, // msr tpidr_el0
            4 => 0xd53b_e040 | rd, // mrs cntvct_el0
            else => 0xd53b_4400 | rd, // mrs fpcr
        },
        90 => w = switch (r.uintLessThan(u32, 3)) { // exclusives on x20
            0 => 0xc85f_7c00 | (20 << 5) | dst(r), // ldxr
            1 => 0xc800_7c00 | (dst(r) << 16) | (20 << 5) | anyReg(r), // stxr
            else => 0xc8df_fc00 | (20 << 5) | dst(r), // ldar
        },
        91 => w = 0xb900_0000 | (@as(u32, @intCast(bell_off / 4)) << 10) | (20 << 5) | 27, // str w27, [x20, #bell]: doorbell
        92 => { // LSE atomics on a base: LD<op>/SWP (some reserved o3/opc), CAS, CASP
            const size = r.uintLessThan(u32, 4);
            const ar = r.uintLessThan(u32, 4) << 22; // A, R
            const lo0 = (r.uintLessThan(u32, 2) << 22) | (r.uintLessThan(u32, 2) << 15); // CAS(P): L, o0
            const bn = base(r);
            const even = [_]u32{ 0, 2, 4, 6, 8, 10, 12, 14, 16, 26, 28, 30 }; // pairs that leave the bases alone
            w = switch (r.uintLessThan(u32, 5)) {
                0, 1 => 0x3820_0000 | (size << 30) | ar | (anyReg(r) << 16) | (r.uintLessThan(u32, if (r.uintLessThan(u32, 8) == 0) 16 else 9) << 12) | (bn << 5) | (if (r.uintLessThan(u32, 4) == 0) 31 else dst(r)),
                2, 3 => (size << 30) | 0x08a0_7c00 | lo0 | ((if (r.uintLessThan(u32, 6) == 0) 31 else dst(r)) << 16) | (bn << 5) | anyReg(r), // cas
                else => (r.uintLessThan(u32, 2) << 30) | 0x0820_7c00 | lo0 | (even[r.uintLessThan(usize, even.len)] << 16) | (bn << 5) | (2 * r.uintLessThan(u32, 16)), // casp
            };
        },
        93 => w = A.nop,
        else => w = 0x9100_0000 | (r.uintLessThan(u32, 64) << 10) | (rn << 5) | rd,
    }
    out[i] = w;
    return 1;
}

const Fz = struct {
    m: [2]Machine,
    lazy_pa: [2]u64 = .{ 0, 0 },
    rng: Rng,
    events: usize = 0,

    fn both(f: *Fz, comptime func: anytype, args: anytype) void {
        for (&f.m) |*m| @call(.auto, func, .{m} ++ args);
    }
};

fn fuzzSetup(gpa: std.mem.Allocator, seed: u64) !Fz {
    var f: Fz = .{ .m = .{ try Machine.init(gpa), try Machine.init(gpa) }, .rng = Rng.init(seed) };
    const r = f.rng.random();
    var prog: [code_pages * 1024]u32 = undefined;
    var i: usize = 0;
    while (i < prog.len) i += gen(r, &prog, i);
    var regs: c.Regs = .{};
    const edges = [_]u64{ 0, 1, 2, 0x7fff_ffff, 0x8000_0000, 0xffff_ffff, 0x1_0000_0000, 0x7fff_ffff_ffff_ffff, 0x8000_0000_0000_0000, std.math.maxInt(u64), 0xffff_ffff_8000_0000, 0x8000_0000_ffff_ffff };
    for (0..31) |k| regs.x[k] = switch (r.uintLessThan(u32, 8)) {
        0 => r.uintLessThan(u64, 16),
        1 => r.int(u64),
        2 => @as(u64, r.int(u32)),
        3 => 0 -% r.uintLessThan(u64, 16),
        4, 5 => edges[r.uintLessThan(usize, edges.len)],
        6 => if (k > 0) regs.x[r.uintLessThan(usize, k)] else 0, // equal operands
        else => r.uintLessThan(u64, 4096),
    };
    for (&regs.v) |*v| v.* = (@as(u128, r.int(u64)) << 64) | r.int(u64);
    regs.nzcv = r.uintLessThan(u32, 16) << 28;
    regs.x[19] = code_va;
    regs.x[20] = data_va + 64;
    regs.x[21] = data_va + 0x1000 + 512;
    regs.x[22] = data_va + 0x2000 + 2048;
    regs.x[23] = lazy_va + 1024;
    regs.x[24] = ro_va + 256;
    regs.x[27] = 1 + r.uintLessThan(u64, 1000);
    regs.sp = data_va + 0x3800;
    regs.pc = code_va;
    for (&f.m) |*m| {
        for (0..code_pages) |p| {
            const pa = m.frame();
            @memcpy(m.bytes(pa), std.mem.sliceAsBytes(prog[p * 1024 ..][0..1024]));
            m.map(code_va + p * 4096, pa, R | W | X);
        }
        for (0..4) |p| {
            const pa = m.frame();
            for (m.bytes(pa), 0..) |*b, j| b.* = @truncate(j *% 7 +% p *% 13 +% seed);
            m.map(data_va + p * 4096, pa, R | W);
        }
        const ro = m.frame();
        for (m.bytes(ro), 0..) |*b, j| b.* = @truncate(j *% 3);
        m.map(ro_va, ro, R);
        m.regs = regs;
    }
    // The tier's machine takes the doorbell; the reference runs to the
    // same instruction count (it would poll at other points).
    f.m[0].cpu.irq_pending = @ptrCast(@alignCast(f.m[0].at(data_va + bell_off).ptr));
    return f;
}

/// Totals of the JIT fuzz (wasm64 unit tests).
var jit_totals: struct { compiles: u64 = 0, entries: u64 = 0, handbacks: u64 = 0, grows: u64 = 0, flushes: u64 = 0 } = .{};

fn fuzzOne(gpa: std.mem.Allocator, seed: u64, max_insns: u64) !void {
    var f = try fuzzSetup(gpa, seed);
    defer for (&f.m) |*m| m.deinit();
    const r = f.rng.random();
    const T = &f.m[0];
    const Rm = &f.m[1];
    {
        // Half the runs on a small op arena: nursery resets (blocks keep
        // their table entry and countdown, their ops are decoded again) and,
        // with the JIT, a tenured ring that drops its oldest compiled blocks
        // happen during the run. A separate random stream, as below.
        var ar = Rng.init(seed ^ 0x3c6e_f372_fe94_f82b);
        if (ar.random().boolean()) {
            T.cpu.priv.nursery = 100 + ar.random().uintLessThan(u64, 3000);
            T.cpu.priv.ten_mask = (@as(u64, 2048) << ar.random().uintLessThan(u6, 3)) - 1;
            T.cpu.resetCache();
        }
    }
    if (jc.enabled) {
        // The JIT machine: a random compile threshold (eager or after a few
        // passes), region size and growth threshold, and a flush asked for
        // during every other compile (another CPU; jitcore.zig windowClose).
        // A separate random stream: the programs stay those of the native run.
        var jr = Rng.init(seed ^ 0x6a09_e667_f3bc_c908);
        const st = &T.cpu.priv.jit;
        st.threshold = if (jr.random().boolean()) 1 else 1 + jr.random().uintLessThan(u32, 200);
        st.region_max = 1 + jr.random().uintLessThan(u32, jc.max_members);
        st.grow_threshold = switch (jr.random().uintLessThan(u32, 3)) {
            0 => 1,
            1 => 16,
            else => 1 << 20,
        };
        jit_tests.hook = .{ .cpu = T.cpu, .flush_every = 2 };
    }
    defer if (jc.enabled) {
        const st = &T.cpu.priv.jit;
        jit_totals.compiles += st.compiles;
        jit_totals.entries += st.entries;
        jit_totals.handbacks += st.handbacks;
        jit_totals.grows += st.grows + st.exit_grows;
        jit_totals.flushes += jit_tests.hook.flushes;
        jit_tests.hook = .{};
    };
    defer jc.setInteractive(0);
    while (T.cpu.icount < max_insns and f.events < 4000) {
        // Vary admission without changing the random program or its slices.
        if (jc.interactive) jc.setInteractive(@intCast((seed +% f.events) % 5));
        const slice: u64 = switch (r.uintLessThan(u32, 4)) {
            0 => 1 + r.uintLessThan(u64, 8),
            1 => 1 + r.uintLessThan(u64, 70),
            2 => 1 + r.uintLessThan(u64, 500),
            else => 1 + r.uintLessThan(u64, 5000),
        };
        const kt = T.run(slice);
        const delta = T.cpu.icount - Rm.cpu.icount;
        const kr = Rm.runRef(switch (kt) {
            mach.EV_BUDGET, mach.EV_INTERRUPT, mach.EV_SYSCALL => delta,
            else => delta + 1,
        });
        f.events += 1;
        const want: u32 = if (kt == mach.EV_INTERRUPT) mach.EV_BUDGET else kt;
        var bad = kr != want or T.cpu.icount != Rm.cpu.icount or !std.mem.eql(u8, std.mem.asBytes(&T.regs), std.mem.asBytes(&Rm.regs));
        if (kt != mach.EV_BUDGET and kt != mach.EV_INTERRUPT and !std.mem.eql(u8, std.mem.asBytes(&T.cpu.ev), std.mem.asBytes(&Rm.cpu.ev))) bad = true;
        if (!bad and (f.events % 8 == 0 or kt == mach.EV_FAULT) and !std.mem.eql(u8, T.mem[0..@intCast(T.next)], Rm.mem[0..@intCast(Rm.next)])) bad = true;
        if (bad) {
            std.debug.print("a64 fuzz seed {d}: event {d}, slice {d}: tier {d} icount {d} pc 0x{x}, reference {d} icount {d} pc 0x{x}\n", .{
                seed, f.events, slice, kt, T.cpu.icount, T.regs.pc, kr, Rm.cpu.icount, Rm.regs.pc,
            });
            std.debug.print("  ev tier {any}\n  ev ref  {any}\n", .{ T.cpu.ev, Rm.cpu.ev });
            for (0..31) |k| if (T.regs.x[k] != Rm.regs.x[k]) std.debug.print("  x{d}: 0x{x} vs 0x{x}\n", .{ k, T.regs.x[k], Rm.regs.x[k] });
            if (T.regs.sp != Rm.regs.sp) std.debug.print("  sp: 0x{x} vs 0x{x}\n", .{ T.regs.sp, Rm.regs.sp });
            if (T.regs.nzcv != Rm.regs.nzcv) std.debug.print("  nzcv: 0x{x} vs 0x{x}\n", .{ T.regs.nzcv, Rm.regs.nzcv });
            for (0..32) |k| if (T.regs.v[k] != Rm.regs.v[k]) std.debug.print("  v{d} differs\n", .{k});
            if (T.regs.tpidr_el0 != Rm.regs.tpidr_el0 or T.regs.fpsr != Rm.regs.fpsr) std.debug.print("  tpidr/fpsr differ\n", .{});
            if (!std.mem.eql(u8, T.mem[0..@intCast(T.next)], Rm.mem[0..@intCast(Rm.next)])) std.debug.print("  memory differs\n", .{});
            return error.TestUnexpectedResult;
        }
        // The "kernel": the same reaction on both machines.
        const ev = T.cpu.ev;
        switch (kt) {
            mach.EV_BUDGET, mach.EV_INTERRUPT => for (&f.m) |*m| std.mem.writeInt(u32, m.at(data_va + bell_off)[0..4], 0, .little),
            mach.EV_SYSCALL => {
                const v = r.int(u64);
                for (&f.m) |*m| m.regs.x[0] = v;
            },
            mach.EV_FAULT => {
                if (ev.addr >> 12 == lazy_va >> 12 and T.paOf(lazy_va) == 0) {
                    for (&f.m, 0..) |*m, j| {
                        if (f.lazy_pa[j] == 0) {
                            f.lazy_pa[j] = m.frame();
                            for (m.bytes(f.lazy_pa[j]), 0..) |*b, q| b.* = @truncate(q *% 5);
                        }
                        m.map(lazy_va, f.lazy_pa[j], R | W);
                    }
                } else if (ev.access == 2) {
                    for (&f.m) |*m| m.regs.pc = code_va;
                } else for (&f.m) |*m| {
                    m.regs.pc += 4;
                    m.regs.x[20] = data_va + 64;
                    m.regs.x[21] = data_va + 0x1000 + 512;
                    m.regs.x[22] = data_va + 0x2000 + 2048;
                    m.regs.x[23] = lazy_va + 1024;
                    m.regs.x[24] = ro_va + 256;
                    m.regs.sp = data_va + 0x3800;
                }
            },
            mach.EV_MISALIGNED => for (&f.m) |*m| {
                if (m.regs.pc & 3 != 0) m.regs.pc = code_va else m.regs.pc += 4;
            },
            else => for (&f.m) |*m| {
                m.regs.pc += 4; // illegal, breakpoint
            },
        }
        for (&f.m) |*m| kwemu.clearReservation(m.cpu);
        // Now and then the kernel changes things under the code.
        switch (r.uintLessThan(u32, 40)) {
            0 => for (&f.m) |*m| m.cpu.flushAll(),
            1 => for (&f.m) |*m| m.cpu.flushRange(code_va + 4096, code_va + 8192),
            2 => for (&f.m) |*m| kwemu.setPgd(m.cpu, m.root),
            3 => { // kernel rewrite of a code word, then the flush it owes
                const at = code_va + 4 * r.uintLessThan(u64, code_pages * 1024);
                var one: [3]u32 = undefined;
                _ = gen(r, &one, 2);
                for (&f.m) |*m| {
                    std.mem.writeInt(u32, m.at(at)[0..4], one[2], .little);
                    m.cpu.flushRange(at, at + 4);
                }
            },
            4 => { // COW: the second code page moves to a copy, maybe changed
                const at = 4 * r.uintLessThan(u64, 1024);
                var one: [3]u32 = undefined;
                _ = gen(r, &one, 2);
                const change = r.boolean();
                for (&f.m) |*m| {
                    const old = m.paOf(code_va + 4096);
                    const pa = m.frame();
                    @memcpy(m.bytes(pa), m.bytes(old));
                    if (change) std.mem.writeInt(u32, m.bytes(pa)[@intCast(at)..][0..4], one[2], .little);
                    m.map(code_va + 4096, pa, R | W | X);
                }
            },
            5 => if (T.paOf(lazy_va) != 0) for (&f.m) |*m| m.unmap(lazy_va),
            else => {},
        }
    }
}

test "a64 tier fuzz: random instruction soups, tier (wasm64 unit tests: the JIT) vs reference in lockstep (budgets, faults, irq, SMC, flushes, COW)" {
    const n: u64 = if (options.a64_fuzz != 0) options.a64_fuzz else 300;
    for (0..n) |k| {
        // A long run names its programs: a panic does not say the seed.
        if (options.a64_fuzz != 0 and (n <= 64 or k % 64 == 0)) std.debug.print("a64 fuzz: seeds from {d}\n", .{options.a64_fuzz_seed + k});
        try fuzzOne(t.allocator, options.a64_fuzz_seed + k, 30_000);
    }
    if (jc.enabled) std.debug.print("a64 jit fuzz: {d} programs: {d} compiles ({d} regions grown), {d} entries, {d} hand-backs, {d} flushes during a compile\n", .{
        n, jit_totals.compiles, jit_totals.grows, jit_totals.entries, jit_totals.handbacks, jit_totals.flushes,
    });
}

test "a64 tier: reuse only intact translations from the last nursery" {
    if (!kwemu.predecode) return;
    const MustReuse = struct {
        pub const LookupError = tier.Blocks.LookupError;
        pub const check = tier.Blocks.check;
        pub const validate = tier.Blocks.validate;
        pub const max_slots = tier.Blocks.max_slots;
        pub fn decode(_: *Cpu, _: *kwemu.Block, _: u64, _: u64) void {
            @panic("expected reuse before decode");
        }
    };
    var m = try Machine.init(t.allocator);
    defer m.deinit();
    const pc = 0x100000;
    // One small block followed by a longer one, so that copying the
    // second to offset zero overlaps the previous copy.
    m.code(pc, &.{ A.svc, A.b(2), A.svc, A.addi(0, 0, 1), A.addi(0, 0, 2), A.svc });
    _ = try m.cpu.lookupIn(tier.Blocks, pc);
    const b = try m.cpu.lookupIn(tier.Blocks, pc + 4);
    const old = b.op;
    try t.expect(old > 0 and old < b.n);
    b.jx.st = 928;
    m.cpu.resetNursery();
    try t.expectEqual(old + 1, b.jx.hits);
    const restored = try m.cpu.lookupIn(MustReuse, pc + 4);
    try t.expectEqual(@as(u32, 0), restored.op);
    try t.expectEqual(@as(u32, 928), restored.jx.st);
    try t.expectEqual(@as(u32, 0), restored.jx.hits);
    // Mutate a non-contiguous instruction behind the folded B. Its
    // original decode would have produced 3, not 9.
    m.cpu.resetNursery();
    std.mem.writeInt(u32, m.at(pc + 12)[0..4], A.addi(0, 0, 7), .little);
    try t.expectEqual(@as(u64, 9), try Marks.go(&m, pc + 4));
    const other = try m.cpu.lookupIn(tier.Blocks, pc);
    m.cpu.resetNursery();
    try t.expect(other.jx.hits != 0);
    m.cpu.resetNursery();
    try t.expectEqual(@as(u32, 0), other.jx.hits);
    _ = try m.cpu.lookupIn(tier.Blocks, pc);
    m.cpu.resetNursery();
    m.unmap(pc);
    try t.expectError(error.PageFault, m.cpu.lookupIn(tier.Blocks, pc));
}

test "a64 tier: an identical executable remap retains a compiled slot before decode" {
    if (!kwemu.predecode) return;
    var m = try Machine.init(t.allocator);
    defer m.deinit();
    const pc = 0x100000;
    const frame = m.frame();
    m.code(pc, &.{ A.addi(0, 0, 5), A.svc });
    try t.expectEqual(@as(u64, 5), try Marks.go(&m, pc));
    const b = try m.cpu.lookupIn(tier.Blocks, pc);
    const old = b.*;
    try t.expect(old.jx.st >= jc.compiled);
    m.map(pc, frame, R | W);
    Marks.put(&m, pc, 5);
    try t.expectError(error.PageFault, m.cpu.lookupIn(tier.Blocks, pc));
    m.map(pc, frame, R | W | X);
    const same = try m.cpu.lookupIn(tier.Blocks, pc);
    try t.expect(old.host != same.host);
    try t.expectEqual(old.op, same.op);
    try t.expectEqual(old.jx.st, same.jx.st);
    try t.expect(m.cpu.isMarked(Marks.host(&m, frame)));
    try t.expectEqual(@as(u64, 5), try Marks.go(&m, pc));
    m.map(pc, m.frame(), R | X);
    Marks.put(&m, pc, 8);
    try t.expectEqual(@as(u64, 8), try Marks.go(&m, pc));
    try t.expect(old.op != b.op);
}

test "a64 tier: flag and branch dispatch agrees with reference at every budget" {
    if (!options.fuse) return;
    var m = try Machine.init(t.allocator);
    defer m.deinit();
    var ref = try Machine.init(t.allocator);
    defer ref.deinit();
    const pc = 0x10000;
    // SUBS immediate and SUBS register (unshifted), with a taken and a
    // fall-through side exit. Force the interpreter even with an eager host.
    for ([_]u32{ A.subsi(1, 0, 7), 0xeb02_0001 }) |sub| {
        const words = [_]u32{ sub, A.bcond(0, 2), A.addi(3, 3, 8), A.addi(3, 3, 1), A.svc };
        m.code(pc, &words);
        ref.code(pc, &words);
        if (jc.enabled) (try m.cpu.lookupIn(tier.Blocks, pc)).jx.st = jc.never;
        for ([_]u64{ 7, 8 }) |value| {
            for (1..7) |budget| {
                for ([_]*Machine{ &m, &ref }) |machine| {
                    machine.regs = .{};
                    machine.regs.pc = pc;
                    machine.regs.x[0] = value;
                    machine.regs.x[2] = 7;
                    machine.cpu.icount = 0;
                }
                try t.expectEqual(ref.runRef(budget), m.run(budget));
                try t.expectEqual(ref.cpu.icount, m.cpu.icount);
                try t.expectEqualSlices(u8, std.mem.asBytes(&ref.regs), std.mem.asBytes(&m.regs));
            }
        }
    }
}

test "a64 tier: interaction changes admission without charging extra instructions" {
    if (!jc.interactive) return;
    var m = try Machine.init(t.allocator);
    defer m.deinit();
    defer jc.setInteractive(0);
    const pc = 0x100000;
    m.code(pc, &.{ A.addi(0, 0, 1), A.svc });
    const b = try m.cpu.lookupIn(tier.Blocks, pc);
    b.jx.st = 21;
    for ([_]u32{ 0, 3, 0, 4 }, [_]u32{ 19, 3, 1, 0 }, 1..) |shift, remaining, i| {
        jc.setInteractive(shift);
        m.regs.pc = pc;
        try t.expectEqual(mach.EV_SYSCALL, m.run(2));
        try t.expectEqual(@as(u64, 2 * i), m.cpu.icount);
        try t.expectEqual(@as(u64, i), m.regs.x[0]);
        try t.expectEqual(@as(u64, pc + 8), m.regs.pc);
        if (remaining > 0) try t.expectEqual(remaining, b.jx.st) else try t.expect(b.jx.st >= jc.compiled);
    }
    jc.setInteractive(0xffff_ffff);
    try t.expectEqual(@as(u5, 4), jc.interactionShift());
    m.code(pc + 4096, &.{ A.addi(0, 0, 1), A.svc });
    const cold = try m.cpu.lookupIn(tier.Blocks, pc + 4096);
    cold.jx.st = jc.never;
    m.regs.pc = pc + 4096;
    try t.expectEqual(mach.EV_BUDGET, m.run(1));
    try t.expectEqual(@as(u64, 9), m.cpu.icount);
    try t.expectEqual(@as(u64, pc + 4100), m.regs.pc);
    m.regs.pc = pc + 4096;
    try t.expectEqual(mach.EV_SYSCALL, m.run(2));
    try t.expectEqual(jc.never, cold.jx.st);
}

test "a64 tier: a costly side exit bounds a later decode without changing either path" {
    if (!kwemu.learn_exit or options.a64_ref) return error.SkipZigTest;
    var m = try Machine.init(t.allocator);
    defer m.deinit();
    // The test host normally compiles on first use. Exercise the
    // interpreter that records these exits, including on JIT builds.
    if (jc.enabled) m.cpu.priv.jit.threshold = jc.never;
    const pc = 0x10000;
    var code = [_]u32{A.addi(0, 0, 1)} ** 40;
    code[2] = A.cbz(1, 37);
    code[39] = A.svc;
    m.code(pc, &code);
    m.regs.pc = pc;
    m.regs.x[1] = 0;
    try t.expectEqual(@as(u16, 40), (try m.cpu.lookupIn(tier.Blocks, pc)).ninsn);
    try expectEv(&m, mach.EV_SYSCALL, m.run(100));
    try t.expectEqual(@as(u64, 2), m.regs.x[0]);
    m.cpu.resetCache();
    try t.expectEqual(@as(u16, 3), (try m.cpu.lookupIn(tier.Blocks, pc)).ninsn);
    m.regs.x[0] = 0;
    m.regs.x[1] = 1;
    m.regs.pc = pc;
    try expectEv(&m, mach.EV_SYSCALL, m.run(100));
    try t.expectEqual(@as(u64, 38), m.regs.x[0]);
    // No repeated early exit. A fresh copy may grow to full length.
    m.cpu.resetCache();
    try t.expectEqual(@as(u16, 40), (try m.cpu.lookupIn(tier.Blocks, pc)).ninsn);
    // Seed another hint before checking the colliding address.
    m.regs.pc = pc;
    m.regs.x[1] = 0;
    try expectEv(&m, mach.EV_SYSCALL, m.run(100));
    // Same hint, unrelated code. An ordinary instruction must still run.
    const other = pc + 0x100000;
    code[2] = A.addi(0, 0, 1);
    m.code(other, &code);
    m.regs.x[0] = 0;
    m.regs.pc = other;
    try t.expectEqual(@as(u16, 40), (try m.cpu.lookupIn(tier.Blocks, other)).ninsn);
    try expectEv(&m, mach.EV_SYSCALL, m.run(100));
    try t.expectEqual(@as(u64, 39), m.regs.x[0]);
}

fn checkFpWords(comptime T: type, words: []const u32, edges: []const T) !void {
    var m = try Machine.init(t.allocator);
    defer m.deinit();
    var ref = try Machine.init(t.allocator);
    defer ref.deinit();
    for (words, 0..) |word, i| {
        const pc = 0x10000 + i * 4096;
        m.code(pc, &.{ word, A.svc });
        ref.code(pc, &.{ word, A.svc });
        for (edges, 0..) |a, j| {
            const b = edges[(j + 1) % edges.len];
            try checkFpModes(T, &m, &ref, pc, a, b);
        }
    }
}

fn checkFpModes(comptime T: type, m: *Machine, ref: *Machine, pc: u64, a: T, b: T) !void {
    const lanes = 128 / @bitSizeOf(T);
    var n = [_]T{a} ** lanes;
    n[1] = b;
    for ([_]u32{ 0, 1 << 24, 1 << 25, 3 << 24, 3 << 22 }) |fc| {
        for ([_]u32{ 0, 16 }) |fs| {
            m.regs.pc = pc;
            m.regs.fpcr = fc;
            m.regs.fpsr = fs;
            m.regs.v[0] = ~@as(u128, 0);
            m.regs.v[1] = @bitCast(n);
            m.regs.v[2] = @bitCast([_]T{b} ** lanes);
            ref.regs = m.regs;
            try expectEv(ref, mach.EV_SYSCALL, ref.runRef(8));
            try expectEv(m, mach.EV_SYSCALL, m.run(8));
            try t.expectEqual(ref.regs.v[0], m.regs.v[0]);
            try t.expectEqual(ref.regs.fpsr, m.regs.fpsr);
        }
    }
}

const edgeS = [_]u32{ 0, 0x7f800000, 0xff800000, 0x80000000, 0, 1, 0x007fffff, 0x00800000, 0x7f7fffff, 0x7fc00001, 0x7f800001, 0x3fc00000, 0x40000000 };
const edgeD = [_]u64{ 0, 0x7ff0000000000000, 0xfff0000000000000, 0x8000000000000000, 0, 1, 0x000fffffffffffff, 0x0010000000000000, 0x7fefffffffffffff, 0x7ff8000000000001, 0x7ff0000000000001, 0x3ff8000000000000, 0x4000000000000000 };

test "a64 tier: scalar pairwise FP results and status" {
    try checkFpWords(u32, &.{ 0x7e30d820, 0x7e30c820, 0x7eb0c820, 0x7e30f820, 0x7eb0f820 }, &edgeS);
    try checkFpWords(u64, &.{ 0x7e70d820, 0x7e70c820, 0x7ef0c820, 0x7e70f820, 0x7ef0f820 }, &edgeD);
}

test "a64 tier: FMULX including zero times infinity results and status" {
    try checkFpWords(u32, &.{ 0x5e22dc20, 0xe22dc20, 0x4e22dc20, 0x7f829020, 0x2f829020, 0x6f829020 }, &edgeS);
    try checkFpWords(u64, &.{ 0x5e62dc20, 0x4e62dc20, 0x7fc29020, 0x6fc29020 }, &edgeD);
}

test "a64 tier: FRECPS and FRSQRTS results and status" {
    try checkFpWords(u32, &.{ 0x5e22fc20, 0xe22fc20, 0x4e22fc20, 0x5ea2fc20, 0xea2fc20, 0x4ea2fc20 }, &edgeS);
    try checkFpWords(u64, &.{ 0x5e62fc20, 0x4e62fc20, 0x5ee2fc20, 0x4ee2fc20 }, &edgeD);
}

test "a64 tier: decoded pairs keep the second load's address, fault PC and retirement count" {
    if (!options.pairs or options.a64_ref) return error.SkipZigTest;
    const plan = @import("plan.zig");
    var m = try Machine.init(t.allocator);
    defer m.deinit();
    const pc = 0x100000;
    const data = 0x200000;
    m.code(pc, &.{ A.ldrx(0, 1, 0), A.ldrx(2, 0, 0), A.addi(2, 2, 1), A.svc });
    m.mapData(data, 1);
    std.mem.writeInt(u64, m.at(data)[0..8], data + 4096, .little);
    m.regs.x[1] = data;
    m.regs.x[2] = 8;
    const b = try m.cpu.lookupIn(tier.Blocks, pc);
    const os = m.cpu.opArena(ops.Op)[m.cpu.opIndex(b.op)..][0..b.n];
    try t.expect(@intFromEnum(os[0].h) >= plan.kinds);
    try t.expect(@intFromEnum(os[1].h) >= plan.kinds);
    if (jc.enabled) b.jx.st = jc.never;
    try expectEv(&m, mach.EV_FAULT, m.run(12));
    try t.expectEqual(@as(u64, pc + 4), m.regs.pc);
    try t.expectEqual(@as(u64, 1), m.cpu.icount);
    try t.expectEqual(@as(u64, data + 4096), m.cpu.ev.addr);
    try t.expectEqual(@as(u64, data + 4096), m.regs.x[0]);
    try t.expectEqual(@as(u64, 8), m.regs.x[2]);
    m.mapData(data + 4096, 1);
    std.mem.writeInt(u64, m.at(data + 4096)[0..8], 41, .little);
    try expectEv(&m, mach.EV_SYSCALL, m.run(12));
    try t.expectEqual(@as(u64, 42), m.regs.x[2]);
    try t.expectEqual(@as(u64, 4), m.cpu.icount);
}

test "a64 tier: decoded pairs leave the rest of a self-modified block to the next lookup" {
    if (!options.pairs or options.a64_ref) return error.SkipZigTest;
    var m = try Machine.init(t.allocator);
    defer m.deinit();
    const pc = 0x110000;
    const frame = m.frame();
    m.map(pc, frame, R | W | X);
    const block = [_]u32{ A.strx(0, 2, 0), A.ldrx(3, 1, 0), A.nop, A.svc };
    @memcpy(m.at(pc)[0..16], std.mem.sliceAsBytes(&block));
    m.regs.pc = pc;
    m.regs.x[0] = @as(u64, A.movz(3, 42, 0)) | (@as(u64, A.svc) << 32);
    m.regs.x[1] = 0;
    m.regs.x[2] = pc + 4;
    const b = try m.cpu.lookupIn(tier.Blocks, pc);
    const o = m.cpu.opArena(ops.Op)[m.cpu.opIndex(b.op)];
    try t.expect(@intFromEnum(o.h) >= @import("plan.zig").kinds);
    if (jc.enabled) b.jx.st = jc.never;
    try expectEv(&m, mach.EV_SYSCALL, m.run(10));
    try t.expectEqual(@as(u64, 42), m.regs.x[3]);
    try t.expectEqual(@as(u64, 3), m.cpu.icount);
}

test "a64 tier: decoded comparisons agree with reference on flags, exits and instruction budgets" {
    if (!options.pairs or options.a64_ref) return error.SkipZigTest;
    var m = try Machine.init(t.allocator);
    defer m.deinit();
    var ref = try Machine.init(t.allocator);
    defer ref.deinit();
    const pc = 0x100000;
    const values = [_]u64{ 0, 1, 7, 0x7fff_ffff, 0x8000_0000, 0xffff_ffff, 0x7fff_ffff_ffff_ffff, 0x8000_0000_0000_0000, 0xffff_ffff_ffff_ffff };
    for ([_]u32{ A.subsi(31, 0, 7), 0x7100_1c1f, 0xeb02_001f, 0x6b02_001f }) |compare| {
        for (0..16) |condition| {
            const words = [_]u32{ compare, A.bcond(@intCast(condition), 2), A.addi(3, 3, 1), A.svc };
            m.code(pc, &words);
            ref.code(pc, &words);
            const block = try m.cpu.lookupIn(tier.Blocks, pc);
            if (jc.enabled) block.jx.st = jc.never;
            for (values) |value| {
                for (values) |rhs| {
                    for (1..6) |budget| {
                        for ([_]*Machine{ &m, &ref }) |cpu| {
                            cpu.regs = .{};
                            cpu.regs.pc = pc;
                            cpu.regs.x[0] = value;
                            cpu.regs.x[2] = rhs;
                            cpu.cpu.icount = 0;
                        }
                        try t.expectEqual(ref.runRef(budget), m.run(budget));
                        try t.expectEqual(ref.cpu.icount, m.cpu.icount);
                        try t.expectEqualSlices(u8, std.mem.asBytes(&ref.regs), std.mem.asBytes(&m.regs));
                    }
                }
            }
        }
    }
}

test "a64 tier: decoded pair plans expand losslessly for the compiler" {
    const plan = @import("plan.zig");
    for (plan.pairs) |pair| {
        var items = [_]ops.Op{ .{ .h = pair[0], .a = 2, .imm = 8 }, .{ .h = pair[1], .b = 2, .imm = 19 }, .{ .h = .goto, .imm = 4 } };
        const before = items;
        plan.plan(&items);
        try t.expect(@intFromEnum(items[0].h) >= plan.kinds);
        try t.expectEqual(ops.H.goto, items[2].h);
        plan.expand(&items);
        try t.expectEqualSlices(u8, std.mem.asBytes(&before), std.mem.asBytes(&items));
        plan.expand(&items);
        try t.expectEqualSlices(u8, std.mem.asBytes(&before), std.mem.asBytes(&items));
    }
}

test "a64 tier: decoded three-slot exits preserve budgets and survive JIT promotion" {
    if (!options.pairs or options.a64_ref) return error.SkipZigTest;
    const plan = @import("plan.zig");
    var m = try Machine.init(t.allocator);
    defer m.deinit();
    var ref = try Machine.init(t.allocator);
    defer ref.deinit();
    const pc = 0x100000;
    const words = [_]u32{ A.addi(2, 2, 1), A.subsi(31, 2, 7), A.bcond(0, 2), A.addi(4, 4, 1), A.svc };
    m.code(pc, &words);
    ref.code(pc, &words);
    const b = try m.cpu.lookupIn(tier.Blocks, pc);
    const first = m.cpu.opArena(ops.Op)[m.cpu.opIndex(b.op)..][0..b.n];
    try t.expect(@intFromEnum(first[0].h) >= plan.kinds);
    try t.expectEqual(@as(u8, plan.cmp_i), @intFromEnum(first[1].h));
    for ([_]bool{ false, true }) |promote| {
        if (promote and !jc.enabled) break;
        if (jc.enabled) b.jx.st = if (promote) 1 else jc.never;
        for ([_]u64{ 6, 7 }) |value| {
            for (1..7) |budget| {
                for ([_]*Machine{ &m, &ref }) |cpu| {
                    cpu.regs = .{};
                    cpu.regs.pc = pc;
                    cpu.regs.x[2] = value;
                    cpu.cpu.icount = 0;
                }
                try t.expectEqual(ref.runRef(budget), m.run(budget));
                try t.expectEqual(ref.cpu.icount, m.cpu.icount);
                try t.expectEqualSlices(u8, std.mem.asBytes(&ref.regs), std.mem.asBytes(&m.regs));
            }
        }
        if (jc.enabled and promote) {
            try t.expect(b.jx.st >= jc.compiled);
            // The promoted copy now alternates between the grouped
            // interpreter view and the original compiler view.
            const emit = @import("jit/emit.zig");
            const stored = m.cpu.opArena(ops.Op)[m.cpu.opIndex(b.op)..][0..b.n];
            const before = stored[0..3].*;
            if (!kwemu.stats_on) {
                try t.expect(b.layout.planned);
                try t.expect(@intFromEnum(stored[0].h) >= plan.kinds);
                try t.expectEqual(@as(u8, plan.cmp_i), @intFromEnum(stored[1].h));
            }
            const promoted = emit.ops(m.cpu, b);
            try t.expectEqual(ops.H.add_i, promoted[0].h);
            try t.expectEqual(ops.H.adds_i, promoted[1].h);
            try t.expectEqual(ops.H.bcond_x, promoted[2].h);
            emit.restoreGroups(m.cpu);
            try t.expectEqualSlices(u8, std.mem.asBytes(&before), std.mem.asBytes(stored[0..3]));
        }
    }
}

test "a64 tier: decoded cross-CPU page log invalidates all aliases and keeps unrelated code hot" {
    if (!tier.multi_cpu or options.a64_ref) return error.SkipZigTest;
    var m = try Machine.init(t.allocator);
    defer m.deinit();
    const peer = try m.newCpu();
    defer m.freeCpu(peer);
    const pa = m.frame();
    const first = 0x10000;
    const second = 0x24000;
    const source = 0x32000;
    const keep = 0x45000;
    m.map(first, pa, R | X);
    m.map(second, pa, R | X);
    m.map(source, pa, R | W);
    m.code(keep, &.{ A.nop, A.svc });
    peer.flushAll();
    const program = [_]u32{ A.addi(2, 2, 1), A.svc };
    @memcpy(m.at(source)[0..8], std.mem.sliceAsBytes(&program));
    for ([_]u64{ first, second, keep }) |pc| {
        m.regs.pc = pc;
        try expectEv(&m, mach.EV_SYSCALL, m.run(20));
    }
    const before = m.cpu.execGenOf(keep);
    try t.expect(before != 0);
    std.mem.writeInt(u32, m.at(source)[0..4], A.addi(2, 2, 7), .little);
    for (0..5) |i| tier.icIvau(peer, source + i * 64);
    for ([_]u64{ first, second }) |pc| {
        m.regs.pc = pc;
        try expectEv(&m, mach.EV_SYSCALL, m.run(20));
    }
    try t.expectEqual(@as(u64, 16), m.regs.x[2]);
    try t.expectEqual(before, m.cpu.execGenOf(keep));
    // Lost history or a missing translation must force full retirement.
    for (0..65) |_| tier.icIvau(peer, source);
    m.regs.pc = keep;
    try expectEv(&m, mach.EV_SYSCALL, m.run(20));
    const after = m.cpu.execGenOf(keep);
    try t.expect(after != before);
    tier.icIvau(peer, 0x60000);
    m.regs.pc = keep;
    try expectEv(&m, mach.EV_SYSCALL, m.run(20));
    try t.expect(after != m.cpu.execGenOf(keep));
}

test "a64 tier: decoded page log covers a full ring from two CPUs and a gap in the middle" {
    if (!tier.multi_cpu or options.a64_ref) return error.SkipZigTest;
    var m = try Machine.init(t.allocator);
    defer m.deinit();
    const a = try m.newCpu();
    defer m.freeCpu(a);
    const b = try m.newCpu();
    defer m.freeCpu(b);
    const first = 0x10000;
    const second = 0x28000;
    const keep = 0x35000;
    const unmapped = 0x71000;
    for ([_]u64{ first, second, keep }) |pc| m.code(pc, &.{ A.addi(2, 2, 1), A.svc });
    a.flushAll();
    b.flushAll();
    for ([_]u64{ first, second, keep }) |pc| {
        m.regs.pc = pc;
        try expectEv(&m, mach.EV_SYSCALL, m.run(20));
    }
    const before = m.cpu.execGenOf(keep);
    try t.expect(before != 0);
    // The first and last records must both be consumed, even across wrap.
    std.mem.writeInt(u32, m.at(first)[0..4], A.addi(2, 2, 7), .little);
    std.mem.writeInt(u32, m.at(second)[0..4], A.addi(2, 2, 11), .little);
    for (0..63) |i| tier.icIvau(a, first + i * 64);
    tier.icIvau(b, second);
    for ([_]u64{ first, second }) |pc| {
        m.regs.pc = pc;
        try expectEv(&m, mach.EV_SYSCALL, m.run(20));
    }
    try t.expectEqual(@as(u64, 21), m.regs.x[2]);
    try t.expectEqual(before, m.cpu.execGenOf(keep));
    // A missing ticket leaves an older word in the same slot. Never
    // reuse its page number or ignore the gap between valid records.
    tier.icIvau(a, first);
    tier.icIvau(b, unmapped);
    tier.icIvau(a, second);
    m.regs.pc = keep;
    try expectEv(&m, mach.EV_SYSCALL, m.run(20));
    try t.expect(before != m.cpu.execGenOf(keep));
}

test "a64 tier: decoded instruction translations survive separate sets and clear both ways on a switch" {
    if (options.a64_ref) return error.SkipZigTest;
    var m = try Machine.init(t.allocator);
    defer m.deinit();
    if (jc.enabled) m.cpu.priv.jit.threshold = jc.never;
    // Address zero must not hit a zero-initialized tag.
    m.regs.pc = 0;
    try expectEv(&m, mach.EV_FAULT, m.run(12));
    // Three addresses collided in the old set. The last two test bit 63
    // of the last word in the set bitmap, in both ways.
    const sites = [_]u64{ 0, 0x100000, 0x200000, 0x3ff000, 0x7ff000, 0x40000, 0x3f000 };
    for (sites) |pc| m.code(pc, &.{ A.nop, A.svc });
    for (sites) |pc| {
        m.regs.pc = pc;
        try expectEv(&m, mach.EV_SYSCALL, m.run(12));
    }
    for (sites) |pc| try t.expect(m.cpu.execGenOf(pc) != 0);
    m.cpu.flushRange(0x3ff000, 0x400000);
    try t.expectEqual(@as(u64, 0), m.cpu.execGenOf(0x3ff000));
    try t.expect(m.cpu.execGenOf(0x7ff000) != 0);
    for (0..2) |_| {
        kwemu.setPgd(m.cpu, m.root);
        for (sites) |pc| try t.expectEqual(@as(u64, 0), m.cpu.execGenOf(pc));
        for (sites) |pc| {
            m.regs.pc = pc;
            try expectEv(&m, mach.EV_SYSCALL, m.run(12));
        }
    }
}

test "a64 tier: decoded window retires only overlapping spans and revalidates the suffix" {
    if (!kwemu.predecode) return;
    var m = try Machine.init(t.allocator);
    defer m.deinit();
    m.cpu.priv.nursery = 260;
    m.cpu.resetCache();
    const pc = 0x100000;
    const words = [_]u32{A.svc} ** 160;
    m.code(pc, &words);
    // SVC, the synthetic goto and the raw word use three slots. Block 61 needs
    // space for the decoder's maximum output, causing the first wrap.
    const oldest = try m.cpu.lookupIn(tier.Blocks, pc);
    for (1..59) |i| _ = try m.cpu.lookupIn(tier.Blocks, pc + 4 * i);
    const last = pc + 4 * 59;
    const newest = try m.cpu.lookupIn(tier.Blocks, last);
    const original_gen = newest.tgen;
    try t.expectEqual(@as(u64, 180), m.cpu.priv.ops_used);
    _ = try m.cpu.lookupIn(tier.Blocks, pc + 4 * 60);
    try t.expectEqual(kwemu.op_gone, oldest.op);
    try t.expectEqual(@as(u32, 177), newest.op);
    try t.expectEqual(original_gen, newest.tgen);
    try t.expectEqual(newest, try m.cpu.lookupIn(tier.Blocks, last));
    try t.expectEqual(@as(u64, 3), m.cpu.priv.ops_used);
    // A remap/change in the retained suffix is never a trusted hit.
    std.mem.writeInt(u32, m.at(last)[0..4], A.addi(0, 0, 9), .little);
    m.cpu.flushRange(pc, pc + 4096);
    m.regs.pc = last;
    m.regs.x[0] = 0;
    try expectEv(&m, mach.EV_SYSCALL, m.run(2));
    try t.expectEqual(@as(u64, 9), m.regs.x[0]);
    // Cross a full reset and recycle the address of that changed block.
    for (61..150) |i| _ = try m.cpu.lookupIn(tier.Blocks, pc + 4 * i);
    m.regs.pc = last;
    try expectEv(&m, mach.EV_SYSCALL, m.run(2));
    try t.expectEqual(@as(u64, 18), m.regs.x[0]);
}

test "a64 tier: decoded window keeps promoted copies when recycling their original slots" {
    if (!kwemu.predecode or options.a64_ref) return error.SkipZigTest;
    var m = try Machine.init(t.allocator);
    defer m.deinit();
    m.cpu.priv.nursery = 260;
    m.cpu.resetCache();
    const pc = 0x100000;
    var words = [_]u32{A.svc} ** 160;
    words[0] = A.addi(0, 0, 1);
    m.code(pc, &words);
    const b = try m.cpu.lookupIn(tier.Blocks, pc);
    b.jx.st = 1;
    m.regs.pc = pc;
    m.regs.x[0] = 0;
    try expectEv(&m, mach.EV_SYSCALL, m.run(2));
    try t.expect(b.jx.st >= jc.compiled);
    const position = b.op;
    try t.expect(position >= m.cpu.priv.nursery);
    // The first allocation record still points at this block. Clearing it
    // unconditionally on wrap would discard a live compiled entry.
    for (2..72) |i| _ = try m.cpu.lookupIn(tier.Blocks, pc + 4 * i);
    try t.expect(m.cpu.priv.window.second != 0);
    try t.expectEqual(position, b.op);
    try t.expect(b.jx.st >= jc.compiled);
    m.regs.pc = pc;
    try expectEv(&m, mach.EV_SYSCALL, m.run(2));
    try t.expectEqual(@as(u64, 2), m.regs.x[0]);
}

test "a64 tier: decoded load feeds CMP without hiding faults, aliases or narrow extensions" {
    if (!options.pairs or options.a64_ref) return error.SkipZigTest;
    const plan = @import("plan.zig");
    var m = try Machine.init(t.allocator);
    defer m.deinit();
    var ref = try Machine.init(t.allocator);
    defer ref.deinit();
    const pc = 0x100000;
    const data = 0x200000;
    for ([_]*Machine{ &m, &ref }) |cpu| cpu.mapData(data, 1);
    // LDR X0, LDR W0, LDRSW X0, LDRB W0 and LDRSB X0, all from X1.
    for ([_]u32{ A.ldrx(0, 1, 0), 0xb9400020, 0xb9800020, 0x39400020, 0x39800020 }) |load| {
        // CMP X0, #7 / W0, #7 / X0, X2 / X0, X0.
        for ([_]u32{ A.subsi(31, 0, 7), 0x71001c1f, 0xeb02001f, 0xeb00001f }) |cmp| {
            const words = [_]u32{ load, cmp, A.bcond(0, 2), A.addi(3, 3, 1), A.svc };
            m.code(pc, &words);
            ref.code(pc, &words);
            const block = try m.cpu.lookupIn(tier.Blocks, pc);
            if (jc.enabled) block.jx.st = jc.never;
            const first = m.cpu.opArena(ops.Op)[m.cpu.opIndex(block.op)];
            const tag = @intFromEnum(first.h);
            try t.expect(tag >= plan.forwarded and tag < plan.cmp_i);
            for ([_]u64{ 7, 0x80000000800000ff, 0xffffffffffffff80 }) |value| {
                for ([_]u64{ data, data + 4096 }) |addr| {
                    for (1..7) |budget| {
                        for ([_]*Machine{ &m, &ref }) |cpu| {
                            std.mem.writeInt(u64, cpu.at(data)[0..8], value, .little);
                            cpu.regs = .{};
                            cpu.regs.pc = pc;
                            cpu.regs.x[0] = 123;
                            cpu.regs.x[1] = addr;
                            cpu.regs.x[2] = value;
                            cpu.cpu.icount = 0;
                        }
                        try t.expectEqual(ref.runRef(budget), m.run(budget));
                        try t.expectEqual(ref.cpu.icount, m.cpu.icount);
                        try t.expectEqualSlices(u8, std.mem.asBytes(&ref.regs), std.mem.asBytes(&m.regs));
                        if (addr != data) try t.expectEqual(addr, m.cpu.ev.addr);
                    }
                }
            }
        }
    }
}

test "a64 tier: decoded load forwarding requires a dependency and expands to the original instructions" {
    const plan = @import("plan.zig");
    for (plan.loads) |h| {
        for ([_]ops.H{ .adds_i, .adds_rr }) |kind| {
            for ([_]u8{ 2, 3 }) |input| {
                var items = [_]ops.Op{
                    .{ .h = h, .a = 2, .b = 4, .imm = 8 },
                    .{ .h = kind, .a = ops.zr, .b = input, .c = 5, .e = 1, .g = 1 },
                    .{ .h = .bcond_x, .imm = 0x1040 },
                    .{ .h = .goto, .imm = 0x100c },
                };
                const original = items;
                plan.plan(&items);
                const tag = @intFromEnum(items[0].h);
                try t.expectEqual(input == 2, tag >= plan.forwarded and tag < plan.cmp_i);
                plan.expand(&items);
                try t.expectEqualSlices(u8, std.mem.asBytes(&original), std.mem.asBytes(&items));
            }
        }
    }
}

test "a64 tier: decoded compact trace checks folded PC, fall-through, guards and exact budgets" {
    if (!@import("../emu/path.zig").learns or options.a64_ref) return error.SkipZigTest;
    const pc = 0x100000;
    var m = try Machine.init(t.allocator);
    defer m.deinit();
    var ref = try Machine.init(t.allocator);
    defer ref.deinit();
    // A long prefix followed by an infrequently used tail. The folded
    // jump skips two words so the fall-through is not pc + k * 4.
    var code = [_]u32{A.addi(0, 0, 1)} ** 52;
    code[0] = A.b(3);
    code[41] = A.cbz(1, 10);
    code[51] = A.svc;
    m.code(pc, &code);
    ref.code(pc, &code);
    if (m.cpu.priv.jit.threshold == jc.never) return error.SkipZigTest;
    // Keep the harness's eager mode from compiling the destination
    // and pulling its predecessor into the same region on visit one.
    m.cpu.priv.jit.threshold = 500;
    const b = try m.cpu.lookupIn(tier.Blocks, pc);
    try t.expectEqual(@as(u16, 50), b.ninsn);
    for (0..14) |round| {
        if (round == 9) {
            try t.expectEqual(@as(u32, 50), b.jx.st);
            try t.expect(@import("../emu/path.zig").stable(b.jx.hits));
            try t.expectEqual(@as(usize, 40), @import("../emu/path.zig").sideIndex(b.jx.hits));
        }
        for ([_]*Machine{ &m, &ref }) |cur| {
            cur.regs.pc = pc;
            cur.regs.x[1] = @intFromBool(round >= 10);
        }
        const budget: u64 = if (round == 11) 40 else 50;
        try t.expectEqual(ref.runRef(budget), m.run(budget));
        try t.expectEqual(ref.cpu.icount, m.cpu.icount);
        try t.expectEqualSlices(u8, std.mem.asBytes(&ref.regs), std.mem.asBytes(&m.regs));
    }
    try t.expectEqual(@as(u16, 40), b.ninsn);
    try t.expectEqual(pc + 42 * 4, b.end_pc);
    try t.expect(tier.Blocks.validate(m.cpu, b, b.host, b.op));
    // The suffix is now independent. Rewriting the prefix must still
    // invalidate this entry including the last retained branch.
    std.mem.writeInt(u32, m.at(pc + 42 * 4)[0..4], A.svc, .little);
    try t.expect(tier.Blocks.validate(m.cpu, b, b.host, b.op));
    std.mem.writeInt(u32, m.at(pc + 41 * 4)[0..4], A.nop, .little);
    try t.expect(!tier.Blocks.validate(m.cpu, b, b.host, b.op));
}

test "a64 tier: decoded eviction remembers a costly branch once and rechecks changed instructions" {
    if (!kwemu.predecode or !@import("../emu/path.zig").learns or options.a64_ref) return error.SkipZigTest;
    const pc = 0x100000;
    for ([_]bool{ false, true }) |rewrite| {
        var m = try Machine.init(t.allocator);
        defer m.deinit();
        m.cpu.priv.jit.threshold = 131072;
        var code = [_]u32{A.addi(0, 0, 1)} ** 40;
        code[2] = A.cbz(1, 37);
        code[39] = A.svc;
        m.code(pc, &code);
        const block = try m.cpu.lookupIn(tier.Blocks, pc);
        try t.expectEqual(@as(u16, 40), block.ninsn);
        m.regs.pc = pc;
        m.regs.x[1] = 0;
        try expectEv(&m, mach.EV_SYSCALL, m.run(100));
        try t.expectEqual(@as(u64, 2), m.regs.x[0]);
        m.cpu.resetNursery();
        try t.expectEqual(@as(u8, 3), block.exit_hint);
        if (rewrite) {
            std.mem.writeInt(u32, m.at(pc + 8)[0..4], A.addi(0, 0, 1), .little);
            m.cpu.flushRange(pc, pc + 4096);
        }
        // Overwrite the start of the saved copy, forcing a new decode.
        _ = try m.cpu.lookupIn(tier.Blocks, pc + 39 * 4);
        const next = try m.cpu.lookupIn(tier.Blocks, pc);
        try t.expectEqual(@as(u16, if (rewrite) 40 else 3), next.ninsn);
        m.regs.pc = pc;
        m.regs.x[1] = 1;
        m.regs.x[0] = 0;
        try expectEv(&m, mach.EV_BUDGET, m.run(3));
        try t.expectEqual(@as(u64, pc + 12), m.regs.pc);
        try expectEv(&m, mach.EV_SYSCALL, m.run(100));
        try t.expectEqual(@as(u64, if (rewrite) 39 else 38), m.regs.x[0]);
        m.cpu.resetNursery();
        try t.expectEqual(@as(u8, 0), next.exit_hint);
        // The short copy starts at slot three, just past a lone SVC.
        // Consume four slots so a successful restore cannot hide a
        // stale boundary hint.
        _ = try m.cpu.lookupIn(tier.Blocks, pc + 38 * 4);
        try t.expect(m.cpu.priv.ops_used > 3);
        try t.expectEqual(@as(u16, 40), (try m.cpu.lookupIn(tier.Blocks, pc)).ninsn);
    }
}

test "a64 tier: decoded taken paths preserve both edges, fault PCs, budgets and compact entries" {
    if (!kwemu.predecode or !@import("../emu/path.zig").learns or options.a64_ref) return error.SkipZigTest;
    const pc = 0x100000;
    const branches = [_]u32{ A.cbz(1, 79), A.bcond(0, 79), 0x36000000 | (79 << 5) | 1 };
    for (branches) |inst| {
        var m = try Machine.init(t.allocator);
        defer m.deinit();
        var ref = try Machine.init(t.allocator);
        defer ref.deinit();
        if (m.cpu.priv.jit.threshold == jc.never) return error.SkipZigTest;
        m.cpu.priv.jit.threshold = 131072;
        var code = [_]u32{A.addi(0, 0, 1)} ** 96;
        code[0] = A.subsi(31, 1, 0);
        code[1] = inst;
        code[41] = A.svc;
        code[81] = A.ldrx(2, 3, 0);
        code[95] = A.svc;
        m.code(pc, &code);
        ref.code(pc, &code);
        const b = try m.cpu.lookupIn(tier.Blocks, pc);
        try t.expectEqual(@as(u16, 42), b.ninsn);
        for (0..8) |_| {
            m.regs.pc = pc;
            m.regs.x[1] = 0;
            m.regs.x[3] = pc;
            try expectEv(&m, mach.EV_SYSCALL, m.run(100));
        }
        m.cpu.resetNursery();
        try t.expectEqual(@as(u8, 128 | 2), b.exit_hint);
        _ = try m.cpu.lookupIn(tier.Blocks, pc + 41 * 4);
        const hot = try m.cpu.lookupIn(tier.Blocks, pc);
        try t.expectEqual(@as(u16, 18), hot.ninsn);
        try t.expectEqual(pc + 80 * 4, tier.pcAt(m.cpu, hot, 2));
        try t.expect(tier.Blocks.validate(m.cpu, hot, hot.host, hot.op));
        std.mem.writeInt(u32, m.at(pc + 80 * 4)[0..4], A.nop, .little);
        try t.expect(!tier.Blocks.validate(m.cpu, hot, hot.host, hot.op));
        std.mem.writeInt(u32, m.at(pc + 80 * 4)[0..4], code[80], .little);
        for (0..3) |stage| {
            if (stage == 1) hot.jx.st = 1;
            for ([_]u64{ 0, 1 }) |x1| {
                for ([_]u64{ pc, 0 }) |addr| {
                    for ([_]u64{ 1, 2, 3, 4, 17, 18, 19, 42, 100 }) |budget| {
                        for ([_]*Machine{ &m, &ref }) |cur| {
                            cur.regs = .{};
                            cur.regs.pc = pc;
                            cur.regs.x[1] = x1;
                            cur.regs.x[3] = addr;
                            cur.cpu.icount = 0;
                        }
                        try t.expectEqual(ref.runRef(budget), m.run(budget));
                        try t.expectEqual(ref.cpu.icount, m.cpu.icount);
                        try t.expectEqualSlices(u8, std.mem.asBytes(&ref.regs), std.mem.asBytes(&m.regs));
                    }
                }
            }
            if (stage == 0) try t.expect(@import("../emu/path.zig").stable(hot.jx.hits));
            if (stage == 1) {
                try t.expect(hot.jx.st >= jc.compiled);
                try t.expectEqual(@as(u16, 2), hot.ninsn);
                try t.expectEqual(pc + 80 * 4, hot.end_pc);
            }
        }
    }
}

test "a64 tier: decoded compiler pressure follows occupancy, recovers and respects host modes" {
    const path = @import("../emu/path.zig");
    if (!path.learns) return error.SkipZigTest;
    var m = try Machine.init(t.allocator);
    defer m.deinit();
    const st = &m.cpu.priv.jit;
    const saved_caps = st.caps;
    const saved_threshold = st.threshold;
    const saved_count = st.compiles;
    defer {
        @memset(&st.owner, 0);
        st.caps = saved_caps;
        st.threshold = saved_threshold;
        st.compiles = saved_count;
    }
    const normal = options.jit_threshold;
    st.caps = jc.cap_available;
    st.threshold = normal;
    st.compiles = jc.npool * 7 / 8;
    @memset(&st.owner, 1);
    @memset(st.owner[0 .. jc.npool / 8 + 1], 0);
    jc.installCost(st, 1);
    try t.expectEqual(normal, st.threshold);
    st.owner[jc.npool / 8] = 1;
    jc.installCost(st, 1);
    try t.expectEqual(normal * 2, jc.newBlock(m.cpu).st);
    @memset(st.owner[0 .. jc.npool / 4], 0);
    jc.installCost(st, 1);
    try t.expectEqual(normal * 2, st.threshold);
    st.owner[jc.npool / 4] = 0;
    jc.installCost(st, 1);
    try t.expectEqual(normal, st.threshold);
    jc.installCost(st, 2);
    try t.expectEqual(normal * 2, st.threshold);
    jc.installCost(st, 0);
    try t.expectEqual(normal * 2, st.threshold);
    st.caps |= jc.cap_eager;
    st.threshold = 1;
    jc.installCost(st, 1);
    try t.expectEqual(@as(u32, 1), st.threshold);
}

test "a64 tier: decoded fallback respects budgets, traps and FP state" {
    if (options.a64_ref) return error.SkipZigTest;
    const pc = 0x100000;
    const data = 0x200000;
    var m = try Machine.init(t.allocator);
    defer m.deinit();
    var ref = try Machine.init(t.allocator);
    defer ref.deinit();
    // STLR, LDAR, FMOV, FADD, MOVI, vector ADD, FMOV back to X5.
    const words = [_]u32{ 0xc89ffc20, 0xc8dffc22, 0x9e670040, 0x1e602801, 0x6f00e402, 0x4e228423, 0x9e660025, A.svc };
    for ([_]*Machine{ &m, &ref }) |cur| {
        cur.code(pc, &words);
        cur.mapData(data, 1);
    }
    const block = try m.cpu.lookupIn(tier.Blocks, pc);
    if (jc.enabled) block.jx.st = jc.never;
    for ([_]u64{ data, data + 1, data + 4096 }) |addr| {
        for ([_]u64{ 0x3ff0000000000000, 0x7ff0000000000001 }) |bits| {
            for (1..10) |budget| {
                for ([_]*Machine{ &m, &ref }) |cur| {
                    cur.regs = .{};
                    cur.regs.pc = pc;
                    cur.regs.x[0] = bits;
                    cur.regs.x[1] = addr;
                    cur.cpu.icount = 0;
                    @memset(cur.at(data)[0..8], 0);
                }
                try t.expectEqual(ref.runRef(budget), m.run(budget));
                try t.expectEqual(ref.cpu.icount, m.cpu.icount);
                try t.expectEqualSlices(u8, std.mem.asBytes(&ref.regs), std.mem.asBytes(&m.regs));
                try t.expectEqualSlices(u8, ref.at(data)[0..8], m.at(data)[0..8]);
            }
        }
    }
}

test "a64 tier: decoded register transfers preserve NaN payloads, XZR, lanes and flags" {
    if (options.a64_ref) return error.SkipZigTest;
    const pc = 0x100000;
    var m = try Machine.init(t.allocator);
    defer m.deinit();
    var ref = try Machine.init(t.allocator);
    defer ref.deinit();
    const words = [_]u32{ 0x6f07e7ff, 0x9e67001f, 0x9e6603e1, 0x1e27003f, 0x1e2603e2, 0x9e6703e3, 0x9e66007f, 0x1e2703ff, 0x6f00e403, 0x6f00e423, A.svc };
    for ([_]*Machine{ &m, &ref }) |cur| cur.code(pc, &words);
    const b = try m.cpu.lookupIn(tier.Blocks, pc);
    if (jc.enabled) b.jx.st = jc.never;
    for (1..words.len + 2) |budget| {
        for ([_]*Machine{ &m, &ref }) |cur| {
            cur.regs = .{};
            cur.regs.pc = pc;
            cur.regs.x[0] = 0x7ff000007f800001;
            cur.regs.sp = 0x345678;
            cur.regs.fpcr = 0x02000000;
            cur.regs.fpsr = 0x81;
            cur.cpu.icount = 0;
        }
        try t.expectEqual(ref.runRef(budget), m.run(budget));
        try t.expectEqual(ref.cpu.icount, m.cpu.icount);
        try t.expectEqualSlices(u8, std.mem.asBytes(&ref.regs), std.mem.asBytes(&m.regs));
    }
}

test "a64 tier: decoded exits refund the entire tail after complete loop passes" {
    if (options.a64_ref) return error.SkipZigTest;
    const pc = 0x10000;
    var m = try Machine.init(t.allocator);
    defer m.deinit();
    var ref = try Machine.init(t.allocator);
    defer ref.deinit();
    // Load near the page boundary. Either the third iteration faults,
    // the branch takes a side exit, or the budget runs out mid-block.
    const words = [_]u32{
        A.ldrx(2, 1, 0), A.addi(1, 1, 8), A.subsi(0, 0, 1),
        A.bcond(0, 3),   A.addi(3, 3, 1), A.b(-5),
        A.svc,
    };
    const data = 0x200000;
    for ([_]*Machine{ &m, &ref }) |cur| {
        cur.code(pc, &words);
        cur.mapData(data, 1);
        @memset(cur.at(data)[3968..4096], 17);
    }
    const block = try m.cpu.lookupIn(tier.Blocks, pc);
    if (jc.enabled) block.jx.st = jc.never;
    for ([_]u64{ 16, 128 }) |available| {
        for (0..35) |k| {
            const budget = if (k == 34) std.math.maxInt(u64) else @as(u64, k);
            for ([_]*Machine{ &m, &ref }) |cur| {
                cur.regs = .{};
                cur.regs.pc = pc;
                cur.regs.x[0] = 5;
                cur.regs.x[1] = data + 4096 - available;
                cur.cpu.icount = 0;
            }
            try t.expectEqual(ref.runRef(budget), m.run(budget));
            try t.expectEqual(ref.cpu.icount, m.cpu.icount);
            try t.expectEqual(ref.cpu.budget, m.cpu.budget);
            try t.expectEqualSlices(u8, std.mem.asBytes(&ref.regs), std.mem.asBytes(&m.regs));
        }
    }
}

test "a64 tier: decoded scalar arithmetic matches software FP across lanes, exceptions and rounding modes" {
    if (options.a64_ref) return error.SkipZigTest;
    var m = try Machine.init(t.allocator);
    defer m.deinit();
    var ref = try Machine.init(t.allocator);
    defer ref.deinit();
    inline for (.{ u32, u64 }, 0..) |T, size| {
        const edges = if (T == u32) edgeS else edgeD;
        for (0..4) |op| {
            const pc = 0x10000 + (size * 4 + op) * 4096;
            // FMUL, FDIV, FADD, FSUB S0/D0, S1/D1, S2/D2.
            const word: u32 = 0x1e22_0820 | @as(u32, @intCast(size << 22)) | @as(u32, @intCast(op << 12));
            m.code(pc, &.{ word, A.svc });
            ref.code(pc, &.{ word, A.svc });
            const block = try m.cpu.lookupIn(tier.Blocks, pc);
            if (jc.enabled) block.jx.st = jc.never;
            for (edges) |a| {
                for (edges) |b| try checkFpModes(T, &m, &ref, pc, a, b);
            }
            // Exercise ordinary and widely separated exponents as well as
            // the special values above. The seed is fixed for replay.
            var bits: u64 = 0x9aa3ce81db0a4983;
            for (0..256) |_| {
                bits = bits *% 6364136223846793005 +% 1;
                const a: T = @truncate(bits);
                bits = bits *% 6364136223846793005 +% 1;
                try checkFpModes(T, &m, &ref, pc, a, @truncate(bits));
            }
        }
    }
}

test "a64 tier: decoded active paths get bounded credit only with a raised threshold" {
    const path = @import("../emu/path.zig");
    if (!kwemu.predecode or !path.learns or kwemu.block_ways < 3) return error.SkipZigTest;
    const usual_threshold = options.jit_threshold;
    if (usual_threshold <= 4096 or usual_threshold >= jc.compiled / 4) return error.SkipZigTest;
    var m = try Machine.init(t.allocator);
    defer m.deinit();
    const pc = 0x100000;
    m.code(pc, &.{A.svc});
    const block = try m.cpu.lookupIn(tier.Blocks, pc);
    for ([_]u32{ usual_threshold, usual_threshold * 2 }) |threshold| {
        m.cpu.priv.jit.threshold = threshold;
        for ([_]u32{ 7, 8, 63 }) |count| {
            for ([_]bool{ false, true }) |live| {
                for ([_]u32{ 2, 8, 128, 512, 4096 }, [_]u32{ 1, 1, 16, 128, 1920 }) |initial, limited| {
                    var ways = [_]kwemu.Block{block.*} ** kwemu.block_ways;
                    for (&ways, 0..) |*b, i| {
                        b.pc = pc + i * 4;
                        b.jx.st = threshold - initial;
                    }
                    ways[0].jx.st = threshold - 1;
                    ways[1].jx.hits = count << 26;
                    if (!live) ways[1].op = kwemu.op_gone;
                    try t.expectEqual(@as(usize, 0), jc.victim(m.cpu, &ways, 3));
                    const aged = if (threshold > usual_threshold and live and count >= 8) limited else initial / 2;
                    try t.expectEqual(threshold - initial + aged, ways[1].jx.st);
                    try t.expectEqual(threshold - initial, ways[2].jx.st);
                }
            }
        }
    }
}

test "a64 tier: decoded vector arithmetic commits all lanes or falls back without changing any input" {
    if (options.a64_ref) return error.SkipZigTest;
    var m = try Machine.init(t.allocator);
    defer m.deinit();
    var ref = try Machine.init(t.allocator);
    defer ref.deinit();
    var program: [256]u32 = undefined;
    var used: usize = 0;
    for ([_]u32{ 0x0e22_8420, 0x2e22_8420, 0x0e22_d420, 0x0ea2_d420, 0x2e22_dc20, 0x2e22_fc20 }, 0..) |op, i| {
        for (0..if (i < 2) @as(usize, 4) else @as(usize, 2)) |size| {
            for ([_]u32{ 0, 1 << 30 }) |q| {
                for ([_]u32{ 0, 1, 2 }) |d| {
                    program[used] = op | q | @as(u32, @intCast(size << 22)) | d;
                    program[used + 1] = A.svc;
                    used += 2;
                }
            }
        }
    }
    const start = 0x10000;
    m.code(start, program[0..used]);
    ref.code(start, program[0..used]);
    const inputs = [_]u128{
        0,                                  ~@as(u128, 0),                      0x80000000000000008000000000000000,
        0x3fc0000040800000400000003f800000, 0x40000000000000003ff8000000000000, 0x400000007f800001400000003f800000,
        0x3fc0000000000001000000007f800000, 0x7ff00000000000013ff0000000000000, 0x00000000000000014000000000000000,
        0xff00fffeffff00800000000f0000ffff,
    };
    for (0..used / 2) |idx| {
        const pc = start + 8 * idx;
        const block = try m.cpu.lookupIn(tier.Blocks, pc);
        if (jc.enabled) block.jx.st = jc.never;
        for (inputs) |a| {
            for (inputs) |b| {
                for ([_]u32{ 0, c.FPCR_FZ, 1 << 22, c.FPCR_DN }) |fc| {
                    m.regs = .{};
                    m.regs.pc = pc;
                    m.regs.fpcr = fc;
                    m.regs.fpsr = c.FPSR_IXC | c.FPSR_QC;
                    m.regs.v[0] = ~@as(u128, 0);
                    m.regs.v[1] = a;
                    m.regs.v[2] = b;
                    ref.regs = m.regs;
                    ref.cpu.icount = 0;
                    m.cpu.icount = 0;
                    try t.expectEqual(ref.runRef(8), m.run(8));
                    try t.expectEqual(ref.cpu.icount, m.cpu.icount);
                    try t.expectEqualSlices(u8, std.mem.asBytes(&ref.regs), std.mem.asBytes(&m.regs));
                }
            }
        }
    }
}

test "a64 tier: decoded plan is restored once and reset on reuse" {
    if (!options.pairs or options.a64_ref or !jc.enabled) return error.SkipZigTest;
    const emit = @import("jit/emit.zig");
    const plan = @import("plan.zig");
    var m = try Machine.init(t.allocator);
    defer m.deinit();
    const pc = 0x100000;
    const words = [_]u32{ A.addi(2, 2, 1), A.addi(2, 2, 2), A.svc };
    m.code(pc, &words);
    for (0..2) |_| {
        const b = try m.cpu.lookupIn(tier.Blocks, pc);
        try t.expect(b.layout.planned);
        try t.expect(@intFromEnum(m.cpu.opArena(ops.Op)[b.op].h) >= plan.kinds);
        try t.expectEqual(ops.H.add_i, emit.ops(m.cpu, b)[0].h);
        try t.expect(!b.layout.planned);
        try t.expectEqual(ops.H.add_i, emit.ops(m.cpu, b)[1].h);
        b.pc = ~@as(u64, 0);
    }
}

test "a64 tier: decoded compiler probes and promoted tails keep independent entries" {
    if (!options.pairs or options.a64_ref or !jc.enabled or kwemu.stats_on) return error.SkipZigTest;
    const emit = @import("jit/emit.zig");
    const plan = @import("plan.zig");
    var m = try Machine.init(t.allocator);
    defer m.deinit();
    var ref = try Machine.init(t.allocator);
    defer ref.deinit();
    const pc = 0x100000;
    const words = [_]u32{ A.addi(2, 2, 1), A.addi(2, 2, 2), A.ldrx(4, 3, 0), A.ldrx(5, 3, 1), A.svc };
    for ([_]*Machine{ &m, &ref }) |cur| cur.code(pc, &words);
    const b = try m.cpu.lookupIn(tier.Blocks, pc);
    b.jx.st = jc.never;
    for (0..2) |stage| {
        if (stage == 1) m.cpu.tenure(b, emit.slots(b));
        for ([_]u64{ 0, pc, pc + 4088 }) |addr| {
            const expanded = emit.ops(m.cpu, b);
            try t.expectEqual(ops.H.add_i, expanded[0].h);
            try t.expectEqual(ops.H.ldr64_i, expanded[2].h);
            try t.expect(!b.layout.planned);
            emit.restoreGroups(m.cpu);
            try t.expect(b.layout.planned);
            for ([_]*Machine{ &m, &ref }) |cur| {
                cur.regs = .{};
                cur.regs.pc = pc;
                cur.regs.x[3] = addr;
                cur.cpu.icount = 0;
            }
            try t.expectEqual(ref.runRef(6), m.run(6));
            try t.expectEqual(ref.cpu.icount, m.cpu.icount);
            try t.expectEqualSlices(u8, std.mem.asBytes(&ref.regs), std.mem.asBytes(&m.regs));
            try t.expect(b.layout.planned);
            try t.expect(@intFromEnum(m.cpu.opArena(ops.Op)[m.cpu.opIndex(b.op)].h) >= plan.kinds);
        }
    }
}

test "a64 tier: decoded regrouping retains followed displacements and terminal boundaries" {
    const plan = @import("plan.zig");
    for ([_]ops.H{ .cbz_x, .tbz_x, .bcond_x }) |kind| {
        var items = [_]ops.Op{ .{ .h = kind, .f = 8, .g = 2 }, .{ .h = .ldr64_i }, .{ .h = .ldr64_i }, .{ .h = .goto } };
        const before = items;
        plan.restore(&items);
        try t.expectEqual(kind, items[0].h);
        try t.expectEqual(@as(u64, 524), ops.nextPc(items[0], 0));
        try t.expect(@intFromEnum(items[1].h) >= plan.kinds);
        plan.expand(&items);
        try t.expectEqualSlices(u8, std.mem.asBytes(&before), std.mem.asBytes(&items));
    }
}

test "a64 tier: decoded compiler worklist tolerates eviction and overflow" {
    if (!options.pairs or options.a64_ref or !jc.enabled or kwemu.stats_on) return error.SkipZigTest;
    const emit = @import("jit/emit.zig");
    var m = try Machine.init(t.allocator);
    defer m.deinit();
    const pc = 0x100000;
    const words = [_]u32{ A.addi(2, 2, 1), A.addi(2, 2, 2), A.svc } ** 65;
    m.code(pc, &words);
    for (0..65) |i| {
        const b = try m.cpu.lookupIn(tier.Blocks, pc + i * 12);
        try t.expectEqual(ops.H.add_i, emit.ops(m.cpu, b)[0].h);
        try t.expectEqual(ops.H.add_i, emit.ops(m.cpu, b)[0].h);
    }
    const first = try m.cpu.lookupIn(tier.Blocks, pc);
    const last = try m.cpu.lookupIn(tier.Blocks, pc + 64 * 12);
    try t.expectEqual(@as(u32, 64), m.cpu.priv.jit.n_opened);
    first.op = kwemu.op_gone;
    emit.restoreGroups(m.cpu);
    try t.expect(!first.layout.planned);
    try t.expect(!last.layout.planned);
    try t.expectEqual(@as(u32, 0), m.cpu.priv.jit.n_opened);
    m.regs.pc = last.pc;
    m.regs.x[2] = 1;
    try expectEv(&m, mach.EV_SYSCALL, m.run(4));
    try t.expectEqual(@as(u64, 4), m.regs.x[2]);
}
test "a64 tier: decoded fallback runs refund the precise failing slot" {
    if (options.a64_ref) return error.SkipZigTest;
    const pc = 0x100000;
    var m = try Machine.init(t.allocator);
    defer m.deinit();
    var ref = try Machine.init(t.allocator);
    defer ref.deinit();
    // Two vector moves before an unmapped acquire, counter read or UDF.
    for ([_]u32{ 0xc8dffc22, 0xd53be042, 0 }, 0..) |last, i| {
        const ip = pc + i * 4096;
        const words = [_]u32{ 0x6f00e402, 0x6f07e7ff, last, A.addi(2, 2, 1), A.svc };
        for ([_]*Machine{ &m, &ref }) |cur| cur.code(ip, &words);
        const b = try m.cpu.lookupIn(tier.Blocks, ip);
        if (jc.enabled) b.jx.st = jc.never;
        for (1..words.len + 2) |budget| {
            for ([_]*Machine{ &m, &ref }) |cur| {
                cur.regs = .{};
                cur.regs.pc = ip;
                cur.regs.x[1] = 0x400000;
                cur.cpu.icount = 0;
            }
            try t.expectEqual(ref.runRef(budget), m.run(budget));
            try t.expectEqual(ref.cpu.icount, m.cpu.icount);
            try t.expectEqualSlices(u8, std.mem.asBytes(&ref.regs), std.mem.asBytes(&m.regs));
        }
    }
}

test "a64 tier: decoded capacity credit is limited to compiled single-block loops" {
    const path = @import("../emu/path.zig");
    if (!path.learns or !kwemu.predecode or options.a64_ref) return error.SkipZigTest;
    for ([_]bool{ false, true }) |loop| {
        var m = try Machine.init(t.allocator);
        defer m.deinit();
        const pc = 0x100000;
        m.code(pc, &.{ A.addi(0, 0, 3), if (loop) A.b(-1) else A.svc });
        const b = try m.cpu.lookupIn(tier.Blocks, pc);
        b.jx.st = 1;
        m.regs.pc = pc;
        _ = m.run(2);
        try t.expect(b.jx.st >= jc.compiled);
        try t.expectEqual(@as(u64, 3), m.regs.x[0]);
        const st = &m.cpu.priv.jit;
        const caps = st.caps;
        const installs = st.compiles;
        const threshold = st.threshold;
        defer {
            st.caps = caps;
            st.compiles = installs;
            st.threshold = threshold;
        }
        st.caps = jc.cap_available;
        st.threshold = 131072;
        st.compiles = jc.npool - 1;
        try t.expectEqual(st.threshold, jc.afterCapacity(st, b));
        st.compiles += 1;
        const heat = jc.afterCapacity(st, b);
        try t.expectEqual(@as(u32, if (loop) 32768 else 131072), heat);
        st.caps |= jc.cap_eager;
        try t.expectEqual(st.threshold, jc.afterCapacity(st, b));
        st.caps = jc.cap_available;
        st.threshold = 1;
        try t.expectEqual(@as(u32, 1), jc.afterCapacity(st, b));
        st.threshold = 131072;
        jc.evict(m.cpu, b);
        try t.expectEqual(heat, b.jx.st);
        b.jx.hits = 0;
        b.tgen = std.math.maxInt(u64);
        b.op = kwemu.op_gone;
        Marks.put(&m, pc, 13);
        const next = try m.cpu.lookupIn(tier.Blocks, pc);
        try t.expectEqual(heat, next.jx.st);
        try t.expectEqual(@as(u32, 0), next.jx.hits);
        try t.expectEqual(@as(u64, 13), try Marks.go(&m, pc));
    }
}

test "a64 tier: decoded spans compare every word through page end and across a fold" {
    var m = try Machine.init(t.allocator);
    defer m.deinit();
    m.code(0x10000, &.{A.svc});
    for (1..65) |n| {
        const pc = 0x11000 - n * 4;
        const code = m.at(pc);
        for (0..n) |i| std.mem.writeInt(u32, code[4 * i ..][0..4], A.addi(2, 2, 1), .little);
        m.cpu.flushAll();
        const b = try m.cpu.lookupIn(tier.Blocks, pc);
        try t.expectEqual(n, @as(usize, b.layout.span));
        for (0..n) |i| {
            try t.expectEqual(@as(u64, pc + i * 4), tier.pcAt(m.cpu, b, i));
            code[4 * i] ^= 1;
            try t.expect(!tier.Blocks.validate(m.cpu, b, b.host, b.op));
            code[4 * i] ^= 1;
        }
        try t.expect(tier.Blocks.validate(m.cpu, b, b.host, b.op));
    }
    m.code(0x20000, &.{ A.addi(0, 0, 1), A.b(2), A.addi(1, 1, 1), A.addi(2, 2, 1), A.svc });
    const b = try m.cpu.lookupIn(tier.Blocks, 0x20000);
    try t.expectEqual(@as(u7, 2), b.layout.span);
    try t.expectEqual(@as(u64, 0x2000c), tier.pcAt(m.cpu, b, 2));
    m.at(0x20008)[0] ^= 1;
    try t.expect(tier.Blocks.validate(m.cpu, b, b.host, b.op));
    m.at(0x2000c)[0] ^= 1;
    try t.expect(!tier.Blocks.validate(m.cpu, b, b.host, b.op));
}

test "a64 tier: decoded dispatch preserves high budget bits and exact loop exits" {
    var m = try Machine.init(t.allocator);
    defer m.deinit();
    m.code(0x10000, &.{ 0xf100_0400, 0x54ff_ffe1, 0xd400_0001 });
    if (jc.enabled) m.cpu.priv.jit.threshold = jc.never;
    for ([_]u64{ 1, 137, 2, 1 }) |times| {
        m.regs.pc = 0x10000;
        m.regs.x[0] = times;
        const before = m.cpu.icount;
        const budget = std.math.maxInt(u64) - times;
        try expectEv(&m, mach.EV_SYSCALL, m.run(budget));
        const count = times * 2 + 1;
        try t.expectEqual(before + count, m.cpu.icount);
        try t.expectEqual(budget - count, m.cpu.budget);
        try t.expectEqual(@as(u64, 0), m.regs.x[0]);
        try t.expectEqual(@as(u64, 0x1000c), m.regs.pc);
    }
}

test "a64 tier: decoded branch destination survives XZR reads, link writes and exact budgets" {
    if (options.a64_ref) return error.SkipZigTest;
    var m = try Machine.init(t.allocator);
    defer m.deinit();
    var ref = try Machine.init(t.allocator);
    defer ref.deinit();
    const pc = 0x10000;
    // BLR x30 reads the old link and sets it to pc + 4. A self-loop thus
    // takes the second branch to a different destination. CBZ XZR must
    // still take its branch even after the PC changed.
    for ([_]*Machine{ &m, &ref }) |cur| {
        cur.code(pc, &.{
            0xd63f_03c0, // blr x30
            0xb400_005f, // cbz xzr, +8
            0xd400_0001, // svc #0
            0x9100_0400, // add x0, x0, #1
            0xd400_0001, // svc #0
        });
    }
    if (jc.enabled) m.cpu.priv.jit.threshold = jc.never;
    for ([_]u64{ pc, pc + 4, pc + 8, 0xab00_0000_0001_000c, pc + 1, 0 }) |dest| {
        for (0..8) |budget| {
            for ([_]*Machine{ &m, &ref }) |cur| {
                cur.regs = .{};
                cur.regs.pc = pc;
                cur.regs.x[30] = dest;
                cur.cpu.icount = 0;
            }
            try t.expectEqual(ref.runRef(budget), m.run(budget));
            try t.expectEqual(ref.cpu.icount, m.cpu.icount);
            try t.expectEqual(ref.cpu.budget, m.cpu.budget);
            try t.expectEqualSlices(u8, std.mem.asBytes(&ref.regs), std.mem.asBytes(&m.regs));
        }
    }
}

test "a64 tier: decoded entry follows a counter read on a partial block" {
    if (options.a64_ref) return error.SkipZigTest;
    const pc = 0x10000;
    var m = try Machine.init(t.allocator);
    defer m.deinit();
    var ref = try Machine.init(t.allocator);
    defer ref.deinit();
    const words = [_]u32{ 0xd53be042, A.addi(2, 2, 1), A.addi(3, 2, 2), A.svc };
    for ([_]*Machine{ &m, &ref }) |cur| cur.code(pc, &words);
    const b = try m.cpu.lookupIn(tier.Blocks, pc);
    try t.expect(b.ninsn > 2);
    if (jc.enabled) m.cpu.priv.jit.threshold = jc.never;
    for (1..words.len + 2) |budget| {
        for ([_]*Machine{ &m, &ref }) |cur| {
            cur.regs = .{};
            cur.regs.pc = pc;
            cur.cpu.icount = 101;
        }
        try t.expectEqual(ref.runRef(budget), m.run(budget));
        try t.expectEqual(ref.cpu.icount, m.cpu.icount);
        try t.expectEqual(ref.cpu.budget, m.cpu.budget);
        try t.expectEqualSlices(u8, std.mem.asBytes(&ref.regs), std.mem.asBytes(&m.regs));
    }
}

test "a64 tier: decoded comparison chains keep flags and exact charge across page branches" {
    if (options.a64_ref) return error.SkipZigTest;
    var m = try Machine.init(t.allocator);
    defer m.deinit();
    var ref = try Machine.init(t.allocator);
    defer ref.deinit();
    if (jc.enabled) m.cpu.priv.jit.threshold = jc.never;
    const dest = 0x30000;
    for ([_]*Machine{ &m, &ref }) |cur| {
        cur.code(dest, &.{
            A.cbz(31, 2), // XZR after crossing a block boundary
            A.svc,
            A.strw(0, 2, 0),
            A.strw(1, 2, 1), // may fault after the first store
            A.svc,
        });
        cur.mapData(0x40000, 1);
    }
    for (0..16) |cnd| {
        const pc = 0x10000 + cnd * 4096;
        const cond: u32 = @intCast(cnd);
        for ([_]*Machine{ &m, &ref }) |cur| {
            cur.code(pc, &.{
                A.subsi(31, 0, 1), A.bcond(cond, 5),
                A.subsi(31, 0, 2), A.bcond(cond, 3),
                0x6b01_001f, // cmp w0, w1
                A.bcond(cond, 2),
                A.addi(4, 4, 1),
                0xd61f_0060, // br x3
            });
        }
        for ([_]u64{ 0, 1, 2, 3, 0x8000_0000, 0x8000_0000_0000_0000, std.math.maxInt(u64) }) |value| {
            for (0..16) |budget| {
                for ([_]*Machine{ &m, &ref }) |cur| {
                    cur.regs = .{};
                    cur.regs.pc = pc;
                    cur.regs.x[0] = value;
                    cur.regs.x[1] = 1;
                    cur.regs.x[2] = if (budget & 1 == 0) 0x40ffc else 0x40ff8;
                    cur.regs.x[3] = dest;
                    cur.cpu.icount = 97;
                    @memset(cur.at(0x40ff8)[0..8], 0xaa);
                }
                const expected = ref.runRef(budget);
                try t.expectEqual(expected, m.run(budget));
                if (expected == mach.EV_FAULT) try t.expectEqual(ref.cpu.ev.addr, m.cpu.ev.addr);
                try t.expectEqual(ref.cpu.icount, m.cpu.icount);
                try t.expectEqual(ref.cpu.budget, m.cpu.budget);
                try t.expectEqualSlices(u8, std.mem.asBytes(&ref.regs), std.mem.asBytes(&m.regs));
                try t.expectEqualSlices(u8, ref.at(0x40ff8)[0..8], m.at(0x40ff8)[0..8]);
            }
        }
    }
}

test "a64 tier: decoded logical and arithmetic inputs keep width and sign through word loads" {
    if (options.a64_ref) return error.SkipZigTest;
    var m = try Machine.init(t.allocator);
    defer m.deinit();
    var ref = try Machine.init(t.allocator);
    defer ref.deinit();
    if (jc.enabled) m.cpu.priv.jit.threshold = jc.never;
    const pc = 0x10000;
    const data = 0x40000;
    for ([_]*Machine{ &m, &ref }) |cur| {
        cur.mapData(data, 1);
        cur.code(pc, &.{
            0xb940_0003, // ldr w3, [x0]
            0xb980_0004, // ldrsw x4, [x0]
            0xb880_4405, // ldrsw x5, [x0], #4
            0xb8a2_6806, // ldrsw x6, [x0, x2]
            0x8a01_0067, // and x7, x3, x1
            0xaa01_0088, // orr x8, x4, x1
            0xca01_00a9, // eor x9, x5, x1
            0x0a21_08ca, // bic w10, w6, w1, lsl #2
            0x2ae1_1c6b, // orn w11, w3, w1, ror #7
            0xca61_3c8c, // eon x12, x4, x1, lsr #15
            0x9240_1c2d, // and x13, x1, #255
            0x3200_1c2e, // orr w14, w1, #255
            0xd240_1c2f, // eor x15, x1, #255
            0x8b01_0070, // add x16, x3, x1
            0x4b01_0091, // sub w17, w4, w1
            0x0b41_1052, // add w18, w2, w1, lsr #4
            0xcb81_10b3, // sub x19, x5, x1, asr #4
            A.svc,
        });
    }
    const inputs = [_]u64{ 0, 1, 0xffff_ffff, 0x8000_0000, 0x8000_0000_7fff_ffff, std.math.maxInt(u64) };
    for (inputs) |mem| {
        for (inputs) |arg| {
            for (0..20) |budget| {
                for ([_]*Machine{ &m, &ref }) |cur| {
                    cur.regs = .{};
                    cur.regs.pc = pc;
                    cur.regs.x[0] = data;
                    cur.regs.x[1] = arg;
                    cur.cpu.icount = 0;
                    std.mem.writeInt(u64, cur.at(data)[0..8], mem, .little);
                }
                try t.expectEqual(ref.runRef(budget), m.run(budget));
                try t.expectEqual(ref.cpu.icount, m.cpu.icount);
                try t.expectEqual(ref.cpu.budget, m.cpu.budget);
                try t.expectEqualSlices(u8, std.mem.asBytes(&ref.regs), std.mem.asBytes(&m.regs));
            }
        }
    }
}

test "a64 tier: decoded equality exits retain the visible flags at each possible budget" {
    if (!options.pairs or options.a64_ref) return error.SkipZigTest;
    const plan = @import("plan.zig");
    var m = try Machine.init(t.allocator);
    defer m.deinit();
    var ref = try Machine.init(t.allocator);
    defer ref.deinit();
    if (jc.enabled) m.cpu.priv.jit.threshold = jc.never;
    const pc = 0x10000;
    const code = [_]u32{
        0x7100_041f, A.bcond(0, 8), // cmp w0, #1
        0x6b01_001f, A.bcond(0, 6), // cmp w0, w1
        0xeb02_001f, A.bcond(0, 4), // cmp x0, x2
        0xf100_0c3f,     A.bcond(1, 2), // cmp x1, #3
        A.addi(5, 5, 1),
        0xd53b_4206, // mrs x6, nzcv
        A.svc,
    };
    for ([_]*Machine{ &m, &ref }) |cur| cur.code(pc, &code);
    const b = try m.cpu.lookupIn(tier.Blocks, pc);
    const slots = m.cpu.opArena(ops.Op)[m.cpu.opIndex(b.op)..][0..b.n];
    try t.expectEqual(@as(u8, plan.eq_i), @intFromEnum(slots[0].h));
    // A shortened plan cannot use the original proof of overwrite.
    var first = [2]ops.Op{ slots[0], slots[1] };
    plan.expand(&first);
    plan.restore(&first);
    try t.expectEqual(@as(u8, plan.cmp_i), @intFromEnum(first[0].h));
    for ([_]u64{ 0, 1, 2, 3, 7, 0x1000_0001, 0x1_0000_0001, 0x1_0000_0002, std.math.maxInt(u64) }) |val| {
        for ([_]u64{ 2, 3, 0x1_0000_0002 }) |rhs| {
            for (0..code.len + 2) |budget| {
                for ([_]*Machine{ &m, &ref }) |cur| {
                    cur.regs = .{};
                    cur.regs.pc = pc;
                    cur.regs.x[0] = val;
                    cur.regs.x[1] = rhs;
                    cur.regs.x[2] = 7;
                    cur.regs.nzcv = 0xb000_0000;
                    cur.cpu.icount = 19;
                }
                try t.expectEqual(ref.runRef(budget), m.run(budget));
                try t.expectEqual(ref.cpu.icount, m.cpu.icount);
                try t.expectEqual(ref.cpu.budget, m.cpu.budget);
                try t.expectEqualSlices(u8, std.mem.asBytes(&ref.regs), std.mem.asBytes(&m.regs));
            }
        }
    }
}

test "a64 tier: decoded dispatch budget can split an overlap without hiding a branch" {
    const plan = @import("plan.zig");
    // LDR/CBZ and LDR/LDR are primary. MOV/LDR is in the extended set.
    var seq = [_]ops.Op{ .{ .h = .mov }, .{ .h = .ldr64_i }, .{ .h = .ldr64_i }, .{ .h = .cbz_x }, .{ .h = .goto } };
    const original = seq;
    plan.plan(&seq);
    try t.expectEqual(options.full_pairs, @intFromEnum(seq[0].h) >= plan.kinds);
    try t.expect(@intFromEnum(seq[1].h) >= plan.kinds);
    try t.expect(@intFromEnum(seq[2].h) >= plan.kinds);
    try t.expectEqual(ops.H.cbz_x, seq[3].h);
    plan.expand(&seq);
    try t.expectEqualSlices(u8, std.mem.asBytes(&original), std.mem.asBytes(&seq));
}

test "a64 tier: decoded overlapping flag, load and loop pairs preserve budgets and faults" {
    if (!options.pairs or options.a64_ref) return error.SkipZigTest;
    const plan = @import("plan.zig");
    var m = try Machine.init(t.allocator);
    defer m.deinit();
    var ref = try Machine.init(t.allocator);
    defer ref.deinit();
    if (jc.enabled) m.cpu.priv.jit.threshold = jc.never;
    const data = 0x40000;
    const unmapped = data + 4096;
    for ([_]*Machine{ &m, &ref }) |cur| {
        cur.mapData(data, 1);
        std.mem.writeInt(u64, cur.at(data)[0..8], 0x8000_0000_0000_0001, .little);
        cur.at(data + 8)[0] = 2;
    }
    for ([_]bool{ false, true }) |reg| {
        const pc: u64 = if (reg) 0x11000 else 0x10000;
        const code = [_]u32{
            0xd340_1c04, // ubfx x4, x0, #0, #8
            A.subsi(4, 4, 1),
            0xfa5f_0080, // ccmp x4, xzr, #0, eq
            A.bcond(0, 3), // skip the doubleword load and add
            A.ldrx(5, 1, 0),
            0x8b05_00a5, // add x5, x5, x5
            0x3940_0046, // ldrb w6, [x2]
            A.subsi(6, 6, 1),
            if (reg) 0xeb06_00e7 else A.subsi(7, 7, 1), // subs x7, x7, x6 or #1
            A.bcond(1, -9), // taken once, then fall through
            A.svc,
        };
        for ([_]*Machine{ &m, &ref }) |cur| cur.code(pc, &code);
        const b = try m.cpu.lookupIn(tier.Blocks, pc);
        const slots = m.cpu.opArena(ops.Op)[m.cpu.opIndex(b.op)..][0..b.n];
        const kinds = [_]ops.H{ .ubfm, .adds_i, .ccmp, .bcond_x, .ldr64_i, .add_rr, .ldr8_i, .adds_i, if (reg) .adds_rr else .adds_i, .bcond };
        try t.expect(slots.len >= kinds.len);
        for ([_]usize{ 0, 1, 4, 6, 8 }) |i| {
            // These pairs are specific to shared memory and the full plan.
            try t.expectEqual(c.smp or options.full_pairs, @intFromEnum(slots[i].h) >= plan.kinds);
            try t.expectEqual(kinds[i], plan.canonical(slots[i].h));
            try t.expectEqual(kinds[i + 1], plan.canonical(slots[i + 1].h));
        }
        // Enter at SUBS and LDR too, so both can lead their own pair.
        const Case = struct { start: u64 = 0, input: u64 = 0x102, x1: u64 = data, x2: u64 = data + 8 };
        for ([_]Case{
            .{},
            .{ .input = 0x101, .x1 = unmapped }, // skipped load must not fault
            .{ .start = 1 },
            .{ .start = 1, .input = 0x101, .x2 = unmapped },
            .{ .start = 4 },
            .{ .start = 4, .x1 = unmapped },
            .{ .x1 = unmapped }, // fault in second half of B.cond/LDR
            .{ .x2 = unmapped },
        }) |case| {
            for (0..22) |budget| {
                for ([_]*Machine{ &m, &ref }) |cur| {
                    cur.regs = .{};
                    cur.regs.pc = pc + 4 * case.start;
                    cur.regs.x[0] = case.input;
                    cur.regs.x[1] = case.x1;
                    cur.regs.x[2] = case.x2;
                    cur.regs.x[4] = if (case.start == 1) case.input & 255 else 0xcafe;
                    cur.regs.x[5] = 0xbeef;
                    cur.regs.x[6] = std.math.maxInt(u64);
                    cur.regs.x[7] = 2;
                    cur.regs.nzcv = 0xb000_0000;
                    cur.cpu.icount = 19;
                }
                const expected = ref.runRef(budget);
                try t.expectEqual(expected, m.run(budget));
                if (expected == mach.EV_FAULT) try t.expectEqual(ref.cpu.ev.addr, m.cpu.ev.addr);
                try t.expectEqual(ref.cpu.icount, m.cpu.icount);
                try t.expectEqual(ref.cpu.budget, m.cpu.budget);
                try t.expectEqualSlices(u8, std.mem.asBytes(&ref.regs), std.mem.asBytes(&m.regs));
            }
        }
    }
}
