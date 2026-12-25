//! Deleting for good, without the Trash.
const std = @import("std");
const assert = std.debug.assert;
const darwin = @import("darwin.zig");
const PathBuffer = @import("tree.zig").PathBuffer;

pub const Error = error{
    /// It is not what was to be deleted.
    Changed,
    /// Some of it belongs to someone else, or is locked.
    NotAllowed,
    InUse,
    /// Something was put into it meanwhile.
    Refilled,
    Failed,
    Stopped,
};

/// What the caller can watch and stop from another thread.
pub const Progress = struct {
    removed_count: std.atomic.Value(u64) = .init(0),
    stop: std.atomic.Value(bool) = .init(false),
};

/// Deletes what is at `path`, with everything in it. It follows no symlink and
/// enters no other volume. What cannot be deleted is left, and the rest goes.
pub fn remove(path: []const u8, device: u32, id: u64, progress: *Progress) Error!void {
    const slash = std.mem.findScalarLast(u8, path, '/').?;
    assert(slash + 1 < path.len);
    var folder_buffer: PathBuffer = undefined;
    var name_buffer: PathBuffer = undefined;
    const folder = if (slash == 0) "/" else path[0..slash];
    const folder_path = std.mem.printSentinel(&folder_buffer, "{s}", .{folder}, 0) catch {
        return error.Changed;
    };
    const name = std.mem.printSentinel(&name_buffer, "{s}", .{path[slash + 1 ..]}, 0) catch {
        return error.Changed;
    };
    const folder_fd = std.c.open(folder_path, .{ .DIRECTORY = true, .CLOEXEC = true });
    if (folder_fd < 0) return error.Changed;
    defer _ = std.c.close(folder_fd);
    // From here on the folder cannot be exchanged for another.
    if (!is_same(folder_fd, name, device, id)) return error.Changed;

    const state = darwin.removefile_state_alloc() orelse return error.Failed;
    defer _ = darwin.removefile_state_free(state);
    var removal: Removal = .{ .folder_fd = folder_fd, .progress = progress };
    const key = darwin.removefile_key;
    const settings = [_]struct { u32, *const anyopaque }{
        .{ key.error_callback, @ptrCast(&Removal.on_error) },
        .{ key.error_context, &removal },
        .{ key.status_callback, @ptrCast(&Removal.on_removed) },
        .{ key.status_context, &removal },
    };
    for (settings) |setting| {
        if (darwin.removefile_state_set(state, setting[0], setting[1]) != 0) return error.Failed;
    }
    const result = darwin.removefileat(folder_fd, name, state, darwin.removefile_recursive);
    if (progress.stop.load(.monotonic)) return error.Stopped;
    if (removal.first_error) |errno| return error_of(errno);
    if (result != 0) return error_of(darwin.errno());
    if (is_same(folder_fd, name, device, id)) return error.Failed;
}

fn is_same(folder_fd: c_int, name: [:0]const u8, device: u32, id: u64) bool {
    var stat: std.c.Stat = undefined;
    if (std.c.fstatat(folder_fd, name, &stat, std.c.AT.SYMLINK_NOFOLLOW) != 0) return false;
    return @as(u32, @bitCast(stat.dev)) == device and stat.ino == id;
}

fn error_of(errno: std.c.E) Error {
    return switch (errno) {
        .PERM, .ACCES => error.NotAllowed,
        .BUSY, .TXTBSY => error.InUse,
        .NOTEMPTY => error.Refilled,
        else => error.Failed,
    };
}

const Removal = struct {
    folder_fd: c_int,
    progress: *Progress,
    first_error: ?std.c.E = null,

    fn on_removed(_: *anyopaque, _: ?[*:0]const u8, context: *anyopaque) callconv(.c) c_int {
        const removal: *Removal = @ptrCast(@alignCast(context));
        _ = removal.progress.removed_count.fetchAdd(1, .monotonic);
        const stop = removal.progress.stop.load(.monotonic);
        return if (stop) darwin.removefile_stop else darwin.removefile_proceed;
    }

    fn on_error(
        state: *anyopaque,
        path: ?[*:0]const u8,
        context: *anyopaque,
    ) callconv(.c) c_int {
        const removal: *Removal = @ptrCast(@alignCast(context));
        var errno: c_int = 0;
        _ = darwin.removefile_state_get(state, darwin.removefile_key.errno, &errno);
        const code: std.c.E = @fromBackingInt(@intCast(errno));
        if (code == .ACCES) {
            if (path) |at| if (removal.open_up(std.mem.span(at))) return darwin.removefile_skip;
        }
        if (removal.first_error == null) removal.first_error = code;
        if (removal.progress.stop.load(.monotonic)) return darwin.removefile_stop;
        return darwin.removefile_skip;
    }

    /// Some tools, Go among them, write-protect the folders they make. The
    /// user's own can be made writable again, and then the file goes.
    fn open_up(removal: *Removal, path: []const u8) bool {
        const slash = std.mem.findScalarLast(u8, path, '/') orelse return false;
        var buffer: PathBuffer = undefined;
        const folder = std.mem.printSentinel(&buffer, "{s}", .{path[0..slash]}, 0) catch {
            return false;
        };
        const no_follow = std.c.AT.SYMLINK_NOFOLLOW;
        var inner: std.c.Stat = undefined;
        var outer: std.c.Stat = undefined;
        if (std.c.fstatat(removal.folder_fd, folder, &inner, no_follow) != 0) return false;
        if (std.c.fstat(removal.folder_fd, &outer) != 0) return false;
        // The folder that holds what is deleted is not ours to change.
        if (inner.dev == outer.dev and inner.ino == outer.ino) return false;
        const mode = inner.mode & 0o777 | 0o700;
        if (std.c.fchmodat(removal.folder_fd, folder, mode, no_follow) != 0) return false;
        const whole = std.mem.printSentinel(&buffer, "{s}", .{path}, 0) catch return false;
        if (std.c.unlinkat(removal.folder_fd, whole, 0) == 0) return true;
        return std.c.unlinkat(removal.folder_fd, whole, std.c.AT.REMOVEDIR) == 0;
    }
};

const testing = std.testing;
const Fixture = @import("fixture.zig").Fixture;

fn test_remove(fixture: *const Fixture, name: []const u8) !void {
    var buffer: PathBuffer = undefined;
    const path = fixture.path(name, &buffer);
    var stat: std.c.Stat = undefined;
    const no_follow = std.c.AT.SYMLINK_NOFOLLOW;
    try testing.expectEqual(@as(c_int, 0), std.c.fstatat(std.c.AT.FDCWD, path, &stat, no_follow));
    var progress: Progress = .{};
    try remove(path, @bitCast(stat.dev), stat.ino, &progress);
}

test "a removed folder takes nothing along that a link in it leads to" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.make_folder("doomed/deep");
    try fixture.make_folder("kept");
    try fixture.write("doomed/deep/file", 10);
    try fixture.write("kept/file", 10);
    try fixture.symlink("kept", "doomed/folder link");
    try fixture.symlink("kept/file", "doomed/deep/file link");
    try fixture.symlink("kept", "link");

    try test_remove(&fixture, "link");
    try testing.expect(!fixture.exists("link"));
    try testing.expect(fixture.exists("kept/file"));
    try test_remove(&fixture, "doomed");
    try testing.expect(!fixture.exists("doomed"));
    try testing.expect(fixture.exists("kept/file"));
}

test "something else by the same name is not removed" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.write("file", 10);
    var buffer: PathBuffer = undefined;
    var progress: Progress = .{};
    const path = fixture.path("file", &buffer);
    try testing.expectError(error.Changed, remove(path, 1, 1, &progress));
    try testing.expect(fixture.exists("file"));
}

test "write-protected folders go, and a locked file is left and told of" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.make_folder("modules/a");
    try fixture.write("modules/a/one", 10);
    try fixture.write("modules/a/two", 10);
    try fixture.change_mode("modules/a", 0o555);
    try test_remove(&fixture, "modules");
    try testing.expect(!fixture.exists("modules"));

    // What holds it is not made writable for it.
    try fixture.make_folder("around");
    try fixture.write("around/file", 10);
    try fixture.change_mode("around", 0o555);
    try testing.expectError(error.NotAllowed, test_remove(&fixture, "around/file"));
    try testing.expect(fixture.exists("around/file"));
    try fixture.change_mode("around", 0o755);

    try fixture.make_folder("half");
    try fixture.write("half/locked", 10);
    try fixture.write("half/open", 10);
    try fixture.change_flags("half/locked", darwin.file_flag.user_immutable);
    try testing.expectError(error.NotAllowed, test_remove(&fixture, "half"));
    try testing.expect(fixture.exists("half/locked"));
    try testing.expect(!fixture.exists("half/open"));
    try fixture.change_flags("half/locked", 0);
}
