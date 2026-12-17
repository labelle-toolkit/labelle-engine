# Migrating to labelle-engine 7.0

Engine 7.0 removes gamepad support from the engine (labelle-engine#958,
Epic labelle-toolkit/labelle-gamepad#1). Gamepads now come from the
[labelle-gamepad](https://github.com/labelle-toolkit/labelle-gamepad) plugin
(>= 0.4.0). A game with no gamepad code needs no change.

Engine 7.0 still builds against labelle-core 3.x. It no longer uses core's
gamepad types (`core.gamepad`, `core.gamepad_source`, `core.GamepadEvent`).

## 1. Declare the plugin

In `project.labelle`:

```zig
.plugins = .{
    .{ .name = "gamepad", .repo = "github.com/labelle-toolkit/labelle-gamepad", .version = "0.4.0" },
},
```

The name must be `gamepad`. Flows with gamepad nodes need it too: since
flow-codegen 0.4.0 they lower to the plugin, and `labelle generate` fails
with `MissingPlugin` without it.

## 2. Replace the calls

`gamepad.Button` and `gamepad.Axis` keep the names and numbers of the
engine's `GamepadButton` and `GamepadAxis`, so `.right_face_down`,
`.left_x` and the rest stay as they are.

| Engine 6 | labelle-gamepad |
|----------|-----------------|
| `game.isGamepadAvailable(id)` | `gamepad.isAvailable(id)` |
| `game.isGamepadButtonDown(id, b)` | `gamepad.isButtonDown(id, b)` |
| `game.isGamepadButtonPressed(id, b)` | `gamepad.isButtonPressed(id, b)` |
| (none) | `gamepad.isButtonReleased(id, b)` |
| `game.getGamepadAxisValue(id, a)` | `gamepad.axisValue(id, a)` |
| `engine.GamepadButton` / `engine.GamepadAxis` | `gamepad.Button` / `gamepad.Axis` |
| `game.controllerManager()` | `gamepad.players.manager()` |
| `game.assignController(c, p)` | `gamepad.players.assign(c, p)` |
| `game.unassignPlayer(p)` | `gamepad.players.unassign(p)` |
| `game.playerForController(c)` | `gamepad.players.playerFor(c)` |
| `game.controllerForPlayer(p)` | `gamepad.players.controllerFor(p)` |
| `game.setAutoPauseOnControllerLost(on)` | `gamepad.players.setAutoPauseOnLost(on)` |
| `engine.ControllerManager`, `engine.NO_PLAYER`, ... | the same names under `gamepad` |

with `const gamepad = @import("gamepad");`.

## 3. Rename the events

Payloads are unchanged; only the namespace moves from `engine.` to
`gamepad.` (in flows, `OnEvent { name: "gamepad.connected" }`; in hooks, the
`gamepad__connected` handler).

| Engine 6 | labelle-gamepad |
|----------|-----------------|
| `engine.gamepad_connected` | `gamepad.connected` |
| `engine.gamepad_disconnected` | `gamepad.disconnected` |
| `engine.controller_available` | `gamepad.controller_available` |
| `engine.controller_removed` | `gamepad.controller_removed` |
| `engine.player_joined` | `gamepad.player_joined` |
| `engine.player_controller_lost` | `gamepad.player_controller_lost` |
| `engine.player_controller_restored` | `gamepad.player_controller_restored` |

The plugin's [README](https://github.com/labelle-toolkit/labelle-gamepad#readme)
has the full API, the params and the per-platform sources.
