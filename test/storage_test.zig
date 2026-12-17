const std = @import("std");
const s = @import("storage");
const a = std.testing.allocator;

test "default native store preserves explicit save directory and injected store" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [4096]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    const Default = s.Default(struct {});
    var selected = try Default.init(a, .{ .app_id = "test-game", .native_directory = buffer[0..length] });
    defer selected.deinit();
    _ = try finish(selected.store(), .{ .write = .{ .name = "old-slot.json", .bytes = "world" } });
    var reopened = try Default.init(a, .{ .app_id = "test-game", .native_directory = buffer[0..length] });
    defer reopened.deinit();
    const read = try finish(reopened.store(), .{ .read = .{ .name = "old-slot.json", .max_bytes = 10 } });
    defer read.deinit(a);
    try std.testing.expectEqualStrings("world", read.read);
    var injected = try Default.init(a, .{ .app_id = "test-game", .native_directory = "ignored", .store = selected.store() });
    defer injected.deinit();
    try std.testing.expect(injected.directory == null);
    _ = try finish(injected.store(), .{ .delete = "old-slot.json" });
    try std.testing.expectError(error.NotFound, finish(reopened.store(), .{ .read = .{ .name = "old-slot.json", .max_bytes = 10 } }));
}

fn failSync(_: ?*anyopaque, _: std.Io.File) std.Io.File.SyncError!void {
    return error.NoSpaceLeft;
}

test "failed durable overwrite preserves previous save and does not list temporary files" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [4096]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    var files = try s.Files.init(std.testing.io, buffer[0..length]);
    _ = try finish(files.store(), .{ .write = .{ .name = "a.json", .bytes = "good" } });
    var vtable = std.testing.io.vtable.*;
    vtable.fileSync = failSync;
    var failing_io = std.testing.io;
    failing_io.vtable = &vtable;
    var failed = try s.Files.init(failing_io, buffer[0..length]);
    try std.testing.expectError(error.QuotaExceeded, finish(failed.store(), .{ .write = .{ .name = "a.json", .bytes = "bad" } }));
    const read = try finish(files.store(), .{ .read = .{ .name = "a.json", .max_bytes = 100 } });
    defer read.deinit(a);
    try std.testing.expectEqualStrings("good", read.read);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".pending/orphan", .data = "crash-left bytes" });
    const list = try finish(files.store(), .list);
    defer list.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), list.list.len);
}

test "missing namespace lists empty, reads missing and is created on first write" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [4096]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    const directory = try a.print("{s}/new-saves", .{buffer[0..length]});
    defer a.free(directory);
    var files = try s.Files.init(std.testing.io, directory);
    const empty = try finish(files.store(), .list);
    defer empty.deinit(a);
    try std.testing.expectEqual(@as(usize, 0), empty.list.len);
    _ = try finish(files.store(), .{ .delete = "missing" });
    try std.testing.expectError(error.NotFound, finish(files.store(), .{ .read = .{ .name = "missing", .max_bytes = 100 } }));
    _ = try finish(files.store(), .{ .write = .{ .name = "empty", .bytes = "" } });
    const read = try finish(files.store(), .{ .read = .{ .name = "empty", .max_bytes = 0 } });
    defer read.deinit(a);
    try std.testing.expectEqual(@as(usize, 0), read.read.len);
}

fn finish(store: s.Store, request: s.Request) !s.Result {
    var operation = try store.begin(a, request);
    defer operation.deinit();
    return (try operation.poll()) orelse error.UnexpectedPending;
}

// Dir.setTimestamps is not implemented on Windows in Zig 0.16. Updating
// the open file works on every host and still exercises real file mtimes.
fn setModified(dir: std.Io.Dir, path: []const u8, timestamp: std.Io.Timestamp) !void {
    const file = try dir.openFile(std.testing.io, path, .{ .mode = .read_write });
    defer file.close(std.testing.io);
    try file.setTimestamps(std.testing.io, .{ .modify_timestamp = .{ .new = timestamp } });
}

test "file reads preserve large payloads across reopen and enforce the exact size limit" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [4096]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    var files = try s.Files.init(std.testing.io, buffer[0..length]);
    const payload = try a.alloc(u8, 128 * 1024 + 17);
    defer a.free(payload);
    for (payload, 0..) |*byte, i| byte.* = @truncate(i);
    _ = try finish(files.store(), .{ .write = .{ .name = "world.json", .bytes = payload } });
    for (0..3) |_| {
        var reopened = try s.Files.init(std.testing.io, buffer[0..length]);
        const read = try finish(reopened.store(), .{ .read = .{ .name = "world.json", .max_bytes = payload.len } });
        defer read.deinit(a);
        try std.testing.expectEqualSlices(u8, payload, read.read);
        try std.testing.expectError(error.TooLarge, finish(reopened.store(), .{ .read = .{ .name = "world.json", .max_bytes = payload.len - 1 } }));
    }
}

test "file blobs survive reopen, overwrite, list metadata and independent sidecars" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [4096]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    var first = try s.Files.init(std.testing.io, buffer[0..length]);
    _ = try finish(first.store(), .{ .write = .{ .name = "colony.json", .bytes = "first" } });
    _ = try finish(first.store(), .{ .write = .{ .name = "colony.meta", .bytes = "{\"day\":3}" } });
    _ = try finish(first.store(), .{ .write = .{ .name = "second.json", .bytes = "second" } });
    _ = try finish(first.store(), .{ .write = .{ .name = "colony.json", .bytes = "replacement" } });
    var reopened = try s.Files.init(std.testing.io, buffer[0..length]);
    const read = try finish(reopened.store(), .{ .read = .{ .name = "colony.json", .max_bytes = 1024 } });
    defer read.deinit(a);
    try std.testing.expectEqualStrings("replacement", read.read);
    const list = try finish(reopened.store(), .list);
    defer list.deinit(a);
    try std.testing.expectEqual(@as(usize, 3), list.list.len);
    var found = false;
    for (list.list) |entry| if (std.mem.eql(u8, entry.name, "colony.json")) {
        found = true;
        try std.testing.expectEqual(@as(u64, 11), entry.size);
        try std.testing.expect(entry.modified_ns > 0);
    };
    try std.testing.expect(found);
    _ = try finish(reopened.store(), .{ .delete = "colony.json" });
    _ = try finish(reopened.store(), .{ .delete = "colony.json" });
    try std.testing.expectError(error.NotFound, finish(reopened.store(), .{ .read = .{ .name = "colony.json", .max_bytes = 1024 } }));
    const meta = try finish(reopened.store(), .{ .read = .{ .name = "colony.meta", .max_bytes = 1024 } });
    defer meta.deinit(a);
    try std.testing.expectEqualStrings("{\"day\":3}", meta.read);
    try std.testing.expectError(error.TooLarge, finish(reopened.store(), .{ .read = .{ .name = "second.json", .max_bytes = 2 } }));
}

test "keys cannot escape namespace or select Windows special files" {
    for ([_][]const u8{ "", ".", "..", "../x", "a/b", "a\\b", "C:x", "x:stream", "x\x00", "x.", "x ", "CON", "nul.json", "com1.meta", "LPT9", "\xff" }) |name| {
        try std.testing.expectError(error.InvalidName, s.validateName(name));
    }
    try s.validateName("Colony 2.meta");
    try s.validateName("colônia.json");
    try s.validateName("café.json");
    // C1 controls (UTF-8 C2 80..C2 9F) are rejected like C0 controls.
    for ([_][]const u8{ "a\u{85}b.json", "x\u{9F}", "\u{80}", "\x7f" }) |name| {
        try std.testing.expectError(error.InvalidName, s.validateName(name));
    }
    try s.validateName("\u{A0}x.json"); // first code point past C1 is fine
    for ([_][]const u8{ "CON .json", "CONIN$", "conout$.meta", "COM¹.json" }) |name| {
        try std.testing.expectError(error.InvalidName, s.validateName(name));
    }
    try std.testing.expectError(error.Unavailable, s.Files.init(std.testing.io, "relative"));
    try std.testing.expect(!s.dataRoot.isAbsolute(.windows, "\\data"));
    try std.testing.expect(!s.dataRoot.isAbsolute(.windows, "C:relative"));
    try std.testing.expect(!s.dataRoot.isAbsolute(.windows, "//server"));
    try std.testing.expect(s.dataRoot.isAbsolute(.windows, "//server/share/data"));
    try std.testing.expect(!s.dataRoot.isAbsolute(.linux, "/data\x00suffix"));
}

test "stable roots use override, a platform root and OS user data, never cwd" {
    const cases = .{
        .{ s.dataRoot.Inputs{ .platform = .windows, .app_id = "fp", .local_app_data = "C:/Users/u/AppData/Local" }, "C:/Users/u/AppData/Local/fp" },
        .{ s.dataRoot.Inputs{ .platform = .macos, .app_id = "fp", .home = "/Users/u" }, "/Users/u/Library/Application Support/fp" },
        .{ s.dataRoot.Inputs{ .platform = .linux, .app_id = "fp", .home = "/home/u" }, "/home/u/.local/share/fp" },
        .{ s.dataRoot.Inputs{ .platform = .linux, .app_id = "fp", .xdg_data_home = "/data", .home = "/home/u" }, "/data/fp" },
        .{ s.dataRoot.Inputs{ .platform = .linux, .app_id = "fp", .platform_root = "/data/user/0/fp/files", .home = "/home/u" }, "/data/user/0/fp/files" },
        .{ s.dataRoot.Inputs{ .platform = .linux, .app_id = "fp", .override = "/chosen", .platform_root = "/data/user/0/fp/files" }, "/chosen" },
        .{ s.dataRoot.Inputs{ .platform = .linux, .app_id = "fp", .override = "/chosen" }, "/chosen" },
    };
    inline for (cases) |case| {
        const result = try s.dataRoot.resolve(a, case[0]);
        defer a.free(result);
        try std.testing.expectEqualStrings(case[1], result);
    }
    try std.testing.expectError(error.Unavailable, s.dataRoot.resolve(a, .{ .platform = .linux, .app_id = "fp" }));
    try std.testing.expectError(error.Unavailable, s.dataRoot.resolve(a, .{ .platform = .linux, .app_id = "fp", .platform_root = "relative", .home = "/home/u" }));
    try std.testing.expectError(error.Unavailable, s.dataRoot.resolve(a, .{ .platform = .linux, .app_id = "fp", .override = "relative", .home = "/home/u" }));
}

test "linux XDG_DATA_HOME: empty and relative are ignored, absolute wins, unset uses HOME" {
    const cases = .{
        .{ @as(?[]const u8, null), "/home/u/.local/share/fp" },
        .{ @as(?[]const u8, ""), "/home/u/.local/share/fp" },
        .{ @as(?[]const u8, "relative/data"), "/home/u/.local/share/fp" },
        .{ @as(?[]const u8, "/xdg/data"), "/xdg/data/fp" },
    };
    inline for (cases) |case| {
        const result = try s.dataRoot.resolve(a, .{ .platform = .linux, .app_id = "fp", .xdg_data_home = case[0], .home = "/home/u" });
        defer a.free(result);
        try std.testing.expectEqualStrings(case[1], result);
    }
    // An ignored XDG value with no HOME to fall back on is still unavailable.
    try std.testing.expectError(error.Unavailable, s.dataRoot.resolve(a, .{ .platform = .linux, .app_id = "fp", .xdg_data_home = "" }));
}

test "only aged crash-left staging files are purged; live and foreign entries are kept" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [4096]u8 = undefined;
    const length = try tmp.dir.realPath(io, &buffer);
    // Simulate an interrupted write: a full blob staged but never renamed.
    try tmp.dir.createDirPath(io, ".pending");
    try tmp.dir.writeFile(io, .{ .sub_path = ".pending/0123456789abcdef", .data = "crash-left blob" });
    const aged = std.Io.Timestamp.now(io, .real).subDuration(.fromSeconds(60 * 60));
    try setModified(tmp.dir, ".pending/0123456789abcdef", aged);
    // Another writer's in-flight staging file: fresh, so it must survive.
    try tmp.dir.writeFile(io, .{ .sub_path = ".pending/1111111111111111", .data = "in-flight blob" });
    // Not ours: wrong name pattern, a directory, and (where supported) a
    // symlink whose target must survive.
    try tmp.dir.writeFile(io, .{ .sub_path = ".pending/notes.txt", .data = "keep" });
    try tmp.dir.createDirPath(io, ".pending/fedcba9876543210");
    try tmp.dir.writeFile(io, .{ .sub_path = "target.json", .data = "keep" });
    const linked = if (tmp.dir.symLink(io, "../target.json", ".pending/aaaaaaaaaaaaaaaa", .{})) true else |_| failed: {
        // Windows can leave the newly created placeholder when setting
        // the reparse point fails (for example without symlink privilege).
        tmp.dir.deleteFile(io, ".pending/aaaaaaaaaaaaaaaa") catch {};
        break :failed false;
    };

    var files = try s.Files.init(io, buffer[0..length]);
    _ = try finish(files.store(), .{ .write = .{ .name = "slot.json", .bytes = "live" } });

    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, ".pending/0123456789abcdef", .{}));
    _ = try tmp.dir.statFile(io, ".pending/notes.txt", .{});
    _ = try tmp.dir.statFile(io, ".pending/1111111111111111", .{});
    var kept_dir = try tmp.dir.openDir(io, ".pending/fedcba9876543210", .{});
    kept_dir.close(io);
    if (linked) _ = try tmp.dir.statFile(io, ".pending/aaaaaaaaaaaaaaaa", .{ .follow_symlinks = false });
    const target = try finish(files.store(), .{ .read = .{ .name = "target.json", .max_bytes = 16 } });
    defer target.deinit(a);
    try std.testing.expectEqualStrings("keep", target.read);

    // The live write landed, and no staging file of its own is left behind
    // (the other writer's fresh file is the only staging-named file).
    const read = try finish(files.store(), .{ .read = .{ .name = "slot.json", .max_bytes = 16 } });
    defer read.deinit(a);
    try std.testing.expectEqualStrings("live", read.read);
    var staging = try tmp.dir.openDir(io, ".pending", .{ .iterate = true });
    defer staging.close(io);
    var iterator = staging.iterate();
    while (try iterator.next(io)) |entry| {
        // Windows reports a file symlink as .file. This fixture's known
        // symlink is foreign, already checked above, not a staged blob.
        if (linked and std.mem.eql(u8, entry.name, "aaaaaaaaaaaaaaaa")) continue;
        if (entry.kind == .file and !std.mem.eql(u8, entry.name, "1111111111111111"))
            try std.testing.expect(!s.Files.isStagingName(entry.name));
    }
    const list = try finish(files.store(), .list);
    defer list.deinit(a);
    try std.testing.expectEqual(@as(usize, 2), list.list.len); // slot.json + target.json
}

test "staging staleness uses a safety age" {
    const now: std.Io.Timestamp = .fromNanoseconds(100 * std.time.ns_per_hour);
    try std.testing.expect(!s.Files.isStaleStaging(now, now));
    try std.testing.expect(!s.Files.isStaleStaging(now.subDuration(.fromSeconds(9 * 60)), now));
    try std.testing.expect(s.Files.isStaleStaging(now.subDuration(.fromSeconds(11 * 60)), now));
    // A file stamped in the future (clock skew) is never stale.
    try std.testing.expect(!s.Files.isStaleStaging(now.addDuration(.fromSeconds(60 * 60)), now));
}

test "list stats unknown directory-entry kinds; only regular files are candidates" {
    try std.testing.expect(s.Files.isEntryCandidate(.file));
    try std.testing.expect(s.Files.isEntryCandidate(.unknown));
    for ([_]std.Io.File.Kind{ .directory, .sym_link, .named_pipe, .block_device, .character_device, .unix_domain_socket }) |kind| {
        try std.testing.expect(!s.Files.isEntryCandidate(kind));
    }
}

test "reads refuse a symlinked key; regular keys still read" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [4096]u8 = undefined;
    const length = try tmp.dir.realPath(io, &buffer);
    try tmp.dir.createDirPath(io, "saves");
    try tmp.dir.writeFile(io, .{ .sub_path = "outside.txt", .data = "secret" });
    try tmp.dir.writeFile(io, .{ .sub_path = "saves/slot.json", .data = "save" });
    const directory = try a.print("{s}/saves", .{buffer[0..length]});
    defer a.free(directory);
    var files = try s.Files.init(io, directory);
    const read = try finish(files.store(), .{ .read = .{ .name = "slot.json", .max_bytes = 16 } });
    defer read.deinit(a);
    try std.testing.expectEqualStrings("save", read.read);
    // Symlink creation may be unprivileged-forbidden (Windows); skip then.
    tmp.dir.symLink(io, "../outside.txt", "saves/linked.json", .{}) catch return error.SkipZigTest;
    try std.testing.expectError(error.AccessDenied, finish(files.store(), .{ .read = .{ .name = "linked.json", .max_bytes = 16 } }));
    // Neither the link nor the directory is listed.
    const list = try finish(files.store(), .list);
    defer list.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), list.list.len);
}

test "native directory resolves once with the Files.init stable-path rule" {
    const cases = .{
        // Windows current-drive-rooted and relative paths use cwd's drive.
        .{ s.dataRoot.Platform.windows, "C:\\game", "\\saves", "C:\\saves" },
        .{ s.dataRoot.Platform.windows, "D:\\game", "/saves", "D:\\saves" },
        .{ s.dataRoot.Platform.windows, "C:\\game", "saves", "C:\\game\\saves" },
        .{ s.dataRoot.Platform.windows, "C:\\game", "C:saves", "C:\\game\\saves" },
        .{ s.dataRoot.Platform.windows, "C:\\game", "E:\\keep", "E:\\keep" },
        .{ s.dataRoot.Platform.windows, "C:\\game", "//server/share/saves", "//server/share/saves" },
        .{ s.dataRoot.Platform.linux, "/home/u/game", "saves", "/home/u/game/saves" },
        .{ s.dataRoot.Platform.linux, "/home/u/game", "/saves", "/saves" },
        // Nested relative paths and `..` normalise to a stable absolute path.
        .{ s.dataRoot.Platform.windows, "C:\\game", "data\\saves", "C:\\game\\data\\saves" },
        .{ s.dataRoot.Platform.windows, "C:\\game\\bin", "..\\saves", "C:\\game\\saves" },
        .{ s.dataRoot.Platform.linux, "/home/u/game", "data/saves", "/home/u/game/data/saves" },
        .{ s.dataRoot.Platform.linux, "/home/u/game/bin", "../saves", "/home/u/game/saves" },
    };
    inline for (cases) |case| {
        const result = try s.dataRoot.resolveDirectory(a, case[0], case[1], case[2]);
        defer a.free(result);
        try std.testing.expectEqualStrings(case[3], result);
        try std.testing.expect(s.dataRoot.isAbsolute(case[0], result));
    }
    // A drive-relative path on ANOTHER drive cannot be resolved stably.
    try std.testing.expectError(error.Unavailable, s.dataRoot.resolveDirectory(a, .windows, "C:\\game", "D:saves"));
    try std.testing.expectError(error.Unavailable, s.dataRoot.resolveDirectory(a, .windows, "\\game", "saves"));
}

test "relative native_directory resolves against the process cwd through the real init path (#895)" {
    // No injected cwd: this drives Default.init's own cwd lookup, which used
    // `Dir.cwd().realPath` and failed with Unavailable on Zig 0.16.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [4096]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    const root = buffer[0..length];
    try tmp.dir.createDirPath(std.testing.io, "existing");
    const Default = s.Default(struct {});
    // std.testing.tmpDir lives at `.zig-cache/tmp/<sub_path>` under the cwd.
    const cases = .{
        .{ "existing", "existing" }, // relative, already exists
        .{ "fresh", "fresh" }, // relative, created on first write
        .{ "nested/deeper/saves", "nested" ++ std.fs.path.sep_str ++ "deeper" ++ std.fs.path.sep_str ++ "saves" },
    };
    inline for (cases) |case| {
        const relative = try a.print(".zig-cache/tmp/{s}/{s}", .{ tmp.sub_path, case[0] });
        defer a.free(relative);
        var selected = try Default.init(a, .{ .app_id = "test-game", .native_directory = relative });
        defer selected.deinit();
        const expected = try std.fs.path.join(a, &.{ root, case[1] });
        defer a.free(expected);
        try std.testing.expectEqualStrings(expected, selected.directory.?);
        _ = try finish(selected.store(), .{ .write = .{ .name = "slot.json", .bytes = "saved" } });
        // The blob landed under the tmp dir, read back without the store.
        const on_disk_path = try std.fs.path.join(a, &.{ case[1], "slot.json" });
        defer a.free(on_disk_path);
        var on_disk: [16]u8 = undefined;
        const bytes = try tmp.dir.readFile(std.testing.io, on_disk_path, &on_disk);
        try std.testing.expectEqualStrings("saved", bytes);
    }
}

const Bridge = struct {
    var status_code: i32 = 0;
    var released: usize = 0;
    var payload: []const u8 = "bytes";
    pub fn begin(_: []const u8, _: u32, _: []const u8, _: []const u8, _: usize) u32 {
        return 1;
    }
    pub fn status(_: u32) i32 {
        return status_code;
    }
    pub fn length(_: u32) usize {
        return payload.len;
    }
    pub fn copy(_: u32, bytes: []u8) bool {
        @memcpy(bytes, payload);
        return true;
    }
    pub fn release(_: u32) void {
        released += 1;
    }
};

test "web pending is not success; commit and typed failure consume operation once" {
    Bridge.status_code = 0;
    Bridge.released = 0;
    var web: s.Web(Bridge) = .{ .namespace = "fp" };
    var op = try web.store().begin(a, .{ .write = .{ .name = "q.json", .bytes = "bytes" } });
    defer op.deinit();
    try std.testing.expectEqual(null, try op.poll());
    try std.testing.expectEqual(@as(usize, 0), Bridge.released);
    Bridge.status_code = 1;
    try std.testing.expectEqual(s.Result.written, (try op.poll()).?);
    try std.testing.expectError(error.InvalidOperation, op.poll());
    try std.testing.expectEqual(@as(usize, 1), Bridge.released);
    var failed = try web.store().begin(a, .{ .delete = "q.json" });
    defer failed.deinit();
    Bridge.status_code = -2;
    try std.testing.expectError(error.QuotaExceeded, failed.poll());
    try std.testing.expectEqual(@as(usize, 2), Bridge.released);
}

test "web read and list ownership, malformed list and dropped pending operation" {
    var web: s.Web(Bridge) = .{ .namespace = "fp" };
    Bridge.status_code = 1;
    Bridge.payload = "save";
    const read = try finish(web.store(), .{ .read = .{ .name = "a.json", .max_bytes = 8 } });
    defer read.deinit(a);
    try std.testing.expectEqualStrings("save", read.read);
    Bridge.payload = "[{\"name\":\"a.meta\",\"size\":7,\"modified_ms\":42}]";
    const entries = try finish(web.store(), .list);
    defer entries.deinit(a);
    try std.testing.expectEqualStrings("a.meta", entries.list[0].name);
    try std.testing.expectEqual(@as(i128, 42_000_000), entries.list[0].modified_ns);
    Bridge.payload = "invalid";
    try std.testing.expectError(error.IoFailure, finish(web.store(), .list));
    Bridge.status_code = 0;
    Bridge.released = 0;
    var dropped = try web.store().begin(a, .list);
    dropped.deinit();
    try std.testing.expectEqual(@as(usize, 1), Bridge.released);
}

fn allocationExercise(allocator: std.mem.Allocator) !void {
    var web: s.Web(Bridge) = .{ .namespace = "fp" };
    var operation = try web.store().begin(allocator, .list);
    defer operation.deinit();
    const result = (try operation.poll()).?;
    defer result.deinit(allocator);
}

test "web result allocation failures release handles and partially built lists" {
    Bridge.status_code = 1;
    Bridge.payload = "[{\"name\":\"a.json\",\"size\":1,\"modified_ms\":1},{\"name\":\"b.json\",\"size\":2,\"modified_ms\":2}]";
    try std.testing.checkAllAllocationFailures(a, allocationExercise, .{});
}

/// Real wall clock shifted by `offset_ns`, so a test can "advance time"
/// for a store while file mtimes stay real.
const FakeClock = struct {
    var offset_ns: i96 = 0;
    fn now(userdata: ?*anyopaque, clock: std.Io.Clock) std.Io.Timestamp {
        return std.testing.io.vtable.now(userdata, clock).addDuration(.fromNanoseconds(offset_ns));
    }
};

test "a young staging file kept by one purge is purged by a later write once stale" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [4096]u8 = undefined;
    const length = try tmp.dir.realPath(io, &buffer);
    try tmp.dir.createDirPath(io, ".pending");
    try tmp.dir.writeFile(io, .{ .sub_path = ".pending/0123456789abcdef", .data = "crash-left blob" });
    const five_minutes_ago = std.Io.Timestamp.now(io, .real).subDuration(.fromSeconds(5 * 60));
    try setModified(tmp.dir, ".pending/0123456789abcdef", five_minutes_ago);

    var vtable = io.vtable.*;
    vtable.now = FakeClock.now;
    var clocked = io;
    clocked.vtable = &vtable;
    FakeClock.offset_ns = 0;
    var files = try s.Files.init(clocked, buffer[0..length]);

    // First write: the orphan is only 5 minutes old, so it is kept and a
    // re-check is scheduled for when it turns stale.
    _ = try finish(files.store(), .{ .write = .{ .name = "slot.json", .bytes = "one" } });
    _ = try tmp.dir.statFile(io, ".pending/0123456789abcdef", .{});
    const due = files.staging_purge_due orelse return error.TestExpectedRecheck;
    try std.testing.expect(due.nanoseconds > std.Io.Timestamp.now(io, .real).nanoseconds);

    // Before the due time a write does not purge (it is still young).
    FakeClock.offset_ns = 60 * std.time.ns_per_s;
    _ = try finish(files.store(), .{ .write = .{ .name = "slot.json", .bytes = "two" } });
    _ = try tmp.dir.statFile(io, ".pending/0123456789abcdef", .{});

    // Six more minutes pass (11 minutes old): the next write removes it and,
    // with nothing young left, stops re-checking.
    FakeClock.offset_ns = 6 * std.time.ns_per_min;
    _ = try finish(files.store(), .{ .write = .{ .name = "slot.json", .bytes = "three" } });
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, ".pending/0123456789abcdef", .{}));
    try std.testing.expectEqual(@as(?std.Io.Timestamp, null), files.staging_purge_due);
}

extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;

fn makeFifo(path: [:0]const u8) !void {
    switch (@import("builtin").target.os.tag) {
        .linux => if (std.os.linux.errno(std.os.linux.mknodat(std.os.linux.AT.FDCWD, path, std.os.linux.S.IFIFO | 0o600, 0)) != .SUCCESS) return error.SkipZigTest,
        .macos, .ios, .freebsd, .netbsd, .openbsd, .dragonfly => if (mkfifo(path, 0o600) != 0) return error.SkipZigTest,
        else => return error.SkipZigTest,
    }
}

const Watchdog = struct {
    var done: std.atomic.Value(bool) = .init(false);
    fn run() void {
        var waited: usize = 0;
        while (!done.load(.acquire)) : (waited += 1) {
            if (waited >= 100) @panic("storage read of a non-regular key blocked (watchdog timeout)");
            std.testing.io.sleep(.fromMilliseconds(50), .awake) catch {};
        }
    }
};

test "reads refuse non-regular keys without blocking" {
    const has_fifo = @import("builtin").os.tag != .windows;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [4096]u8 = undefined;
    const length = try tmp.dir.realPath(io, &buffer);
    try tmp.dir.createDir(io, "dir.json", .default_dir);
    // Windows named pipes have their own namespace outside the saves directory.
    if (has_fifo) {
        const fifo_path = try a.printSentinel("{s}/pipe.json", .{buffer[0..length]}, 0);
        defer a.free(fifo_path);
        try makeFifo(fifo_path);
    }

    var files = try s.Files.init(io, buffer[0..length]);
    Watchdog.done.store(false, .release);
    const watchdog = try std.Thread.spawn(.{}, Watchdog.run, .{});
    defer watchdog.join();
    defer Watchdog.done.store(true, .release);
    try std.testing.expectError(error.AccessDenied, finish(files.store(), .{ .read = .{ .name = "dir.json", .max_bytes = 16 } }));
    if (has_fifo) {
        try std.testing.expectError(error.AccessDenied, finish(files.store(), .{ .read = .{ .name = "pipe.json", .max_bytes = 16 } }));
    }
    // Non-regular entries are never listed as blobs.
    const list = try finish(files.store(), .list);
    defer list.deinit(a);
    try std.testing.expectEqual(@as(usize, 0), list.list.len);
}

// `fileInfo`: kind/size/mtime without statx on Linux (old kernels).
test "kindOf reads the S_IFMT bits" {
    try std.testing.expectEqual(std.Io.File.Kind.file, s.fileInfo.kindOf(0o100644));
    try std.testing.expectEqual(std.Io.File.Kind.directory, s.fileInfo.kindOf(0o040755));
    try std.testing.expectEqual(std.Io.File.Kind.sym_link, s.fileInfo.kindOf(0o120777));
    try std.testing.expectEqual(std.Io.File.Kind.named_pipe, s.fileInfo.kindOf(0o010644));
}

test "at and ofFile report a file's kind, size and modified time" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "slot.json", .data = "hello" });
    try tmp.dir.createDir(io, "sub", .default_dir);

    const info = try s.fileInfo.at(io, tmp.dir, "slot.json");
    try std.testing.expectEqual(std.Io.File.Kind.file, info.kind);
    try std.testing.expectEqual(@as(u64, 5), info.size);
    try std.testing.expect(info.mtime_ns > 0);
    // The same answer as std's own stat where it works.
    const st = try tmp.dir.statFile(io, "slot.json", .{ .follow_symlinks = false });
    try std.testing.expectEqual(st.size, info.size);
    try std.testing.expectEqual(st.mtime.nanoseconds, info.mtime_ns);

    try std.testing.expectEqual(std.Io.File.Kind.directory, (try s.fileInfo.at(io, tmp.dir, "sub")).kind);
    try std.testing.expectError(error.FileNotFound, s.fileInfo.at(io, tmp.dir, "missing.json"));

    const file = try tmp.dir.openFile(io, "slot.json", .{});
    defer file.close(io);
    const opened = try s.fileInfo.ofFile(io, file);
    try std.testing.expectEqual(std.Io.File.Kind.file, opened.kind);
    try std.testing.expectEqual(@as(u64, 5), opened.size);
}

// Force directory-creation races deterministically. Reject the std helper
// because its EEXIST path calls statx on Linux, even when used with this Io.
const DirectoryCreationRace = struct {
    var target: []const u8 = "";
    var injected: bool = false;
    var helper_called: bool = false;
    var create_file: bool = false;

    fn create(_: ?*anyopaque, dir: std.Io.Dir, path: []const u8, permissions: std.Io.Dir.Permissions) std.Io.Dir.CreateDirError!void {
        if (!injected and std.mem.eql(u8, path, target)) {
            injected = true;
            if (create_file) {
                dir.writeFile(std.testing.io, .{ .sub_path = path, .data = "foreign" }) catch unreachable;
            } else {
                try dir.createDir(std.testing.io, path, permissions);
            }
        }
        // The real mkdir now returns PathAlreadyExists for the raced path.
        return dir.createDir(std.testing.io, path, permissions);
    }

    fn forbiddenHelper(_: ?*anyopaque, _: std.Io.Dir, _: []const u8, _: std.Io.Dir.Permissions) std.Io.Dir.CreateDirPathError!std.Io.Dir.CreatePathStatus {
        helper_called = true;
        return error.Unexpected;
    }
};

fn directoryCreationRace(intermediate: bool, obstruction: bool) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [4096]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    const namespace = if (intermediate)
        try a.print("{s}/new-parent/saves", .{buffer[0..length]})
    else
        try a.dupe(u8, buffer[0..length]);
    defer a.free(namespace);
    const raced_path = if (intermediate)
        try a.print("{s}/new-parent", .{buffer[0..length]})
    else
        try a.dupe(u8, ".pending");
    defer a.free(raced_path);
    DirectoryCreationRace.target = raced_path;
    defer DirectoryCreationRace.target = "";
    DirectoryCreationRace.injected = false;
    DirectoryCreationRace.helper_called = false;
    DirectoryCreationRace.create_file = obstruction;
    var vtable = std.testing.io.vtable.*;
    vtable.dirCreateDir = DirectoryCreationRace.create;
    vtable.dirCreateDirPath = DirectoryCreationRace.forbiddenHelper;
    var io = std.testing.io;
    io.vtable = &vtable;
    var files = try s.Files.init(io, namespace);
    const result = finish(files.store(), .{ .write = .{ .name = "race.json", .bytes = "saved" } });
    try std.testing.expect(!DirectoryCreationRace.helper_called);
    try std.testing.expect(DirectoryCreationRace.injected);
    if (obstruction) {
        if (result) |value| {
            value.deinit(a);
            return error.TestExpectedError;
        } else |_| {}
        // The obstructing file must never be replaced or traversed.
        const file = try tmp.dir.openFile(std.testing.io, ".pending", .{});
        defer file.close(std.testing.io);
        var reader = file.readerStreaming(std.testing.io, &.{});
        const bytes = try reader.interface.allocRemaining(a, .limited(100));
        defer a.free(bytes);
        try std.testing.expectEqualStrings("foreign", bytes);
    } else {
        _ = try result;
        const read = try finish(files.store(), .{ .read = .{ .name = "race.json", .max_bytes = 20 } });
        defer read.deinit(a);
        try std.testing.expectEqualStrings("saved", read.read);
    }
}

test "concurrent staging directory creation does not use stat-based helpers" {
    try directoryCreationRace(false, false);
}

test "concurrent intermediate directory creation does not use stat-based helpers" {
    try directoryCreationRace(true, false);
}

test "a file appearing in place of the staging directory is refused" {
    try directoryCreationRace(false, true);
}

// ── Web provider injection (#977) ──────────────────────────────────

const ProviderBindings = struct {};
const LegacyBackend = struct {
    pub const PersistentStorage = struct {};
};

test "web bindings come from the selected provider first, then the legacy backend" {
    try std.testing.expectEqual(@as(?type, ProviderBindings), comptime s.webBindings(.{ .web_bindings = ProviderBindings }));
    // The provider wins over a renderer that still ships bindings.
    try std.testing.expectEqual(@as(?type, ProviderBindings), comptime s.webBindings(.{ .web_bindings = ProviderBindings, .backend = LegacyBackend }));
    // Legacy: an older backend's PersistentStorage keeps working.
    try std.testing.expectEqual(@as(?type, LegacyBackend.PersistentStorage), comptime s.webBindings(.{ .backend = LegacyBackend }));
    // A renderer with no PersistentStorage and no provider: none.
    try std.testing.expectEqual(@as(?type, null), comptime s.webBindings(.{}));
    try std.testing.expectEqual(@as(?type, null), comptime s.webBindings(.{ .backend = struct {} }));
}

test "DefaultWith keeps native files, explicit overrides and app_id checks off the web" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [4096]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    const Default = s.DefaultWith(.{ .web_bindings = ProviderBindings });
    var selected = try Default.init(a, .{ .app_id = "test-game", .native_directory = buffer[0..length] });
    defer selected.deinit();
    _ = try finish(selected.store(), .{ .write = .{ .name = "slot.json", .bytes = "native" } });
    const read = try finish(selected.store(), .{ .read = .{ .name = "slot.json", .max_bytes = 10 } });
    defer read.deinit(a);
    try std.testing.expectEqualStrings("native", read.read);
    var injected = try Default.init(a, .{ .app_id = "test-game", .store = selected.store() });
    defer injected.deinit();
    try std.testing.expectEqual(selected.store().context, injected.store().context);
    try std.testing.expectError(error.InvalidName, Default.init(a, .{ .app_id = "../escape" }));
}
