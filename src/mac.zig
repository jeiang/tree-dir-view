//! What macOS offers only through Objective-C.
const std = @import("std");
const nanoui = @import("nanoui");
const objc = nanoui.objc;
const darwin = @import("darwin.zig");
const PathBuffer = @import("tree.zig").PathBuffer;

/// Whether macOS lets tree-dir-view read all that the user can. Without that it hides
/// parts of the disk, and asks about others one by one.
pub fn has_full_disk_access() bool {
    // Anyone may read it who has the access, and trying does not ask the user.
    const path = "/Library/Application Support/com.apple.TCC/TCC.db";
    const fd = std.c.open(path, .{ .CLOEXEC = true });
    if (fd < 0) return darwin.errno() != .PERM;
    _ = std.c.close(fd);
    return true;
}

pub fn open_access_settings() void {
    const pane = "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles";
    _ = nanoui.shell.openUrl(pane);
}

/// Where this program is.
pub fn own_path(buffer: *PathBuffer) ?[:0]const u8 {
    const pool = objc.Pool.push();
    defer pool.pop();
    const bundle = objc.msg(objc.Object, objc.class("NSBundle"), "mainBundle", .{});
    const path = objc.fromNSString(objc.msg(?objc.Object, bundle, "executablePath", .{}));
    if (path.len == 0) return null;
    return std.mem.printSentinel(buffer, "{s}", .{path}, 0) catch null;
}

/// What macOS would free by itself if an app needed the space.
pub fn purgeable_bytes() u64 {
    const pool = objc.Pool.push();
    defer pool.pop();
    const path = objc.nsString("/System/Volumes/Data");
    const url = objc.msg(objc.Object, objc.class("NSURL"), "fileURLWithPath:", .{path});
    const available = volume_figure(url, "NSURLVolumeAvailableCapacityKey");
    const with_purging = volume_figure(url, "NSURLVolumeAvailableCapacityForImportantUsageKey");
    return with_purging -| available;
}

fn volume_figure(url: objc.Object, key: []const u8) u64 {
    var value: ?objc.Object = null;
    const none: ?*?objc.Object = null;
    const args = .{ &value, objc.nsString(key), none };
    if (!objc.msg(objc.BOOL, url, "getResourceValue:forKey:error:", args)) return 0;
    return objc.msg(u64, value orelse return 0, "unsignedLongLongValue", .{});
}

pub const TrashError = error{ NotAllowed, Changed, Failed };

/// Moves what is at `path` to the Trash as Finder does, so that Put Back works.
/// A symlink goes itself, not its target. Gives its place in the Trash.
pub fn move_to_trash(path: [:0]const u8, landed: *PathBuffer) TrashError![:0]const u8 {
    const pool = objc.Pool.push();
    defer pool.pop();
    var place: ?objc.Object = null;
    var failure: ?objc.Object = null;
    const args = .{ url_of(path), &place, &failure };
    if (objc.msg(objc.BOOL, files(), "trashItemAtURL:resultingItemURL:error:", args)) {
        const text = objc.fromNSURL(place);
        return std.mem.printSentinel(landed, "{s}", .{text}, 0) catch error.Failed;
    }
    const code = objc.msg(isize, failure orelse return error.Failed, "code", .{});
    return switch (code) {
        // NSFileNoSuchFileError, NSFileReadNoSuchFileError
        4, 260 => error.Changed,
        // NSFileReadNoPermissionError, NSFileWriteNoPermissionError
        257, 513 => error.NotAllowed,
        else => error.Failed,
    };
}

/// Whether iCloud Drive or another cloud keeps it on other devices too.
pub fn is_in_cloud(path: [:0]const u8) bool {
    if (std.mem.find(u8, path, "/Library/CloudStorage/") != null) return true;
    const pool = objc.Pool.push();
    defer pool.pop();
    return objc.msg(objc.BOOL, files(), "isUbiquitousItemAtURL:", .{url_of(path)});
}

/// Frees the space of what iCloud has a copy of. It stays there and in Finder.
pub fn remove_download(path: [:0]const u8) error{NotUploaded}!void {
    const pool = objc.Pool.push();
    defer pool.pop();
    const failure: ?*?objc.Object = null;
    const args = .{ url_of(path), failure };
    if (objc.msg(objc.BOOL, files(), "evictUbiquitousItemAtURL:error:", args)) return;
    return error.NotUploaded;
}

fn files() objc.Object {
    return objc.msg(objc.Object, objc.class("NSFileManager"), "defaultManager", .{});
}

/// With the path's own bytes: a string would be changed to another spelling.
fn url_of(path: [:0]const u8) objc.Object {
    const base: ?objc.Object = null;
    const args = .{ path.ptr, objc.NO, base };
    const selector = "fileURLWithFileSystemRepresentation:isDirectory:relativeToURL:";
    return objc.msg(objc.Object, objc.class("NSURL"), selector, args);
}

/// Whether macOS knows an app by this identifier, or one that it is a part of.
pub fn knows_app(identifier: []const u8) bool {
    const pool = objc.Pool.push();
    defer pool.pop();
    return url_of_app(identifier) != null;
}

/// What the app with this identifier, or that it is a part of, is called.
pub fn app_name(identifier: []const u8, buffer: *PathBuffer) ?[]const u8 {
    const pool = objc.Pool.push();
    defer pool.pop();
    const path = objc.fromNSURL(url_of_app(identifier) orelse return null);
    const name = std.fs.path.stem(path);
    if (name.len == 0 or name.len > buffer.len) return null;
    @memcpy(buffer[0..name.len], name);
    return buffer[0..name.len];
}

/// An app's helpers, widgets and updaters add to its identifier:
/// `com.example.app.helper`.
fn url_of_app(identifier: []const u8) ?objc.Object {
    const space = objc.msg(objc.Object, objc.class("NSWorkspace"), "sharedWorkspace", .{});
    const selector = "URLForApplicationWithBundleIdentifier:";
    var name = identifier;
    while (std.mem.count(u8, name, ".") > 0) {
        const url = objc.msg(?objc.Object, space, selector, .{objc.nsString(name)});
        if (url != null) return url;
        name = name[0..std.mem.findScalarLast(u8, name, '.').?];
    }
    return null;
}

/// What runs now, to tell whether something is in use.
pub const Running = struct {
    /// Identifiers and names, a line each.
    text: [1 << 16]u8,
    size: u32,

    pub fn load(running: *Running) void {
        running.size = 0;
        const pool = objc.Pool.push();
        defer pool.pop();
        const space = objc.msg(objc.Object, objc.class("NSWorkspace"), "sharedWorkspace", .{});
        const apps = objc.msg(objc.Object, space, "runningApplications", .{});
        for (0..objc.msg(usize, apps, "count", .{})) |index| {
            const app = objc.msg(objc.Object, apps, "objectAtIndex:", .{index});
            for ([_][:0]const u8{ "bundleIdentifier", "localizedName" }) |field| {
                running.add(objc.fromNSString(objc.msg(?objc.Object, app, field, .{})));
            }
        }
        // Programs without a window are no apps to macOS.
        var pids: [1 << 13]c_int = undefined;
        const count = darwin.proc_listallpids(&pids, @sizeOf(@TypeOf(pids)));
        for (pids[0..@intCast(std.math.clamp(count, 0, pids.len))]) |pid| {
            var name: [64]u8 = undefined;
            const size = darwin.proc_name(pid, &name, name.len);
            if (size > 0) running.add(name[0..@intCast(size)]);
        }
    }

    fn add(running: *Running, name: []const u8) void {
        if (name.len == 0 or running.text.len - running.size < name.len + 1) return;
        @memcpy(running.text[running.size..][0..name.len], name);
        running.text[running.size + name.len] = '\n';
        running.size += @intCast(name.len + 1);
    }

    pub fn has(running: *const Running, name: []const u8) bool {
        var lines = std.mem.tokenizeScalar(u8, running.text[0..running.size], '\n');
        while (lines.next()) |line| if (std.ascii.eqlIgnoreCase(name, line)) return true;
        return false;
    }

    /// Whether something runs that a folder called `name` can belong to.
    pub fn has_owner_of(running: *const Running, name: []const u8) bool {
        var lines = std.mem.tokenizeScalar(u8, running.text[0..running.size], '\n');
        while (lines.next()) |line| if (is_related(name, line)) return true;
        return false;
    }

    fn is_related(owner: []const u8, name: []const u8) bool {
        if (begin_alike(owner, name)) return true;
        // `discord` is `com.hnc.Discord`.
        if (std.mem.findScalar(u8, owner, '.') != null) return false;
        var parts = std.mem.splitScalar(u8, name, '.');
        while (parts.next()) |part| if (begin_alike(owner, part)) return true;
        return false;
    }

    /// Whether one is the beginning of the other: `le-chat-desktop` and `Le Chat`,
    /// `com.example.app.helper` and `com.example.app`.
    fn begin_alike(a: []const u8, b: []const u8) bool {
        var i: usize = 0;
        var j: usize = 0;
        var same_count: u32 = 0;
        while (true) {
            while (i < a.len and !std.ascii.isAlphanumeric(a[i])) i += 1;
            while (j < b.len and !std.ascii.isAlphanumeric(b[j])) j += 1;
            if (i == a.len or j == b.len) break;
            if (std.ascii.toLower(a[i]) != std.ascii.toLower(b[j])) return false;
            i += 1;
            j += 1;
            same_count += 1;
        }
        // Shorter ones begin too many names, so they have to be the same.
        return same_count >= 4 or (same_count > 0 and i == a.len and j == b.len);
    }
};

/// Work the user waits for: until it ends macOS does not slow the app down for
/// being out of sight. The Mac may still go to sleep.
pub const Activity = struct {
    token: objc.Object,

    const user_initiated: u64 = 0x00ff_ffff;
    const no_idle_sleep: u64 = 1 << 20;

    pub fn begin(reason: []const u8) Activity {
        const pool = objc.Pool.push();
        defer pool.pop();
        const token = objc.msg(objc.Object, process(), "beginActivityWithOptions:reason:", .{
            user_initiated & ~no_idle_sleep,
            objc.nsString(reason),
        });
        return .{ .token = objc.retain(token) };
    }

    pub fn end(activity: Activity) void {
        const pool = objc.Pool.push();
        defer pool.pop();
        objc.msg(void, process(), "endActivity:", .{activity.token});
        objc.release(activity.token);
    }

    fn process() objc.Object {
        return objc.msg(objc.Object, objc.class("NSProcessInfo"), "processInfo", .{});
    }
};
