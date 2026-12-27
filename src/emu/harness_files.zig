// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
//! Per-guest read-only input. All slices refer to the current Wasm instance's
//! immutable load buffer. No host paths, inherited descriptors or callbacks.

const std = @import("std");

pub const Input = struct {
    bytes: []const u8 = "",
    offset: u64 = 0,
    inode: u64 = 0,
};

const File = struct { path: []const u8, bytes: []const u8 };
pub const Files = struct {
    stdin: Input = .{},
    std_open: [3]bool = @splat(true),
    files: [64]File = undefined,
    count: usize = 0,
    handles: [32]?Input = @splat(null),

    pub fn add(fs: *Files, path: []const u8, bytes: []const u8) bool {
        if (fs.count == fs.files.len or path.len < 2 or path.len >= 4096 or path[0] != '/') return false;
        var parts = std.mem.splitScalar(u8, path[1..], '/');
        while (parts.next()) |part| {
            if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..") or
                std.mem.indexOfScalar(u8, part, 0) != null) return false;
        }
        if (fs.find(path) != null) return false;
        fs.files[fs.count] = .{ .path = path, .bytes = bytes };
        fs.count += 1;
        return true;
    }

    pub fn find(fs: *Files, path: []const u8) ?Input {
        // The only working directory is /. Never interpret ".." or follow links.
        var name = if (std.mem.startsWith(u8, path, "/")) path[1..] else path;
        while (std.mem.startsWith(u8, name, "./")) name = name[2..];
        for (fs.files[0..fs.count], 0..) |file, i| {
            if (std.mem.eql(u8, file.path[1..], name))
                return .{ .bytes = file.bytes, .inode = i + 1 };
        }
        return null;
    }

    pub fn open(fs: *Files, file: Input) ?u64 {
        for (&fs.handles, 3..) |*entry, fd| {
            if (entry.* != null) continue;
            entry.* = file;
            return fd;
        }
        return null;
    }

    pub fn lookup(fs: *Files, fd: u64) ?*Input {
        if (fd == 0 and fs.std_open[0]) return &fs.stdin;
        if (fd < 3 or fd >= 3 + fs.handles.len) return null;
        return if (fs.handles[fd - 3]) |*file| file else null;
    }

    pub fn close(fs: *Files, fd: u64) bool {
        if (fd < 3) {
            if (!fs.std_open[fd]) return false;
            fs.std_open[fd] = false;
        } else {
            if (fs.lookup(fd) == null) return false;
            fs.handles[fd - 3] = null;
        }
        return true;
    }
};
