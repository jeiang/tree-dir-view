//! What macOS offers only through Objective-C.
const std = @import("std");
const nanoui = @import("nanoui");
const objc = nanoui.objc;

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
