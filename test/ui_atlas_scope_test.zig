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
const Game = engine.Game;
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
        atlas.texture_id = @fromBackingInt(@intCast(k + 1));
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

// ── The other world lookups (#976) ──────────────────────────────────

fn emptyLoader(_: *Game) anyerror!void {}

/// Atlas `bundle` providing `sprites`, with its `AssetCatalog` resource
/// forced ready so the scene gate proceeds without decoding.
fn installAtlas(game: *Game, bundle: []const u8, sprites: []const []const u8) !void {
    const atlas = try game.atlas_manager.addAtlas(bundle);
    for (sprites) |s| try atlas.addSprite(s, .{ .x = 0, .y = 0, .width = 1, .height = 1 });
    try game.assets.register(bundle, .image, "png", "stub-bytes");
    const e = game.assets.entries.getPtr(bundle).?;
    e.state = .ready;
    e.refcount = 0;
}

test "asset inference picks the world atlas for a name a UI atlas shares, also once the index is built (#976)" {
    const source =
        \\{ "root": { "components": { "Sprite": { "sprite_name": "panel" } } } }
    ;
    var shadowed = false;
    for (0..16) |i| {
        var game = Game.init(testing.allocator);
        defer game.deinit();
        var wbuf: [16]u8 = undefined;
        var tbuf: [16]u8 = undefined;
        const world = try std.fmt.bufPrint(&wbuf, "world_{d}", .{i});
        const theme = try themeName(&tbuf, i);
        try installAtlas(&game, world, &.{"panel"});
        try installAtlas(&game, theme, &.{"panel"});
        game.registerSceneSimple("before", emptyLoader);
        game.registerSceneSimple("after", emptyLoader);
        try game.setSceneSource("before", source);
        try game.setSceneSource("after", source);

        // Unmarked, the first atlas in hash order wins: record that it can
        // be the theme, so the marked case below is a real check.
        try game.setScene("before");
        if (std.mem.eql(u8, game.scenes.get("before").?.assets[0], theme)) shadowed = true;
        try testing.expect(game.reverse_index != null);

        // Marking bumps the atlas version, so the next inference rebuilds
        // the index, leaving the theme out. Marked through the texture
        // manager directly, as `getTextureManager()` callers do.
        try game.atlas_manager.markUiAtlas(theme);
        try game.setScene("after");
        const assets = game.scenes.get("after").?.assets;
        try testing.expectEqual(@as(usize, 1), assets.len);
        try testing.expectEqualStrings(world, assets[0]);
    }
    try testing.expect(shadowed);
}

test "animation validation doesn't accept a frame only a UI atlas has (#976)" {
    var game = Game.init(testing.allocator);
    defer game.deinit();
    try installAtlas(&game, "world", &.{"hero/idle"});
    try installAtlas(&game, "theme", &.{"spark"});
    const in_world: engine.SpriteAnimation = .{ .frames = &.{"hero/idle"}, .fps = 10 };
    const in_theme: engine.SpriteAnimation = .{ .frames = &.{"spark"}, .fps = 10 };

    // Imperative loading (no scene manifest): every atlas is looked at.
    try game.validateSpriteAnimation(&in_theme);
    try game.markUiAtlas("theme");
    try testing.expectError(error.MissingAnimationFrame, game.validateSpriteAnimation(&in_theme));
    try game.validateSpriteAnimation(&in_world);

    // Through a scene manifest that lists the UI atlas too.
    const manifest: []const []const u8 = &.{ "world", "theme" };
    game.registerSceneWithAssets("level", emptyLoader, manifest);
    try game.setScene("level");
    try testing.expectError(error.MissingAnimationFrame, game.validateSpriteAnimation(&in_theme));
    try game.validateSpriteAnimation(&in_world);

    // Unmarked, the frame counts again.
    game.unmarkUiAtlas("theme");
    try game.validateSpriteAnimation(&in_theme);
}

test "inference sees atlases loaded and unloaded after its index was built (#976)" {
    var game = Game.init(testing.allocator);
    defer game.deinit();
    try installAtlas(&game, "old", &.{"coin"});
    game.registerSceneSimple("level", emptyLoader);
    game.registerSceneSimple("menu", emptyLoader);
    game.registerSceneSimple("shop", emptyLoader);
    try game.setSceneSource("level",
        \\{ "root": { "components": { "Sprite": { "sprite_name": "coin" } } } }
    );
    try game.setSceneSource("shop",
        \\{ "root": { "components": { "Sprite": { "sprite_name": "gem" } } } }
    );
    try game.setScene("level");
    try testing.expectEqualStrings("old", game.scenes.get("level").?.assets[0]);
    try game.setScene("menu");

    // The coin moves to another atlas, and a gem atlas loads.
    game.atlas_manager.unloadAtlas("old");
    try installAtlas(&game, "new", &.{"coin"});
    try installAtlas(&game, "gems", &.{"gem"});

    // A scene inferred for the first time sees the new atlas.
    try game.setScene("shop");
    try testing.expectEqualStrings("gems", game.scenes.get("shop").?.assets[0]);
    // A scene inferred from the old index infers again.
    try game.setScene("level");
    const level = game.scenes.get("level").?.assets;
    try testing.expectEqual(@as(usize, 1), level.len);
    try testing.expectEqualStrings("new", level[0]);
    // The stale manifest was freed: one parked manifest per inferred scene.
    try testing.expectEqual(@as(usize, 2), game.inferred_manifests.items.len);
}

/// `level` inferred against atlas `old`, then left for `menu`; the coin then
/// moves to atlas `new`.
fn inferThenMoveCoin(game: *Game) !void {
    try installAtlas(game, "old", &.{"coin"});
    game.registerSceneSimple("level", emptyLoader);
    game.registerSceneSimple("menu", emptyLoader);
    try game.setSceneSource("level",
        \\{ "root": { "components": { "Sprite": { "sprite_name": "coin" } } } }
    );
    try game.setScene("level");
    try testing.expectEqualStrings("old", game.scenes.get("level").?.assets[0]);
    try game.setScene("menu");
    game.atlas_manager.unloadAtlas("old");
    try installAtlas(game, "new", &.{"coin"});
}

test "revisiting an inferred scene after an atlas change infers it again (#976)" {
    var game = Game.init(testing.allocator);
    defer game.deinit();
    try inferThenMoveCoin(&game);
    // No other scene infers in between: the revisit itself sees the change.
    try game.setScene("level");
    const level = game.scenes.get("level").?.assets;
    try testing.expectEqual(@as(usize, 1), level.len);
    try testing.expectEqualStrings("new", level[0]);
}

test "loading a save onto a scene whose inference went stale infers it again (#976)" {
    var game = Game.init(testing.allocator);
    defer game.deinit();
    try inferThenMoveCoin(&game);
    // Another scene infers first, which forgets `level`'s stale manifest.
    game.registerSceneSimple("shop", emptyLoader);
    try game.setSceneSource("shop",
        \\{ "root": { "components": { "Sprite": { "sprite_name": "coin" } } } }
    );
    try game.setScene("shop");
    try testing.expectEqual(@as(usize, 0), game.scenes.get("level").?.assets.len);

    // The load path arms its gate from the saved scene without `setScene`.
    game.armPostLoadRenderGate("level");
    defer game.releaseLoadAcquired();
    const pinned = game.post_load_acquired_assets orelse return error.TestExpectedPin;
    try testing.expectEqual(@as(usize, 1), pinned.len);
    try testing.expectEqualStrings("new", pinned[0]);
}

test "a manifest held through an atlas change is inferred again once released (#976)" {
    var game = Game.init(testing.allocator);
    defer game.deinit();
    try installAtlas(&game, "old", &.{"coin"});
    game.registerSceneSimple("level", emptyLoader);
    game.registerSceneSimple("menu", emptyLoader);
    try game.setSceneSource("level",
        \\{ "root": { "components": { "Sprite": { "sprite_name": "coin" } } } }
    );
    try game.setScene("level");

    // The coin moves while `level` is the current scene.
    game.atlas_manager.unloadAtlas("old");
    try installAtlas(&game, "new", &.{"coin"});

    // A save of `level` loads onto `level`: its manifest is in use, so the
    // load keeps it (the index is rebuilt here).
    game.armPostLoadRenderGate("level");
    try testing.expectEqualStrings("old", game.post_load_acquired_assets.?[0]);

    // Released: the next load infers it again.
    try game.setScene("menu");
    game.armPostLoadRenderGate("level");
    defer game.releaseLoadAcquired();
    try testing.expectEqualStrings("new", game.post_load_acquired_assets.?[0]);
    try testing.expectEqualStrings("new", game.scenes.get("level").?.assets[0]);
    // The old manifest was freed with it.
    try testing.expectEqual(@as(usize, 1), game.inferred_manifests.items.len);
    try testing.expectEqual(@as(usize, 1), game.inferred_versions.items.len);
}

test "a manifest held through an atlas change is inferred again on the next setScene (#976)" {
    var game = Game.init(testing.allocator);
    defer game.deinit();
    try installAtlas(&game, "old", &.{"coin"});
    game.registerSceneSimple("level", emptyLoader);
    game.registerSceneSimple("menu", emptyLoader);
    try game.setSceneSource("level",
        \\{ "root": { "components": { "Sprite": { "sprite_name": "coin" } } } }
    );
    try game.setScene("level");
    game.atlas_manager.unloadAtlas("old");
    try installAtlas(&game, "new", &.{"coin"});
    // The save of the current scene keeps its manifest while it holds it.
    game.armPostLoadRenderGate("level");
    game.releaseLoadAcquired();

    try game.setScene("menu");
    try game.setScene("level");
    try testing.expectEqualStrings("new", game.scenes.get("level").?.assets[0]);
}
