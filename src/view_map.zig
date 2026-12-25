//! The map: every block's area is the space it takes.
const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const Browser = @import("browser.zig").Browser;
const format = @import("format.zig");
const tree_module = @import("tree.zig");
const none = tree_module.none;
const treemap = @import("treemap.zig");
const Block = treemap.Block;
const View = @import("view.zig").View;

const Shade = struct {
    /// What is not divided further.
    leaf: ui.Color,
    /// Behind what is in it.
    folder: ui.Color,
};

/// Evenly light, so that no block looks more important than its size.
const shades_dark = [Browser.tints_max]Shade{
    .{ .leaf = .hex(0x5894e0), .folder = .hex(0x25364c) },
    .{ .leaf = .hex(0x24ab7e), .folder = .hex(0x1d3d30) },
    .{ .leaf = .hex(0xc48225), .folder = .hex(0x44311b) },
    .{ .leaf = .hex(0xc670ab), .folder = .hex(0x452c3d) },
    .{ .leaf = .hex(0x12a3be), .folder = .hex(0x153b44) },
    .{ .leaf = .hex(0x77a246), .folder = .hex(0x2e3a21) },
    .{ .leaf = .hex(0x9f7ed6), .folder = .hex(0x393049) },
    .{ .leaf = .hex(0xd67161), .folder = .hex(0x4a2c27) },
    .{ .leaf = .hex(0x00a8a2), .folder = .hex(0x143d3a) },
    .{ .leaf = .hex(0xa5931b), .folder = .hex(0x3b3619) },
};
const shades_light = [Browser.tints_max]Shade{
    .{ .leaf = .hex(0x91c1fe), .folder = .hex(0xdae9fd) },
    .{ .leaf = .hex(0x77d3ad), .folder = .hex(0xd3f0e2) },
    .{ .leaf = .hex(0xe9b270), .folder = .hex(0xf8e4cf) },
    .{ .leaf = .hex(0xeca3d3), .folder = .hex(0xf9dfef) },
    .{ .leaf = .hex(0x62cfe8), .folder = .hex(0xcfeef7) },
    .{ .leaf = .hex(0xa7cc83), .folder = .hex(0xe0edd5) },
    .{ .leaf = .hex(0xc8aef8), .folder = .hex(0xebe3fc) },
    .{ .leaf = .hex(0xfaa495), .folder = .hex(0xffe0da) },
    .{ .leaf = .hex(0x60d3cd), .folder = .hex(0xcef0ed) },
    .{ .leaf = .hex(0xcdc06d), .folder = .hex(0xede9cf) },
};

pub fn leaf_color(c: *const ui.Context, tint: u8) ui.Color {
    return if (c.theme.dark) shades_dark[tint].leaf else shades_light[tint].leaf;
}

pub fn build(view: *View, c: *ui.Context) void {
    const browser = view.browser;
    const area = ui.div(c).grow().hFull();
    defer area.end();
    const pointer = area.interaction();
    const rect = pointer.rect orelse {
        c.changed = true;
        return;
    };
    browser.arrange(.{ .w = rect.w, .h = rect.h });
    const layout = &browser.layout;
    const mouse = c.input.mouse;
    const at: ui.Point = .{ .x = mouse.x - rect.x, .y = mouse.y - rect.y };
    const under = if (pointer.hovered) layout.at_point(at) else null;
    if (pointer.hovered) c.wants_moves = true;

    const canvas = ui.canvas(c, .{
        .width = .{ .px = rect.w },
        .height = .{ .px = rect.h },
        .absolute = true,
    });
    for (layout.all(), 0..) |*block, index| {
        const color = block_color(c, browser, block);
        const lit = under == @as(u32, @intCast(index));
        const shown = if (lit) color.mix(.white, if (c.theme.dark) 0.14 else 0.4) else color;
        canvas.rect(block.rect, shown, @min(4, block.rect.h / 4, block.rect.w / 4));
    }
    for (layout.all(), 0..) |*block, index| label(c, browser, block, index);
    if (layout.count == 0) {
        const box = ui.div(c).sizeFull().center();
        defer box.end();
        ui.text(c, "Nothing here takes space", .{ .size = 13, .color = c.theme.muted });
    }
    outline_selected(c, browser);
    const block = &layout.blocks[under orelse return];
    if (!view.menu_open) hint(c, browser, block);
    const node = node_of(browser, block);
    if (node == none) return;
    if (pointer.double_clicked) {
        const folder = browser.can_open(node);
        view.action = .{ .open = if (folder) node else browser.tree().nodes[node].parent };
    } else if (pointer.right_clicked) {
        view.action = .{ .menu = .{ .thing = .{ .node = node }, .at = mouse } };
    } else if (pointer.clicked) view.action = .{ .select_node = node };
}

/// What a click on a block means: small things together stand for the folder
/// they are in.
fn node_of(browser: *const Browser, block: *const Block) u32 {
    if (block.node != none) return block.node;
    if (block.parent != none) return browser.layout.blocks[block.parent].node;
    return none;
}

fn block_color(c: *const ui.Context, browser: *const Browser, block: *const Block) ui.Color {
    const shade = if (c.theme.dark) shades_dark[block.tint] else shades_light[block.tint];
    if (block.node == none) {
        return if (block.parent == none) c.theme.track else shade.folder.mix(shade.leaf, 0.45);
    }
    if (browser.is_hidden(block.node)) return c.theme.track;
    if (!block.open) return shade.leaf;
    const depth: f32 = @floatFromInt(@min(block.depth, 5));
    return shade.folder.mix(shade.leaf, 0.07 * depth);
}

fn label(c: *ui.Context, browser: *const Browser, block: *const Block, index: usize) void {
    const rect = block.rect;
    if (rect.w < 54 or rect.h < treemap.header_height) return;
    const bright = !block.open and block.node != none and
        !browser.is_hidden(block.node);
    const color = if (bright) ui.Color.hex(0x0d1117) else c.theme.text;
    const two_lines = !block.open and rect.h >= 36;
    ui.keyInt(c, index);
    var box = ui.div(c).absolute().offset(rect.x, rect.y).w(rect.w).px(6).opacity(0.86);
    box = if (two_lines) box.column().pt(4) else box.row().gap(6).h(treemap.header_height);
    box = if (two_lines) box else box.itemsCenter();
    defer box.end();
    const name = if (block.node == none) "Smaller items" else browser.tree().name(block.node);
    const weight: ui.Weight = if (block.open) .semibold else .medium;
    ui.text(c, name, .{ .size = 11, .weight = weight, .color = color, .truncate = .ellipsis });
    if (!two_lines and rect.w < 130) return;
    var buffer: format.Buffer = undefined;
    const size = format.size(&buffer, block_bytes(browser, block));
    ui.text(c, size, .{ .size = 11, .color = color.alpha(0.7), .tabular = true });
}

fn block_bytes(browser: *const Browser, block: *const Block) u64 {
    const nodes = browser.tree().nodes;
    if (block.node != none) return nodes[block.node].total_bytes;
    const layout = &browser.layout;
    const folder = if (block.parent == none) browser.folder else layout.blocks[block.parent].node;
    // What its folder's other blocks leave of it.
    var bytes = nodes[folder].total_bytes;
    for (layout.all()) |*other| {
        if (other.parent == block.parent and other.node != none) {
            bytes -|= nodes[other.node].total_bytes;
        }
    }
    return bytes;
}

fn outline_selected(c: *ui.Context, browser: *const Browser) void {
    const key = browser.selected orelse return;
    const block = for (browser.layout.all()) |*block| {
        if (block.node == none) continue;
        if (browser.tree().nodes[block.node].id != key.id) continue;
        if (std.meta.eql(browser.key_of(block.node), key)) break block;
    } else return;
    const rect = block.rect;
    ui.div(c).absolute().offset(rect.x - 1, rect.y - 1).size(rect.w + 2, rect.h + 2)
        .rounded(5).borderW(2).border(c.theme.text).end();
}

/// What is under the pointer, beside it.
fn hint(c: *ui.Context, browser: *const Browser, block: *const Block) void {
    const mouse = c.input.mouse;
    ui.key(c, "hint");
    const last: ui.Rect = c.rects.get(c.peekId(null)) orelse .{};
    const right = mouse.x + 14 + last.w < c.size.w - 8;
    const below = mouse.y + 18 + last.h < c.size.h - 8;
    const x = if (right) mouse.x + 14 else mouse.x - 10 - last.w;
    const y = if (below) mouse.y + 18 else mouse.y - 10 - last.h;
    const box = ui.div(c).absolute().fixed().layer(20).offset(@max(x, 8), @max(y, 8)).column()
        .gap(2).px(10).py(7).rounded(8).maxW(340)
        .bg(c.theme.surface).border(c.theme.border).shadowMd();
    defer box.end();
    const tree = browser.tree();
    const name = if (block.node == none) "Smaller items" else tree.name(block.node);
    ui.text(c, name, .{ .size = 12.5, .weight = .semibold, .truncate = .middle });
    var buffer: format.Buffer = undefined;
    const bytes = format.size(&buffer, block_bytes(browser, block));
    const quiet: ui.TextStyle = .{ .size = 11.5, .color = c.theme.muted, .tabular = true };
    const items_count = if (block.node == none) 0 else tree.nodes[block.node].items_count;
    if (items_count == 0) return ui.text(c, bytes, quiet);
    var count_buffer: format.Buffer = undefined;
    ui.textf(c, quiet, "{s} in {s}", .{ bytes, format.items(&count_buffer, items_count) });
}
