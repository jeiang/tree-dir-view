//! What deleting files and folders would free. Blocks that a hard link or a
//! clone elsewhere holds too stay, so a file's other names and copies are
//! looked for among what is deleted.
const std = @import("std");
const assert = std.debug.assert;
const constants = @import("constants.zig");
const darwin = @import("darwin.zig");
const entry_module = @import("entry.zig");
const Entry = entry_module.Entry;
const Listing = @import("listing.zig").Listing;

pub const Totals = struct {
    /// Files and folders.
    items_count: u64 = 0,
    /// Each file's part of the space that it takes, as the tree has it.
    bytes: u64 = 0,
    /// The length of what is only in the cloud.
    cloud_bytes: u64 = 0,
    /// What nothing else holds.
    freed_bytes: u64 = 0,
    /// Folders that could not be read.
    unread_count: u64 = 0,
};

pub const Measure = struct {
    totals: Totals = .{},
    /// Folders yet to be read.
    folders: std.ArrayList(Id) = .empty,
    /// Names seen of the files that have several.
    links: std.AutoHashMapUnmanaged(Id, u32) = .empty,
    clones: std.AutoHashMapUnmanaged(Id, Copies) = .empty,

    const Id = struct { device: u32, id: u64 };
    const Copies = struct { count: u32 = 0, shared_bytes: u64 = 0 };
    const gpa = std.heap.c_allocator;

    pub const Error = error{ Unavailable, OutOfMemory };

    pub fn deinit(measure: *Measure) void {
        measure.folders.deinit(gpa);
        measure.links.deinit(gpa);
        measure.clones.deinit(gpa);
        measure.* = undefined;
    }

    /// Counts what is at `path`. Its folders are counted by `step`.
    pub fn add(measure: *Measure, path: [:0]const u8) Error!void {
        var buffer: [entry_module.describe_bytes_max]u8 = undefined;
        const entry = try entry_module.describe(path, &buffer);
        try measure.count(entry.device, &entry);
    }

    /// Reads one more folder. False when there are none left.
    pub fn step(measure: *Measure, buffer: []align(8) u8) Error!bool {
        const folder = measure.folders.pop() orelse return false;
        var path_buffer: [entry_module.id_path_bytes_max]u8 = undefined;
        const path = entry_module.id_path(folder.device, folder.id, &path_buffer);
        measure.read(folder.device, path, buffer) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => measure.totals.unread_count += 1,
        };
        return true;
    }

    fn read(measure: *Measure, device: u32, path: [:0]const u8, buffer: []align(8) u8) !void {
        var listing = try Listing.open(path, buffer);
        defer listing.close();
        while (try listing.next()) |found| {
            var records = found;
            while (try records.next()) |entry| {
                // Another volume, or an entry that could not be described.
                if (entry.mount_point or entry.id == 0) continue;
                try measure.count(device, &entry);
            }
        }
    }

    fn count(measure: *Measure, device: u32, entry: *const Entry) Error!void {
        const totals = &measure.totals;
        const id: Id = .{ .device = device, .id = entry.id };
        totals.items_count += 1;
        if (entry.kind == .folder) return measure.folders.append(gpa, id);
        totals.bytes += entry.share_bytes();
        if (entry.dataless()) totals.cloud_bytes += entry.length_bytes;
        if (entry.links_count > 1) {
            const link = try measure.links.getOrPutValue(gpa, id, 0);
            link.value_ptr.* += 1;
            // Its other names may be elsewhere, or still come.
            if (link.value_ptr.* != entry.links_count) return;
        }
        try measure.free(id, entry);
    }

    /// Counts the blocks of a file of which no name is left.
    fn free(measure: *Measure, id: Id, entry: *const Entry) Error!void {
        const totals = &measure.totals;
        // A clone that was written to since says it is none, and shares the rest
        // of its blocks all the same. Asking is slow, so only of large files.
        const ask = entry.clones_count > 1 or entry.allocated_bytes >= constants.detail_bytes_min;
        if (!ask) {
            totals.freed_bytes += entry.allocated_bytes;
            return;
        }
        var buffer: [entry_module.describe_bytes_max]u8 = undefined;
        const found = entry_module.describe_by_id(id.device, id.id, &buffer) catch return;
        const private_bytes = @min(found.private_bytes, found.allocated_bytes);
        totals.freed_bytes += private_bytes;
        if (found.clones_count <= 1) return;
        const clone: Id = .{ .device = id.device, .id = found.clone_id };
        const copies = try measure.clones.getOrPutValue(gpa, clone, .{});
        copies.value_ptr.count += 1;
        copies.value_ptr.shared_bytes = @max(
            copies.value_ptr.shared_bytes,
            found.allocated_bytes - private_bytes,
        );
        if (copies.value_ptr.count == found.clones_count) {
            totals.freed_bytes += copies.value_ptr.shared_bytes;
        }
    }
};

const testing = std.testing;
const Fixture = @import("fixture.zig").Fixture;
const PathBuffer = @import("tree.zig").PathBuffer;

fn test_measure(fixture: *const Fixture, names: []const []const u8) !Totals {
    var measure: Measure = .{};
    defer measure.deinit();
    var buffer: [constants.listing_buffer_bytes]u8 align(8) = undefined;
    for (names) |name| {
        var path_buffer: PathBuffer = undefined;
        try measure.add(fixture.path(name, &path_buffer));
        while (try measure.step(&buffer)) {}
    }
    return measure.totals;
}

test "what a link or a clone elsewhere holds is not freed" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const file_bytes = 3 << 20;
    try fixture.make_folder("in/deep");
    try fixture.make_folder("out");
    try fixture.write("in/alone", 5000);
    try fixture.write("in/linked", file_bytes);
    try fixture.link("in/linked", "out/linked");
    try fixture.write("in/cloned", file_bytes);
    try fixture.clone("in/cloned", "in/deep/cloned");
    try fixture.clone("in/cloned", "out/cloned");
    // Following it would count, and free, what is outside.
    try fixture.symlink("out", "in/elsewhere");

    const in = try test_measure(&fixture, &.{"in"});
    try testing.expectEqual(@as(u64, 8192), in.freed_bytes);
    try testing.expectEqual(@as(u64, 7), in.items_count);
    const both = try test_measure(&fixture, &.{ "in", "out" });
    try testing.expectEqual(@as(u64, 8192 + 2 * file_bytes), both.freed_bytes);
    // The parts add up to the whole, however they are asked for.
    const out = try test_measure(&fixture, &.{"out"});
    try testing.expectEqual(both.freed_bytes, in.bytes + out.bytes);
}
