//! What is in one folder, read with getattrlistbulk.
const std = @import("std");
const assert = std.debug.assert;
const constants = @import("constants.zig");
const darwin = @import("darwin.zig");
const entry_module = @import("entry.zig");
const Records = entry_module.Records;

pub const Listing = struct {
    folder_fd: c_int,
    buffer: []align(8) u8,
    attributes: darwin.AttrList = entry_module.listing_attributes,

    pub const Error = error{ Denied, Gone, OnlyInCloud, Unreadable };

    /// Opens the folder at `path`, never one that a symlink stands for.
    pub fn open(path: [*:0]const u8, buffer: []align(8) u8) Error!Listing {
        assert(buffer.len >= constants.listing_buffer_bytes);
        const folder_fd = std.c.open(path, .{
            .DIRECTORY = true,
            .NOFOLLOW = true,
            .CLOEXEC = true,
        });
        if (folder_fd < 0) return failure();
        return .{ .folder_fd = folder_fd, .buffer = buffer };
    }

    pub fn close(listing: *Listing) void {
        _ = std.c.close(listing.folder_fd);
        listing.* = undefined;
    }

    /// The next entries, good until the next call. Null when there are no more.
    pub fn next(listing: *Listing) Error!?Records {
        const count = darwin.getattrlistbulk(
            listing.folder_fd,
            &listing.attributes,
            listing.buffer.ptr,
            listing.buffer.len,
            darwin.extended_option,
        );
        if (count < 0) return failure();
        if (count == 0) return null;
        return .{
            .bytes = listing.buffer,
            .remaining_count = @intCast(count),
            .layout = .listing,
        };
    }

    fn failure() Error {
        return switch (darwin.errno()) {
            .PERM, .ACCES => error.Denied,
            .NOENT, .NOTDIR, .LOOP => error.Gone,
            // Reading it would download it (`darwin.never_download`).
            .DEADLK => error.OnlyInCloud,
            else => error.Unreadable,
        };
    }
};
