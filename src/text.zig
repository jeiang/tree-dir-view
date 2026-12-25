//! Strings kept in place, with a limit.
const std = @import("std");
const assert = std.debug.assert;

pub fn Text(comptime bytes_max: comptime_int) type {
    return struct {
        bytes: [bytes_max]u8 = undefined,
        size: u16 = 0,

        const Self = @This();

        comptime {
            assert(bytes_max <= std.math.maxInt(u16));
        }

        /// `value`, or as much of it as fits.
        pub fn of(value: []const u8) Self {
            var text: Self = .{};
            text.set(value);
            return text;
        }

        pub fn set(text: *Self, value: []const u8) void {
            text.size = @intCast(@min(value.len, bytes_max));
            @memcpy(text.bytes[0..text.size], value[0..text.size]);
        }

        pub fn slice(text: *const Self) []const u8 {
            assert(text.size <= bytes_max);
            return text.bytes[0..text.size];
        }
    };
}
