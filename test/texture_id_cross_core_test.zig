//! labelle-gfx#326 against a REAL second instance of labelle-core: the
//! v3.0.0 that the lazy `labelle_gfx` test pin depends on, a different
//! module from the engine's own core. `normalizeHandle` recognises core's
//! texture types by name and shape (two core instances share no type to
//! compare), so this pins that check to the real declarations rather
//! than local stand-ins.

const std = @import("std");
const testing = std.testing;
const engine = @import("engine");
const core = @import("labelle-core");
const other = @import("other-core");

test "the second core instance is a distinct module" {
    try testing.expect(core.TextureId != other.TextureId);
    try testing.expect(core.BackendTextureId != other.BackendTextureId);
}

test "another core's TextureId converts to the engine's, both ways" {
    try testing.expect(engine.textureHandleConversionAllowed(core.TextureId, other.TextureId));
    try testing.expect(engine.textureHandleConversionAllowed(other.TextureId, core.TextureId));

    const in: other.TextureId = @fromBackingInt(4321);
    const out = engine.normalizeTextureHandle(core.TextureId, in);
    try testing.expectEqual(@as(u32, 4321), out.toInt());
}

test "another core's BackendTextureId is refused as a TextureId" {
    try testing.expect(!engine.textureHandleConversionAllowed(core.TextureId, other.BackendTextureId));
    try testing.expect(!engine.textureHandleConversionAllowed(other.TextureId, core.BackendTextureId));
    try testing.expect(!engine.textureHandleConversionAllowed(other.TextureId, other.BackendTextureId));
}
