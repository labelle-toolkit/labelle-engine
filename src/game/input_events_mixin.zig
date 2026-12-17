/// Input-events mixin — the per-tick input edge scanning that turns
/// keyboard / mouse state into buffered engine events (labelle-gui#208).
/// Gamepads are the labelle-gamepad plugin's (labelle-engine#958): the
/// engine has no gamepad events, controller manager or gamepad state.
///
/// The comptime gate consts (`keyboard_events_wanted`, ...) stay defined on
/// `Game` and are read here via `Game.<gate>`, so there is a single comptime
/// source of truth.
const std = @import("std");
const input_types = @import("../input_types.zig");

/// Returns the input-events mixin for a given Game type.
pub fn Mixin(comptime Game: type) type {
    const keyboard_events_wanted = Game.keyboard_events_wanted;
    const mouse_events_wanted = Game.mouse_events_wanted;
    const engineEventWanted = Game.engineEventWanted;

    return struct {
        // ── Input events (labelle-gui#208) ───────────────────────

        /// Scan the unified `InputInterface` for input edges and emit
        /// the matching engine events into the buffer. Every query goes
        /// through `Game.Input` (the backend-agnostic wrapper) — never a
        /// backend's native API — which is what keeps this portable
        /// across backends. Called from `tick` while input
        /// state is still current. The events it buffers drain on the
        /// NEXT loop iteration, not this one: the generated loop runs
        /// `g.dispatchEvents()` BEFORE `g.tick(dt)`, and this scan runs
        /// inside `tick`. One frame of latency, by construction — see
        /// HOOK-DELIVERY-CONTRACT.md §2.
        pub fn scanInputEvents(self: *Game) void {
            // Each category's emit calls are gated at comptime (so an
            // unused one folds away), but the per-element scans are plain
            // RUNTIME `for`s over the comptime enum-value slices — NOT
            // `inline for`. Unrolling ~114 keys would inline
            // `emitEngineEvent` (itself an `inline for` over payload
            // fields) once per key, bloating the binary and needing a big
            // `@setEvalBranchQuota`; a runtime loop has one call site per
            // category (gemini #606).

            // ── Keyboard ──
            if (comptime keyboard_events_wanted) {
                const pressed_wanted = comptime engineEventWanted("engine__key_pressed");
                const released_wanted = comptime engineEventWanted("engine__key_released");
                for (std.enums.values(input_types.KeyboardKey)) |k| {
                    if (k == .key_null) continue; // sentinel, not a real key
                    const code: u32 = @intCast(@backingInt(k));
                    if (pressed_wanted and Game.Input.isKeyPressed(code))
                        self.emitEngineEvent("engine__key_pressed", .{ .key = code });
                    if (released_wanted and Game.Input.isKeyReleased(code))
                        self.emitEngineEvent("engine__key_released", .{ .key = code });
                }
            }

            // ── Mouse buttons ──
            if (comptime mouse_events_wanted) {
                const pressed_wanted = comptime engineEventWanted("engine__mouse_button_pressed");
                const released_wanted = comptime engineEventWanted("engine__mouse_button_released");
                for (std.enums.values(input_types.MouseButton)) |b| {
                    const code: u32 = @intCast(@backingInt(b));
                    if (pressed_wanted and Game.Input.isMouseButtonPressed(code))
                        self.emitEngineEvent("engine__mouse_button_pressed", .{
                            .button = code,
                            .x = Game.Input.getMouseX(),
                            .y = Game.Input.getMouseY(),
                        });
                    if (released_wanted and Game.Input.isMouseButtonReleased(code))
                        self.emitEngineEvent("engine__mouse_button_released", .{
                            .button = code,
                            .x = Game.Input.getMouseX(),
                            .y = Game.Input.getMouseY(),
                        });
                }
            }
        }
    };
}
