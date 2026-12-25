//! Sizes, counts and ages as people read them.
const std = @import("std");
const assert = std.debug.assert;

pub const Buffer = [32]u8;

/// Three digits and a decimal unit, as Finder counts: `7.24 GB`, `56.4 GB`,
/// `201 GB`.
pub fn size(buffer: *Buffer, bytes: u64) []const u8 {
    const units = [_][]const u8{ "KB", "MB", "GB", "TB", "PB", "EB" };
    if (bytes < 1000) return print(buffer, "{d} bytes", .{bytes});
    var value = @as(f64, @floatFromInt(bytes)) / 1000;
    var unit: u8 = 0;
    // 999.5 would round to four digits.
    while (value >= 999.5 and unit + 1 < units.len) : (unit += 1) value /= 1000;
    const name = units[unit];
    if (value >= 99.95 or unit == 0) return print(buffer, "{d:.0} {s}", .{ value, name });
    if (value >= 9.995) return print(buffer, "{d:.1} {s}", .{ value, name });
    return print(buffer, "{d:.2} {s}", .{ value, name });
}

/// `2,910,816`.
pub fn count(buffer: *Buffer, value: u64) []const u8 {
    var digits: [20]u8 = undefined;
    const text = std.mem.print(&digits, "{d}", .{value}) catch unreachable;
    var at: usize = 0;
    for (text, 0..) |digit, i| {
        if (i > 0 and (text.len - i) % 3 == 0) {
            buffer[at] = ',';
            at += 1;
        }
        buffer[at] = digit;
        at += 1;
    }
    return buffer[0..at];
}

/// `1 item`, `2,910,816 items`.
pub fn items(buffer: *Buffer, value: u64) []const u8 {
    var number: Buffer = undefined;
    return print(buffer, "{s} item{s}", .{ count(&number, value), if (value == 1) "" else "s" });
}

/// How long ago: `today`, `3 days ago`, `5 months ago`.
pub fn age(buffer: *Buffer, seconds: u64) []const u8 {
    const days = seconds / std.time.s_per_day;
    if (days == 0) return "today";
    if (days == 1) return "yesterday";
    if (days < 60) return print(buffer, "{d} days ago", .{days});
    if (days < 730) return print(buffer, "{d} months ago", .{days / 30});
    return print(buffer, "{d} years ago", .{days / 365});
}

fn print(buffer: *Buffer, comptime format: []const u8, args: anytype) []const u8 {
    return std.mem.print(buffer, format, args) catch unreachable;
}
