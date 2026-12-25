//! The window. A frame reads what is on screen from the browser; what a click
//! or a key asks for is done once the frame no longer needs it.
const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const kit = nanoui.kit;
const admin = @import("admin.zig");
const Browser = @import("browser.zig").Browser;
const clean = @import("clean.zig");
const clean_rules = @import("clean_rules.zig");
const Cleaner = clean.Cleaner;
const Group = clean.Group;
const constants = @import("constants.zig");
const darwin = @import("darwin.zig");
const delete = @import("delete.zig");
const Deletion = delete.Deletion;
const format = @import("format.zig");
const mac = @import("mac.zig");
const guard = @import("guard.zig");
const Scan = @import("scan.zig").Scan;
const tree_module = @import("tree.zig");
const none = tree_module.none;
const PathBuffer = tree_module.PathBuffer;
const view_clean = @import("view_clean.zig");
const view_delete = @import("view_delete.zig");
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
    scan_as_root,
    open_access_settings,
    /// The first scan, with or without Full Disk Access.
    first_scan,
    /// Asks whether to delete the selected thing.
    ask_delete,
    remove_download,
    delete: delete.Method,
    close_dialog,
    page: Page,
    tick_item: u32,
    /// Ticks or unticks all of a group.
    tick_group: struct { Group, bool },
    fold: Group,
    /// Goes to a suggestion in the map.
    show_item: u32,
    copy_command: u8,
    clean,
    empty_trash,
};

pub const Page = enum { map, clean };

pub const View = struct {
    scan: *Scan,
    browser: *Browser,
    deletion: *Deletion,
    cleaner: *Cleaner,
    page: Page = .map,
    /// The user is asked for Full Disk Access, and the scan waits.
    needs_access: bool,
    /// Groups of suggestions of which only the title shows.
    folded: std.EnumSet(Group) = .empty,
    /// The command last copied.
    copied: ?u8 = null,
    action: ?Action = null,
    menu_open: bool = false,
    menu_at: ui.Point = .{},
    /// The menu is for something that a cloud has a copy of.
    menu_in_cloud: bool = false,

    pub fn build(view: *View, c: *ui.Context) void {
        const scan = view.scan;
        scan.lock.lock();
        defer scan.lock.unlock();
        c.title_bar_height = header_height;
        c.hand_cursor = false;
        if (scan.running()) c.frameIn(constants.refresh_s);
        const page = ui.div(c).column().sizeFull().bg(c.theme.background);
        defer page.end();
        defer if (view.action) |action| {
            view.action = null;
            view.perform(action);
            c.changed = true;
        };
        if (view.needs_access) return view.welcome(c);
        if (scan.visible() == null) return view.nothing(c);
        view.browser.refresh(c.time);
        if (view.deletion.state != .working) view.cleaner.refresh();
        if (!view.deletion.open) view.keys(c);
        view.header(c);
        switch (view.page) {
            .map => view.map_page(c),
            .clean => view_clean.build(view, c),
        }
        if (view.deletion.open and !view.deletion.measured) c.frameIn(constants.refresh_s);
        view_delete.build(view, c);
    }

    /// Without the access macOS would hide parts of the disk, and ask about its
    /// folders one after the other.
    fn welcome(view: *View, c: *ui.Context) void {
        if (mac.has_full_disk_access()) {
            view.action = .first_scan;
            return;
        }
        c.frameIn(1);
        const middle = ui.div(c).sizeFull().center();
        defer middle.end();
        const box = ui.div(c).column().w(440).gap(14).itemsCenter();
        defer box.end();
        ui.icon(c, "internaldrive", .{ .size = 48, .color = c.theme.accent });
        ui.text(c, "tree-dir-view needs to see the whole disk", .{ .size = 20, .weight = .bold });
        const words = "macOS hides parts of it from apps until you allow them Full Disk Access. " ++
            "Turn on tree-dir-view there. The scan starts by itself, or once macOS has reopened " ++
            "tree-dir-view.";
        ui.text(c, words, .{
            .size = 13,
            .color = c.theme.muted,
            .wrap = true,
            .text_align = .center,
        });
        const buttons = ui.div(c).row().gap(10).pt(8);
        defer buttons.end();
        if (kit.button(c, "Scan Without It", .{}).clicked) view.action = .first_scan;
        const open = kit.button(c, "Open System Settings", .{ .variant = .primary });
        if (open.clicked) view.action = .open_access_settings;
    }

    fn map_page(view: *View, c: *ui.Context) void {
        {
            const body = ui.div(c).row().wFull().grow().gap(10).px(10);
            defer body.end();
            view_map.build(view, c);
            view_list.build(view, c);
        }
        view.footer(c);
        view.menu(c);
    }

    fn nothing(view: *View, c: *ui.Context) void {
        const box = ui.div(c).sizeFull().center();
        defer box.end();
        if (view.scan.phase != .failed) return kit.spinner(c, .{ .size = 24 });
        kit.empty(c, .{
            .icon = "internaldrive",
            .title = "The disk could not be read",
            .description = "Quit tree-dir-view and open it again.",
        });
    }

    fn keys(view: *View, c: *ui.Context) void {
        const Key = ui.Shortcut;
        if (c.shortcut(.{ .key = 'r', .cmd = true })) view.action = .scan;
        if (view.page != .map) return;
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
            .{ .{ .key = Key.backspace, .cmd = true }, .ask_delete },
        };
        for (bindings) |binding| {
            if (c.shortcut(binding[0])) view.action = binding[1];
        }
    }

    fn header(view: *View, c: *ui.Context) void {
        const bar = ui.div(c).row().wFull().h(header_height).itemsCenter().gap(4).windowDrag()
            .pl(buttons_width).pr(12);
        defer bar.end();
        view.tabs(c);
        ui.div(c).w(6).end();
        if (view.page == .map) {
            const back = kit.iconButton(c, "chevron.left", .{
                .variant = .ghost,
                .size = .sm,
                .disabled = view.browser.folder == tree_module.root,
                .tooltip = "Enclosing folder",
            });
            if (back.clicked) view.action = .up;
            view.crumbs(c);
        } else ui.spacer(c);
        if (view.scan.running()) {
            const done = view.scan.progress();
            const quiet: ui.TextStyle = .{ .size = 12, .color = c.theme.muted, .tabular = true };
            ui.textf(c, quiet, "Scanning {d:.0}%", .{100 * done});
            ui.div(c).w(4).end();
            const track = ui.div(c).size(90, 4).rounded(2).bg(c.theme.track).clip();
            defer track.end();
            ui.div(c).size(90 * done, 4).rounded(2).bg(c.theme.accent).end();
        } else {
            view.trouble(c);
            const again = kit.iconButton(c, "arrow.clockwise", .{
                .variant = .ghost,
                .size = .sm,
                .tooltip = "Scan again",
            });
            if (again.clicked) view.action = .scan;
        }
    }

    /// What the last scan could not do.
    fn trouble(view: *const View, c: *ui.Context) void {
        const scan = view.scan;
        const style: ui.TextStyle = .{ .size = 12, .color = c.theme.danger };
        if (scan.phase == .failed) return ui.text(c, "The scan did not work", style);
        if (scan.trouble.len > 0) return ui.text(c, scan.trouble, style);
        for (scan.failures, 0..) |failed, number| {
            if (!failed) continue;
            const name = scan.disk.volumes[number].name.slice();
            return ui.textf(c, style, "{s} could not be read to the end", .{name});
        }
    }

    fn tabs(view: *View, c: *ui.Context) void {
        var buffer: format.Buffer = undefined;
        const bytes = view.cleaner.ticked_bytes();
        const cleanable = if (bytes > 0)
            c.print("Clean Up  {s}", .{format.size(&buffer, bytes)})
        else
            "Clean Up";
        var chosen: usize = @backingInt(view.page);
        const titles = [_][]const u8{ "Map", cleanable };
        if (!kit.tabs(c, &titles, &chosen, .{ .variant = .segmented, .size = .sm })) return;
        view.action = .{ .page = @fromBackingInt(@intCast(chosen)) };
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
            const advice = "Click a block to select it. Double-click a folder to open it.";
            return ui.text(c, view.outcome(c) orelse advice, quiet);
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
            if (node != none and browser.is_hidden(node)) return view.hidden(c, quiet);
            const place = browser.selected_path(&path_buffer);
            ui.text(c, place orelse browser.tree().name(node), quiet);
        }
        ui.text(c, view.about_selected(c), quiet);
        const show = kit.button(c, "Show in Finder", .{ .size = .sm });
        if (show.clicked) view.action = .show_in_finder;
        if (browser.selected_is_macos()) return ui.text(c, "Part of macOS", quiet);
        const busy = view.scan.running();
        const remove = kit.button(c, "Delete…", .{
            .size = .sm,
            .disabled = busy,
            .tooltip = if (busy) "Once the scan is done" else "",
        });
        if (remove.clicked) view.action = .ask_delete;
    }

    /// What cannot be read, and the way to read more of it.
    fn hidden(view: *View, c: *ui.Context, style: ui.TextStyle) void {
        const row = ui.div(c).row().wFull().itemsCenter().gap(10);
        defer row.end();
        const as_root = view.scan.as_root;
        ui.text(c, if (as_root)
            "The file system's own records, and what macOS shows nobody"
        else
            "What only an administrator can read, and the file system's own records", style);
        if (as_root) return;
        ui.spacer(c);
        const scan = kit.button(c, "Scan as Administrator…", .{
            .size = .sm,
            .disabled = view.scan.running() or view.deletion.state == .working,
        });
        if (scan.clicked) view.action = .scan_as_root;
    }

    /// How the last deletion went.
    pub fn outcome(view: *const View, c: *ui.Context) ?[]const u8 {
        if (view.deletion.state != .done) return null;
        var buffer: format.Buffer = undefined;
        const freed = format.size(&buffer, view.deletion.totals.freed_bytes);
        return switch (view.deletion.method) {
            .trash => "Moved to the Trash. Its space is free once you empty the Trash.",
            .delete => if (view.deletion.measured)
                c.print("Deleted. That freed {s}.", .{freed})
            else
                "Deleted.",
            .remove_download => "Removed the download. The file is still in iCloud.",
        };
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
        const fixed = view.scan.running() or view.browser.selected_is_macos();
        const items = [_]kit.MenuItem{
            .{ .label = "Show in Finder", .icon = "magnifyingglass" },
            .{ .label = "Copy Path", .icon = "doc.on.doc", .shortcut = "⌘C" },
            .{ .separator = true },
            .{ .label = "Delete…", .icon = "trash", .shortcut = "⌘⌫", .disabled = fixed },
            .{ .label = "Remove Download", .icon = "icloud", .disabled = fixed },
        };
        const count = if (view.menu_in_cloud) items.len else items.len - 1;
        const at: ui.Rect = .{ .x = view.menu_at.x, .y = view.menu_at.y, .w = 0, .h = 0 };
        const open = &view.menu_open;
        const chosen = kit.menu(c, "menu", open, at, items[0..count], .{}) orelse return;
        view.action = switch (chosen) {
            0 => .show_in_finder,
            1 => .copy_path,
            3 => .ask_delete,
            4 => .remove_download,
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
                const path = browser.selected_path(&buffer) orelse return;
                view.menu_open = true;
                view.menu_in_cloud = mac.is_in_cloud(path);
            },
            .show_in_finder => {
                const path = browser.selected_path(&buffer) orelse return;
                nanoui.shell.showInFolder(path);
            },
            .copy_path => {
                const path = browser.selected_path(&buffer) orelse return;
                nanoui.clipboard.writeText(path);
            },
            .scan => if (view.deletion.state != .working) start_scan(view.scan),
            .scan_as_root => if (view.deletion.state != .working) {
                start_admin_scan(view.scan, view.deletion.io);
            },
            .open_access_settings => mac.open_access_settings(),
            .first_scan => {
                view.needs_access = false;
                start_scan(view.scan);
            },
            .ask_delete => if (view.pick_selected()) view.deletion.ask(),
            .remove_download => if (view.pick_selected()) {
                view.deletion.state = .asking;
                view.deletion.start(.remove_download);
            },
            .delete => |method| view.deletion.start(method),
            .close_dialog => view.deletion.close(),
            .page, .tick_item, .tick_group, .fold, .show_item, .copy_command => {
                view.perform_clean(action);
            },
            .clean => view.pick_ticked(),
            .empty_trash => view.pick_trash(),
        }
    }

    /// The part of `perform` for the Clean Up page.
    fn perform_clean(view: *View, action: Action) void {
        const items = view.cleaner.list.all();
        switch (action) {
            .page => |page| view.page = page,
            .tick_item => |index| {
                const ticked = !items[index].ticked;
                for (view.cleaner.list.run(index)) |*item| {
                    item.ticked = ticked;
                    item.chosen = true;
                }
            },
            .tick_group => |asked| for (view.cleaner.list.of_group(asked[0])) |*item| {
                // What is in use has to be ticked by itself.
                item.ticked = asked[1] and !item.in_use;
                item.chosen = true;
            },
            .fold => |group| view.folded.toggle(group),
            .show_item => |index| view.show_item(&items[index]),
            .copy_command => |index| {
                nanoui.clipboard.writeText(clean_rules.commands[index].command);
                view.copied = index;
            },
            else => unreachable,
        }
    }

    fn show_item(view: *View, item: *const clean.Suggestion) void {
        const tree = view.browser.tree();
        const folder = tree.find(item.volume, item.folder_id) orelse return;
        const name = std.fs.path.basename(view.cleaner.list.path(item));
        const node = tree.find_in(folder, item.id, name) orelse return;
        view.page = .map;
        view.browser.open(folder);
        view.browser.select_node(node);
    }

    /// Asks whether to delete what is ticked.
    fn pick_ticked(view: *View) void {
        const cleaner = view.cleaner;
        if (view.scan.running() or view.deletion.state == .working) return;
        // An app may have been opened since the suggestions were made.
        cleaner.check_running();
        view.deletion.clear();
        for (cleaner.list.all()) |*item| {
            if (!item.ticked) continue;
            view.deletion.add(.{
                .volume = item.volume,
                .id = item.id,
                .folder_id = item.folder_id,
                .bytes = item.bytes,
            }, cleaner.list.path(item)) catch break;
        }
        if (view.deletion.targets_count > 0) view.deletion.ask();
    }

    /// Asks whether to delete what is in the Trash, for good.
    fn pick_trash(view: *View) void {
        if (view.scan.running() or view.deletion.state == .working) return;
        const home = guard.home_path() orelse return;
        var buffer: PathBuffer = undefined;
        const path = std.mem.printSentinel(&buffer, "{s}/.Trash", .{home}, 0) catch return;
        const trash = view.scan.find_path(path) orelse return;
        view.deletion.clear();
        view.deletion.add_contents(trash, path) catch {
            // best effort: what did not fit is there for the next time.
        };
        if (view.deletion.targets_count > 0) view.deletion.ask();
    }

    /// Makes the selected thing the one to delete. False when it cannot be.
    fn pick_selected(view: *View) bool {
        const browser = view.browser;
        if (view.scan.running() or browser.selected_is_macos()) return false;
        if (view.deletion.state == .working) return false;
        var buffer: PathBuffer = undefined;
        const path = browser.selected_path(&buffer) orelse return false;
        const nodes = browser.tree().nodes;
        const node = browser.selected_node;
        const folder = if (node != none) nodes[node].parent else browser.folder;
        const bytes = if (node != none)
            nodes[node].total_bytes
        else
            browser.row_item(&browser.rows[browser.selected_row]).?.bytes;
        view.deletion.clear();
        view.deletion.add(.{
            .volume = browser.selected.?.volume,
            .id = browser.selected.?.id,
            .folder_id = nodes[folder].id,
            .bytes = bytes,
        }, path) catch return false;
        return true;
    }
};

/// Reads the disk on a thread of its own, unless one is at it.
pub fn start_scan(scan: *Scan) void {
    if (scan.running()) return;
    scan.phase = .sweeping;
    scan.trouble = "";
    const thread = std.Thread.spawn(.{}, scan_disk, .{scan}) catch {
        scan.phase = .failed;
        return;
    };
    thread.detach();
}

/// The same as root, in another process. Until it is done the last tree shows.
fn start_admin_scan(scan: *Scan, io: std.Io) void {
    if (scan.running()) return;
    scan.trouble = "";
    const thread = std.Thread.spawn(.{}, scan_as_root, .{ scan, io }) catch {
        scan.trouble = "The administrator scan did not work";
        return;
    };
    thread.detach();
    scan.phase = .sweeping;
    scan.elsewhere = 0;
    scan.growing_started_s = darwin.time(null);
}

fn scan_as_root(scan: *Scan, io: std.Io) void {
    const activity = mac.Activity.begin("Reading the disk");
    defer activity.end();
    const trouble = if (admin.run(scan, io)) "" else |err| switch (err) {
        error.Canceled => "",
        error.Refused => "macOS did not allow the administrator scan",
        error.Failed => "The administrator scan did not work",
    };
    scan.lock.lock();
    defer scan.lock.unlock();
    scan.elsewhere = null;
    scan.phase = if (scan.found) .done else .failed;
    scan.trouble = trouble;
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
