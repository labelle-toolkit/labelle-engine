//! Tilemap mixin (T2 Phase 2) — the `Game`-side lifecycle for the
//! `Tilemap` component: registration, `.tmx` decode behind the embedded
//! asset registry, the post-sprite render pass, and teardown.
//!
//! All heavy machinery is gated on `Game.tilemap_supported` (whether the
//! renderer plugin exposes gfx's tilemap seam). When unsupported,
//! `addTilemap` still attaches the component (so scene-load / save / digest
//! behave), but no decoded-map runtime is built and the render pass is a
//! no-op — keeping the feature purely additive for stub renderers.

const std = @import("std");
const core = @import("labelle-core");
const tilemap_runtime = @import("../tilemap_runtime.zig");
const tilemap_mod = @import("../tilemap.zig");

pub fn Mixin(comptime Game: type) type {
    const Entity = Game.EntityType;
    const Tilemap = Game.TilemapComp;
    const supported = Game.tilemap_supported;
    const Runtime = Game.TilemapRuntimeType;

    // T3 Z-interleave: bind `.tmx` layers to engine layers by name and draw
    // bound layers at their engine layer's z (via the renderer's per-layer
    // hook), interleaved with the sprite layers. `LayerEnum` is the
    // renderer's `Layer` (or `void` when unsupported); the interleave
    // helpers below are only ever *referenced* on the interleave path in
    // `loop_mixin.render` (gated by `Game.tilemap_interleave_supported`), so
    // they are never analyzed when `LayerEnum` is `void`.
    const LayerEnum = Game.RenderLayerEnum;
    const LayerBinding = tilemap_mod.LayerBinding;
    const TileLayerSize = tilemap_mod.TileLayerSize;

    // Whether the renderer plugin exposes a world camera the tilemap pass
    // can render through: a `begin()/end()` camera reached via
    // `Game.getCamera()` (gfx's `GfxRendererWith`/`CameraWith` satisfy
    // this; `Game.CameraType != void` is set exactly when the renderer
    // declares `CameraType`, and `getCamera` is wired on the same gate).
    // When present, the pass runs INSIDE that camera transform so a
    // tilemap pans/zooms with the world exactly like sprites (T2 Phase 3).
    // When absent — a bare test stub or a screen-only backend — the pass
    // falls back to raw screen space, which is the identity for a static
    // view.
    const camera_capable = Game.CameraType != void and
        @hasDecl(Game.CameraType, "begin") and
        @hasDecl(Game.CameraType, "end");

    // Whether the camera also exposes `getViewport()` — the active camera's
    // visible WORLD rect. When present, the interleave path culls each bound
    // `.tmx` layer to that rect (via gfx ≥1.23.0's `view_start_*`), so a
    // panned / split-screen camera on a large map draws the tiles it actually
    // sees instead of the world-origin range (codex #711 P1). When absent
    // (a stub camera without a viewport) the cull falls back to the backend
    // screen size at the world origin — the pre-#711 behavior.
    const camera_cullable = blk: {
        if (!camera_capable) break :blk false;
        break :blk @hasDecl(Game.CameraType, "getViewport");
    };

    // Whether the per-tile animation tick is available end to end: the
    // tilemap seam exists AND the gfx behind it ships `advanceAnimations`
    // (labelle-gfx#351). A `blk` rather than a flat `and` because `Runtime`
    // is `void` when the seam is absent, and `void` has no decls to read.
    const anim_tick_supported = blk: {
        if (!supported) break :blk false;
        break :blk Runtime.animations_supported;
    };

    // World-unit margin added on every side of the per-camera cull rect so a
    // tile straddling the viewport edge is never clipped (mirrors the
    // renderer's own `cull_margin` for sprite viewport culling).
    const cull_margin: f32 = 64;

    return struct {
        /// Register raw bytes for a tilemap-related embedded asset — the
        /// `.tmx` document itself AND each tileset image it references,
        /// both keyed by their asset name (the `.tmx` file name and each
        /// tileset's `image_source`; for a collection-of-images tileset,
        /// which has no sheet, each per-tile `<image source=…>` instead —
        /// same key shape, just more keys). The assembler emits these calls in
        /// `init()` for embedded builds (Phase 4); tests register fixtures
        /// directly. `name` is owned (dup'd); `bytes` is a program-lifetime
        /// borrow (`@embedFile`), stored by reference and never freed.
        pub fn addEmbeddedTilemapAsset(self: *Game, name: []const u8, bytes: []const u8) !void {
            const gop = try self.embedded_tilemap_sources.getOrPut(name);
            if (!gop.found_existing) {
                gop.key_ptr.* = try self.allocator.dupe(u8, name);
            }
            gop.value_ptr.* = bytes;
        }

        /// Bytes provider trampoline backing `tilemap_runtime.ImageProvider`.
        fn provideImage(context: ?*anyopaque, name: []const u8) ?[]const u8 {
            const game: *Game = @ptrCast(@alignCast(context.?));
            return game.embedded_tilemap_sources.get(name);
        }

        /// Attach a `Tilemap` component and (when supported) decode its
        /// `.tmx` asset + bind a draw-pass renderer. Mirrors the
        /// `addSprite`/`addShape` shape, minus renderer entity-tracking —
        /// a tilemap is not a per-entity retained visual; it renders as a
        /// dedicated post-sprite pass.
        pub fn addTilemap(self: *Game, entity: Entity, tilemap: Tilemap) void {
            self.ecs_backend.addComponent(entity, tilemap);
            self.bumpRoster(); // membership changed (#653)
            if (comptime !supported) return;
            acquireTilemap(self, entity, tilemap.asset_name);
        }

        /// (Re)build the decoded-map runtime for an entity from its asset.
        /// Idempotent: a prior runtime for `entity` is freed first, so a
        /// save/load rehydrate or a scene reload can't leak or double-bind.
        /// A missing asset / decode failure leaves the component attached
        /// with no runtime (the entity simply renders nothing) rather than
        /// failing the load.
        pub fn acquireTilemap(self: *Game, entity: Entity, asset_name: []const u8) void {
            if (comptime !supported) return;
            releaseTilemap(self, entity);

            const tmx = self.embedded_tilemap_sources.get(asset_name) orelse {
                self.log.warn("tilemap asset '{s}' not registered — nothing to decode", .{asset_name});
                return;
            };

            const rt = self.allocator.create(Runtime) catch return;
            const provider = tilemap_runtime.ImageProvider{
                .context = self,
                .getFn = provideImage,
            };
            rt.initInPlace(self.allocator, self.renderer, tmx, provider) catch |err| {
                self.log.warn("tilemap '{s}' decode failed: {s}", .{ asset_name, @errorName(err) });
                self.allocator.destroy(rt);
                return;
            };
            self.active_world.tilemaps.put(entity, rt) catch {
                rt.deinit();
                self.allocator.destroy(rt);
            };
        }

        /// Drop and free an entity's tilemap runtime, if any. Called from
        /// the entity destroy paths and before a re-acquire.
        pub fn releaseTilemap(self: *Game, entity: Entity) void {
            if (comptime !supported) return;
            if (self.active_world.tilemaps.fetchRemove(entity)) |kv| {
                kv.value.deinit();
                self.allocator.destroy(kv.value);
            }
        }

        /// Detach a `Tilemap` component AND free its decoded-map runtime —
        /// the counterpart to `addTilemap` (F4). Prefer this over the
        /// generic `removeComponent(entity, Tilemap)`, which would strip the
        /// component but leave the side-table runtime alive; `renderTilemaps`
        /// reaps such orphans defensively, but going through `removeTilemap`
        /// frees the runtime immediately.
        pub fn removeTilemap(self: *Game, entity: Entity) void {
            releaseTilemap(self, entity);
            self.removeComponent(entity, Tilemap);
        }

        /// The tilemap BACKGROUND pass: before the entity render pass, draw
        /// every `Tilemap` entity's decoded map at its world `Position`,
        /// INSIDE the world camera transform. The engine owns pass ordering
        /// here — tilemaps first (terrain under gameplay entities), sprites
        /// after (see `loop_mixin.render`); gfx's `RetainedEngine` is
        /// untouched.
        ///
        /// **World space (T2 Phase 3).** When the renderer exposes a camera
        /// (`camera_capable`), the pass is wrapped in the SAME
        /// `camera.begin()/end()` sprites render through, and each map draws
        /// with `camera_x/camera_y = 0` — the camera MATRIX (not a software
        /// offset) does the pan/zoom, so a Tilemap entity's `Position` is a
        /// true world position that stays aligned with sprites at the same
        /// world coords under any camera pan or zoom. A renderer with no
        /// camera falls back to raw screen space (the identity for a static
        /// view), preserving the T2 behaviour for headless/stub backends.
        ///
        /// **Y-axis (F3).** The map's world offset is flipped through the
        /// SAME `core.toScreenY` transform sprites use, so a tilemap and a
        /// sprite at the same `Position.y` align under `.up` (and are the
        /// identity under `.down`). Since the map draws downward from its
        /// top-left, under `.up` — where `Position.y` is the map's *bottom*
        /// edge — the flipped screen offset is additionally raised by the
        /// map's pixel height so the bottom edge lands at
        /// `toScreenY(.up, pos.y, H)`.
        ///
        /// **Ghost guard (F4).** Entities whose `Tilemap` component was
        /// stripped via the generic `removeComponent` are reaped from the
        /// side table and never drawn. The table lives on `World` (#704), so
        /// it only ever holds the active world's ids — a shelved world's
        /// runtimes sit in that world's own table, untouched by this pass.
        ///
        /// **Z-interleaving (T3).** `renderTilemaps` is the WHOLE-STACK
        /// background used by renderers WITHOUT the per-layer render hook
        /// (`renderWithLayerHook`) — it draws every `.tmx` layer under every
        /// sprite. On a hook-capable renderer, `loop_mixin.render` instead
        /// splits the work: `renderTilemapBackground` draws only the
        /// *unbound* `.tmx` layers pre-sprite, and `tilemapLayerHook` draws
        /// each *bound* layer at its engine layer's z, interleaved with the
        /// sprite layers and per active camera (see below).
        pub fn renderTilemaps(self: *Game) void {
            if (comptime !supported) return;

            // Fast path: games/scenes without tilemaps pay nothing per frame —
            // skip the reap iterator entirely. `reapGhostTilemaps` only ever
            // removes entries, so an empty table has nothing to reap.
            if (self.active_world.tilemaps.count() == 0) return;
            reapGhostTilemaps(self);
            if (self.active_world.tilemaps.count() == 0) return; // all entries were ghosts

            // Enter the SAME world camera transform sprites render through,
            // so the tilemap pass is world-space: pans/zooms with the world.
            // `camera_x/camera_y` passed to `draw` stay 0 — the camera matrix
            // does the transform, matching how sprites use the camera. On a
            // camera-less renderer this folds away and the pass runs in raw
            // screen space (the T2 fallback).
            //
            // LIMITATION — single active camera: this wraps the primary camera
            // ONCE. Under split-screen / multi-camera the renderer draws sprites
            // once PER active camera (each viewport), but this background pass
            // runs a single full-window time, so secondary viewports would show
            // the primary camera's terrain. Per-camera tilemap backgrounds are
            // tracked in engine#709; single-camera (the common case + the
            // colony demo) is correct.
            if (comptime camera_capable) self.getCamera().begin();
            defer if (comptime camera_capable) self.getCamera().end();

            var it = self.active_world.tilemaps.iterator();
            while (it.next()) |e| {
                const entity = e.key_ptr.*;
                const rt = e.value_ptr.*;
                const off = tilemapWorldOffset(self, entity, rt);
                rt.draw(0, 0, off.x, off.y, null, null);
            }
        }

        /// Advance every live tilemap's per-tile animations by `dt`
        /// (labelle-gfx#351) — Tiled's `<tile><animation>`: water,
        /// shorelines, torches, waterfalls.
        ///
        /// Called once per frame from `loop_mixin.tick`, on the SAME
        /// time-scaled dt `sprite_animation_tick` and `particles_tick`
        /// take, so a pause or a slowed time-scale reaches tilemap
        /// animation exactly as it reaches sprite animation. gfx's tilemap
        /// renderer owns no clock of its own — this call IS its clock.
        ///
        /// Costs nothing when there is nothing to do: it folds away
        /// entirely at comptime without the tilemap seam or without gfx's
        /// `advanceAnimations`, and returns on an empty table otherwise.
        /// A map that declares no `<animation>` then makes gfx's own tick
        /// an early return, so a tilemap game without animated tiles pays
        /// one call per map per frame and nothing more.
        ///
        /// Deliberately NOT part of the render pass: state advances once a
        /// frame, while the render pass can run several times per frame
        /// (once per active camera under split-screen), which would make
        /// the water run N× faster on a two-player screen.
        pub fn tickTilemapAnimations(self: *Game, dt: f32) void {
            if (comptime !anim_tick_supported) return;
            if (self.active_world.tilemaps.count() == 0) return;

            var it = self.active_world.tilemaps.iterator();
            while (it.next()) |e| e.value_ptr.*.advanceAnimations(dt);
        }

        /// The map's world-space draw offset for `entity` (T2/T3). `x` is
        /// the entity's world `Position.x`; `y` flips the world Y into
        /// screen space exactly as the renderer flips sprite Y, then (under
        /// `.up`) raises by the map's pixel height so the map's BOTTOM edge
        /// sits at the flipped `Position.y` — identity under `.down`. Shared
        /// by the whole-stack background (`renderTilemaps`), the unbound
        /// background (`renderTilemapBackground`), and the per-layer
        /// interleave (`tilemapLayerHook`) so a bound and an unbound layer of
        /// the same map never disagree on where the map sits.
        fn tilemapWorldOffset(self: *Game, entity: Entity, rt: *Runtime) struct { x: f32, y: f32 } {
            const pos = self.getWorldPosition(entity);
            const off_y = core.toScreenY(Game.y_axis, pos.y, tilemapScreenHeight(self)) -
                switch (Game.y_axis) {
                    .up => rt.pixelHeight(),
                    .down => @as(f32, 0),
                };
            return .{ .x = pos.x, .y = off_y };
        }

        /// The per-camera CULL rect (gfx ≥1.23.0 `view_start_*` + `view_*`),
        /// expressed in the frame the tilemap offsets use: X is unflipped
        /// (same frame as `off_x`); Y is flipped through the SAME
        /// `core.toScreenY` as `off_y`, so the cull window and the drawn tiles
        /// agree. Fed the ACTIVE camera's visible world rect so a panned /
        /// split-screen camera on a large map culls to its OWN region rather
        /// than the world origin (codex #711 P1). Every side is expanded by
        /// `cull_margin`. Returns all-`null` when the camera can't report a
        /// viewport (→ gfx falls back to the backend screen size at the world
        /// origin — the pre-#711 behavior). `null` for the whole thing keeps
        /// the call-site fields optional.
        const CullRect = struct {
            start_x: ?f32 = null,
            start_y: ?f32 = null,
            width: ?f32 = null,
            height: ?f32 = null,
        };
        fn cameraCullRect(self: *Game, cam: *const Game.CameraType) CullRect {
            // `getViewport` is referenced ONLY inside this comptime-gated
            // block, so a camera without it (a renderer that has the render
            // hooks but no viewport report) still compiles — it just gets the
            // all-null rect → gfx's screen-size origin cull fallback.
            if (comptime camera_cullable) {
                const vp = cam.getViewport(); // Y-up world rect {x, y, width, height}
                const h = tilemapScreenHeight(self);
                // Flip both world-Y edges to the tilemap (screen-Y) frame and
                // take the min as the top; `toScreenY` is monotonic so the two
                // edges bracket the same span under either y-axis convention.
                const y0 = core.toScreenY(Game.y_axis, vp.y, h);
                const y1 = core.toScreenY(Game.y_axis, vp.y + vp.height, h);
                return .{
                    .start_x = vp.x - cull_margin,
                    .start_y = @min(y0, y1) - cull_margin,
                    .width = vp.width + 2 * cull_margin,
                    .height = vp.height + 2 * cull_margin,
                };
            }
            return .{};
        }

        // ── T3 Z-interleave (hook-capable renderers only) ───────────────

        /// Resolve a `.tmx` layer name to the WORLD engine layer it renders
        /// at, or `null` when it is UNBOUND (→ background pass). Explicit
        /// `layer_bindings` win over the implicit-by-name rule; either way
        /// the target must be a known WORLD-space `LayerEnum` tag (a binding
        /// to a screen-space or unknown engine layer is treated as unbound,
        /// since a tilemap can only draw inside the world camera transform).
        fn resolveBinding(bindings: ?[]const LayerBinding, tmx_name: []const u8) ?LayerEnum {
            if (bindings) |list| {
                for (list) |b| {
                    if (std.mem.eql(u8, b.tmx_layer, tmx_name)) {
                        return worldLayerFromName(b.engine_layer);
                    }
                }
            }
            return worldLayerFromName(tmx_name);
        }

        /// `LayerEnum` tag named `name`, but only if it is a WORLD-space
        /// layer; `null` for an unknown name or a screen-space layer.
        fn worldLayerFromName(name: []const u8) ?LayerEnum {
            // Precondition (guaranteed by `Game.tilemap_interleave_supported`,
            // the only gate that reaches this fn): `LayerEnum` is a genuine
            // config-bearing enum, so `stringToEnum`/`config()` below are
            // sound. Asserted locally so the safety is obvious here too.
            comptime std.debug.assert(@typeInfo(LayerEnum) == .@"enum" and @hasDecl(LayerEnum, "config"));
            const l = std.meta.stringToEnum(LayerEnum, name) orelse return null;
            if (l.config().space != .world) return null;
            return l;
        }

        /// Draw every Tilemap's UNBOUND `.tmx` layers (those with no engine
        /// layer binding) for ONE camera, culled to `cam`'s world rect. The
        /// caller owns the camera transform + scissor: the per-camera
        /// `tilemapBackgroundHook` is invoked already inside gfx's
        /// `cam.begin()` + `applyViewport`, and `renderTilemapBackground`
        /// wraps its own `getCamera().begin()/end()`. Shared so the two
        /// background paths can't diverge. Ghosts are skipped via `getComponent`.
        fn drawUnboundLayers(self: *Game, cam: *const Game.CameraType) void {
            const cull = cameraCullRect(self, cam);
            var it = self.active_world.tilemaps.iterator();
            while (it.next()) |e| {
                const entity = e.key_ptr.*;
                const rt = e.value_ptr.*;
                const comp = self.ecs_backend.getComponent(entity, Tilemap) orelse continue;
                const off = tilemapWorldOffset(self, entity, rt);
                var i: usize = 0;
                while (i < rt.layerCount()) : (i += 1) {
                    if (resolveBinding(comp.layer_bindings, rt.layerName(i)) != null) continue;
                    rt.drawLayerAt(i, 0, 0, off.x, off.y, cull.start_x, cull.start_y, cull.width, cull.height);
                }
            }
        }

        /// Per-camera pre-sprite BACKGROUND hook (T3), passed as
        /// `on_before_layers` to `renderer.renderWithLayerHooks` (gfx ≥1.24.0).
        /// Fires ONCE per active camera, inside that camera's transform +
        /// viewport scissor, BEFORE the first sprite layer — so the UNBOUND
        /// `.tmx` layers draw under everything, per viewport, each culled to
        /// its own camera's world rect. This is what makes split-screen
        /// backgrounds per-camera (closes #709) instead of primary-only.
        pub fn tilemapBackgroundHook(self: *Game, cam: *const Game.CameraType) void {
            if (self.active_world.tilemaps.count() == 0) return;
            // NB: ghost reaping is a PRE-render step done ONCE by
            // `loop_mixin.render` (`reapTilemapGhosts`) BEFORE
            // `renderWithLayerHooks` — deliberately NOT here. Reaping frees
            // tileset textures (`Runtime.deinit → unloadTexture`), which must
            // not run mid-render inside gfx's camera loop, nor redundantly
            // once per active camera. Any ghost that slipped through is still
            // skipped by `drawUnboundLayers`' `getComponent` guard.
            if (!drawsWorldBackground(self, cam)) return;
            drawUnboundLayers(self, cam);
        }

        /// Whether `cam` draws the unbound tilemap background (#963). gfx
        /// fires `on_before_layers` for EVERY active camera, including a
        /// secondary one such as `sky_parallax` that only drives its own
        /// bound layer. The background belongs to the default world stack,
        /// so it follows the cameras carrying `"main"` (every pane of a
        /// split screen). Mirrors gfx's world-layer fallback: when no active
        /// camera carries `"main"` (the game retagged slot 0), slot 0 still
        /// draws it. A camera without tags (older gfx, stubs) always draws.
        fn drawsWorldBackground(self: *Game, cam: *const Game.CameraType) bool {
            if (comptime !@hasDecl(Game.CameraType, "hasTag")) return true;
            if (cam.hasTag("main")) return true;
            const Mgr = @TypeOf(self.renderer.getCameraManager().*);
            if (comptime !(@hasDecl(Mgr, "activeIterator") and @hasDecl(Mgr, "getCameraConst"))) return false;
            const mgr = self.renderer.getCameraManager();
            if (cam != mgr.getCameraConst(0)) return false;
            var it = mgr.activeIterator();
            while (it.next()) |c| {
                if (c.hasTag("main")) return false;
            }
            return true;
        }

        /// Reap orphaned tilemap side-table runtimes (entities whose `Tilemap`
        /// was stripped via the generic `removeComponent`). This is the PRE-render reap step for the
        /// per-camera path: `loop_mixin.render` calls it ONCE before
        /// `renderWithLayerHooks`, so the draw hooks
        /// (`tilemapBackgroundHook`/`tilemapLayerHook`) only draw and never
        /// mutate the side table / unload textures mid-render. No-op when the
        /// feature is unsupported or there are no tilemaps.
        pub fn reapTilemapGhosts(self: *Game) void {
            if (comptime !supported) return;
            if (self.active_world.tilemaps.count() == 0) return;
            reapGhostTilemaps(self);
        }

        /// Single-primary-camera pre-sprite background pass — the fallback for
        /// renderers that expose only the older single-callback
        /// `renderWithLayerHook` (gfx 1.22–1.23), where there is no
        /// per-camera before-hook. Draws every Tilemap's UNBOUND `.tmx` layers
        /// once through `getCamera()`. On a renderer with the dual-hook
        /// `renderWithLayerHooks` the loop uses `tilemapBackgroundHook`
        /// instead (per active camera) and this is not called. A Tilemap with
        /// no bindings / no name-matching engine layers renders EXACTLY as T2.
        /// Reaps ghosts (runs before the hook, which does not).
        pub fn renderTilemapBackground(self: *Game) void {
            if (comptime !supported) return;
            if (self.active_world.tilemaps.count() == 0) return;
            reapGhostTilemaps(self);
            if (self.active_world.tilemaps.count() == 0) return;

            if (comptime camera_capable) self.getCamera().begin();
            defer if (comptime camera_capable) self.getCamera().end();

            // `getCamera` is `void` on a non-camera renderer, so calling it
            // unconditionally would fail to compile there. Pass `undefined`
            // when cameras are unsupported — `cameraCullRect` is gated on
            // `camera_cullable` and returns an empty rect without ever
            // dereferencing the camera in that case.
            if (comptime camera_capable) {
                drawUnboundLayers(self, self.getCamera());
            } else {
                drawUnboundLayers(self, undefined);
            }
        }

        /// Per-layer render hook (T3) passed to `renderer.renderWithLayerHook`.
        /// Fires after each engine layer's sprite pass, INSIDE that layer's
        /// active camera transform for world layers — and once per active
        /// camera, so split-screen renders bound tilemap layers per viewport
        /// automatically (closes #709). For the just-drawn engine `layer`,
        /// draws every Tilemap's `.tmx` layer bound to it, at world coords
        /// (`camera_x/y = 0`; the camera matrix does the pan/zoom, matching
        /// sprites), CULLED to `cam`'s own visible world rect — so a panned or
        /// split-screen camera on a large map draws the tiles IT sees, not the
        /// world-origin range (codex #711 P1).
        pub fn tilemapLayerHook(self: *Game, layer: LayerEnum, cam: *const Game.CameraType) void {
            // Precondition (guaranteed by `Game.tilemap_interleave_supported`,
            // the only gate that passes this fn to `renderWithLayerHook`):
            // `LayerEnum` is a genuine config-bearing enum, so `layer.config()`
            // below is sound. Asserted locally so the safety is obvious here.
            comptime std.debug.assert(@typeInfo(LayerEnum) == .@"enum" and @hasDecl(LayerEnum, "config"));
            // Tilemaps are world-space; `worldLayerFromName` already filters
            // screen-space bindings, but guard here too so a screen-layer
            // hook (fired outside the camera transform) never draws terrain.
            if (layer.config().space != .world) return;
            if (self.active_world.tilemaps.count() == 0) return;

            // Cull to THIS active camera's visible world rect (the hook fires
            // once per active camera — split-screen views each get their own).
            const cull = cameraCullRect(self, cam);

            var it = self.active_world.tilemaps.iterator();
            while (it.next()) |e| {
                const entity = e.key_ptr.*;
                const rt = e.value_ptr.*;
                // A component stripped via generic `removeComponent` leaves a
                // side-table ghost; skip it (the background pass reaps it).
                const comp = self.ecs_backend.getComponent(entity, Tilemap) orelse continue;
                const off = tilemapWorldOffset(self, entity, rt);
                var i: usize = 0;
                while (i < rt.layerCount()) : (i += 1) {
                    const bound = resolveBinding(comp.layer_bindings, rt.layerName(i)) orelse continue;
                    if (bound != layer) continue;
                    rt.drawLayerAt(i, 0, 0, off.x, off.y, cull.start_x, cull.start_y, cull.width, cull.height);
                }
            }
        }

        /// Free + drop side-table runtimes whose entity no longer carries a
        /// `Tilemap` in the active ECS (generic `removeComponent`).
        /// Restart-on-remove keeps it iterator-safe and alloc-free; ghosts
        /// are rare so this stays ~O(n).
        ///
        /// The predicate is unambiguous because the table is the ACTIVE
        /// world's own (`World.tilemaps`, #704): every key is an id in the
        /// active ECS, so "not `Tilemap`-bearing" can only mean "component
        /// was removed". A shelved world's runtimes live in its own table and
        /// are never visited here, so a world swap cannot destruct them.
        fn reapGhostTilemaps(self: *Game) void {
            reap: while (true) {
                var it = self.active_world.tilemaps.iterator();
                while (it.next()) |e| {
                    if (!self.ecs_backend.hasComponent(e.key_ptr.*, Tilemap)) {
                        const rt = e.value_ptr.*;
                        _ = self.active_world.tilemaps.remove(e.key_ptr.*);
                        rt.deinit();
                        self.allocator.destroy(rt);
                        continue :reap;
                    }
                }
                break;
            }
        }

        /// The renderer's LOGICAL screen height — the same value sprites are
        /// flipped against (`GfxRendererWith.screen_height`, set via
        /// `setScreenHeight`). Only consulted for the `.up` flip; `.down` is
        /// the identity so the value is unused there.
        fn tilemapScreenHeight(self: *Game) f32 {
            if (comptime @hasField(@TypeOf(self.renderer.*), "screen_height")) {
                return self.renderer.screen_height;
            }
            return 0;
        }

        /// Test/introspection accessor: the decoded-map runtime for an
        /// entity, or null. Returns `void`-typed `null` on stub renderers.
        pub fn tilemapRuntime(self: *Game, entity: Entity) ?*Runtime {
            if (comptime !supported) return null;
            return self.active_world.tilemaps.get(entity);
        }

        // ── Runtime tile mutation (#825) ─────────────────────────────

        /// Document index of the `.tmx` tile layer named `layer_name` on an
        /// already-resolved runtime, or `null` when the map has no such
        /// layer. Linear over `layerCount()` — maps carry a handful of
        /// layers, and this keeps gfx's `TileLayer` type unnamed here
        /// (all the reflection lives in `tilemap_runtime.zig`).
        fn tilemapLayerIndex(rt: *Runtime, layer_name: []const u8) ?usize {
            var i: usize = 0;
            while (i < rt.layerCount()) : (i += 1) {
                if (std.mem.eql(u8, rt.layerName(i), layer_name)) return i;
            }
            return null;
        }

        /// Grid size (in TILES) of `layer_name` on `entity`'s decoded map,
        /// or `null` when the entity has no tilemap runtime or the map has
        /// no layer by that name. The bound a generator sizes its
        /// `setTiles` slice against. Always `null` on a renderer without
        /// the tilemap seam.
        pub fn tilemapLayerSize(self: *Game, entity: Entity, layer_name: []const u8) ?TileLayerSize {
            if (comptime !supported) return null;
            const rt = self.active_world.tilemaps.get(entity) orelse return null;
            const i = tilemapLayerIndex(rt, layer_name) orelse return null;
            return rt.layerSize(i);
        }

        /// Write ONE tile of `layer_name` on `entity`'s decoded map.
        /// `gid` is the RAW TMX global tile id: `0` clears the cell, and the
        /// three high flip bits are preserved verbatim.
        ///
        /// No-op (with a `log.warn`) when the entity has no tilemap runtime,
        /// the map has no layer named `layer_name`, or `x`/`y` is outside
        /// the layer's grid — the mixin's usual "degrade, don't fail"
        /// failure style. Compiles away entirely on a renderer without the
        /// tilemap seam, like the rest of this mixin.
        ///
        /// The change is visible on the NEXT frame with no further call:
        /// gfx's tilemap draw pass is immediate-mode and re-reads the
        /// layer's grid every frame, so there is nothing to mark dirty.
        ///
        /// **NOT persisted (the main caveat).** Save/load stores only the
        /// component's `asset_name` and rebuilds the decoded map by
        /// re-decoding that `.tmx`, so every tile written here is LOST
        /// across a save/load, a scene swap, or any `acquireTilemap`
        /// re-decode. A procedurally generated map must be re-applied by
        /// the game after load (keep the seed/grid in your own save data).
        /// See the header of `src/tilemap.zig`.
        pub fn setTile(self: *Game, entity: Entity, layer_name: []const u8, x: u32, y: u32, gid: u32) void {
            if (comptime !supported) return;
            const rt = self.active_world.tilemaps.get(entity) orelse {
                self.log.warn("setTile: entity has no tilemap runtime — ignored", .{});
                return;
            };
            const i = tilemapLayerIndex(rt, layer_name) orelse {
                self.log.warn("setTile: no tilemap layer named '{s}' — ignored", .{layer_name});
                return;
            };
            if (!rt.setTile(i, x, y, gid)) {
                const size = rt.layerSize(i);
                self.log.warn(
                    "setTile: ({d},{d}) out of bounds for layer '{s}' ({d}x{d}) — ignored",
                    .{ x, y, layer_name, size.width, size.height },
                );
            }
        }

        /// Replace the ENTIRE tile grid of `layer_name` on `entity`'s
        /// decoded map in ONE call — the bulk form a procedural generator
        /// (WFC, dungeon, cellular-automata cave) uses to push a freshly
        /// computed grid without synthesising `.tmx` XML and re-decoding it.
        ///
        /// `gids` is ROW-MAJOR (`y * width + x`), raw TMX gids, and must be
        /// exactly `width * height` long — query `tilemapLayerSize` for
        /// those. A length mismatch writes NOTHING (partial grids are
        /// rejected rather than half-applied) and warns.
        ///
        /// Same no-op-and-warn failure style, same next-frame immediacy,
        /// and the same "NOT persisted across save/load" caveat as
        /// `setTile` — see its doc comment.
        ///
        /// `gids` MAY alias the live grid: reading it through
        /// `tilemapRuntime` and handing that slice back is safe (the copy
        /// is overlap-tolerant, and an identical slice is a no-op).
        pub fn setTiles(self: *Game, entity: Entity, layer_name: []const u8, gids: []const u32) void {
            if (comptime !supported) return;
            const rt = self.active_world.tilemaps.get(entity) orelse {
                self.log.warn("setTiles: entity has no tilemap runtime — ignored", .{});
                return;
            };
            const i = tilemapLayerIndex(rt, layer_name) orelse {
                self.log.warn("setTiles: no tilemap layer named '{s}' — ignored", .{layer_name});
                return;
            };
            if (!rt.setLayerTiles(i, gids)) {
                const size = rt.layerSize(i);
                self.log.warn(
                    "setTiles: got {d} gids for layer '{s}' ({d}x{d} = {d} tiles) — ignored",
                    .{ gids.len, layer_name, size.width, size.height, @as(usize, size.width) * @as(usize, size.height) },
                );
            }
        }

        /// Free every tilemap runtime of the ACTIVE world but keep its
        /// (empty) side table usable. Called on ECS reset (scene swap /
        /// `loadGameState`), where every tilemap entity id is invalidated
        /// but the map itself is reused for the incoming entities. Shelved
        /// worlds keep theirs (#704).
        pub fn clearTilemaps(self: *Game) void {
            if (comptime !supported) return;
            self.active_world.clearTilemaps();
        }

        // ── GPU surface lifecycle (#847) ─────────────────────────────
        //
        // Tileset textures (sheet AND per-tile) are uploaded by the runtime
        // straight through the renderer, so the direct-upload re-arm (#820)
        // does not cover them. These two carry them across instead; see
        // the `tilemap_runtime.zig` module header for the mechanism. Both
        // fold away without the tilemap seam, and are no-ops per runtime
        // without gfx's re-arm seam (`Runtime.surface_reload_supported`).

        /// `surfaceLost` half: invalidate (never destroy) every live
        /// tilemap's textures and suppress its draw until restore. Covers
        /// EVERY world — active and shelved — since each world's tilemaps
        /// hold textures in that world's own renderer (#704), mirroring
        /// the per-world direct-upload re-arm (#820).
        pub fn invalidateTilemapTextures(self: *Game) void {
            if (comptime !supported) return;
            invalidateWorldTilemaps(self.active_world);
            var wit = self.worlds.valueIterator();
            while (wit.next()) |world| invalidateWorldTilemaps(world.*);
        }

        fn invalidateWorldTilemaps(world: *Game.World) void {
            var it = world.tilemaps.valueIterator();
            while (it.next()) |rt| rt.*.surfaceLost();
        }

        /// `surfaceRestored` half: re-upload every live tilemap's textures
        /// under their original ids from the embedded asset registry and
        /// rebind its gfx renderer. Returns the number re-uploaded.
        pub fn reloadTilemapTextures(self: *Game) usize {
            if (comptime !supported) return 0;
            const provider = tilemap_runtime.ImageProvider{
                .context = self,
                .getFn = provideImage,
            };
            var ok: usize = 0;
            // Every world, active and shelved (#704) — see
            // `invalidateTilemapTextures`. `setActiveWorld` removes the
            // active world from `worlds`, so nothing is visited twice.
            ok += reloadWorldTilemaps(self.active_world, provider);
            var wit = self.worlds.valueIterator();
            while (wit.next()) |world| ok += reloadWorldTilemaps(world.*, provider);
            return ok;
        }

        fn reloadWorldTilemaps(world: *Game.World, provider: tilemap_runtime.ImageProvider) usize {
            var ok: usize = 0;
            var it = world.tilemaps.valueIterator();
            while (it.next()) |rt| ok += rt.*.surfaceRestored(provider);
            return ok;
        }

        /// Free every tilemap runtime of the active world. Kept for API
        /// compatibility: the side table itself is owned by `World` (#704)
        /// and freed by `World.deinit`, so `Game.deinit` no longer needs
        /// this — each world (active or shelved) tears its own down.
        pub fn deinitTilemaps(self: *Game) void {
            clearTilemaps(self);
        }
    };
}
