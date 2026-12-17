/// Texture atlas — compile-time (.zon), runtime, and JSON-loaded sprite lookup.
/// Supports TexturePacker JSON Hash format.
const std = @import("std");
const io_helper = @import("io_helper.zig");

/// The engine-facing texture handle the renderer hands out (labelle-gfx#328
/// phase 4). An atlas stores exactly what `loadTexture` /
/// `loadTextureFromMemory` returned; `.invalid` means "no texture bound yet".
pub const TextureId = @import("labelle-core").TextureId;

/// Per-sprite data in an atlas.
pub const SpriteData = struct {
    x: u32,
    y: u32,
    width: u32,
    height: u32,
    source_width: u32 = 0,
    source_height: u32 = 0,
    offset_x: i32 = 0,
    offset_y: i32 = 0,
    rotated: bool = false,
    trimmed: bool = false,
    name: []const u8 = "",

    /// Actual display width (accounts for rotation in atlas).
    pub fn getWidth(self: SpriteData) u32 {
        if (self.rotated) return self.height;
        return self.width;
    }

    /// Actual display height (accounts for rotation in atlas).
    pub fn getHeight(self: SpriteData) u32 {
        if (self.rotated) return self.width;
        return self.height;
    }

    /// Source width (original before trimming), or display width if not trimmed.
    pub fn getSourceWidth(self: SpriteData) u32 {
        if (self.source_width > 0) return self.source_width;
        return self.getWidth();
    }

    /// Source height (original before trimming), or display height if not trimmed.
    pub fn getSourceHeight(self: SpriteData) u32 {
        if (self.source_height > 0) return self.source_height;
        return self.getHeight();
    }
};

/// Result of looking up a sprite by name across all loaded atlases.
///
/// `texture_scale_x` / `texture_scale_y` map the JSON's logical pixel grid
/// (the "meta.size" the atlas was authored against) onto the actual texture
/// pixel dims at load time. They are `1.0` for a 1:1 atlas (the common case)
/// and `< 1` when the user shipped a downscaled PNG without re-running
/// TexturePacker. Callers building a `SourceRect` for the renderer should
/// multiply x/y/w/h by the scale (so UV sampling tracks the smaller texture)
/// and pass the un-scaled `sprite.width/height` as the display dimensions.
pub const FindSpriteResult = struct {
    sprite: SpriteData,
    texture_id: TextureId,
    texture_scale_x: f32 = 1.0,
    texture_scale_y: f32 = 1.0,
    /// The owning atlas's logical dims (`meta.size`), null when the JSON
    /// omitted a meta block. Used by #771's `resolveUiFrame` to normalise a
    /// frame's UV without a renderer texture query. See `RuntimeAtlas`.
    atlas_logical_width: ?u32 = null,
    atlas_logical_height: ?u32 = null,
};

/// Compile-time atlas from a .zon frame definition.
/// Usage:
///   const atlas = ComptimeAtlas(@import("characters_frames.zon"));
///   const sprite = atlas.get("idle_0001").?;
pub fn ComptimeAtlas(comptime frames: anytype) type {
    const fields = @typeInfo(@TypeOf(frames)).@"struct".field_names;

    return struct {
        pub const count: usize = fields.len;

        pub const sprites: [fields.len]SpriteData = blk: {
            var result: [fields.len]SpriteData = undefined;
            for (fields, 0..) |field, i| {
                const f = @field(frames, field);
                result[i] = .{
                    .x = @intCast(f.x),
                    .y = @intCast(f.y),
                    .width = @intCast(f.w),
                    .height = @intCast(f.h),
                    .rotated = f.rotated,
                    .trimmed = f.trimmed,
                    .source_width = @intCast(f.orig_w),
                    .source_height = @intCast(f.orig_h),
                    .offset_x = @intCast(f.source_x),
                    .offset_y = @intCast(f.source_y),
                    .name = field,
                };
            }
            break :blk result;
        };

        pub const names: [fields.len][]const u8 = blk: {
            var result: [fields.len][]const u8 = undefined;
            for (fields, 0..) |field, i| {
                result[i] = field;
            }
            break :blk result;
        };

        /// Runtime lookup by name.
        pub fn get(name: []const u8) ?SpriteData {
            for (sprites) |s| {
                if (std.mem.eql(u8, s.name, name)) return s;
            }
            return null;
        }

        /// Compile-time lookup by name.
        pub fn getComptime(comptime name: []const u8) SpriteData {
            return @field(frames, name);
        }

        pub fn has(name: []const u8) bool {
            return get(name) != null;
        }
    };
}

/// Image bytes captured by a pending (registered-but-not-yet-decoded)
/// atlas. **Both `bytes` and `file_type` reference caller-owned memory
/// — neither is duplicated by the manager.** They must outlive the
/// atlas, or until `markPendingLoaded` is called for it (whichever
/// comes first). Typically both are `@embedFile` slices / comptime
/// string literals, which live forever — the lifetime constraint is
/// invisible in practice. The eager-load shim decodes immediately, so
/// it has no lifetime issue.
pub const PendingImage = struct {
    bytes: []const u8,
    file_type: [:0]const u8,
    /// Cached `meta.size` from the JSON. Kept on the pending atlas so
    /// we can derive `texture_scale_*` once the actual texture dims
    /// come back from `loadTextureFromMemory`.
    meta: AtlasMeta,
};

/// Runtime atlas backed by a hashmap. For JSON/dynamic loading.
pub const RuntimeAtlas = struct {
    sprites: std.StringHashMap(SpriteData),
    texture_id: TextureId = .invalid,
    owns_keys: bool = false,
    /// Scale from the JSON's logical pixel grid to the actual texture's
    /// physical pixels. `1.0` when the atlas matches the texture; `< 1`
    /// when the source PNG was downscaled without re-running TexturePacker
    /// (a workflow we support to cut PNG decode time without touching
    /// the JSON or losing trim info). Stored separately per axis because
    /// nothing forces uniform scaling.
    texture_scale_x: f32 = 1.0,
    texture_scale_y: f32 = 1.0,
    /// Logical atlas dims from the JSON's `meta.size` (null when the JSON
    /// omitted a meta block, e.g. comptime atlases). Retained — unlike the
    /// transient `AtlasMeta` — so screen-space consumers (the in-game
    /// UI-kit `resolveUiFrame`, #771) can derive a frame's normalised UV
    /// (`logical_rect / logical_dims`) without a renderer texture query.
    /// That query returns null for catalog-uploaded atlases (they bypass
    /// the renderer side-table), so the retained logical dims are the only
    /// path that resolves UVs for both the legacy and streaming loads.
    logical_width: ?u32 = null,
    logical_height: ?u32 = null,
    /// Lazy-load state. When non-null, the atlas's JSON has been parsed
    /// into `sprites` but the PNG hasn't been decoded yet. Calling
    /// `Game.loadAtlasIfNeeded(name)` decodes the bytes, uploads the
    /// texture, populates `texture_id`, derives the scale, and clears
    /// `pending`. After that point the atlas is indistinguishable from
    /// one loaded eagerly. `is_loaded()` is the predicate.
    pending: ?PendingImage = null,
    /// Retained copy of the `PendingImage` that `markPendingLoaded`
    /// promoted. Survives the `pending = null` clear so the
    /// GPU-context-loss path (`invalidateUploadedTextures`, Android
    /// TERM_WINDOW) can re-arm `pending` and let the idempotent per-tick
    /// `bridgeAllReadyImageAssets` re-wire a fresh `texture_id` once the
    /// surface returns. The borrowed `bytes` / `file_type` slices are
    /// program-lifetime (`@embedFile`), so retaining them is free. `null`
    /// for atlases never loaded via the pending path (eager
    /// `loadAtlasFromJson` / `loadAtlasComptime`), which therefore don't
    /// participate in GPU re-upload — they hold a renderer-owned texture
    /// the catalog re-decode path doesn't manage. (epic #386 Phase 4)
    loaded_image: ?PendingImage = null,

    pub fn init(allocator: std.mem.Allocator) RuntimeAtlas {
        return .{ .sprites = std.StringHashMap(SpriteData).init(allocator) };
    }

    pub fn deinit(self: *RuntimeAtlas) void {
        if (self.owns_keys) {
            var it = self.sprites.keyIterator();
            while (it.next()) |key| {
                self.sprites.allocator.free(key.*);
            }
        }
        self.sprites.deinit();
    }

    pub fn addSprite(self: *RuntimeAtlas, name: []const u8, data: SpriteData) !void {
        try self.sprites.put(name, data);
    }

    pub fn get(self: *const RuntimeAtlas, name: []const u8) ?SpriteData {
        return self.sprites.get(name);
    }

    pub fn has(self: *const RuntimeAtlas, name: []const u8) bool {
        return self.sprites.contains(name);
    }

    pub fn count(self: *const RuntimeAtlas) usize {
        return self.sprites.count();
    }

    /// `true` when the PNG has been decoded and a real `texture_id` is
    /// available. `false` for atlases that have only been registered
    /// (parsed JSON, deferred PNG decode).
    pub fn isLoaded(self: *const RuntimeAtlas) bool {
        return self.pending == null;
    }
};

/// Texture manager — unified API for multiple atlases with JSON loading.
pub const TextureManager = struct {
    atlases: std.StringHashMap(RuntimeAtlas),
    allocator: std.mem.Allocator,
    version: u32 = 0,
    /// Names of the atlases registered as UI atlases (`markUiAtlas`,
    /// engine#962). Kept by name, apart from `atlases`, so the mark
    /// survives the atlas being replaced, reloaded or not loaded yet.
    ui_atlas_names: std.StringHashMapUnmanaged(void) = .empty,

    pub fn init(allocator: std.mem.Allocator) TextureManager {
        return .{
            .atlases = std.StringHashMap(RuntimeAtlas).init(allocator),
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *TextureManager) void {
        self.freeAllEntries();
        self.atlases.deinit();
        var it = self.ui_atlas_names.keyIterator();
        while (it.next()) |key| self.allocator.free(key.*);
        self.ui_atlas_names.deinit(self.allocator);
    }

    /// Register `name` as a UI atlas (a UI-kit theme, say): world sprite
    /// lookups (`findSprite`, the per-entity `SpriteCache`) skip it, so a
    /// theme frame can never stand in for a world sprite of the same name,
    /// whatever the atlas map's hash order (engine#962, RFC 792 R3). UI
    /// lookups (`findUiSprite`) still see it, first. The mark is by name: it
    /// can come before the atlas is loaded and outlives a reload. Bumps
    /// `version`, so cached lookups re-resolve.
    pub fn markUiAtlas(self: *TextureManager, name: []const u8) !void {
        if (self.ui_atlas_names.contains(name)) return;
        const owned = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(owned);
        try self.ui_atlas_names.put(self.allocator, owned, {});
        self.version += 1;
    }

    /// Undo `markUiAtlas`: `name` takes part in world lookups again.
    pub fn unmarkUiAtlas(self: *TextureManager, name: []const u8) void {
        const kv = self.ui_atlas_names.fetchRemove(name) orelse return;
        self.allocator.free(kv.key);
        self.version += 1;
    }

    pub fn isUiAtlas(self: *const TextureManager, name: []const u8) bool {
        return self.ui_atlas_names.contains(name);
    }

    /// Register a new empty atlas by name. Replaces any existing atlas with the same name.
    pub fn addAtlas(self: *TextureManager, name: []const u8) !*RuntimeAtlas {
        self.removeExisting(name);
        const owned_name = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(owned_name);
        try self.atlases.put(owned_name, RuntimeAtlas.init(self.allocator));
        self.version += 1;
        return self.atlases.getPtr(owned_name).?;
    }

    /// Texture dimensions for the actual loaded image. Used by the
    /// scale-aware atlas loaders to compute `texture_scale_*` against
    /// the JSON's `meta.size`. When the dims aren't known (e.g. the
    /// caller doesn't track them), passing `null` falls back to a
    /// scale of 1.0 — matching the legacy behavior.
    pub const TextureDims = struct {
        width: u32,
        height: u32,
    };

    /// Load an atlas from a TexturePacker JSON file and associate it with a texture.
    /// Replaces any existing atlas with the same name.
    pub fn loadAtlasFromJson(
        self: *TextureManager,
        name: []const u8,
        json_path: [:0]const u8,
        texture_id: TextureId,
        actual_dims: ?TextureDims,
    ) !void {
        var atlas = RuntimeAtlas.init(self.allocator);
        atlas.texture_id = texture_id;
        atlas.owns_keys = true;
        errdefer atlas.deinit();

        const meta = try parseTexturePackerJson(self.allocator, json_path, &atlas.sprites);
        applyTextureScale(&atlas, meta, actual_dims);

        self.removeExisting(name);
        const owned_name = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(owned_name);

        try self.atlases.put(owned_name, atlas);
        self.version += 1;
    }

    /// Load an atlas from JSON content already in memory.
    /// Replaces any existing atlas with the same name.
    pub fn loadAtlasFromJsonContent(
        self: *TextureManager,
        name: []const u8,
        json_content: []const u8,
        texture_id: TextureId,
        actual_dims: ?TextureDims,
    ) !void {
        var atlas = RuntimeAtlas.init(self.allocator);
        atlas.texture_id = texture_id;
        atlas.owns_keys = true;
        errdefer atlas.deinit();

        const meta = try parseTexturePackerJsonContent(self.allocator, json_content, &atlas.sprites);
        applyTextureScale(&atlas, meta, actual_dims);

        self.removeExisting(name);
        const owned_name = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(owned_name);

        try self.atlases.put(owned_name, atlas);
        self.version += 1;
    }

    /// Register an atlas from comptime sprite data (from ComptimeAtlas).
    /// Sprite names are comptime string literals — no heap allocation needed for keys.
    /// Replaces any existing atlas with the same name.
    pub fn loadAtlasComptime(
        self: *TextureManager,
        name: []const u8,
        comptime sprites: []const SpriteData,
        texture_id: TextureId,
    ) !void {
        var atlas = RuntimeAtlas.init(self.allocator);
        atlas.texture_id = texture_id;
        // Keys are comptime literals, no need to dupe or free them
        atlas.owns_keys = false;
        errdefer atlas.deinit();

        inline for (sprites) |sprite| {
            try atlas.sprites.put(sprite.name, sprite);
        }

        self.removeExisting(name);
        const owned_name = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(owned_name);

        try self.atlases.put(owned_name, atlas);
        self.version += 1;
    }

    /// Get an atlas by name.
    pub fn getAtlas(self: *const TextureManager, name: []const u8) ?*const RuntimeAtlas {
        return self.atlases.getPtr(name);
    }

    /// Mutable accessor used by the lazy-load path to mark a pending
    /// atlas as decoded. Not exposed as part of the read API because
    /// modifying sprites after registration would invalidate the
    /// sprite cache.
    pub fn getAtlasMut(self: *TextureManager, name: []const u8) ?*RuntimeAtlas {
        return self.atlases.getPtr(name);
    }

    /// Register an atlas in **pending** state — JSON parsed eagerly,
    /// PNG decode deferred. The caller must keep BOTH `image_data`
    /// and `file_type` alive until `markPendingLoaded` is called for
    /// this atlas — both are stored as borrowed slices on
    /// `PendingImage` without being duplicated. Passing
    /// `@embedFile`/comptime string-literal slices is the easy path,
    /// since they live for the program lifetime.
    ///
    /// Used by the lazy-load init path. Pair with
    /// `Game.loadAtlasIfNeeded(name)` to materialise the texture on
    /// demand.
    pub fn registerPendingAtlas(
        self: *TextureManager,
        name: []const u8,
        json_content: []const u8,
        image_data: []const u8,
        file_type: [:0]const u8,
    ) !void {
        var atlas = RuntimeAtlas.init(self.allocator);
        atlas.texture_id = .invalid;
        atlas.owns_keys = true;
        errdefer atlas.deinit();

        const meta = try parseTexturePackerJsonContent(self.allocator, json_content, &atlas.sprites);
        atlas.pending = .{
            .bytes = image_data,
            .file_type = file_type,
            .meta = meta,
        };

        self.removeExisting(name);
        const owned_name = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(owned_name);

        try self.atlases.put(owned_name, atlas);
        self.version += 1;
    }

    /// Bind a catalog-loaded atlas to the texture the catalog currently
    /// holds for it. Called by `Game.loadAtlasIfNeeded` after the busy
    /// pump and by the per-tick / manifest bridges with the catalog
    /// entry's `resource` handle for THIS asset name.
    ///
    /// Two cases bind:
    ///   * the atlas is `pending` (first load, or re-armed by a surface
    ///     loss / scene release) — promote it to loaded;
    ///   * the atlas is already loaded but `texture_id` differs from the
    ///     handle the catalog now holds for the same asset — REBIND.
    ///
    /// The second case is what keys the binding to the asset's identity
    /// rather than to a one-shot latch (engine#821). The catalog frees an
    /// image's texture whenever its refcount hits 0 (scene swap, a
    /// second `loadGameState`, a gate rollback, …) and re-uploads it on
    /// the next acquire into whichever slot is free — the assembler
    /// adapter hands out slots lowest-free-first, in decode-completion
    /// order, so the same atlas routinely comes back under a DIFFERENT
    /// handle while its old handle is re-issued to a different atlas.
    /// Before this, the binding survived only if every release site
    /// remembered to re-arm `pending` (#822 covered the scene-swap
    /// release; the load-path release did not), and a missed site left
    /// the atlas latched onto a handle that now resolved to someone
    /// else's texture: rooms drew hull slices. Now the bridge walk,
    /// which passes the catalog's CURRENT handle for the name every
    /// tick, converges the binding on its own — the re-arms are still
    /// done (they blank the atlas the instant its texture dies instead
    /// of one tick later) but no longer load-bearing for correctness.
    ///
    /// Returns `error.AtlasNotPending` when nothing changed (already
    /// bound to `texture_id`), so callers can treat it as the routine
    /// "no-op" it always was. Eager atlases (`loaded_image == null`,
    /// bound by `loadAtlasFromJson` / `loadAtlasComptime` to a renderer
    /// texture the catalog does not manage) never rebind here.
    pub fn markPendingLoaded(
        self: *TextureManager,
        name: []const u8,
        texture_id: TextureId,
        actual_dims: ?TextureDims,
    ) !void {
        const atlas = self.atlases.getPtr(name) orelse return error.AtlasNotFound;
        const image = atlas.pending orelse blk: {
            // Already loaded. Same handle → genuine no-op. A different
            // handle from the catalog for the same name → the texture
            // was re-uploaded behind our back: rebind (see doc above).
            const retained = atlas.loaded_image orelse return error.AtlasNotPending;
            if (atlas.texture_id == texture_id) return error.AtlasNotPending;
            break :blk retained;
        };
        atlas.texture_id = texture_id;
        applyTextureScale(atlas, image.meta, actual_dims);
        // Retain the descriptor so a GPU context loss / scene release
        // can re-arm it (`invalidateUploadedTextures` /
        // `invalidateAtlasBinding`). The slices it holds are
        // program-lifetime, so this is just a value copy.
        atlas.loaded_image = image;
        atlas.pending = null;
        self.version += 1;
    }

    /// GPU surface lost (Android TERM_WINDOW / `Game.surfaceLost`).
    ///
    /// TERM_WINDOW destroys every GPU texture; the `texture_id` each
    /// atlas holds is now stale. For every atlas that was loaded via the
    /// pending path (`loaded_image != null`), reset `texture_id = 0` and
    /// re-arm `pending` from the retained descriptor so the idempotent
    /// per-tick `bridgeAllReadyImageAssets` → `markPendingLoaded` walk
    /// re-wires a FRESH handle once the catalog re-uploads. Without the
    /// re-arm, `markPendingLoaded` would early-return `AtlasNotPending`
    /// and the atlas would keep its dead `texture_id`.
    ///
    /// Atlases loaded eagerly (`loaded_image == null`) are left alone —
    /// they don't go through the catalog re-decode pipeline, so there is
    /// nothing here to re-wire them to. Bumps `version` so the sprite
    /// cache re-resolves against the reset `texture_id`.
    pub fn invalidateUploadedTextures(self: *TextureManager) void {
        var it = self.atlases.valueIterator();
        while (it.next()) |atlas| {
            const retained = atlas.loaded_image orelse continue;
            atlas.texture_id = .invalid;
            atlas.pending = retained;
        }
        self.version += 1;
    }

    /// Per-atlas variant of `invalidateUploadedTextures` for the scene
    /// UNLOAD path (engine#821). When a scene release drops an image
    /// asset to refcount 0, its GPU texture is freed and its catalog
    /// slot becomes recyclable — the next scene's uploads land in
    /// completion order and can re-take that slot for a DIFFERENT
    /// atlas, overwriting the old registry key. Without a re-arm,
    /// `markPendingLoaded` refuses the rebind (`AtlasNotPending`) and
    /// the atlas keeps a `texture_id` that now resolves to someone
    /// else's texture: sprites silently draw the wrong atlas. Re-arming
    /// lets the per-tick bridge rebind a fresh handle exactly like the
    /// surface-loss path does.
    ///
    /// Idempotent and cheap when the atlas is already pending — the
    /// per-tick bridge calls this for every image entry whose catalog
    /// resource is gone (engine#821), so it must not bump `version`
    /// (and thereby flush the sprite cache) frame after frame.
    pub fn invalidateAtlasBinding(self: *TextureManager, name: []const u8) void {
        const atlas = self.atlases.getPtr(name) orelse return;
        const retained = atlas.loaded_image orelse return;
        if (atlas.pending != null and atlas.texture_id == .invalid) return;
        atlas.texture_id = .invalid;
        atlas.pending = retained;
        self.version += 1;
    }

    /// Search the world atlases for a sprite by name: every atlas but the
    /// ones marked with `markUiAtlas`.
    pub fn findSprite(self: *const TextureManager, sprite_name: []const u8) ?FindSpriteResult {
        return self.findIn(sprite_name, .world);
    }

    /// Search for a UI frame by name: the atlases marked with
    /// `markUiAtlas` first, then the world atlases. A UI frame that shares
    /// its name with a world sprite therefore resolves to the UI atlas,
    /// and an unmarked atlas still serves the UI as before.
    pub fn findUiSprite(self: *const TextureManager, sprite_name: []const u8) ?FindSpriteResult {
        return self.findIn(sprite_name, .ui) orelse self.findIn(sprite_name, .world);
    }

    fn findIn(self: *const TextureManager, sprite_name: []const u8, kind: enum { world, ui }) ?FindSpriteResult {
        var it = self.atlases.iterator();
        while (it.next()) |entry| {
            if (self.isUiAtlas(entry.key_ptr.*) != (kind == .ui)) continue;
            const atlas = entry.value_ptr;
            if (atlas.get(sprite_name)) |data| {
                return .{
                    .sprite = data,
                    .texture_id = atlas.texture_id,
                    .texture_scale_x = atlas.texture_scale_x,
                    .texture_scale_y = atlas.texture_scale_y,
                    .atlas_logical_width = atlas.logical_width,
                    .atlas_logical_height = atlas.logical_height,
                };
            }
        }
        return null;
    }

    /// Remove an existing atlas if present (used before replacing with a new one).
    fn removeExisting(self: *TextureManager, name: []const u8) void {
        if (self.atlases.fetchRemove(name)) |kv| {
            self.allocator.free(kv.key);
            var atlas = kv.value;
            atlas.deinit();
        }
    }

    /// Remove an atlas by name, freeing all associated memory.
    pub fn unloadAtlas(self: *TextureManager, name: []const u8) void {
        if (self.atlases.fetchRemove(name)) |kv| {
            self.allocator.free(kv.key);
            var atlas = kv.value;
            atlas.deinit();
            self.version += 1;
        }
    }

    /// Remove all atlases.
    pub fn unloadAll(self: *TextureManager) void {
        self.freeAllEntries();
        self.atlases.clearRetainingCapacity();
        self.version += 1;
    }

    fn freeAllEntries(self: *TextureManager) void {
        var it = self.atlases.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            entry.value_ptr.deinit();
        }
    }

    pub fn atlasCount(self: *const TextureManager) usize {
        return self.atlases.count();
    }

    pub fn totalSpriteCount(self: *const TextureManager) usize {
        var total: usize = 0;
        var it = self.atlases.valueIterator();
        while (it.next()) |atlas| {
            total += atlas.count();
        }
        return total;
    }

    pub fn getVersion(self: *const TextureManager) u32 {
        return self.version;
    }
};

/// Per-entity sprite lookup cache with version-based invalidation.
/// Avoids repeated hash map lookups when sprite names and atlases haven't changed.
pub const SpriteCache = struct {
    entries: std.AutoHashMap(u32, CacheEntry),
    allocator: std.mem.Allocator,
    hits: u64 = 0,
    misses: u64 = 0,

    const CacheEntry = struct {
        result: FindSpriteResult,
        atlas_version: u32,
        name_hash: u64,
    };

    pub fn init(allocator: std.mem.Allocator) SpriteCache {
        return .{
            .entries = std.AutoHashMap(u32, CacheEntry).init(allocator),
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *SpriteCache) void {
        self.entries.deinit();
    }

    /// Look up a sprite for an entity, using the cache when possible.
    /// Returns cached result if atlas version and sprite name haven't changed.
    pub fn lookup(
        self: *SpriteCache,
        entity_id: u32,
        sprite_name: []const u8,
        manager: *const TextureManager,
    ) ?FindSpriteResult {
        if (sprite_name.len == 0) return null;

        const current_version = manager.version;
        const name_hash = std.hash.Wyhash.hash(0, sprite_name);

        if (self.entries.get(entity_id)) |cached| {
            if (cached.atlas_version == current_version and cached.name_hash == name_hash) {
                self.hits += 1;
                return cached.result;
            }
        }

        // Cache miss — do the full lookup
        self.misses += 1;
        const result = manager.findSprite(sprite_name) orelse return null;

        self.entries.put(entity_id, .{
            .result = result,
            .atlas_version = current_version,
            .name_hash = name_hash,
        }) catch {};

        return result;
    }

    /// Remove a cached entry (e.g. when entity is destroyed).
    pub fn invalidate(self: *SpriteCache, entity_id: u32) void {
        _ = self.entries.remove(entity_id);
    }

    /// Clear the entire cache (e.g. on scene change).
    pub fn clear(self: *SpriteCache) void {
        self.entries.clearRetainingCapacity();
    }

    pub fn entryCount(self: *const SpriteCache) usize {
        return self.entries.count();
    }
};

// ── JSON Parsing ────────────────────────────────────────────

/// Per-atlas metadata extracted from `meta.size` in the JSON. Optional
/// because not every TexturePacker output includes a `meta` block.
pub const AtlasMeta = struct {
    /// Logical pixel grid the atlas was authored against. When this
    /// differs from the actual texture pixel dims, the loader derives
    /// a `texture_scale` so source-rect coords stay in physical space
    /// while display coords stay at the original resolution.
    logical_width: ?u32 = null,
    logical_height: ?u32 = null,
};

/// Parse a TexturePacker JSON Hash format file into a sprite map.
/// Returns `meta.size` so the caller can derive a texture scale.
fn parseTexturePackerJson(
    allocator: std.mem.Allocator,
    json_path: [:0]const u8,
    sprites: *std.StringHashMap(SpriteData),
) !AtlasMeta {
    const content = try std.Io.Dir.cwd().readFileAlloc(io_helper.io(), json_path, allocator, .limited(10 * 1024 * 1024));
    defer allocator.free(content);

    return parseTexturePackerJsonContent(allocator, content, sprites);
}

/// Parse TexturePacker JSON content (already in memory) into a sprite map.
/// Returns `meta.size` so the caller can derive a texture scale.
fn parseTexturePackerJsonContent(
    allocator: std.mem.Allocator,
    content: []const u8,
    sprites: *std.StringHashMap(SpriteData),
) !AtlasMeta {
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, content, .{});
    defer parsed.deinit();

    const root = parsed.value.object;
    const frames_val = root.get("frames") orelse return error.InvalidAtlasFormat;

    switch (frames_val) {
        .object => |frames_obj| try parseFramesObject(allocator, frames_obj, sprites),
        .array => |frames_arr| try parseFramesArray(allocator, frames_arr, sprites),
        else => return error.InvalidAtlasFormat,
    }

    var meta: AtlasMeta = .{};
    if (root.get("meta")) |meta_val| {
        if (meta_val == .object) {
            if (meta_val.object.get("size")) |size_val| {
                if (size_val == .object) {
                    const size_obj = size_val.object;
                    meta.logical_width = jsonInt(u32, size_obj.get("w"));
                    meta.logical_height = jsonInt(u32, size_obj.get("h"));
                }
            }
        }
    }
    return meta;
}

/// Compute and apply the per-axis texture scale by comparing the JSON's
/// logical size against the actual texture's pixel dims. When either is
/// missing or zero the scale stays at `1.0` — preserving legacy
/// behavior for callers that don't track texture dims.
fn applyTextureScale(atlas: *RuntimeAtlas, meta: AtlasMeta, actual_dims: ?TextureManager.TextureDims) void {
    // Retain the authored logical dims regardless of whether actual texture
    // dims are known — the catalog upload path passes `null` actual_dims but
    // still has `meta.size`, and #771's `resolveUiFrame` needs these.
    atlas.logical_width = meta.logical_width;
    atlas.logical_height = meta.logical_height;
    const dims = actual_dims orelse return;
    if (meta.logical_width) |lw| {
        if (lw > 0 and dims.width > 0) {
            atlas.texture_scale_x = @as(f32, @floatFromInt(dims.width)) / @as(f32, @floatFromInt(lw));
        }
    }
    if (meta.logical_height) |lh| {
        if (lh > 0 and dims.height > 0) {
            atlas.texture_scale_y = @as(f32, @floatFromInt(dims.height)) / @as(f32, @floatFromInt(lh));
        }
    }
}

/// Parse frames in JSON Hash format: { "name": { "frame": {...}, ... }, ... }
fn parseFramesObject(
    allocator: std.mem.Allocator,
    frames: std.json.ObjectMap,
    sprites: *std.StringHashMap(SpriteData),
) !void {
    var it = frames.iterator();
    while (it.next()) |entry| {
        const name = entry.key_ptr.*;
        const val = entry.value_ptr.object;
        const sprite = extractSpriteData(val) orelse continue;

        const owned_name = try allocator.dupe(u8, name);
        if (sprites.fetchPut(owned_name, sprite) catch null) |old| {
            allocator.free(old.key);
        }
    }
}

/// Parse frames in JSON Array format: [ { "filename": "name", "frame": {...}, ... }, ... ]
fn parseFramesArray(
    allocator: std.mem.Allocator,
    frames: std.json.Array,
    sprites: *std.StringHashMap(SpriteData),
) !void {
    for (frames.items) |item| {
        const val = item.object;
        const filename = val.get("filename") orelse continue;
        const name = switch (filename) {
            .string => |s| s,
            else => continue,
        };
        const sprite = extractSpriteData(val) orelse continue;

        const owned_name = try allocator.dupe(u8, name);
        if (sprites.fetchPut(owned_name, sprite) catch null) |old| {
            allocator.free(old.key);
        }
    }
}

/// Extract SpriteData from a single frame's JSON object.
fn extractSpriteData(val: std.json.ObjectMap) ?SpriteData {
    const frame_obj = (val.get("frame") orelse return null).object;
    const rotated = if (val.get("rotated")) |v| v.bool else false;
    const trimmed = if (val.get("trimmed")) |v| v.bool else false;

    var offset_x: i32 = 0;
    var offset_y: i32 = 0;
    if (val.get("spriteSourceSize")) |sss_val| {
        const sss = sss_val.object;
        offset_x = jsonInt(i32, sss.get("x"));
        offset_y = jsonInt(i32, sss.get("y"));
    }

    var source_width: u32 = 0;
    var source_height: u32 = 0;
    if (val.get("sourceSize")) |ss_val| {
        const ss = ss_val.object;
        source_width = jsonInt(u32, ss.get("w"));
        source_height = jsonInt(u32, ss.get("h"));
    }

    return .{
        .x = jsonInt(u32, frame_obj.get("x")),
        .y = jsonInt(u32, frame_obj.get("y")),
        .width = jsonInt(u32, frame_obj.get("w")),
        .height = jsonInt(u32, frame_obj.get("h")),
        .rotated = rotated,
        .trimmed = trimmed,
        .offset_x = offset_x,
        .offset_y = offset_y,
        .source_width = source_width,
        .source_height = source_height,
    };
}

fn jsonInt(comptime T: type, val: ?std.json.Value) T {
    const v = val orelse return 0;
    return switch (v) {
        .integer => |i| @intCast(i),
        .float => |f| @intFromFloat(f),
        else => 0,
    };
}
