//! One reading of the whole disk, on threads of its own: every volume is swept,
//! the folders that hold the bytes are asked for their clones, and what is
//! left are the folders and files large enough to show.
const std = @import("std");
const assert = std.debug.assert;
const constants = @import("constants.zig");
const darwin = @import("darwin.zig");
const Disk = @import("disk.zig").Disk;
const entry_module = @import("entry.zig");
const Listing = @import("listing.zig").Listing;
const Lock = @import("lock.zig").Lock;
const sweep_module = @import("sweep.zig");
const Sweep = sweep_module.Sweep;
const tree_module = @import("tree.zig");
const Tree = tree_module.Tree;

/// Divided among the threads of a phase.
const Memory = []align(memory_alignment) u8;
const memory_alignment = 8;
const memory_bytes = constants.sweep_workers * constants.sweep_buffer_bytes;

/// How much of the time a scan sweeps. It asks for clones in the rest.
const sweeping_part = 0.7;

pub const Phase = enum {
    /// Reading the volumes.
    sweeping,
    /// Asking for the clones.
    sharing,
    done,
    failed,
};

pub const Scan = struct {
    /// What the tree shown is of.
    disk: Disk = .{},
    /// What was found, large enough to show. Only once `found`.
    tree: Tree = undefined,
    found: bool = false,
    /// The scan at work.
    growing: Tree = undefined,
    growing_ready: bool = false,
    growing_disk: Disk = .{},
    phase: Phase = .done,
    /// Volumes that could not be read to the end.
    failures: [constants.volumes_max]bool = @splat(false),
    /// The part of what is used that macOS frees by itself when it is needed.
    purgeable_bytes: u64 = 0,
    /// Changes when indexes into the tree shown are void.
    generation: u32 = 0,
    /// When the reading of what is shown began.
    started_s: i64 = 0,
    growing_started_s: i64 = 0,
    /// How far a scan is that another process makes, while one does.
    elsewhere: ?f32 = null,
    /// The tree shown was made as an administrator.
    as_root: bool = false,
    /// What went wrong with the last scan, for the user.
    trouble: []const u8 = "",
    /// Folders asked for their clones, of how many.
    recounted: std.atomic.Value(u32) = .init(0),
    recounts_count: u32 = 0,
    /// Guards everything above.
    lock: Lock = .{},
    canceled: std.atomic.Value(bool) = .init(false),

    pub const Error = Disk.LoadError || tree_module.Error || std.Thread.SpawnError ||
        error{Canceled};

    /// The tree to show. Hold the lock while using it.
    pub fn visible(scan: *Scan) ?*Tree {
        if (scan.found) return &scan.tree;
        if (scan.growing_ready) return &scan.growing;
        return null;
    }

    /// The folder or volume at a path, when it is in the tree shown.
    pub fn find_path(scan: *Scan, path: []const u8) ?u32 {
        const tree = scan.visible() orelse return null;
        const entry = entry_module.look(path) orelse return null;
        const volume = scan.disk.volume_on(entry.device) orelse return null;
        return tree.find(volume, entry.id);
    }

    pub fn running(scan: *const Scan) bool {
        return scan.phase == .sweeping or scan.phase == .sharing;
    }

    /// The part of the reading that is done.
    pub fn progress(scan: *const Scan) f32 {
        if (scan.elsewhere) |done| return done;
        var items_count: u64 = 1;
        const disk = &scan.growing_disk;
        for (disk.volumes[0..disk.volumes_count]) |*volume| {
            items_count += volume.items_count;
        }
        return switch (scan.phase) {
            .done, .failed => 1,
            .sweeping => at: {
                if (!scan.growing_ready) break :at 0;
                const seen_count = scan.growing.nodes[tree_module.root].items_count;
                break :at sweeping_part * @min(part(seen_count, items_count), 1);
            },
            .sharing => at: {
                const asked_count = scan.recounted.load(.monotonic);
                const rest = part(asked_count, @max(scan.recounts_count, 1));
                break :at sweeping_part + (1 - sweeping_part) * @min(rest, 1);
            },
        };
    }

    fn part(of: u64, whole: u64) f32 {
        return @floatCast(@as(f64, @floatFromInt(of)) / @as(f64, @floatFromInt(whole)));
    }

    /// Reads the disk. Call from a thread of its own.
    pub fn run(scan: *Scan) void {
        scan.read_disk() catch {
            scan.lock.lock();
            defer scan.lock.unlock();
            if (scan.growing_ready) scan.growing.deinit();
            scan.growing_ready = false;
            scan.failures = @splat(false);
            scan.phase = .failed;
        };
    }

    fn read_disk(scan: *Scan) Error!void {
        var disk: Disk = undefined;
        try disk.load();
        try scan.begin(&disk);
        const gpa = std.heap.c_allocator;
        const memory = try gpa.alignedAlloc(u8, .fromByteUnits(memory_alignment), memory_bytes);
        defer gpa.free(memory);

        try scan.sweep_volumes(memory);
        scan.growing.forget_ids();
        scan.leave_out_grafts();
        scan.set_phase(.sharing);
        try scan.recount_clones(memory);
        if (scan.canceled.load(.monotonic)) return error.Canceled;
        try scan.finish();
    }

    fn begin(scan: *Scan, disk: *const Disk) Error!void {
        var tree: Tree = undefined;
        try tree.init();
        errdefer tree.deinit();
        try tree.plant(disk);
        scan.lock.lock();
        defer scan.lock.unlock();
        assert(!scan.growing_ready);
        scan.growing = tree;
        scan.growing_ready = true;
        scan.growing_disk = disk.*;
        scan.growing_started_s = darwin.time(null);
        scan.recounted.store(0, .monotonic);
        scan.recounts_count = 0;
        scan.failures = @splat(false);
        scan.phase = .sweeping;
        if (scan.found) return;
        scan.disk = disk.*;
        scan.started_s = scan.growing_started_s;
        scan.generation += 1;
    }

    fn set_phase(scan: *Scan, phase: Phase) void {
        scan.lock.lock();
        defer scan.lock.unlock();
        scan.phase = phase;
    }

    fn sweep_volumes(scan: *Scan, memory: Memory) Error!void {
        var sweep: Sweep = .{
            .disk = &scan.growing_disk,
            .tree = &scan.growing,
            .tree_lock = &scan.lock,
            .canceled = &scan.canceled,
        };
        try on_workers(constants.sweep_workers, sweep_worker, .{&sweep}, memory);
        for (sweep.failures, &scan.failures) |failure, *failed| {
            failed.* = failure != null;
            if (failure == null) continue;
            if (failure.? == error.OutOfMemory) return error.OutOfMemory;
        }
    }

    fn sweep_worker(sweep: *Sweep, worker: u8, buffer: Memory) void {
        // best effort: a sweep describes files and opens none, so downloads none.
        darwin.never_download() catch {};
        sweep.work(worker, buffer);
    }

    /// macOS shows what is in some disk images (cryptexes) in folders of the
    /// volume they are on. Those bytes are the image file's.
    fn leave_out_grafts(scan: *Scan) void {
        const tree = &scan.growing;
        for (tree.nodes[0..tree.nodes_count], 0..) |*node, index| {
            if (!node.traits.pinned) continue;
            const device = scan.growing_disk.volumes[node.volume].device;
            var buffer: [entry_module.describe_bytes_max]u8 = undefined;
            const entry = entry_module.describe_by_id(device, node.id, &buffer) catch continue;
            // An ordinary folder has its own ID here, a graft its ID in the image.
            if (entry.clone_id != tree_module.volume_root_id) continue;
            scan.lock.lock();
            defer scan.lock.unlock();
            tree.clear(@intCast(index));
            if (!scan.found) scan.generation += 1;
        }
    }

    fn recount_clones(scan: *Scan, memory: Memory) Error!void {
        const gpa = std.heap.c_allocator;
        const tree = &scan.growing;
        var folders: std.ArrayList(u32) = .empty;
        defer folders.deinit(gpa);
        for (0..tree.nodes_count) |index| {
            if (tree.worth_recounting(@intCast(index))) try folders.append(gpa, @intCast(index));
        }
        // The fullest first, so that the sizes on screen settle early.
        std.mem.sort(u32, folders.items, tree, struct {
            fn fuller(t: *const Tree, a: u32, b: u32) bool {
                return t.nodes[a].own_bytes > t.nodes[b].own_bytes;
            }
        }.fuller);
        scan.recounts_count = @intCast(folders.items.len);
        var recount: Recount = .{ .scan = scan, .folders = folders.items };
        try on_workers(constants.recount_workers, Recount.work, .{&recount}, memory);
    }

    /// Shows what was found and gives back the memory of what is too small.
    fn finish(scan: *Scan) Error!void {
        var details: Tree = undefined;
        try details.init();
        errdefer details.deinit();
        // Only this thread changes the growing tree now.
        try add_hidden(&scan.growing, &scan.growing_disk);
        try details.copy_details(&scan.growing);

        scan.lock.lock();
        defer scan.lock.unlock();
        scan.growing.deinit();
        scan.growing_ready = false;
        scan.as_root = false;
        scan.replace_tree(&scan.growing_disk, details);
    }

    /// Shows a tree that another process made as root.
    pub fn show(scan: *Scan, disk: *const Disk, tree: Tree) void {
        scan.lock.lock();
        defer scan.lock.unlock();
        scan.failures = @splat(false);
        scan.as_root = true;
        scan.replace_tree(disk, tree);
    }

    fn replace_tree(scan: *Scan, disk: *const Disk, tree: Tree) void {
        if (scan.found) scan.tree.deinit();
        scan.disk = disk.*;
        scan.tree = tree;
        scan.found = true;
        scan.started_s = scan.growing_started_s;
        scan.generation += 1;
        scan.phase = .done;
    }
};

/// What the threads that ask for clones share.
const Recount = struct {
    scan: *Scan,
    folders: []const u32,
    next: std.atomic.Value(u32) = .init(0),
    volumes: [constants.volumes_max]Sample = @splat(.{}),

    /// How much the clones changed on a volume, from its fullest folder on.
    const Sample = struct {
        folders_count: std.atomic.Value(u32) = .init(0),
        bytes: std.atomic.Value(u64) = .init(0),
        shared_bytes: std.atomic.Value(u64) = .init(0),

        fn has_few_clones(sample: *const Sample) bool {
            const asked = sample.folders_count.load(.monotonic);
            if (asked < constants.clones_folders_sample) return false;
            const shared_bytes = sample.shared_bytes.load(.monotonic);
            return shared_bytes < sample.bytes.load(.monotonic) / constants.clones_part_min;
        }
    };

    fn work(recount: *Recount, _: u8, buffer: Memory) void {
        // Without this a folder kept in the cloud would be downloaded to list it.
        darwin.never_download() catch return;
        for (0..recount.folders.len) |_| {
            const at = recount.next.fetchAdd(1, .monotonic);
            if (at >= recount.folders.len) return;
            recount.scan.recounted.store(at, .monotonic);
            if (recount.scan.canceled.load(.monotonic)) return;
            const folder = recount.folders[at];
            const node = &recount.scan.growing.nodes[folder];
            const sample = &recount.volumes[node.volume];
            if (sample.has_few_clones()) continue;
            const before = node.own_bytes;
            recount.ask(folder, buffer);
            _ = sample.folders_count.fetchAdd(1, .monotonic);
            _ = sample.bytes.fetchAdd(before, .monotonic);
            _ = sample.shared_bytes.fetchAdd(before -| node.own_bytes, .monotonic);
        }
    }

    /// A folder that cannot be listed keeps what the sweep said of it.
    fn ask(recount: *Recount, folder: u32, buffer: Memory) void {
        const scan = recount.scan;
        const node = &scan.growing.nodes[folder];
        const device = scan.growing_disk.volumes[node.volume].device;
        var path_buffer: [entry_module.id_path_bytes_max]u8 = undefined;
        const path = entry_module.id_path(device, node.id, &path_buffer);
        var listing = Listing.open(path, buffer) catch return;
        defer listing.close();
        var started = false;
        // Every answer has at least one entry of a folder that has an end.
        while (listing.next() catch return) |found| {
            var records = found;
            scan.lock.lock();
            defer scan.lock.unlock();
            if (!started) scan.growing.clear_files(folder);
            started = true;
            scan.growing.recount(folder, &records) catch return;
        }
    }
};

/// What the disk says is used and no folder accounts for: folders only root
/// can read, and the file system's own records.
fn add_hidden(tree: *Tree, disk: *const Disk) tree_module.Error!void {
    const seen_bytes = tree.nodes[tree_module.root].total_bytes;
    const hidden_bytes = disk.used_bytes() -| seen_bytes;
    if (hidden_bytes == 0) return;
    const index = try tree.add_child(tree_module.root, .hidden, "Not readable");
    tree.add_bytes(index, hidden_bytes);
}

/// Runs `function(args..., worker, memory)` on `count` threads, each with its
/// piece of the memory, and waits for all of them.
fn on_workers(comptime count: u8, comptime function: anytype, args: anytype, memory: Memory) !void {
    assert(memory.len == memory_bytes);
    const piece_bytes: usize = @divExact(memory_bytes, @as(usize, count));
    comptime assert(piece_bytes % memory_alignment == 0);
    const Start = struct {
        fn worker(shared: @TypeOf(args), number: u8, piece: Memory) void {
            // best effort: without it macOS may run the thread on slower cores.
            _ = std.c.pthread_set_qos_class_self_np(.USER_INITIATED, 0);
            @call(.auto, function, shared ++ .{ number, piece });
        }
    };
    var threads: [count]std.Thread = undefined;
    var started: u8 = 0;
    defer for (threads[0..started]) |thread| thread.join();
    for (&threads, 0..) |*thread, i| {
        const number: u8 = @intCast(i);
        const piece: Memory = @alignCast(memory[i * piece_bytes ..][0..piece_bytes]);
        const options: std.Thread.SpawnConfig = .{ .stack_size = constants.worker_stack_bytes };
        thread.* = std.Thread.spawn(options, Start.worker, .{ args, number, piece }) catch |err| {
            // One is enough to finish the work.
            if (started > 0) return;
            return err;
        };
        started += 1;
    }
}
