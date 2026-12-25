//! The startup disk: how full it is, and the volumes that share its space.
const std = @import("std");
const assert = std.debug.assert;
const constants = @import("constants.zig");
const darwin = @import("darwin.zig");
const entry_module = @import("entry.zig");
const Text = @import("text.zig").Text;

pub const Volume = struct {
    name: Text(64),
    /// Where it is mounted.
    path: Text(256),
    role: Role,
    device: u32,
    used_bytes: u64,
    /// Files, folders and links, of which some may be out of our reach.
    items_count: u32,
    folders_count: u32,

    pub const Role = enum {
        /// Everything that is not macOS's own; firmlinks show it under `/`.
        data,
        /// macOS, sealed.
        system,
        /// What macOS needs besides: Preboot, Recovery, swap, updates.
        support,
        /// The user's own, such as the Nix store.
        other,
    };
};

pub const Disk = struct {
    name: Text(64) = .{},
    /// The data volume is the first.
    volumes: [constants.volumes_max]Volume = undefined,
    volumes_count: u8 = 0,
    /// Folders of the data volume that macOS shows at the same place under `/`,
    /// without the leading slash.
    firmlinks: [constants.firmlinks_max]Text(64) = undefined,
    firmlinks_count: u8 = 0,
    capacity_bytes: u64 = 0,
    free_bytes: u64 = 0,
    /// Snapshots of the data volume hold on to what is deleted.
    snapshots_count: u32 = 0,

    pub const LoadError = error{ NoMounts, NoDataVolume, TooManyVolumes };

    pub fn load(disk: *Disk) LoadError!void {
        disk.* = .{};
        disk.load_firmlinks();
        var mounts: [constants.mounts_max]darwin.Statfs = undefined;
        // Cached figures, so that a dead network mount cannot hang this.
        const count = darwin.getfsstat(&mounts, @sizeOf(@TypeOf(mounts)), darwin.mounts_no_wait);
        if (count <= 0) return error.NoMounts;
        const mounted = mounts[0..@min(mounts.len, @as(usize, @intCast(count)))];
        const system = for (mounted) |*mount| {
            if (std.mem.eql(u8, text_of(&mount.mounted_on), "/")) break mount;
        } else return error.NoMounts;

        for (mounted) |*mount| {
            if (!std.mem.eql(u8, text_of(&mount.type_name), "apfs")) continue;
            if (!on_same(.container, mount, system)) continue;
            // macOS runs from a snapshot of its volume, and mounts the volume itself
            // as well while it prepares an update.
            if (mount != system and on_same(.volume, mount, system)) continue;
            if (disk.volumes_count == disk.volumes.len) return error.TooManyVolumes;
            // One that went away meanwhile counts as not readable.
            disk.add_volume(text_of(&mount.mounted_on)) catch continue;
        }
        for (disk.volumes[0..disk.volumes_count]) |*volume| {
            if (volume.role != .data) continue;
            std.mem.swap(Volume, &disk.volumes[0], volume);
            disk.snapshots_count = count_snapshots(volume_path(&disk.volumes[0]));
            return;
        }
        return error.NoDataVolume;
    }

    fn add_volume(disk: *Disk, mounted_on: []const u8) error{VolumeUnreadable}!void {
        var path_buffer: [256]u8 = undefined;
        const path = std.mem.printSentinel(&path_buffer, "{s}", .{mounted_on}, 0) catch {
            return error.VolumeUnreadable;
        };
        var figures: darwin.Statfs = undefined;
        if (darwin.statfs(path, &figures) != 0) return error.VolumeUnreadable;
        var root_buffer: [entry_module.describe_bytes_max]u8 = undefined;
        const root = entry_module.describe(path, &root_buffer) catch return error.VolumeUnreadable;
        const traits = Traits.of(path) orelse return error.VolumeUnreadable;

        const is_data = figures.flags_extended & darwin.mount_extended_data_volume != 0;
        const role: Volume.Role = if (is_data) .data else role_of(path, traits.name.slice());
        disk.volumes[disk.volumes_count] = .{
            .name = traits.name,
            .path = .of(path),
            .role = role,
            .device = root.device,
            .used_bytes = traits.used_bytes,
            .items_count = traits.items_count,
            .folders_count = traits.folders_count,
        };
        disk.volumes_count += 1;
        if (role == .system) disk.name = traits.name;
        // Every volume of a container reports the container's size and free space.
        disk.capacity_bytes = figures.blocks * figures.block_size;
        disk.free_bytes = figures.blocks_available * figures.block_size;
    }

    /// Each line holds a path under `/`, a tab, and the data volume's path for it.
    fn load_firmlinks(disk: *Disk) void {
        const list_fd = std.c.open("/usr/share/firmlinks", .{ .CLOEXEC = true });
        if (list_fd < 0) return;
        defer _ = std.c.close(list_fd);
        var buffer: [1 << 12]u8 = undefined;
        const size = std.c.read(list_fd, &buffer, buffer.len);
        if (size <= 0) return;
        var lines = std.mem.tokenizeScalar(u8, buffer[0..@intCast(size)], '\n');
        while (lines.next()) |line| {
            if (disk.firmlinks_count == disk.firmlinks.len) return;
            const tab = std.mem.findScalar(u8, line, '\t') orelse continue;
            disk.firmlinks[disk.firmlinks_count] = .of(line[tab + 1 ..]);
            disk.firmlinks_count += 1;
        }
    }

    /// What goes before `below`, a path inside a volume, to make it one that
    /// the user knows: `/Users/me`, not `/System/Volumes/Data/Users/me`.
    pub fn prefix(disk: *const Disk, volume: u8, below: []const u8) []const u8 {
        assert(volume < disk.volumes_count);
        assert(below.len == 0 or below[0] == '/');
        const mounted_on = disk.volumes[volume].path.slice();
        if (std.mem.eql(u8, mounted_on, "/")) return "";
        if (disk.volumes[volume].role != .data) return mounted_on;
        if (below.len == 0) return "";
        for (disk.firmlinks[0..disk.firmlinks_count]) |*firmlink| {
            const target = firmlink.slice();
            if (!std.mem.startsWith(u8, below[1..], target)) continue;
            const rest = below[1 + target.len ..];
            if (rest.len == 0 or rest[0] == '/') return "";
        }
        return mounted_on;
    }

    pub fn volume_on(disk: *const Disk, device: u32) ?u8 {
        for (disk.volumes[0..disk.volumes_count], 0..) |*volume, number| {
            if (volume.device == device) return @intCast(number);
        }
        return null;
    }

    /// How much is free now.
    pub fn refresh(disk: *Disk) void {
        var figures: darwin.Statfs = undefined;
        if (darwin.statfs(volume_path(&disk.volumes[0]), &figures) != 0) return;
        disk.free_bytes = figures.blocks_available * figures.block_size;
    }

    pub fn used_bytes(disk: *const Disk) u64 {
        return disk.capacity_bytes -| disk.free_bytes;
    }
};

const Part = enum { container, volume };

fn on_same(part: Part, a: *const darwin.Statfs, b: *const darwin.Statfs) bool {
    return std.mem.eql(u8, device_of(a, part), device_of(b, part));
}

/// Of `/dev/disk3s1s1`, a snapshot, `disk3s1` is the volume and `disk3` the
/// container, whose space its volumes share.
fn device_of(mount: *const darwin.Statfs, part: Part) []const u8 {
    const prefix = "/dev/disk";
    const from = text_of(&mount.mounted_from);
    if (!std.mem.startsWith(u8, from, prefix)) return "";
    const container_end = std.mem.findScalarPos(u8, from, prefix.len, 's') orelse from.len;
    const volume_end = std.mem.findScalarPos(u8, from, container_end + 1, 's') orelse from.len;
    return from["/dev/".len..if (part == .container) container_end else volume_end];
}

fn role_of(path: []const u8, name: []const u8) Volume.Role {
    if (std.mem.eql(u8, path, "/")) return .system;
    if (std.mem.startsWith(u8, path, "/System/Volumes/")) return .support;
    if (std.mem.eql(u8, name, "Recovery")) return .support;
    return .other;
}

/// What statfs does not say, or says of the whole container.
const Traits = struct {
    name: Text(64),
    used_bytes: u64,
    items_count: u32,
    folders_count: u32,

    const Answer = extern struct {
        size: u32 align(4),
        used_bytes: u64 align(4),
        items_count: u32 align(4),
        folders_count: u32 align(4),
        name_offset: i32 align(4),
        name_size: u32 align(4),
        name: [1024]u8 align(4),
    };

    fn of(path: [:0]const u8) ?Traits {
        const attributes: darwin.AttrList = .{
            .volume = darwin.volume.info | darwin.volume.used_size | darwin.volume.object_count |
                darwin.volume.folder_count | darwin.volume.name,
        };
        var answer: Answer = undefined;
        if (darwin.getattrlist(path, &attributes, &answer, @sizeOf(Answer), 0) != 0) return null;
        const bytes = std.mem.asBytes(&answer);
        const start = @as(i64, @offsetOf(Answer, "name_offset")) + answer.name_offset;
        if (start < @offsetOf(Answer, "name") or answer.name_size == 0) return null;
        if (start + answer.name_size > bytes.len) return null;
        return .{
            .name = .of(bytes[@intCast(start)..][0 .. answer.name_size - 1]),
            .used_bytes = answer.used_bytes,
            .items_count = answer.items_count,
            .folders_count = answer.folders_count,
        };
    }
};

fn volume_path(volume: *Volume) [:0]const u8 {
    assert(volume.path.size < volume.path.bytes.len);
    volume.path.bytes[volume.path.size] = 0;
    return volume.path.bytes[0..volume.path.size :0];
}

fn count_snapshots(path: [:0]const u8) u32 {
    const folder_fd = std.c.open(path, .{ .DIRECTORY = true, .CLOEXEC = true });
    if (folder_fd < 0) return 0;
    defer _ = std.c.close(folder_fd);
    const attributes: darwin.AttrList = .{
        .common = darwin.common.returned | darwin.common.name,
    };
    var buffer: [1 << 14]u8 align(8) = undefined;
    const count = darwin.fs_snapshot_list(folder_fd, &attributes, &buffer, buffer.len, 0);
    return if (count > 0) @intCast(count) else 0;
}

fn text_of(bytes: []const u8) []const u8 {
    return bytes[0 .. std.mem.findScalar(u8, bytes, 0) orelse bytes.len];
}
