# Migrating to labelle-engine 8.0

Engine 8.0 removes the runtime hot-reload `Game` APIs (labelle-engine#951).
They have no replacement: no project in the labelle-toolkit organization
called them. A game that does not call any of them needs no change.

## Removed APIs

| Removed | Notes |
|---------|-------|
| `Game.applyCameraComponentJson` | Camera seed-on-load, default-camera insertion, save/load and tagged slots are unchanged. |
| `Game.loadAnimationDefSource` | Also removes the `anim_def_name` refresh convention. |
| `Game.runtimeAnimDef` | |
| `Game.refreshAnimationStates` | |
| `engine.RuntimeAnimDefs` / `animation.RuntimeAnimDefs` | `RuntimeAnimationDef`, `AnimDefSource`, `refreshState` and `ReloadWatcher` stay. |
| `Game.setSceneSourceOverride` | |
| `Game.removeSceneSourceOverride` | |
| `Game.sceneSourceOverride` | Scene loads read embedded sources and the filesystem only. |
| `Game.reloadPrefabSource` | Also removes the live-instance prefab refresh. |

The internal fields behind them are gone too: `scene_source_overrides`,
`runtime_anim_defs`, `loading_scene_name` and `refresh_prefab_fn`, along with
`PrefabCache.replaceFromSource`.

To put a prefab into the cache from an in-memory source, use
`JsoncSceneBridge(Game, Components).addEmbeddedPrefab`, the call the
assembler emits.
