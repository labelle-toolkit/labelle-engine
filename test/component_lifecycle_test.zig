const std = @import("std");
const testing = std.testing;
const engine = @import("engine");
const core = @import("labelle-core");

var sets: usize = 0;
var removes: usize = 0;
var remove_action: enum { none, remove_self, destroy_self, switch_world } = .none;
var callback_switch_blocked: bool = false;
var sibling_removes: usize = 0;

const Sibling = struct {
    pub fn onRemove(p: engine.ComponentPayload) void {
        sibling_removes += 1;
        p.getGame(Game).removeComponent(@intCast(p.entity_id), Footprint);
    }
};

const Footprint = struct {
    width: f32 = 1,

    pub fn onSet(p: engine.ComponentPayload) void {
        const game = p.getGame(Game);
        std.debug.assert(game.getComponent(@intCast(p.entity_id), Footprint).?.width == 4);
        sets += 1;
    }

    pub fn onRemove(p: engine.ComponentPayload) void {
        const game = p.getGame(Game);
        const entity: u32 = @intCast(p.entity_id);
        std.debug.assert(game.getComponent(entity, Footprint) != null);
        removes += 1;
        switch (remove_action) {
            .none => {},
            .remove_self => game.removeComponent(entity, Footprint),
            .destroy_self => game.destroyEntity(entity),
            .switch_world => {
                game.setActiveWorld("destination") catch |err| {
                    callback_switch_blocked = err == error.WorldMutationInProgress;
                    return;
                };
            },
        }
    }
};

const Recorder = struct {
    ctx: engine.HookContext = .{},
    positions: usize = 0,
    removing: usize = 0,
    destroyed: usize = 0,
    last_change: engine.ComponentChange = .added,
    last_x: f32 = 0,
    remove_on_change: bool = false,
    switch_world_on_remove: bool = false,
    hook_switch_blocked: bool = false,
    switch_world_on_write: bool = false,
    parent_sets: usize = 0,
    revision_at_removing: u64 = 0,

    pub fn component_changed(self: *Recorder, p: engine.ComponentChangeInfo(u32)) void {
        const game = self.ctx.gameAs(Game);
        // Immediate, before removal, and available with preview disabled.
        std.debug.assert(game.ecs_backend.entityExists(p.entity_id));
        if (std.mem.eql(u8, p.component_name, @typeName(core.Position))) {
            self.positions += 1;
            self.last_change = p.change;
            self.last_x = game.getPosition(p.entity_id).x;
        }
        if (std.mem.eql(u8, p.component_name, @typeName(Game.ParentComp)) and p.change == .set) self.parent_sets += 1;
        if (std.mem.eql(u8, p.component_name, @typeName(Footprint)) and p.change == .removing) {
            std.debug.assert(game.getComponent(p.entity_id, Footprint) != null);
            self.removing += 1;
            self.revision_at_removing = game.dependencyRevision();
            if (self.switch_world_on_remove) {
                game.setActiveWorld("destination") catch |err| {
                    self.hook_switch_blocked = err == error.WorldMutationInProgress;
                    return;
                };
            }
        }
        if (self.switch_world_on_write and p.change != .removing) {
            game.setActiveWorld("destination") catch |err| {
                self.hook_switch_blocked = err == error.WorldMutationInProgress;
                return;
            };
        }
        if (self.remove_on_change and std.mem.eql(u8, p.component_name, @typeName(Footprint))) {
            game.removeComponent(p.entity_id, Footprint);
        }
    }

    pub fn entity_destroyed(self: *Recorder, p: anytype) void {
        std.debug.assert(!self.ctx.gameAs(Game).ecs_backend.entityExists(p.entity_id));
        self.destroyed += 1;
    }
};

const Components = engine.ComponentRegistry(.{ .Footprint = Footprint, .Alias = Footprint, .Position = core.Position, .Sibling = Sibling });
const Game = engine.GameConfig(core.StubRender(u32), core.MockEcsBackend(u32), engine.StubInput, engine.StubAudio, engine.StubVideo, engine.StubGui, *Recorder, core.StubLogSink, Components, &.{}, void);

test "position setters notify synchronously without preview or a game event subscriber" {
    var recorder = Recorder{};
    var game = Game.init(testing.allocator);
    defer game.deinit();
    game.setHooks(&recorder);
    const entity = game.createEntity();
    game.setPosition(entity, .{ .x = 1 });
    try testing.expectEqual(@as(usize, 1), recorder.positions);
    try testing.expectEqual(engine.ComponentChange.added, recorder.last_change);
    game.setPosition(entity, .{ .x = 2 });
    game.setWorldPosition(entity, .{ .x = 3 });
    game.setField(core.Position, .x, entity, 4);
    game.setComponent(entity, core.Position{ .x = 5 });
    try testing.expectEqual(@as(usize, 5), recorder.positions);
    try testing.expectEqual(engine.ComponentChange.set, recorder.last_change);
    try testing.expectEqual(@as(f32, 5), recorder.last_x);
}

test "field mutation calls onSet after writing; absent removal does not call onRemove" {
    sets = 0;
    removes = 0;
    remove_action = .none;
    var game = Game.init(testing.allocator);
    defer game.deinit();
    const entity = game.createEntity();
    game.setField(Footprint, .width, entity, 4);
    game.removeComponent(entity, Footprint);
    try testing.expectEqual(@as(usize, 0), sets);
    try testing.expectEqual(@as(usize, 0), removes);
    game.addComponent(entity, Footprint{});
    game.setField(Footprint, .width, entity, 4);
    try testing.expectEqual(@as(usize, 1), sets);
    game.removeComponent(entity, Footprint);
    game.removeComponent(entity, Footprint);
    try testing.expectEqual(@as(usize, 1), removes);
}

test "both destroy APIs call onRemove once while readable, even with aliases and reentry" {
    inline for (.{ false, true }) |only| {
        inline for (.{ .none, .remove_self, .destroy_self }) |action| {
            removes = 0;
            remove_action = action;
            var recorder = Recorder{};
            var game = Game.init(testing.allocator);
            defer game.deinit();
            game.setHooks(&recorder);
            const entity = game.createEntity();
            game.addComponent(entity, Footprint{});
            if (only) game.destroyEntityOnly(entity) else game.destroyEntity(entity);
            game.destroyEntity(entity);
            try testing.expectEqual(@as(usize, 1), removes);
            try testing.expectEqual(@as(usize, 1), recorder.removing);
            try testing.expectEqual(@as(usize, 1), recorder.destroyed);
            try testing.expect(!game.ecs_backend.entityExists(entity));
        }
    }
}

test "explicit onRemove may destroy the entity without repeated callbacks" {
    removes = 0;
    remove_action = .destroy_self;
    var game = Game.init(testing.allocator);
    defer game.deinit();
    const entity = game.createEntity();
    game.addComponent(entity, Footprint{});
    game.removeComponent(entity, Footprint);
    try testing.expectEqual(@as(usize, 1), removes);
    try testing.expect(!game.ecs_backend.entityExists(entity));
}

test "hook receivers may remove the changed component without stale pointer use" {
    removes = 0;
    remove_action = .none;
    var recorder = Recorder{ .remove_on_change = true };
    var game = Game.init(testing.allocator);
    defer game.deinit();
    game.setHooks(&recorder);
    const entity = game.createEntity();
    game.addComponent(entity, Footprint{});
    try testing.expect(!game.hasComponent(entity, Footprint));
    try testing.expectEqual(@as(usize, 1), recorder.removing);
    try testing.expectEqual(@as(usize, 1), removes);
}

test "cascading deletion calls child and parent removals exactly once" {
    removes = 0;
    remove_action = .destroy_self;
    var recorder = Recorder{};
    var game = Game.init(testing.allocator);
    defer game.deinit();
    game.setHooks(&recorder);
    const parent = game.createEntity();
    const child = game.createEntity();
    game.addComponent(parent, Footprint{});
    game.addComponent(child, Footprint{});
    game.setParent(child, parent, .{});
    game.destroyEntity(parent);
    try testing.expectEqual(@as(usize, 2), removes);
    try testing.expectEqual(@as(usize, 2), recorder.destroyed);
}

test "a later destruction callback cannot repeat an earlier component removal" {
    removes = 0;
    sibling_removes = 0;
    remove_action = .none;
    var game = Game.init(testing.allocator);
    defer game.deinit();
    const entity = game.createEntity();
    game.addComponent(entity, Footprint{});
    game.addComponent(entity, Sibling{});
    game.destroyEntity(entity);
    try testing.expectEqual(@as(usize, 1), removes);
    try testing.expectEqual(@as(usize, 1), sibling_removes);
}

test "removal and destruction cannot switch worlds with overlapping entity ids" {
    for (0..3) |operation| {
        removes = 0;
        remove_action = .switch_world;
        callback_switch_blocked = false;
        var recorder = Recorder{ .switch_world_on_remove = true };
        var game = Game.init(testing.allocator);
        defer game.deinit();
        game.setHooks(&recorder);
        try game.createWorld("source");
        try game.createWorld("destination");
        try game.setActiveWorld("destination");
        const other = game.createEntity();
        game.addComponent(other, Footprint{ .width = 9 });
        try game.setActiveWorld("source");
        const entity = game.createEntity();
        try testing.expectEqual(other, entity);
        game.addComponent(entity, Footprint{});
        switch (operation) {
            0 => game.removeComponent(entity, Footprint),
            1 => game.destroyEntity(entity),
            2 => game.destroyEntityOnly(entity),
            else => unreachable,
        }
        try testing.expect(recorder.hook_switch_blocked);
        try testing.expect(callback_switch_blocked);
        try testing.expectEqual(@as(usize, 1), removes);
        try testing.expectEqualStrings("source", game.getActiveWorldName().?);
        try testing.expectEqual(operation == 0, game.ecs_backend.entityExists(entity));
        if (operation == 0) try testing.expect(!game.hasComponent(entity, Footprint));
        try game.setActiveWorld("destination");
        try testing.expectEqual(@as(f32, 9), game.getComponent(other, Footprint).?.width);
    }
}

test "write notification cannot redirect onSet to a component in another world" {
    sets = 0;
    var recorder = Recorder{};
    var game = Game.init(testing.allocator);
    defer game.deinit();
    game.setHooks(&recorder);
    try game.createWorld("source");
    try game.createWorld("destination");
    try game.setActiveWorld("destination");
    const other = game.createEntity();
    game.addComponent(other, Footprint{ .width = 9 });
    try game.setActiveWorld("source");
    const entity = game.createEntity();
    try testing.expectEqual(other, entity);
    game.addComponent(entity, Footprint{});
    recorder.switch_world_on_write = true;
    game.setField(Footprint, .width, entity, 4);
    try testing.expect(recorder.hook_switch_blocked);
    try testing.expectEqual(@as(usize, 1), sets);
    try testing.expectEqual(@as(f32, 4), game.getComponent(entity, Footprint).?.width);
    try game.setActiveWorld("destination");
    try testing.expectEqual(@as(f32, 9), game.getComponent(other, Footprint).?.width);
}

test "Parent field writes still publish a native change hook" {
    var recorder = Recorder{};
    var game = Game.init(testing.allocator);
    defer game.deinit();
    game.setHooks(&recorder);
    const a = game.createEntity();
    const b = game.createEntity();
    const child = game.createEntity();
    game.setParent(child, a, .{});
    game.setField(Game.ParentComp, .entity, child, b);
    try testing.expectEqual(@as(usize, 1), recorder.parent_sets);
    try testing.expectEqual(child, game.getChildren(b)[0]);
}

test "destroying an entity notifies watches on the registered components it carries" {
    var recorder = Recorder{};
    var game = Game.init(testing.allocator);
    defer game.deinit();
    game.setHooks(&recorder);
    try game.watchComponentDependency(Footprint);
    try game.active_world.position_revisions.watchMembership(testing.allocator, Footprint);
    const destroyed = game.createEntity();
    const destroyed_only = game.createEntity();
    game.addComponent(destroyed, Footprint{});
    game.addComponent(destroyed_only, Footprint{});
    var dependency = game.dependencyRevision();
    var membership = game.active_world.position_revisions.membership_revision;
    game.destroyEntity(destroyed);
    try testing.expect(game.dependencyRevision() != dependency);
    try testing.expect(game.active_world.position_revisions.membership_revision != membership);
    dependency = game.dependencyRevision();
    membership = game.active_world.position_revisions.membership_revision;
    game.destroyEntityOnly(destroyed_only);
    try testing.expect(game.dependencyRevision() != dependency);
    try testing.expect(game.active_world.position_revisions.membership_revision != membership);
}

test "a cache refreshed inside a removal callback is stale once the removal completes" {
    remove_action = .none;
    var recorder = Recorder{};
    var game = Game.init(testing.allocator);
    defer game.deinit();
    game.setHooks(&recorder);
    try game.watchComponentDependency(Footprint);
    const entity = game.createEntity();
    game.addComponent(entity, Footprint{});
    game.removeComponent(entity, Footprint);
    try testing.expectEqual(@as(usize, 1), recorder.removing);
    try testing.expect(game.dependencyRevision() != recorder.revision_at_removing);
}

test "a cache refreshed inside a destruction callback is stale once the entity is gone" {
    remove_action = .none;
    var recorder = Recorder{};
    var game = Game.init(testing.allocator);
    defer game.deinit();
    game.setHooks(&recorder);
    try game.watchComponentDependency(Footprint);
    const destroyed = game.createEntity();
    const destroyed_only = game.createEntity();
    game.addComponent(destroyed, Footprint{});
    game.addComponent(destroyed_only, Footprint{});
    game.destroyEntity(destroyed);
    try testing.expectEqual(@as(usize, 1), recorder.removing);
    try testing.expect(game.dependencyRevision() != recorder.revision_at_removing);
    game.destroyEntityOnly(destroyed_only);
    try testing.expectEqual(@as(usize, 2), recorder.removing);
    try testing.expect(game.dependencyRevision() != recorder.revision_at_removing);
}
