//! Real files for the tests, in a temporary folder of the build's cache.
const std = @import("std");
const assert = std.debug.assert;
const io = std.testing.io;
const darwin = @import("darwin.zig");
const PathBuffer = @import("tree.zig").PathBuffer;

extern "c" fn clonefile(from: [*:0]const u8, to: [*:0]const u8, flags: c_int) c_int;

pub const Fixture = struct {
    folder: std.testing.TmpDir,
    root: PathBuffer = undefined,
    root_size: usize = 0,

    pub fn init(fixture: *Fixture) !void {
        fixture.* = .{ .folder = std.testing.tmpDir(.{}) };
        errdefer fixture.folder.cleanup();
        fixture.root_size = try fixture.folder.dir.realPath(io, &fixture.root);
    }

    pub fn deinit(fixture: *Fixture) void {
        fixture.folder.cleanup();
        fixture.* = undefined;
    }

    /// The absolute path of `name`; of the folder itself when it is empty.
    pub fn path(fixture: *const Fixture, name: []const u8, buffer: *PathBuffer) [:0]const u8 {
        const root = fixture.root[0..fixture.root_size];
        const slash = if (name.len > 0) "/" else "";
        const parts = .{ root, slash, name };
        return std.mem.printSentinel(buffer, "{s}{s}{s}", parts, 0) catch unreachable;
    }

    pub fn write(fixture: *Fixture, name: []const u8, bytes: usize) !void {
        const data = try std.testing.allocator.alloc(u8, bytes);
        defer std.testing.allocator.free(data);
        // Not all the same, or APFS may not store it.
        for (data, 0..) |*byte, i| byte.* = @truncate(i *% 251 >> 3);
        try fixture.folder.dir.writeFile(io, .{ .sub_path = name, .data = data });
    }

    pub fn make_folder(fixture: *Fixture, name: []const u8) !void {
        try fixture.folder.dir.createDirPath(io, name);
    }

    pub fn clone(fixture: *Fixture, from: []const u8, to: []const u8) !void {
        try fixture.pair(clone_quietly, from, to);
    }

    pub fn link(fixture: *Fixture, from: []const u8, to: []const u8) !void {
        try fixture.pair(std.c.link, from, to);
    }

    pub fn symlink(fixture: *Fixture, target: []const u8, name: []const u8) !void {
        try fixture.pair(std.c.symlink, target, name);
    }

    pub fn change_mode(fixture: *Fixture, name: []const u8, mode: std.c.mode_t) !void {
        var buffer: PathBuffer = undefined;
        if (std.c.chmod(fixture.path(name, &buffer), mode) != 0) return error.FixtureFailed;
    }

    pub fn change_flags(fixture: *Fixture, name: []const u8, flags: u32) !void {
        var buffer: PathBuffer = undefined;
        if (darwin.chflags(fixture.path(name, &buffer), flags) != 0) return error.FixtureFailed;
    }

    pub fn rename(fixture: *Fixture, from: []const u8, to: []const u8) !void {
        try fixture.pair(std.c.rename, from, to);
    }

    /// Whether there is anything by that name, a symlink to nowhere included.
    pub fn exists(fixture: *const Fixture, name: []const u8) bool {
        var buffer: PathBuffer = undefined;
        var target: [1]u8 = undefined;
        const place = fixture.path(name, &buffer);
        return std.c.access(place, 0) == 0 or std.c.readlink(place, &target, target.len) >= 0;
    }

    fn clone_quietly(from: [*:0]const u8, to: [*:0]const u8) callconv(.c) c_int {
        return clonefile(from, to, 0);
    }

    fn pair(
        fixture: *Fixture,
        function: *const fn ([*:0]const u8, [*:0]const u8) callconv(.c) c_int,
        from: []const u8,
        to: []const u8,
    ) !void {
        var from_buffer: PathBuffer = undefined;
        var to_buffer: PathBuffer = undefined;
        const from_path = fixture.path(from, &from_buffer);
        if (function(from_path, fixture.path(to, &to_buffer)) != 0) return error.FixtureFailed;
    }
};
