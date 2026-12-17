//! Built-in `Camera` component (camera prefabs, #714; camera-bound layers,
//! #723/#724): seed-on-load, the JSON patch API (`applyCameraComponentJson`),
//! the default-camera insertion (#564), save/load round-trips, tagged
//! multi-camera seeding and the old non-tagged manager fallback.

const std = @import("std");
const testing = std.testing;
const engine = @import("engine");
const core = @import("labelle-core");

/// Asserts that a `Camera` JSON patch is rejected (parse or validation
/// failure). Callers then check the entity was left untouched.
fn expectRejected(game: anytype, ent: anytype, source: []const u8) !void {
    if (game.applyCameraComponentJson(ent, source)) |_| {
        return error.TestUnexpectedSuccess;
    } else |_| {}
}

// ── Camera-capable test game (#714) ─────────────────────────────────
//
// A camera-CAPABLE game: a stub renderer that additionally exposes the
// camera seam (`CameraType` with setPosition/setZoom/getViewport +
// getCamera), configured with a MockEcs so it can hold `Camera` entities.
// This is the shape the seed / JSON-patch paths need — the default `engine.Game` (StubRender) has no camera and
// folds them all away at comptime.

const EmptyComponents = struct {
    pub fn has(comptime _: []const u8) bool {
        return false;
    }
    pub fn getType(comptime _: []const u8) type {
        return void;
    }
    pub fn names() []const []const u8 {
        return &.{};
    }
};

/// Camera stand-in exposing the full seam the camera-prefabs paths touch:
/// setPosition/setZoom (the `hasSettableCamera` gate) + getViewport. `getViewport` returns the world rect centered on the camera,
/// sized by an 800×600 design surface over `zoom` — the same math gfx's
/// `CameraWith.getViewport` uses.
const CamCamera = struct {
    x: f32 = 0,
    y: f32 = 0,
    zoom: f32 = 1,
    // Split-screen rect, mirroring gfx `CameraWith.screen_viewport`.
    screen_viewport: ?struct { x: i32, y: i32, width: i32, height: i32 } = null,
    // Inline tag buffer, mirroring gfx `CameraWith.tag_buf` (#723/#724).
    tag_buf: [16:0]u8 = @splat(0),
    tag_len: u8 = 0,

    const ViewRect = struct { x: f32, y: f32, width: f32, height: f32 };

    pub fn setPosition(self: *CamCamera, x: f32, y: f32) void {
        self.x = x;
        self.y = y;
    }
    pub fn setZoom(self: *CamCamera, level: f32) void {
        self.zoom = level;
    }
    pub fn getViewport(self: *const CamCamera) ViewRect {
        const w = 800.0 / self.zoom;
        const h = 600.0 / self.zoom;
        return .{ .x = self.x - w / 2.0, .y = self.y - h / 2.0, .width = w, .height = h };
    }
    pub fn setTag(self: *CamCamera, s: []const u8) void {
        const n = @min(s.len, 15);
        @memcpy(self.tag_buf[0..n], s[0..n]);
        self.tag_buf[n] = 0;
        self.tag_len = @intCast(n);
    }
    pub fn clearTag(self: *CamCamera) void {
        self.tag_len = 0;
        self.tag_buf[0] = 0;
    }
    pub fn hasTag(self: *const CamCamera, s: []const u8) bool {
        return std.mem.eql(u8, self.tag_buf[0..self.tag_len], s);
    }
};

/// 4-slot camera manager mirroring gfx `CameraManagerWith`'s tag API
/// (camera-bound layers #723/#724): the exact seam the engine seed drives.
const CamCameraManager = struct {
    cameras: [4]CamCamera = .{ .{}, .{}, .{}, .{} },
    active_mask: u4 = 0b0001,
    selected: u2 = 0,

    pub fn getCamera(self: *CamCameraManager, index: u2) *CamCamera {
        return &self.cameras[index];
    }
    pub fn isActive(self: *const CamCameraManager, index: u2) bool {
        return (self.active_mask & (@as(u4, 1) << index)) != 0;
    }
    pub fn setActive(self: *CamCameraManager, index: u2, active: bool) void {
        if (active) {
            self.active_mask |= (@as(u4, 1) << index);
        } else {
            self.active_mask &= ~(@as(u4, 1) << index);
        }
    }
    pub fn setTag(self: *CamCameraManager, index: u2, s: []const u8) void {
        self.cameras[index].setTag(s);
    }
    pub fn findByTag(self: *CamCameraManager, s: []const u8) ?*CamCamera {
        var i: u3 = 0;
        while (i < 4) : (i += 1) {
            const idx: u2 = @intCast(i);
            if (self.isActive(idx) and self.cameras[idx].hasTag(s)) return &self.cameras[idx];
        }
        return null;
    }
    pub fn resetSecondary(self: *CamCameraManager) void {
        var i: u3 = 1;
        while (i < 4) : (i += 1) {
            const idx: u2 = @intCast(i);
            self.setActive(idx, false);
            self.cameras[idx].clearTag();
        }
    }
};

/// Stub renderer mirroring `core.StubRender`'s no-op surface plus the camera
/// seam (as `GfxRendererWith` exposes it: `CameraType`/`CameraManagerType` +
/// `getCamera`/`getCameraManager`).
fn CamRender(comptime Entity: type) type {
    return CamRenderWith(Entity, void);
}

/// `CamRender` with a render-layer enum (`Layer`), so the seed can check
/// camera tags against the layers' `.camera` bindings (#964). `void` keeps
/// the vocabulary check off, as on a layer-less renderer.
fn CamRenderWith(comptime Entity: type, comptime LayerT: type) type {
    return struct {
        const Self = @This();

        pub const Layer = LayerT;

        pub const Sprite = struct {
            sprite_name: []const u8 = "",
            visible: bool = true,
            z_index: i16 = 0,
            layer: enum { default } = .default,
        };
        pub const Shape = struct {
            shape: union(enum) {
                rectangle: struct { width: f32 = 10, height: f32 = 10 },
                circle: struct { radius: f32 = 10 },
            } = .{ .rectangle = .{} },
            color: struct { r: u8 = 255, g: u8 = 255, b: u8 = 255, a: u8 = 255 } = .{},
            visible: bool = true,
            z_index: i16 = 0,
            layer: enum { default } = .default,
        };
        pub const Text = struct {
            text: [:0]const u8 = "",
            visible: bool = true,
            z_index: i16 = 0,
        };
        pub const Icon = struct {
            name: []const u8 = "",
            visible: bool = true,
        };

        pub const CameraType = CamCamera;
        pub const CameraManagerType = CamCameraManager;

        mgr: CamCameraManager = .{},
        tracked_count: usize = 0,
        render_count: usize = 0,

        pub fn init(_: std.mem.Allocator) Self {
            return .{};
        }
        pub fn deinit(_: *Self) void {}
        pub fn trackEntity(self: *Self, _: Entity, _: core.render.VisualType) void {
            self.tracked_count += 1;
        }
        pub fn untrackEntity(self: *Self, _: Entity) void {
            if (self.tracked_count > 0) self.tracked_count -= 1;
        }
        pub fn markPositionDirty(_: *Self, _: Entity) void {}
        pub fn markPositionDirtyWithChildren(_: *Self, comptime _: type, _: anytype, _: Entity) void {}
        pub fn updateHierarchyFlag(_: *Self, _: Entity, _: bool) void {}
        pub fn markVisualDirty(_: *Self, _: Entity) void {}
        pub fn sync(_: *Self, comptime _: type, _: anytype) void {}
        pub fn render(self: *Self) void {
            self.render_count += 1;
        }
        pub fn setScreenHeight(_: *Self, _: f32) void {}
        pub fn clear(self: *Self) void {
            self.tracked_count = 0;
        }
        pub fn renderGizmoDraws(_: *Self, _: []const core.gizmos.GizmoDraw) void {}
        pub fn hasEntity(_: *const Self, _: Entity) bool {
            return false;
        }
        pub fn getCamera(self: *Self) *CamCamera {
            // The selected (primary) camera — slot 0 in single-camera mode,
            // matching gfx `GfxRenderer.getCamera`.
            return &self.mgr.cameras[self.mgr.selected];
        }
        pub fn getCameraManager(self: *Self) *CameraManagerType {
            return &self.mgr;
        }
    };
}

const CamMockEcs = core.MockEcsBackend(u32);
const CameraTestGame = engine.GameConfig(
    CamRender(CamMockEcs.Entity),
    CamMockEcs,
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

/// Layers whose `.camera` bindings make the tag vocabulary checkable: the
/// world stack (implicit `"main"`) and a layer bound to `sky_parallax`.
const BoundLayer = enum {
    world,
    sky,

    pub fn config(self: BoundLayer) struct { space: enum { world, screen }, camera: ?[]const u8 } {
        return switch (self) {
            .world => .{ .space = .world, .camera = null },
            .sky => .{ .space = .world, .camera = "sky_parallax" },
        };
    }
};

const BoundLayerGame = engine.GameConfig(
    CamRenderWith(CamMockEcs.Entity, BoundLayer),
    CamMockEcs,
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

test "camera seed: out-of-vocabulary tags claim no slot ahead of a layer-bound camera (#964)" {
    var game = BoundLayerGame.init(testing.allocator);
    defer game.deinit();

    // Three stray tags first (no layer binds them), then the one camera a
    // layer is bound to. Before #964 the strays took slots 1–3.
    for ([_][]const u8{ "typo_a", "typo_b", "typo_c", "sky_parallax" }) |tag| {
        const ent = game.createEntity();
        game.setPosition(ent, .{ .x = 0, .y = 0 });
        var cam = engine.Camera{};
        cam.setTagSlice(tag);
        game.addComponent(ent, cam);
    }
    game.seedCameraFromComponent();

    const mgr = game.getCameraManager();
    try testing.expect(mgr.findByTag("sky_parallax") != null);
    for ([_][]const u8{ "typo_a", "typo_b", "typo_c" }) |tag| {
        try testing.expect(mgr.findByTag(tag) == null);
    }
    var active: usize = 0;
    for (1..4) |i| {
        if (mgr.isActive(@intCast(i))) active += 1;
    }
    try testing.expectEqual(@as(usize, 1), active);
}

/// A project that registers its OWN `Camera` in its ComponentRegistry — the
/// engine built-in Camera feature must DEFER to it (finding #1).
const ProjectCamera = struct { zoom: f32 = 1.0, mode: u8 = 0 };
const RegisteredCameraComponents = engine.ComponentRegistry(.{ .Camera = ProjectCamera });
const RegisteredCameraGame = engine.GameConfig(
    CamRender(CamMockEcs.Entity),
    CamMockEcs,
    engine.input_mod.StubInput,
    engine.audio_mod.StubAudio,
    engine.StubVideo,
    engine.gui_mod.StubGui,
    void,
    core.StubLogSink,
    RegisteredCameraComponents,
    &.{},
    void,
);

/// A renderer with a SETTABLE camera but an OLD, non-tagged `CameraManagerType`
/// (no `resetSecondary`/`setTag`/`setActive`/`findByTag`) — the pre-gfx-1.26
/// shape. The seeder must compile against it and fall back to the single-camera
/// path (never referencing the missing tagged-manager methods). Mirrors
/// `CamRender`'s no-op surface but swaps the manager.
const OldCamManager = struct {}; // deliberately NO tag methods
fn OldCamRender(comptime Entity: type) type {
    return struct {
        const Self = @This();

        pub const Sprite = struct {
            sprite_name: []const u8 = "",
            visible: bool = true,
            z_index: i16 = 0,
            layer: enum { default } = .default,
        };
        pub const Shape = struct {
            shape: union(enum) {
                rectangle: struct { width: f32 = 10, height: f32 = 10 },
                circle: struct { radius: f32 = 10 },
            } = .{ .rectangle = .{} },
            color: struct { r: u8 = 255, g: u8 = 255, b: u8 = 255, a: u8 = 255 } = .{},
            visible: bool = true,
            z_index: i16 = 0,
            layer: enum { default } = .default,
        };
        pub const Text = struct {
            text: [:0]const u8 = "",
            visible: bool = true,
            z_index: i16 = 0,
        };
        pub const Icon = struct {
            name: []const u8 = "",
            visible: bool = true,
        };

        pub const CameraType = CamCamera;
        pub const CameraManagerType = OldCamManager;

        camera: CamCamera = .{},
        manager: OldCamManager = .{},
        tracked_count: usize = 0,
        render_count: usize = 0,

        pub fn init(_: std.mem.Allocator) Self {
            return .{};
        }
        pub fn deinit(_: *Self) void {}
        pub fn trackEntity(self: *Self, _: Entity, _: core.render.VisualType) void {
            self.tracked_count += 1;
        }
        pub fn untrackEntity(self: *Self, _: Entity) void {
            if (self.tracked_count > 0) self.tracked_count -= 1;
        }
        pub fn markPositionDirty(_: *Self, _: Entity) void {}
        pub fn markPositionDirtyWithChildren(_: *Self, comptime _: type, _: anytype, _: Entity) void {}
        pub fn updateHierarchyFlag(_: *Self, _: Entity, _: bool) void {}
        pub fn markVisualDirty(_: *Self, _: Entity) void {}
        pub fn sync(_: *Self, comptime _: type, _: anytype) void {}
        pub fn render(self: *Self) void {
            self.render_count += 1;
        }
        pub fn setScreenHeight(_: *Self, _: f32) void {}
        pub fn clear(self: *Self) void {
            self.tracked_count = 0;
        }
        pub fn renderGizmoDraws(_: *Self, _: []const core.gizmos.GizmoDraw) void {}
        pub fn hasEntity(_: *const Self, _: Entity) bool {
            return false;
        }
        pub fn getCamera(self: *Self) *CamCamera {
            return &self.camera;
        }
        pub fn getCameraManager(self: *Self) *OldCamManager {
            return &self.manager;
        }
    };
}

const OldManagerGame = engine.GameConfig(
    OldCamRender(CamMockEcs.Entity),
    CamMockEcs,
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

/// Read a JSON number as f64 regardless of whether it serialized as an
/// integer (`{d}` on a whole f32 drops the fraction, e.g. `400`) or a float
/// (`533.333…`).
fn jsonNum(v: std.json.Value) f64 {
    return switch (v) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        else => unreachable,
    };
}

test "camera seed: reads the WORLD position of the (parented) camera entity, not the raw local" {
    var game = CameraTestGame.init(testing.allocator);
    defer game.deinit();

    const rig = game.createEntity();
    game.setPosition(rig, .{ .x = 100, .y = 200 });
    const cam_ent = game.createEntity();
    game.setPosition(cam_ent, .{ .x = 10, .y = 20 }); // local to rig
    game.setParent(cam_ent, rig, .{});
    game.addComponent(cam_ent, engine.Camera{ .zoom = 2.0 });

    // FLAG A: the seed reads getWorldPosition (100+10, 200+20), matching the
    // world-space APIs (`getWorldPosition`) — NOT the raw local Position.
    game.seedCameraFromComponent();
    const cam = game.getCamera();
    try testing.expectEqual(@as(f32, 110), cam.x);
    try testing.expectEqual(@as(f32, 220), cam.y);
    try testing.expectEqual(@as(f32, 2.0), cam.zoom);
}

test "camera seed-on-load: setScene seeds the camera from a scene-loaded Camera entity" {
    var game = CameraTestGame.init(testing.allocator);
    defer game.deinit();

    const loader = struct {
        fn load(g: *CameraTestGame) anyerror!void {
            const e = g.createEntity();
            g.setPosition(e, .{ .x = 640, .y = 360 });
            g.addComponent(e, engine.Camera{ .zoom = 2.5 });
            g.trackSceneEntity(e);
        }
    }.load;
    game.registerSceneSimple("cam_scene", loader);
    try game.setScene("cam_scene");

    // setScene ran seedCameraFromComponent after the loader instantiated
    // the entities — the authored camera is live without a manual call.
    try testing.expectEqual(@as(f32, 640), game.getCamera().x);
    try testing.expectEqual(@as(f32, 360), game.getCamera().y);
    try testing.expectEqual(@as(f32, 2.5), game.getCamera().zoom);
}

test "scene loader: a scene-authored \"Camera\" component attaches as the built-in and seeds" {
    var game = CameraTestGame.init(testing.allocator);
    defer game.deinit();

    const Bridge = engine.JsoncSceneBridge(CameraTestGame, EmptyComponents);
    try Bridge.loadSceneFromSource(&game,
        \\{ "children": [
        \\   { "components": { "Position": { "x": 512, "y": 384 }, "Camera": { "zoom": 3.0 } } }
        \\ ] }
    , "prefabs");

    // component_apply's built-in "Camera" branch attached the POD (rather
    // than warning it as an unknown component).
    var found: ?*engine.Camera = null;
    var v = game.ecs_backend.view(.{ core.Position, engine.Camera }, .{});
    defer v.deinit();
    while (v.next()) |e| found = game.getComponent(e, engine.Camera);
    try testing.expect(found != null);
    try testing.expectEqual(@as(f32, 3.0), found.?.zoom);

    // …and the built-in seed applies its world position + zoom.
    game.seedCameraFromComponent();
    try testing.expectEqual(@as(f32, 512), game.getCamera().x);
    try testing.expectEqual(@as(f32, 3.0), game.getCamera().zoom);
}

test "applyCameraComponentJson: MERGES (a prior viewport survives a zoom-only patch), reseeds, and guards" {
    var game = CameraTestGame.init(testing.allocator);
    defer game.deinit();

    const cam_ent = game.createEntity();
    game.setPosition(cam_ent, .{ .x = 400, .y = 300 });
    game.addComponent(cam_ent, engine.Camera{
        .zoom = 1.0,
        .viewport = .{ .x = 1, .y = 2, .width = 3, .height = 4 },
    });

    // Patch ONLY zoom, from a transient buffer (the caller may free it
    // immediately after the call).
    const patch = try testing.allocator.dupe(u8, "{\"zoom\":2.0}");
    try game.applyCameraComponentJson(cam_ent, patch);
    testing.allocator.free(patch);

    // MERGE (FLAG C): zoom updated, the prior viewport SURVIVED — the patch
    // did not whole-replace the component.
    const comp = game.getComponent(cam_ent, engine.Camera).?;
    try testing.expectEqual(@as(f32, 2.0), comp.zoom);
    try testing.expect(comp.viewport != null);
    try testing.expectEqual(@as(i32, 3), comp.viewport.?.width);
    try testing.expectEqual(@as(i32, 4), comp.viewport.?.height);

    // Re-seed on success → the live camera reflects the patched zoom.
    try testing.expectEqual(@as(f32, 2.0), game.getCamera().zoom);

    // Parse failure → error, entity untouched (parse precedes any mutation).
    try expectRejected(&game, cam_ent, "{\"zoom\":");
    try testing.expectEqual(@as(f32, 2.0), game.getComponent(cam_ent, engine.Camera).?.zoom);

    // A subsequent viewport-only patch also merges: zoom (2.0) survives.
    const vp_patch = try testing.allocator.dupe(u8, "{\"viewport\":{\"width\":99}}");
    try game.applyCameraComponentJson(cam_ent, vp_patch);
    testing.allocator.free(vp_patch);
    const comp2 = game.getComponent(cam_ent, engine.Camera).?;
    try testing.expectEqual(@as(f32, 2.0), comp2.zoom); // untouched by a viewport patch
    try testing.expectEqual(@as(i32, 99), comp2.viewport.?.width);
    try testing.expectEqual(@as(i32, 2), comp2.viewport.?.y); // prior sub-field survives

    // Out-of-range viewport int → error (bounds-checked i32 narrowing, NOT a
    // raw @intCast panic — gemini HIGH on #719); entity untouched.
    // 3_000_000_000 parses as i64 but exceeds i32 max.
    const oor = try testing.allocator.dupe(u8, "{\"viewport\":{\"width\":3000000000}}");
    try expectRejected(&game, cam_ent, oor);
    testing.allocator.free(oor);
    try testing.expectEqual(@as(i32, 99), game.getComponent(cam_ent, engine.Camera).?.viewport.?.width); // unchanged by the rejected patch

    // An explicit `{"viewport":null}` CLEARS the viewport back to fullscreen —
    // distinct from an ABSENT key, which leaves it alone (finding #4).
    const null_patch = try testing.allocator.dupe(u8, "{\"viewport\":null}");
    try game.applyCameraComponentJson(cam_ent, null_patch);
    testing.allocator.free(null_patch);
    const comp3 = game.getComponent(cam_ent, engine.Camera).?;
    try testing.expect(comp3.viewport == null);
    try testing.expectEqual(@as(f32, 2.0), comp3.zoom); // an absent zoom key leaves zoom alone

    // A present-but-wrong-TYPE `zoom` (`"2"` string) → error, not a silent skip
    // that would author a default zoom (codex on #719); entity untouched.
    try expectRejected(&game, cam_ent, "{\"zoom\":\"2\"}");
    try testing.expectEqual(@as(f32, 2.0), game.getComponent(cam_ent, engine.Camera).?.zoom);

    // Trailing junk after a valid object (`{...}garbage`) → error (parse must
    // reach EOF), not a partial-parse success (codex on #719).
    try expectRejected(&game, cam_ent, "{\"zoom\":5}garbage");
    try testing.expectEqual(@as(f32, 2.0), game.getComponent(cam_ent, engine.Camera).?.zoom);
}

test "camera built-in DEFERS to a project's own registered Camera (finding #1)" {
    // The comptime gate flips off exactly when a project registers "Camera".
    try testing.expect(CameraTestGame.camera_is_builtin);
    try testing.expect(!RegisteredCameraGame.camera_is_builtin);

    var game = RegisteredCameraGame.init(testing.allocator);
    defer game.deinit();
    const e = game.createEntity();
    game.setPosition(e, .{ .x = 0, .y = 0 });

    // Seeding defers to the project's own component: nothing built-in is
    // attached, and the built-in Camera component never appears.
    game.seedCameraFromComponent();
    try testing.expect(game.getComponent(e, engine.Camera) == null);
}

// ── Default camera at root-only instantiation (labelle-engine#564) ──────

/// Count the entities carrying a built-in `Camera` component in `game`'s
/// world — the assertion `ensureDefaultCamera` is really about ("exactly one").
fn countCameraEntities(game: *CameraTestGame) usize {
    var n: usize = 0;
    var v = game.ecs_backend.view(.{engine.Camera}, .{});
    defer v.deinit();
    while (v.next()) |_| n += 1;
    return n;
}

test "ensureDefaultCamera: a root with NO Camera gets exactly one default Camera at root scope" {
    var game = CameraTestGame.init(testing.allocator);
    defer game.deinit();

    const root = game.createEntity();
    game.setPosition(root, .{ .x = 0, .y = 0 });
    try testing.expectEqual(@as(usize, 0), countCameraEntities(&game));

    const cam = game.ensureDefaultCamera(root).?;

    // Exactly ONE camera, it carries a default Camera component, and it is
    // parented under the root (so the scene cascade / hierarchy groups it).
    try testing.expectEqual(@as(usize, 1), countCameraEntities(&game));
    const comp = game.getComponent(cam, engine.Camera).?;
    try testing.expectEqual(@as(f32, 1.0), comp.zoom); // default
    try testing.expectEqual(root, game.getParent(cam).?);

    // Idempotent: a second call finds the just-inserted camera and inserts
    // nothing new (the mechanic never stacks cameras).
    const cam2 = game.ensureDefaultCamera(root).?;
    try testing.expectEqual(cam, cam2);
    try testing.expectEqual(@as(usize, 1), countCameraEntities(&game));
}

test "ensureDefaultCamera: a root WITH a Camera anywhere in the tree is left untouched (authored wins)" {
    var game = CameraTestGame.init(testing.allocator);
    defer game.deinit();

    // Authored camera sits on a CHILD of the root, not the root itself —
    // "explicit Camera *anywhere* in the tree wins."
    const root = game.createEntity();
    game.setPosition(root, .{ .x = 0, .y = 0 });
    const child = game.createEntity();
    game.setPosition(child, .{ .x = 10, .y = 20 });
    game.setParent(child, root, .{});
    game.addComponent(child, engine.Camera{ .zoom = 3.0 });

    try testing.expectEqual(@as(usize, 1), countCameraEntities(&game));

    const got = game.ensureDefaultCamera(root).?;

    // No new entity: it returned the authored camera and inserted nothing.
    try testing.expectEqual(child, got);
    try testing.expectEqual(@as(usize, 1), countCameraEntities(&game));
    try testing.expectEqual(@as(f32, 3.0), game.getComponent(child, engine.Camera).?.zoom);
}

test "ensureDefaultCamera: nested camera-less prefabs get ONE default at root, not one each" {
    var game = CameraTestGame.init(testing.allocator);
    defer game.deinit();

    // A root with two nested camera-less subtrees (as if two scenes were
    // nested inside a scene): root → childA → grandchild, and root → childB.
    const root = game.createEntity();
    game.setPosition(root, .{ .x = 0, .y = 0 });
    const child_a = game.createEntity();
    game.setParent(child_a, root, .{});
    const grandchild = game.createEntity();
    game.setParent(grandchild, child_a, .{});
    const child_b = game.createEntity();
    game.setParent(child_b, root, .{});

    // The helper fires ONCE at the root (the assembler's job is to place it
    // there, never per nested spawn) → exactly one camera for the whole tree.
    const cam = game.ensureDefaultCamera(root).?;
    try testing.expectEqual(@as(usize, 1), countCameraEntities(&game));
    // It is parented directly under the root, not under a nested subtree.
    try testing.expectEqual(root, game.getParent(cam).?);
}

test "ensureDefaultCamera: defers (no insert) for a project that registered its own Camera" {
    var game = RegisteredCameraGame.init(testing.allocator);
    defer game.deinit();

    const root = game.createEntity();
    game.setPosition(root, .{ .x = 0, .y = 0 });

    // camera_is_builtin is off → the engine does not materialize a built-in
    // Camera entity (the project owns the "Camera" name).
    try testing.expect(game.ensureDefaultCamera(root) == null);
    try testing.expect(game.getComponent(root, engine.Camera) == null);
}

test "camera seed-on-load: seeds AFTER onLoad, reflecting a camera the hook finalizes (finding #3)" {
    var game = CameraTestGame.init(testing.allocator);
    defer game.deinit();

    const loader = struct {
        fn load(g: *CameraTestGame) anyerror!void {
            const e = g.createEntity();
            g.setPosition(e, .{ .x = 100, .y = 100 });
            g.addComponent(e, engine.Camera{ .zoom = 1.0 });
            g.trackSceneEntity(e);
        }
    }.load;
    const hooks = struct {
        fn onLoad(g: *CameraTestGame) void {
            // The scene finalizes the camera in its onLoad hook.
            var v = g.ecs_backend.view(.{ core.Position, engine.Camera }, .{});
            defer v.deinit();
            while (v.next()) |e| {
                g.setPosition(e, .{ .x = 700, .y = 500 });
                g.getComponent(e, engine.Camera).?.zoom = 3.0;
            }
        }
    };
    game.registerScene("cam_hook", loader, .{ .onLoad = hooks.onLoad });
    try game.setScene("cam_hook");

    // The seed ran AFTER onLoad → the live camera reflects the hook's values,
    // not the loader's initial (100,100)/1.0.
    try testing.expectEqual(@as(f32, 700), game.getCamera().x);
    try testing.expectEqual(@as(f32, 500), game.getCamera().y);
    try testing.expectEqual(@as(f32, 3.0), game.getCamera().zoom);
}

test "save/load: the built-in Camera round-trips zoom + viewport (finding #5)" {
    var game = CameraTestGame.init(testing.allocator);
    defer game.deinit();

    const cam_ent = game.createEntity();
    game.setPosition(cam_ent, .{ .x = 640, .y = 360 });
    game.addComponent(cam_ent, engine.Camera{
        .zoom = 2.5,
        .viewport = .{ .x = 5, .y = 6, .width = 320, .height = 240 },
    });

    const save_path = "test_save_camera_714.json";
    try game.saveGameState(save_path);
    defer std.Io.Dir.cwd().deleteFile(std.testing.io, save_path) catch {};

    // Wipe the ECS and reload from disk.
    game.resetEcsBackend();
    try game.loadGameState(save_path);

    // The built-in Camera save/load channel restored zoom + viewport (Position
    // persists via its own channel).
    var restored: ?*engine.Camera = null;
    var v = game.active_world.ecs_backend.view(.{ core.Position, engine.Camera }, .{});
    defer v.deinit();
    while (v.next()) |e| restored = game.active_world.ecs_backend.getComponent(e, engine.Camera);
    try testing.expect(restored != null);
    try testing.expectEqual(@as(f32, 2.5), restored.?.zoom);
    try testing.expect(restored.?.viewport != null);
    try testing.expectEqual(@as(i32, 320), restored.?.viewport.?.width);
    try testing.expectEqual(@as(i32, 6), restored.?.viewport.?.y);
}

test "save/load: a Camera tag with JSON-special chars round-trips via the escape helper" {
    var game = CameraTestGame.init(testing.allocator);
    defer game.deinit();

    // A tag carrying a quote AND a backslash: a raw `"{s}"` print would emit
    // malformed JSON and the reload would fail/corrupt. The save-side escape
    // helper (writeJsonString) + the reader's un-escape must round-trip it.
    const nasty = "a\"b\\c"; // 5 bytes: a " b \ c
    const cam_ent = game.createEntity();
    game.setPosition(cam_ent, .{ .x = 0, .y = 0 });
    game.addComponent(cam_ent, engine.Camera{ .tag = engine.camera_mod.makeTag(nasty) });

    const save_path = "test_save_camera_tag_escape.json";
    try game.saveGameState(save_path);
    defer std.Io.Dir.cwd().deleteFile(std.testing.io, save_path) catch {};

    game.resetEcsBackend();
    try game.loadGameState(save_path); // would error/mis-parse on unescaped JSON

    var restored: ?*engine.Camera = null;
    var v = game.active_world.ecs_backend.view(.{ core.Position, engine.Camera }, .{});
    defer v.deinit();
    while (v.next()) |e| restored = game.active_world.ecs_backend.getComponent(e, engine.Camera);
    try testing.expect(restored != null);
    try testing.expectEqualStrings(nasty, restored.?.tagSlice());
}

test "Camera.tag defaults to \"main\" and round-trips through the bounded buffer" {
    var cam = engine.Camera{};
    try testing.expectEqualStrings("main", cam.tagSlice());
    cam.setTagSlice("sky_parallax");
    try testing.expectEqualStrings("sky_parallax", cam.tagSlice());
    // Over-long tags are truncated to the 15-byte capacity, never overrun.
    cam.setTagSlice("0123456789abcdefGHIJK");
    try testing.expectEqual(@as(usize, 15), cam.tagSlice().len);
    try testing.expectEqualStrings("0123456789abcde", cam.tagSlice());
}

test "camera multi-seed: main → slot 0; secondary tags claim slots 1..3 (reset-then-seed)" {
    var game = CameraTestGame.init(testing.allocator);
    defer game.deinit();

    const main_ent = game.createEntity();
    game.setPosition(main_ent, .{ .x = 640, .y = 360 });
    game.addComponent(main_ent, engine.Camera{ .zoom = 1.0 }); // default tag "main"

    const sky_ent = game.createEntity();
    game.setPosition(sky_ent, .{ .x = 100, .y = 50 });
    game.addComponent(sky_ent, engine.Camera{ .zoom = 2.0, .tag = engine.camera_mod.makeTag("sky") });

    const mini_ent = game.createEntity();
    game.setPosition(mini_ent, .{ .x = 900, .y = 700 });
    game.addComponent(mini_ent, engine.Camera{ .zoom = 0.5, .tag = engine.camera_mod.makeTag("minimap") });

    game.seedCameraFromComponent();

    const mgr = game.getCameraManager();
    // Slot 0 = main, seeded via getCamera() and tagged "main".
    try testing.expectEqual(@as(f32, 640), game.getCamera().x);
    try testing.expectEqual(@as(f32, 360), game.getCamera().y);
    try testing.expect(mgr.isActive(0));
    try testing.expect(mgr.cameras[0].hasTag("main"));

    // Each secondary tag resolves to an ACTIVE slot carrying its authored
    // world position + zoom (resolution is tag-based, order-independent).
    const sky = mgr.findByTag("sky") orelse return error.SkyNotBound;
    try testing.expectEqual(@as(f32, 100), sky.x);
    try testing.expectEqual(@as(f32, 50), sky.y);
    try testing.expectEqual(@as(f32, 2.0), sky.zoom);

    const mini = mgr.findByTag("minimap") orelse return error.MinimapNotBound;
    try testing.expectEqual(@as(f32, 0.5), mini.zoom);

    // Exactly two secondary slots claimed (1 and 2); slot 3 stays inactive.
    try testing.expect(mgr.isActive(1));
    try testing.expect(mgr.isActive(2));
    try testing.expect(!mgr.isActive(3));
}

test "camera reseed: a removed secondary camera releases its slot" {
    var game = CameraTestGame.init(testing.allocator);
    defer game.deinit();

    const sky_ent = game.createEntity();
    game.setPosition(sky_ent, .{ .x = 100, .y = 50 });
    game.addComponent(sky_ent, engine.Camera{ .zoom = 2.0, .tag = engine.camera_mod.makeTag("sky") });
    game.seedCameraFromComponent();

    const mgr = game.getCameraManager();
    try testing.expect(mgr.findByTag("sky") != null);

    // Remove the camera entity and re-seed: the stale secondary slot is
    // deactivated + untagged (slot 0 is never touched).
    game.destroyEntity(sky_ent);
    game.seedCameraFromComponent();
    try testing.expect(mgr.findByTag("sky") == null);
    try testing.expect(!mgr.isActive(1));
    try testing.expect(mgr.isActive(0)); // main slot survives
}

test "camera reseed: keeps split-screen set up in onLoad with zero Camera entities (#965)" {
    var game = CameraTestGame.init(testing.allocator);
    defer game.deinit();

    const loader = struct {
        fn load(_: *CameraTestGame) anyerror!void {}
    }.load;
    const hooks = struct {
        fn onLoad(g: *CameraTestGame) void {
            // Manual split-screen, as `setupSplitScreen(.vertical_split)`
            // leaves it: slot 1 active and tagged "main".
            const mgr = g.getCameraManager();
            mgr.setActive(1, true);
            mgr.setTag(1, "main");
        }
    };
    game.registerScene("split", loader, .{ .onLoad = hooks.onLoad });
    try game.setScene("split");

    // The scene-load seed ran after onLoad and kept both panes.
    const mgr = game.getCameraManager();
    try testing.expect(mgr.isActive(0));
    try testing.expect(mgr.isActive(1));
    try testing.expect(mgr.cameras[1].hasTag("main"));

    // So does every later reseed (hot reload, loadGameState, JSON patch).
    game.seedCameraFromComponent();
    try testing.expect(mgr.isActive(1));
    try testing.expect(mgr.cameras[1].hasTag("main"));
}

test "camera reseed: a tagged Camera skips a slot the game activated itself (#965)" {
    var game = CameraTestGame.init(testing.allocator);
    defer game.deinit();

    const mgr = game.getCameraManager();
    mgr.setActive(1, true);
    mgr.setTag(1, "main");

    const mini_ent = game.createEntity();
    game.setPosition(mini_ent, .{ .x = 900, .y = 700 });
    game.addComponent(mini_ent, engine.Camera{ .zoom = 0.5, .tag = engine.camera_mod.makeTag("minimap") });
    game.seedCameraFromComponent();

    // The minimap took slot 2; the game's slot 1 is untouched.
    try testing.expect(mgr.cameras[1].hasTag("main"));
    try testing.expect(mgr.cameras[2].hasTag("minimap"));

    // Removing the Camera releases only the seed's slot.
    game.destroyEntity(mini_ent);
    game.seedCameraFromComponent();
    try testing.expect(mgr.isActive(1));
    try testing.expect(mgr.cameras[1].hasTag("main"));
    try testing.expect(!mgr.isActive(2));
    try testing.expect(mgr.findByTag("minimap") == null);
}

test "camera reseed: scene A's seeded slot does not take down scene B's manual split (#965)" {
    var game = CameraTestGame.init(testing.allocator);
    defer game.deinit();

    const scene_a = struct {
        fn load(g: *CameraTestGame) anyerror!void {
            const e = g.createEntity();
            g.setPosition(e, .{ .x = 10, .y = 10 });
            g.addComponent(e, engine.Camera{ .tag = engine.camera_mod.makeTag("sky") });
            g.trackSceneEntity(e);
        }
    }.load;
    const scene_b = struct {
        fn load(_: *CameraTestGame) anyerror!void {}
    }.load;
    const hooks_b = struct {
        // As gfx `setupSplitScreen(.vertical_split)` does: activate slot 1
        // and tag it "main" only if it carries no tag.
        fn onLoad(g: *CameraTestGame) void {
            const mgr = g.getCameraManager();
            mgr.setActive(1, true);
            if (mgr.cameras[1].tag_len == 0) mgr.setTag(1, "main");
        }
    };
    game.registerScene("a", scene_a, .{});
    game.registerScene("b", scene_b, .{ .onLoad = hooks_b.onLoad });

    try game.setScene("a");
    const mgr = game.getCameraManager();
    try testing.expect(mgr.cameras[1].hasTag("sky"));

    // B's split is set up after A's seed was undone, so its pane is the
    // game's and B's own seed keeps it.
    try game.setScene("b");
    try testing.expect(mgr.isActive(1));
    try testing.expect(mgr.cameras[1].hasTag("main"));
}

test "camera reseed: a Camera with an empty tag still releases its slot (#965)" {
    var game = CameraTestGame.init(testing.allocator);
    defer game.deinit();

    const ent = game.createEntity();
    game.setPosition(ent, .{ .x = 1, .y = 2 });
    var cam = engine.Camera{};
    cam.setTagSlice("");
    game.addComponent(ent, cam);
    game.seedCameraFromComponent();
    game.seedCameraFromComponent();
    const mgr = game.getCameraManager();
    try testing.expect(mgr.isActive(1));
    try testing.expect(!mgr.isActive(2));

    game.destroyEntity(ent);
    game.seedCameraFromComponent();
    try testing.expect(!mgr.isActive(1));
    try testing.expect(!mgr.isActive(2));
}

test "camera patch: a null viewport on an ignored duplicate main keeps the winner's viewport (#965)" {
    var game = CameraTestGame.init(testing.allocator);
    defer game.deinit();
    const cam0 = &game.getCameraManager().cameras[0];

    const first = game.createEntity();
    game.setPosition(first, .{ .x = 0, .y = 0 });
    game.addComponent(first, engine.Camera{ .viewport = .{ .x = 0, .y = 0, .width = 320, .height = 240 } });
    const dup = game.createEntity();
    game.setPosition(dup, .{ .x = 0, .y = 0 });
    game.addComponent(dup, engine.Camera{});
    game.seedCameraFromComponent();
    try testing.expectEqual(@as(i32, 320), cam0.screen_viewport.?.width);

    try game.applyCameraComponentJson(dup, "{\"viewport\": null}");
    try testing.expect(cam0.screen_viewport != null);
    try testing.expectEqual(@as(i32, 320), cam0.screen_viewport.?.width);
}

test "camera reseed: a seeded slot the game reconfigured is kept (#965)" {
    var game = CameraTestGame.init(testing.allocator);
    defer game.deinit();

    const sky_ent = game.createEntity();
    game.setPosition(sky_ent, .{ .x = 100, .y = 50 });
    game.addComponent(sky_ent, engine.Camera{ .tag = engine.camera_mod.makeTag("sky") });
    game.seedCameraFromComponent();
    const mgr = game.getCameraManager();
    try testing.expect(mgr.cameras[1].hasTag("sky"));

    // The game takes slot 1 over, then the Camera entity goes away.
    mgr.setTag(1, "radar");
    game.destroyEntity(sky_ent);
    game.seedCameraFromComponent();
    try testing.expect(mgr.isActive(1));
    try testing.expect(mgr.cameras[1].hasTag("radar"));
}

test "camera reseed: seed claims are per world (#965)" {
    var game = CameraTestGame.init(testing.allocator);
    defer game.deinit();

    try game.createWorld("a");
    try game.createWorld("b");
    try game.setActiveWorld("a");
    const sky_ent = game.createEntity();
    game.setPosition(sky_ent, .{ .x = 100, .y = 50 });
    game.addComponent(sky_ent, engine.Camera{ .tag = engine.camera_mod.makeTag("sky") });
    game.seedCameraFromComponent();
    try testing.expect(game.getCameraManager().cameras[1].hasTag("sky"));

    // World B: a manual pane in slot 1 and no Camera entities. Its seed
    // has no claim of A's to release.
    try game.setActiveWorld("b");
    const mgr_b = game.getCameraManager();
    mgr_b.setActive(1, true);
    mgr_b.setTag(1, "sky");
    game.seedCameraFromComponent();
    try testing.expect(mgr_b.isActive(1));

    // Back in A, A's own claim is still known: removing the Camera frees it.
    try game.setActiveWorld("a");
    game.destroyEntity(sky_ent);
    game.seedCameraFromComponent();
    try testing.expect(!game.getCameraManager().isActive(1));
}

test "camera reseed: slot-0 viewport is released only when the seed set it (#965)" {
    var game = CameraTestGame.init(testing.allocator);
    defer game.deinit();
    const cam0 = &game.getCameraManager().cameras[0];

    // A game-set viewport survives a seed whose main Camera authors none.
    const main_ent = game.createEntity();
    game.setPosition(main_ent, .{ .x = 0, .y = 0 });
    game.addComponent(main_ent, engine.Camera{});
    cam0.screen_viewport = .{ .x = 0, .y = 0, .width = 400, .height = 600 };
    game.seedCameraFromComponent();
    try testing.expect(cam0.screen_viewport != null);
    try testing.expectEqual(@as(i32, 400), cam0.screen_viewport.?.width);

    // An authored viewport is applied, then released once it is gone.
    try game.applyCameraComponentJson(main_ent, "{\"viewport\": {\"x\": 1, \"y\": 2, \"width\": 30, \"height\": 40}}");
    try testing.expectEqual(@as(i32, 30), cam0.screen_viewport.?.width);
    game.getComponent(main_ent, engine.Camera).?.viewport = null;
    game.seedCameraFromComponent();
    try testing.expect(cam0.screen_viewport == null);

    // An explicit `"viewport": null` patch clears even a game-set viewport.
    cam0.screen_viewport = .{ .x = 0, .y = 0, .width = 400, .height = 600 };
    try game.applyCameraComponentJson(main_ent, "{\"viewport\": null}");
    try testing.expect(cam0.screen_viewport == null);
}

test "camera patch: a null viewport on an ignored duplicate main keeps the game's slot-0 viewport (#969)" {
    var game = CameraTestGame.init(testing.allocator);
    defer game.deinit();
    const cam0 = &game.getCameraManager().cameras[0];

    // The winning main authors no viewport; the game owns slot 0's (a
    // split pane).
    const winner = game.createEntity();
    game.setPosition(winner, .{ .x = 0, .y = 0 });
    game.addComponent(winner, engine.Camera{});
    const dup = game.createEntity();
    game.setPosition(dup, .{ .x = 0, .y = 0 });
    game.addComponent(dup, engine.Camera{});
    cam0.screen_viewport = .{ .x = 0, .y = 0, .width = 400, .height = 600 };
    game.seedCameraFromComponent();

    // A null patch on the ignored duplicate leaves the game's viewport.
    try game.applyCameraComponentJson(dup, "{\"viewport\": null}");
    try testing.expect(cam0.screen_viewport != null);
    try testing.expectEqual(@as(i32, 400), cam0.screen_viewport.?.width);

    // The same patch on the winner clears it.
    try game.applyCameraComponentJson(winner, "{\"viewport\": null}");
    try testing.expect(cam0.screen_viewport == null);
}

test "camera zero-noop: no Camera entities leaves the slot-0 default camera untouched" {
    var game = CameraTestGame.init(testing.allocator);
    defer game.deinit();

    // Author a distinctive slot-0 state, then seed a scene with NO Camera.
    game.getCamera().setPosition(1234, 5678);
    game.getCamera().setZoom(3.3);
    game.seedCameraFromComponent();

    // Invariant: a Camera-less scene renders exactly as before — slot 0 is
    // left exactly as it was; no secondary slot is activated.
    try testing.expectEqual(@as(f32, 1234), game.getCamera().x);
    try testing.expectEqual(@as(f32, 3.3), game.getCamera().zoom);
    const mgr = game.getCameraManager();
    try testing.expect(!mgr.isActive(1));
    try testing.expect(!mgr.isActive(2));
    try testing.expect(!mgr.isActive(3));
}

test "camera first-per-tag: a duplicate tag keeps the first camera, ignores extras" {
    var game = CameraTestGame.init(testing.allocator);
    defer game.deinit();

    const a = game.createEntity();
    game.setPosition(a, .{ .x = 10, .y = 20 });
    game.addComponent(a, engine.Camera{ .zoom = 1.0, .tag = engine.camera_mod.makeTag("hud") });

    const b = game.createEntity();
    game.setPosition(b, .{ .x = 999, .y = 888 });
    game.addComponent(b, engine.Camera{ .zoom = 9.0, .tag = engine.camera_mod.makeTag("hud") });

    game.seedCameraFromComponent();

    const mgr = game.getCameraManager();
    // Only ONE slot carries "hud" — the first-seen camera; the duplicate did
    // not claim a second slot.
    const hud = mgr.findByTag("hud") orelse return error.HudNotBound;
    try testing.expectEqual(@as(f32, 10), hud.x);
    try testing.expectEqual(@as(f32, 1.0), hud.zoom);
    try testing.expect(mgr.isActive(1));
    try testing.expect(!mgr.isActive(2)); // the duplicate was ignored
}

test "camera overflow: a 4th secondary tag past slots 1..3 is ignored" {
    var game = CameraTestGame.init(testing.allocator);
    defer game.deinit();

    inline for (.{ "a", "b", "c", "d" }) |t| {
        const e = game.createEntity();
        game.setPosition(e, .{ .x = 0, .y = 0 });
        game.addComponent(e, engine.Camera{ .tag = engine.camera_mod.makeTag(t) });
    }
    game.seedCameraFromComponent();

    const mgr = game.getCameraManager();
    // Three of the four claimed slots 1..3; the fourth overflowed and was
    // dropped. All three secondary slots are active.
    try testing.expect(mgr.isActive(1));
    try testing.expect(mgr.isActive(2));
    try testing.expect(mgr.isActive(3));
    var bound: usize = 0;
    inline for (.{ "a", "b", "c", "d" }) |t| {
        if (mgr.findByTag(t) != null) bound += 1;
    }
    try testing.expectEqual(@as(usize, 3), bound);
}

test "getCameraByTag: returns the lowest active slot carrying the tag" {
    var game = CameraTestGame.init(testing.allocator);
    defer game.deinit();

    // Drive the manager directly to place the SAME tag on two active slots,
    // exercising the lowest-slot forwarder (the seed enforces first-per-tag,
    // so this is the only way to construct the ambiguity).
    const mgr = game.getCameraManager();
    mgr.setActive(2, true);
    mgr.setTag(2, "dup");
    mgr.getCamera(2).setPosition(20, 0);
    mgr.setActive(3, true);
    mgr.setTag(3, "dup");
    mgr.getCamera(3).setPosition(30, 0);

    const got = game.getCameraByTag("dup") orelse return error.NotFound;
    try testing.expectEqual(@as(f32, 20), got.x); // slot 2, the lowest
    try testing.expect(game.getCameraByTag("absent") == null);
}

test "camera load-path: loadGameState reseeds tagged cameras into their slots" {
    var game = CameraTestGame.init(testing.allocator);
    defer game.deinit();

    const main_ent = game.createEntity();
    game.setPosition(main_ent, .{ .x = 640, .y = 360 });
    game.addComponent(main_ent, engine.Camera{ .zoom = 1.0 });

    const sky_ent = game.createEntity();
    game.setPosition(sky_ent, .{ .x = 100, .y = 50 });
    game.addComponent(sky_ent, engine.Camera{ .zoom = 2.0, .tag = engine.camera_mod.makeTag("sky") });

    const save_path = "test_save_camera_724.json";
    try game.saveGameState(save_path);
    defer std.Io.Dir.cwd().deleteFile(std.testing.io, save_path) catch {};

    // Wipe ECS *and* the camera slots, then load: loadGameState must both
    // restore the tag onto the component AND re-seed the slot binding.
    game.resetEcsBackend();
    game.getCameraManager().resetSecondary();
    try testing.expect(game.getCameraManager().findByTag("sky") == null);

    try game.loadGameState(save_path);

    // The tag round-tripped onto the component…
    var restored_sky: ?*engine.Camera = null;
    var v = game.active_world.ecs_backend.view(.{ core.Position, engine.Camera }, .{});
    defer v.deinit();
    while (v.next()) |e| {
        const c = game.active_world.ecs_backend.getComponent(e, engine.Camera).?;
        if (c.tagSlice().len > 0 and std.mem.eql(u8, c.tagSlice(), "sky")) restored_sky = c;
    }
    try testing.expect(restored_sky != null);
    // …and the load reseeded a live secondary slot for it.
    const sky = game.getCameraManager().findByTag("sky") orelse return error.SkyNotReseeded;
    try testing.expectEqual(@as(f32, 2.0), sky.zoom);
}

test "scene JSONC: an authored Camera \"tag\" seeds the inline bounded field" {
    var game = CameraTestGame.init(testing.allocator);
    defer game.deinit();

    const Bridge = engine.JsoncSceneBridge(CameraTestGame, EmptyComponents);
    try Bridge.loadSceneFromSource(&game,
        \\{ "children": [
        \\   { "components": { "Position": { "x": 512, "y": 384 }, "Camera": { "zoom": 1.0, "tag": "sky_parallax" } } }
        \\ ] }
    , "prefabs");

    var found: ?*engine.Camera = null;
    var v = game.ecs_backend.view(.{ core.Position, engine.Camera }, .{});
    defer v.deinit();
    while (v.next()) |e| found = game.getComponent(e, engine.Camera);
    try testing.expect(found != null);
    // The primary authoring channel parsed the string into the bounded field
    // (not silently defaulted to "main").
    try testing.expectEqualStrings("sky_parallax", found.?.tagSlice());
}

test "applyCameraComponentJson: a \"tag\" patch updates the bounded field and merges" {
    var game = CameraTestGame.init(testing.allocator);
    defer game.deinit();

    const cam_ent = game.createEntity();
    game.setPosition(cam_ent, .{ .x = 0, .y = 0 });
    game.addComponent(cam_ent, engine.Camera{ .zoom = 1.0 }); // default tag "main"

    const patch = try testing.allocator.dupe(u8, "{\"tag\":\"sky\"}");
    try game.applyCameraComponentJson(cam_ent, patch);
    testing.allocator.free(patch);

    const comp = game.getComponent(cam_ent, engine.Camera).?;
    try testing.expectEqualStrings("sky", comp.tagSlice());
    try testing.expectEqual(@as(f32, 1.0), comp.zoom); // zoom untouched by a tag-only patch

    // A wrong-shaped tag is a validation failure, entity untouched.
    try expectRejected(&game, cam_ent, "{\"tag\":5}");
    try testing.expectEqualStrings("sky", game.getComponent(cam_ent, engine.Camera).?.tagSlice());
}

test "camera seed: an OLD non-tagged manager falls back to the single-camera seed (compiles)" {
    // A renderer with a settable camera but a non-tagged manager: the seeder
    // must NOT reference the tagged-manager methods (this test failing to
    // COMPILE is the real regression guard). Behavior is the pre-PR single
    // camera seed.
    comptime std.debug.assert(!engine.camera_mod.hasTaggedCameraManager(OldManagerGame));

    var game = OldManagerGame.init(testing.allocator);
    defer game.deinit();

    const cam_ent = game.createEntity();
    game.setPosition(cam_ent, .{ .x = 320, .y = 240 });
    game.addComponent(cam_ent, engine.Camera{ .zoom = 2.0, .tag = engine.camera_mod.makeTag("old_ignored") });

    game.seedCameraFromComponent();

    // Single-camera fallback: the (first) Camera entity's world transform
    // reached the one renderer camera, tag notwithstanding.
    try testing.expectEqual(@as(f32, 320), game.getCamera().x);
    try testing.expectEqual(@as(f32, 240), game.getCamera().y);
    try testing.expectEqual(@as(f32, 2.0), game.getCamera().zoom);

    // getCameraByTag is a comptime no-op (null) on a non-tagged manager.
    try testing.expect(game.getCameraByTag("old_ignored") == null);
    try testing.expect(game.getCameraByTag("main") == null);
}
