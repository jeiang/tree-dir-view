//! Everything directly in the folder on screen, read from disk when the folder
//! is opened: the tree has only what is large.
//!
//! A thread reads, since a folder can be large, slow, or behind one of macOS's
//! permission dialogs. Only the newest request matters.
const std = @import("std");
const assert = std.debug.assert;
const constants = @import("constants.zig");
const darwin = @import("darwin.zig");
const entry_module = @import("entry.zig");
const Entry = entry_module.Entry;
const Listing = @import("listing.zig").Listing;
const Lock = @import("lock.zig").Lock;
const memory = @import("memory.zig");
const PathBuffer = @import("tree.zig").PathBuffer;

pub const Item = struct {
    id: u64,
    /// Its share of the space it takes, as in the tree.
    bytes: u64,
    /// How long it is. More than `bytes` when it is sparse, compressed, shared
    /// or only in the cloud.
    length_bytes: u64,
    modified_s: u32,
    name_offset: u32,
    name_size: u16,
    kind: Entry.Kind,
    dataless: bool,
    protected: bool,
};

pub const List = struct {
    items: []Item,
    count: u32 = 0,
    names: []u8,
    names_size: u32 = 0,
    /// Entries past the limit.
    left_out: u32 = 0,

    fn init() error{OutOfMemory}!List {
        return .{
            .items = try memory.reserve(Item, constants.contents_max),
            .names = try memory.reserve(u8, constants.contents_names_max),
        };
    }

    fn clear(list: *List) void {
        list.count = 0;
        list.names_size = 0;
        list.left_out = 0;
    }

    pub fn all(list: *const List) []const Item {
        return list.items[0..list.count];
    }

    pub fn name(list: *const List, item: *const Item) []const u8 {
        return list.names[item.name_offset..][0..item.name_size];
    }

    fn add(list: *List, entry: *const Entry) void {
        // What another volume covers, or shows here, has a place of its own.
        if (entry.mount_point or entry.name.len == 0) return;
        if (entry.flags & darwin.file_flag.firmlink != 0) return;
        const full = list.count == list.items.len or
            list.names.len - list.names_size < entry.name.len;
        if (full) {
            list.left_out += 1;
            return;
        }
        @memcpy(list.names[list.names_size..][0..entry.name.len], entry.name);
        list.items[list.count] = .{
            .id = entry.id,
            .bytes = entry.share_bytes(),
            .length_bytes = entry.length_bytes,
            .modified_s = entry.modified_s,
            .name_offset = list.names_size,
            .name_size = @intCast(entry.name.len),
            .kind = entry.kind,
            .dataless = entry.dataless(),
            .protected = darwin.is_protected(entry.flags),
        };
        list.names_size += @intCast(entry.name.len);
        list.count += 1;
    }
};

pub const Contents = struct {
    /// What the last answer said. The main thread's.
    list: List,
    failure: ?Listing.Error = null,

    /// The reader's, from a request until it is answered.
    found: List,
    found_failure: ?Listing.Error = null,

    /// Guards what follows.
    lock: Lock = .{},
    path: PathBuffer = undefined,
    reading: bool = false,
    /// Requests are numbered. Only the main thread makes and takes them.
    requested: u32 = 0,
    answered: u32 = 0,
    taken: u32 = 0,
    /// Called on the reader's thread when there is an answer.
    wake: *const fn () void,

    pub fn init(contents: *Contents, wake: *const fn () void) error{OutOfMemory}!void {
        contents.* = .{ .list = try .init(), .found = try .init(), .wake = wake };
    }

    /// Forgets the folder that was read.
    pub fn clear(contents: *Contents) void {
        contents.list.clear();
        contents.failure = null;
    }

    /// Asks for what is in the folder at `path`.
    pub fn request(contents: *Contents, path: [:0]const u8) void {
        contents.lock.lock();
        defer contents.lock.unlock();
        contents.requested += 1;
        @memcpy(contents.path[0 .. path.len + 1], path[0 .. path.len + 1]);
        // The reader looks for a newer request before it ends.
        if (contents.reading) return;
        const thread = std.Thread.spawn(.{}, read, .{contents}) catch {
            contents.found.clear();
            contents.found_failure = error.Unreadable;
            contents.answered = contents.requested;
            return;
        };
        contents.reading = true;
        thread.detach();
    }

    /// Takes the answer to the last request. False when it did not come yet, or
    /// was taken before.
    pub fn take(contents: *Contents) bool {
        contents.lock.lock();
        defer contents.lock.unlock();
        if (contents.answered != contents.requested) return false;
        if (contents.taken == contents.answered) return false;
        contents.taken = contents.answered;
        std.mem.swap(List, &contents.list, &contents.found);
        contents.failure = contents.found_failure;
        return true;
    }

    pub fn waiting(contents: *Contents) bool {
        contents.lock.lock();
        defer contents.lock.unlock();
        return contents.taken != contents.requested;
    }

    fn read(contents: *Contents) void {
        // Without this, opening a folder kept in the cloud would download it.
        const offline = if (darwin.never_download()) true else |_| false;
        var path: PathBuffer = undefined;
        while (contents.next_request(&path)) |number| {
            contents.found.clear();
            const result = if (offline) contents.fill(&path, number) else error.Unreadable;
            contents.found_failure = if (result) null else |err| err;
            contents.lock.lock();
            const wanted = number == contents.requested;
            if (wanted) contents.answered = number;
            contents.lock.unlock();
            if (wanted) contents.wake();
        }
    }

    fn next_request(contents: *Contents, path: *PathBuffer) ?u32 {
        contents.lock.lock();
        defer contents.lock.unlock();
        if (contents.answered == contents.requested) {
            contents.reading = false;
            return null;
        }
        path.* = contents.path;
        return contents.requested;
    }

    fn fill(contents: *Contents, path: *const PathBuffer, number: u32) Listing.Error!void {
        const gpa = std.heap.c_allocator;
        const bytes = constants.listing_buffer_bytes;
        const buffer = gpa.alignedAlloc(u8, .@"8", bytes) catch return error.Unreadable;
        defer gpa.free(buffer);
        var listing = try Listing.open(@ptrCast(path), buffer);
        defer listing.close();
        while (try listing.next()) |found| {
            var records = found;
            while (records.next() catch return error.Unreadable) |entry| contents.found.add(&entry);
            contents.lock.lock();
            defer contents.lock.unlock();
            if (number != contents.requested) return;
        }
    }
};
