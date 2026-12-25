//! Blocks whose areas are what a folder's contents take, and in the larger
//! ones the blocks of what is in them (Bruls, Huizing and van Wijk's
//! "squarified" treemap).
const std = @import("std");
const assert = std.debug.assert;
const ui = @import("nanoui").ui;
const tree_module = @import("tree.zig");
const Tree = tree_module.Tree;
const none = tree_module.none;

const blocks_max = 4096;
/// Blocks in one folder. What is smaller than its share of them is lumped.
const children_max = 512;
/// The smallest block worth drawing, in square points.
const area_min = 30;
const gap = 2;
const padding = 3;
/// Room for a block's name.
pub const header_height = 18;
/// Smaller blocks stay closed: a box in a box says nothing without names.
const open_width_min = 54;
const open_height_min = 40;

pub const Block = struct {
    rect: ui.Rect,
    /// What it stands for; none for the small things of its folder together.
    node: u32,
    /// The block it is in; none at the top.
    parent: u32 = none,
    depth: u8,
    /// The number of its color.
    tint: u8 = 0,
    /// Its contents are drawn in it, below its name.
    open: bool = false,
};

pub const Layout = struct {
    blocks: [blocks_max]Block = undefined,
    count: u32 = 0,
    size: ui.Size = .{},

    pub fn build(layout: *Layout, tree: *const Tree, folder: u32, size: ui.Size) void {
        layout.count = 0;
        layout.size = size;
        const whole: ui.Rect = .{ .w = size.w, .h = size.h };
        layout.fill(tree, folder, whole, none);
        var at: u32 = 0;
        // Each block is opened at most once, and there are at most blocks_max.
        while (at < layout.count) : (at += 1) {
            const block = &layout.blocks[at];
            if (block.node == none) continue;
            if (tree.nodes[block.node].first_child == none) continue;
            const rect = block.rect;
            if (rect.w < open_width_min or rect.h < open_height_min) continue;
            layout.fill(tree, block.node, .{
                .x = rect.x + padding,
                .y = rect.y + header_height,
                .w = rect.w - 2 * padding,
                .h = rect.h - header_height - padding,
            }, at);
        }
    }

    pub fn all(layout: *const Layout) []const Block {
        return layout.blocks[0..layout.count];
    }

    /// The innermost block at a point.
    pub fn at_point(layout: *const Layout, point: ui.Point) ?u32 {
        var i = layout.count;
        while (i > 0) {
            i -= 1;
            if (layout.blocks[i].rect.contains(point)) return i;
        }
        return null;
    }

    pub fn of_node(layout: *const Layout, node: u32) ?u32 {
        for (layout.all(), 0..) |*block, i| {
            if (block.node == node) return @intCast(i);
        }
        return null;
    }

    /// Divides `rect` among what is in `folder`.
    fn fill(layout: *Layout, tree: *const Tree, folder: u32, rect: ui.Rect, parent: u32) void {
        const total_bytes = tree.nodes[folder].total_bytes;
        const area = rect.w * rect.h;
        if (total_bytes == 0 or area < area_min) return;
        var children: Children = .{};
        const least = @max(area_min / area, 1.0 / @as(f32, children_max));
        children.collect(tree, folder, @intFromFloat(least * @as(f64, @floatFromInt(total_bytes))));
        if (children.count == 0) return;
        const room = blocks_max - layout.count;
        if (children.count + 1 > room) return;
        const first = layout.count;
        var rest: ui.Rect = rect;
        var done: u32 = 0;
        const scale = area / @as(f64, @floatFromInt(total_bytes));
        while (done < children.count) done += layout.strip(&children, done, scale, &rest);
        if (first == layout.count) return;
        if (parent != none) layout.blocks[parent].open = true;
        for (layout.blocks[first..layout.count]) |*block| {
            block.parent = parent;
            block.depth = if (parent == none) 0 else layout.blocks[parent].depth + 1;
        }
    }

    /// Lays the next children along the shorter side of what is left, as many
    /// as make their blocks squarer.
    fn strip(
        layout: *Layout,
        children: *const Children,
        first: u32,
        scale: f64,
        rest: *ui.Rect,
    ) u32 {
        const side: f64 = @min(rest.w, rest.h);
        if (side <= 0) return children.count - first;
        const largest = @as(f64, @floatFromInt(children.items[first].bytes)) * scale;
        var sum: f64 = 0;
        var worst = std.math.inf(f64);
        var end = first;
        while (end < children.count) : (end += 1) {
            const area = @as(f64, @floatFromInt(children.items[end].bytes)) * scale;
            const next = sum + area;
            const long = side * side * largest / (next * next);
            const wide = next * next / (side * side * area);
            const stretched = @max(long, wide);
            if (stretched > worst) break;
            worst = stretched;
            sum = next;
        }
        assert(end > first);
        const across = rest.w >= rest.h;
        const depth: f32 = @floatCast(sum / side);
        var along: f32 = 0;
        for (children.items[first..end]) |*child| {
            const area = @as(f64, @floatFromInt(child.bytes)) * scale;
            const length: f32 = @floatCast(area * side / sum);
            const place: ui.Rect = if (across)
                .{ .x = rest.x, .y = rest.y + along, .w = depth, .h = length }
            else
                .{ .x = rest.x + along, .y = rest.y, .w = length, .h = depth };
            layout.put(place, child.node);
            along += length;
        }
        if (across) {
            rest.x += depth;
            rest.w -= depth;
        } else {
            rest.y += depth;
            rest.h -= depth;
        }
        return end - first;
    }

    fn put(layout: *Layout, place: ui.Rect, node: u32) void {
        const half: f32 = gap / 2.0;
        const rect = place.inset(.all(half));
        if (rect.w < 1 or rect.h < 1) return;
        layout.blocks[layout.count] = .{ .rect = rect, .node = node, .depth = 0 };
        layout.count += 1;
    }
};

const Children = struct {
    items: [children_max + 1]Child = undefined,
    count: u32 = 0,

    const Child = struct { bytes: u64, node: u32 };

    /// Those with at least `bytes_min`, the largest first, and last the rest.
    fn collect(children: *Children, tree: *const Tree, folder: u32, bytes_min: u64) void {
        var rest_bytes = tree.nodes[folder].total_bytes;
        var at = tree.nodes[folder].first_child;
        while (at != none) : (at = tree.nodes[at].next_sibling) {
            const bytes = tree.nodes[at].total_bytes;
            if (bytes == 0 or bytes < bytes_min) continue;
            // There cannot be more, with a share this large each. A tree that
            // is still growing can be off by what is on its way up.
            if (children.count == children_max) break;
            children.items[children.count] = .{ .bytes = bytes, .node = at };
            children.count += 1;
            rest_bytes -|= bytes;
        }
        std.mem.sort(Child, children.items[0..children.count], {}, struct {
            fn larger(_: void, a: Child, b: Child) bool {
                if (a.bytes != b.bytes) return a.bytes > b.bytes;
                return a.node < b.node;
            }
        }.larger);
        if (rest_bytes == 0 or rest_bytes < bytes_min) return;
        children.items[children.count] = .{ .bytes = rest_bytes, .node = none };
        children.count += 1;
    }
};
