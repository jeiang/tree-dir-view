//! What is on the disk: folders and large files, each with the space that it
//! and everything below it takes.
//!
//! A sweep's records come in the order of their IDs, so a folder can be filled
//! before its own record says what it is called and where it belongs. Until
//! then it has no parent, and its totals wait in it.
const std = @import("std");
const assert = std.debug.assert;
const constants = @import("constants.zig");
const darwin = @import("darwin.zig");
const Disk = @import("disk.zig").Disk;
const entry_module = @import("entry.zig");
const Entry = entry_module.Entry;
const memory = @import("memory.zig");
const Totals = @import("measure.zig").Totals;
const release = memory.release;
const reserve = memory.reserve;
const Records = entry_module.Records;

pub const none = std.math.maxInt(u32);
/// The disk: the data volume's root, which holds the other volumes too.
pub const root = 0;
/// A sweep's ID for the root folder of every APFS volume.
pub const volume_root_id = 2;

pub const Node = struct {
    /// The volume's number for it. Hard links to one file share theirs.
    id: u64 = 0,
    /// The space it and everything below it takes.
    total_bytes: u64 = 0,
    /// The part of that in the files directly in a folder.
    own_bytes: u64 = 0,
    /// The length of what is only in the cloud, at or below it.
    cloud_bytes: u64 = 0,
    parent: u32 = none,
    first_child: u32 = none,
    next_sibling: u32 = none,
    /// Files and folders below it.
    items_count: u32 = 0,
    /// When something at or below it last changed.
    newest_s: u32 = 0,
    /// Entries that the folder says it has and no record came for.
    entries_missing: i32 = 0,
    name_offset: u32 = 0,
    name_size: u16 = 0,
    volume: u8 = 0,
    traits: Traits,

    pub const Traits = packed struct(u8) {
        kind: Kind,
        /// Its own record came.
        known: bool = false,
        /// Its contents are only in the cloud.
        dataless: bool = false,
        /// macOS lets nobody delete it.
        protected: bool = false,
        /// Marked as not to be moved, as the folder a disk image is grafted onto is.
        pinned: bool = false,
        unused: u1 = 0,
    };

    pub const Kind = enum(u3) {
        disk,
        volume,
        /// The small volumes macOS keeps for itself, together.
        support,
        folder,
        file,
        /// What is used and cannot be seen.
        hidden,
    };

    /// Whether it is a place in the file system, with a path.
    pub fn is_place(node: *const Node) bool {
        return node.traits.kind != .support and node.traits.kind != .hidden;
    }

    /// Whether the folder has entries and none of them could be read.
    pub fn unreadable(node: *const Node) bool {
        return node.traits.kind == .folder and !node.traits.dataless and
            node.entries_missing > 0 and node.items_count == 0;
    }
};

/// The IDs a thread is responsible for: records outside are another's.
pub const Range = struct {
    first: u64 = 0,
    end: u64 = id_end,

    /// APFS keeps an object's ID in 60 bits.
    const id_end = 1 << 60;
};

const FolderMap = std.HashMapUnmanaged(u64, u32, IdContext, 80);

const IdContext = struct {
    pub fn hash(_: IdContext, id: u64) u64 {
        const mixed = id *% 0xbf58_476d_1ce4_e5b9;
        return mixed ^ (mixed >> 32);
    }
    pub fn eql(_: IdContext, a: u64, b: u64) bool {
        return a == b;
    }
};

/// A change to a folder's totals, and so to those of the folders above it.
const Delta = struct {
    bytes: i64 = 0,
    cloud_bytes: i64 = 0,
    items: i64 = 0,
    newest_s: u32 = 0,
};

pub const Error = error{ Malformed, OutOfMemory };

pub const Tree = struct {
    nodes: []Node,
    nodes_count: u32,
    names: []u8,
    names_size: u32,
    /// Each volume's folders by ID, while it is being swept.
    folders: [constants.volumes_max]FolderMap,

    pub fn init(tree: *Tree) error{OutOfMemory}!void {
        const nodes = try reserve(Node, constants.nodes_max);
        errdefer release(Node, nodes);
        tree.* = .{
            .nodes = nodes,
            .nodes_count = 0,
            .names = try reserve(u8, constants.names_bytes_max),
            .names_size = 0,
            .folders = @splat(.empty),
        };
    }

    pub fn deinit(tree: *Tree) void {
        tree.forget_ids();
        release(Node, tree.nodes);
        release(u8, tree.names);
        tree.* = undefined;
    }

    /// Gives back what only a sweep needs.
    pub fn forget_ids(tree: *Tree) void {
        for (&tree.folders) |*map| {
            map.deinit(std.heap.c_allocator);
            map.* = .empty;
        }
    }

    pub fn name(tree: *const Tree, index: u32) []const u8 {
        const node = &tree.nodes[index];
        assert(node.name_offset + node.name_size <= tree.names_size);
        return tree.names[node.name_offset..][0..node.name_size];
    }

    /// The disk, and below it a node for each other volume.
    pub fn plant(tree: *Tree, disk: *const Disk) Error!void {
        assert(tree.nodes_count == 0);
        const volumes = disk.volumes[0..disk.volumes_count];
        assert(volumes[0].role == .data);
        _ = try tree.add_root(disk.name.slice());
        var support: u32 = none;
        for (volumes, 0..) |*volume, number| {
            const map = &tree.folders[number];
            try map.ensureTotalCapacity(std.heap.c_allocator, volume.folders_count + 1);
            const index = switch (volume.role) {
                .data => root,
                .system => try tree.add_child(root, .volume, "macOS"),
                .other => try tree.add_child(root, .volume, volume.name.slice()),
                .support => at: {
                    if (support == none) {
                        support = try tree.add_child(root, .support, "Swap, startup and recovery");
                    }
                    break :at try tree.add_child(support, .volume, volume.name.slice());
                },
            };
            tree.nodes[index].id = volume_root_id;
            tree.nodes[index].volume = @intCast(number);
            map.putAssumeCapacity(volume_root_id, index);
        }
        assert(tree.nodes_count > 0);
    }

    /// The disk itself, in an empty tree.
    pub fn add_root(tree: *Tree, called: []const u8) Error!u32 {
        assert(tree.nodes_count == 0);
        return tree.add_node(.disk, called);
    }

    fn add_node(tree: *Tree, kind: Node.Kind, called: []const u8) Error!u32 {
        if (tree.nodes_count == tree.nodes.len) return error.OutOfMemory;
        const index = tree.nodes_count;
        tree.nodes[index] = .{ .traits = .{ .kind = kind, .known = true } };
        try tree.set_name(index, called);
        tree.nodes_count += 1;
        return index;
    }

    pub fn add_child(tree: *Tree, parent: u32, kind: Node.Kind, called: []const u8) Error!u32 {
        const index = try tree.add_node(kind, called);
        tree.link(index, parent);
        return index;
    }

    fn set_name(tree: *Tree, index: u32, called: []const u8) Error!void {
        if (called.len > constants.name_bytes_max) return error.Malformed;
        if (tree.names.len - tree.names_size < called.len) return error.OutOfMemory;
        @memcpy(tree.names[tree.names_size..][0..called.len], called);
        tree.nodes[index].name_offset = tree.names_size;
        tree.nodes[index].name_size = @intCast(called.len);
        tree.names_size += @intCast(called.len);
    }

    /// The folder with an ID, made if no record has mentioned it yet.
    fn folder_at(tree: *Tree, volume: u8, id: u64) Error!u32 {
        const found = try tree.folders[volume].getOrPut(std.heap.c_allocator, id);
        if (found.found_existing) return found.value_ptr.*;
        errdefer _ = tree.folders[volume].remove(id);
        const index = try tree.add_node(.folder, "");
        tree.nodes[index].id = id;
        tree.nodes[index].volume = volume;
        tree.nodes[index].traits.known = false;
        found.value_ptr.* = index;
        return index;
    }

    /// Takes a sweep's records of the objects in `range`.
    pub fn apply(tree: *Tree, volume: u8, records: *Records, range: Range) Error!void {
        var run: Run = .{};
        var run_id: u64 = 0;
        while (try records.next()) |entry| {
            if (entry.id < range.first) continue;
            if (entry.id >= range.end) continue;
            if (entry.kind == .folder) {
                try tree.put_folder(volume, &entry);
                continue;
            }
            // Files made together have neighbouring IDs, so mostly one folder.
            if (run.folder == none or run_id != entry.parent_id) {
                tree.finish(&run);
                run = .{ .folder = try tree.folder_at(volume, entry.parent_id) };
                run_id = entry.parent_id;
            }
            try tree.put_file(&run, &entry);
        }
        tree.finish(&run);
    }

    fn put_folder(tree: *Tree, volume: u8, entry: *const Entry) Error!void {
        const index = try tree.folder_at(volume, entry.id);
        const node = &tree.nodes[index];
        if (node.traits.known) return;
        node.traits.known = true;
        node.traits.dataless = entry.dataless();
        node.traits.protected = darwin.is_protected(entry.flags);
        node.traits.pinned = entry.flags & darwin.file_flag.no_unlink != 0;
        node.entries_missing += @intCast(@min(entry.entries_count, std.math.maxInt(i31)));
        node.newest_s = @max(node.newest_s, entry.modified_s);
        try tree.set_name(index, entry.name);
        tree.link(index, try tree.folder_at(volume, entry.parent_id));
    }

    /// Files found one after the other in a folder, added to it at once.
    const Run = struct {
        folder: u32 = none,
        own_bytes: u64 = 0,
        files_count: u31 = 0,
        delta: Delta = .{},
    };

    fn put_file(tree: *Tree, run: *Run, entry: *const Entry) Error!void {
        assert(entry.kind != .folder);
        const share = entry.share_bytes();
        if (share >= constants.detail_bytes_min) {
            const index = try tree.add_node(.file, entry.name);
            const node = &tree.nodes[index];
            node.id = entry.id;
            node.volume = tree.nodes[run.folder].volume;
            node.total_bytes = share;
            node.newest_s = entry.modified_s;
            node.traits.protected = darwin.is_protected(entry.flags);
            tree.nodes[run.folder].own_bytes += share;
            tree.link(index, run.folder);
            return;
        }
        run.own_bytes += share;
        run.files_count += 1;
        run.delta.bytes += @intCast(share);
        if (entry.dataless()) run.delta.cloud_bytes += @intCast(entry.length_bytes);
        run.delta.items += 1;
        run.delta.newest_s = @max(run.delta.newest_s, entry.modified_s);
    }

    fn finish(tree: *Tree, run: *const Run) void {
        if (run.files_count == 0) return;
        tree.nodes[run.folder].own_bytes += run.own_bytes;
        tree.nodes[run.folder].entries_missing -= run.files_count;
        tree.add(run.folder, &run.delta);
    }

    fn link(tree: *Tree, child: u32, parent: u32) void {
        const node = &tree.nodes[child];
        assert(node.parent == none);
        // A folder that moved during the scan can seem to be inside itself.
        // Unlinked, it counts as not readable.
        if (tree.is_within(parent, child)) return;
        node.parent = parent;
        node.next_sibling = tree.nodes[parent].first_child;
        tree.nodes[parent].first_child = child;
        tree.nodes[parent].entries_missing -= 1;
        const delta = tree.weight(child);
        tree.add(parent, &delta);
    }

    /// What a node adds to the folder it is in.
    fn weight(tree: *const Tree, index: u32) Delta {
        const node = &tree.nodes[index];
        return .{
            .bytes = @intCast(node.total_bytes),
            .cloud_bytes = @intCast(node.cloud_bytes),
            .items = @as(i64, node.items_count) + 1,
            .newest_s = node.newest_s,
        };
    }

    fn add(tree: *Tree, folder: u32, delta: *const Delta) void {
        var at = folder;
        for (0..constants.depth_max) |_| {
            if (at == none) return;
            const node = &tree.nodes[at];
            node.total_bytes = apply_delta(u64, node.total_bytes, delta.bytes);
            node.cloud_bytes = apply_delta(u64, node.cloud_bytes, delta.cloud_bytes);
            node.items_count = apply_delta(u32, node.items_count, delta.items);
            node.newest_s = @max(node.newest_s, delta.newest_s);
            at = node.parent;
        }
    }

    /// Counts in a node what no node in it stands for.
    pub fn count_in(
        tree: *Tree,
        index: u32,
        bytes: u64,
        cloud_bytes: u64,
        items_count: u32,
        newest_s: u32,
    ) void {
        tree.add(index, &.{
            .bytes = @intCast(bytes),
            .cloud_bytes = @intCast(cloud_bytes),
            .items = items_count,
            .newest_s = newest_s,
        });
    }

    /// Gives a node bytes that no file below it accounts for.
    pub fn add_bytes(tree: *Tree, index: u32, bytes: u64) void {
        tree.add(index, &.{ .bytes = @intCast(bytes) });
    }

    pub fn is_within(tree: *const Tree, index: u32, folder: u32) bool {
        var at = index;
        for (0..constants.depth_max) |_| {
            if (at == folder) return true;
            if (at == none) return false;
            at = tree.nodes[at].parent;
        }
        return true;
    }

    /// Drops what is known of the files directly in a folder, for `recount` to
    /// say anew.
    pub fn clear_files(tree: *Tree, folder: u32) void {
        const node = &tree.nodes[folder];
        var files = tree.weight(folder);
        files.items -= 1;
        files.newest_s = 0;
        var link_to = &node.first_child;
        var at = node.first_child;
        while (at != none) {
            const child = &tree.nodes[at];
            if (child.traits.kind == .file) {
                link_to.* = child.next_sibling;
            } else {
                files.bytes -= @intCast(child.total_bytes);
                files.cloud_bytes -= @intCast(child.cloud_bytes);
                files.items -= @as(i64, child.items_count) + 1;
                link_to = &child.next_sibling;
            }
            at = child.next_sibling;
        }
        assert(files.bytes >= 0);
        node.own_bytes = 0;
        node.entries_missing += @intCast(@min(files.items, std.math.maxInt(i31)));
        tree.add(folder, &.{
            .bytes = -files.bytes,
            .cloud_bytes = -files.cloud_bytes,
            .items = -files.items,
        });
    }

    /// Takes the files of a folder's listing, which knows their clones.
    pub fn recount(tree: *Tree, folder: u32, records: *Records) Error!void {
        var run: Run = .{ .folder = folder };
        while (try records.next()) |entry| {
            if (entry.kind != .folder) try tree.put_file(&run, &entry);
        }
        tree.finish(&run);
    }

    /// Whether the clones among a folder's files could change what it takes.
    pub fn worth_recounting(tree: *const Tree, index: u32) bool {
        if (tree.nodes[index].own_bytes < constants.clones_folder_bytes_min) return false;
        return tree.is_within(index, root);
    }

    /// Takes out what is in a folder and leaves the folder. Indexes of what was in
    /// it are void.
    pub fn clear(tree: *Tree, folder: u32) void {
        const node = &tree.nodes[folder];
        const held = tree.weight(folder);
        var at = node.first_child;
        while (at != none) {
            const child = &tree.nodes[at];
            at = child.next_sibling;
            child.parent = none;
            child.next_sibling = none;
        }
        node.first_child = none;
        node.own_bytes = 0;
        tree.add(folder, &.{
            .bytes = -held.bytes,
            .cloud_bytes = -held.cloud_bytes,
            .items = 1 - held.items,
        });
    }

    /// Takes a node out, with everything below it.
    pub fn remove(tree: *Tree, index: u32) void {
        const node = &tree.nodes[index];
        assert(node.parent != none);
        const siblings = &tree.nodes[node.parent];
        var link_to = &siblings.first_child;
        while (link_to.* != index) link_to = &tree.nodes[link_to.*].next_sibling;
        link_to.* = node.next_sibling;
        const delta = tree.weight(index);
        if (node.traits.kind == .file) siblings.own_bytes -|= node.total_bytes;
        tree.add(node.parent, &.{
            .bytes = -delta.bytes,
            .cloud_bytes = -delta.cloud_bytes,
            .items = -delta.items,
        });
        node.parent = none;
        node.next_sibling = none;
    }

    /// Moves a node to another folder, where it is called `called`.
    pub fn move(tree: *Tree, index: u32, folder: u32, called: []const u8) Error!void {
        tree.remove(index);
        try tree.set_name(index, called);
        tree.link(index, folder);
    }

    /// Counts a thing that is no node in its folder.
    pub fn add_small(tree: *Tree, folder: u32, bytes: u64) void {
        tree.add(folder, &.{ .bytes = @intCast(bytes), .items = 1 });
    }

    /// Takes out a thing that is no node in its folder. It can be newer than the
    /// scan and larger than all that was counted there.
    pub fn remove_small(tree: *Tree, folder: u32, bytes: u64) void {
        var small_bytes = tree.nodes[folder].total_bytes;
        var at = tree.nodes[folder].first_child;
        while (at != none) : (at = tree.nodes[at].next_sibling) {
            small_bytes -|= tree.nodes[at].total_bytes;
        }
        tree.add(folder, &.{ .bytes = -@as(i64, @intCast(@min(bytes, small_bytes))), .items = -1 });
    }

    /// Replaces what is known of what is in a node.
    pub fn recount_node(tree: *Tree, index: u32, totals: *const Totals) void {
        tree.clear(index);
        const traits = &tree.nodes[index].traits;
        if (traits.kind == .file) traits.dataless = totals.cloud_bytes > 0;
        tree.add(index, &.{
            .bytes = @intCast(totals.bytes),
            .cloud_bytes = @intCast(totals.cloud_bytes),
            .items = @as(i64, @intCast(totals.items_count)) - 1,
        });
    }

    /// Copies what is large enough to show, so that the rest can be given back.
    pub fn copy_details(tree: *Tree, source: *const Tree) Error!void {
        assert(tree.nodes_count == 0);
        const map = try reserve(u32, source.nodes_count);
        defer release(u32, map);
        var walk: Walk = .{ .tree = source };
        while (walk.next()) |index| {
            const node = &source.nodes[index];
            const large = node.total_bytes >= constants.detail_bytes_min or
                node.cloud_bytes >= constants.detail_bytes_min;
            const thing = node.traits.kind == .folder or node.traits.kind == .file;
            if (thing and !large and !node.unreadable()) {
                walk.skip_below();
                continue;
            }
            const copy = try tree.add_node(node.traits.kind, source.name(index));
            const place = &tree.nodes[copy];
            const name_offset = place.name_offset;
            place.* = node.*;
            place.name_offset = name_offset;
            place.first_child = none;
            place.next_sibling = none;
            map[index] = copy;
            if (index == root) continue;
            // The walk shows a folder before what is in it.
            place.parent = map[node.parent];
            place.next_sibling = tree.nodes[place.parent].first_child;
            tree.nodes[place.parent].first_child = copy;
        }
        assert(tree.nodes_count > 0);
    }

    /// What has this number and name in a folder.
    pub fn find_in(tree: *const Tree, folder: u32, id: u64, called: []const u8) ?u32 {
        var at = tree.nodes[folder].first_child;
        while (at != none) : (at = tree.nodes[at].next_sibling) {
            if (tree.nodes[at].id != id) continue;
            if (std.mem.eql(u8, tree.name(at), called)) return at;
        }
        return null;
    }

    /// The folder or volume with this number.
    pub fn find(tree: *const Tree, volume: u8, id: u64) ?u32 {
        var walk: Walk = .{ .tree = tree };
        while (walk.next()) |index| {
            const node = &tree.nodes[index];
            if (node.id != id or node.volume != volume) continue;
            if (node.traits.kind != .file and node.is_place()) return index;
        }
        return null;
    }

    /// Where a node is, as Finder and the shell write it. Null when it is no
    /// place, or too deep for a path.
    pub fn path(
        tree: *const Tree,
        disk: *const Disk,
        index: u32,
        buffer: *PathBuffer,
    ) ?[:0]const u8 {
        if (!tree.nodes[index].is_place()) return null;
        var start: usize = buffer.len - 1;
        buffer[start] = 0;
        var at = index;
        for (0..constants.depth_max) |_| {
            const node = &tree.nodes[at];
            if (node.traits.kind == .volume or node.traits.kind == .disk) break;
            const called = tree.name(at);
            if (start < called.len + 1) return null;
            start -= called.len;
            @memcpy(buffer[start..][0..called.len], called);
            start -= 1;
            buffer[start] = '/';
            at = node.parent;
            if (at == none) return null;
        } else return null;
        const below = buffer[start .. buffer.len - 1];
        const prefix = disk.prefix(tree.nodes[at].volume, below);
        if (start < prefix.len) return null;
        start -= prefix.len;
        @memcpy(buffer[start..][0..prefix.len], prefix);
        if (start == buffer.len - 1) {
            start -= 1;
            buffer[start] = '/';
        }
        return buffer[start .. buffer.len - 1 :0];
    }
};

pub const PathBuffer = [constants.path_bytes_max]u8;

/// Every node below the root and the root itself, a folder before its contents.
pub const Walk = struct {
    tree: *const Tree,
    at: u32 = none,
    started: bool = false,
    skip: bool = false,

    pub fn next(walk: *Walk) ?u32 {
        if (!walk.started) {
            walk.started = true;
            walk.at = root;
            return root;
        }
        if (walk.at == none) return null;
        const nodes = walk.tree.nodes;
        const child = nodes[walk.at].first_child;
        const skip = walk.skip;
        walk.skip = false;
        if (child != none and !skip) {
            walk.at = child;
            return child;
        }
        while (walk.at != none and nodes[walk.at].next_sibling == none) {
            walk.at = nodes[walk.at].parent;
        }
        if (walk.at == none) return null;
        walk.at = nodes[walk.at].next_sibling;
        return walk.at;
    }

    /// Leaves out what is below the node last given.
    pub fn skip_below(walk: *Walk) void {
        assert(walk.started);
        walk.skip = true;
    }
};

fn apply_delta(comptime T: type, value: T, delta: i64) T {
    const change: T = @intCast(@min(@abs(delta), std.math.maxInt(T)));
    return if (delta < 0) value -| change else value +| change;
}

comptime {
    // One cache line. A disk has a million or two of them during a scan.
    assert(@sizeOf(Node) == 64);
}

const testing = std.testing;
const Fixture = @import("fixture.zig").Fixture;
const Listing = @import("listing.zig").Listing;

/// A disk of one volume, for a tree that no volume was swept for.
fn test_disk() Disk {
    var disk: Disk = .{ .volumes_count = 1 };
    disk.volumes[0] = .{
        .name = .of("Data"),
        .path = .of("/System/Volumes/Data"),
        .role = .data,
        .device = 0,
        .used_bytes = 0,
        .items_count = 0,
        .folders_count = 8,
    };
    return disk;
}

fn test_folder(tree: *Tree, id: u64, parent_id: u64, called: []const u8) !void {
    const entry: Entry = .{ .name = called, .kind = .folder, .id = id, .parent_id = parent_id };
    try tree.put_folder(0, &entry);
}

fn test_file(tree: *Tree, parent_id: u64, bytes: u64) !void {
    var run: Tree.Run = .{ .folder = try tree.folder_at(0, parent_id) };
    try tree.put_file(&run, &.{ .name = "f", .kind = .file, .allocated_bytes = bytes });
    tree.finish(&run);
}

test "contents seen before their folder count for every folder above" {
    const disk = test_disk();
    var tree: Tree = undefined;
    try tree.init();
    defer tree.deinit();
    try tree.plant(&disk);

    // Root > outer > inner > files, told from the inside out.
    try test_file(&tree, 30, 4096);
    try test_file(&tree, 30, 3 << 20);
    try test_folder(&tree, 30, 20, "inner");
    try testing.expectEqual(@as(u64, 0), tree.nodes[root].total_bytes);
    try test_folder(&tree, 20, volume_root_id, "outer");
    try testing.expectEqual(@as(u64, 4096 + (3 << 20)), tree.nodes[root].total_bytes);
    try testing.expectEqual(@as(u32, 4), tree.nodes[root].items_count);

    // Two folders that moved during the scan and seem to hold each other.
    try test_folder(&tree, 50, 60, "a");
    try test_folder(&tree, 60, 50, "b");
    try testing.expectEqual(@as(u32, 4), tree.nodes[root].items_count);

    var details: Tree = undefined;
    try details.init();
    defer details.deinit();
    try details.copy_details(&tree);
    const outer = details.nodes[root].first_child;
    try testing.expectEqualStrings("outer", details.name(outer));
    try testing.expectEqual(@as(u32, 4), details.nodes_count);

    var buffer: PathBuffer = undefined;
    const inner = details.nodes[outer].first_child;
    const inner_path = details.path(&disk, inner, &buffer).?;
    try testing.expectEqualStrings("/System/Volumes/Data/outer/inner", inner_path);
    // A file that the scan never saw is deleted.
    details.remove_small(inner, 1 << 40);
    try testing.expectEqual(@as(u64, 3 << 20), details.nodes[root].total_bytes);
    details.remove(inner);
    try testing.expectEqual(@as(u64, 0), details.nodes[root].total_bytes);
    try testing.expectEqual(@as(u32, 1), details.nodes[root].items_count);

    // What is taken out is not asked for its clones, which would count it again.
    const taken = tree.find(0, 30).?;
    try testing.expect(tree.worth_recounting(taken));
    tree.clear(tree.find(0, 20).?);
    try testing.expect(!tree.worth_recounting(taken));
    try testing.expectEqual(@as(u64, 0), tree.nodes[root].total_bytes);
}

test "links and clones of one file take its space once" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const file_bytes = 3 << 20;
    try fixture.write("file", file_bytes);
    try fixture.clone("file", "clone");
    try fixture.link("file", "link");
    // Neither its target's size nor its own length count for a symlink.
    try fixture.symlink("file", "symlink");
    var path_buffer: PathBuffer = undefined;
    const sparse_fd = std.c.open(fixture.path("sparse", &path_buffer), .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
    }, @as(c_uint, 0o600));
    try testing.expectEqual(@as(c_int, 0), std.c.ftruncate(sparse_fd, 1 << 40));
    _ = std.c.close(sparse_fd);

    const disk = test_disk();
    var tree: Tree = undefined;
    try tree.init();
    defer tree.deinit();
    try tree.plant(&disk);
    var buffer: [constants.listing_buffer_bytes]u8 align(8) = undefined;
    // Twice: a second look replaces the first.
    for (0..2) |_| {
        var listing = try Listing.open(fixture.path("", &path_buffer), &buffer);
        defer listing.close();
        tree.clear_files(root);
        while (try listing.next()) |found| {
            var records = found;
            try tree.recount(root, &records);
        }
        try testing.expectEqual(@as(u64, file_bytes), tree.nodes[root].total_bytes);
        try testing.expectEqual(@as(u32, 5), tree.nodes[root].items_count);
    }
}
