//! A visual component added through the generic `addComponent` /
//! `setComponent` path must be registered with the renderer, exactly like
//! `addSprite` / `addShape` do — otherwise the entity is simulated but
//! silently never drawn. Removing one through `removeComponent` must
//! unregister it (#984). Found while migrating bouncing-ball#7: a ball spawned
//! with `addComponent(e, ShapeComp{...})` was invisible with no error.
//!
//! Uses a local `TrackingRenderer` that records which entities are tracked
//! and as which visual type.

const std = @import("std");
const testing = std.testing;
const core = @import("labelle-core");
const engine = @import("engine");

const MockEcs = core.MockEcsBackend(u32);

fn TrackingRenderer(comptime Entity: type) type {
    return struct {
        const Self = @This();

        pub const Sprite = struct {
            sprite_name: []const u8 = "",
            visible: bool = true,
            z_index: i16 = 0,
            layer: enum { default } = .default,
        };
        pub const Shape = struct {
            radius: f32 = 0,
            visible: bool = true,
            z_index: i16 = 0,
            layer: enum { default } = .default,
        };

        tracked: std.AutoHashMap(Entity, core.VisualType),

        pub fn init(allocator: std.mem.Allocator) Self {
            return .{ .tracked = std.AutoHashMap(Entity, core.VisualType).init(allocator) };
        }
        pub fn deinit(self: *Self) void {
            self.tracked.deinit();
        }
        pub fn trackEntity(self: *Self, entity: Entity, visual_type: core.VisualType) void {
            self.tracked.put(entity, visual_type) catch {};
        }
        pub fn untrackEntity(self: *Self, entity: Entity) void {
            _ = self.tracked.remove(entity);
        }
        pub fn markPositionDirty(_: *Self, _: Entity) void {}
        pub fn markPositionDirtyWithChildren(_: *Self, comptime _: type, _: anytype, _: Entity) void {}
        pub fn updateHierarchyFlag(_: *Self, _: Entity, _: bool) void {}
        pub fn markVisualDirty(_: *Self, _: Entity) void {}
        pub fn sync(_: *Self, comptime _: type, _: anytype) void {}
        pub fn render(_: *Self) void {}
        pub fn setScreenHeight(_: *Self, _: f32) void {}
        pub fn clear(self: *Self) void {
            self.tracked.clearRetainingCapacity();
        }
        pub fn renderGizmoDraws(_: *Self, _: []const core.GizmoDraw) void {}
        pub fn hasEntity(self: *const Self, entity: Entity) bool {
            return self.tracked.contains(entity);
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

const Game = engine.GameConfig(
    TrackingRenderer(MockEcs.Entity),
    MockEcs,
    engine.StubInput,
    engine.StubAudio,
    engine.StubVideo,
    engine.StubGui,
    void,
    engine.StubLogSink,
    EmptyComponents,
    &.{},
    void,
);

test "addComponent(Shape) registers the entity with the renderer" {
    var game = Game.init(testing.allocator);
    defer game.deinit();

    const e = game.createEntity();
    game.addComponent(e, core.Position{ .x = 1, .y = 2 });
    try testing.expect(!game.renderer.tracked.contains(e));

    game.addComponent(e, Game.ShapeComp{ .radius = 4 });
    try testing.expectEqual(core.VisualType.shape, game.renderer.tracked.get(e).?);
}

test "setComponent(Sprite) on a new component registers it; an update keeps it" {
    var game = Game.init(testing.allocator);
    defer game.deinit();

    const e = game.createEntity();
    game.setComponent(e, Game.SpriteComp{ .sprite_name = "a" });
    try testing.expectEqual(core.VisualType.sprite, game.renderer.tracked.get(e).?);

    game.setComponent(e, Game.SpriteComp{ .sprite_name = "b" });
    try testing.expectEqual(core.VisualType.sprite, game.renderer.tracked.get(e).?);
}

test "removeComponent(Shape) unregisters the entity from the renderer" {
    var game = Game.init(testing.allocator);
    defer game.deinit();

    const e = game.createEntity();
    game.addComponent(e, Game.ShapeComp{ .radius = 4 });
    try testing.expect(game.renderer.tracked.contains(e));

    game.removeComponent(e, Game.ShapeComp);
    try testing.expect(!game.renderer.tracked.contains(e));
    try testing.expect(!game.hasComponent(e, Game.ShapeComp));
}

test "addShape and addComponent(Shape) leave the renderer in the same state" {
    var game = Game.init(testing.allocator);
    defer game.deinit();

    const a = game.createEntity();
    const b = game.createEntity();
    game.addShape(a, .{ .radius = 4 });
    game.addComponent(b, Game.ShapeComp{ .radius = 4 });
    try testing.expectEqual(game.renderer.tracked.get(a).?, game.renderer.tracked.get(b).?);
}
