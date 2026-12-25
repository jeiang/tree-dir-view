//! What is to be deleted, what that would free, and how it went. Threads of its
//! own look and delete; the scan's lock guards everything in it.
const std = @import("std");
const assert = std.debug.assert;
const constants = @import("constants.zig");
const darwin = @import("darwin.zig");
const entry_module = @import("entry.zig");
const guard_module = @import("guard.zig");
const Guard = guard_module.Guard;
const Listing = @import("listing.zig").Listing;
const mac = @import("mac.zig");
const measure_module = @import("measure.zig");
const Measure = measure_module.Measure;
const Totals = measure_module.Totals;
const memory = @import("memory.zig");
const remove_module = @import("remove.zig");
const Scan = @import("scan.zig").Scan;
const tree_module = @import("tree.zig");
const none = tree_module.none;
const PathBuffer = tree_module.PathBuffer;
const Tree = tree_module.Tree;

/// Why something is still there.
pub const Problem = guard_module.Refusal || remove_module.Error || error{
    NotByFinder,
    /// The user did not let size-view ask Finder.
    FinderDenied,
    NotUploaded,
};

pub const Target = struct {
    /// What the scan found there, and the folder it found it in.
    volume: u8,
    id: u64,
    folder_id: u64,
    bytes: u64,
    path_offset: u32 = 0,
    path_size: u16 = 0,
    gone: bool = false,
    problem: ?Problem = null,
};

pub const Method = enum { trash, delete, remove_download };

pub const Deletion = struct {
    scan: *Scan,
    io: std.Io,
    targets: []Target,
    targets_count: u32 = 0,
    paths: []u8,
    paths_size: u32 = 0,

    /// The user sees it.
    open: bool = false,
    state: State = .asking,
    method: Method = .trash,
    totals: Totals = .{},
    /// The totals are of all of them.
    measured: bool = false,
    in_cloud: bool = false,
    /// The target at work.
    at: u32 = 0,
    progress: remove_module.Progress = .{},
    /// Counts the lists asked about: a thread for one before gives up.
    number: u32 = 0,

    pub const State = enum {
        /// The user has yet to choose.
        asking,
        working,
        /// Some of it is still there, and the user is told why.
        failed,
        done,
    };

    pub fn init(deletion: *Deletion, scan: *Scan, io: std.Io) error{OutOfMemory}!void {
        deletion.* = .{
            .scan = scan,
            .io = io,
            .targets = try memory.reserve(Target, constants.targets_max),
            .paths = try memory.reserve(u8, constants.target_paths_max),
        };
    }

    pub fn all(deletion: *const Deletion) []const Target {
        return deletion.targets[0..deletion.targets_count];
    }

    pub fn path(deletion: *const Deletion, target: *const Target) []const u8 {
        return deletion.paths[target.path_offset..][0..target.path_size];
    }

    /// How many something speaks against.
    pub fn problems_count(deletion: *const Deletion) u32 {
        var count: u32 = 0;
        for (deletion.all()) |*target| count += @intFromBool(target.problem != null);
        return count;
    }

    /// Starts a new list.
    pub fn clear(deletion: *Deletion) void {
        assert(deletion.state != .working);
        deletion.targets_count = 0;
        deletion.paths_size = 0;
        deletion.number += 1;
    }

    pub fn add(deletion: *Deletion, target: Target, at_path: []const u8) error{TooMany}!void {
        if (deletion.targets_count == deletion.targets.len) return error.TooMany;
        if (deletion.paths.len - deletion.paths_size < at_path.len) return error.TooMany;
        @memcpy(deletion.paths[deletion.paths_size..][0..at_path.len], at_path);
        const added = &deletion.targets[deletion.targets_count];
        added.* = target;
        added.path_offset = deletion.paths_size;
        added.path_size = @intCast(at_path.len);
        deletion.paths_size += @intCast(at_path.len);
        deletion.targets_count += 1;
    }

    /// Adds each thing in a folder of the tree, as it is on the disk now.
    pub fn add_contents(
        deletion: *Deletion,
        folder: u32,
        at_path: [:0]const u8,
    ) (error{ TooMany, OutOfMemory } || Listing.Error)!void {
        const tree = deletion.scan.visible().?;
        const holder = &tree.nodes[folder];
        const gpa = std.heap.c_allocator;
        const buffer = try gpa.alignedAlloc(u8, .@"8", constants.listing_buffer_bytes);
        defer gpa.free(buffer);
        var listing = try Listing.open(at_path, buffer);
        defer listing.close();
        while (try listing.next()) |found| {
            var records = found;
            while (records.next() catch return error.Unreadable) |entry| {
                // Finder's own note of where things were.
                if (entry.id == 0 or std.mem.eql(u8, entry.name, ".DS_Store")) continue;
                const node = tree.find_in(folder, entry.id, entry.name);
                var path_buffer: PathBuffer = undefined;
                const parts = .{ at_path, entry.name };
                const whole = std.mem.print(&path_buffer, "{s}/{s}", parts) catch continue;
                try deletion.add(.{
                    .volume = holder.volume,
                    .id = entry.id,
                    .folder_id = holder.id,
                    .bytes = if (node) |at| tree.nodes[at].total_bytes else entry.share_bytes(),
                }, whole);
            }
        }
    }

    /// Asks the user, and finds out meanwhile what it would free.
    pub fn ask(deletion: *Deletion) void {
        assert(deletion.targets_count > 0);
        std.mem.sortUnstable(Target, deletion.targets[0..deletion.targets_count], {}, larger);
        deletion.open = true;
        deletion.state = .asking;
        deletion.totals = .{};
        deletion.measured = false;
        deletion.in_cloud = false;
        const thread = std.Thread.spawn(.{}, look, .{ deletion, deletion.number }) catch return;
        thread.detach();
    }

    fn larger(_: void, a: Target, b: Target) bool {
        return a.bytes > b.bytes;
    }

    pub fn start(deletion: *Deletion, method: Method) void {
        assert(deletion.state == .asking);
        deletion.number += 1;
        deletion.method = method;
        deletion.at = 0;
        deletion.progress = .{};
        const thread = std.Thread.spawn(.{}, work, .{deletion}) catch return;
        thread.detach();
        deletion.open = true;
        deletion.state = .working;
    }

    pub fn close(deletion: *Deletion) void {
        if (deletion.state == .working) return;
        deletion.number += 1;
        deletion.open = false;
    }

    const Work = struct { index: u32, target: Target, device: u32, path: [:0]const u8 };

    /// A target for a thread, with its path. Null when the list is no longer
    /// the one the thread is for, or has no more.
    fn take(deletion: *Deletion, number: u32, index: u32, buffer: *PathBuffer) ?Work {
        deletion.scan.lock.lock();
        defer deletion.scan.lock.unlock();
        if (deletion.number != number or index >= deletion.targets_count) return null;
        const target = deletion.targets[index];
        const text = deletion.path(&target);
        deletion.at = index;
        return .{
            .index = index,
            .target = target,
            .device = deletion.scan.disk.volumes[target.volume].device,
            .path = std.mem.printSentinel(buffer, "{s}", .{text}, 0) catch unreachable,
        };
    }

    /// A thread's: finds what may not go, and what the rest frees.
    fn look(deletion: *Deletion, number: u32) void {
        darwin.never_download() catch return;
        const gpa = std.heap.c_allocator;
        const listing_bytes = constants.listing_buffer_bytes;
        const buffer = gpa.alignedAlloc(u8, .@"8", listing_bytes) catch return;
        defer gpa.free(buffer);
        var guard: Guard = undefined;
        const guarded = load_guard(&guard);
        var measure: Measure = .{};
        defer measure.deinit();

        for (0..constants.targets_max) |i| {
            const index: u32 = @intCast(i);
            var path_buffer: PathBuffer = undefined;
            const item = deletion.take(number, index, &path_buffer) orelse break;
            const checked = if (guarded)
                guard.check(item.path, item.device, item.target.id)
            else
                error.Kept;
            if (checked) |_| {
                measure.add(item.path) catch continue;
                if (mac.is_in_cloud(item.path)) {
                    if (!deletion.tell(number, .in_cloud)) return;
                }
            } else |problem| {
                if (!deletion.tell(number, .{ .problem = .{ index, problem } })) return;
            }
            while (measure.step(buffer) catch return) {
                if (!deletion.tell(number, .{ .totals = measure.totals })) return;
            }
        }
        _ = deletion.tell(number, .{ .totals = measure.totals });
        _ = deletion.tell(number, .measured);
    }

    const News = union(enum) {
        in_cloud,
        measured,
        totals: Totals,
        problem: struct { u32, Problem },
    };

    /// False when the user has decided meanwhile.
    fn tell(deletion: *Deletion, number: u32, news: News) bool {
        deletion.scan.lock.lock();
        defer deletion.scan.lock.unlock();
        if (deletion.number != number) return false;
        switch (news) {
            .in_cloud => deletion.in_cloud = true,
            .measured => deletion.measured = true,
            .totals => |totals| deletion.totals = totals,
            .problem => |found| deletion.targets[found[0]].problem = found[1],
        }
        return true;
    }

    fn load_guard(guard: *Guard) bool {
        const home = guard_module.home_path() orelse return false;
        guard.load(home) catch return false;
        return true;
    }

    /// A thread's: deletes all that may go.
    fn work(deletion: *Deletion) void {
        // best effort: then deleting may first download what is in the cloud.
        darwin.never_download() catch {};
        var guard: Guard = undefined;
        const guarded = load_guard(&guard);
        const number = deletion.number;
        for (0..constants.targets_max) |i| {
            const index: u32 = @intCast(i);
            var path_buffer: PathBuffer = undefined;
            const item = deletion.take(number, index, &path_buffer) orelse break;
            if (item.target.problem != null) continue;
            const result = if (guarded) deletion.treat(&guard, &item) else error.Kept;
            deletion.note(index, if (result) null else |problem| problem);
        }
        if (deletion.method == .trash) deletion.ask_finder();
        deletion.finish();
    }

    fn note(deletion: *Deletion, index: u32, problem: ?Problem) void {
        deletion.scan.lock.lock();
        defer deletion.scan.lock.unlock();
        deletion.targets[index].problem = problem;
        deletion.targets[index].gone = problem == null;
    }

    fn treat(deletion: *Deletion, guard: *const Guard, item: *const Work) Problem!void {
        if (deletion.progress.stop.load(.monotonic)) return error.Stopped;
        _ = try guard.check(item.path, item.device, item.target.id);
        switch (deletion.method) {
            .trash => {
                var buffer: PathBuffer = undefined;
                const landed = try mac.move_to_trash(item.path, &buffer);
                deletion.settle(item, .{ .moved = landed });
            },
            .delete => {
                const target = &item.target;
                const progress = &deletion.progress;
                remove_module.remove(item.path, item.device, target.id, progress) catch |err| {
                    deletion.recount(item);
                    return err;
                };
                deletion.settle(item, .gone);
            },
            .remove_download => {
                try mac.remove_download(item.path);
                deletion.recount(item);
            },
        }
    }

    /// Finder can delete what is someone else's: it asks for the password.
    fn ask_finder(deletion: *Deletion) void {
        const script =
            \\on run paths
            \\  set things to {}
            \\  repeat with place in paths
            \\    set end of things to POSIX file (contents of place) as alias
            \\  end repeat
            \\  with timeout of 3600 seconds
            \\    tell application "Finder" to delete things
            \\  end timeout
            \\end run
        ;
        var arguments: [3 + constants.finder_max][]const u8 = undefined;
        arguments[0..3].* = .{ "/usr/bin/osascript", "-e", script };
        var indexes: [constants.finder_max]u32 = undefined;
        var count: u32 = 0;
        // Only this thread changes the targets while it works.
        for (deletion.all(), 0..) |*target, index| {
            if (count == indexes.len) break;
            const problem = target.problem orelse continue;
            if (problem != error.NotAllowed or deletion.is_symlink(target)) continue;
            arguments[3 + count] = deletion.path(target);
            indexes[count] = @intCast(index);
            count += 1;
        }
        if (count == 0) return;
        const gpa = std.heap.c_allocator;
        const argv = arguments[0 .. 3 + count];
        const result = std.process.run(gpa, deletion.io, .{ .argv = argv }) catch return;
        defer gpa.free(result.stdout);
        defer gpa.free(result.stderr);
        // errAEEventNotPermitted
        const denied = std.mem.find(u8, result.stderr, "-1743") != null;
        for (indexes[0..count]) |index| {
            deletion.settle_finders(index, if (denied) error.FinderDenied else error.NotByFinder);
        }
    }

    /// Finder would follow a symlink and delete what it leads to.
    fn is_symlink(deletion: *const Deletion, target: *const Target) bool {
        const entry = entry_module.look(deletion.path(target)) orelse return true;
        return entry.kind == .symlink;
    }

    /// Finds out whether Finder deleted a target.
    fn settle_finders(deletion: *Deletion, index: u32, problem: Problem) void {
        var path_buffer: PathBuffer = undefined;
        const item = deletion.take(deletion.number, index, &path_buffer).?;
        const left = entry_module.look(item.path) orelse {
            var landed: PathBuffer = undefined;
            const home = guard_module.home_path() orelse "";
            const name = item.path[std.mem.findScalarLast(u8, item.path, '/').? + 1 ..];
            const parts = .{ home, name };
            const place = std.mem.print(&landed, "{s}/.Trash/{s}", parts) catch "";
            deletion.settle(&item, .{ .moved = place });
            return deletion.note(index, null);
        };
        if (left.id == item.target.id) deletion.note(index, problem);
    }

    const Fate = union(enum) { gone, moved: []const u8 };

    /// Shows in the tree what became of a target.
    fn settle(deletion: *Deletion, item: *const Work, fate: Fate) void {
        const scan = deletion.scan;
        scan.lock.lock();
        defer scan.lock.unlock();
        const tree = scan.visible() orelse return;
        const target = &item.target;
        const folder = tree.find(target.volume, target.folder_id) orelse return;
        const name = item.path[std.mem.findScalarLast(u8, item.path, '/').? + 1 ..];
        const bytes: i64 = @intCast(target.bytes);
        const node = tree.find_in(folder, target.id, name);
        const trash = switch (fate) {
            .gone => null,
            .moved => |place| trash_node(tree, &scan.disk, place),
        };
        if (node) |index| {
            const called = if (fate == .moved) std.fs.path.basename(fate.moved) else name;
            if (trash) |into| {
                tree.move(index, into, called) catch tree.remove(index);
            } else tree.remove(index);
        } else {
            tree.count_small(folder, -bytes, -1);
            if (trash) |into| tree.count_small(into, bytes, 1);
        }
        scan.generation += 1;
    }

    /// The node of the Trash that holds `place`. An empty one is too small to be
    /// in the tree, and is added.
    fn trash_node(tree: *Tree, disk: *const @import("disk.zig").Disk, place: []const u8) ?u32 {
        const folder = std.fs.path.dirname(place) orelse return null;
        const above = std.fs.path.dirname(folder) orelse return null;
        const trash = entry_module.look(folder) orelse return null;
        const volume = disk.volume_on(trash.device) orelse return null;
        if (tree.find(volume, trash.id)) |found| return found;
        const holder = entry_module.look(above) orelse return null;
        const parent = tree.find(volume, holder.id) orelse return null;
        const name = std.fs.path.basename(folder);
        const made = tree.add_child(parent, .folder, name) catch return null;
        tree.nodes[made].id = trash.id;
        tree.nodes[made].volume = volume;
        return made;
    }

    /// Looks again at a target that is still there, in part or without its
    /// contents.
    fn recount(deletion: *Deletion, item: *const Work) void {
        const gpa = std.heap.c_allocator;
        const listing_bytes = constants.listing_buffer_bytes;
        const buffer = gpa.alignedAlloc(u8, .@"8", listing_bytes) catch return;
        defer gpa.free(buffer);
        var measure: Measure = .{};
        defer measure.deinit();
        measure.add(item.path) catch return;
        while (measure.step(buffer) catch return) {}

        const scan = deletion.scan;
        scan.lock.lock();
        defer scan.lock.unlock();
        deletion.targets[item.index].bytes = measure.totals.bytes;
        const tree = scan.visible() orelse return;
        const folder = tree.find(item.target.volume, item.target.folder_id) orelse return;
        const name = item.path[std.mem.findScalarLast(u8, item.path, '/').? + 1 ..];
        if (tree.find_in(folder, item.target.id, name)) |node| {
            tree.recount_node(node, &measure.totals);
        }
        scan.generation += 1;
    }

    fn finish(deletion: *Deletion) void {
        const scan = deletion.scan;
        scan.lock.lock();
        defer scan.lock.unlock();
        scan.disk.refresh();
        const failed = deletion.problems_count() > 0;
        deletion.state = if (failed) .failed else .done;
        deletion.open = failed;
    }
};
