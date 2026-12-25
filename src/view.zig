//! The window. A frame reads what is on screen from the browser; what a click
//! or a key asks for is done once the frame no longer needs it.
const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const kit = nanoui.kit;
const Browser = @import("browser.zig").Browser;
const constants = @import("constants.zig");
const darwin = @import("darwin.zig");
const format = @import("format.zig");
const mac = @import("mac.zig");
const Scan = @import("scan.zig").Scan;
const tree_module = @import("tree.zig");
const none = tree_module.none;
const PathBuffer = tree_module.PathBuffer;
const view_list = @import("view_list.zig");
const view_map = @import("view_map.zig");

const header_height = 52;
const footer_height = 48;
/// Where the window's buttons end.
const buttons_width = 80;
/// More folders than this from the disk down, and those between fold.
const crumbs_max = 5;

pub const Action = union(enum) {
    open: u32,
    up,
    select_node: u32,
    select_row: u32,
    /// Moves the selection this many rows.
    step: i32,
    open_selected,
    menu: struct { thing: union(enum) { node: u32, row: u32 }, at: ui.Point },
    show_in_finder,
    copy_path,
    scan,
};

pub const View = struct {
    scan: *Scan,
    browser: *Browser,
    action: ?Action = null,
    menu_open: bool = false,
    menu_at: ui.Point = .{},

    pub fn build(view: *View, c: *ui.Context) void {
        const scan = view.scan;
        scan.lock.lock();
        defer scan.lock.unlock();
        c.title_bar_height = header_height;
        c.hand_cursor = false;
        if (scan.running()) c.frameIn(constants.refresh_s);
        const page = ui.div(c).column().sizeFull().bg(c.theme.background);
        defer page.end();
        if (scan.visible() == null) return view.nothing(c);
        view.browser.refresh(c.time);
        view.keys(c);
        view.header(c);
        {
            const body = ui.div(c).row().wFull().grow().gap(10).px(10);
            defer body.end();
            view_map.build(view, c);
            view_list.build(view, c);
        }
        view.footer(c);
        view.menu(c);
        const action = view.action orelse return;
        view.action = null;
        view.perform(action);
        c.changed = true;
    }

    fn nothing(view: *View, c: *ui.Context) void {
        const box = ui.div(c).sizeFull().center();
        defer box.end();
        if (view.scan.phase != .failed) return kit.spinner(c, .{ .size = 24 });
        kit.empty(c, .{
            .icon = "internaldrive",
            .title = "The disk could not be read",
            .description = "Quit size-view and open it again.",
        });
    }

    fn keys(view: *View, c: *ui.Context) void {
        const Key = ui.Shortcut;
        const Binding = struct { Key, Action };
        const bindings = [_]Binding{
            .{ .{ .key = Key.down }, .{ .step = 1 } },
            .{ .{ .key = Key.up }, .{ .step = -1 } },
            .{ .{ .key = Key.page_down }, .{ .step = 10 } },
            .{ .{ .key = Key.page_up }, .{ .step = -10 } },
            .{ .{ .key = Key.enter }, .open_selected },
            .{ .{ .key = Key.right }, .open_selected },
            .{ .{ .key = Key.down, .cmd = true }, .open_selected },
            .{ .{ .key = Key.left }, .up },
            .{ .{ .key = Key.up, .cmd = true }, .up },
            .{ .{ .key = 'c', .cmd = true }, .copy_path },
            .{ .{ .key = 'r', .cmd = true }, .scan },
        };
        for (bindings) |binding| {
            if (c.shortcut(binding[0])) view.action = binding[1];
        }
    }

    fn header(view: *View, c: *ui.Context) void {
        const bar = ui.div(c).row().wFull().h(header_height).itemsCenter().gap(4).windowDrag()
            .pl(buttons_width).pr(12);
        defer bar.end();
        const at_top = view.browser.folder == tree_module.root;
        const back = kit.iconButton(c, "chevron.left", .{
            .variant = .ghost,
            .size = .sm,
            .disabled = at_top,
            .tooltip = "Enclosing folder",
        });
        if (back.clicked) view.action = .up;
        view.crumbs(c);
        if (view.scan.running()) {
            const done = view.scan.progress();
            const quiet: ui.TextStyle = .{ .size = 12, .color = c.theme.muted, .tabular = true };
            ui.textf(c, quiet, "Scanning {d:.0}%", .{100 * done});
            ui.div(c).w(4).end();
            const track = ui.div(c).size(90, 4).rounded(2).bg(c.theme.track).clip();
            defer track.end();
            ui.div(c).size(90 * done, 4).rounded(2).bg(c.theme.accent).end();
        } else {
            const again = kit.iconButton(c, "arrow.clockwise", .{
                .variant = .ghost,
                .size = .sm,
                .tooltip = "Scan again",
            });
            if (again.clicked) view.action = .scan;
        }
    }

    /// The folders from the disk down to this one.
    fn crumbs(view: *View, c: *ui.Context) void {
        const line = ui.div(c).row().grow().itemsCenter().gap(4).clip();
        defer line.end();
        const tree = view.browser.tree();
        var chain: [constants.depth_max]u32 = undefined;
        var count: u32 = 0;
        var at = view.browser.folder;
        while (at != none and count < chain.len) : (at = tree.nodes[at].parent) {
            chain[count] = at;
            count += 1;
        }
        var i = count;
        while (i > 0) {
            i -= 1;
            if (i + 1 < count) ui.icon(c, "chevron.right", .{ .size = 9, .color = c.theme.muted });
            const folded = count > crumbs_max and i == count - 2;
            if (folded) i = crumbs_max - 2;
            const name = if (folded) "…" else tree.name(chain[i]);
            const box = ui.div(c).px(6).py(4).rounded(6).maxW(200).hover(c.theme.surface_hover);
            defer box.end();
            ui.text(c, name, .{
                .size = 13,
                .weight = if (i == 0) .semibold else .regular,
                .color = if (i == 0) c.theme.text else c.theme.muted,
                .truncate = .middle,
            });
            if (box.clicked() and i > 0) view.action = .{ .open = chain[i] };
        }
    }

    /// What is selected, and what can be done with it.
    fn footer(view: *View, c: *ui.Context) void {
        const bar = ui.div(c).row().wFull().h(footer_height).itemsCenter().gap(10).px(16);
        defer bar.end();
        const browser = view.browser;
        const quiet: ui.TextStyle = .{
            .size = 12,
            .color = c.theme.muted,
            .truncate = .middle,
            .tabular = true,
        };
        if (browser.selected == null) {
            const words = "Click a block to select it. Double-click a folder to open it.";
            return ui.text(c, words, quiet);
        }
        const node = browser.selected_node;
        if (node == none and browser.selected_row == none) return;
        const icon = if (node != none)
            view_list.node_icon(browser, node)
        else
            view_list.row_icon(browser, &browser.rows[browser.selected_row]);
        ui.icon(c, icon, .{ .size = 14, .color = c.theme.muted });
        var path_buffer: PathBuffer = undefined;
        {
            const box = ui.div(c).grow();
            defer box.end();
            const hidden = node != none and browser.is_hidden(node);
            const place = browser.selected_path(&path_buffer);
            ui.text(c, if (hidden)
                "What only an administrator can read, and the file system's own records"
            else
                place orelse browser.tree().name(node), quiet);
            if (hidden) return;
        }
        ui.text(c, view.about_selected(c), quiet);
        const show = kit.button(c, "Show in Finder", .{ .size = .sm });
        if (show.clicked) view.action = .show_in_finder;
    }

    /// How large the selected thing is, and when anything in it last changed.
    fn about_selected(view: *const View, c: *ui.Context) []const u8 {
        const browser = view.browser;
        const node = browser.selected_node;
        var size_buffer: format.Buffer = undefined;
        var size: []const u8 = "Small";
        var changed_s: i64 = 0;
        if (node != none) {
            const found = &browser.tree().nodes[node];
            size = format.size(&size_buffer, found.total_bytes);
            changed_s = found.newest_s;
        } else {
            const found = browser.row_item(&browser.rows[browser.selected_row]).?;
            if (found.kind != .folder) size = format.size(&size_buffer, found.bytes);
            changed_s = found.modified_s;
        }
        // Reproducible builds, as Nix makes, date everything to 1970.
        if (changed_s < std.time.s_per_day * 365) return c.print("{s}", .{size});
        var age_buffer: format.Buffer = undefined;
        const age_s: u64 = @intCast(@max(darwin.time(null) - changed_s, 0));
        return c.print("{s}, changed {s}", .{ size, format.age(&age_buffer, age_s) });
    }

    fn menu(view: *View, c: *ui.Context) void {
        if (!view.menu_open) return;
        const items = [_]kit.MenuItem{
            .{ .label = "Show in Finder", .icon = "magnifyingglass" },
            .{ .label = "Copy Path", .icon = "doc.on.doc", .shortcut = "⌘C" },
        };
        const at: ui.Rect = .{ .x = view.menu_at.x, .y = view.menu_at.y, .w = 0, .h = 0 };
        const chosen = kit.menu(c, "menu", &view.menu_open, at, &items, .{}) orelse return;
        view.action = switch (chosen) {
            0 => .show_in_finder,
            1 => .copy_path,
            else => unreachable,
        };
    }

    fn perform(view: *View, action: Action) void {
        const browser = view.browser;
        var buffer: PathBuffer = undefined;
        switch (action) {
            .open => |node| browser.open(node),
            .up => browser.up(),
            .select_node => |node| browser.select_node(node),
            .select_row => |row| browser.select_row(row),
            .step => |rows| browser.step(rows),
            .open_selected => {
                const node = browser.selected_node;
                if (node != none and browser.can_open(node)) browser.open(node);
            },
            .menu => |asked| {
                switch (asked.thing) {
                    .node => |node| browser.select_node(node),
                    .row => |row| browser.select_row(row),
                }
                view.menu_at = asked.at;
                view.menu_open = browser.selected_path(&buffer) != null;
            },
            .show_in_finder => {
                const path = browser.selected_path(&buffer) orelse return;
                nanoui.shell.showInFolder(path);
            },
            .copy_path => {
                const path = browser.selected_path(&buffer) orelse return;
                nanoui.clipboard.writeText(path);
            },
            .scan => start_scan(view.scan),
        }
    }
};

/// Reads the disk on a thread of its own, unless one is at it.
pub fn start_scan(scan: *Scan) void {
    if (scan.running()) return;
    scan.phase = .sweeping;
    const thread = std.Thread.spawn(.{}, scan_disk, .{scan}) catch {
        scan.phase = .failed;
        return;
    };
    thread.detach();
}

fn scan_disk(scan: *Scan) void {
    const activity = mac.Activity.begin("Reading the disk");
    defer activity.end();
    const purgeable_bytes = mac.purgeable_bytes();
    {
        scan.lock.lock();
        defer scan.lock.unlock();
        scan.purgeable_bytes = purgeable_bytes;
    }
    scan.run();
}
