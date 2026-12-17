//! World sprite lookups skip UI atlases (engine#962, RFC 792 R3).
//!
//! `TextureManager.findSprite` walks a hash map of atlases and returns the
//! first match, so when a world atlas and a UI theme atlas both define a
//! frame name, the hash order picked the winner. An atlas marked with
//! `markUiAtlas` no longer takes part in world lookups; UI lookups
//! (`findUiSprite`) try it first.

const std = @import("std");
const testing = std.testing;

const engine = @import("engine");
const TextureManager = engine.TextureManager;
const SpriteCache = engine.SpriteCache;

const world_x: u32 = 10;
const ui_x: u32 = 900;

/// A world atlas and a UI atlas that both define `panel`, added in
/// `ui_first` order. Atlas names carry `i`, which varies the hash order.
fn collide(mgr: *TextureManager, i: usize, ui_first: bool) !void {
    var buf: [32]u8 = undefined;
    const names = [2][]const u8{
        try std.fmt.bufPrint(buf[0..16], "world_{d}", .{i}),
        try std.fmt.bufPrint(buf[16..], "theme_{d}", .{i}),
    };
    const order = if (ui_first) [2]usize{ 1, 0 } else [2]usize{ 0, 1 };
    for (order) |k| {
        const atlas = try mgr.addAtlas(names[k]);
        atlas.texture_id = @intCast(k + 1);
        try atlas.addSprite("panel", .{ .x = if (k == 0) world_x else ui_x, .y = 0, .width = 8, .height = 8 });
    }
}

fn themeName(buf: []u8, i: usize) ![]const u8 {
    return std.fmt.bufPrint(buf, "theme_{d}", .{i});
}

test "a world sprite and a theme frame sharing a name resolve to the world atlas, whatever the hash order" {
    var shadowed = false;
    for (0..32) |i| {
        for ([_]bool{ false, true }) |ui_first| {
            var mgr = TextureManager.init(testing.allocator);
            defer mgr.deinit();
            try collide(&mgr, i, ui_first);
            // Unmarked, the hash order decides: record that it can pick the
            // theme frame, so this test exercises the bug it guards.
            if (mgr.findSprite("panel").?.sprite.x == ui_x) shadowed = true;

            var buf: [16]u8 = undefined;
            try mgr.markUiAtlas(try themeName(&buf, i));
            try testing.expectEqual(world_x, mgr.findSprite("panel").?.sprite.x);
            try testing.expectEqual(ui_x, mgr.findUiSprite("panel").?.sprite.x);
        }
    }
    try testing.expect(shadowed);
}

test "the UI mark is by name: before the atlas loads, across a replace, and undone by unmark" {
    var mgr = TextureManager.init(testing.allocator);
    defer mgr.deinit();
    try mgr.markUiAtlas("theme");
    try mgr.markUiAtlas("theme"); // idempotent
    try testing.expect(mgr.isUiAtlas("theme"));

    var theme = try mgr.addAtlas("theme");
    try theme.addSprite("button", .{ .x = ui_x, .y = 0, .width = 4, .height = 4 });
    // World lookups never see a UI atlas's frames, even with no world match.
    try testing.expect(mgr.findSprite("button") == null);
    try testing.expectEqual(ui_x, mgr.findUiSprite("button").?.sprite.x);

    theme = try mgr.addAtlas("theme"); // replaced (a reload)
    try theme.addSprite("button", .{ .x = ui_x, .y = 0, .width = 4, .height = 4 });
    try testing.expect(mgr.findSprite("button") == null);

    mgr.unmarkUiAtlas("theme");
    try testing.expect(!mgr.isUiAtlas("theme"));
    try testing.expectEqual(ui_x, mgr.findSprite("button").?.sprite.x);
}

test "UI lookups fall back to the world atlases, as before" {
    var mgr = TextureManager.init(testing.allocator);
    defer mgr.deinit();
    const world = try mgr.addAtlas("world");
    try world.addSprite("icon", .{ .x = world_x, .y = 0, .width = 4, .height = 4 });
    try testing.expectEqual(world_x, mgr.findUiSprite("icon").?.sprite.x);
    try mgr.markUiAtlas("theme"); // marked, not loaded
    try testing.expectEqual(world_x, mgr.findUiSprite("icon").?.sprite.x);
}

test "marking an atlas re-resolves the per-entity sprite cache" {
    // Find a collision the hash order resolves to the theme frame.
    for (0..64) |i| {
        var mgr = TextureManager.init(testing.allocator);
        defer mgr.deinit();
        try collide(&mgr, i, false);
        if (mgr.findSprite("panel").?.sprite.x != ui_x) continue;

        var cache = SpriteCache.init(testing.allocator);
        defer cache.deinit();
        try testing.expectEqual(ui_x, cache.lookup(7, "panel", &mgr).?.sprite.x);
        var buf: [16]u8 = undefined;
        try mgr.markUiAtlas(try themeName(&buf, i));
        try testing.expectEqual(world_x, cache.lookup(7, "panel", &mgr).?.sprite.x);
        return;
    }
    return error.NoShadowingOrderFound;
}
