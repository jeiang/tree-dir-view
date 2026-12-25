//! The administrator scan. A second tree-dir-view, started as root behind macOS's own
//! password dialog, reads the disk and writes what it found to the first one. It
//! deletes nothing, and opens nothing to write to.
const std = @import("std");
const assert = std.debug.assert;
const constants = @import("constants.zig");
const darwin = @import("darwin.zig");
const Disk = @import("disk.zig").Disk;
const mac = @import("mac.zig");
const memory = @import("memory.zig");
const Scan = @import("scan.zig").Scan;
const tree_module = @import("tree.zig");
const none = tree_module.none;
const Node = tree_module.Node;
const Tree = tree_module.Tree;

/// What the second one is started with.
pub const argument = "--read-disk-for-tree-dir-view";

const greeting = "tree-dir-view disk 1";
/// Holds the longest name that can be announced.
const buffer_bytes = 1 << 16;
/// Far more than any disk holds, and little enough to add up.
const bytes_max = 1 << 62;

const Message = enum(u8) {
    /// How much is done, in thousandths.
    progress = 'p',
    tree = 't',
    failed = 'f',
};

/// The second one's whole work. Its output is the first one's pipe.
pub fn serve(scan: *Scan, io: std.Io) !void {
    var buffer: [buffer_bytes]u8 = undefined;
    var output = std.Io.File.stdout().writerStreaming(io, &buffer);
    const writer = &output.interface;
    try writer.writeAll(greeting);
    try writer.writeInt(i32, std.c.getpid(), .little);
    try writer.flush();
    scan.phase = .sweeping;
    const thread = try std.Thread.spawn(.{}, Scan.run, .{scan});
    thread.detach();
    const pause_ns = constants.refresh_s * std.time.ns_per_s;
    while (true) {
        const pause: std.c.timespec = .{ .sec = 0, .nsec = pause_ns };
        _ = std.c.nanosleep(&pause, null);
        const done: f32 = at: {
            scan.lock.lock();
            defer scan.lock.unlock();
            if (!scan.running()) break;
            break :at scan.progress();
        };
        // This fails, and so ends the work, when nobody listens any more.
        try writer.writeByte(@backingInt(Message.progress));
        try writer.writeInt(u16, @intFromFloat(done * 1000), .little);
        try writer.flush();
    }
    const found = scan.found;
    try writer.writeByte(@backingInt(if (found) Message.tree else Message.failed));
    if (found) try write_tree(writer, &scan.disk, &scan.tree);
    try writer.flush();
}

pub const Error = error{
    /// The user closed the password dialog.
    Canceled,
    Refused,
    Failed,
};

/// The first one's part, on a thread: shows what the second one finds.
pub fn run(scan: *Scan, io: std.Io) Error!void {
    const pipe = try start_as_root();
    var process: i32 = 0;
    defer {
        // Closed first: the other one ends when it can write no more.
        _ = darwin.fclose(pipe);
        if (process > 0) _ = std.c.waitpid(process, null, 0);
    }
    var disk: Disk = undefined;
    disk.load() catch return error.Failed;
    var buffer: [buffer_bytes]u8 = undefined;
    const file: std.Io.File = .{
        .handle = darwin.fileno(pipe),
        .flags = .{ .nonblocking = false },
    };
    var input = file.readerStreaming(io, &buffer);
    var tree: Tree = undefined;
    tree.init() catch return error.Failed;
    receive(scan, &input.interface, &process, &disk, &tree) catch {
        tree.deinit();
        return error.Failed;
    };
    scan.show(&disk, tree);
}

fn receive(
    scan: *Scan,
    reader: *std.Io.Reader,
    process: *i32,
    disk: *const Disk,
    tree: *Tree,
) !void {
    if (!std.mem.eql(u8, try reader.take(greeting.len), greeting)) return error.Malformed;
    process.* = try reader.takeInt(i32, .little);
    while (true) {
        const message = std.enums.fromInt(Message, try reader.takeByte()) orelse {
            return error.Malformed;
        };
        switch (message) {
            .progress => {
                const thousandths: f32 = @floatFromInt(try reader.takeInt(u16, .little));
                scan.lock.lock();
                defer scan.lock.unlock();
                scan.elsewhere = @min(thousandths / 1000, 1);
            },
            .tree => return read_tree(reader, disk, tree),
            .failed => return error.Failed,
        }
    }
}

fn start_as_root() Error!*darwin.CFile {
    var path_buffer: tree_module.PathBuffer = undefined;
    const path = mac.own_path(&path_buffer) orelse return error.Failed;
    var authorization: ?*anyopaque = null;
    if (darwin.AuthorizationCreate(null, null, 0, &authorization) != 0) return error.Refused;
    const allowed = authorization orelse return error.Refused;
    // The password is good for this one scan.
    defer _ = darwin.AuthorizationFree(allowed, darwin.authorization_destroy_rights);

    const right: darwin.AuthorizationItem = .{
        .name = "system.privilege.admin",
        .value_size = path.len,
        .value = path.ptr,
    };
    const words = "tree-dir-view reads the parts of the disk that only an administrator can " ++
        "see. It changes nothing.";
    const prompt: darwin.AuthorizationItem = .{
        .name = "prompt",
        .value_size = words.len,
        .value = words,
    };
    const flags = darwin.authorization_interaction | darwin.authorization_extend_rights |
        darwin.authorization_pre_authorize;
    const rights: darwin.AuthorizationItems = .{ .count = 1, .items = &right };
    const prompts: darwin.AuthorizationItems = .{ .count = 1, .items = &prompt };
    switch (darwin.AuthorizationCopyRights(allowed, &rights, &prompts, flags, null)) {
        0 => {},
        darwin.authorization_canceled => return error.Canceled,
        else => return error.Refused,
    }
    const arguments = [_:null]?[*:0]const u8{argument};
    var pipe: ?*darwin.CFile = null;
    if (darwin.AuthorizationExecuteWithPrivileges(allowed, path, 0, &arguments, &pipe) != 0) {
        return error.Refused;
    }
    return pipe orelse error.Refused;
}

/// A node as it is sent, with its name after it. What it counts is only what no
/// node in it stands for, so that the totals cannot disagree.
const Record = extern struct {
    id: u64 = 0,
    bytes: u64 = 0,
    cloud_bytes: u64 = 0,
    /// Which of those before this one it is in.
    parent: u32 = 0,
    items_count: u32 = 0,
    newest_s: u32 = 0,
    entries_missing: i32 = 0,
    name_size: u16 = 0,
    volume: u8 = 0,
    kind: u8,
    dataless: u8 = 0,
    protected: u8 = 0,
    unused: u16 = 0,
};

fn write_tree(writer: *std.Io.Writer, disk: *const Disk, tree: *const Tree) !void {
    try writer.writeByte(disk.volumes_count);
    for (disk.volumes[0..disk.volumes_count]) |*volume| {
        try writer.writeInt(u16, volume.path.size, .little);
        try writer.writeAll(volume.path.slice());
    }
    var count: u32 = 0;
    var counter: tree_module.Walk = .{ .tree = tree };
    while (counter.next() != null) count += 1;
    try writer.writeInt(u32, count, .little);

    const numbers = try memory.reserve(u32, tree.nodes_count);
    defer memory.release(u32, numbers);
    var number: u32 = 0;
    // The walk shows a folder before what is in it.
    var walk: tree_module.Walk = .{ .tree = tree };
    while (walk.next()) |index| : (number += 1) {
        const node = &tree.nodes[index];
        numbers[index] = number;
        var record: Record = .{
            .id = node.id,
            .bytes = node.total_bytes,
            .cloud_bytes = node.cloud_bytes,
            .parent = if (index == tree_module.root) 0 else numbers[node.parent],
            .items_count = node.items_count,
            .newest_s = node.newest_s,
            .entries_missing = node.entries_missing,
            .volume = node.volume,
            .kind = @backingInt(node.traits.kind),
            .dataless = @intFromBool(node.traits.dataless),
            .protected = @intFromBool(node.traits.protected),
        };
        var at = node.first_child;
        while (at != none) : (at = tree.nodes[at].next_sibling) {
            const child = &tree.nodes[at];
            record.bytes -|= child.total_bytes;
            record.cloud_bytes -|= child.cloud_bytes;
            record.items_count -|= child.items_count +| 1;
            record.entries_missing +|= 1;
        }
        try write_node(writer, record, tree.name(index));
    }
    assert(number == count);
}

fn write_node(writer: *std.Io.Writer, record: Record, name: []const u8) !void {
    var named = record;
    named.name_size = @intCast(name.len);
    try writer.writeStruct(named, .little);
    try writer.writeAll(name);
}

/// Fills an empty tree with nodes that another process sent, of which none is
/// taken to be right.
fn read_tree(reader: *std.Io.Reader, disk: *const Disk, tree: *Tree) !void {
    assert(tree.nodes_count == 0);
    const volumes_count = try reader.takeByte();
    if (volumes_count > constants.volumes_max) return error.Malformed;
    var volumes: [constants.volumes_max]u8 = undefined;
    for (volumes[0..volumes_count]) |*volume| {
        const path = try reader.take(try reader.takeInt(u16, .little));
        // Its volumes can be in another order than ours.
        volume.* = for (disk.volumes[0..disk.volumes_count], 0..) |*own, number| {
            if (std.mem.eql(u8, own.path.slice(), path)) break @intCast(number);
        } else return error.Malformed;
    }
    const count = try reader.takeInt(u32, .little);
    if (count == 0) return error.Malformed;
    var bytes: u64 = 0;
    for (0..count) |_| try read_node(reader, volumes[0..volumes_count], tree, &bytes);
}

fn read_node(reader: *std.Io.Reader, volumes: []const u8, tree: *Tree, sum_bytes: *u64) !void {
    const record = try reader.takeStruct(Record, .little);
    const name = try reader.take(record.name_size);
    const kind = std.enums.fromInt(Node.Kind, record.kind) orelse return error.Malformed;
    if ((kind == .folder or kind == .file) and !is_name(name)) return error.Malformed;
    if (!std.unicode.utf8ValidateSlice(name)) return error.Malformed;
    if (record.volume >= volumes.len) return error.Malformed;
    if (@abs(record.entries_missing) > constants.entries_missing_max) return error.Malformed;
    sum_bytes.* +|= record.bytes +| record.cloud_bytes;
    if (sum_bytes.* > bytes_max) return error.Malformed;
    const is_root = tree.nodes_count == 0;
    if (is_root != (kind == .disk)) return error.Malformed;
    if (!is_root and record.parent >= tree.nodes_count) return error.Malformed;

    const index = if (is_root)
        try tree.add_root(name)
    else
        try tree.add_child(record.parent, kind, name);
    const node = &tree.nodes[index];
    node.id = record.id;
    node.volume = volumes[record.volume];
    node.entries_missing = record.entries_missing;
    node.traits.dataless = record.dataless != 0;
    node.traits.protected = record.protected != 0;
    tree.count_in(index, record.bytes, record.cloud_bytes, record.items_count, record.newest_s);
}

/// Whether it can be the name of a file: a path is put together from them, and
/// what is at that path may be deleted.
fn is_name(name: []const u8) bool {
    if (name.len == 0) return false;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    return std.mem.findAny(u8, name, "/\x00") == null;
}

const testing = std.testing;

fn test_disk(paths: []const []const u8) Disk {
    var disk: Disk = .{ .volumes_count = @intCast(paths.len) };
    for (paths, disk.volumes[0..paths.len], 0..) |path, *volume, number| volume.* = .{
        .name = .of(path),
        .path = .of(path),
        .role = if (number == 0) .data else .other,
        .device = @intCast(number),
        .used_bytes = 0,
        .items_count = 0,
        .folders_count = 8,
    };
    return disk;
}

/// A tree as a scan leaves it, written out.
fn test_stream(buffer: []u8) ![]const u8 {
    const disk = test_disk(&.{ "/System/Volumes/Data", "/other" });
    var tree: Tree = undefined;
    try tree.init();
    defer tree.deinit();
    try tree.plant(&disk);
    const folder = try tree.add_child(tree_module.root, .folder, "folder");
    const file = try tree.add_child(folder, .file, "file");
    const other = tree.find(1, tree_module.volume_root_id).?;
    const inside = try tree.add_child(other, .folder, "inside");
    for ([_]u32{ folder, file, inside }, 0..) |index, i| {
        tree.nodes[index].id = 10 + i;
        tree.nodes[index].volume = if (index == inside) 1 else 0;
        tree.count_in(index, 1000 * (i + 1), 0, @intCast(i), 7);
    }
    var writer: std.Io.Writer = .fixed(buffer);
    try write_tree(&writer, &disk, &tree);
    return writer.buffered();
}

test "a tree arrives as it was sent, also when the volumes changed places" {
    var buffer: [4096]u8 = undefined;
    const stream = try test_stream(&buffer);
    const disk = test_disk(&.{ "/other", "/System/Volumes/Data" });
    var tree: Tree = undefined;
    try tree.init();
    defer tree.deinit();
    var reader: std.Io.Reader = .fixed(stream);
    try read_tree(&reader, &disk, &tree);
    const root = &tree.nodes[tree_module.root];
    try testing.expectEqual(@as(u64, 6000), root.total_bytes);
    // Four nodes, and three things too small to be one.
    try testing.expectEqual(@as(u32, 4 + 3), root.items_count);
    try testing.expectEqual(@as(u32, 7), root.newest_s);
    const file = tree.find_in(tree.find(1, 10).?, 11, "file").?;
    try testing.expectEqual(@as(u64, 2000), tree.nodes[file].total_bytes);
    try testing.expectEqual(@as(u8, 0), tree.nodes[tree.find(0, 12).?].volume);
}

test "a stream cut short or changed anywhere is refused or makes a sound tree" {
    var buffer: [4096]u8 = undefined;
    const stream = try test_stream(&buffer);
    const disk = test_disk(&.{ "/System/Volumes/Data", "/other" });
    for (0..stream.len) |size| {
        var tree: Tree = undefined;
        try tree.init();
        defer tree.deinit();
        var reader: std.Io.Reader = .fixed(stream[0..size]);
        try testing.expectError(error.EndOfStream, read_tree(&reader, &disk, &tree));
    }
    var changed: [4096]u8 = undefined;
    for (0..stream.len) |at| {
        for ([_]u8{ 0, 1, '/', 0x7f, 0x80, 0xff }) |byte| {
            @memcpy(changed[0..stream.len], stream);
            changed[at] = byte;
            var tree: Tree = undefined;
            try tree.init();
            defer tree.deinit();
            var reader: std.Io.Reader = .fixed(changed[0..stream.len]);
            read_tree(&reader, &disk, &tree) catch continue;
            try test_sound(&tree, &disk);
        }
    }
}

/// Every name can be part of a path, and every folder takes at least as much as
/// what is in it.
fn test_sound(tree: *const Tree, disk: *const Disk) !void {
    var walk: tree_module.Walk = .{ .tree = tree };
    while (walk.next()) |index| {
        const node = &tree.nodes[index];
        try testing.expect(node.volume < disk.volumes_count);
        var inner_bytes: u64 = 0;
        var at = node.first_child;
        while (at != none) : (at = tree.nodes[at].next_sibling) {
            inner_bytes += tree.nodes[at].total_bytes;
        }
        try testing.expect(inner_bytes <= node.total_bytes);
        var buffer: tree_module.PathBuffer = undefined;
        const path = tree.path(disk, index, &buffer) orelse continue;
        try testing.expect(path[0] == '/');
        try testing.expect(std.mem.find(u8, path, "//") == null);
    }
}

test "a node that cannot be right is refused" {
    const disk = @backingInt(Node.Kind.disk);
    const folder = @backingInt(Node.Kind.folder);
    const Case = struct { Record, []const u8 };
    try test_node(.{ .kind = folder }, "name");
    const bad = [_]Case{
        .{ .{ .kind = folder, .parent = 1 }, "in itself" },
        .{ .{ .kind = folder, .parent = 1 << 20 }, "in none" },
        .{ .{ .kind = folder, .volume = 1 }, "on no volume" },
        .{ .{ .kind = folder, .bytes = bytes_max + 1 }, "too large" },
        .{ .{ .kind = folder, .cloud_bytes = std.math.maxInt(u64) }, "too large" },
        .{ .{ .kind = folder, .entries_missing = std.math.minInt(i32) }, "short of too much" },
        .{ .{ .kind = disk }, "a second disk" },
        .{ .{ .kind = 7 }, "of no kind" },
        .{ .{ .kind = folder }, "" },
        .{ .{ .kind = folder }, "." },
        .{ .{ .kind = folder }, ".." },
        .{ .{ .kind = folder }, "../name" },
        .{ .{ .kind = folder }, "na\x00me" },
        .{ .{ .kind = folder }, "na\xffme" },
        .{ .{ .kind = folder }, &@as([constants.name_bytes_max + 1]u8, @splat('a')) },
    };
    for (bad) |case| try testing.expectError(error.Malformed, test_node(case[0], case[1]));
}

/// Reads a tree of the disk and one node in it.
fn test_node(record: Record, name: []const u8) !void {
    var buffer: [4096]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    // One volume, whose path has six bytes, and two nodes.
    try writer.writeAll("\x01\x06\x00/other\x02\x00\x00\x00");
    try write_node(&writer, .{ .kind = @backingInt(Node.Kind.disk) }, "");
    try write_node(&writer, record, name);
    const disk = test_disk(&.{"/other"});
    var tree: Tree = undefined;
    try tree.init();
    defer tree.deinit();
    var reader: std.Io.Reader = .fixed(writer.buffered());
    try read_tree(&reader, &disk, &tree);
}
