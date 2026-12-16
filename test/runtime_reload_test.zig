//! Runtime hot-reload Game API: `loadAnimationDefSource` /
//! `runtimeAnimDef` (named runtime animation defs, engine#672) and
//! `reloadPrefabSource` registry replace/insert/reject semantics (#691; the
//! live-instance refresh itself is covered by `prefab_refresh_test.zig`).

const std = @import("std");
const testing = std.testing;
const engine = @import("engine");
const core = @import("labelle-core");

fn expectLoadFails(game: anytype, source: []const u8) !void {
    if (game.loadAnimationDefSource("worker", source)) |_| {
        return error.TestUnexpectedSuccess;
    } else |_| {}
}

/// FP-shaped, ENUM-typed animation component opted into hot reload via
/// the `anim_def_name` decl (see `game/animation_runtime_mixin.zig`).
const TypedAnimState = struct {
    pub const anim_def_name = "worker";

    const Clip = enum(u8) { idle, walk };
    const Variant = enum(u8) { a, b };

    clip: Clip = .idle,
    variant: Variant = .a,
    frame_count: u8 = 1,
    speed: f32 = 1.0,
    mode: engine.AnimMode = .static,
    frame: u8 = 0,
    dirty: bool = false,
};

/// Engine-shaped (raw u8) component bound to the SAME def — both must
/// refresh from one push.
const RawAnimState = struct {
    pub const anim_def_name = "worker";

    clip: u8 = 0,
    variant: u8 = 0,
    frame_count: u8 = 1,
    speed: f32 = 1.0,
    mode: engine.AnimMode = .static,
    frame: u8 = 0,
    dirty: bool = false,
};

/// Bound to a DIFFERENT def — a "worker" push must never touch it.
const OtherAnimState = struct {
    pub const anim_def_name = "bandit";

    clip: u8 = 0,
    variant: u8 = 0,
    frame_count: u8 = 4,
    speed: f32 = 8.0,
    mode: engine.AnimMode = .time,
    frame: u8 = 2,
    dirty: bool = false,
};

const AnimComponents = engine.ComponentRegistry(.{
    .TypedAnimState = TypedAnimState,
    .RawAnimState = RawAnimState,
    .OtherAnimState = OtherAnimState,
});

const AnimMockEcs = core.MockEcsBackend(u32);
const AnimGame = engine.game_mod.GameConfig(
    core.StubRender(AnimMockEcs.Entity),
    AnimMockEcs,
    engine.input_mod.StubInput,
    engine.audio_mod.StubAudio,
    engine.StubVideo,
    engine.gui_mod.StubGui,
    void,
    core.StubLogSink,
    AnimComponents,
    &.{},
    void,
);

const WORKER_V2 =
    \\.{
    \\    .variants = .{ "a", "b" },
    \\    .clips = .{
    \\        .idle = .{ .frames = 1 },
    \\        .walk = .{ .frames = 2, .mode = .distance, .speed = 30.0 },
    \\    },
    \\}
;

test "loadAnimationDefSource: parses, installs, and refreshes opted-in components" {
    var game = AnimGame.init(testing.allocator);
    defer game.deinit();

    // Live entities mid-walk holding the STALE comptime numbers
    // (4 frames @ 15.0), the shape of FP workers when a hot reload
    // lands: frame 3 will be out of range after the reload shrinks
    // walk to 2 frames.
    const typed_ent = game.createEntity();
    game.active_world.ecs_backend.addComponent(typed_ent, TypedAnimState{
        .clip = .walk,
        .variant = .b,
        .frame = 3,
        .frame_count = 4,
        .speed = 15.0,
        .mode = .distance,
    });
    const raw_ent = game.createEntity();
    game.active_world.ecs_backend.addComponent(raw_ent, RawAnimState{
        .clip = 1,
        .frame = 3,
        .frame_count = 4,
        .speed = 15.0,
        .mode = .distance,
    });
    const other_ent = game.createEntity();
    game.active_world.ecs_backend.addComponent(other_ent, OtherAnimState{});

    try game.loadAnimationDefSource("worker", WORKER_V2);

    // Installed and queryable through the game API (the AnimDefSource
    // seam game code resolves through).
    const def = game.runtimeAnimDef("worker").?;
    try testing.expectEqualStrings("walk", def.clip_names[1]);
    try testing.expectEqual(@as(f32, 30.0), def.clipMeta(1).speed);

    // Enum-typed component: meta re-copied, frame clamped, dirty set.
    const t = game.active_world.ecs_backend.getComponent(typed_ent, TypedAnimState).?;
    try testing.expectEqual(TypedAnimState.Clip.walk, t.clip);
    try testing.expectEqual(TypedAnimState.Variant.b, t.variant);
    try testing.expectEqual(@as(f32, 30.0), t.speed);
    try testing.expectEqual(@as(u8, 2), t.frame_count);
    try testing.expectEqual(@as(u8, 1), t.frame); // 3 clamped to count-1
    try testing.expect(t.dirty);

    // Raw-u8 component refreshed from the same push.
    const r = game.active_world.ecs_backend.getComponent(raw_ent, RawAnimState).?;
    try testing.expectEqual(@as(f32, 30.0), r.speed);
    try testing.expectEqual(@as(u8, 2), r.frame_count);
    try testing.expect(r.dirty);

    // Component bound to another def: byte-for-byte untouched.
    const o = game.active_world.ecs_backend.getComponent(other_ent, OtherAnimState).?;
    try testing.expectEqual(@as(f32, 8.0), o.speed);
    try testing.expectEqual(@as(u8, 4), o.frame_count);
    try testing.expect(!o.dirty);
}

test "loadAnimationDefSource: malformed source is rejected and the old def stays live" {
    var game = AnimGame.init(testing.allocator);
    defer game.deinit();

    try game.loadAnimationDefSource("worker", WORKER_V2);

    // Half-saved file mid-edit: parse failure → error, nothing changes.
    const garbage = ".{ .variants = .{ \"a\" }, .clips = ";
    try expectLoadFails(&game, garbage);
    // Structurally valid ZON that fails def validation → also an error.
    const no_clips = ".{ .variants = .{ \"a\" } }";
    try expectLoadFails(&game, no_clips);

    // The previous generation is still the live one.
    try testing.expectEqual(@as(f32, 30.0), game.runtimeAnimDef("worker").?.clipMeta(1).speed);
}

/// Carries a string field on purpose: deserialized `text` is a slice
/// into the prefab's parsed source tree, so an instance spawned from v1
/// still reading "v1-overlay" after a v2 push proves the old tree
/// survives the registry swap.
const PipeOverlay = struct {
    text: []const u8 = "",
    fps: f32 = 0,
};

const PrefabComponents = engine.ComponentRegistry(.{
    .PipeOverlay = PipeOverlay,
});

const PrefabBridge = engine.JsoncSceneBridge(engine.Game, PrefabComponents);

const CONDENSER_V1 =
    \\{ "components": { "PipeOverlay": { "text": "v1-overlay", "fps": 6.0 } } }
;
const CONDENSER_V2 =
    \\{ "components": { "PipeOverlay": { "text": "v2-overlay", "fps": 24.0 } } }
;

/// Boot the assembler's wasm sequence: embedded prefab registration,
/// then a scene load (which attaches the prefab cache to the game and
/// enables `spawnPrefab`).
fn bootPrefabGame(game: *engine.Game) !void {
    try PrefabBridge.addEmbeddedPrefab(game, "condenser", CONDENSER_V1, "prefabs");
    try PrefabBridge.loadSceneFromSource(game,
        \\{ "children": [] }
    , "prefabs");
}

test "reloadPrefabSource: future spawns use the pushed source; existing instances keep the retired data" {
    var game = engine.Game.init(testing.allocator);
    defer game.deinit();
    try bootPrefabGame(&game);

    // A live instance spawned from v1 — a condenser overlay already in
    // the world when the hot reload lands.
    const before = game.spawnPrefab("condenser", .{ .x = 10, .y = 20 }).?;
    {
        const c = game.ecs_backend.getComponent(before, PipeOverlay).?;
        try testing.expectEqualStrings("v1-overlay", c.text);
        try testing.expectEqual(@as(f32, 6.0), c.fps);
    }

    // Push v2 from a TRANSIENT buffer (the caller frees it right after
    // the call — the engine must have copied what it keeps).
    const src = try testing.allocator.dupe(u8, CONDENSER_V2);
    try game.reloadPrefabSource("condenser", src);
    testing.allocator.free(src);

    // Future spawn: the new definition.
    const after = game.spawnPrefab("condenser", .{ .x = 30, .y = 40 }).?;
    const c2 = game.ecs_backend.getComponent(after, PipeOverlay).?;
    try testing.expectEqualStrings("v2-overlay", c2.text);
    try testing.expectEqual(@as(f32, 24.0), c2.fps);

    // Existing instance: untouched, and its string still reads the OLD
    // tree byte-for-byte — the replaced generation was retired, not
    // freed (the sim may be paused; nothing will re-resolve the slice).
    const c1 = game.ecs_backend.getComponent(before, PipeOverlay).?;
    try testing.expectEqualStrings("v1-overlay", c1.text);
    try testing.expectEqual(@as(f32, 6.0), c1.fps);
}

test "reloadPrefabSource: malformed/invalid sources are rejected and the old definition stays live" {
    var game = engine.Game.init(testing.allocator);
    defer game.deinit();
    try bootPrefabGame(&game);

    // Half-saved file mid-edit: parse failure → error.
    const garbage = "{ \"components\": { \"PipeOverlay\": ";
    try testing.expectError(error.InvalidFormat, game.reloadPrefabSource("condenser", garbage));

    // Parses, but a prefab must be a single entity OBJECT (an array top
    // level is a scene-bundle shape) → error.
    const bundle = "[ { \"components\": {} } ]";
    try testing.expectError(error.InvalidFormat, game.reloadPrefabSource("condenser", bundle));

    // RFC #560 §B2: a prefab REFERENCE root cannot also author
    // children → error at push time (spawn would only fail later).
    const b2 = "{ \"prefab\": \"other\", \"children\": [] }";
    try testing.expectError(error.InvalidFormat, game.reloadPrefabSource("condenser", b2));

    // After every rejection the registry still serves v1.
    const e = game.spawnPrefab("condenser", .{ .x = 0, .y = 0 }).?;
    const c = game.ecs_backend.getComponent(e, PipeOverlay).?;
    try testing.expectEqualStrings("v1-overlay", c.text);
    try testing.expectEqual(@as(f32, 6.0), c.fps);
}

test "reloadPrefabSource: inserts brand-new prefabs, keyed by the source's effective name" {
    var game = engine.Game.init(testing.allocator);
    defer game.deinit();
    try bootPrefabGame(&game);

    // A prefab file created while the game runs: no previous entry —
    // the push INSERTS and the name becomes spawnable immediately.
    const vent =
        \\{ "components": { "PipeOverlay": { "text": "vent", "fps": 12.0 } } }
    ;
    try game.reloadPrefabSource("steam_vent", vent);
    const e = game.spawnPrefab("steam_vent", .{ .x = 0, .y = 0 }).?;
    try testing.expectEqualStrings("vent", game.ecs_backend.getComponent(e, PipeOverlay).?.text);

    // Keying matches addEmbeddedPrefab/scanDir: an explicit `"name"`
    // field outranks the pushed name (RFC #561 flat registry) — the
    // entry registers under the EFFECTIVE name.
    const named =
        \\{ "name": "renamed_vent", "components": { "PipeOverlay": { "text": "renamed" } } }
    ;
    try game.reloadPrefabSource("whatever", named);
    const r = game.spawnPrefab("renamed_vent", .{ .x = 0, .y = 0 }).?;
    try testing.expectEqualStrings("renamed", game.ecs_backend.getComponent(r, PipeOverlay).?.text);
}

test "reloadPrefabSource: a push BEFORE any scene load creates the cache the boot then reuses" {
    var game = engine.Game.init(testing.allocator);
    defer game.deinit();

    // No scene, no cache yet — the push must not require one (the
    // engine side stays safe regardless of host ordering).
    try game.reloadPrefabSource("early_bird", CONDENSER_V2);

    // The boot sequence reuses the already-attached cache
    // (`getOrCreatePrefabCache` contract), so both the pre-push prefab
    // and the embedded one resolve.
    try bootPrefabGame(&game);
    const e = game.spawnPrefab("early_bird", .{ .x = 0, .y = 0 }).?;
    try testing.expectEqualStrings("v2-overlay", game.ecs_backend.getComponent(e, PipeOverlay).?.text);
    const c = game.spawnPrefab("condenser", .{ .x = 0, .y = 0 }).?;
    try testing.expectEqualStrings("v1-overlay", game.ecs_backend.getComponent(c, PipeOverlay).?.text);
}
