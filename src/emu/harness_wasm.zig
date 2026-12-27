// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
//! wasm64 front end of the kwemu test harness (links the wasm64 libkwemu.a).
//!
//! Imports (module "env"): host_write(fd: i32, ptr, len), host_now_ns() -> f64.
//! Exports: kwh_buf(len) -> ptr (scratch for ELF image + NUL-separated argv),
//!          kwh_run(elf_len, args_len, flags) -> exit status
//!          (flags: 1 = stats, 2 = verbose, 4 = reference interpreter,
//!           8 = virtual clock).

const std = @import("std");
const kw = @import("kw_h");
const harness = @import("harness.zig");

extern "env" fn host_write(fd: i32, ptr: [*]const u8, len: usize) void;
extern "env" fn host_now_ns() f64;

pub const panic = std.debug.FullPanic(struct {
    fn f(msg: []const u8, _: ?usize) noreturn {
        host_write(2, "harness panic: ", 15);
        host_write(2, msg.ptr, msg.len);
        host_write(2, "\n", 1);
        @trap();
    }
}.f);

fn hostWrite(fd: i32, bytes: []const u8) void {
    host_write(fd, bytes.ptr, bytes.len);
}
fn nowNs() u64 {
    return @intFromFloat(@max(0, host_now_ns()));
}

var cpu_block: [kw.KW_CPU_SIZE]u8 align(8) = undefined;
var scratch: [48 << 20]u8 = undefined;
var phys: ?[]align(4096) u8 = null;
var phys_used: usize = 0; // bytes handed out by the previous run
const phys_size = 512 << 20;

export fn kwh_buf(len: usize) ?[*]u8 {
    return if (len <= scratch.len) &scratch else null;
}

var guest: ?harness.Machine = null;

export fn uno_load(elf_len: usize, args_len: usize, flags: u32) i32 {
    return load(elf_len, args_len, flags, null);
}

/// Optional NUL-separated environment after argv. Zero bytes means empty envp.
export fn uno_load_env(elf_len: usize, args_len: usize, flags: u32, env_len: usize) i32 {
    return load(elf_len, args_len, flags, env_len);
}

fn strings(bytes: []const u8, storage: [][]const u8) ?[]const []const u8 {
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, bytes, 0);
    while (it.next()) |s| {
        if (s.len == 0 and it.index == null) break;
        if (count == storage.len) return null;
        storage[count] = s;
        count += 1;
    }
    return storage[0..count];
}

fn load(elf_len: usize, args_len: usize, flags: u32, env_len: ?usize) i32 {
    if (elf_len > scratch.len or args_len > scratch.len - elf_len) return -3;
    if (env_len orelse 0 > scratch.len - elf_len - args_len) return -3;
    guest = null;
    // Fresh zeroed physical memory per run (grown once; re-zero what was used).
    if (phys) |p| @memset(p[0..phys_used], 0) else {
        const pages = phys_size / 65536;
        const old = @wasmMemoryGrow(0, pages + 1);
        if (old < 0) return -1;
        const start = std.mem.alignForward(usize, @as(usize, @intCast(old)) * 65536, 4096);
        phys = @as([*]align(4096) u8, @ptrFromInt(start))[0..phys_size];
    }
    var storage: [harness.max_args][]const u8 = undefined;
    const argv = strings(scratch[elf_len..][0..args_len], &storage) orelse return -3;
    const envp: []const []const u8 = if (env_len) |n|
        strings(scratch[elf_len + args_len ..][0..n], storage[argv.len..]) orelse return -3
    else
        &.{ "HOME=/", "PATH=/bin", "TERM=dumb" };
    var m = harness.Machine.init(.{ .write = hostWrite, .now_ns = nowNs }, .{
        .stats = flags & 1 != 0,
        .verbose = flags & 2 != 0,
        .ref = flags & 4 != 0,
        .fake_time = flags & 8 != 0,
    }, phys.?, &cpu_block);
    m.load(scratch[0..elf_len], argv, envp) catch |e| {
        hostWrite(2, @errorName(e));
        hostWrite(2, ": cannot load guest\n");
        phys_used = @intCast(m.next_frame);
        return -2;
    };
    guest = m;
    phys_used = @intCast(m.next_frame);
    return 0;
}

/// Register a path followed by its immutable payload, or stdin for an empty
/// path. Guests cannot address the scratch buffer through their page tables.
export fn uno_input(offset: usize, path_len: usize, len: usize) i32 {
    const m = if (guest) |*machine| machine else return -2;
    if (offset > scratch.len or path_len > scratch.len - offset or len > scratch.len - offset - path_len) return -3;
    const data = scratch[offset + path_len ..][0..len];
    if (path_len == 0) {
        m.files.stdin = .{ .bytes = data };
    } else if (!m.files.add(scratch[offset..][0..path_len], data)) return -3;
    return 0;
}

// A separate transfer buffer keeps debugger queries independent of guest input.
var debug_data: [4096]u8 align(8) = undefined;

export fn uno_debug_buf() [*]u8 {
    return &debug_data;
}

export fn uno_read(address: u64, length: usize) i32 {
    const m = if (guest) |*machine| machine else return -2;
    if (length > debug_data.len or !m.inspect(address, debug_data[0..length])) return -1;
    return 0;
}

/// The debugger passes little-endian 64-bit PCs in the transfer buffer.
/// Stop before retiring the matching instruction, including the initial PC.
export fn uno_until(budget: u64, count: usize) i32 {
    const m = if (guest) |*machine| machine else return -2;
    if (count > 256) return -3;
    if (count == 0) return uno_step(budget);
    const points = std.mem.bytesAsSlice(u64, debug_data[0 .. count * 8]);
    const start = m.cpu.icount;
    while (m.exit_code == null and m.cpu.icount -% start < budget) {
        if (std.mem.indexOfScalar(u64, points, m.regs.pc) != null) break;
        m.advance(1);
    }
    phys_used = @intCast(m.next_frame);
    return if (m.exit_code) |code| code else -1;
}

/// Negative status means that the guest is still running.
export fn uno_step(budget: u64) i32 {
    const m = if (guest) |*machine| machine else return -2;
    m.advance(budget);
    phys_used = @intCast(m.next_frame);
    return if (m.exit_code) |code| code else -1;
}

export fn uno_state(index: u32) u64 {
    const m = if (guest) |*machine| machine else return 0;
    return switch (index) {
        0...30 => m.regs.x[index],
        31 => m.regs.sp,
        32 => m.regs.pc,
        33 => m.cpu.icount,
        34 => m.stats.syscalls,
        35 => m.regs.nzcv,
        else => 0,
    };
}

// Keep the upstream differential runner usable with this same binary.
export fn kwh_run(elf_len: usize, args_len: usize, flags: u32) i32 {
    const result = uno_load(elf_len, args_len, flags);
    if (result != 0) return result;
    const m = &guest.?;
    const status = m.run();
    phys_used = @intCast(m.next_frame);
    return status;
}
