//! Reads every object of every volume with searchfs, which goes through a
//! volume's catalog in the order of the objects' IDs. It costs a fraction of
//! opening each folder.
//!
//! One searchfs search is sequential. To share a volume among threads, each
//! starts at an ID of its own by writing it into the search state, where the
//! kernel keeps the next ID to look at. Apple documents that state only as
//! opaque, so every volume is first asked whether this holds, and is read by
//! one thread where it does not.
const std = @import("std");
const assert = std.debug.assert;
const constants = @import("constants.zig");
const darwin = @import("darwin.zig");
const Disk = @import("disk.zig").Disk;
const entry_module = @import("entry.zig");
const Records = entry_module.Records;
const Lock = @import("lock.zig").Lock;
const tree_module = @import("tree.zig");
const Range = tree_module.Range;
const Tree = tree_module.Tree;

/// Where the kernel keeps the ID to go on from, in the search state.
const cursor_offset = 16;

/// What the threads of one sweep share.
pub const Sweep = struct {
    disk: *const Disk,
    tree: *Tree,
    /// Guards the tree. The view takes it too.
    tree_lock: *Lock,
    canceled: *const std.atomic.Value(bool),
    /// Guards what follows.
    lock: Lock = .{},
    volumes_started: u8 = 0,
    parts: [constants.sweep_workers]Part = @splat(.{}),
    /// Whether threads can share the volume.
    splittable: [constants.volumes_max]bool = @splat(false),
    failures: [constants.volumes_max]?Failure = @splat(null),

    pub const Failure = error{ Refused, Changed, Malformed, OutOfMemory };

    /// The IDs one thread still has to read.
    const Part = struct {
        volume: u8 = 0,
        range: Range = .{},
        /// The first ID that is still up for grabs.
        next: u64 = 0,
        active: bool = false,
    };

    /// Reads parts of volumes until there is nothing left to share.
    pub fn work(sweep: *Sweep, worker: u8, buffer: []align(8) u8) void {
        assert(buffer.len >= constants.sweep_buffer_bytes);
        while (sweep.take(worker)) |whole_volume| {
            const volume = sweep.parts[worker].volume;
            const path = sweep.disk.volumes[volume].path;
            var search: Search = .{ .buffer = buffer };
            search.path_buffer[path.size] = 0;
            @memcpy(search.path_buffer[0..path.size], path.slice());
            if (whole_volume) {
                sweep.set_splittable(volume, search.cursor_works());
                search.state = .{};
            } else {
                search.set_cursor(sweep.parts[worker].range.first);
            }
            sweep.read(worker, &search) catch |err| {
                sweep.lock.lock();
                sweep.failures[volume] = err;
                sweep.lock.unlock();
            };
            sweep.lock.lock();
            sweep.parts[worker].active = false;
            sweep.lock.unlock();
        }
    }

    fn set_splittable(sweep: *Sweep, volume: u8, splittable: bool) void {
        sweep.lock.lock();
        defer sweep.lock.unlock();
        sweep.splittable[volume] = splittable;
    }

    /// Gives the thread a volume nobody started (true), or half of what
    /// another thread has left (false).
    fn take(sweep: *Sweep, worker: u8) ?bool {
        sweep.lock.lock();
        defer sweep.lock.unlock();
        const mine = &sweep.parts[worker];
        assert(!mine.active);
        if (sweep.canceled.load(.monotonic)) return null;
        if (sweep.volumes_started < sweep.disk.volumes_count) {
            mine.* = .{ .volume = sweep.volumes_started, .active = true };
            sweep.volumes_started += 1;
            return true;
        }
        var widest: ?*Part = null;
        for (&sweep.parts) |*part| {
            if (!part.active or !sweep.splittable[part.volume]) continue;
            const span = part.range.end - part.next;
            if (span < constants.sweep_items_split_min) continue;
            if (widest == null or span > widest.?.range.end - widest.?.next) widest = part;
        }
        const theirs = widest orelse return null;
        const middle = theirs.next + (theirs.range.end - theirs.next) / 2;
        mine.* = .{
            .volume = theirs.volume,
            .range = .{ .first = middle, .end = theirs.range.end },
            .next = middle,
            .active = true,
        };
        theirs.range.end = middle;
        return false;
    }

    fn read(sweep: *Sweep, worker: u8, search: *Search) Failure!void {
        const part = &sweep.parts[worker];
        var first_step = true;
        // Each step moves on by at least one object, or ends.
        while (!sweep.canceled.load(.monotonic)) {
            const more = try search.step(constants.sweep_matches_max);
            // The kernel took the cursor for another ID. What is found is still
            // sorted out by range, but sharing the volume only costs time.
            if (first_step and !search.starts_from(part.range.first)) {
                sweep.set_splittable(part.volume, false);
            }
            first_step = false;
            sweep.lock.lock();
            // Up to here the objects are this thread's, unless given away before.
            const reached = if (more) search.cursor() else part.range.end;
            part.next = @min(@max(part.next, reached), part.range.end);
            const range = part.range;
            sweep.lock.unlock();

            var records = search.records();
            sweep.tree_lock.lock();
            defer sweep.tree_lock.unlock();
            try sweep.tree.apply(part.volume, &records, range);
            if (!more or reached >= range.end) return;
        }
    }
};

/// A search for every object of a volume.
const Search = struct {
    path_buffer: [257]u8 = undefined,
    buffer: []align(8) u8,
    state: darwin.SearchState = .{},
    matches_count: u32 = 0,

    /// The one criterion: an ID, of any value.
    const Bound = extern struct { size: u32 align(4) = @sizeOf(Bound), id: u64 align(4) };
    const lower: Bound = .{ .id = 0 };
    const upper: Bound = .{ .id = std.math.maxInt(u64) };
    const retries_max = 64;

    /// Finds the next objects. False when they were the last.
    fn step(search: *Search, matches_max: u32) Sweep.Failure!bool {
        assert(matches_max > 0);
        const block: darwin.SearchBlock = .{
            .return_attributes = &entry_module.sweep_attributes,
            .return_buffer = search.buffer.ptr,
            .return_buffer_size = search.buffer.len,
            .matches_max = matches_max,
            .time_limit = .{ .seconds = 1, .microseconds = 0 },
            .lower = &lower,
            .lower_size = @sizeOf(Bound),
            .upper = &upper,
            .upper_size = @sizeOf(Bound),
            .search_attributes = .{ .common = darwin.common.file_id },
        };
        const path: [*:0]const u8 = @ptrCast(&search.path_buffer);
        const encoding = darwin.text_encoding_utf8;
        for (0..retries_max) |_| {
            const start: u32 = if (search.cursor() == 0) darwin.search_start else 0;
            const options = start | darwin.search_files | darwin.search_folders;
            var count: c_ulong = 0;
            const state = &search.state;
            const result = darwin.searchfs(path, &block, &count, encoding, options, state);
            search.matches_count = @intCast(count);
            if (result == 0) return false;
            switch (darwin.errno()) {
                // There is more. With none found, the time was up.
                .AGAIN => if (count > 0) return true,
                .INTR => {},
                // The catalog changed: the state still says where to go on.
                .BUSY => {},
                else => return error.Refused,
            }
        }
        return error.Changed;
    }

    fn records(search: *const Search) Records {
        return .{
            .bytes = search.buffer,
            .remaining_count = search.matches_count,
            .layout = .sweep,
        };
    }

    fn starts_from(search: *const Search, id: u64) bool {
        var found = search.records();
        const entry = (found.next() catch return false) orelse return true;
        return entry.id >= id;
    }

    fn cursor(search: *const Search) u64 {
        return std.mem.readInt(u64, search.state.bytes[cursor_offset..][0..8], .little);
    }

    fn set_cursor(search: *Search, id: u64) void {
        search.state = .{};
        // Zero stands for a search that has not begun.
        std.mem.writeInt(u64, search.state.bytes[cursor_offset..][0..8], @max(1, id), .little);
    }

    /// Whether the state is nothing but the next ID to look at: asks for eight
    /// objects, then for one from the ID of the fifth.
    fn cursor_works(search: *Search) bool {
        const probe_count = 8;
        const more = search.step(probe_count) catch return false;
        if (!more or search.matches_count != probe_count) return false;
        var ids: [probe_count]u64 = undefined;
        var found = search.records();
        for (&ids, 0..) |*id, i| {
            const entry = (found.next() catch return false) orelse return false;
            id.* = entry.id;
            if (i > 0 and ids[i - 1] >= ids[i]) return false;
        }
        if (search.cursor() <= ids[probe_count - 1]) return false;
        for (search.state.bytes, 0..) |byte, i| {
            const in_cursor = i >= cursor_offset and i < cursor_offset + 8;
            if (!in_cursor and byte != 0) return false;
        }
        const fifth = 4;
        search.set_cursor(ids[fifth - 1] + 1);
        _ = search.step(1) catch return false;
        var again = search.records();
        const entry = (again.next() catch return false) orelse return false;
        return entry.id == ids[fifth];
    }
};
