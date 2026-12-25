//! The folder on screen: what is in it, the largest first, and what is selected.
//! For the main thread, which holds the scan's lock meanwhile.
const std = @import("std");
const assert = std.debug.assert;
const ui = @import("nanoui").ui;
const constants = @import("constants.zig");
const contents_module = @import("contents.zig");
const Contents = contents_module.Contents;
const memory = @import("memory.zig");
const Scan = @import("scan.zig").Scan;
const tree_module = @import("tree.zig");
const none = tree_module.none;
const PathBuffer = tree_module.PathBuffer;
const Tree = tree_module.Tree;
const Layout = @import("treemap.zig").Layout;

const rows_max = 2 * constants.contents_max;

/// Something in the folder: a node of the tree, one of the items just read of
/// it, or both.
pub const Row = struct {
    bytes: u64,
    /// The length of what is only in the cloud.
    cloud_bytes: u64,
    node: u32 = none,
    item: u32 = none,
};

/// What finds a thing again after the tree changed.
pub const Key = struct {
    id: u64,
    /// Links to one file share its ID.
    name_hash: u64,
    volume: u8,

    fn of(volume: u8, id: u64, name: []const u8) Key {
        return .{ .id = id, .name_hash = std.hash.Wyhash.hash(0, name), .volume = volume };
    }
};

pub const Browser = struct {
    scan: *Scan,
    contents: Contents,
    rows: []Row,
    rows_count: u32,
    layout: Layout,
    arranged: bool,
    /// The number of each block's color, which it keeps while sizes change.
    tints: std.AutoHashMapUnmanaged(Key, u8),
    by_name: std.StringHashMapUnmanaged(u32),

    folder: u32,
    folder_key: Key,
    selected: ?Key,
    /// Where the selected thing is now. It can be deeper than this folder, and
    /// then its row is that of the folder it is in.
    selected_node: u32,
    selected_row: u32,
    /// The list has yet to scroll to the selected row.
    reveal: bool,

    /// Of the tree that the indexes above are for.
    generation: u32,
    stale: bool,
    refreshed_at: f64,

    /// Colors to choose from.
    pub const tints_max = 10;

    pub fn init(browser: *Browser, scan: *Scan, wake: *const fn () void) error{OutOfMemory}!void {
        browser.* = .{
            .scan = scan,
            .contents = undefined,
            .rows = try memory.reserve(Row, rows_max),
            .rows_count = 0,
            .layout = .{},
            .arranged = false,
            .tints = .empty,
            .by_name = .empty,
            .folder = tree_module.root,
            .folder_key = .of(0, tree_module.volume_root_id, ""),
            .selected = null,
            .selected_node = none,
            .selected_row = none,
            .reveal = false,
            .generation = 0,
            .stale = true,
            .refreshed_at = 0,
        };
        try browser.contents.init(wake);
    }

    pub fn tree(browser: *const Browser) *Tree {
        return browser.scan.visible().?;
    }

    pub fn all_rows(browser: *const Browser) []const Row {
        return browser.rows[0..browser.rows_count];
    }

    pub fn row_item(browser: *const Browser, row: *const Row) ?*const contents_module.Item {
        if (row.item == none) return null;
        return &browser.contents.list.all()[row.item];
    }

    pub fn row_name(browser: *const Browser, row: *const Row) []const u8 {
        if (row.node != none) return browser.tree().name(row.node);
        return browser.contents.list.name(browser.row_item(row).?);
    }

    pub fn key_of(browser: *const Browser, node: u32) Key {
        const at = &browser.tree().nodes[node];
        return .of(at.volume, at.id, browser.tree().name(node));
    }

    fn row_key(browser: *const Browser, row: *const Row) Key {
        if (row.node != none) return browser.key_of(row.node);
        const item = browser.row_item(row).?;
        const volume = browser.tree().nodes[browser.folder].volume;
        return .of(volume, item.id, browser.contents.list.name(item));
    }

    /// Brings what is shown up to date with the tree and the folder.
    pub fn refresh(browser: *Browser, now: f64) void {
        if (browser.generation != browser.scan.generation) {
            browser.generation = browser.scan.generation;
            browser.stale = true;
            browser.rows_count = 0;
            if (browser.find(browser.folder_key)) |folder| {
                browser.folder = folder;
                if (browser.selected_node != none) {
                    browser.selected_node = browser.find(browser.selected.?) orelse none;
                    // What went to the Trash is found there.
                    const here = browser.selected_node != none and
                        browser.tree().is_within(browser.selected_node, folder);
                    if (!here) browser.select_nothing();
                }
                browser.read_folder();
            } else browser.open(tree_module.root);
        }
        if (browser.contents.take()) browser.stale = true;
        const growing = !browser.scan.found;
        if (growing and now - browser.refreshed_at >= constants.refresh_s) browser.stale = true;
        if (!browser.stale) return;
        browser.stale = false;
        browser.refreshed_at = now;
        browser.arranged = false;
        browser.build_rows();
        browser.find_selected();
    }

    fn find(browser: *const Browser, key: Key) ?u32 {
        var walk: tree_module.Walk = .{ .tree = browser.tree() };
        while (walk.next()) |index| {
            if (browser.tree().nodes[index].id != key.id) continue;
            if (std.meta.eql(browser.key_of(index), key)) return index;
        }
        return null;
    }

    fn build_rows(browser: *Browser) void {
        const nodes = browser.tree().nodes;
        const items = browser.contents.list.all();
        browser.rows_count = 0;
        browser.by_name.clearRetainingCapacity();
        var at = nodes[browser.folder].first_child;
        while (at != none) : (at = nodes[at].next_sibling) {
            const node = &nodes[at];
            const row: Row = .{
                .bytes = node.total_bytes,
                .cloud_bytes = node.cloud_bytes,
                .node = at,
            };
            const index = browser.add_row(row) orelse break;
            const thing = node.traits.kind == .folder or node.traits.kind == .file;
            if (items.len == 0 or !thing) continue;
            // best effort: without it the thing has two rows.
            browser.by_name.put(std.heap.c_allocator, browser.tree().name(at), index) catch {};
        }
        for (items, 0..) |*item, index| {
            if (browser.by_name.get(browser.contents.list.name(item))) |row| {
                browser.rows[row].item = @intCast(index);
                continue;
            }
            // A folder that is no node is smaller than those that are.
            const small = item.kind == .folder;
            _ = browser.add_row(.{
                .bytes = if (small) constants.detail_bytes_min - 1 else item.bytes,
                .cloud_bytes = if (item.dataless and !small) item.length_bytes else 0,
                .item = @intCast(index),
            }) orelse break;
        }
        std.mem.sortUnstable(Row, browser.rows[0..browser.rows_count], browser, before);
    }

    fn add_row(browser: *Browser, row: Row) ?u32 {
        if (browser.rows_count == browser.rows.len) return null;
        browser.rows[browser.rows_count] = row;
        browser.rows_count += 1;
        return browser.rows_count - 1;
    }

    fn before(browser: *const Browser, a: Row, b: Row) bool {
        if (a.bytes != b.bytes) return a.bytes > b.bytes;
        if (a.cloud_bytes != b.cloud_bytes) return a.cloud_bytes > b.cloud_bytes;
        return std.mem.lessThan(u8, browser.row_name(&a), browser.row_name(&b));
    }

    fn find_selected(browser: *Browser) void {
        browser.selected_row = none;
        const key = browser.selected orelse return;
        const nodes = browser.tree().nodes;
        var top: u32 = none;
        if (browser.selected_node != none) {
            // Asking for clones gives the files of a folder new nodes.
            var at = nodes[nodes[browser.selected_node].parent].first_child;
            while (at != none) : (at = nodes[at].next_sibling) {
                if (nodes[at].id == key.id and std.meta.eql(browser.key_of(at), key)) break;
            }
            browser.selected_node = at;
            if (at == none) browser.selected = null;
            while (at != none and at != browser.folder) : (at = nodes[at].parent) top = at;
        }
        for (browser.all_rows(), 0..) |*row, index| {
            const same = if (top != none)
                row.node == top
            else if (browser.row_item(row)) |item|
                item.id == key.id and std.meta.eql(browser.row_key(row), key)
            else
                false;
            if (same) browser.selected_row = @intCast(index);
        }
        const lost = browser.selected_node == none and browser.selected_row == none;
        if (lost and !browser.contents.waiting()) browser.selected = null;
    }

    /// Divides an area among what is in the folder, unless it already is.
    pub fn arrange(browser: *Browser, size: ui.Size) void {
        const layout = &browser.layout;
        if (browser.arranged and std.meta.eql(layout.size, size)) return;
        browser.arranged = true;
        layout.build(browser.tree(), browser.folder, size);
        for (layout.blocks[0..layout.count]) |*block| {
            // A block comes after the one it is in.
            if (block.parent != none) {
                block.tint = layout.blocks[block.parent].tint;
            } else if (block.node != none and !browser.is_hidden(block.node)) {
                block.tint = browser.give_tint(browser.key_of(block.node));
            }
        }
    }

    fn give_tint(browser: *Browser, key: Key) u8 {
        const next: u8 = @intCast(browser.tints.count() % tints_max);
        const found = browser.tints.getOrPut(std.heap.c_allocator, key) catch return next;
        if (!found.found_existing) found.value_ptr.* = next;
        return found.value_ptr.*;
    }

    /// The color a row shares with its block; null when it has none.
    pub fn row_tint(browser: *const Browser, row: *const Row) ?u8 {
        if (row.node == none) return null;
        return browser.tints.get(browser.key_of(row.node));
    }

    pub fn is_hidden(browser: *const Browser, node: u32) bool {
        return browser.tree().nodes[node].traits.kind == .hidden;
    }

    pub fn can_open(browser: *const Browser, node: u32) bool {
        const kind = browser.tree().nodes[node].traits.kind;
        return kind != .file and kind != .hidden;
    }

    pub fn open(browser: *Browser, node: u32) void {
        assert(browser.can_open(node));
        browser.folder = node;
        browser.folder_key = browser.key_of(node);
        browser.select_nothing();
        browser.reveal = false;
        // Its rows can be of items that are about to go.
        browser.rows_count = 0;
        browser.contents.clear();
        browser.tints.clearRetainingCapacity();
        browser.stale = true;
        browser.read_folder();
    }

    /// Asks for what is in the folder now.
    pub fn read_folder(browser: *Browser) void {
        var buffer: PathBuffer = undefined;
        const disk = &browser.scan.disk;
        // `/` shows macOS's volume, with folders of the disk's in it.
        const path = if (browser.folder == tree_module.root)
            std.mem.printSentinel(&buffer, "{s}", .{disk.volumes[0].path.slice()}, 0) catch return
        else
            browser.tree().path(disk, browser.folder, &buffer) orelse return;
        browser.contents.request(path);
    }

    /// Goes to the folder this one is in, and selects this one there.
    pub fn up(browser: *Browser) void {
        const from = browser.folder;
        const parent = browser.tree().nodes[from].parent;
        if (parent == none) return;
        browser.open(parent);
        browser.select_node(from);
    }

    fn select_nothing(browser: *Browser) void {
        browser.selected = null;
        browser.selected_node = none;
        browser.selected_row = none;
    }

    pub fn select_node(browser: *Browser, node: u32) void {
        browser.selected = browser.key_of(node);
        browser.selected_node = node;
        browser.reveal = true;
        browser.find_selected();
    }

    pub fn select_row(browser: *Browser, index: u32) void {
        const row = &browser.rows[index];
        browser.selected = browser.row_key(row);
        browser.selected_node = row.node;
        browser.selected_row = index;
        browser.reveal = true;
    }

    /// Moves the selection in the list.
    pub fn step(browser: *Browser, rows: i32) void {
        if (browser.rows_count == 0) return;
        const last: i64 = browser.rows_count - 1;
        const from: i64 = browser.selected_row;
        const to = if (browser.selected_row == none) 0 else std.math.clamp(from + rows, 0, last);
        browser.select_row(@intCast(to));
    }

    /// Whether macOS keeps the selected thing for itself.
    pub fn selected_is_macos(browser: *const Browser) bool {
        if (browser.selected_node != none) {
            const node = &browser.tree().nodes[browser.selected_node];
            const role = browser.scan.disk.volumes[node.volume].role;
            return node.traits.protected or role == .system or role == .support;
        }
        if (browser.selected_row == none) return false;
        const item = browser.row_item(&browser.rows[browser.selected_row]) orelse return false;
        return item.protected;
    }

    /// Where the selected thing is. Null when it is no place.
    pub fn selected_path(browser: *const Browser, buffer: *PathBuffer) ?[:0]const u8 {
        const shown = browser.tree();
        const disk = &browser.scan.disk;
        if (browser.selected == null) return null;
        if (browser.selected_node != none) return shown.path(disk, browser.selected_node, buffer);
        if (browser.selected_row == none) return null;
        var folder_buffer: PathBuffer = undefined;
        const folder = shown.path(disk, browser.folder, &folder_buffer) orelse return null;
        const name = browser.row_name(&browser.rows[browser.selected_row]);
        const between = if (folder.len == 1) "" else "/";
        const parts = .{ folder, between, name };
        return std.mem.printSentinel(buffer, "{s}{s}{s}", parts, 0) catch null;
    }
};
