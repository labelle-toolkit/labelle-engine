/// ScriptRunner — comptime-driven script lifecycle dispatcher.
///
/// Replaces the generator's string-scanning approach with comptime @hasDecl
/// detection. Scripts declare their capabilities through exports:
///
///   Tier 1 (stateless):     pub fn tick(g: anytype, dt: f32)
///   Tier 2 (context only):  pub fn tick(g: anytype, ctx: anytype, dt: f32)
///   Tier 3 (state+context): pub fn tick(g: anytype, state: *State, ctx: anytype, dt: f32)
///
/// Per-script state is detected via `pub const State` or `pub fn State(EcsBackend) type`.
/// Context is shared across all scripts.
///
/// Scene scripts (init/update/deinit with opaque ptrs) are not processed here —
/// they go through ScriptRegistry and SceneLoader as before.
const std = @import("std");
const profiler = @import("scene").profiler;

pub fn ScriptRunner(
    comptime AllScripts: type,
    comptime CtxType: type,
    comptime EcsBackend: type,
) type {
    return struct {
        const Self = @This();
        const builtin = @import("builtin");
        // Compiled into every build (incl. ReleaseFast — that's where perf
        // matters); recording is gated at runtime by `profiler.recording()`
        // (the `LABELLE_PROFILE` env var), so the off-path is one branch.
        // Kept as a public decl because the generated `main.zig` reads it to
        // decide whether to expose the profile array to the Game.
        pub const profiling_enabled = true;

        /// Per-script timing (tick + drawGui), rolling over the current
        /// dump window. Exposed via `Game.script_profile_ptr` for the live
        /// inspector overlay (#380); ranked + logged by `dumpProfile`.
        /// Aliases the shared `profiler.ScriptRow` so `Game`'s opaque
        /// pointer casts back to a stable, plugin-visible layout.
        pub const ProfileEntry = profiler.ScriptRow;

        /// Branch quota for the comptime walks over `AllScripts`: the
        /// comptime blocks below and every function that dispatches with
        /// an `inline for` over the scripts (its `comptime` probes count
        /// against that function's quota). Each script costs a handful
        /// of backwards branches (the loop itself plus the `@hasDecl`
        /// probes), so Zig's default of 1000 ran out at a few dozen
        /// scripts and the game stopped compiling with an error pointing
        /// in here, not at the script that was added (#935). Scaled with
        /// the script count so no fixed number becomes the next limit.
        const walk_quota: u32 = 1000 + @typeInfo(AllScripts).@"struct".decl_names.len * 200;

        pub const script_count: usize = blk: {
            @setEvalBranchQuota(walk_quota);
            var count: usize = 0;
            for (@typeInfo(AllScripts).@"struct".decl_names) |d_name| {
                const mod = @field(AllScripts, d_name);
                if (isGameScript(mod)) count += 1;
            }
            break :blk count;
        };

        // Fields
        states: States,
        ctx: CtxType,
        allocator: std.mem.Allocator,
        profile: if (profiling_enabled) [script_count]ProfileEntry else void =
            if (profiling_enabled) initProfile() else {},
        /// Frames since the last profiler log dump (only advances while
        /// recording). See `tick`.
        prof_frame_counter: u64 = 0,

        fn initProfile() [script_count]ProfileEntry {
            comptime {
                @setEvalBranchQuota(walk_quota);
                var entries: [script_count]ProfileEntry = undefined;
                var idx: usize = 0;
                for (@typeInfo(AllScripts).@"struct".decl_names) |d_name| {
                    const mod = @field(AllScripts, d_name);
                    if (isGameScript(mod)) {
                        entries[idx] = .{ .name = d_name };
                        idx += 1;
                    }
                }
                return entries;
            }
        }

        /// Comptime-built struct with one field per script that exports State.
        const States = buildStatesType();

        fn buildStatesType() type {
            @setEvalBranchQuota(walk_quota);
            const decls = @typeInfo(AllScripts).@"struct".decl_names;
            var names: [decls.len][]const u8 = undefined;
            var types: [decls.len]type = undefined;
            var attrs: [decls.len]std.lang.Type.Struct.FieldAttributes = undefined;
            var count: usize = 0;
            for (decls) |d_name| {
                const mod = @field(AllScripts, d_name);
                if (comptime isGameScript(mod) and hasStateDecl(mod)) {
                    const ST = resolveState(mod);
                    names[count] = d_name;
                    types[count] = ST;
                    attrs[count] = .{
                        .default_value_ptr = null,
                        .@"comptime" = false,
                        .@"align" = @alignOf(ST),
                    };
                    count += 1;
                }
            }
            if (count == 0) {
                return struct {};
            }
            return @Struct(.auto, null, names[0..count], types[0..count], attrs[0..count]);
        }

        /// Resolve a script's State type. Handles both:
        ///   pub const State = struct { ... };           → plain type
        ///   pub fn State(comptime Ecs: type) type { ... } → parameterized
        fn resolveState(comptime mod: type) type {
            const S = @field(mod, "State");
            const info = @typeInfo(@TypeOf(S));
            if (info == .type) return S;
            // It's a function — call with EcsBackend
            return S(EcsBackend);
        }

        /// A game script exports at least one of: setup, tick, drawGui, State.
        /// Scripts without any of these are scene scripts (init/update/deinit).
        /// Decls must be actual functions/types, not empty struct literals from wrappers.
        fn isGameScript(comptime mod: type) bool {
            return isFnDecl(mod, "setup") or isFnDecl(mod, "tick") or
                isFnDecl(mod, "drawGui") or @hasDecl(mod, "State");
        }

        fn hasStateDecl(comptime mod: type) bool {
            if (!@hasDecl(mod, "State")) return false;
            const info = @typeInfo(@TypeOf(@field(mod, "State")));
            return info == .type or info == .@"fn";
        }

        fn isFnDecl(comptime mod: type, comptime name: []const u8) bool {
            if (!@hasDecl(mod, name)) return false;
            return @typeInfo(@TypeOf(@field(mod, name))) == .@"fn";
        }

        pub fn init(allocator: std.mem.Allocator, ecs_backend: anytype) Self {
            @setEvalBranchQuota(walk_quota);
            var self = Self{
                .states = undefined,
                .ctx = .{},
                .allocator = allocator,
            };
            const decls = @typeInfo(AllScripts).@"struct".decl_names;
            inline for (decls) |d_name| {
                const mod = @field(AllScripts, d_name);
                if (comptime isGameScript(mod) and hasStateDecl(mod)) {
                    const ST = resolveState(mod);
                    if (comptime @hasDecl(ST, "init")) {
                        @field(self.states, d_name) = ST.init(allocator, ecs_backend);
                    } else {
                        @field(self.states, d_name) = .{};
                    }
                }
            }
            return self;
        }

        pub fn deinit(self: *Self) void {
            @setEvalBranchQuota(walk_quota);
            const decls = @typeInfo(AllScripts).@"struct".decl_names;
            inline for (decls) |d_name| {
                const mod = @field(AllScripts, d_name);
                if (comptime isGameScript(mod) and hasStateDecl(mod)) {
                    const ST = resolveState(mod);
                    if (comptime @hasDecl(ST, "deinit")) {
                        (&@field(self.states, d_name)).deinit();
                    }
                }
            }
        }

        /// Run setup for all scripts that declare it.
        ///
        /// Scripts are dispatched in alphabetical declaration order from AllScripts.
        /// This is safe because setup is for registration/configuration (e.g. registering
        /// callbacks, initializing state fields) — it does not query entities or depend on
        /// other scripts having run first. Entity creation happens later, during scene
        /// loading or the first tick.
        pub fn setup(self: *Self, game: anytype) void {
            @setEvalBranchQuota(walk_quota);
            const decls = @typeInfo(AllScripts).@"struct".decl_names;
            comptime var profile_idx: usize = 0;
            inline for (decls) |d_name| {
                const mod = @field(AllScripts, d_name);
                if (comptime isGameScript(mod)) {
                    if (comptime isFnDecl(mod, "setup")) {
                        // Setup is timed unconditionally (not gated on
                        // `profiler.recording()`): it runs once at boot —
                        // before the inspector could possibly enable
                        // capture — and two clock reads per script, once,
                        // is free. Lets the inspector show boot cost.
                        const t0 = profiler.nowNs();
                        dispatchCall(mod.setup, game, self, d_name);
                        self.profile[profile_idx].setup.record(profiler.nowNs() - t0);
                    }
                    profile_idx += 1;
                }
            }
        }

        pub fn tick(self: *Self, game: anytype, dt: f32) void {
            @setEvalBranchQuota(walk_quota);
            const current_state = getGameState(game);
            const decls = @typeInfo(AllScripts).@"struct".decl_names;
            // Read the runtime profiling flag once per frame (cached env).
            const rec = profiler.recording();
            comptime var profile_idx: usize = 0;
            inline for (decls) |d_name| {
                const mod = @field(AllScripts, d_name);
                if (comptime isGameScript(mod)) {
                    if (comptime isFnDecl(mod, "tick")) {
                        if (isStateAllowedCached(mod, current_state)) {
                            if (rec) {
                                const t0 = profiler.nowNs();
                                dispatchTickCall(mod.tick, game, self, d_name, dt);
                                self.profile[profile_idx].tick.record(profiler.nowNs() - t0);
                            } else {
                                dispatchTickCall(mod.tick, game, self, d_name, dt);
                            }
                        }
                    }
                    profile_idx += 1;
                }
            }
            if (rec) {
                self.prof_frame_counter += 1;
                if (self.prof_frame_counter >= profiler.dump_interval_frames) {
                    self.dumpProfile();
                    self.prof_frame_counter = 0;
                }
            }
        }

        /// Log a worst-first ranking of per-script tick times over the
        /// window, then reset the window. Called from `tick` every
        /// `profiler.dump_interval_frames` while recording.
        fn dumpProfile(self: *Self) void {
            var rows: [script_count]profiler.Row = undefined;
            for (&self.profile, 0..) |*e, i| {
                rows[i] = .{ .name = e.name, .worst_ns = e.tick.worst_ns, .avg_ns = e.tick.avgNs() };
                e.tick.resetWindow();
                e.draw_gui.resetWindow();
            }
            profiler.report("script", &rows);
        }

        pub fn drawGui(self: *Self, game: anytype) void {
            @setEvalBranchQuota(walk_quota);
            const current_state = getGameState(game);
            const decls = @typeInfo(AllScripts).@"struct".decl_names;
            const rec = profiler.recording();
            comptime var profile_idx: usize = 0;
            inline for (decls) |d_name| {
                const mod = @field(AllScripts, d_name);
                if (comptime isGameScript(mod)) {
                    if (comptime isFnDecl(mod, "drawGui")) {
                        if (isStateAllowedCached(mod, current_state)) {
                            if (rec) {
                                const t0 = profiler.nowNs();
                                dispatchCall(mod.drawGui, game, self, d_name);
                                self.profile[profile_idx].draw_gui.record(profiler.nowNs() - t0);
                            } else {
                                dispatchCall(mod.drawGui, game, self, d_name);
                            }
                        }
                    }
                    profile_idx += 1;
                }
            }
        }

        /// Check whether a script is allowed to run given a cached game state.
        /// Scripts with a `pub const game_states` tuple only run when the state
        /// matches one of the listed strings. Scripts without the decl
        /// (or when state is null) run unconditionally.
        fn isStateAllowedCached(comptime mod: type, state: ?[]const u8) bool {
            if (!@hasDecl(mod, "game_states")) return true;

            const game_state = state orelse return true;
            const states = mod.game_states;
            inline for (states) |s| {
                if (std.mem.eql(u8, s, game_state)) return true;
            }
            return false;
        }

        /// Query the game for its current state string.
        /// Returns null if the game type has no state machine.
        fn getGameState(game: anytype) ?[]const u8 {
            const info = @typeInfo(@TypeOf(game));
            const GameType = if (info == .pointer) info.pointer.child else @TypeOf(game);
            if (comptime @hasDecl(GameType, "getState")) {
                return game.getState();
            }
            return null;
        }

        /// Dispatch setup/drawGui by arity:
        ///   1 arg: func(game)
        ///   2 args: func(game, ctx)
        ///   3 args: func(game, state, ctx)
        fn dispatchCall(
            comptime func: anytype,
            game: anytype,
            self: *Self,
            comptime name: []const u8,
        ) void {
            const n = comptime @typeInfo(@TypeOf(func)).@"fn".param_types.len;
            if (n == 3) {
                func(game, &@field(self.states, name), &self.ctx);
            } else if (n == 2) {
                func(game, &self.ctx);
            } else if (n == 1) {
                func(game);
            } else {
                @compileError("setup/drawGui in '" ++ name ++ "' must take 1-3 args");
            }
        }

        /// Dispatch tick by arity:
        ///   2 args: func(game, dt)
        ///   3 args: func(game, ctx, dt)
        ///   4 args: func(game, state, ctx, dt)
        fn dispatchTickCall(
            comptime func: anytype,
            game: anytype,
            self: *Self,
            comptime name: []const u8,
            dt: f32,
        ) void {
            const n = comptime @typeInfo(@TypeOf(func)).@"fn".param_types.len;
            if (n == 4) {
                func(game, &@field(self.states, name), &self.ctx, dt);
            } else if (n == 3) {
                func(game, &self.ctx, dt);
            } else if (n == 2) {
                func(game, dt);
            } else {
                @compileError("tick in '" ++ name ++ "' must take 2-4 args");
            }
        }
    };
}
