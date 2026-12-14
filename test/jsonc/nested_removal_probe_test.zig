//! Own-removal diagnostics for a prefab reference's bare overrides
//! (#807).
//!
//! `warnOverrideOnlyNestedComponents` routes a reference's removal of a
//! component its prefab ROOT does not declare to either the
//! prefab-specific `@ref`-guidance warning
//! (`override-root-attach:<prefab>:<component>`, a nested entity
//! carries it) or the prefab-agnostic no-op warning
//! (`noop-removal:<component>`, nothing carries it). These tests pin:
//!   - the pre-walk dedup probe no longer lets another prefab's
//!     generic no-op warning suppress the specialized one;
//!   - a nested `K: null` or a data-shaped key does not count as
//!     "carried";
//!   - a reference nested in a component ARRAY gets the same
//!     diagnostics (`spawnAndLinkNestedEntities`).
//!
//! Component names are unique per test: the warn-once dedup set is
//! process-lifetime and never resets within a binary.

const std = @import("std");
const testing = std.testing;
const engine = @import("engine");
const uf = engine.unified_format;

const Storage = struct {
    capacity: u32 = 5,
};

const Machine = struct {
    slots: []const u64 = &.{},
};

const Components = engine.ComponentRegistry(.{
    .industry__Storage = Storage,
    .industry__Machine = Machine,
});

const Game = engine.Game;
const Bridge = engine.JsoncSceneBridge(Game, Components);

const Fixture = struct {
    tmp_dir: testing.TmpDir,
    prefab_path: []u8,

    fn init(prefabs: []const struct { []const u8, []const u8 }) !Fixture {
        var tmp_dir = testing.tmpDir(.{});
        errdefer tmp_dir.cleanup();
        try tmp_dir.dir.createDir(std.testing.io, "prefabs", .default_dir);
        for (prefabs) |p| {
            try tmp_dir.dir.writeFile(std.testing.io, .{ .sub_path = p[0], .data = p[1] });
        }
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const len = try tmp_dir.dir.realPath(std.testing.io, &buf);
        const prefab_path = try testing.allocator.print("{s}/prefabs", .{buf[0..len]});
        return .{ .tmp_dir = tmp_dir, .prefab_path = prefab_path };
    }

    fn deinit(self: *Fixture) void {
        testing.allocator.free(self.prefab_path);
        self.tmp_dir.cleanup();
    }
};

test "another prefab's generic no-op warning does not suppress the @ref guidance (#807)" {
    var fx = try Fixture.init(&.{
        // Carries the component nowhere → generic no-op warning.
        .{
            "prefabs/plain807.jsonc",
            \\{ "industry__Storage": { "capacity": 1 } }
        },
        // Carries it only on a nested entity → specialized warning.
        .{
            "prefabs/nested807.jsonc",
            \\{ "children": [ { "ref": "slot807", "industry__Gadget807": { "n": 1 } } ] }
        },
    });
    defer fx.deinit();
    var game = Game.init(testing.allocator);
    defer game.deinit();
    try Bridge.loadSceneFromSource(&game,
        \\{ "children": [
        \\  { "prefab": "plain807", "industry__Gadget807": null },
        \\  { "prefab": "nested807", "industry__Gadget807": null }
        \\] }
    , fx.prefab_path);

    try testing.expect(uf.alreadyWarnedKey("noop-removal:industry__Gadget807"));
    try testing.expect(uf.alreadyWarnedKey("override-root-attach:nested807:industry__Gadget807"));
    try testing.expect(!uf.alreadyWarnedKey("override-root-attach:plain807:industry__Gadget807"));
    // The generic route is remembered per prefab, so repeat instances
    // of `plain807` still skip the diagnostic walk.
    try testing.expect(uf.alreadyWarnedKey("noop-removal-routed:plain807:industry__Gadget807"));
    try testing.expect(!uf.alreadyWarnedKey("noop-removal-routed:nested807:industry__Gadget807"));
}

test "a nested `K: null` does not count as carrying K (#807)" {
    var fx = try Fixture.init(&.{
        .{
            "prefabs/nulled807.jsonc",
            \\{ "children": [ { "components": { "industry__Gizmo807": null } } ] }
        },
    });
    defer fx.deinit();
    var game = Game.init(testing.allocator);
    defer game.deinit();
    try Bridge.loadSceneFromSource(&game,
        \\{ "children": [
        \\  { "prefab": "nulled807", "industry__Gizmo807": null }
        \\] }
    , fx.prefab_path);

    // Nothing carries the component: generic no-op, not @ref guidance.
    try testing.expect(uf.alreadyWarnedKey("noop-removal:industry__Gizmo807"));
    try testing.expect(!uf.alreadyWarnedKey("override-root-attach:nulled807:industry__Gizmo807"));
}

test "a data-shaped key carried by a nested entity stays silent (#807)" {
    var fx = try Fixture.init(&.{
        .{
            "prefabs/data807.jsonc",
            \\{ "children": [ { "components": { "some_data_807": { "x": 1 } } } ] }
        },
    });
    defer fx.deinit();
    var game = Game.init(testing.allocator);
    defer game.deinit();
    try Bridge.loadSceneFromSource(&game,
        \\{ "children": [
        \\  { "prefab": "data807", "overrides": { "some_data_807": null } }
        \\] }
    , fx.prefab_path);

    try testing.expect(!uf.alreadyWarnedKey("override-root-attach:data807:some_data_807"));
    try testing.expect(!uf.alreadyWarnedKey("noop-removal:some_data_807"));
}

test "a typo'd removal on a component-array reference warns (#807)" {
    var fx = try Fixture.init(&.{
        .{
            "prefabs/crate807.jsonc",
            \\{ "industry__Storage": { "capacity": 3 } }
        },
    });
    defer fx.deinit();
    var game = Game.init(testing.allocator);
    defer game.deinit();
    try Bridge.loadSceneFromSource(&game,
        \\{ "children": [
        \\  { "industry__Machine": { "slots": [
        \\    { "prefab": "crate807", "industry__Storag807": null }
        \\  ] } }
        \\] }
    , fx.prefab_path);

    try testing.expect(uf.alreadyWarnedKey("noop-removal:industry__Storag807"));
    // The crate still spawned with its Storage intact.
    var view = game.ecs_backend.view(.{Storage}, .{});
    defer view.deinit();
    const e = view.next() orelse return error.TestExpectedEntity;
    try testing.expectEqual(@as(u32, 3), game.ecs_backend.getComponent(e, Storage).?.capacity);
}

test "a component-array reference removing a nested-only component gets @ref guidance (#807)" {
    var fx = try Fixture.init(&.{
        .{
            "prefabs/bin807.jsonc",
            \\{ "children": [ { "ref": "lid807", "industry__Hinge807": { "n": 1 } } ] }
        },
    });
    defer fx.deinit();
    var game = Game.init(testing.allocator);
    defer game.deinit();
    try Bridge.loadSceneFromSource(&game,
        \\{ "children": [
        \\  { "industry__Machine": { "slots": [
        \\    { "prefab": "bin807", "industry__Hinge807": null }
        \\  ] } }
        \\] }
    , fx.prefab_path);

    try testing.expect(uf.alreadyWarnedKey("override-root-attach:bin807:industry__Hinge807"));
    try testing.expect(!uf.alreadyWarnedKey("noop-removal:industry__Hinge807"));
}

test "a nested prefab instance that removes its root's K does not count as carrying K (#807)" {
    var fx = try Fixture.init(&.{
        .{
            "prefabs/leaf807.jsonc",
            \\{ "industry__Widget807": { "n": 1 } }
        },
        .{
            "prefabs/outer807.jsonc",
            \\{ "children": [ { "prefab": "leaf807", "industry__Widget807": null } ] }
        },
    });
    defer fx.deinit();
    var game = Game.init(testing.allocator);
    defer game.deinit();
    try Bridge.loadSceneFromSource(&game,
        \\{ "children": [
        \\  { "prefab": "outer807", "industry__Widget807": null }
        \\] }
    , fx.prefab_path);

    // The nested `leaf807` drops the component its root declares, so
    // nothing in `outer807` carries it: generic no-op, not @ref guidance.
    try testing.expect(uf.alreadyWarnedKey("noop-removal:industry__Widget807"));
    try testing.expect(!uf.alreadyWarnedKey("override-root-attach:outer807:industry__Widget807"));
}
