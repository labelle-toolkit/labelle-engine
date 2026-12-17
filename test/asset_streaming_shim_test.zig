//! Game-level tests for the pump-driven legacy atlas shim (Asset
//! Streaming RFC #437, ticket #443).
//!
//! `Game.loadAtlasFromMemory` / `registerAtlasFromMemory` /
//! `loadAtlasIfNeeded` / `isAtlasLoaded` are a back-compat façade over
//! `src/assets/`. The body of every method ultimately flows through
//! `AssetCatalog.acquire` + `AssetCatalog.pump`, but the surface
//! behaviour — "block the calling frame until the atlas is loaded" —
//! matches the legacy `renderer.loadTextureFromMemory` path the
//! assembler's smoke-test example still emits.
//!
//! The tests below exercise the full Game → catalog → mock image
//! backend → `TextureManager.markPendingLoaded` round-trip so the
//! smoke-test example's generated code keeps working. In particular
//! the "deadlock regression" test verifies that an injected decode
//! error surfaces via `lastError` inside a short timeout instead of
//! hanging forever — the critical failure mode the sync shim is built
//! to avoid (RFC §2: "CRITICAL — without this [pump() call], deadlock").

const std = @import("std");
const testing = std.testing;
const core = @import("labelle-core");
const engine = @import("engine");

// ── Mock renderer with loadTextureFromMemory + getTextureInfo ──
//
// `Game.loadAtlasFromMemory` and friends are gated on
// `@hasDecl(RenderImpl, "loadTextureFromMemory")`. The shim itself
// does not actually call the method (the catalog handles the upload),
// but the gate still has to flip to `true` for the methods to exist
// on the Game type. `StubRender` does not expose it, so we wrap a
// hand-rolled renderer that satisfies both the `RenderInterface`
// contract and the extra declarations the atlas shim inspects.

const MockEcs = core.MockEcsBackend(u32);

fn MockRenderer(comptime Entity: type) type {
    return struct {
        const Self = @This();

        pub const Sprite = struct {
            sprite_name: []const u8 = "",
            source_rect: struct {
                x: f32 = 0,
                y: f32 = 0,
                width: f32 = 0,
                height: f32 = 0,
                display_width: f32 = 0,
                display_height: f32 = 0,
            } = .{},
            texture: enum(u32) { invalid = 0, _ } = .invalid,
            visible: bool = true,
            z_index: i16 = 0,
            layer: enum { default } = .default,
        };

        pub const Shape = struct {
            visible: bool = true,
            z_index: i16 = 0,
            layer: enum { default } = .default,
        };

        // NO `pub const TextureId` here, deliberately. The real `GfxRenderer`
        // wrapper (labelle-gfx/src/renderer.zig) declares none — its texture
        // methods are spelled in terms of core's `TextureId` — and every mock
        // that invented one let engine code compile here and fail in a real
        // game (#816, and the v2.12.0 release it broke). This mock stays
        // shaped like the real thing even where that is less convenient.
        pub const TextureInfo = struct { width: f32, height: f32 };

        pub fn init(_: std.mem.Allocator) Self {
            return .{};
        }
        pub fn deinit(_: *Self) void {}
        pub fn trackEntity(_: *Self, _: Entity, _: core.VisualType) void {}
        pub fn untrackEntity(_: *Self, _: Entity) void {}
        pub fn markPositionDirty(_: *Self, _: Entity) void {}
        pub fn markPositionDirtyWithChildren(_: *Self, comptime _: type, _: anytype, _: Entity) void {}
        pub fn updateHierarchyFlag(_: *Self, _: Entity, _: bool) void {}
        pub fn markVisualDirty(_: *Self, _: Entity) void {}
        pub fn sync(_: *Self, comptime _: type, _: anytype) void {}
        pub fn render(_: *Self) void {}
        pub fn setScreenHeight(_: *Self, _: f32) void {}
        pub fn clear(_: *Self) void {}
        pub fn renderGizmoDraws(_: *Self, _: []const @import("labelle-core").GizmoDraw) void {}
        pub fn hasEntity(_: *const Self, _: Entity) bool {
            return false;
        }

        // Flips the atlas shim's `has_load_from_memory` gate to `true`.
        // The atlas shim no longer invokes it (the catalog owns the
        // upload), but `Game.loadTextureFromMemory` — the standalone
        // in-memory texture uploader (render-mesh seam, gfx#290) — does
        // forward straight to it, so return a recognisable non-invalid
        // id the round-trip test can assert against.
        pub const mock_tex_id: u32 = 77;
        pub fn loadTextureFromMemory(_: *Self, _: [:0]const u8, _: []const u8) !core.TextureId {
            return @fromBackingInt(@intCast(mock_tex_id));
        }

        // The seam the catalog bridges read real texture dims from
        // (engine#815). In a real game the assembler's
        // `ImageBackendAdapter` registers every catalog upload with
        // `registerCatalogTexture` (labelle-gfx#248), so this answers for
        // catalog handles. Defaults to `null` — "renderer does not know
        // this texture" — so tests that don't opt in keep the 1.0 scale
        // fallback. The return type depends on `self`, exactly like the
        // real `GfxRendererWith.getTextureInfo`, which makes this a
        // GENERIC function: the engine must not reflect its return type.
        // (`texture_info` / `last_info_query` are declared with the other
        // instance fields below.)
        pub fn getTextureInfo(self: *const Self, id: core.TextureId) ?@TypeOf(self.*).TextureInfo {
            @constCast(self).last_info_query = id;
            return self.texture_info;
        }

        // #328 phase 4: the seam `game.nativeTextureId` forwards to. Present
        // here so the gate flips true and the engine's accessor is compiled
        // and exercised, not merely declared.
        pub const mock_backend_id: u32 = 4242;
        // Takes core's `TextureId`, like the real `GfxRenderer` seam — and
        // note the wrapper deliberately exposes NO `TextureId` decl of its
        // own, because the real one does not either. An earlier version of
        // this mock declared one, which let the engine's normalization
        // compile here and fail in an actual game.
        pub fn nativeTextureId(_: *const Self, _: core.TextureId) ?core.BackendTextureId {
            return @fromBackingInt(@intCast(mock_backend_id));
        }

        // #817: the seam `game.unloadTexture` forwards to. Same shape as the
        // real `GfxRenderer.unloadTexture` — `*Self`, core's `TextureId`,
        // returns void. The counters are INSTANCE state (not container-level
        // `var`s) so a test asserts what this Game's renderer was actually
        // told, with no leakage between tests.
        unload_calls: u32 = 0,
        last_unloaded: ?core.TextureId = null,
        texture_info: ?TextureInfo = null,
        last_info_query: ?core.TextureId = null,
        pub fn unloadTexture(self: *Self, id: core.TextureId) void {
            self.unload_calls += 1;
            self.last_unloaded = id;
        }
    };
}

const EmptyComponents = struct {
    pub fn has(comptime _: []const u8) bool {
        return false;
    }
    pub fn names() []const []const u8 {
        return &.{};
    }
};

const TestGame = engine.GameConfig(
    MockRenderer(MockEcs.Entity),
    MockEcs,
    engine.input_mod.StubInput,
    engine.audio_mod.StubAudio,
    engine.StubVideo,
    engine.gui_mod.StubGui,
    void, // hooks
    core.StubLogSink,
    EmptyComponents,
    &.{}, // gizmo categories
    void, // game events
);

// ── Mock ImageBackend ──
//
// The image loader's `backend` slot is a process-global, so the tests
// reset it between runs. Each test tunes the behaviour by flipping
// flags on this namespace.
const Mock = struct {
    var decode_calls: u32 = 0;
    var upload_calls: u32 = 0;
    var unload_calls: u32 = 0;
    var next_tex: engine.AssetTexture = 900;
    var decode_fails: bool = false;

    fn reset() void {
        decode_calls = 0;
        upload_calls = 0;
        unload_calls = 0;
        next_tex = 900;
        decode_fails = false;
    }

    fn decodeFn(
        _: [:0]const u8,
        _: []const u8,
        allocator: std.mem.Allocator,
    ) anyerror!engine.DecodedImage {
        decode_calls += 1;
        if (decode_fails) return error.MockDecodeFailure;
        const pixels = try allocator.alloc(u8, 4);
        @memset(pixels, 0x11);
        return .{ .pixels = pixels, .width = 1, .height = 1 };
    }

    fn uploadFn(_: engine.DecodedImage) anyerror!engine.AssetTexture {
        upload_calls += 1;
        const t = next_tex;
        next_tex += 1;
        return t;
    }

    fn unloadFn(_: engine.AssetTexture) void {
        unload_calls += 1;
    }

    const backend: engine.ImageBackend = .{
        .decode = decodeFn,
        .upload = uploadFn,
        .unload = unloadFn,
    };
};

// TexturePacker JSON that passes the eager parse inside
// `TextureManager.registerPendingAtlas`. One sprite is enough — the
// tests care about lifecycle, not atlas content.
const tiny_atlas_json: []const u8 =
    \\{ "frames": { "sprite_0": { "frame": { "x": 0, "y": 0, "w": 1, "h": 1 } } },
    \\  "meta": { "size": { "w": 1, "h": 1 } } }
;
const fake_png: []const u8 = "fake-png-bytes";

// IMAGE `file_type` carries the LEADING DOT. This constant used to read
// `"png"`, which is harmless here (the mock renderer / mock ImageBackend
// ignore the argument) but WRONG against a real backend and — as #832's
// review showed — it reads as a repo-wide convention it is not.
//
// The producer is labelle-assembler (#676, merged): both its atlas arm and
// its `.image` arm emit `".png"`. A consumer that reads it is a
// `LoadImageFromMemory`-style decoder, which `strcmp`s against `".png"` and returns an
// empty image for `"png"`. Audio and font `file_type` are the opposite —
// `"wav"` / `"ogg"` / `"ttf"`, no dot (see `audio_file_type` /
// `font_file_type` below), because their decoders dispatch on exactly
// those tokens.
const file_type: [:0]const u8 = ".png";

// ── Tests ──

test "shim: registerAtlasFromMemory + loadAtlasIfNeeded round-trip" {
    Mock.reset();
    engine.ImageLoader.setBackend(Mock.backend);
    defer engine.ImageLoader.clearBackend();

    var game = TestGame.init(testing.allocator);
    defer game.deinit();

    try game.registerAtlasFromMemory("bg", tiny_atlas_json, fake_png, file_type);
    try testing.expect(!game.isAtlasLoaded("bg"));

    const did_load = try game.loadAtlasIfNeeded("bg");
    try testing.expect(did_load);
    try testing.expect(game.isAtlasLoaded("bg"));
    try testing.expectEqual(@as(u32, 1), Mock.decode_calls);
    try testing.expectEqual(@as(u32, 1), Mock.upload_calls);
}

test "shim: loadAtlasFromMemory is eager — atlas loaded before it returns" {
    Mock.reset();
    engine.ImageLoader.setBackend(Mock.backend);
    defer engine.ImageLoader.clearBackend();

    var game = TestGame.init(testing.allocator);
    defer game.deinit();

    try game.loadAtlasFromMemory("eager", tiny_atlas_json, fake_png, file_type);
    // Legacy surface contract — the atlas is usable after the call
    // returns, no extra `loadAtlasIfNeeded` needed.
    try testing.expect(game.isAtlasLoaded("eager"));
    try testing.expectEqual(@as(u32, 1), Mock.upload_calls);
}

test "shim: loadAtlasIfNeeded twice is idempotent — second call is a no-op" {
    Mock.reset();
    engine.ImageLoader.setBackend(Mock.backend);
    defer engine.ImageLoader.clearBackend();

    var game = TestGame.init(testing.allocator);
    defer game.deinit();

    try game.registerAtlasFromMemory("twice", tiny_atlas_json, fake_png, file_type);
    try testing.expect(try game.loadAtlasIfNeeded("twice"));
    // Second call: atlas is already loaded → returns false without
    // touching the catalog a second time.
    try testing.expectEqual(@as(bool, false), try game.loadAtlasIfNeeded("twice"));
    try testing.expectEqual(@as(u32, 1), Mock.upload_calls);
}

test "shim: loadAtlasIfNeeded on unknown atlas returns AtlasNotFound" {
    Mock.reset();
    engine.ImageLoader.setBackend(Mock.backend);
    defer engine.ImageLoader.clearBackend();

    var game = TestGame.init(testing.allocator);
    defer game.deinit();

    try testing.expectError(error.AtlasNotFound, game.loadAtlasIfNeeded("ghost"));
}

test "shim: isAtlasLoaded is false for unregistered and pending, true after load" {
    Mock.reset();
    engine.ImageLoader.setBackend(Mock.backend);
    defer engine.ImageLoader.clearBackend();

    var game = TestGame.init(testing.allocator);
    defer game.deinit();

    try testing.expect(!game.isAtlasLoaded("never"));

    try game.registerAtlasFromMemory("pending", tiny_atlas_json, fake_png, file_type);
    try testing.expect(!game.isAtlasLoaded("pending"));

    _ = try game.loadAtlasIfNeeded("pending");
    try testing.expect(game.isAtlasLoaded("pending"));
}

// ── Catalog atlases derive texture_scale from real dims (engine#815) ──
//
// The JSON below is authored against a 64x32 sheet; the renderer reports
// the uploaded texture as 32x16 — a downscaled PNG. The eager `loadAtlas`
// path has always derived a 0.5 scale from that; the catalog bridges used
// to pass `null` dims and leave it at 1.0, sampling off the texture edge.

const downscaled_atlas_json: []const u8 =
    \\{ "frames": { "hero": { "frame": { "x": 32, "y": 16, "w": 32, "h": 16 } } },
    \\  "meta": { "size": { "w": 64, "h": 32 } } }
;

test "shim: loadAtlasIfNeeded derives texture_scale from the catalog texture's real dims" {
    Mock.reset();
    engine.ImageLoader.setBackend(Mock.backend);
    defer engine.ImageLoader.clearBackend();

    var game = TestGame.init(testing.allocator);
    defer game.deinit();
    game.renderer.texture_info = .{ .width = 32, .height = 16 };

    try game.registerAtlasFromMemory("hero", downscaled_atlas_json, fake_png, file_type);
    try testing.expect(try game.loadAtlasIfNeeded("hero"));

    // Queried with the CATALOG handle (the mock backend's first upload).
    try testing.expectEqual(@as(u32, 900), @backingInt(game.renderer.last_info_query.?));
    const found = game.findSprite("hero").?;
    try testing.expectEqual(@as(u32, 900), found.texture_id.toInt());
    try testing.expectEqual(@as(f32, 0.5), found.texture_scale_x);
    try testing.expectEqual(@as(f32, 0.5), found.texture_scale_y);
}

test "shim: loadAtlasIfNeeded keeps the 1.0 scale when the renderer cannot report dims" {
    Mock.reset();
    engine.ImageLoader.setBackend(Mock.backend);
    defer engine.ImageLoader.clearBackend();

    var game = TestGame.init(testing.allocator);
    defer game.deinit();
    // `texture_info` left null: an older gfx / an adapter that never
    // registered the handle. The previous behaviour, not a failure.

    try game.registerAtlasFromMemory("hero", downscaled_atlas_json, fake_png, file_type);
    try testing.expect(try game.loadAtlasIfNeeded("hero"));

    const found = game.findSprite("hero").?;
    try testing.expectEqual(@as(f32, 1.0), found.texture_scale_x);
    try testing.expectEqual(@as(f32, 1.0), found.texture_scale_y);
}

test "bridgeAllReadyImageAssets: a per-tick rebind derives texture_scale from real dims too" {
    Mock.reset();
    engine.ImageLoader.setBackend(Mock.backend);
    defer engine.ImageLoader.clearBackend();

    var game = TestGame.init(testing.allocator);
    defer game.deinit();
    game.renderer.texture_info = .{ .width = 32, .height = 16 };

    try game.registerAtlasFromMemory("hero", downscaled_atlas_json, fake_png, file_type);
    _ = try game.loadAtlasIfNeeded("hero");

    // Re-arm the binding the way a scene release / surface loss does
    // (engine#821) while the catalog entry stays `.ready`, and change what
    // the renderer reports, so only the per-tick bridge can produce the
    // new scale.
    game.atlas_manager.invalidateAtlasBinding("hero");
    game.renderer.texture_info = .{ .width = 16, .height = 8 };
    game.bridgeAllReadyImageAssets();

    const found = game.findSprite("hero").?;
    try testing.expectEqual(@as(u32, 900), found.texture_id.toInt());
    try testing.expectEqual(@as(f32, 0.25), found.texture_scale_x);
    try testing.expectEqual(@as(f32, 0.25), found.texture_scale_y);
}

// ── Hard-deadline harness ──
//
// Shared with `image_load_shim_test.zig` (#832/#833). The atlas test below
// used to `join()` its worker unconditionally, which meant a real
// regression HUNG CI instead of failing at its deadline — a test that
// cannot fail. `load_deadline.zig` prints the wedged call and aborts.

const deadline = @import("load_deadline.zig");

fn loadAtlasWithDeadline(game: *TestGame, name: []const u8) deadline.Outcome {
    return deadline.callWithDeadline(TestGame, "loadAtlasIfNeeded", game, name);
}

const expectDeadlineError = deadline.expectError;

test "shim: deadlock regression — decode error surfaces within 200ms, no hang" {
    // The core sync-shim invariant: without the `pump()` call inside
    // the busy-wait, `isReady` never flips and the loop spins forever.
    // A forced decode error proves the loop terminates on the error
    // path; combined with `shim: loadAtlasIfNeeded twice is idempotent`
    // above (which proves the loop terminates on the happy path), we
    // cover both exits. The deadline is ENFORCED — `loadAtlasWithDeadline`
    // aborts rather than joining a wedged worker — so a regression fails
    // CI at 200ms with a named message instead of stalling it.

    Mock.reset();
    Mock.decode_fails = true;
    engine.ImageLoader.setBackend(Mock.backend);
    defer engine.ImageLoader.clearBackend();

    var game = TestGame.init(testing.allocator);
    defer game.deinit();

    try game.registerAtlasFromMemory("dead", tiny_atlas_json, fake_png, file_type);

    // The error surfaced through the catalog's `lastError` path —
    // not a successful load, not a hang.
    try expectDeadlineError(loadAtlasWithDeadline(&game, "dead"), error.MockDecodeFailure);
    // Atlas still reports unloaded — the failure did NOT accidentally
    // flip the TextureManager's pending→loaded transition.
    try testing.expect(!game.isAtlasLoaded("dead"));
}

test "shim: a blocking atlas load while the GPU surface is lost fails fast, not deadlocks" {
    // #833 hang #2, inherited from #832's fix the moment `loadAtlasIfNeeded`
    // started going through `loadAssetIfNeededInternal`.
    //
    // `surfaceLost` clears the catalog's `gpu_alive` gate and then emits
    // `engine__surface_lost` SYNCHRONOUSLY (#820/#823), so a hook that
    // (re-)loads an atlas runs with image uploads already PARKED on the
    // result ring. The old inline loop entered the busy-wait there and
    // could never leave it: `pump` refuses to upload into a dead context,
    // so the entry reaches neither `.ready` nor `.failed`. That wedges
    // `surfaceLost` itself — and `surfaceRestored`, the only thing that
    // reopens the gate, can then never run.
    //
    // Without the fix this test does not "fail slowly", it hangs; the
    // harness is what turns that into a fast, named CI failure.
    Mock.reset();
    engine.ImageLoader.setBackend(Mock.backend);
    defer engine.ImageLoader.clearBackend();

    var game = TestGame.init(testing.allocator);
    defer game.deinit();

    try game.registerAtlasFromMemory("hud_atlas", tiny_atlas_json, fake_png, file_type);

    game.surfaceLost();
    try testing.expect(!game.assets.gpu_alive);

    try expectDeadlineError(loadAtlasWithDeadline(&game, "hud_atlas"), error.GpuSurfaceUnavailable);
    // Nothing was uploaded into the dead context, and the guard fires
    // BEFORE `acquire`, so no phantom refcount is left pinning the entry.
    try testing.expectEqual(@as(u32, 0), Mock.upload_calls);
    try testing.expectEqual(@as(u32, 0), game.assets.entries.get("hud_atlas").?.refcount);
    try testing.expect(!game.isAtlasLoaded("hud_atlas"));

    // INIT_WINDOW reopens the gate; the very same call now works.
    game.surfaceRestored();
    try testing.expect(game.assets.gpu_alive);
    try testing.expect(try game.loadAtlasIfNeeded("hud_atlas"));
    try testing.expect(game.isAtlasLoaded("hud_atlas"));
}

test "shim: an atlas whose decode was never queued errors instead of spinning forever" {
    // #833 hang #1, the issue's original subject, inherited from #832's
    // fix by the same collapse.
    //
    // `AssetCatalog.enqueueDecode` TOLERATES a full request ring: it logs,
    // leaves the entry at `.registered`, and nothing re-enqueues it — not
    // `pump`, not any other layer. `acquire` then bumps the refcount and
    // returns happily, so the old inline loop spun forever on an asset
    // that would never become ready, with no error, no log and no crash.
    //
    // The post-acquire state is what makes that deterministic, so that is
    // what this test constructs: an entry sitting at `.registered` with a
    // nonzero refcount and nothing in flight — byte for byte what a
    // ring-full `enqueueDecode` leaves behind. Reproducing it by actually
    // filling the ring would mean registering 64+ assets per worker ring
    // and stalling three worker threads mid-decode to keep them full: not
    // deterministic, and not cheaper than saying the invariant outright.
    // (`acquire` only enqueues on the 0 → 1 refcount transition, which is
    // exactly why a bumped-but-unqueued entry can never recover.)
    Mock.reset();
    engine.ImageLoader.setBackend(Mock.backend);
    defer engine.ImageLoader.clearBackend();

    var game = TestGame.init(testing.allocator);
    defer game.deinit();

    try game.registerAtlasFromMemory("unqueued", tiny_atlas_json, fake_png, file_type);

    // Reaching into `.entries` is intentional — there is no higher-level
    // API that can put an entry in the post-ring-full state.
    const entry = game.assets.entries.getPtr("unqueued").?;
    try testing.expectEqual(engine.AssetState.registered, entry.state);
    entry.refcount = 1;

    try expectDeadlineError(loadAtlasWithDeadline(&game, "unqueued"), error.AssetDecodeNotQueued);
    // Our reference was returned; the simulated holder still owns theirs,
    // and no decode was ever attempted.
    try testing.expectEqual(@as(u32, 1), game.assets.entries.get("unqueued").?.refcount);
    try testing.expectEqual(@as(u32, 0), Mock.decode_calls);
    try testing.expect(!game.isAtlasLoaded("unqueued"));

    // Hand back the simulated holder's reference so teardown is clean.
    game.assets.release("unqueued");
}

test "shim: acquire refcount is released when decode fails" {
    // Regression for missing `errdefer release` in `loadAtlasIfNeededImpl`.
    // Before the fix, a decode failure left the catalog refcount at 1
    // indefinitely: the atlas stayed "acquired" even though it would
    // never load. The test verifies the refcount is back to 0 after the
    // error so the catalog can be torn down cleanly (testing.allocator
    // catches any leak from a still-pinned entry).

    Mock.reset();
    Mock.decode_fails = true;
    engine.ImageLoader.setBackend(Mock.backend);
    defer engine.ImageLoader.clearBackend();

    var game = TestGame.init(testing.allocator);
    defer game.deinit();

    try game.registerAtlasFromMemory("err_release", tiny_atlas_json, fake_png, file_type);
    try testing.expectError(error.MockDecodeFailure, game.loadAtlasIfNeeded("err_release"));

    // After the error the catalog entry must not be pinned: refcount
    // should be back at 0. Accessing `.entries` directly is
    // intentional — there is no higher-level API for this check.
    const entry = game.assets.entries.get("err_release").?;
    try testing.expectEqual(@as(u32, 0), entry.refcount);
}

test "shim: double register through the shim is tolerated" {
    // The assembler emits `engine.AssetCatalog.register(...)` from a
    // scene's asset manifest at init time; later the same asset is
    // re-registered through the legacy `registerAtlasFromMemory` when
    // a script runs `loadAtlasIfNeeded`. The shim must not crash.

    Mock.reset();
    engine.ImageLoader.setBackend(Mock.backend);
    defer engine.ImageLoader.clearBackend();

    var game = TestGame.init(testing.allocator);
    defer game.deinit();

    // First path: manifest-style register directly on the catalog.
    try game.assets.register("shared", .image, file_type, fake_png);

    // Second path: legacy shim. Must swallow `AssetAlreadyRegistered`
    // rather than propagate it.
    try game.registerAtlasFromMemory("shared", tiny_atlas_json, fake_png, file_type);

    _ = try game.loadAtlasIfNeeded("shared");
    try testing.expect(game.isAtlasLoaded("shared"));
}

// ── Standalone in-memory texture upload (render-mesh seam, gfx#290) ──
//
// `Game.loadTextureFromMemory(file_type, data) → core.TextureId` is the
// plugin entry point (labelle-spine uploads an atlas PNG and hands the id
// to `game.drawMesh`, which takes the same `TextureId`). Unlike the atlas
// shim it does NOT go through the catalog — it forwards straight to
// `renderer.loadTextureFromMemory`.

test "texture: loadTextureFromMemory forwards to renderer and returns a TextureId" {
    var game = TestGame.init(testing.allocator);
    defer game.deinit();

    const png_bytes: []const u8 = "fake-atlas-png";
    const id = try game.loadTextureFromMemory(file_type, png_bytes);

    // The mock renderer hands back `TextureId(77)`; the wrapper returns
    // it as the engine's `TextureId`, the type `drawMesh` takes.
    try testing.expectEqual(
        MockRenderer(MockEcs.Entity).mock_tex_id,
        id.toInt(),
    );
    // Sanity: the returned handle is a valid (non-`invalid`) id.
    try testing.expect(id != .invalid);
}

// ── Audio shim (Phase 4, #447) ──
//
// `registerSoundFromMemory` / `loadSoundFromMemory` / `loadSoundIfNeeded`
// are the audio siblings of the atlas shim methods above. The mock
// backend below mirrors `Mock` for images: process-global slot, reset
// between tests, counters for decode / upload / unload.

const MockAudio = struct {
    var decode_calls: u32 = 0;
    var upload_calls: u32 = 0;
    var unload_calls: u32 = 0;
    const sentinel: engine.SoundId = .{ .index = 7, .generation = 1 };

    fn reset() void {
        decode_calls = 0;
        upload_calls = 0;
        unload_calls = 0;
    }

    fn decodeFn(_: [:0]const u8, _: []const u8, allocator: std.mem.Allocator) anyerror!engine.DecodedAudio {
        decode_calls += 1;
        // 4 frames stereo, recognisable fill so a sloppy backend gets
        // caught by `last_uploaded` assertions in the loader test.
        const samples = try allocator.alloc(i16, 8);
        @memset(samples, 0x1234);
        return .{ .samples = samples, .sample_rate = 44100, .channels = 2 };
    }

    fn uploadFn(_: engine.DecodedAudio) anyerror!engine.SoundId {
        upload_calls += 1;
        return sentinel;
    }

    fn unloadFn(_: engine.SoundId) void {
        unload_calls += 1;
    }

    const backend: engine.AudioBackend = .{
        .decode = decodeFn,
        .upload = uploadFn,
        .unload = unloadFn,
    };
};

const fake_wav: []const u8 = "fake-wav-bytes";
const audio_file_type: [:0]const u8 = "wav";

test "audio shim: registerSoundFromMemory + loadSoundIfNeeded round-trip" {
    MockAudio.reset();
    engine.AudioLoader.setBackend(MockAudio.backend);
    defer engine.AudioLoader.clearBackend();

    var game = TestGame.init(testing.allocator);
    defer game.deinit();

    try game.registerSoundFromMemory("sfx", audio_file_type, fake_wav);
    try testing.expect(!game.assets.isReady("sfx"));

    const did_load = try game.loadSoundIfNeeded("sfx");
    try testing.expect(did_load);
    try testing.expect(game.assets.isReady("sfx"));
    try testing.expectEqual(@as(u32, 1), MockAudio.decode_calls);
    try testing.expectEqual(@as(u32, 1), MockAudio.upload_calls);
}

test "audio shim: loadSoundFromMemory is eager — ready before it returns" {
    MockAudio.reset();
    engine.AudioLoader.setBackend(MockAudio.backend);
    defer engine.AudioLoader.clearBackend();

    var game = TestGame.init(testing.allocator);
    defer game.deinit();

    try game.loadSoundFromMemory("eager_sfx", audio_file_type, fake_wav);
    try testing.expect(game.assets.isReady("eager_sfx"));
}

test "audio shim: loadSoundIfNeeded twice is idempotent" {
    MockAudio.reset();
    engine.AudioLoader.setBackend(MockAudio.backend);
    defer engine.AudioLoader.clearBackend();

    var game = TestGame.init(testing.allocator);
    defer game.deinit();

    try game.registerSoundFromMemory("twice", audio_file_type, fake_wav);
    const first = try game.loadSoundIfNeeded("twice");
    const second = try game.loadSoundIfNeeded("twice");

    try testing.expect(first);
    try testing.expect(!second);
    try testing.expectEqual(@as(u32, 1), MockAudio.decode_calls);
    try testing.expectEqual(@as(u32, 1), MockAudio.upload_calls);
}

test "audio shim: double register through the shim is tolerated" {
    MockAudio.reset();
    engine.AudioLoader.setBackend(MockAudio.backend);
    defer engine.AudioLoader.clearBackend();

    var game = TestGame.init(testing.allocator);
    defer game.deinit();

    // Manifest-style direct register, then shim register — must not
    // propagate `AssetAlreadyRegistered`.
    try game.assets.register("shared_sfx", .audio, audio_file_type, fake_wav);
    try game.registerSoundFromMemory("shared_sfx", audio_file_type, fake_wav);
    _ = try game.loadSoundIfNeeded("shared_sfx");
    try testing.expect(game.assets.isReady("shared_sfx"));
}

// ── Font shim (Phase 4, #448) ──
//
// `registerFontFromMemory` / `loadFontFromMemory` / `loadFontIfNeeded`.
// The font loader is the only loader that takes decode-time params
// (`FontBakeParams`); the shim borrows a pointer that must outlive
// the catalog entry.

const MockFont = struct {
    var decode_calls: u32 = 0;
    var upload_calls: u32 = 0;
    var unload_calls: u32 = 0;
    var last_params_pixel_height: f32 = 0;
    const sentinel: engine.FontId = .{ .index = 9, .generation = 1 };

    fn reset() void {
        decode_calls = 0;
        upload_calls = 0;
        unload_calls = 0;
        last_params_pixel_height = 0;
    }

    fn decodeFn(_: [:0]const u8, _: []const u8, params: engine.FontBakeParams, allocator: std.mem.Allocator) anyerror!engine.DecodedFont {
        decode_calls += 1;
        // Capture the params the loader unmarshalled from
        // `WorkRequest.params` so tests can assert the shim's
        // pointer plumbing through `registerFont`.
        last_params_pixel_height = params.pixel_height;
        // 1×1 alpha atlas, single ASCII space glyph — minimum viable
        // payload that exercises the full slice-ownership contract.
        const bitmap = try allocator.alloc(u8, 1);
        bitmap[0] = 0xFF;
        const glyphs = try allocator.alloc(engine.Glyph, 1);
        glyphs[0] = .{ .u0 = 0, .v0 = 0, .u1 = 1, .v1 = 1, .xoff = 0, .yoff = 0, .advance = 8 };
        const idx = try allocator.alloc(engine.CodepointEntry, 1);
        idx[0] = .{ .codepoint = 0x20, .glyph_index = 0 };
        const kern = try allocator.alloc(engine.KernPair, 0);
        return .{
            .bitmap = bitmap,
            .width = 1,
            .height = 1,
            .glyphs = glyphs,
            .codepoint_index = idx,
            .ascent = 12,
            .descent = -4,
            .line_gap = 0,
            .line_height = 16,
            .kerning = kern,
        };
    }

    fn uploadFn(_: engine.DecodedFont) anyerror!engine.FontId {
        upload_calls += 1;
        return sentinel;
    }

    fn unloadFn(_: engine.FontId) void {
        unload_calls += 1;
    }

    const backend: engine.FontBackend = .{
        .decode = decodeFn,
        .upload = uploadFn,
        .unload = unloadFn,
    };
};

const fake_ttf: []const u8 = "fake-ttf-bytes";
const font_file_type: [:0]const u8 = "ttf";

test "font shim: registerFontFromMemory + loadFontIfNeeded round-trip" {
    MockFont.reset();
    engine.FontLoader.setBackend(MockFont.backend);
    defer engine.FontLoader.clearBackend();

    var game = TestGame.init(testing.allocator);
    defer game.deinit();

    const params: engine.FontBakeParams = .{ .pixel_height = 24 };
    try game.registerFontFromMemory("ui", font_file_type, fake_ttf, &params);
    try testing.expect(!game.assets.isReady("ui"));

    const did_load = try game.loadFontIfNeeded("ui");
    try testing.expect(did_load);
    try testing.expect(game.assets.isReady("ui"));
    try testing.expectEqual(@as(u32, 1), MockFont.decode_calls);
    try testing.expectEqual(@as(u32, 1), MockFont.upload_calls);
    // The shim must have routed `params` through `WorkRequest.params`
    // so the loader's `@ptrCast(@alignCast(...))` casts back to the
    // exact value we passed in.
    try testing.expectEqual(@as(f32, 24), MockFont.last_params_pixel_height);
}

test "font shim: loadFontFromMemory is eager — ready before it returns" {
    MockFont.reset();
    engine.FontLoader.setBackend(MockFont.backend);
    defer engine.FontLoader.clearBackend();

    var game = TestGame.init(testing.allocator);
    defer game.deinit();

    const params: engine.FontBakeParams = .{ .pixel_height = 16 };
    try game.loadFontFromMemory("eager_font", font_file_type, fake_ttf, &params);
    try testing.expect(game.assets.isReady("eager_font"));
}

test "font shim: distinct registrations with different params produce distinct entries" {
    MockFont.reset();
    engine.FontLoader.setBackend(MockFont.backend);
    defer engine.FontLoader.clearBackend();

    var game = TestGame.init(testing.allocator);
    defer game.deinit();

    const small: engine.FontBakeParams = .{ .pixel_height = 12 };
    const large: engine.FontBakeParams = .{ .pixel_height = 48 };
    try game.registerFontFromMemory("font_small", font_file_type, fake_ttf, &small);
    try game.registerFontFromMemory("font_large", font_file_type, fake_ttf, &large);

    _ = try game.loadFontIfNeeded("font_small");
    _ = try game.loadFontIfNeeded("font_large");

    try testing.expect(game.assets.isReady("font_small"));
    try testing.expect(game.assets.isReady("font_large"));
    try testing.expectEqual(@as(u32, 2), MockFont.decode_calls);
    try testing.expectEqual(@as(u32, 2), MockFont.upload_calls);
}

// ── #328 phase 4: game.nativeTextureId ────────────────────────────────
//
// The seam exists so a game script stops doing
// `game.renderer.getTextureInfo(...).backend_texture.id` — reaching around
// the engine boundary, legal only because Zig has no per-field privacy. A
// downstream UI kit did exactly that once gfx began minting its own keys
// (labelle-gfx#326).
//
// Driven through a real `Game`, NOT a bare mock: an accessor tested only
// against its own test double proves nothing about what the engine compiles.

test "game.nativeTextureId forwards to the renderer's seam" {
    var game = TestGame.init(testing.allocator);
    defer game.deinit();

    // A BARE u32 — the engine's public texture handle, what
    // `game.loadTextureFromMemory` and `AssetTexture` actually hand a caller.
    // Passing the renderer's own `TextureId` here would test a path no
    // engine-facing caller takes (both review bots caught that on #814).
    const Renderer = MockRenderer(MockEcs.Entity);
    const engine_handle: u32 = 1 << 31;
    const backend_id = game.nativeTextureId(engine_handle).?;

    try testing.expectEqual(@as(u32, Renderer.mock_backend_id), backend_id.toInt());

    // Engine handle and backend id are different numbers AND different types.
    try testing.expect(backend_id.toInt() != engine_handle);
    try testing.expect(@TypeOf(backend_id) != @TypeOf(engine_handle));

    // And an already-typed handle still works, so both spellings are accepted.
    // Typed as core's `TextureId` — what the real gfx seam takes.
    const typed: core.TextureId = @fromBackingInt(@intCast(1 << 31));
    try testing.expectEqual(backend_id.toInt(), game.nativeTextureId(typed).?.toInt());
}

// ── #817: game.unloadTexture ──────────────────────────────────────────
//
// The release half of the texture seam. A game could acquire a texture
// through `game.loadTextureFromMemory` but could only release it via
// `game.renderer.unloadTexture(@enumFromInt(handle))` — reaching past the
// engine boundary, legal only because Zig has no per-field privacy.
//
// Same testing rules as the phase-4 seam above, for the same reason: driven
// through a real `Game` against a mock shaped like the real `GfxRenderer`
// (no `TextureId` decl of its own, methods take core's), and the mock
// RECORDS the call so these assert forwarding rather than compilation.

test "game.unloadTexture forwards a bare u32 handle to the renderer" {
    var game = TestGame.init(testing.allocator);
    defer game.deinit();

    try testing.expectEqual(@as(u32, 0), game.renderer.unload_calls);

    // A BARE u32 — the engine's public texture handle, exactly what
    // `game.loadTextureFromMemory` hands a caller. This is the spelling that
    // matters and the one a convenient mock most easily gets wrong (#816).
    const engine_handle: u32 = 1 << 31;
    game.unloadTexture(engine_handle);

    try testing.expectEqual(@as(u32, 1), game.renderer.unload_calls);
    // Forwarded, not merely counted: the renderer saw THIS handle, widened
    // into core's `TextureId` rather than reinterpreted or truncated.
    try testing.expectEqual(engine_handle, @backingInt(game.renderer.last_unloaded.?));
}

test "game.unloadTexture accepts an already-typed handle too" {
    var game = TestGame.init(testing.allocator);
    defer game.deinit();

    const typed: core.TextureId = @fromBackingInt(@intCast(4242));
    game.unloadTexture(typed);

    try testing.expectEqual(@as(u32, 1), game.renderer.unload_calls);
    try testing.expectEqual(typed, game.renderer.last_unloaded.?);
}

test "game.unloadTexture round-trips the handle loadTextureFromMemory returned" {
    // The acquire/release pair the seam exists for, end to end through the
    // public API only — `game.renderer` appears nowhere but the assertions.
    var game = TestGame.init(testing.allocator);
    defer game.deinit();

    const handle = try game.loadTextureFromMemory("png", fake_png);
    try testing.expectEqual(@as(u32, MockRenderer(MockEcs.Entity).mock_tex_id), handle.toInt());
    try testing.expectEqual(@TypeOf(handle), core.TextureId);

    game.unloadTexture(handle);

    try testing.expectEqual(@as(u32, 1), game.renderer.unload_calls);
    try testing.expectEqual(handle, game.renderer.last_unloaded.?);
}

test "game.unloadTexture is a silent no-op on a renderer without the seam" {
    // The graceful degrade: `Game` surfaces `unloadTexture` unconditionally,
    // and the mixin's `@hasDecl` gate — not a `@compileError` — decides. A
    // renderer that predates the seam must still compile and simply do
    // nothing, which is why the re-export in `game.zig` is unguarded.
    const NoUnload = struct {
        const Self = @This();
        pub const Sprite = MockRenderer(MockEcs.Entity).Sprite;
        pub const Shape = MockRenderer(MockEcs.Entity).Shape;
        pub fn init(_: std.mem.Allocator) Self {
            return .{};
        }
        pub fn deinit(_: *Self) void {}
        pub fn trackEntity(_: *Self, _: MockEcs.Entity, _: core.VisualType) void {}
        pub fn untrackEntity(_: *Self, _: MockEcs.Entity) void {}
        pub fn markPositionDirty(_: *Self, _: MockEcs.Entity) void {}
        pub fn markPositionDirtyWithChildren(_: *Self, comptime _: type, _: anytype, _: MockEcs.Entity) void {}
        pub fn updateHierarchyFlag(_: *Self, _: MockEcs.Entity, _: bool) void {}
        pub fn markVisualDirty(_: *Self, _: MockEcs.Entity) void {}
        pub fn sync(_: *Self, comptime _: type, _: anytype) void {}
        pub fn render(_: *Self) void {}
        pub fn setScreenHeight(_: *Self, _: f32) void {}
        pub fn clear(_: *Self) void {}
        pub fn renderGizmoDraws(_: *Self, _: []const core.GizmoDraw) void {}
        pub fn hasEntity(_: *const Self, _: MockEcs.Entity) bool {
            return false;
        }
    };
    const NoUnloadGame = engine.GameConfig(
        NoUnload,
        MockEcs,
        engine.input_mod.StubInput,
        engine.audio_mod.StubAudio,
        engine.StubVideo,
        engine.gui_mod.StubGui,
        void,
        core.StubLogSink,
        EmptyComponents,
        &.{},
        void,
    );

    var game = NoUnloadGame.init(testing.allocator);
    defer game.deinit();

    // Compiles and returns; no `@compileError`, no crash.
    game.unloadTexture(@as(u32, 7));
}

// ── normalizeHandle (#818 review) ─────────────────────────────────────
//
// A renderer seam may take an ENUM handle (labelle-gfx's `TextureId`) or a
// plain INTEGER — the tilemap renderers in `test/tilemap_test.zig` declare
// `unloadTexture(id: u32)`. A caller may hold either the engine's public
// `u32` or an already-typed handle. All four combinations must work.
//
// The first version assumed the target was always an enum and called
// `@enumFromInt` unconditionally, which does not compile against an
// integer-handle renderer.

test "normalizeHandle: int caller -> enum target" {
    const E = enum(u32) { invalid = 0, _ };
    const out = engine.normalizeTextureHandle(E, @as(u32, 4242));
    try testing.expectEqual(@as(u32, 4242), @backingInt(out));
    try testing.expectEqual(E, @TypeOf(out));
}

test "normalizeHandle: enum caller -> enum target passes through" {
    const E = enum(u32) { invalid = 0, _ };
    const in: E = @fromBackingInt(@intCast(1 << 31));
    const out = engine.normalizeTextureHandle(E, in);
    try testing.expectEqual(@as(u32, 1 << 31), @backingInt(out));
}

test "normalizeHandle: int caller -> INT target (the case that would not compile)" {
    const out = engine.normalizeTextureHandle(u32, @as(u32, 4242));
    try testing.expectEqual(@as(u32, 4242), out);
    try testing.expectEqual(u32, @TypeOf(out));
}

test "normalizeHandle: enum caller -> INT target" {
    const E = enum(u32) { invalid = 0, _ };
    const in: E = @fromBackingInt(@intCast(77));
    const out = engine.normalizeTextureHandle(u32, in);
    try testing.expectEqual(@as(u32, 77), out);
}

// labelle-gfx#326: the enum -> enum branch exists only for a `TextureId`
// from ANOTHER instance of labelle-core (a generated build that does not
// unify core). A `BackendTextureId` is a different id space; passing one
// where a `TextureId` is expected must not compile, on any call site.
// Zig has no in-test compile-error check, so the rule itself is tested
// through the predicate `normalizeTextureHandle` enforces at comptime.

const OtherCore = struct {
    pub const TextureId = enum(u32) { invalid = 0, _ };
    pub const BackendTextureId = enum(u32) { none = 0, _ };
};

test "normalizeHandle: TextureId from another core instance converts (#326)" {
    const in: OtherCore.TextureId = @fromBackingInt(1234);
    const out = engine.normalizeTextureHandle(core.TextureId, in);
    try testing.expectEqual(core.TextureId, @TypeOf(out));
    try testing.expectEqual(@as(u32, 1234), out.toInt());
    try testing.expect(engine.textureHandleConversionAllowed(core.TextureId, OtherCore.TextureId));
    try testing.expect(engine.textureHandleConversionAllowed(OtherCore.TextureId, core.TextureId));
}

test "normalizeHandle: BackendTextureId is refused as a TextureId (#326)" {
    // Both directions, both core instances, and into an integer seam.
    try testing.expect(!engine.textureHandleConversionAllowed(core.TextureId, core.BackendTextureId));
    try testing.expect(!engine.textureHandleConversionAllowed(core.BackendTextureId, core.TextureId));
    try testing.expect(!engine.textureHandleConversionAllowed(core.TextureId, OtherCore.BackendTextureId));
    try testing.expect(!engine.textureHandleConversionAllowed(OtherCore.TextureId, core.BackendTextureId));
    try testing.expect(!engine.textureHandleConversionAllowed(u32, core.BackendTextureId));
    try testing.expect(!engine.textureHandleConversionAllowed(core.BackendTextureId, u32));
    try testing.expect(!engine.textureHandleConversionAllowed(core.BackendTextureId, comptime_int));
    // An unrelated enum is not a TextureId either.
    const Other = enum(u32) { a = 0, _ };
    try testing.expect(!engine.textureHandleConversionAllowed(core.TextureId, Other));
}

test "normalizeHandle: the legitimate conversions stay allowed (#326)" {
    try testing.expect(engine.textureHandleConversionAllowed(core.TextureId, core.TextureId));
    try testing.expect(engine.textureHandleConversionAllowed(core.BackendTextureId, core.BackendTextureId));
    try testing.expect(engine.textureHandleConversionAllowed(core.TextureId, u32));
    try testing.expect(engine.textureHandleConversionAllowed(u32, core.TextureId));
    try testing.expect(engine.textureHandleConversionAllowed(core.TextureId, comptime_int));
}

test "TextureSeamParam: a concrete seam keeps its type, an anytype seam gets TextureId" {
    const R = struct {
        fn concreteInt(_: *@This(), id: u32) void {
            _ = id;
        }
        fn concreteTyped(_: *@This(), id: core.TextureId) void {
            _ = id;
        }
        fn generic(_: *@This(), id: anytype) void {
            _ = id;
        }
    };
    try testing.expectEqual(u32, engine.TextureSeamParam(R.concreteInt));
    try testing.expectEqual(core.TextureId, engine.TextureSeamParam(R.concreteTyped));
    try testing.expectEqual(core.TextureId, engine.TextureSeamParam(R.generic));
}
