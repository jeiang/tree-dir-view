//! One file or folder as the kernel describes it: the packed records of a
//! catalog sweep (searchfs) and of a folder's listing (getattrlistbulk).
const std = @import("std");
const assert = std.debug.assert;
const constants = @import("constants.zig");
const darwin = @import("darwin.zig");

pub const Entry = struct {
    /// In the answer's buffer, so good until the next call.
    name: []const u8 = "",
    kind: Kind = .other,
    /// Only from `describe`.
    device: u32 = 0,
    /// The volume's number for the object. Never given to another one.
    id: u64 = 0,
    parent_id: u64 = 0,
    modified_s: u32 = 0,
    /// st_flags.
    flags: u32 = 0,
    /// A folder's: how many entries it has, and whether a volume covers it.
    entries_count: u32 = 0,
    mount_point: bool = false,
    /// A file's.
    links_count: u32 = 1,
    length_bytes: u64 = 0,
    allocated_bytes: u64 = 0,
    /// Files with this clone ID hold the same blocks, this one included. In a
    /// graft it is the object's ID in the disk image instead.
    clone_id: u64 = 0,
    clones_count: u32 = 1,
    /// What deleting this file alone frees.
    private_bytes: u64 = 0,

    pub const Kind = enum { folder, file, symlink, other };

    /// Its contents are only in the cloud.
    pub fn dataless(entry: *const Entry) bool {
        return entry.flags & darwin.file_flag.dataless != 0;
    }

    /// This name's part of the space: the blocks are split among the hard
    /// links to the file and the clones that hold the same ones.
    pub fn share_bytes(entry: *const Entry) u64 {
        const owners = @as(u64, @max(1, entry.links_count)) * @max(1, entry.clones_count);
        return entry.allocated_bytes / owners;
    }
};

/// What a sweep asks for. searchfs refuses the clone attributes.
pub const sweep_attributes: darwin.AttrList = .{
    .common = darwin.common.name | darwin.common.kind | darwin.common.modified |
        darwin.common.flags | darwin.common.file_id | darwin.common.parent_id,
    .folder = darwin.folder.entry_count,
    .file = file_attributes,
};

/// What a listing asks for, with `darwin.extended_option`.
pub const listing_attributes: darwin.AttrList = .{
    .common = darwin.common.returned | darwin.common.@"error" | darwin.common.name |
        darwin.common.kind | darwin.common.modified | darwin.common.flags |
        darwin.common.file_id,
    .folder = darwin.folder.entry_count | darwin.folder.mount_status,
    .file = file_attributes,
    .extended = darwin.extended.clone_id | darwin.extended.clone_count,
};

/// The object at `path`, which must have no symlink in the folders leading to
/// it. A symlink at its end is described itself, never followed.
pub fn describe(path: [:0]const u8, buffer: *[describe_bytes_max]u8) error{Unavailable}!Entry {
    assert(path.len > 0);
    const parent_end = std.mem.findScalarLast(u8, path, '/') orelse 0;
    if (parent_end > 0) {
        // The strict option would refuse a symlink at the end as well, so the
        // folders are checked on their own.
        var parent_buffer: [constants.path_bytes_max]u8 = undefined;
        const parent_text = path[0..parent_end];
        const parent = std.mem.printSentinel(&parent_buffer, "{s}", .{parent_text}, 0) catch {
            return error.Unavailable;
        };
        _ = try fetch(parent, darwin.no_symlinks_option, buffer);
    }
    return fetch(path, darwin.no_follow_option, buffer);
}

/// What is at `path` now, without its name. Null when it cannot be told.
pub fn look(path: []const u8) ?Entry {
    if (path.len == 0) return null;
    var path_buffer: [constants.path_bytes_max]u8 = undefined;
    const whole = std.mem.printSentinel(&path_buffer, "{s}", .{path}, 0) catch return null;
    var buffer: [describe_bytes_max]u8 = undefined;
    var entry = describe(whole, &buffer) catch return null;
    // It is in the buffer.
    entry.name = "";
    return entry;
}

/// The object with a number on a volume.
pub fn describe_by_id(
    device: u32,
    id: u64,
    buffer: *[describe_bytes_max]u8,
) error{Unavailable}!Entry {
    var path_buffer: [id_path_bytes_max]u8 = undefined;
    return fetch(id_path(device, id, &path_buffer), darwin.no_follow_option, buffer);
}

/// A path that leads to an object by its number, whatever it is called.
pub fn id_path(device: u32, id: u64, buffer: *[id_path_bytes_max]u8) [:0]const u8 {
    return std.mem.printSentinel(buffer, "/.vol/{d}/{d}", .{ device, id }, 0) catch unreachable;
}

pub const id_path_bytes_max = 64;

fn fetch(
    path: [:0]const u8,
    option: u32,
    buffer: *[describe_bytes_max]u8,
) error{Unavailable}!Entry {
    var attributes = listing_attributes;
    attributes.common &= ~@as(u32, darwin.common.@"error");
    attributes.common |= darwin.common.device;
    attributes.extended |= darwin.extended.private_size;
    const options = option | darwin.extended_option;
    if (darwin.getattrlist(path, &attributes, buffer, buffer.len, options) != 0) {
        return error.Unavailable;
    }
    var records: Records = .{ .bytes = buffer, .remaining_count = 1, .layout = .listing };
    const entry = records.next() catch return error.Unavailable;
    return entry.?;
}

pub const describe_bytes_max = 1024;

const file_attributes = darwin.file.link_count | darwin.file.total_size |
    darwin.file.allocated_size;

/// The records of one answer, in order.
pub const Records = struct {
    bytes: []const u8,
    remaining_count: u32,
    layout: Layout,

    /// A listing says in each record which attributes it holds. A sweep's hold
    /// what was asked for, less what does not apply to the kind of object.
    pub const Layout = enum { sweep, listing };

    pub fn next(records: *Records) error{Malformed}!?Entry {
        if (records.remaining_count == 0) return null;
        var fields: Fields = .{ .bytes = records.bytes };
        const size = try fields.take(u32);
        if (size > records.bytes.len or size < fields.at) return error.Malformed;
        fields.bytes = records.bytes[0..size];
        records.bytes = records.bytes[size..];
        records.remaining_count -= 1;
        const present = switch (records.layout) {
            .sweep => sweep_attributes,
            .listing => try fields.returned(),
        };
        return try decode(&fields, &present);
    }
};

const Fields = struct {
    bytes: []const u8,
    at: usize = 0,

    fn take(fields: *Fields, comptime T: type) error{Malformed}!T {
        if (fields.bytes.len - fields.at < @sizeOf(T)) return error.Malformed;
        defer fields.at += @sizeOf(T);
        return std.mem.bytesToValue(T, fields.bytes[fields.at..][0..@sizeOf(T)]);
    }

    fn returned(fields: *Fields) error{Malformed}!darwin.AttrList {
        return .{
            .common = try fields.take(u32),
            .volume = try fields.take(u32),
            .folder = try fields.take(u32),
            .file = try fields.take(u32),
            .extended = try fields.take(u32),
        };
    }

    /// A string elsewhere in the record, named by its offset from here.
    fn string(fields: *Fields) error{Malformed}![]const u8 {
        const base: i64 = @intCast(fields.at);
        const offset = try fields.take(i32);
        const size = try fields.take(u32);
        const start = base + offset;
        if (size == 0 or start < 0) return error.Malformed;
        if (start + size > fields.bytes.len) return error.Malformed;
        // The size counts the zero at the end.
        return fields.bytes[@intCast(start)..][0 .. size - 1];
    }
};

fn decode(fields: *Fields, present: *const darwin.AttrList) error{Malformed}!Entry {
    var entry: Entry = .{};
    const has = present.common;
    if (has & darwin.common.@"error" != 0) {
        // The listing goes on; an object that cannot be described is an unnamed one.
        if (try fields.take(u32) != 0) return entry;
    }
    if (has & darwin.common.name != 0) entry.name = try fields.string();
    if (has & darwin.common.device != 0) entry.device = try fields.take(u32);
    if (has & darwin.common.kind != 0) {
        entry.kind = switch (try fields.take(u32)) {
            darwin.object_kind.file => .file,
            darwin.object_kind.folder => .folder,
            darwin.object_kind.symlink => .symlink,
            else => .other,
        };
    }
    if (has & darwin.common.modified != 0) {
        const seconds = try fields.take(i64);
        _ = try fields.take(i64);
        entry.modified_s = @intCast(std.math.clamp(seconds, 0, std.math.maxInt(u32)));
    }
    if (has & darwin.common.flags != 0) entry.flags = try fields.take(u32);
    if (has & darwin.common.file_id != 0) entry.id = try fields.take(u64);
    if (has & darwin.common.parent_id != 0) entry.parent_id = try fields.take(u64);
    if (entry.kind == .folder) {
        try decode_folder(fields, present.folder, &entry);
    } else {
        try decode_file(fields, present.file, &entry);
    }
    try decode_extended(fields, present.extended, &entry);
    return entry;
}

fn decode_folder(fields: *Fields, has: u32, entry: *Entry) error{Malformed}!void {
    if (has & darwin.folder.entry_count != 0) entry.entries_count = try fields.take(u32);
    if (has & darwin.folder.mount_status != 0) {
        entry.mount_point = try fields.take(u32) & darwin.folder.is_mount_point != 0;
    }
}

fn decode_file(fields: *Fields, has: u32, entry: *Entry) error{Malformed}!void {
    if (has & darwin.file.link_count != 0) entry.links_count = try fields.take(u32);
    if (has & darwin.file.total_size != 0) entry.length_bytes = try fields.take(u64);
    if (has & darwin.file.allocated_size != 0) entry.allocated_bytes = try fields.take(u64);
    entry.private_bytes = entry.allocated_bytes;
}

fn decode_extended(fields: *Fields, has: u32, entry: *Entry) error{Malformed}!void {
    if (has & darwin.extended.private_size != 0) entry.private_bytes = try fields.take(u64);
    if (has & darwin.extended.clone_id != 0) entry.clone_id = try fields.take(u64);
    if (has & darwin.extended.flags != 0) _ = try fields.take(u64);
    if (has & darwin.extended.clone_count != 0) entry.clones_count = try fields.take(u32);
}

test "a record cut short is refused, not read past" {
    // One sweep record: a folder "ab", ID 9 in folder 2, with 3 entries.
    var record: [64]u8 = @splat(0);
    const body = .{ @as(i32, 52), @as(u32, 3), @as(u32, darwin.object_kind.folder) };
    std.mem.writeInt(u32, record[0..4], record.len, .little);
    std.mem.writeInt(i32, record[4..8], body[0], .little);
    std.mem.writeInt(u32, record[8..12], body[1], .little);
    std.mem.writeInt(u32, record[12..16], body[2], .little);
    std.mem.writeInt(i64, record[16..24], 1_700_000_000, .little);
    std.mem.writeInt(u64, record[36..44], 9, .little);
    std.mem.writeInt(u64, record[44..52], 2, .little);
    std.mem.writeInt(u32, record[52..56], 3, .little);
    @memcpy(record[56..58], "ab");
    var whole: Records = .{ .bytes = &record, .remaining_count = 1, .layout = .sweep };
    const entry = (try whole.next()).?;
    try std.testing.expectEqualStrings("ab", entry.name);
    try std.testing.expectEqual(@as(u64, 9), entry.id);
    try std.testing.expectEqual(@as(u32, 3), entry.entries_count);
    try std.testing.expectEqual(@as(?Entry, null), try whole.next());

    var cut: Records = .{ .bytes = record[0..40], .remaining_count = 1, .layout = .sweep };
    try std.testing.expectError(error.Malformed, cut.next());
    // A name said to lie outside its record.
    std.mem.writeInt(i32, record[4..8], 4000, .little);
    var stray: Records = .{ .bytes = &record, .remaining_count = 1, .layout = .sweep };
    try std.testing.expectError(error.Malformed, stray.next());
}
