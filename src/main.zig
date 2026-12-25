//! tree-dir-view: see what fills this Mac, and clean it.
const std = @import("std");
const nanoui = @import("nanoui");
const admin = @import("admin.zig");
const Browser = @import("browser.zig").Browser;
const Cleaner = @import("clean.zig").Cleaner;
const Deletion = @import("delete.zig").Deletion;
const mac = @import("mac.zig");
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
    .needs_access = false,
};
var window: std.atomic.Value(?*nanoui.Window) = .init(null);

pub fn main(init: std.process.Init) !void {
    var arguments = init.minimal.args.iterate();
    _ = arguments.next();
    if (arguments.next()) |first| {
        if (std.mem.eql(u8, first, admin.argument)) return admin.serve(&scan, init.io);
    }
    const app = try nanoui.App.create(init, .{ .name = "tree-dir-view" });
    defer app.destroy();
    try browser.init(&scan, redraw);
    try deletion.init(&scan, init.io);
    try cleaner.init(&scan, redraw);
    view.needs_access = !mac.has_full_disk_access();
    if (!view.needs_access) view_module.start_scan(&scan);
    const main_window = try app.newWindow(.{
        .title = "tree-dir-view",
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
    _ = @import("admin.zig");
    _ = @import("clean.zig");
    _ = @import("entry.zig");
    _ = @import("guard.zig");
    _ = @import("measure.zig");
    _ = @import("remove.zig");
    _ = @import("tree.zig");
}
