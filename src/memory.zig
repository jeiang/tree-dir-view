//! Arrays as long as their limits, of which only what is used takes memory.
const std = @import("std");

/// Address space for `count` items. It becomes memory as it is written to.
pub fn reserve(comptime T: type, count: usize) error{OutOfMemory}![]T {
    const bytes = std.posix.mmap(
        null,
        count * @sizeOf(T),
        .{ .READ = true, .WRITE = true },
        .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .NORESERVE = true },
        -1,
        0,
    ) catch return error.OutOfMemory;
    const items: [*]T = @ptrCast(@alignCast(bytes.ptr));
    return items[0..count];
}

pub fn release(comptime T: type, items: []T) void {
    const bytes: []align(std.heap.page_size_min) u8 = @alignCast(std.mem.sliceAsBytes(items));
    std.posix.munmap(bytes);
}
