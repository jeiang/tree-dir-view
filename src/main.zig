//! size-view: see what fills this Mac, and clean it.
const std = @import("std");
const nanoui = @import("nanoui");
const Browser = @import("browser.zig").Browser;
const Cleaner = @import("clean.zig").Cleaner;
const Deletion = @import("delete.zig").Deletion;
const Scan = @import("scan.zig").Scan;
const view_module = @import("view.zig");
const View = view_module.View;

/// Too large for the stack.
var scan: Scan = .{};
var browser: Browser = undefined;
var deletion: Deletion = undefined;
var cleaner: Cleaner = undefined;
var view: View = .{
    .scan = &scan,
    .browser = &browser,
    .deletion = &deletion,
    .cleaner = &cleaner,
};
var window: std.atomic.Value(?*nanoui.Window) = .init(null);

pub fn main(init: std.process.Init) !void {
    const app = try nanoui.App.create(init, .{ .name = "size-view" });
    defer app.destroy();
    try browser.init(&scan, redraw);
    try deletion.init(&scan, init.io);
    try cleaner.init(&scan, redraw);
    view_module.start_scan(&scan);
    const main_window = try app.newWindow(.{
        .title = "size-view",
        .width = 1180,
        .height = 760,
        .min_width = 820,
        .min_height = 480,
        .title_bar = .hidden,
        .frame_autosave = "main",
        .content = .{ .view = .init(&view, View.build) },
    });
    window.store(main_window, .release);
    try app.run();
}

/// A frame, from any thread. There is none to ask for before the window opens,
/// and then the scan has just begun, which draws them anyway.
fn redraw() void {
    const opened = window.load(.acquire) orelse return;
    opened.redrawFromAnyThread();
}

test {
    _ = @import("clean.zig");
    _ = @import("entry.zig");
    _ = @import("guard.zig");
    _ = @import("measure.zig");
    _ = @import("remove.zig");
    _ = @import("tree.zig");
}
