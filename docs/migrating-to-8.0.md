# Migrating to labelle-engine 8.0

Engine 8.0 has two breaking changes:

1. Texture handles are typed: the engine's public texture handle is
   labelle-core's `TextureId` instead of a raw `u32` (labelle-gfx#328,
   phase 4, labelle-engine#983). Pair it with labelle-gfx 4.0 and
   labelle-core 4.0.
2. The runtime hot-reload `Game` APIs are removed (labelle-engine#951).

## Typed texture handles

| API | 7.x | 8.0 |
|-----|-----|-----|
| `RuntimeAtlas.texture_id`, `FindSpriteResult.texture_id` | `u32`, unbound = `0` | `TextureId`, unbound = `.invalid` (same backing value) |
| `TextureManager` loaders, `markPendingLoaded` | `u32` | `TextureId` |
| `Game.loadTextureFromMemory` | returns `u32` | returns `TextureId` |
| `Game.drawMesh(texture_id, ...)` | `u32` | `TextureId` |
| UI sink `drawTexturedQuad`, `BakedUiFont.texture_id`, `ResolvedUiFrame.texture_id`, `UiRenderOptions.atlas_texture` | `u32` | `TextureId` |

- `game.unloadTexture` and `game.nativeTextureId` still accept a `u32` or a
  `TextureId`.
- The asset-catalog handle `AssetTexture` is still a `u32`. To pass one where
  a `TextureId` is now required (for example `drawMesh`), retag it yourself:
  `@fromBackingInt(handle)`. Core deliberately has no `TextureId.from(u32)`.
- A renderer whose `Sprite.texture` is an ad-hoc `enum(u32)` no longer
  compiles; it must use `core.TextureId` (labelle-gfx already does). A
  renderer seam that still takes `u32` keeps working.
- A `BackendTextureId` never converts to a `TextureId` or to an integer:
  passing one where a `TextureId` or `u32` is expected is a compile error
  (labelle-gfx#326).

## Removed hot-reload APIs

These have no replacement: no project in the labelle-toolkit organization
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

### Replacing `runtimeAnimDef` in an animation component

A component that preferred a hot-pushed def over its comptime table, like
this:

```zig
pub fn clipMetaLive(self: *const AnimationState, game: anytype, clip: Clip) engine_def.ClipMeta {
    if (game.runtimeAnimDef(anim_def_name)) |def| {
        return def.clipMeta(@intFromEnum(clip));
    }
    return WorkerAnim.clipMetaFor(clip, self.variant);
}
```

keeps only the comptime branch:

```zig
pub fn clipMetaLive(self: *const AnimationState, game: anytype, clip: Clip) engine_def.ClipMeta {
    _ = game;
    return WorkerAnim.clipMetaFor(clip, self.variant);
}
```

Or drop the `game` parameter and call `WorkerAnim.clipMetaFor(clip, variant)`
at the call sites directly. Delete the live-override branch, and any
`anim_def_name` constant that only served it. A test stub `Game` that
declares `runtimeAnimDef` returning `?*const RuntimeAnimationDef` can drop
that method. `RuntimeAnimationDef` itself stays exported, so the stub still
compiles if you keep it until you clean it up.

To put a prefab into the cache from an in-memory source, use
`JsoncSceneBridge(Game, Components).addEmbeddedPrefab`, the call the
assembler emits.

## Other changes in 8.0

- `addComponent` / `setComponent` / `removeComponent` of a visual component
  (Sprite, Shape, Text, Icon) now registers or unregisters the entity with
  the renderer, like `addShape` / `removeShape` (labelle-engine#984, #985).
  Before, a shape added through `addComponent` was simulated but never drawn.
  No change needed; code that already used `addShape` behaves the same.
