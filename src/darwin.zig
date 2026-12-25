//! The macOS calls that Zig's std does not declare, from <sys/attr.h>,
//! <sys/mount.h>, <sys/stat.h>, <sys/resource.h>, <sys/snapshot.h>,
//! <removefile.h>, <libproc.h>, <stdio.h> and <Security/Authorization.h>.
const std = @import("std");
const assert = std.debug.assert;

pub const AttrList = extern struct {
    bitmap_count: u16 = 5,
    reserved: u16 = 0,
    common: u32 = 0,
    volume: u32 = 0,
    folder: u32 = 0,
    file: u32 = 0,
    extended: u32 = 0,
};

/// Attributes for every object. Within a group they are packed in this order,
/// except that the returned set comes first and an error right after it.
pub const common = struct {
    pub const name = 0x0000_0001;
    pub const device = 0x0000_0002;
    pub const kind = 0x0000_0008;
    pub const modified = 0x0000_0400;
    pub const flags = 0x0004_0000;
    pub const file_id = 0x0200_0000;
    pub const parent_id = 0x0400_0000;
    pub const @"error" = 0x2000_0000;
    pub const returned = 0x8000_0000;
};

pub const folder = struct {
    pub const entry_count = 0x2;
    pub const mount_status = 0x4;
    /// In a mount status: another volume covers this folder.
    pub const is_mount_point = 0x1;
};

pub const file = struct {
    pub const link_count = 0x1;
    pub const total_size = 0x2;
    pub const allocated_size = 0x4;
};

/// The ATTR_CMNEXT group, asked for in the fork field with `extended_option`.
pub const extended = struct {
    pub const private_size = 0x0008;
    pub const clone_id = 0x0100;
    pub const flags = 0x0200;
    pub const clone_count = 0x1000;
};
pub const extended_option = 0x20;
/// Fails with ELOOP on a symlink anywhere in the path.
pub const no_symlinks_option = 0x800;
/// Describes a symlink at the end of the path, not its target.
pub const no_follow_option = 0x1;

/// Packed in this order.
pub const volume = struct {
    pub const used_size = 0x0080_0000;
    pub const object_count = 0x0000_0100;
    pub const folder_count = 0x0000_0400;
    pub const name = 0x0000_2000;
    pub const info = 0x8000_0000;
};

/// st_flags.
pub const file_flag = struct {
    pub const user_immutable = 0x0000_0002;
    pub const system_immutable = 0x0002_0000;
    pub const restricted = 0x0008_0000;
    pub const no_unlink = 0x0010_0000;
    /// Another volume's folder, shown here.
    pub const firmlink = 0x0080_0000;
    pub const dataless = 0x4000_0000;
};

/// Whether macOS keeps everyone from deleting what has these flags.
pub fn is_protected(flags: u32) bool {
    return flags & (file_flag.restricted | file_flag.no_unlink) != 0;
}

/// `common.kind`'s values that matter here.
pub const object_kind = struct {
    pub const file = 1;
    pub const folder = 2;
    pub const symlink = 5;
};

pub const Timeval = extern struct { seconds: c_long, microseconds: c_int };

pub const SearchBlock = extern struct {
    return_attributes: *const AttrList,
    return_buffer: [*]u8,
    return_buffer_size: usize,
    matches_max: c_ulong,
    time_limit: Timeval,
    lower: *const anyopaque,
    lower_size: usize,
    upper: *const anyopaque,
    upper_size: usize,
    search_attributes: AttrList,
};

pub const SearchState = extern struct {
    bytes: [state_size]u8 align(8) = @splat(0),

    pub const state_size = 556;
};

pub const search_start = 0x1;
pub const search_folders = 0x4;
pub const search_files = 0x8;
pub const text_encoding_utf8 = 0x0800_0103;

pub extern "c" fn searchfs(
    path: [*:0]const u8,
    block: *const SearchBlock,
    matches_count: *c_ulong,
    script: c_uint,
    options: c_uint,
    state: *SearchState,
) c_int;

pub extern "c" fn getattrlistbulk(
    folder_fd: c_int,
    attributes: *const AttrList,
    buffer: [*]u8,
    buffer_size: usize,
    options: u64,
) c_int;

pub extern "c" fn getattrlist(
    path: [*:0]const u8,
    attributes: *const AttrList,
    buffer: *anyopaque,
    buffer_size: usize,
    options: c_uint,
) c_int;

pub extern "c" fn fs_snapshot_list(
    folder_fd: c_int,
    attributes: *const AttrList,
    buffer: [*]u8,
    buffer_size: usize,
    flags: u32,
) c_int;

pub const Statfs = extern struct {
    block_size: u32,
    io_size: i32,
    blocks: u64,
    blocks_free: u64,
    blocks_available: u64,
    files: u64,
    files_free: u64,
    fsid: [2]i32,
    owner: u32,
    type: u32,
    flags: u32,
    subtype: u32,
    type_name: [16]u8,
    mounted_on: [1024]u8,
    mounted_from: [1024]u8,
    flags_extended: u32,
    reserved: [7]u32,
};

pub const mount_extended_data_volume = 0x1;
pub const mounts_no_wait = 2;

pub extern "c" fn statfs(path: [*:0]const u8, buffer: *Statfs) c_int;
pub extern "c" fn getfsstat(buffer: ?[*]Statfs, buffer_size: c_int, flags: c_int) c_int;
/// Seconds since 1970.
pub extern "c" fn time(copy: ?*c_long) c_long;
extern "c" fn setiopolicy_np(kind: c_int, scope: c_int, policy: c_int) c_int;

/// From here on, this thread's file calls fail with EDEADLK where they would
/// otherwise download what is only in the cloud.
pub fn never_download() error{PolicyRefused}!void {
    const materialize_dataless_files = 3;
    const scope_thread = 1;
    const off = 1;
    if (setiopolicy_np(materialize_dataless_files, scope_thread, off) != 0) {
        return error.PolicyRefused;
    }
}

/// <removefile.h>
pub const removefile_recursive = 1 << 0;
pub const removefile_key = struct {
    pub const error_callback = 3;
    pub const error_context = 4;
    pub const errno = 5;
    pub const status_callback = 6;
    pub const status_context = 7;
};
/// What a callback answers.
pub const removefile_proceed = 0;
pub const removefile_skip = 1;
pub const removefile_stop = 2;

pub extern "c" fn removefile_state_alloc() ?*anyopaque;
pub extern "c" fn removefile_state_free(state: *anyopaque) c_int;
pub extern "c" fn removefile_state_get(state: *anyopaque, key: u32, value: *anyopaque) c_int;
pub extern "c" fn removefile_state_set(state: *anyopaque, key: u32, value: *const anyopaque) c_int;
pub extern "c" fn removefileat(
    folder_fd: c_int,
    path: [*:0]const u8,
    state: *anyopaque,
    flags: u32,
) c_int;
pub extern "c" fn chflags(path: [*:0]const u8, flags: u32) c_int;

/// <libproc.h>. The number of processes, whose numbers go into the buffer.
pub extern "c" fn proc_listallpids(buffer: [*]c_int, buffer_size: c_int) c_int;
/// The length of the name, 0 when it is not told.
pub extern "c" fn proc_name(pid: c_int, buffer: [*]u8, buffer_size: u32) c_int;

/// <Security/Authorization.h>
pub const AuthorizationItem = extern struct {
    name: [*:0]const u8,
    value_size: usize,
    value: *const anyopaque,
    flags: u32 = 0,
};
pub const AuthorizationItems = extern struct { count: u32, items: *const AuthorizationItem };
pub const authorization_interaction = 1 << 0;
pub const authorization_extend_rights = 1 << 1;
pub const authorization_destroy_rights = 1 << 3;
pub const authorization_pre_authorize = 1 << 4;
pub const authorization_canceled = -60006;

pub extern "c" fn AuthorizationCreate(
    rights: ?*const AuthorizationItems,
    environment: ?*const AuthorizationItems,
    flags: u32,
    authorization: *?*anyopaque,
) i32;
pub extern "c" fn AuthorizationCopyRights(
    authorization: *anyopaque,
    rights: *const AuthorizationItems,
    environment: *const AuthorizationItems,
    flags: u32,
    granted: ?*?*AuthorizationItems,
) i32;
pub extern "c" fn AuthorizationExecuteWithPrivileges(
    authorization: *anyopaque,
    path: [*:0]const u8,
    options: u32,
    arguments: [*:null]const ?[*:0]const u8,
    pipe: *?*CFile,
) i32;
pub extern "c" fn AuthorizationFree(authorization: *anyopaque, flags: u32) i32;

/// <stdio.h>
pub const CFile = opaque {};
pub extern "c" fn fclose(file: *CFile) c_int;
pub extern "c" fn fileno(file: *CFile) c_int;

pub fn errno() std.c.E {
    return @fromBackingInt(@intCast(std.c._errno().*));
}

comptime {
    // The kernel's layouts, as the macOS SDK's compiler lays them out.
    assert(@sizeOf(AttrList) == 24);
    assert(@sizeOf(Statfs) == 2168);
    assert(@offsetOf(Statfs, "mounted_on") == 88);
    assert(@sizeOf(SearchBlock) == 104);
    assert(@offsetOf(SearchBlock, "search_attributes") == 80);
}
