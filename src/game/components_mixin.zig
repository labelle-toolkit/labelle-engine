/// Components mixin — position, parent/child hierarchy, and generic
/// component access (add / set / get / setField / has / remove / fireOnReady),
/// plus the preview-mode `notifyComponentChanged` telemetry helper.
///
/// Extracted verbatim from `game.zig`; behaviour is identical. Intra-cluster
/// calls use lexical sibling-function syntax (`setPosition(self, ...)`) so
/// they resolve inside this struct rather than round-tripping through the
/// `Game` re-export — except `assertEntityAlive`, which stays on `Game`
/// (tombstone-guard cluster) and is reached via `self.assertEntityAlive`.
const std = @import("std");
const core = @import("labelle-core");
const Position = core.Position;
const hooks_types = @import("../hooks_types.zig");
const ComponentPayload = hooks_types.ComponentPayload;
const hierarchy = @import("hierarchy.zig");

/// Returns the components/hierarchy mixin for a given Game type.
pub fn Mixin(comptime Game: type) type {
    const Entity = Game.EntityType;
    const EcsImpl = Game.EcsBackend;
    const Parent = Game.ParentComp;
    const Children = Game.ChildrenComp;

    // Visual components the renderer draws only once the entity is
    // registered via `renderer.trackEntity`. `addSprite` / `addShape` /
    // `addText` / `addIcon` do that; the generic `addComponent` /
    // `setComponent` / `removeComponent` must too, or a visual added
    // through them is simulated but silently never drawn (and one removed
    // through them stays registered). `Text` / `Icon` are `void` on
    // renderers that ship no such visual.
    const visual_types = .{
        .{ Game.SpriteComp, .sprite },
        .{ Game.ShapeComp, .shape },
        .{ Game.TextComp, .text },
        .{ Game.IconComp, .sprite },
    };

    return struct {
        /// Register a matching participant during preparation, never in a query.
        pub fn trackPositionRevision(self: *Game, entity: Entity) !?u64 {
            if (!self.ecs_backend.entityExists(entity)) return null;
            return try self.active_world.position_revisions.track(self.allocator, @intCast(entity));
        }

        pub fn watchPositionDependency(self: *Game, entity: Entity) !void {
            if (!self.ecs_backend.entityExists(entity)) return error.EntityNotAlive;
            try self.active_world.position_revisions.watchPosition(self.allocator, @intCast(entity));
        }

        pub fn watchComponentDependency(self: *Game, comptime T: type) !void {
            try self.active_world.position_revisions.watchComponent(self.allocator, T);
        }

        pub fn dependencyRevision(self: *Game) u64 {
            return self.active_world.position_revisions.dependency_revision;
        }

        /// Explicit companion for unavoidable direct backend/component-pointer writes.
        pub fn invalidateComponentDependency(self: *Game, comptime T: type) void {
            self.active_world.position_revisions.invalidateComponent(T);
        }

        /// Notify after unavoidable raw component membership changes. Field
        /// updates do not require this; shared add/remove APIs notify automatically.
        pub fn invalidateComponentMembership(self: *Game, comptime T: type) void {
            self.active_world.position_revisions.invalidateMembership(T);
        }

        /// Token is scoped to the active world. Pair it with world/entity
        /// identity; never compare tokens across different worlds.
        pub fn positionRevision(self: *Game, entity: Entity) ?u64 {
            if (!self.ecs_backend.entityExists(entity)) return null;
            return self.active_world.position_revisions.get(@intCast(entity));
        }

        /// Slot discovery is preparation work; indexed reads never allocate.
        pub fn positionRevisionSlot(self: *Game, entity: Entity) ?u32 {
            return self.active_world.position_revisions.slot(@intCast(entity));
        }

        pub fn positionRevisionAt(self: *Game, entity: Entity, slot: u32) ?u64 {
            return self.active_world.position_revisions.getAt(@intCast(entity), slot);
        }

        /// Call after unavoidable direct ECS position writes. Shared setters
        /// call this automatically. Includes all descendants, even when the
        /// changed ancestor itself is not a matching participant.
        pub fn invalidatePosition(self: *Game, entity: Entity) void {
            if (self.active_world.position_revisions.entries.count() == 0) return;
            if (self.active_world.position_revisions.hierarchy_untrusted) {
                self.active_world.position_revisions.invalidateAll();
                return;
            }
            invalidatePositionTree(self, entity, 0);
        }

        fn invalidatePositionTree(self: *Game, entity: Entity, depth: usize) void {
            if (depth >= 256) {
                // Malformed/cyclic hierarchy must never leave a token current.
                self.active_world.position_revisions.invalidateAll();
                return;
            }
            if (!self.ecs_backend.entityExists(entity)) return;
            self.active_world.position_revisions.invalidate(@intCast(entity));
            for (getChildren(self, entity)) |child| invalidatePositionTree(self, child, depth + 1);
        }

        pub fn setPosition(self: *Game, entity: Entity, pos: Position) void {
            // Only a first-time add changes tag-set membership; the
            // common per-frame move is an in-place update, so guard the
            // roster invalidation to avoid thrashing the cache every
            // time an entity moves (#653).
            const is_update = self.ecs_backend.hasComponent(entity, Position);
            if (!is_update) self.bumpRoster();
            invalidateComponentDependency(self, Position);
            if (!is_update) invalidateComponentMembership(self, Position);
            self.ecs_backend.addComponent(entity, pos);
            invalidatePosition(self, entity);
            self.renderer.markPositionDirtyWithChildren(EcsImpl, self.ecs_backend, entity);
            notifyComponentChanged(self, entity, pos);
            emitChange(self, entity, Position, if (is_update) .set else .added);
        }

        fn emitChange(self: *Game, entity: Entity, comptime T: type, change: hooks_types.ComponentChange) void {
            const was_notifying = self.component_notification_active;
            self.component_notification_active = true;
            defer self.component_notification_active = was_notifying;
            self.emitHook(.{ .component_changed = .{
                .entity_id = entity,
                .component_name = @typeName(T),
                .change = change,
            } });
        }

        /// Shared by explicit removal and entity teardown. The callback runs
        /// before deletion and may reenter either API without duplicate calls.
        fn isRemoving(self: *Game, entity: Entity, comptime T: type) bool {
            var cursor = self.component_removals;
            while (cursor) |entry| : (cursor = entry.previous) {
                if (entry.entity == @as(u64, @intCast(entity)) and entry.world == @as(*anyopaque, @ptrCast(self.ecs_backend)) and
                    std.mem.eql(u8, entry.component, @typeName(T))) return true;
            }
            return false;
        }

        pub fn fireRemoval(self: *Game, entity: Entity, comptime T: type) void {
            if (!self.ecs_backend.entityExists(entity) or !self.ecs_backend.hasComponent(entity, T) or isRemoving(self, entity, T)) return;
            const frame = @import("component_lifecycle.zig").Removal{
                .entity = @intCast(entity),
                .component = @typeName(T),
                .world = @ptrCast(self.ecs_backend),
                .previous = self.component_removals,
            };
            self.component_removals = &frame;
            defer self.component_removals = frame.previous;
            // Publish first: a type callback may itself delete the component.
            emitChange(self, entity, T, .removing);
            if (!self.ecs_backend.entityExists(entity) or !self.ecs_backend.hasComponent(entity, T)) return;
            if (@typeInfo(T) == .@"struct" and @hasDecl(T, "onRemove")) {
                T.onRemove(ComponentPayload{ .entity_id = @intCast(entity), .game_ptr = @ptrCast(self) });
            }
        }

        /// Registered types plus engine built-ins. Deduplicate aliases so one
        /// component receives one removal notification, not one per name.
        fn destructionTypes() []const type {
            comptime {
                @setEvalBranchQuota(100_000);
                var types: []const type = &.{ Position, Game.ParentComp, Game.ChildrenComp, Game.TextComp, Game.IconComp, Game.PrefabInstanceComp, Game.PrefabChildComp, Game.GizmoDraw, core.VideoComponent };
                // Follow the scene package's authoritative built-in set.
                for (std.enums.values(@import("scene").builtins.Builtin)) |builtin_component| {
                    types = types ++ &[_]type{builtin_component.Type(Game)};
                }
                const Registry = Game.ComponentRegistry;
                if (@hasDecl(Registry, "names") and @hasDecl(Registry, "getType")) {
                    for (Registry.names()) |name| {
                        const T = Registry.getType(name);
                        var found = false;
                        for (types) |existing| {
                            if (existing == T) found = true;
                        }
                        if (!found) types = types ++ &[_]type{T};
                    }
                }
                return types;
            }
        }

        /// Which registered/built-in component types `entity` carries. Taken
        /// just before backend destruction so the watches can be advanced
        /// again afterwards (`invalidateDestroyedComponentWatches`).
        pub const DestroyedComponents = std.StaticBitSet(destructionTypes().len);

        pub fn destroyedComponents(self: *Game, entity: Entity) DestroyedComponents {
            var attached: DestroyedComponents = .empty;
            inline for (comptime destructionTypes(), 0..) |T, i| {
                if (self.ecs_backend.hasComponent(entity, T)) attached.set(i);
            }
            return attached;
        }

        /// Run after backend destruction: a cache refreshed inside a removal
        /// callback saw the components still attached.
        pub fn invalidateDestroyedComponentWatches(self: *Game, attached: DestroyedComponents) void {
            inline for (comptime destructionTypes(), 0..) |T, i| {
                if (attached.isSet(i)) {
                    invalidateComponentDependency(self, T);
                    invalidateComponentMembership(self, T);
                }
            }
        }

        pub fn fireEntityRemovals(self: *Game, entity: Entity) void {
            // Keep completed removals guarded until the entire callback pass
            // finishes: a later sibling callback may try to remove an earlier
            // component that remains attached until backend destruction.
            var completed: [destructionTypes().len]@import("component_lifecycle.zig").Removal = undefined;
            var completed_count: usize = 0;
            const previous = self.component_removals;
            defer self.component_removals = previous;
            inline for (comptime destructionTypes()) |T| {
                if (self.ecs_backend.entityExists(entity) and self.ecs_backend.hasComponent(entity, T)) {
                    // Destruction drops the component without removeComponent,
                    // so component dependency and membership watches are
                    // notified here (registered and built-in types only).
                    invalidateComponentDependency(self, T);
                    invalidateComponentMembership(self, T);
                    fireRemoval(self, entity, T);
                    completed[completed_count] = .{
                        .entity = @intCast(entity),
                        .component = @typeName(T),
                        .world = @ptrCast(self.ecs_backend),
                        .previous = self.component_removals,
                    };
                    self.component_removals = &completed[completed_count];
                    completed_count += 1;
                }
            }
        }

        /// Preview-mode helper. No-op unless `self.preview` is set AND
        /// the editor has subscribed to this component's name. Folded
        /// out by the compiler in non-preview builds because the
        /// `preview` field defaults to `null`.
        ///
        /// Generic over the component type so it can be called from
        /// any setter site without forcing the caller to spell out
        /// `@typeName` + `std.mem.asBytes` boilerplate. The
        /// subscription check runs first so `comp` is never read in
        /// the common "nobody's watching" path.
        pub inline fn notifyComponentChanged(self: *Game, entity: Entity, comp: anytype) void {
            if (self.preview) |*p| {
                // Callers may pass either a value or a `*T` (the
                // generic `addComponent` / `setComponent` accept
                // `anytype`). Strip the pointer so the subscription
                // name and serialized bytes describe the component,
                // not its address.
                const T = @TypeOf(comp);
                if (comptime @typeInfo(T) == .pointer) {
                    const name = @typeName(@typeInfo(T).pointer.child);
                    if (p.isComponentSubscribed(name)) {
                        p.emitComponentChanged(@intCast(entity), name, std.mem.asBytes(comp)) catch {};
                    }
                } else {
                    const name = @typeName(T);
                    if (p.isComponentSubscribed(name)) {
                        p.emitComponentChanged(@intCast(entity), name, std.mem.asBytes(&comp)) catch {};
                    }
                }
            }
        }

        pub fn getPosition(self: *Game, entity: Entity) Position {
            if (self.ecs_backend.getComponent(entity, Position)) |p| return p.*;
            return Position{};
        }

        pub fn getWorldPosition(self: *Game, entity: Entity) Position {
            return hierarchy.computeWorldPos(EcsImpl, Parent, self.ecs_backend, entity, 0);
        }

        pub fn setWorldPosition(self: *Game, entity: Entity, world_pos: Position) void {
            if (self.ecs_backend.getComponent(entity, Parent)) |parent_comp| {
                const parent_world = hierarchy.computeWorldPos(EcsImpl, Parent, self.ecs_backend, parent_comp.entity, 0);
                setPosition(self, entity, .{ .x = world_pos.x - parent_world.x, .y = world_pos.y - parent_world.y });
            } else {
                setPosition(self, entity, world_pos);
            }
        }

        pub fn setParent(self: *Game, child: Entity, parent_entity: Entity, opts: struct {
            inherit_rotation: bool = false,
            inherit_scale: bool = false,
        }) void {
            self.assertEntityAlive(child, "setParent (child)");
            self.assertEntityAlive(parent_entity, "setParent (parent)");
            if (hierarchy.wouldCreateCycle(EcsImpl, Parent, self.ecs_backend, child, parent_entity)) return;

            invalidateComponentDependency(self, Parent);
            invalidateComponentDependency(self, Children);
            if (!self.ecs_backend.hasComponent(child, Parent)) invalidateComponentMembership(self, Parent);
            if (!self.ecs_backend.hasComponent(parent_entity, Children)) invalidateComponentMembership(self, Children);

            if (self.ecs_backend.getComponent(child, Parent)) |old_parent_comp| {
                if (self.ecs_backend.getComponent(old_parent_comp.entity, Children)) |old_children| {
                    old_children.removeChild(child);
                }
            }

            self.ecs_backend.addComponent(child, Parent{
                .entity = parent_entity,
                .inherit_rotation = opts.inherit_rotation,
                .inherit_scale = opts.inherit_scale,
            });

            if (self.ecs_backend.getComponent(parent_entity, Children)) |children_comp| {
                children_comp.addChild(self.allocator, child);
            } else {
                var new_children = Children{};
                new_children.addChild(self.allocator, child);
                self.ecs_backend.addComponent(parent_entity, new_children);
            }

            // Parent (and possibly Children) membership changed via the
            // ecs_backend directly, so invalidate rosters (#653).
            self.bumpRoster();
            invalidatePosition(self, child);
            self.renderer.updateHierarchyFlag(child, true);
            self.renderer.markPositionDirty(child);
        }

        pub fn setParentKeepTransform(self: *Game, child: Entity, parent_entity: Entity, opts: struct {
            inherit_rotation: bool = false,
            inherit_scale: bool = false,
        }) void {
            const world_pos = getWorldPosition(self, child);
            setParent(self, child, parent_entity, opts);
            setWorldPosition(self, child, world_pos);
        }

        pub fn removeParent(self: *Game, child: Entity) void {
            self.assertEntityAlive(child, "removeParent");
            detachFromParent(self, child);
            self.renderer.updateHierarchyFlag(child, false);
            self.renderer.markPositionDirty(child);
        }

        /// List-unlink half of `removeParent` (#701): remove `child` from
        /// its parent's `Children` list and drop the `Parent` component —
        /// without the renderer hierarchy-flag / dirty-position pokes
        /// `removeParent` adds for entities that keep living. Shared by
        /// `removeParent` and the destroy paths (`destroyEntity` /
        /// `destroyEntityOnly`), where transform bookkeeping for the dying
        /// entity would be wasted work (the renderer untracks it right
        /// after). No-op when `child` has no `Parent`.
        ///
        /// The `entityExists` guard on the parent matters on the destroy
        /// paths: teardown order is arbitrary (the scene drain pops
        /// tracked entities in reverse order; a cascade destroys children
        /// while the parent is mid-destroy), so the recorded parent may
        /// already be gone. Sparse-set lookups on the zig-ecs backend are
        /// index-only, so a `getComponent` through a dead id can alias a
        /// recycled entity — a `removeChild` write through that alias
        /// would corrupt an unrelated live entity's list.
        pub fn detachFromParent(self: *Game, child: Entity) void {
            const parent_comp = self.ecs_backend.getComponent(child, Parent) orelse return;
            invalidateComponentDependency(self, Parent);
            invalidateComponentDependency(self, Children);
            invalidateComponentMembership(self, Parent);
            if (self.ecs_backend.entityExists(parent_comp.entity)) {
                if (self.ecs_backend.getComponent(parent_comp.entity, Children)) |children_comp| {
                    children_comp.removeChild(child);
                }
            }
            self.ecs_backend.removeComponent(child, Parent);
            invalidatePosition(self, child);
            // Parent membership changed via the ecs_backend directly, so
            // invalidate rosters (#653).
            self.bumpRoster();
        }

        pub fn removeParentKeepTransform(self: *Game, child: Entity) void {
            const world_pos = getWorldPosition(self, child);
            removeParent(self, child);
            setPosition(self, child, world_pos);
        }

        pub fn getParent(self: *Game, entity: Entity) ?Entity {
            if (self.ecs_backend.getComponent(entity, Parent)) |p| return p.entity;
            return null;
        }

        pub fn getChildren(self: *Game, entity: Entity) []const Entity {
            if (self.ecs_backend.getComponent(entity, Children)) |c| return c.getChildren();
            return &.{};
        }

        pub fn hasChildren(self: *Game, entity: Entity) bool {
            if (self.ecs_backend.getComponent(entity, Children)) |c| return c.count() > 0;
            return false;
        }

        pub fn isRoot(self: *Game, entity: Entity) bool {
            return !self.ecs_backend.hasComponent(entity, Parent);
        }

        // ── Generic Component Access ──────────────────────────────

        pub fn addComponent(self: *Game, entity: Entity, component: anytype) void {
            invalidateComponentDependency(self, @TypeOf(component));
            if (self.active_world.position_revisions.watchesMembership(@TypeOf(component)) and !self.ecs_backend.hasComponent(entity, @TypeOf(component))) invalidateComponentMembership(self, @TypeOf(component));
            // `Children` owns a heap list; overwriting it by value would leak
            // the old allocation. The engine manages it via setParent/destroy,
            // but this is a public path — free any existing one first.
            if (@TypeOf(component) == Children) {
                if (self.ecs_backend.getComponent(entity, Children)) |old| old.deinit(self.allocator);
            }
            if (@TypeOf(component) == Parent) {
                setParent(self, entity, component.entity, .{ .inherit_rotation = component.inherit_rotation, .inherit_scale = component.inherit_scale });
            } else {
                self.ecs_backend.addComponent(entity, component);
                if (@TypeOf(component) == Position) invalidatePosition(self, entity);
                if (@TypeOf(component) == Children) self.active_world.position_revisions.invalidateHierarchy();
            }
            trackVisual(self, entity, @TypeOf(component));
            // Tag-set membership may have changed — invalidate rosters
            // (#653). Over-invalidation on a re-add is safe: it just
            // forces the next `entitiesWith` read to re-query.
            self.bumpRoster();
            const T = @TypeOf(component);
            notifyComponentChanged(self, entity, component);
            if (T == Position) self.renderer.markPositionDirtyWithChildren(EcsImpl, self.ecs_backend, entity);
            emitChange(self, entity, T, .added);
            if (!self.ecs_backend.entityExists(entity) or !self.ecs_backend.hasComponent(entity, T)) return;
            if (@typeInfo(T) == .@"struct" and @hasDecl(T, "onAdd")) {
                T.onAdd(ComponentPayload{ .entity_id = @intCast(entity), .game_ptr = @ptrCast(self) });
            }
        }

        pub fn setComponent(self: *Game, entity: Entity, component: anytype) void {
            invalidateComponentDependency(self, @TypeOf(component));
            const T = @TypeOf(component);
            const is_update = self.ecs_backend.hasComponent(entity, T);
            if (!is_update) invalidateComponentMembership(self, T);
            // Overwriting a `Children` by value would leak its old heap list
            // (see `addComponent`) — free it first on a genuine replace.
            if (T == Children and is_update) {
                if (self.ecs_backend.getComponent(entity, Children)) |old| old.deinit(self.allocator);
            }
            if (@TypeOf(component) == Parent) {
                setParent(self, entity, component.entity, .{ .inherit_rotation = component.inherit_rotation, .inherit_scale = component.inherit_scale });
            } else {
                self.ecs_backend.addComponent(entity, component);
                if (@TypeOf(component) == Position) invalidatePosition(self, entity);
                if (@TypeOf(component) == Children) self.active_world.position_revisions.invalidateHierarchy();
            }
            // A genuine add changes tag-set membership; an in-place
            // update does not — only invalidate rosters in the former
            // case so per-field updates via `setComponent` don't thrash
            // the cache (#653).
            if (!is_update) {
                trackVisual(self, entity, T);
                self.bumpRoster();
            }
            notifyComponentChanged(self, entity, component);
            if (T == Position) self.renderer.markPositionDirtyWithChildren(EcsImpl, self.ecs_backend, entity);
            emitChange(self, entity, T, if (is_update) .set else .added);
            if (!self.ecs_backend.entityExists(entity) or !self.ecs_backend.hasComponent(entity, T)) return;
            if (@typeInfo(T) == .@"struct") {
                if (is_update and @hasDecl(T, "onSet")) {
                    T.onSet(ComponentPayload{ .entity_id = @intCast(entity), .game_ptr = @ptrCast(self) });
                } else if (!is_update and @hasDecl(T, "onAdd")) {
                    T.onAdd(ComponentPayload{ .entity_id = @intCast(entity), .game_ptr = @ptrCast(self) });
                }
            }
        }

        pub fn getComponent(self: *Game, entity: Entity, comptime T: type) ?*T {
            return self.ecs_backend.getComponent(entity, T);
        }

        /// Writes a single field of component `T` on `entity` in place.
        ///
        /// Silently no-ops when the entity does not have a component
        /// of type `T` — same semantics as `getComponent` returning
        /// `null`. This matches the flow-codegen runtime contract:
        /// generated `OnUpdate` flows that touch a missing component
        /// should not crash the game loop.
        ///
        /// The `comptime field: std.meta.FieldEnum(T)` selector keeps
        /// the call site type-checked end-to-end. The flow-codegen
        /// emits `game.setField(Position, .x, entity, value)`.
        ///
        /// Preview telemetry is fired after the mutation through the
        /// same `notifyComponentChanged` path used by `setComponent`,
        /// so the editor sees an updated component frame when it has
        /// subscribed to `T`. For `Position` specifically the renderer's
        /// dirty-tracking is also poked (mirroring `setPosition`) so
        /// a flow that nudges `Position.x` doesn't drift the on-screen
        /// sprite out of sync with the ECS state.
        pub fn setField(
            self: *Game,
            comptime T: type,
            comptime field: std.meta.FieldEnum(T),
            entity: Entity,
            value: @FieldType(T, @tagName(field)),
        ) void {
            const comp_ptr = self.ecs_backend.getComponent(entity, T) orelse return;
            invalidateComponentDependency(self, T);
            if (T == Parent) {
                var updated = comp_ptr.*;
                @field(updated, @tagName(field)) = value;
                setParent(self, entity, updated.entity, .{ .inherit_rotation = updated.inherit_rotation, .inherit_scale = updated.inherit_scale });
                const actual = self.ecs_backend.getComponent(entity, Parent) orelse return;
                notifyComponentChanged(self, entity, actual);
            } else {
                @field(comp_ptr.*, @tagName(field)) = value;
                if (T == Children) self.active_world.position_revisions.invalidateHierarchy();
                if (T == Position) {
                    invalidatePosition(self, entity);
                    self.renderer.markPositionDirtyWithChildren(EcsImpl, self.ecs_backend, entity);
                }
                notifyComponentChanged(self, entity, comp_ptr);
            }
            emitChange(self, entity, T, .set);
            if (!self.ecs_backend.entityExists(entity) or !self.ecs_backend.hasComponent(entity, T)) return;
            if (@typeInfo(T) == .@"struct" and @hasDecl(T, "onSet")) {
                T.onSet(ComponentPayload{ .entity_id = @intCast(entity), .game_ptr = @ptrCast(self) });
            }
        }

        pub fn hasComponent(self: *Game, entity: Entity, comptime T: type) bool {
            return self.ecs_backend.hasComponent(entity, T);
        }

        pub fn removeComponent(self: *Game, entity: Entity, comptime T: type) void {
            // The outer removal owns deletion; keep data readable until both
            // the native hook and the type callback have returned.
            if (isRemoving(self, entity, T)) return;
            const had_component = self.ecs_backend.hasComponent(entity, T);
            if (had_component) invalidateComponentMembership(self, T);
            invalidateComponentDependency(self, T);
            // Invalidate again once removal completes (or a callback ended
            // it early): a cache refreshed from inside a removal callback
            // still saw the attached component.
            defer {
                invalidateComponentDependency(self, T);
                if (had_component) invalidateComponentMembership(self, T);
            }
            fireRemoval(self, entity, T);
            if (!self.ecs_backend.entityExists(entity) or !self.ecs_backend.hasComponent(entity, T)) return;
            // Free `Children`'s heap list before the by-value drop — the
            // engine strips it via detach/destroy, but this is a public path.
            if (T == Children) {
                if (self.ecs_backend.getComponent(entity, Children)) |old| old.deinit(self.allocator);
            }
            if (T == Parent) {
                removeParent(self, entity);
            } else {
                if (T == Position) invalidatePosition(self, entity);
                if (T == Children) self.active_world.position_revisions.invalidateHierarchy();
                if (comptime isVisual(T)) self.renderer.untrackEntity(entity);
                self.ecs_backend.removeComponent(entity, T);
            }
            // Tag-set membership changed — invalidate rosters (#653).
            self.bumpRoster();
        }

        fn isVisual(comptime T: type) bool {
            if (T == void) return false;
            inline for (visual_types) |v| {
                if (v[0] == T) return true;
            }
            return false;
        }

        /// Register a visual component added through the generic path with
        /// the renderer — the same `trackEntity` call `addSprite` /
        /// `addShape` / `addText` / `addIcon` make. No-op for non-visual
        /// types. `trackEntity` is keyed by entity, so a repeat is harmless.
        fn trackVisual(self: *Game, entity: Entity, comptime T: type) void {
            if (T == void) return;
            inline for (visual_types) |v| {
                if (v[0] == T) {
                    self.renderer.trackEntity(entity, v[1]);
                    return;
                }
            }
        }

        /// Fire onReady for a component type on a given entity.
        /// Called by the scene loader after ALL components have been added,
        /// so onReady callbacks can safely access sibling components.
        pub fn fireOnReady(self: *Game, entity: Entity, comptime T: type) void {
            if (@typeInfo(T) == .@"struct" and @hasDecl(T, "onReady")) {
                T.onReady(ComponentPayload{ .entity_id = @intCast(entity), .game_ptr = @ptrCast(self) });
            }
        }
    };
}
