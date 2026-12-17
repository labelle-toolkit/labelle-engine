/// Animation-runtime mixin — shared JSONC animation definitions
/// (`loadAnimationJsoncSource`), `SpriteAnimation` binding/selection and
/// resident-atlas validation, plus marker-target identity.
const std = @import("std");

/// Returns the animation-runtime mixin for a given Game type.
pub fn Mixin(comptime Game: type) type {
    return struct {
        pub fn nextAnimationIdentity(self: *Game) u64 {
            self.animation_identity = std.math.add(u64, self.animation_identity, 1) catch
                @panic("animation identity exhausted");
            return self.animation_identity;
        }

        /// Recheck at delivery and in gameplay handlers before touching the
        /// target. A rebind preserves target identity but changes playback id.
        pub fn isAnimationMarkerTargetAlive(self: *Game, event: anytype) bool {
            if (comptime !Game.ComponentRegistry.has("SpriteAnimation")) return false;
            const entity = std.math.cast(Game.EntityType, event.entity) orelse return false;
            if (!self.ecs_backend.entityExists(entity)) return false;
            const anim = self.ecs_backend.getComponent(entity, @import("animation").sprite_animation_mod.SpriteAnimation) orelse return false;
            return event.target_id != 0 and anim.marker_target_id == event.target_id;
        }
        /// Register a shared JSONC definition before loading scenes/prefabs.
        /// The game owns both strings and frame tables until deinit.
        pub fn loadAnimationJsoncSource(self: *Game, name: []const u8, source: []const u8) !void {
            self.animation_library.load(name, source) catch |err| {
                self.log.err("animation '{s}': {s}", .{ name, @errorName(err) });
                return err;
            };
        }

        /// Bind a freshly deserialized component. Inline definitions retain
        /// their existing behavior. This does not require resident atlases.
        pub fn bindSpriteAnimation(self: *Game, anim: *@import("animation").sprite_animation_mod.SpriteAnimation) !void {
            // Replacing an unfinished cursor would erase a crossing whose
            // enqueue failed. Drain it first; the supported select API below
            // checks before changing the old clip or its borrowed frame table.
            if ((Game.engineEventWanted("engine__anim_marker") or Game.engineEventWanted("engine__anim_complete") or Game.engineEventWanted("engine__anim_loop")) and anim.markers.len != 0 and anim.marker_cursor.pending()) return error.PendingAnimationMarkers;
            if (anim.definition.len == 0) {
                if (anim.markers.len != 0) return error.MarkerDefinitionRequired;
                if (anim.clip.len != 0) return error.AnimationDefinitionRequired;
                if (anim.frames.len == 0 or anim.frames.len > 255) return error.InvalidAnimationFrames;
                return;
            }
            if (anim.frames.len != 0) return error.AmbiguousAnimationFrames;
            const def = self.animation_library.get(anim.definition) orelse return error.UnknownAnimationDefinition;
            const clip = def.find(anim.clip) orelse return error.UnknownAnimationClip;
            // Queued marker strings must survive prefab arenas and rebinds.
            anim.definition = self.animation_library.definitions.getEntry(anim.definition).?.key_ptr.*;
            anim.clip = clip.name;
            anim.frames = clip.frames;
            anim.markers = clip.markers;
            anim.marker_cursor = .{};
            if (anim.marker_target_id == 0) anim.marker_target_id = self.nextAnimationIdentity();
            anim.marker_playback_id = self.nextAnimationIdentity();
            anim.marker_stalled = false;
            anim.frame = 0;
            anim.timer = 0;
            anim.forward = true;
            anim.finished_emitted = false;
            anim.repetition = 0;
            anim.definition_dirty = true;
            anim.definition_validated = false;
        }

        /// Select/restart a shared clip atomically. A retained crossing applies
        /// backpressure to replacement too; on error the old player is intact.
        pub fn selectSpriteAnimation(self: *Game, anim: *@import("animation").sprite_animation_mod.SpriteAnimation, definition: []const u8, clip: []const u8) !void {
            var next = anim.*;
            next.definition = definition;
            next.clip = clip;
            next.frames = &.{};
            try self.bindSpriteAnimation(&next);
            anim.* = next;
        }

        /// Call only after the clip's atlases are resident. The automatic
        /// atlas resolver does this after the current scene's manifest gate.
        pub fn validateSpriteAnimation(self: *Game, anim: *const @import("animation").sprite_animation_mod.SpriteAnimation) !void {
            for (anim.frames, 0..) |key, index| {
                if (!hasResidentFrame(self, key)) {
                    if (uiAtlasWith(self, key)) |ui_atlas| {
                        self.log.err("animation '{s}', clip '{s}', frame {d}: atlas key '{s}' is not in a resident world atlas; UI atlas '{s}' has it, but world sprites skip UI atlases (markUiAtlas)", .{ anim.definition, anim.clip, index, key, ui_atlas });
                    } else {
                        self.log.err("animation '{s}', clip '{s}', frame {d}: atlas key '{s}' not found", .{ anim.definition, anim.clip, index, key });
                    }
                    return error.MissingAnimationFrame;
                }
            }
        }

        fn sceneManifest(self: *Game) ?[]const []const u8 {
            const name = self.current_scene_name orelse return null;
            const entry = self.scenes.get(name) orelse return null;
            return if (entry.assets.len == 0) null else entry.assets;
        }

        /// A loaded UI atlas that has `key`, for the error message (#976).
        fn uiAtlasWith(self: *Game, key: []const u8) ?[]const u8 {
            var it = self.atlas_manager.atlases.iterator();
            while (it.next()) |entry| {
                if (!self.atlas_manager.isUiAtlas(entry.key_ptr.*)) continue;
                if (entry.value_ptr.isLoaded() and entry.value_ptr.has(key)) return entry.key_ptr.*;
            }
            return null;
        }

        /// UI atlases (`markUiAtlas`, #962) don't count: animation frames are
        /// drawn through the world `findSprite`, which skips them (#976).
        fn hasResidentFrame(self: *Game, key: []const u8) bool {
            if (sceneManifest(self)) |manifest| {
                for (manifest) |name| {
                    if (self.atlas_manager.isUiAtlas(name)) continue;
                    const atlas = self.atlas_manager.getAtlas(name) orelse continue;
                    if (atlas.isLoaded() and atlas.has(key)) return true;
                }
            } else {
                // Imperative loading: the caller chooses when to validate,
                // but pending metadata never counts as a resident frame.
                var it = self.atlas_manager.atlases.iterator();
                while (it.next()) |entry| {
                    if (self.atlas_manager.isUiAtlas(entry.key_ptr.*)) continue;
                    if (entry.value_ptr.isLoaded() and entry.value_ptr.has(key)) return true;
                }
            }
            return false;
        }

        /// Validate only when a real scene manifest has become resident.
        /// Without one, the imperative caller owns the readiness boundary.
        pub fn validateSceneSpriteAnimations(self: *Game) void {
            const manifest = sceneManifest(self) orelse return;
            if (!self.assets.allReady(manifest)) return;
            const Animation = @import("animation").sprite_animation_mod.SpriteAnimation;
            if (comptime Game.ComponentRegistry.has("SpriteAnimation") and Game.ComponentRegistry.getType("SpriteAnimation") == Animation) {
                var view = self.ecs_backend.view(.{Animation}, .{});
                defer view.deinit();
                while (view.next()) |entity| {
                    const anim = self.ecs_backend.getComponent(entity, Animation).?;
                    if (anim.definition.len == 0 or anim.definition_validated) continue;
                    self.validateSpriteAnimation(anim) catch {
                        anim.speed = 0;
                    };
                    anim.definition_validated = true;
                }
            }
        }
    };
}
