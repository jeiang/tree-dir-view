//! Beside the map: the folder on screen, what is in it from the largest down,
//! and how full the disk is.
const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const kit = nanoui.kit;
const Browser = @import("browser.zig").Browser;
const Row = @import("browser.zig").Row;
const constants = @import("constants.zig");
const format = @import("format.zig");
const tree_module = @import("tree.zig");
const none = tree_module.none;
const view_map = @import("view_map.zig");
const View = @import("view.zig").View;

pub const width = 340;
const row_height = 32;
const row_padding = 8;

pub fn build(view: *View, c: *ui.Context) void {
    const panel = ui.div(c).column().w(width).hFull().bg(c.theme.surface).border(c.theme.border)
        .rounded(10).clip();
    defer panel.end();
    folder(c, view.browser);
    ui.divider(c);
    rows(view, c);
    ui.divider(c);
    disk(view, c);
}

fn folder(c: *ui.Context, browser: *const Browser) void {
    const tree = browser.tree();
    const node = &tree.nodes[browser.folder];
    const box = ui.div(c).column().wFull().gap(2).px(16).py(12);
    defer box.end();
    const quiet: ui.TextStyle = .{ .size = 12, .color = c.theme.muted, .tabular = true };
    ui.text(c, tree.name(browser.folder), .{
        .size = 13,
        .weight = .semibold,
        .truncate = .middle,
    });
    var buffer: format.Buffer = undefined;
    ui.text(c, format.size(&buffer, node.total_bytes), .{
        .size = 26,
        .weight = .bold,
        .tabular = true,
    });
    const count = format.items(&buffer, node.items_count);
    if (node.cloud_bytes == 0) return ui.text(c, count, quiet);
    var cloud_buffer: format.Buffer = undefined;
    const cloud = format.size(&cloud_buffer, node.cloud_bytes);
    ui.textf(c, quiet, "{s}, and {s} only in the cloud", .{ count, cloud });
}

fn rows(view: *View, c: *ui.Context) void {
    const browser = view.browser;
    const contents = &browser.contents;
    if (contents.failure) |failure| {
        note(c, switch (failure) {
            error.Denied => "macOS does not let tree-dir-view read this folder.",
            error.Gone => "This folder is no longer there.",
            error.OnlyInCloud => "This folder is only in the cloud.",
            error.Unreadable => "This folder could not be read.",
        });
    } else if (contents.list.left_out > 0) {
        note(c, c.print("{d} more are too many to list.", .{contents.list.left_out}));
    }
    ui.key(c, "rows");
    const id = c.peekId(null);
    var list = ui.list(c, .{
        .count = browser.rows_count,
        .row_height = row_height,
        .padding = .xy(8, 6),
        .scroll_to = scroll_to(c, browser, id),
    });
    defer list.end();
    while (list.next()) |index| row_view(view, c, &browser.rows[index], @intCast(index));
}

fn note(c: *ui.Context, words: []const u8) void {
    const box = ui.div(c).column().wFull().px(16).py(10);
    defer box.end();
    ui.text(c, words, .{ .size = 12, .color = c.theme.muted, .wrap = true });
}

/// Where to scroll for the selected row to show, when it was just selected.
fn scroll_to(c: *ui.Context, browser: *Browser, id: u64) ?f32 {
    if (!browser.reveal or browser.selected_row == none) return null;
    const view_height = if (c.rects.get(id)) |rect| rect.h else return null;
    browser.reveal = false;
    const top = 6 + row_height * @as(f32, @floatFromInt(browser.selected_row));
    const offset = c.scroll.get(id) orelse 0;
    if (top < offset) return top - 6;
    if (top + row_height > offset + view_height) return top + row_height + 6 - view_height;
    return null;
}

fn row_view(view: *View, c: *ui.Context, row: *const Row, index: u32) void {
    const browser = view.browser;
    const selected = browser.selected_row == index;
    const box = ui.div(c).row().wFull().h(row_height).itemsCenter().gap(8).px(row_padding)
        .rounded(6);
    defer box.end();
    const pointer = box.interaction();
    const color = if (browser.row_tint(row)) |tint| view_map.leaf_color(c, tint) else c.theme.muted;
    if (pointer.rect) |rect| {
        const whole: f32 = @floatFromInt(@max(browser.tree().nodes[browser.folder].total_bytes, 1));
        const part = std.math.clamp(@as(f32, @floatFromInt(row.bytes)) / whole, 0, 1);
        if (rect.w * part >= 2) {
            ui.div(c).absolute().offset(-row_padding, 3).size(rect.w * part, row_height - 6)
                .rounded(5).bg(color.alpha(if (c.theme.dark) 0.22 else 0.3)).end();
        }
    }
    if (selected) {
        c.node(box.index).style.background = c.theme.accent.alpha(0.3);
    } else if (pointer.hovered) c.node(box.index).style.background = c.theme.surface_hover;

    const opens = row.node != none and browser.can_open(row.node);
    ui.icon(c, row_icon(browser, row), .{ .size = 13, .frame = 18, .color = color });
    ui.text(c, browser.row_name(row), .{ .size = 13, .truncate = .middle });
    ui.spacer(c);
    ui.text(c, row_size(c, browser, row), .{ .size = 12, .color = c.theme.muted, .tabular = true });
    ui.icon(c, if (opens) "chevron.right" else "", .{
        .size = 9,
        .frame = 10,
        .color = c.theme.muted,
    });
    if (pointer.double_clicked and opens) {
        view.action = .{ .open = row.node };
    } else if (pointer.right_clicked) {
        view.action = .{ .menu = .{ .thing = .{ .row = index }, .at = c.input.mouse } };
    } else if (pointer.clicked) view.action = .{ .select_row = index };
}

fn row_size(c: *ui.Context, browser: *const Browser, row: *const Row) []const u8 {
    var buffer: format.Buffer = undefined;
    if (row.node != none) {
        if (browser.tree().nodes[row.node].unreadable()) return "Not readable";
    } else {
        const item = browser.row_item(row).?;
        if (item.kind == .folder) {
            // The scan has yet to come to it, or it was not there then.
            if (!browser.scan.found or item.modified_s >= browser.scan.started_s) return "–";
            return "< 1 MB";
        }
    }
    if (row.bytes == 0 and row.cloud_bytes > 0) {
        return c.print("{s} in the cloud", .{format.size(&buffer, row.cloud_bytes)});
    }
    return c.print("{s}", .{format.size(&buffer, row.bytes)});
}

pub fn row_icon(browser: *const Browser, row: *const Row) []const u8 {
    if (row.node != none) return node_icon(browser, row.node);
    const item = browser.row_item(row).?;
    if (item.dataless) return "icloud";
    return switch (item.kind) {
        .folder => "folder.fill",
        .symlink => "arrow.up.right",
        .file, .other => "doc.fill",
    };
}

pub fn node_icon(browser: *const Browser, index: u32) []const u8 {
    const node = &browser.tree().nodes[index];
    if (node.traits.dataless) return "icloud";
    return switch (node.traits.kind) {
        .disk, .volume => "internaldrive.fill",
        .support => "gearshape.fill",
        .hidden => "lock.fill",
        .file => "doc.fill",
        .folder => if (std.mem.endsWith(u8, browser.tree().name(index), ".app"))
            "app.fill"
        else
            "folder.fill",
    };
}

/// How full the disk is.
pub fn disk(view: *const View, c: *ui.Context) void {
    const about = &view.scan.disk;
    const box = ui.div(c).column().wFull().gap(6).px(16).py(12);
    defer box.end();
    const purgeable_bytes = @min(view.scan.purgeable_bytes, about.used_bytes());
    {
        const bar = ui.div(c).row().wFull().h(6).rounded(3).bg(c.theme.track).clip();
        defer bar.end();
        const parts = [_]struct { u64, ?ui.Color }{
            .{ about.used_bytes() - purgeable_bytes, c.theme.accent },
            .{ purgeable_bytes, c.theme.accent.alpha(0.45) },
            .{ about.free_bytes, null },
        };
        const whole: f32 = @floatFromInt(@max(about.capacity_bytes, 1));
        for (parts) |part| {
            const grow = @as(f32, @floatFromInt(part[0])) / whole;
            _ = c.leaf(.{ .grow = grow, .height = .fill, .background = part[1] }, .none, null);
        }
    }
    const quiet: ui.TextStyle = .{
        .size = 12,
        .color = c.theme.muted,
        .tabular = true,
        .wrap = true,
    };
    var buffer: format.Buffer = undefined;
    var whole_buffer: format.Buffer = undefined;
    const whole = format.size(&whole_buffer, about.capacity_bytes);
    ui.textf(c, quiet, "{s} free of {s}", .{ format.size(&buffer, about.free_bytes), whole });
    if (purgeable_bytes > 0) {
        const purgeable = format.size(&buffer, purgeable_bytes);
        ui.textf(c, quiet, "macOS can free {s} more by itself", .{purgeable});
    }
    if (about.snapshots_count > 0) {
        ui.text(c, "Snapshots hold on to deleted files until macOS removes them", quiet);
    }
}
