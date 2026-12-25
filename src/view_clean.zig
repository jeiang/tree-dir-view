//! Clean Up: what could go, in groups that say what it is and what deleting it
//! costs.
const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const kit = nanoui.kit;
const clean = @import("clean.zig");
const Group = clean.Group;
const Suggestion = clean.Suggestion;
const darwin = @import("darwin.zig");
const format = @import("format.zig");
const guard = @import("guard.zig");
const rules = @import("clean_rules.zig");
const view_list = @import("view_list.zig");
const View = @import("view.zig").View;

const line_height = 46;

const Line = union(enum) {
    group: Group,
    item: u32,
    commands,
    command: u8,
};

pub fn build(view: *View, c: *ui.Context) void {
    const body = ui.div(c).row().wFull().grow().gap(10).px(10).pb(10);
    defer body.end();
    {
        const panel = ui.div(c).column().grow().hFull().bg(c.theme.surface)
            .border(c.theme.border).rounded(10).clip();
        defer panel.end();
        const lines = all_lines(view, c);
        if (lines.len == 0) nothing(view, c) else list(view, c, lines);
    }
    side(view, c);
}

fn nothing(view: *const View, c: *ui.Context) void {
    const box = ui.div(c).sizeFull().center();
    defer box.end();
    const ready = view.scan.found and !view.cleaner.working;
    const words = if (ready) "Nothing to clean" else "Suggestions come once the scan is done";
    ui.text(c, words, .{ .size = 13, .color = c.theme.muted });
}

/// The rows, for this frame: the suggestions are sorted by group.
fn all_lines(view: *const View, c: *ui.Context) []const Line {
    const found = &view.cleaner.list;
    var lines: std.ArrayList(Line) = .empty;
    const room = found.count + std.enums.values(Group).len + 1 + rules.commands.len;
    lines.ensureTotalCapacity(c.alloc(), room) catch return &.{};
    var last: ?Group = null;
    for (found.all(), 0..) |*item, index| {
        if (item.group != last) lines.appendAssumeCapacity(.{ .group = item.group });
        last = item.group;
        if (view.folded.contains(item.group) or item.run_count == 0) continue;
        lines.appendAssumeCapacity(.{ .item = @intCast(index) });
    }
    var titled = false;
    for (found.commands, 0..) |bytes, index| {
        if (bytes == null) continue;
        if (!titled) lines.appendAssumeCapacity(.commands);
        titled = true;
        lines.appendAssumeCapacity(.{ .command = @intCast(index) });
    }
    return lines.items;
}

fn list(view: *View, c: *ui.Context, lines: []const Line) void {
    ui.key(c, "suggestions");
    var rows = ui.list(c, .{
        .count = lines.len,
        .row_height = line_height,
        .padding = .xy(8, 6),
    });
    defer rows.end();
    while (rows.next()) |index| switch (lines[index]) {
        .group => |group| group_line(view, c, group),
        .item => |item| item_line(view, c, item),
        .commands => commands_line(c),
        .command => |command| command_line(view, c, command),
    };
}

fn heading(c: *ui.Context, title: []const u8, about: []const u8) void {
    const words = ui.div(c).column().grow().gap(1);
    defer words.end();
    ui.text(c, title, .{ .size = 14, .weight = .semibold });
    ui.text(c, about, .{ .size = 11.5, .color = c.theme.muted, .truncate = .ellipsis });
}

fn commands_line(c: *ui.Context) void {
    const row = ui.div(c).row().wFull().h(line_height).itemsCenter().px(8);
    defer row.end();
    const about = "Their commands free a part of what they hold. Copy one to run it in a terminal.";
    heading(c, "Better done by their own tools", about);
}

const Tick = enum { none, some, all };

fn tick_of(items: []const Suggestion) Tick {
    var ticked_count: usize = 0;
    for (items) |*item| ticked_count += @intFromBool(item.ticked);
    if (ticked_count == 0) return .none;
    return if (ticked_count < items.len) .some else .all;
}

/// A box to tick; true when it was clicked.
fn tick_box(c: *ui.Context, tick: Tick) bool {
    const box = ui.div(c).size(24, 24).center().rounded(5).hover(c.theme.surface_hover);
    defer box.end();
    const icon = switch (tick) {
        .none => "square",
        .some => "minus.square.fill",
        .all => "checkmark.square.fill",
    };
    const color = if (tick == .none) c.theme.muted else c.theme.accent;
    ui.icon(c, icon, .{ .size = 15, .color = color });
    return box.clicked();
}

fn group_line(view: *View, c: *ui.Context, group: Group) void {
    const items = view.cleaner.list.of_group(group);
    var bytes: u64 = 0;
    for (items) |*item| bytes += item.bytes;
    const row = ui.div(c).row().wFull().h(line_height).itemsCenter().gap(6).px(8).rounded(6);
    defer row.end();
    const folded = view.folded.contains(group);
    const fold = row.interaction();
    ui.icon(c, if (folded) "chevron.right" else "chevron.down", .{
        .size = 9,
        .frame = 12,
        .color = c.theme.muted,
    });
    const tick = tick_of(items);
    if (tick_box(c, tick)) {
        view.action = .{ .tick_group = .{ group, tick == .none } };
    } else if (fold.clicked) view.action = .{ .fold = group };
    const info = group.info();
    heading(c, info.title, info.about);
    var buffer: format.Buffer = undefined;
    ui.text(c, format.size(&buffer, bytes), .{ .size = 13, .weight = .semibold, .tabular = true });
}

fn item_line(view: *View, c: *ui.Context, index: u32) void {
    const found = &view.cleaner.list;
    const run = found.run(index);
    const item = &run[0];
    var changed_s: u32 = 0;
    var in_use = false;
    for (run) |*other| {
        changed_s = @max(changed_s, other.changed_s);
        in_use = in_use or other.in_use;
    }
    const row = ui.div(c).row().wFull().h(line_height).itemsCenter().gap(6).pl(28).pr(8)
        .rounded(6).hover(c.theme.surface_hover.alpha(0.6));
    defer row.end();
    const pointer = row.interaction();
    const ticked = tick_box(c, tick_of(run));
    if (ticked or pointer.clicked) view.action = .{ .tick_item = index };
    {
        const words = ui.div(c).column().grow().gap(1);
        defer words.end();
        {
            const line = ui.div(c).row().gap(8).itemsCenter();
            defer line.end();
            ui.text(c, found.title(item), .{ .size = 13, .truncate = .middle });
            if (in_use) kit.tag(c, "In use", .{ .status = .warning, .size = .xs });
            if (item.recent and item.group == .projects) {
                kit.tag(c, "Used this week", .{ .size = .xs });
            }
        }
        const quiet: ui.TextStyle = .{ .size = 11, .color = c.theme.muted, .truncate = .middle };
        const place = short_path(c, found.path(item));
        if (run.len == 1) {
            ui.text(c, place, quiet);
        } else ui.textf(c, quiet, "{s} and {d} more", .{ place, run.len - 1 });
    }
    if (pointer.hovered) {
        const show = kit.iconButton(c, "square.grid.2x2", .{
            .variant = .ghost,
            .size = .xs,
            .tooltip = "Show in the map",
        });
        if (show.clicked) view.action = .{ .show_item = index };
    }
    var buffer: format.Buffer = undefined;
    const age_s: u64 = @intCast(@max(darwin.time(null) - changed_s, 0));
    cell(c, 92, format.age(&buffer, age_s), .{ .size = 12, .color = c.theme.muted });
    cell(c, 72, format.size(&buffer, item.run_bytes), .{ .size = 13, .tabular = true });
}

/// A path with `~` for the home.
fn short_path(c: *ui.Context, path: []const u8) []const u8 {
    const home = guard.home_path() orelse return path;
    if (!std.mem.startsWith(u8, path, home) or path.len <= home.len) return path;
    return if (path[home.len] == '/') c.print("~{s}", .{path[home.len..]}) else path;
}

/// Text at the right of a box of a fixed width, so that columns line up.
fn cell(c: *ui.Context, width: f32, words: []const u8, style: ui.TextStyle) void {
    const box = ui.div(c).row().w(width).justifyEnd();
    defer box.end();
    ui.text(c, words, style);
}

fn command_line(view: *View, c: *ui.Context, index: u8) void {
    const command = &rules.commands[index];
    const row = ui.div(c).row().wFull().h(line_height).itemsCenter().gap(10).pl(8).pr(8);
    defer row.end();
    {
        const words = ui.div(c).column().grow().gap(1);
        defer words.end();
        {
            const line = ui.div(c).row().gap(8).itemsCenter();
            defer line.end();
            ui.text(c, command.title, .{ .size = 13 });
            ui.text(c, command.command, .{
                .size = 11.5,
                .mono = true,
                .color = c.theme.muted,
                .truncate = .ellipsis,
            });
        }
        ui.text(c, command.about, .{
            .size = 11,
            .color = c.theme.muted,
            .truncate = .ellipsis,
        });
    }
    const copied = view.copied == index;
    const copy = kit.button(c, if (copied) "Copied" else "Copy", .{ .size = .xs });
    if (copy.clicked) view.action = .{ .copy_command = index };
    var buffer: format.Buffer = undefined;
    const bytes = view.cleaner.list.commands[index] orelse 0;
    const words = c.print("{s} in all", .{format.size(&buffer, bytes)});
    cell(c, 92, words, .{ .size = 12, .color = c.theme.muted, .tabular = true });
}

fn side(view: *View, c: *ui.Context) void {
    const panel = ui.div(c).column().w(view_list.width).hFull().bg(c.theme.surface)
        .border(c.theme.border).rounded(10).clip();
    defer panel.end();
    ticked_summary(view, c);
    ui.divider(c);
    if (view.cleaner.list.trash_bytes > 0) {
        trash(view, c);
        ui.divider(c);
    }
    ui.spacer(c);
    ui.divider(c);
    view_list.disk(view, c);
}

fn ticked_summary(view: *View, c: *ui.Context) void {
    var count: u32 = 0;
    for (view.cleaner.list.all()) |*item| count += @intFromBool(item.ticked);
    const box = ui.div(c).column().wFull().gap(2).px(16).py(12);
    defer box.end();
    ui.text(c, "Ticked", .{ .size = 13, .weight = .semibold });
    var buffer: format.Buffer = undefined;
    ui.text(c, format.size(&buffer, view.cleaner.ticked_bytes()), .{
        .size = 26,
        .weight = .bold,
        .tabular = true,
    });
    const quiet: ui.TextStyle = .{ .size = 12, .color = c.theme.muted, .wrap = true };
    ui.text(c, format.items(&buffer, count), quiet);
    ui.div(c).h(8).end();
    const busy = view.scan.running() or view.deletion.state == .working;
    const go = kit.button(c, "Clean Up…", .{
        .variant = .primary,
        .full_width = true,
        .disabled = count == 0 or busy,
    });
    if (go.clicked) view.action = .clean;
    ui.div(c).h(6).end();
    ui.text(c, view.outcome(c) orelse "Nothing goes before you confirm it.", quiet);
}

fn trash(view: *View, c: *ui.Context) void {
    const box = ui.div(c).row().wFull().itemsCenter().gap(8).px(16).py(10);
    defer box.end();
    ui.icon(c, "trash", .{ .size = 14, .color = c.theme.muted });
    ui.text(c, "Trash", .{ .size = 13 });
    ui.spacer(c);
    var buffer: format.Buffer = undefined;
    ui.text(c, format.size(&buffer, view.cleaner.list.trash_bytes), .{
        .size = 13,
        .color = c.theme.muted,
        .tabular = true,
    });
    const busy = view.scan.running() or view.deletion.state == .working;
    const empty = kit.button(c, "Empty…", .{ .size = .sm, .disabled = busy });
    if (empty.clicked) view.action = .empty_trash;
}
