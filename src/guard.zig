//! What must stay. A scan can be hours old, so whatever is to be deleted is
//! looked at again right before: it must be the same thing, at the same place,
//! and none of what macOS, the user's account or Nix lives in.
const std = @import("std");
const assert = std.debug.assert;
const constants = @import("constants.zig");
const darwin = @import("darwin.zig");
const entry_module = @import("entry.zig");
const Entry = entry_module.Entry;
const look = entry_module.look;
const PathBuffer = @import("tree.zig").PathBuffer;
const volume_root_id = @import("tree.zig").volume_root_id;

pub const Refusal = error{
    /// It is gone, something else has its name, or a symlink leads there now.
    Changed,
    /// An administrator scan found it where the user cannot look.
    OutOfReach,
    /// A volume, or a folder with one mounted in it.
    Mounted,
    Kept,
    Nix,
    /// macOS protects it from everyone.
    Protected,
    /// The user locked it in Finder.
    Locked,
};

const Rule = struct {
    /// `~` is the user's home.
    path: []const u8,
    /// How many levels below it are kept as well.
    reach: u8 = 0,
    reason: Refusal = error.Kept,
};
const all = std.math.maxInt(u8);

/// The folders above these are kept too: what holds one of them would take it
/// along.
const rules = [_]Rule{
    .{ .path = "/System", .reach = all },
    .{ .path = "/System/Volumes/Data/System", .reach = all },
    .{ .path = "/System/Volumes/Data/MobileSoftwareUpdate", .reach = all },
    .{ .path = "/System/Volumes/Data/.DocumentRevisions-V100", .reach = all },
    .{ .path = "/System/Volumes/Data/.PreviousSystemInformation", .reach = all },
    .{ .path = "/System/Volumes/Data/.Spotlight-V100", .reach = all },
    .{ .path = "/System/Volumes/Data/.fseventsd", .reach = all },
    .{ .path = "/bin", .reach = all },
    .{ .path = "/sbin", .reach = all },
    .{ .path = "/usr/bin", .reach = all },
    .{ .path = "/usr/lib", .reach = all },
    .{ .path = "/usr/libexec", .reach = all },
    .{ .path = "/usr/sbin", .reach = all },
    .{ .path = "/usr/share", .reach = all },
    .{ .path = "/usr/standalone", .reach = all },
    .{ .path = "/usr/local" },
    .{ .path = "/opt/homebrew" },
    .{ .path = "/cores" },
    .{ .path = "/private/etc", .reach = all },
    .{ .path = "/private/tmp" },
    .{ .path = "/private/var/db", .reach = all },
    // Two levels name the user, and the third is a folder every app counts on.
    .{ .path = "/private/var/folders", .reach = 3 },
    .{ .path = "/private/var/root", .reach = all },
    .{ .path = "/private/var/tmp" },
    .{ .path = "/private/var/vm", .reach = all },
    .{ .path = "/nix", .reach = all, .reason = error.Nix },
    .{ .path = "/Volumes", .reach = 1 },
    .{ .path = "/Users", .reach = 1 },
    .{ .path = "/Applications/Utilities" },

    .{ .path = "/Library/Apple", .reach = all },
    .{ .path = "/Library/Application Support" },
    .{ .path = "/Library/Caches" },
    .{ .path = "/Library/Extensions" },
    .{ .path = "/Library/Fonts" },
    .{ .path = "/Library/Frameworks" },
    .{ .path = "/Library/Keychains", .reach = all },
    .{ .path = "/Library/LaunchAgents" },
    .{ .path = "/Library/LaunchDaemons" },
    .{ .path = "/Library/Logs" },
    .{ .path = "/Library/Preferences", .reach = 1 },
    .{ .path = "/Library/PrivilegedHelperTools" },
    .{ .path = "/Library/SystemExtensions", .reach = all },
    .{ .path = "/Library/Updates" },

    .{ .path = "~/.Trash" },
    .{ .path = "~/.cache" },
    .{ .path = "~/.config" },
    .{ .path = "~/.gnupg", .reach = all },
    .{ .path = "~/.local", .reach = 1 },
    .{ .path = "~/.ssh", .reach = all },
    .{ .path = "~/Applications" },
    .{ .path = "~/Desktop" },
    .{ .path = "~/Documents" },
    .{ .path = "~/Downloads" },
    .{ .path = "~/Movies" },
    .{ .path = "~/Music" },
    .{ .path = "~/Pictures" },
    .{ .path = "~/Public" },

    .{ .path = "~/Library/Accounts", .reach = all },
    .{ .path = "~/Library/Application Scripts" },
    .{ .path = "~/Library/Application Support" },
    .{ .path = "~/Library/Application Support/com.apple.TCC", .reach = all },
    .{ .path = "~/Library/Biome" },
    .{ .path = "~/Library/Caches" },
    .{ .path = "~/Library/Calendars" },
    .{ .path = "~/Library/CloudStorage", .reach = 1 },
    .{ .path = "~/Library/Contacts" },
    .{ .path = "~/Library/Containers" },
    .{ .path = "~/Library/ContainerManager" },
    .{ .path = "~/Library/Cookies" },
    .{ .path = "~/Library/CoreData" },
    .{ .path = "~/Library/Daemon Containers" },
    .{ .path = "~/Library/Fonts" },
    .{ .path = "~/Library/Group Containers" },
    .{ .path = "~/Library/HTTPStorages" },
    .{ .path = "~/Library/HomeKit" },
    .{ .path = "~/Library/IdentityServices" },
    .{ .path = "~/Library/IntelligencePlatform" },
    .{ .path = "~/Library/Keychains", .reach = all },
    .{ .path = "~/Library/LaunchAgents" },
    .{ .path = "~/Library/Logs" },
    .{ .path = "~/Library/Mail" },
    .{ .path = "~/Library/Messages" },
    .{ .path = "~/Library/Metadata" },
    .{ .path = "~/Library/Mobile Documents", .reach = 1 },
    .{ .path = "~/Library/Photos" },
    .{ .path = "~/Library/Preferences" },
    .{ .path = "~/Library/Reminders" },
    .{ .path = "~/Library/Safari" },
    .{ .path = "~/Library/Saved Application State" },
    .{ .path = "~/Library/Services" },
    .{ .path = "~/Library/Shortcuts" },
    .{ .path = "~/Library/Suggestions" },
    .{ .path = "~/Library/Trial" },
    .{ .path = "~/Library/WebKit" },
};

const depth_max = 5;
const kept_max = rules.len * depth_max;

pub const Guard = struct {
    kept: [kept_max]Kept,
    count: u32,

    const Kept = struct { device: u32, id: u64, reach: u8, reason: Refusal };

    /// Finds what must stay by what it is: a path can be written in many ways.
    /// Fails when even the folders that every Mac has cannot be found.
    pub fn load(guard: *Guard, home: []const u8) error{Unavailable}!void {
        guard.count = 0;
        if (!guard.keep("/", 0, error.Kept)) return error.Unavailable;
        if (!guard.keep(home, 0, error.Kept)) return error.Unavailable;
        if (!guard.keep("/System/Volumes/Data", 0, error.Kept)) return error.Unavailable;
        for (rules) |rule| {
            var buffer: PathBuffer = undefined;
            const below = rule.path[0] == '~';
            const start = if (below) home else "";
            const rest = if (below) rule.path[1..] else rule.path;
            const path = std.mem.print(&buffer, "{s}{s}", .{ start, rest }) catch {
                return error.Unavailable;
            };
            // Not every Mac has every one of them.
            if (!guard.keep(path, rule.reach, rule.reason)) continue;
            var end = path.len;
            while (std.mem.findScalarLast(u8, path[0..end], '/')) |slash| : (end = slash) {
                if (slash == 0) break;
                if (!guard.keep(path[0..slash], 0, error.Kept)) return error.Unavailable;
            }
        }
    }

    fn keep(guard: *Guard, path: []const u8, reach: u8, reason: Refusal) bool {
        const entry = look(path) orelse return false;
        for (guard.kept[0..guard.count]) |*kept| {
            if (kept.device != entry.device or kept.id != entry.id) continue;
            if (reach > kept.reach) kept.* = .{
                .device = kept.device,
                .id = kept.id,
                .reach = reach,
                .reason = reason,
            };
            return true;
        }
        assert(guard.count < guard.kept.len);
        guard.kept[guard.count] = .{
            .device = entry.device,
            .id = entry.id,
            .reach = reach,
            .reason = reason,
        };
        guard.count += 1;
        return true;
    }

    /// Whether what the scan found at `path` is still there and may go.
    pub fn check(guard: *const Guard, path: []const u8, device: u32, id: u64) Refusal!Entry.Kind {
        if (!is_plain(path)) return error.Changed;
        const entry = look(path) orelse return switch (darwin.errno()) {
            .ACCES, .PERM => error.OutOfReach,
            else => error.Changed,
        };
        if (entry.device != device or entry.id != id) return error.Changed;
        if (entry.mount_point or entry.id == volume_root_id) return error.Mounted;
        var at = entry;
        var end = path.len;
        for (0..constants.depth_max) |level| {
            for (guard.kept[0..guard.count]) |*kept| {
                if (kept.device != at.device or kept.id != at.id) continue;
                if (level <= kept.reach or kept.reach == all) return kept.reason;
            }
            end = std.mem.findScalarLast(u8, path[0..end], '/').?;
            if (end == 0) break;
            at = look(path[0..end]) orelse return error.Changed;
        }
        if (darwin.is_protected(entry.flags)) return error.Protected;
        const immutable = darwin.file_flag.user_immutable | darwin.file_flag.system_immutable;
        if (entry.flags & immutable != 0) return error.Locked;
        if (entry.kind == .folder and mounted_in(path)) return error.Mounted;
        return entry.kind;
    }
};

/// An absolute path that goes nowhere but down.
fn is_plain(path: []const u8) bool {
    if (path.len < 2 or path[0] != '/') return false;
    if (std.mem.findScalar(u8, path, 0) != null) return false;
    var names = std.mem.splitScalar(u8, path[1..], '/');
    while (names.next()) |name| {
        if (name.len == 0) return false;
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    }
    return true;
}

/// Whether a volume is mounted somewhere below `path`.
fn mounted_in(path: []const u8) bool {
    var mounts: [constants.mounts_max]darwin.Statfs = undefined;
    const count = darwin.getfsstat(&mounts, @sizeOf(@TypeOf(mounts)), darwin.mounts_no_wait);
    // Not known, so there may be one.
    if (count <= 0) return true;
    for (mounts[0..@min(mounts.len, @as(usize, @intCast(count)))]) |*mount| {
        const end = std.mem.findScalar(u8, &mount.mounted_on, 0) orelse mount.mounted_on.len;
        var mounted_on: []const u8 = mount.mounted_on[0..end];
        const data = "/System/Volumes/Data";
        // The same place, as macOS's firmlinks write it.
        const written_out = std.mem.startsWith(u8, mounted_on, data) and
            !std.mem.startsWith(u8, path, data);
        if (written_out) mounted_on = mounted_on[data.len..];
        if (mounted_on.len <= path.len or mounted_on[path.len] != '/') continue;
        if (std.ascii.startsWithIgnoreCase(mounted_on, path)) return true;
    }
    return false;
}

/// The user's home as the account has it, whatever the environment says.
pub fn home_path() ?[]const u8 {
    const account = std.c.getpwuid(std.c.getuid()) orelse return null;
    return std.mem.span(account.dir orelse return null);
}

const testing = std.testing;
const Fixture = @import("fixture.zig").Fixture;

/// Loaded once: the tests change nothing it looks at.
fn test_guard() !*const Guard {
    const guard = try testing.allocator.create(Guard);
    errdefer testing.allocator.destroy(guard);
    try guard.load(home_path().?);
    return guard;
}

test "only what the scan found may go" {
    const guard = try test_guard();
    defer testing.allocator.destroy(guard);
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.make_folder("a/b");
    try fixture.write("a/b/file", 10);
    var buffer: PathBuffer = undefined;
    const path = fixture.path("a/b/file", &buffer);
    const found = look(path).?;
    try testing.expectEqual(Entry.Kind.file, try guard.check(path, found.device, found.id));
    for ([_][]const u8{ "a//b/file", "a/./b/file", "a/b/../b/file" }) |roundabout| {
        var odd_buffer: PathBuffer = undefined;
        const odd = fixture.path(roundabout, &odd_buffer);
        try testing.expect(look(odd).?.id == found.id);
        try testing.expectError(error.Changed, guard.check(odd, found.device, found.id));
    }

    // Where only an administrator can look.
    try fixture.change_mode("a/b", 0);
    try testing.expectError(error.OutOfReach, guard.check(path, found.device, found.id));
    try fixture.change_mode("a/b", 0o755);

    // Another file by the same name.
    try fixture.rename("a/b/file", "a/b/old");
    try testing.expectError(error.Changed, guard.check(path, found.device, found.id));
    try fixture.write("a/b/file", 10);
    try testing.expectError(error.Changed, guard.check(path, found.device, found.id));

    // The same file, where a symlink leads to it.
    try fixture.rename("a/b/old", "a/b/file");
    try fixture.rename("a", "moved");
    try fixture.symlink("moved", "a");
    try testing.expectError(error.Changed, guard.check(path, found.device, found.id));

    // The symlink itself may go: it is no way to its target.
    var link_buffer: PathBuffer = undefined;
    const link_path = fixture.path("a", &link_buffer);
    const link = look(link_path).?;
    try testing.expectEqual(Entry.Kind.symlink, try guard.check(link_path, link.device, link.id));

    for ([_][]const u8{ "", "/", "a/b" }) |odd| {
        try testing.expectError(error.Changed, guard.check(odd, found.device, found.id));
    }
}

test "what macOS and the account live in stays, however its path is written" {
    const guard = try test_guard();
    defer testing.allocator.destroy(guard);
    const home = home_path().?;
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "", "/Applications" },
        .{ "", "/Library" },
        .{ "", "/Library/Keychains" },
        .{ "", "/System" },
        .{ "", "/System/Volumes" },
        .{ "", "/System/Volumes/Data" },
        .{ "", "/System/Volumes/Data/Users" },
        .{ "", "/System/Volumes/Data/private/var" },
        .{ "", "/Users" },
        .{ "", "/Users/Shared" },
        .{ "", "/private" },
        .{ "", "/private/etc/hosts" },
        .{ "", "/private/var/db" },
        .{ "", "/usr/bin/true" },
        .{ home, "" },
        .{ home, "/Library" },
        .{ home, "/Library/Application Support" },
        .{ home, "/Library/Caches" },
        .{ home, "/Library/Keychains" },
        .{ home, "/library/KEYCHAINS" },
    };
    for (cases) |case| {
        var buffer: PathBuffer = undefined;
        const path = try std.mem.print(&buffer, "{s}{s}", .{ case[0], case[1] });
        // A build machine may not have it.
        const found = look(path) orelse continue;
        const refused = guard.check(path, found.device, found.id);
        if (refused) |_| {
            std.debug.print("{s} may go\n", .{path});
            return error.TestUnexpectedResult;
        } else |err| try testing.expect(err != error.Changed);
    }
}

test "a folder with a volume mounted in it stays" {
    try testing.expect(mounted_in("/System/Volumes"));
    try testing.expect(mounted_in("/system/volumes"));
    try testing.expect(!mounted_in("/System/Volumes/Data/Users/Shared"));
    try testing.expect(!mounted_in("/System/Vol"));
}
