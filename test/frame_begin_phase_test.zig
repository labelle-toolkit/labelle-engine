//! Always-run plugin phase `Systems.frameBegin` (#957).
//!
//! `SystemRegistry.frameBegin(game, dt)` runs on EVERY frame: there is no
//! `game_states` filter, no pause gate, and `dt` is the real (unscaled) frame
//! time. The generated `main.zig` calls it before the `scaled_dt > 0` gate
//! that wraps `tick`/`postTick`. `runFrame` below mirrors that generated
//! sequence, so these tests pin both the registry behaviour and the ordering
//! contract the assembler emits against.

const std = @import("std");
const testing = std.testing;

const engine = @import("engine");
const SystemRegistry = engine.SystemRegistry;

const Phase = enum { frame_begin, tick, post_tick };

var log: [16]Phase = undefined;
var log_len: usize = 0;
var last_frame_begin_dt: f32 = -1;

fn record(p: Phase) void {
    log[log_len] = p;
    log_len += 1;
}

fn resetLog() void {
    log_len = 0;
    last_frame_begin_dt = -1;
}

/// A plugin that only runs its gameplay phases in "playing", but declares
/// the always-run phase too.
const StatefulPlugin = struct {
    pub const Systems = struct {
        pub const game_states = .{"playing"};
        pub fn frameBegin(game: anytype, dt: f32) void {
            _ = game;
            last_frame_begin_dt = dt;
            record(.frame_begin);
        }
        pub fn tick(game: anytype, dt: f32) void {
            _ = game;
            _ = dt;
            record(.tick);
        }
        pub fn postTick(game: anytype, dt: f32) void {
            _ = game;
            _ = dt;
            record(.post_tick);
        }
    };
};

/// A plugin with Systems but no frameBegin: the phase must skip it.
const TickOnlyPlugin = struct {
    pub const Systems = struct {
        pub fn tick(game: anytype, dt: f32) void {
            _ = game;
            _ = dt;
        }
    };
};

/// A module without Systems at all.
const NoSystemsPlugin = struct {
    pub const Components = struct {};
};

const PluginSystems = SystemRegistry(.{
    .stateful = StatefulPlugin,
    .tick_only = TickOnlyPlugin,
    .no_systems = NoSystemsPlugin,
});

/// Mirrors the frame the assembler generates: the always-run phase first,
/// then the plugin ticks behind the `scaled_dt > 0` gate, then `g.tick`.
fn runFrame(g: *engine.Game, dt: f32) void {
    PluginSystems.frameBegin(g, dt);
    const scaled_dt = dt * g.time_scale;
    if (scaled_dt > 0) {
        PluginSystems.tick(g, scaled_dt);
        PluginSystems.postTick(g, scaled_dt);
    }
    g.tick(dt);
}

test "frameBegin runs before tick and postTick in an active frame" {
    var g = engine.Game.init(testing.allocator);
    defer g.deinit();
    g.setState("playing");
    resetLog();

    runFrame(&g, 0.016);

    try testing.expectEqualSlices(Phase, &.{ .frame_begin, .tick, .post_tick }, log[0..log_len]);
}

test "frameBegin runs while the game is paused; tick does not" {
    var g = engine.Game.init(testing.allocator);
    defer g.deinit();
    g.setState("playing");
    g.setPaused(true);
    g.time_scale = 0;
    try testing.expect(g.isPaused());
    resetLog();

    runFrame(&g, 0.016);
    runFrame(&g, 0.016);

    try testing.expectEqualSlices(Phase, &.{ .frame_begin, .frame_begin }, log[0..log_len]);
    // Real dt, not the (zero) scaled dt.
    try testing.expectEqual(@as(f32, 0.016), last_frame_begin_dt);
}

test "frameBegin ignores game_states" {
    var g = engine.Game.init(testing.allocator);
    defer g.deinit();
    g.setState("pause_menu");
    resetLog();

    runFrame(&g, 0.016);

    // tick/postTick are filtered out by `game_states`; frameBegin is not.
    try testing.expectEqualSlices(Phase, &.{.frame_begin}, log[0..log_len]);
}

test "frameBegin is a no-op for a registry without the decl" {
    const NoFrameBegin = SystemRegistry(.{ .tick_only = TickOnlyPlugin, .no_systems = NoSystemsPlugin });
    var g = engine.Game.init(testing.allocator);
    defer g.deinit();
    resetLog();

    NoFrameBegin.frameBegin(&g, 0.016);

    try testing.expectEqual(@as(usize, 0), log_len);
}
