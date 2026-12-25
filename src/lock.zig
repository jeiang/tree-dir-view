//! macOS's own lock. It lends the holder the priority of whoever waits, so a
//! scan in the background cannot stall the window.
const std = @import("std");

pub const Lock = struct {
    inner: std.c.os_unfair_lock = .{},

    pub fn lock(self: *Lock) void {
        std.c.os_unfair_lock_lock(&self.inner);
    }

    pub fn unlock(self: *Lock) void {
        std.c.os_unfair_lock_unlock(&self.inner);
    }
};
