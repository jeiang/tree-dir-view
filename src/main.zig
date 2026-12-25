//! size-view: see what fills this Mac, and clean it.
const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;

var view: struct {
    fn build(_: *@This(), c: *ui.Context) void {
        ui.text(c, "size-view", .{ .size = 40 });
    }
} = .{};

pub fn main(init: std.process.Init) !void {
    const app = try nanoui.App.create(init, .{ .name = "size-view" });
    defer app.destroy();
    _ = try app.newWindow(.{
        .title = "size-view",
        .content = .{ .view = .init(&view, @TypeOf(view).build) },
    });
    try app.run();
}

test {
    _ = @import("entry.zig");
    _ = @import("tree.zig");
}
