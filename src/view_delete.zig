//! The dialog before something is deleted: what it is, what that frees, and
//! what else it does.
const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const kit = nanoui.kit;
const delete = @import("delete.zig");
const Deletion = delete.Deletion;
const Problem = delete.Problem;
const Target = delete.Target;
const format = @import("format.zig");
const View = @import("view.zig").View;

const row_height: f32 = 44;
const rows_max: f32 = 6;

pub fn build(view: *View, c: *ui.Context) void {
    const deletion = view.deletion;
    var open = deletion.open;
    const dialog = kit.dialog(c, "delete", &open, .{
        .title = title(c, deletion),
        .ok = "",
        .cancel = "",
        .width = 500,
        .close_button = false,
        .overlay_closable = deletion.state != .working,
    }) orelse return;
    defer _ = dialog.end();
    if (deletion.open and !open) view.action = .close_dialog;
    targets(c, deletion);
    switch (deletion.state) {
        .asking => asking(view, c),
        .working, .done => working(view, c),
        .failed => failed(view, c),
    }
}

fn title(c: *ui.Context, deletion: *const Deletion) []const u8 {
    return switch (deletion.state) {
        .asking => if (deletion.problems_count() == deletion.targets_count)
            "This has to stay"
        else if (deletion.targets_count == 1)
            c.print("Delete “{s}”?", .{name_of(deletion, &deletion.targets[0])})
        else
            c.print("Delete {d} items?", .{deletion.targets_count}),
        .working, .done => switch (deletion.method) {
            .trash => "Moving to the Trash…",
            .delete => "Deleting…",
            .remove_download => "Removing the download…",
        },
        .failed => if (nothing_went(deletion))
            "Nothing was deleted"
        else
            "Some of it is still there",
    };
}

fn nothing_went(deletion: *const Deletion) bool {
    if (deletion.progress.removed_count.load(.monotonic) > 0) return false;
    return deletion.problems_count() == deletion.targets_count;
}

fn name_of(deletion: *const Deletion, target: *const Target) []const u8 {
    return std.fs.path.basename(deletion.path(target));
}

fn targets(c: *ui.Context, deletion: *const Deletion) void {
    const count = deletion.targets_count;
    const height = row_height * @min(@as(f32, @floatFromInt(count)), rows_max);
    const box = ui.div(c).column().wFull().h(height + 2).rounded(8).border(c.theme.border).clip();
    defer box.end();
    var list = ui.list(c, .{ .count = count, .row_height = row_height });
    defer list.end();
    while (list.next()) |index| {
        const target = &deletion.targets[index];
        const row = ui.div(c).row().wFull().h(row_height).itemsCenter().gap(10).px(12);
        defer row.end();
        {
            const words = ui.div(c).column().grow().gap(1);
            defer words.end();
            ui.text(c, name_of(deletion, target), .{ .size = 13, .truncate = .middle });
            const quiet: ui.TextStyle = .{
                .size = 11,
                .color = c.theme.muted,
                .truncate = .middle,
            };
            if (target.problem) |problem| {
                ui.text(c, explain(problem), .{ .size = 11, .color = c.theme.danger });
            } else ui.text(c, std.fs.path.dirname(deletion.path(target)) orelse "/", quiet);
        }
        var buffer: format.Buffer = undefined;
        const size = if (target.gone) "Gone" else format.size(&buffer, target.bytes);
        ui.text(c, size, .{ .size = 12, .color = c.theme.muted, .tabular = true });
    }
}

fn explain(problem: Problem) []const u8 {
    return switch (problem) {
        error.Changed => "It is no longer what the scan found there",
        error.OutOfReach => "Only an administrator can get to it",
        error.Mounted => "A disk is mounted there",
        error.Kept => "macOS or your account needs it",
        error.Nix => "Nix manages it. nix-collect-garbage cleans it up",
        error.Protected => "macOS protects it",
        error.Locked => "It is locked in Finder",
        error.NotAllowed => "It, or some of it, is locked or not yours to delete",
        error.InUse => "It is in use",
        error.Refilled => "Something was put into it meanwhile",
        error.Stopped => "Stopped",
        error.Failed => "macOS could not delete it",
        error.NotByFinder => "Finder did not delete it",
        error.FinderDenied => "tree-dir-view may not ask Finder: " ++
            "see Privacy & Security, Automation",
        error.NotUploaded => "iCloud has no copy of it yet",
    };
}

fn asking(view: *View, c: *ui.Context) void {
    const deletion = view.deletion;
    const possible = deletion.problems_count() < deletion.targets_count;
    if (possible) what_it_frees(view, c);
    const buttons = ui.div(c).row().wFull().gap(8).itemsCenter().pt(4);
    defer buttons.end();
    ui.spacer(c);
    if (kit.button(c, if (possible) "Cancel" else "Close", .{}).clicked) {
        view.action = .close_dialog;
    }
    if (!possible) return;
    if (deletion.in_cloud and deletion.totals.bytes > 0) {
        const keep = kit.button(c, "Remove Download", .{
            .tooltip = "Frees the space and keeps the file in iCloud",
        });
        if (keep.clicked) view.action = .{ .delete = .remove_download };
    }
    // What is in the Trash already can only go for good.
    const trashed = for (deletion.all()) |*target| {
        if (std.mem.find(u8, deletion.path(target), "/.Trash/") == null) break false;
    } else true;
    const now = kit.button(c, "Delete Now", .{
        .variant = if (trashed) .danger else .default,
        .tooltip = "Cannot be undone",
    });
    if (now.clicked) view.action = .{ .delete = .delete };
    if (trashed) return;
    const trash = kit.button(c, "Move to Trash", .{ .variant = .primary });
    const enter = c.shortcut(.{ .key = ui.Shortcut.enter });
    if (trash.clicked or enter) view.action = .{ .delete = .trash };
}

fn what_it_frees(view: *const View, c: *ui.Context) void {
    const deletion = view.deletion;
    const totals = &deletion.totals;
    const box = ui.div(c).column().wFull().gap(4);
    defer box.end();
    var buffer: format.Buffer = undefined;
    const freed = format.size(&buffer, totals.freed_bytes);
    const large: ui.TextStyle = .{ .size = 20, .weight = .bold, .tabular = true };
    ui.textf(c, large, "Frees {s}", .{freed});
    const quiet: ui.TextStyle = .{ .size = 12, .color = c.theme.muted, .wrap = true };
    if (!deletion.measured) {
        const count = format.count(&buffer, totals.items_count);
        return ui.textf(c, quiet, "Looking at what is in it: {s} items so far", .{count});
    }
    if (totals.freed_bytes + totals.freed_bytes / 50 < totals.bytes) {
        ui.text(c, "Links or copies elsewhere use some of the same space, and keep it.", quiet);
    }
    if (totals.cloud_bytes > 0) {
        const cloud = format.size(&buffer, totals.cloud_bytes);
        ui.textf(c, quiet, "{s} of it is only in the cloud and takes no space here.", .{cloud});
    }
    if (deletion.in_cloud) {
        const words = "Deleting it removes it from iCloud and from your other devices too.";
        ui.text(c, words, .{ .size = 12, .color = c.theme.danger, .wrap = true });
    }
    if (totals.unread_count > 0) {
        const count = format.count(&buffer, totals.unread_count);
        ui.textf(c, quiet, "{s} folders in it could not be read, so it may be more.", .{count});
    }
    if (view.scan.disk.snapshots_count > 0) {
        const words = "The space is free once macOS removes its local snapshots of it.";
        ui.text(c, words, quiet);
    }
}

fn working(view: *View, c: *ui.Context) void {
    const deletion = view.deletion;
    c.frameIn(0.1);
    const row = ui.div(c).row().wFull().gap(8).itemsCenter().pt(4);
    defer row.end();
    const quiet: ui.TextStyle = .{ .size = 12, .color = c.theme.muted, .tabular = true };
    if (deletion.targets_count > 1) {
        ui.textf(c, quiet, "{d} of {d}", .{ deletion.at + 1, deletion.targets_count });
    }
    ui.spacer(c);
    if (deletion.method != .delete) return;
    var buffer: format.Buffer = undefined;
    const removed_count = deletion.progress.removed_count.load(.monotonic);
    ui.textf(c, quiet, "{s} items deleted", .{format.count(&buffer, removed_count)});
    if (kit.button(c, "Stop", .{}).clicked) deletion.progress.stop.store(true, .monotonic);
}

fn failed(view: *View, c: *ui.Context) void {
    const deletion = view.deletion;
    const refused = for (deletion.all()) |*target| {
        if (target.problem == @as(?Problem, error.NotAllowed)) break true;
    } else false;
    if (refused and deletion.method == .delete) {
        const words = "Move it to the Trash instead: Finder then asks for a password.";
        ui.text(c, words, .{ .size = 12, .color = c.theme.muted, .wrap = true });
    }
    const buttons = ui.div(c).row().wFull().justifyEnd().pt(4);
    defer buttons.end();
    const close = kit.button(c, "Close", .{ .variant = .primary });
    const enter = c.shortcut(.{ .key = ui.Shortcut.enter });
    if (close.clicked or enter) view.action = .close_dialog;
}
