//! What macOS offers only through Objective-C.
const std = @import("std");
const nanoui = @import("nanoui");
const objc = nanoui.objc;
const PathBuffer = @import("tree.zig").PathBuffer;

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
