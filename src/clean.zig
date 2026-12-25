//! Suggestions of what to clean. The rules are applied to what the scan found;
//! what a name alone cannot tell is then looked up on the disk.
const std = @import("std");
const assert = std.debug.assert;
const constants = @import("constants.zig");
const darwin = @import("darwin.zig");
const entry_module = @import("entry.zig");
const guard = @import("guard.zig");
const mac = @import("mac.zig");
const memory = @import("memory.zig");
const rules = @import("clean_rules.zig");
pub const Group = rules.Group;
const Scan = @import("scan.zig").Scan;
const tree_module = @import("tree.zig");
const none = tree_module.none;
const PathBuffer = tree_module.PathBuffer;
const root = tree_module.root;
const Tree = tree_module.Tree;

const week_s = 7 * std.time.s_per_day;
/// Folders of apps that were touched since are not said to be left behind.
const left_behind_age_s = 30 * std.time.s_per_day;
const old_download_age_s = 90 * std.time.s_per_day;

pub const Suggestion = struct {
    group: Group,
    /// To be deleted.
    ticked: bool = false,
    /// The user ticked or unticked it.
    chosen: bool = false,
    /// The app it belongs to is running.
    in_use: bool = false,
    /// Something in it changed within a week.
    recent: bool = false,
    volume: u8,
    id: u64,
    folder_id: u64,
    bytes: u64,
    changed_s: u32,
    /// In the list's text.
    path_offset: u32 = 0,
    path_size: u16 = 0,
    title_offset: u32 = 0,
    title_size: u16 = 0,
    owner_offset: u32 = 0,
    owner_size: u16 = 0,
    /// The owner is the name of a program, not of a folder that may be its.
    owner_known: bool = false,
    proof: Proof = .none,
    /// What belongs to one app is together, and the first of it stands for all:
    /// how many they are, 0 for the others, and what they take.
    run_count: u32 = 0,
    run_bytes: u64 = 0,

    /// What has yet to be looked up for it to be suggested.
    const Proof = union(enum) {
        none,
        artifact: *const rules.Artifact,
        /// No app has the identifier that its folder is named after.
        app_is_gone,
    };
};

pub const List = struct {
    items: []Suggestion,
    count: u32 = 0,
    text: []u8,
    text_size: u32 = 0,
    /// For each command, what its folder takes; none where there is none.
    commands: [rules.commands.len]?u64 = @splat(null),
    trash_bytes: u64 = 0,

    fn init() error{OutOfMemory}!List {
        return .{
            .items = try memory.reserve(Suggestion, constants.targets_max),
            .text = try memory.reserve(u8, constants.target_paths_max),
        };
    }

    pub fn all(list: *const List) []Suggestion {
        return list.items[0..list.count];
    }

    pub fn path(list: *const List, item: *const Suggestion) []const u8 {
        return list.text[item.path_offset..][0..item.path_size];
    }

    pub fn title(list: *const List, item: *const Suggestion) []const u8 {
        return list.text[item.title_offset..][0..item.title_size];
    }

    pub fn of_group(list: *const List, group: Group) []Suggestion {
        var first: usize = 0;
        while (first < list.count and list.items[first].group != group) first += 1;
        var end = first;
        while (end < list.count and list.items[end].group == group) end += 1;
        return list.items[first..end];
    }

    /// The suggestions that the one at `index` stands for.
    pub fn run(list: *const List, index: u32) []Suggestion {
        return list.items[index..][0..list.items[index].run_count];
    }

    fn owner(list: *const List, item: *const Suggestion) []const u8 {
        return list.text[item.owner_offset..][0..item.owner_size];
    }

    fn keep(list: *List, text: []const u8) ?u32 {
        if (list.text.len - list.text_size < text.len) return null;
        @memcpy(list.text[list.text_size..][0..text.len], text);
        list.text_size += @intCast(text.len);
        return list.text_size - @as(u32, @intCast(text.len));
    }
};

pub const Cleaner = struct {
    scan: *Scan,
    /// What is shown. The scan's lock guards it.
    list: List,
    /// The tree that it was made from.
    generation: u32 = 0,
    /// A thread is at work on the next.
    working: bool = false,
    making: List,
    wake: *const fn () void,

    pub fn init(cleaner: *Cleaner, scan: *Scan, wake: *const fn () void) error{OutOfMemory}!void {
        cleaner.* = .{ .scan = scan, .list = try .init(), .making = try .init(), .wake = wake };
    }

    /// Makes new suggestions when the tree has changed. Hold the scan's lock.
    pub fn refresh(cleaner: *Cleaner) void {
        if (cleaner.working or !cleaner.scan.found) return;
        if (cleaner.generation == cleaner.scan.generation) return;
        const thread = std.Thread.spawn(.{}, make, .{cleaner}) catch return;
        thread.detach();
        cleaner.working = true;
    }

    /// What the ticked ones take.
    pub fn ticked_bytes(cleaner: *const Cleaner) u64 {
        var bytes: u64 = 0;
        for (cleaner.list.all()) |*item| bytes += if (item.ticked) item.bytes else 0;
        return bytes;
    }

    /// Looks again which apps are running, and unticks what they use.
    pub fn check_running(cleaner: *Cleaner) void {
        mark_in_use(&cleaner.list);
        for (cleaner.list.all()) |*item| {
            if (item.in_use) item.ticked = false;
        }
    }

    fn make(cleaner: *Cleaner) void {
        const list = &cleaner.making;
        list.count = 0;
        list.text_size = 0;
        list.commands = @splat(null);
        list.trash_bytes = 0;
        const generation = at: {
            cleaner.scan.lock.lock();
            defer cleaner.scan.lock.unlock();
            collect(cleaner.scan, list);
            break :at cleaner.scan.generation;
        };
        prove(list);
        name_apps(list);
        mark_in_use(list);
        for (list.all()) |*item| item.ticked = item.group.info().rebuilds and !item.in_use;
        arrange(list);
        {
            cleaner.scan.lock.lock();
            defer cleaner.scan.lock.unlock();
            keep_choices(&cleaner.list, list);
            std.mem.swap(List, &cleaner.list, &cleaner.making);
            cleaner.generation = generation;
            cleaner.working = false;
        }
        cleaner.wake();
    }

    /// What the user ticked or unticked stays so.
    fn keep_choices(from: *const List, to: *List) void {
        for (to.all()) |*item| {
            for (from.all()) |*old| {
                if (old.id != item.id or old.volume != item.volume) continue;
                item.chosen = old.chosen;
                if (old.chosen and !item.in_use) item.ticked = old.ticked;
                break;
            }
        }
    }
};

fn collect(scan: *Scan, list: *List) void {
    const tree = scan.visible().?;
    const home_path = guard.home_path() orelse return;
    const home = scan.find_path(home_path) orelse return;
    var collector: Collector = .{
        .scan = scan,
        .tree = tree,
        .list = list,
        .home = home,
        .now_s = darwin.time(null),
    };
    collector.take_places();
    collector.take_sandboxes();
    collector.take_chromium_caches();
    collector.take_projects();
    collector.take_downloads();
    collector.take_left_behind();
    for (&rules.commands, &list.commands) |*command, *bytes| {
        const in_home = command.folder[0] == '~';
        const found = if (in_home)
            descend(tree, home, command.folder[2..])
        else
            scan.find_path(command.folder);
        bytes.* = tree.nodes[found orelse continue].total_bytes;
    }
    if (child(tree, home, ".Trash")) |trash| list.trash_bytes = tree.nodes[trash].total_bytes;
}

/// The folder at a path below another one.
fn descend(tree: *const Tree, from: u32, path: []const u8) ?u32 {
    var at = from;
    var names = std.mem.splitScalar(u8, path, '/');
    while (names.next()) |name| at = child(tree, at, name) orelse return null;
    return at;
}

fn child(tree: *const Tree, folder: u32, name: []const u8) ?u32 {
    var at = tree.nodes[folder].first_child;
    while (at != none) : (at = tree.nodes[at].next_sibling) {
        if (std.mem.eql(u8, tree.name(at), name)) return at;
    }
    return null;
}

/// Applies the rules to the tree.
const Collector = struct {
    scan: *Scan,
    tree: *const Tree,
    list: *List,
    home: u32,
    now_s: i64,

    const Suggest = struct {
        group: Group,
        /// By default its name.
        title: []const u8 = "",
        owner: []const u8 = "",
        owner_known: bool = false,
        proof: Suggestion.Proof = .none,
    };

    fn suggest(collector: *Collector, node: u32, what: Suggest) void {
        const tree = collector.tree;
        const list = collector.list;
        const found = &tree.nodes[node];
        if (list.count == list.items.len or found.total_bytes == 0) return;
        for (list.all()) |*item| {
            if (item.id == found.id and item.volume == found.volume) return;
        }
        var buffer: PathBuffer = undefined;
        const path = tree.path(&collector.scan.disk, node, &buffer) orelse return;
        const title = if (what.title.len > 0) what.title else tree.name(node);
        const owner = if (what.owner.len > 0) what.owner else tree.name(node);
        const age_s = collector.now_s - found.newest_s;
        list.items[list.count] = .{
            .group = what.group,
            .recent = age_s < week_s,
            .volume = found.volume,
            .id = found.id,
            .folder_id = tree.nodes[found.parent].id,
            .bytes = found.total_bytes,
            .changed_s = found.newest_s,
            .path_offset = list.keep(path) orelse return,
            .path_size = @intCast(path.len),
            .title_offset = list.keep(title) orelse return,
            .title_size = @intCast(title.len),
            .owner_offset = list.keep(owner) orelse return,
            .owner_size = @intCast(owner.len),
            .owner_known = what.owner_known,
            .proof = what.proof,
        };
        list.count += 1;
    }

    fn take_places(collector: *Collector) void {
        const tree = collector.tree;
        for (&rules.places) |*place| {
            const folder = descend(tree, collector.home, place.path) orelse continue;
            var what: Suggest = .{
                .group = place.group,
                .title = place.title,
                .owner = place.owner,
                .owner_known = place.owner.len > 0 or !place.each,
            };
            if (!place.each) {
                collector.suggest(folder, what);
                continue;
            }
            var at = tree.nodes[folder].first_child;
            while (at != none) : (at = tree.nodes[at].next_sibling) {
                if (rules.is_never(tree.name(at)) or tree.nodes[at].traits.dataless) continue;
                what.title = without_hash(tree.name(at));
                collector.suggest(at, what);
            }
        }
    }

    /// The caches that sandboxed apps keep in a folder of their own.
    fn take_sandboxes(collector: *Collector) void {
        const tree = collector.tree;
        for ([_][]const u8{ "Library/Containers", "Library/Group Containers" }) |holder| {
            const folder = descend(tree, collector.home, holder) orelse continue;
            var at = tree.nodes[folder].first_child;
            while (at != none) : (at = tree.nodes[at].next_sibling) {
                if (rules.is_never(tree.name(at))) continue;
                const app = without_team(tree.name(at));
                for (rules.sandbox_caches) |below| {
                    const cache = descend(tree, at, below) orelse continue;
                    // The folder itself has to stay, for the app to use.
                    var in = tree.nodes[cache].first_child;
                    while (in != none) : (in = tree.nodes[in].next_sibling) {
                        const what: Suggest = .{ .group = .app_caches, .title = app, .owner = app };
                        collector.suggest(in, what);
                    }
                }
            }
        }
    }

    fn take_chromium_caches(collector: *Collector) void {
        const tree = collector.tree;
        const folder = descend(tree, collector.home, "Library/Application Support") orelse return;
        var at = tree.nodes[folder].first_child;
        while (at != none) : (at = tree.nodes[at].next_sibling) {
            const app = tree.name(at);
            if (rules.is_never(app)) continue;
            var walk: tree_module.Walk = .{ .tree = tree, .at = at, .started = true };
            while (walk.next()) |node| {
                // The walk goes on after what is in the app's folder.
                if (!tree.is_within(node, at)) break;
                const name = tree.name(node);
                const cache = for (rules.chromium_caches) |other| {
                    if (std.mem.eql(u8, name, other)) break true;
                } else false;
                const common = std.mem.eql(u8, name, rules.chromium_cache.name);
                if (!cache and !common) continue;
                collector.suggest(node, .{
                    .group = .app_caches,
                    .title = app,
                    .owner = app,
                    .proof = if (cache) .none else .{ .artifact = &rules.chromium_cache },
                });
                walk.skip_below();
            }
        }
    }

    /// Looks through the home for folders that builds make, but not in those
    /// that hold no projects, nor in hidden ones: what is there belongs to an
    /// app. Git keeps its other working trees in a hidden one by custom.
    fn take_projects(collector: *Collector) void {
        const tree = collector.tree;
        var walk: tree_module.Walk = .{ .tree = tree, .at = collector.home, .started = true };
        while (walk.next()) |node| {
            if (!tree.is_within(node, collector.home)) break;
            if (tree.nodes[node].traits.kind != .folder) continue;
            const name = tree.name(node);
            if (tree.nodes[node].parent == collector.home) {
                const skip = for (rules.not_projects) |other| {
                    if (std.mem.eql(u8, name, other)) break true;
                } else false;
                if (skip) {
                    walk.skip_below();
                    continue;
                }
            }
            var known = false;
            for (&rules.artifacts) |*artifact| {
                if (!std.mem.eql(u8, name, artifact.name)) continue;
                var buffer: PathBuffer = undefined;
                const parts = .{ tree.name(tree.nodes[node].parent), name };
                collector.suggest(node, .{
                    .group = .projects,
                    .title = std.mem.print(&buffer, "{s}/{s}", parts) catch "",
                    .proof = .{ .artifact = artifact },
                });
                known = true;
            }
            const hidden = std.mem.startsWith(u8, name, ".") and
                !std.mem.eql(u8, name, ".worktrees");
            if (known or hidden) walk.skip_below();
        }
    }

    fn take_downloads(collector: *Collector) void {
        const tree = collector.tree;
        for (rules.download_folders, 0..) |name, number| {
            const folder = child(tree, collector.home, name) orelse continue;
            var at = tree.nodes[folder].first_child;
            while (at != none) : (at = tree.nodes[at].next_sibling) {
                const called = tree.name(at);
                const installer = for (rules.installer_endings) |ending| {
                    if (std.ascii.endsWithIgnoreCase(called, ending)) break true;
                } else false;
                const age_s = collector.now_s - tree.nodes[at].newest_s;
                const old = number == 0 and age_s >= old_download_age_s;
                if (installer or old) collector.suggest(at, .{ .group = .installers });
            }
        }
        const apps = child(tree, root, "Applications") orelse return;
        var at = tree.nodes[apps].first_child;
        while (at != none) : (at = tree.nodes[at].next_sibling) {
            const macos = std.mem.startsWith(u8, tree.name(at), rules.macos_installer);
            if (macos) collector.suggest(at, .{ .group = .installers });
        }
    }

    fn take_left_behind(collector: *Collector) void {
        const tree = collector.tree;
        if (child(tree, root, rules.previous_system)) |node| {
            collector.suggest(node, .{ .group = .left_behind });
        }
        for (rules.app_folders) |holder| {
            const folder = descend(tree, collector.home, holder) orelse continue;
            var at = tree.nodes[folder].first_child;
            while (at != none) : (at = tree.nodes[at].next_sibling) {
                const name = tree.name(at);
                if (rules.is_never(name) or !is_identifier(name)) continue;
                if (collector.now_s - tree.nodes[at].newest_s < left_behind_age_s) continue;
                collector.suggest(at, .{ .group = .left_behind, .proof = .app_is_gone });
            }
        }
    }
};

/// Xcode adds 28 letters to a project's name.
fn without_hash(name: []const u8) []const u8 {
    const hash_size = 28;
    if (name.len <= hash_size + 1 or name[name.len - hash_size - 1] != '-') return name;
    for (name[name.len - hash_size ..]) |byte| if (!std.ascii.isLower(byte)) return name;
    return name[0 .. name.len - hash_size - 1];
}

/// What several apps share begins with `group.` or with their maker's number:
/// `ABCDE12345.com.example`.
fn without_team(name: []const u8) []const u8 {
    const dot = std.mem.findScalar(u8, name, '.') orelse return name;
    const team = dot == 10 and for (name[0..dot]) |byte| {
        if (std.ascii.isLower(byte)) break false;
    } else true;
    return if (team or std.mem.eql(u8, name[0..dot], "group")) name[dot + 1 ..] else name;
}

/// Whether a name is an app's identifier, such as `com.example.app`.
fn is_identifier(name: []const u8) bool {
    var parts = std.mem.splitScalar(u8, name, '.');
    var count: u32 = 0;
    while (parts.next()) |part| : (count += 1) {
        if (part.len == 0) return false;
        for (part) |byte| {
            const fine = std.ascii.isAlphanumeric(byte) or byte == '-' or byte == '_';
            if (!fine) return false;
        }
    }
    return count >= 3;
}

/// Drops what the disk or macOS says is not what it looked like.
fn prove(list: *List) void {
    var kept: u32 = 0;
    for (list.all()) |*item| {
        const path = list.path(item);
        const proven = switch (item.proof) {
            .none => true,
            .artifact => |artifact| at: {
                const folder = std.fs.path.dirname(path) orelse break :at false;
                break :at any_exists(folder, artifact.beside) or any_exists(path, artifact.inside);
            },
            .app_is_gone => !mac.knows_app(std.fs.path.basename(path)),
        };
        if (!proven) continue;
        list.items[kept] = item.*;
        kept += 1;
    }
    list.count = kept;
}

fn any_exists(folder: []const u8, names: []const []const u8) bool {
    for (names) |name| {
        var buffer: PathBuffer = undefined;
        const parts = .{ folder, name };
        const path = std.mem.printSentinel(&buffer, "{s}/{s}", parts, 0) catch return false;
        if (std.c.access(path, 0) == 0) return true;
    }
    return false;
}

/// Calls what is named after an app's identifier as the app is called.
fn name_apps(list: *List) void {
    for (list.all()) |*item| {
        if (!is_identifier(list.title(item))) continue;
        var buffer: PathBuffer = undefined;
        const name = mac.app_name(list.title(item), &buffer) orelse continue;
        item.title_offset = list.keep(name) orelse return;
        item.title_size = @intCast(name.len);
    }
}

/// Puts what belongs together side by side, the largest first, and drops what is
/// too small to matter.
fn arrange(list: *List) void {
    for (list.all()) |*item| {
        for (list.all()) |*other| {
            if (are_one(list, item, other)) item.run_bytes += other.bytes;
        }
    }
    var kept: u32 = 0;
    for (list.all()) |*item| {
        if (item.run_bytes < constants.suggestion_bytes_min) continue;
        list.items[kept] = item.*;
        kept += 1;
    }
    list.count = kept;
    std.mem.sortUnstable(Suggestion, list.all(), list, struct {
        fn before(in: *const List, a: Suggestion, b: Suggestion) bool {
            if (a.group != b.group) return @backingInt(a.group) < @backingInt(b.group);
            if (a.run_bytes != b.run_bytes) return a.run_bytes > b.run_bytes;
            const order = std.mem.order(u8, in.title(&a), in.title(&b));
            return if (order == .eq) a.bytes > b.bytes else order == .lt;
        }
    }.before);
    var first: u32 = 0;
    for (list.all(), 0..) |*item, index| {
        if (!are_one(list, item, &list.items[first])) first = @intCast(index);
        list.items[first].run_count += 1;
    }
}

fn are_one(list: *const List, a: *const Suggestion, b: *const Suggestion) bool {
    if (a == b) return true;
    if (a.group != b.group or !a.group.info().rebuilds) return false;
    return std.mem.eql(u8, list.title(a), list.title(b));
}

fn mark_in_use(list: *List) void {
    var running: mac.Running = undefined;
    running.load();
    for (list.all()) |*item| {
        const by_app = switch (item.group) {
            .app_caches, .developer, .logs => true,
            .projects, .installers, .left_behind, .backups, .other_caches => false,
        };
        const owner = list.owner(item);
        item.in_use = by_app and
            if (item.owner_known) running.has(owner) else running.has_owner_of(owner);
    }
}

const testing = std.testing;

fn test_add(tree: *Tree, home: u32, path: []const u8) !void {
    var at = home;
    var names = std.mem.splitScalar(u8, path, '/');
    while (names.next()) |name| {
        at = child(tree, at, name) orelse made: {
            const made = try tree.add_child(at, .folder, name);
            tree.nodes[made].id = made + 100;
            break :made made;
        };
    }
    tree.add_bytes(at, 50_000_000);
}

test "only what can be made again is suggested as a cache" {
    var scan: Scan = .{};
    scan.disk.volumes_count = 1;
    scan.disk.volumes[0] = .{
        .name = .of("Data"),
        .path = .of("/System/Volumes/Data"),
        .role = .data,
        .device = 0,
        .used_bytes = 0,
        .items_count = 0,
        .folders_count = 100,
    };
    var tree: Tree = undefined;
    try tree.init();
    defer tree.deinit();
    try tree.plant(&scan.disk);
    const home = try tree.add_child(root, .folder, "home");
    const Case = struct { []const u8, ?Group };
    const cases = [_]Case{
        .{ "Library/Caches/com.example.app", .app_caches },
        .{ "Library/Caches/go-build", .developer },
        .{ "Library/Caches/com.apple.something", null },
        .{ "Library/Caches/com.bitwarden.desktop", null },
        .{ "Library/Caches/ms-playwright", null },
        .{ "Library/Application Support/Example/Default/Code Cache", .app_caches },
        .{ "Library/Application Support/Example/Default/Local Storage", null },
        .{ "Library/Application Support/1Password/Code Cache", null },
        .{ "Library/Containers/com.example.app/Data/Library/Caches/pictures", .app_caches },
        .{ "Library/Containers/com.example.app/Data/Documents/letters", null },
        .{ "Library/Keychains/login", null },
        .{ ".cache/zig", .developer },
        .{ ".cache/unheard-of", .other_caches },
        .{ ".cache/huggingface", null },
        .{ "Projects/site/node_modules", .projects },
        .{ "Projects/site/src", null },
        // What an app keeps in a folder of its own is not a project's.
        .{ ".editor/extensions/one/node_modules", null },
        .{ "Library/Application Support/Example/plugins/node_modules", null },
        .{ "Documents/thesis", null },
    };
    for (cases) |case| try test_add(&tree, home, case[0]);

    var list: List = try .init();
    defer memory.release(Suggestion, list.items);
    defer memory.release(u8, list.text);
    var collector: Collector = .{
        .scan = &scan,
        .tree = &tree,
        .list = &list,
        .home = home,
        .now_s = 0,
    };
    collector.take_places();
    collector.take_sandboxes();
    collector.take_chromium_caches();
    collector.take_projects();
    collector.take_downloads();
    collector.take_left_behind();
    var expected_count: u32 = 0;
    for (cases) |case| {
        const found = for (list.all()) |*item| {
            if (std.mem.endsWith(u8, list.path(item), case[0])) break item.group;
        } else null;
        errdefer std.debug.print("{s}: {?t}\n", .{ case[0], found });
        try testing.expectEqual(case[1], found);
        expected_count += @intFromBool(case[1] != null);
    }
    try testing.expectEqual(expected_count, list.count);
}
