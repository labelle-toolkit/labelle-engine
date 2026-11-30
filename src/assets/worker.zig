//! Asset worker thread + bounded SPSC ring buffers.
//!
//! This file pairs two data structures with a background thread:
//!
//! 1. `SpscRing(T, capacity)` — a tiny lock-free single-producer /
//!    single-consumer ring buffer. The main thread produces
//!    `WorkRequest`s on one instance and consumes `WorkResult`s from
//!    another; the worker thread does the mirror. Head/tail are
//!    `std.atomic.Value(u32)` and the ordering follows the usual SPSC
//!    recipe: the producer publishes its write with a
//!    `release` store and the consumer reads the published head with
//!    an `acquire` load (and vice-versa). No mutex, no allocation.
//!
//! 2. `AssetWorker` — a single `std.Thread` that loops over the
//!    request ring, calls `request.vtable.decode` on the snapshot it
//!    pulled, and pushes the outcome onto the result ring. The worker
//!    *never* touches an `AssetEntry` directly; it only sees the
//!    borrowed fields packed into the `WorkRequest`. This is the
//!    threading invariant documented at the top of `catalog.zig`.
//!
//! Ticket #442 will drain the result ring from `AssetCatalog.pump()`
//! and apply the outcome to the matching entry. Until then the rings
//! and the worker are still live: `acquire()` enqueues work on the
//! first `0 → 1` refcount transition, the worker decodes it and
//! parks on the result ring, and `deinit()` joins the worker cleanly
//! after draining any in-flight results via `loader.drop`.
//!
//! ## Ring sizing
//!
//! `ring_capacity` is a power of two so the modulo folds into a mask.
//! 64 covers flying-platform's six atlases with plenty of headroom
//! (see RFC Open Questions §6); revisit when a project actually hits
//! the ceiling.

const std = @import("std");
fn sleepNs(ns: u64) void {
    if (builtin.target.os.tag == .windows) {
        const K = struct { extern "kernel32" fn Sleep(ms: u32) callconv(.winapi) void; };
        K.Sleep(@intCast(@min(ns / std.time.ns_per_ms, std.math.maxInt(u32))));
        return;
    }
    var req: std.c.timespec = .{ .sec = @intCast(ns / std.time.ns_per_s), .nsec = @intCast(ns % std.time.ns_per_s) };
    var rem: std.c.timespec = undefined;
    while (true) { const rc = std.c.nanosleep(&req, &rem); if (rc == 0) return; req = rem; }
}
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;

const loader_mod = @import("loader.zig");

const AssetLoaderVTable = loader_mod.AssetLoaderVTable;
const DecodedPayload = loader_mod.DecodedPayload;

/// Default capacity for the request and result rings. Power of two so
/// `index & (cap - 1)` replaces the modulo. Keep in sync with the RFC.
pub const ring_capacity: u32 = 64;

/// Snapshot handed to the worker thread. Every field is borrowed —
/// `entry_name`, `file_type` and `bytes` all live for the program's
/// entire lifetime (see the `@embedFile` invariant on the catalog),
/// so the worker can read them without touching the catalog.
///
/// `params` is a loader-specific input that some decoders need
/// alongside the raw bytes (e.g. fonts need pixel height + glyph
/// ranges to bake an atlas — see RFC-FONT-LOADER §7). Type-erased so
/// `WorkRequest` itself stays loader-agnostic; the concrete loader
/// casts to its own params struct. Lifetime matches `bytes`: the
/// catalog stores the params alongside the entry and the pointer
/// stays valid until the entry is removed. `null` for loaders that
/// don't need parameters (image, audio).
pub const WorkRequest = struct {
    entry_name: []const u8,
    vtable: *const AssetLoaderVTable,
    file_type: [:0]const u8,
    bytes: []const u8,
    params: ?*const anyopaque = null,
};

/// Worker → main message. Either `decoded` is set (success) or
/// `err` is set (failure); `pump()` discriminates and routes to
/// `loader.upload` / `loader.drop` accordingly. Drained in #442.
///
/// `vtable` is carried through from the originating `WorkRequest` so
/// consumers (`deinit` drain, future `pump()`) can drop or upload the
/// payload without a hashmap lookup — and still do the right thing
/// even if the entry was removed between enqueue and dequeue.
pub const WorkResult = struct {
    entry_name: []const u8,
    vtable: *const AssetLoaderVTable,
    decoded: ?DecodedPayload,
    err: ?anyerror,
};

// ---------------------------------------------------------------------
// SpscRing
// ---------------------------------------------------------------------

/// Bounded lock-free single-producer / single-consumer ring buffer.
///
/// - Exactly one thread may call `tryEnqueue`.
/// - Exactly one thread may call `tryDequeue`.
/// - `capacity` must be a power of two.
///
/// Memory ordering:
///
/// - The producer reads its own `head` with `monotonic` (it wrote it),
///   reads the consumer's `tail` with `acquire` (to observe freed
///   slots), writes the payload, then publishes the new head with
///   `release`.
/// - The consumer mirrors: `monotonic` for its own `tail`, `acquire`
///   for the producer's `head` (to observe the published payload),
///   then a `release` store when it advances `tail`.
pub fn SpscRing(comptime T: type, comptime capacity: u32) type {
    comptime {
        if (capacity == 0 or (capacity & (capacity - 1)) != 0) {
            @compileError("SpscRing capacity must be a power of two");
        }
    }

    return struct {
        const Self = @This();
        const mask: u32 = capacity - 1;
        // Align head and tail to separate cache lines so the producer
        // (writing head) and consumer (writing tail) don't ping-pong a
        // shared cache line on every publish/consume — classic SPSC
        // false-sharing mitigation.
        const cache_line: usize = 64;

        head: std.atomic.Value(u32) align(cache_line) = std.atomic.Value(u32).init(0),
        tail: std.atomic.Value(u32) align(cache_line) = std.atomic.Value(u32).init(0),
        buffer: [capacity]T = undefined,

        pub fn init() Self {
            return .{};
        }

        /// Producer side. Returns `error.QueueFull` if no slot is free.
        pub fn tryEnqueue(self: *Self, item: T) error{QueueFull}!void {
            const head = self.head.load(.monotonic);
            const tail = self.tail.load(.acquire);
            if (head -% tail == capacity) return error.QueueFull;
            self.buffer[head & mask] = item;
            self.head.store(head +% 1, .release);
        }

        /// Consumer side. Returns `null` if the ring is empty.
        pub fn tryDequeue(self: *Self) ?T {
            const tail = self.tail.load(.monotonic);
            const head = self.head.load(.acquire);
            if (head == tail) return null;
            const item = self.buffer[tail & mask];
            self.tail.store(tail +% 1, .release);
            return item;
        }

        /// Consumer-side peek. Returns a copy of the next item without
        /// advancing `tail` (the slot stays on the ring). Safe from the
        /// single consumer thread only — it reads the producer's `head`
        /// with `acquire` exactly like `tryDequeue`, but never publishes
        /// a `tail` advance, so the producer cannot reclaim the slot.
        /// Used by `AssetCatalog.pump` to classify a result during GPU
        /// context loss without consuming a GPU-bound upload that must
        /// wait for the surface to come back (epic #386 Phase 4).
        pub fn peek(self: *const Self) ?T {
            const tail = self.tail.load(.monotonic);
            const head = self.head.load(.acquire);
            if (head == tail) return null;
            return self.buffer[tail & mask];
        }

        /// Non-atomic snapshot — only safe from the consumer side or
        /// while both threads are quiesced. Used by `deinit` drain.
        pub fn isEmpty(self: *const Self) bool {
            return self.head.load(.acquire) == self.tail.load(.acquire);
        }

        /// Snapshot used by the `runOnce` single-threaded drain to
        /// decide whether it can safely dequeue another request: if
        /// the result ring is already full, decoding the next work
        /// item would leave nowhere to publish the outcome. Called
        /// from the producer side on the result ring and from the
        /// consumer side on the request ring — both match the
        /// usual SPSC atomic contract (`acquire` on the remote
        /// cursor).
        pub fn isFull(self: *const Self) bool {
            const head = self.head.load(.acquire);
            const tail = self.tail.load(.acquire);
            return head -% tail == capacity;
        }
    };
}

// ---------------------------------------------------------------------
// AssetWorker
// ---------------------------------------------------------------------

pub const RequestRing = SpscRing(WorkRequest, ring_capacity);
pub const ResultRing = SpscRing(WorkResult, ring_capacity);

/// Single background worker. Owns neither ring — the catalog holds
/// both and hands pointers to the worker so the main thread can keep
/// enqueueing requests and draining results without extra plumbing.
pub const AssetWorker = struct {
    allocator: Allocator,
    requests: *RequestRing,
    results: *ResultRing,
    shutdown: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    thread: ?std.Thread = null,

    /// Worker park time when the request ring is empty. Short enough
    /// to keep latency tight on a bursty load, long enough to stay
    /// below `~1%` CPU while idle.
    const idle_park_ns: u64 = 100 * std.time.ns_per_us;

    pub fn init(
        allocator: Allocator,
        requests: *RequestRing,
        results: *ResultRing,
    ) AssetWorker {
        return .{
            .allocator = allocator,
            .requests = requests,
            .results = results,
        };
    }

    /// Spawns the background thread. Must be called exactly once,
    /// after `init`. Catalogs call this from their own `init`.
    ///
    /// On `single_threaded` targets (WASM/emscripten with the default
    /// Zig `-Dsingle-threaded`), `std.Thread.spawn` is a hard compile
    /// error — so this becomes a no-op and the pipeline runs on the
    /// main thread via `runOnce`, driven from `AssetCatalog.acquire`.
    /// See issue #461. The assert stays in front of the early return
    /// so the "exactly once" contract is enforced on every target
    /// rather than quietly relaxed for WASM.
    pub fn start(self: *AssetWorker) !void {
        std.debug.assert(self.thread == null);
        if (builtin.single_threaded) return;
        self.thread = try std.Thread.spawn(.{}, runLoop, .{self});
    }

    /// Signals shutdown and joins the background thread. Idempotent —
    /// safe to call from `deinit` regardless of whether `start`
    /// succeeded. Does NOT drain the result ring; the caller owns
    /// that step so it can invoke `loader.drop` on any in-flight
    /// payload before the allocator goes away.
    pub fn stop(self: *AssetWorker) void {
        self.shutdown.store(true, .release);
        if (self.thread) |t| {
            t.join();
            self.thread = null;
        }
    }

    fn runLoop(self: *AssetWorker) void {
        while (!self.shutdown.load(.acquire)) {
            const request = self.requests.tryDequeue() orelse {
                sleepNs(idle_park_ns);
                continue;
            };
            decodeAndPublish(self, request, .thread);
        }
    }

    /// Drain every pending request on the main thread. Used in
    /// `single_threaded` mode (WASM) where `runLoop` never runs —
    /// `AssetCatalog.acquire` calls this after enqueueing so the
    /// result lands before the next `pump()`. Issue #461.
    ///
    /// Bounded by the request ring — this doesn't loop forever;
    /// it processes exactly what has been enqueued so far.
    ///
    /// Checks result-ring space *before* dequeueing so a full result
    /// ring leaves the request where it is. Dequeueing and then
    /// dropping a decoded payload would permanently strand the
    /// entry: `AssetCatalog.acquire` only enqueues from `.registered`
    /// so the dropped work cannot be re-queued, and `pump()` cannot
    /// advance the state without a published result.
    ///
    /// SAFETY: Must not be called while the background thread is
    /// running. `self.requests` is a single-consumer ring; a
    /// concurrent `runLoop` + `runOnce` would violate the SPSC
    /// invariant. In practice the catalog only calls this under
    /// `builtin.single_threaded`, where `start()` is a no-op.
    pub fn runOnce(self: *AssetWorker) void {
        std.debug.assert(self.thread == null);
        while (!self.results.isFull()) {
            const request = self.requests.tryDequeue() orelse return;
            decodeAndPublish(self, request, .sync);
        }
    }

    /// Decode AT MOST ONE pending request on the calling thread and
    /// publish its result. Returns whether it decoded anything. This is
    /// the budgeted main-thread path (#877): `AssetCatalog.pump` calls it
    /// a bounded number of times per frame, so a scene swap to several
    /// assets spreads its decodes across frames instead of freezing on
    /// all of them at once, which is what `runOnce` inside `acquire` did.
    ///
    /// Same result-ring check as `runOnce`: a full ring leaves the
    /// request queued rather than dequeueing work it cannot publish.
    ///
    /// SAFETY: same as `runOnce`: never while the background thread runs.
    pub fn runOne(self: *AssetWorker) bool {
        std.debug.assert(self.thread == null);
        if (self.results.isFull()) return false;
        const request = self.requests.tryDequeue() orelse return false;
        decodeAndPublish(self, request, .sync);
        return true;
    }

    /// Decode one request, push the result onto the result ring.
    /// Extracted from the old `runLoop` body so `runOnce` (the
    /// single-threaded drain) and the worker thread share the exact
    /// same decode + publish logic.
    ///
    /// `mode` controls the result-ring-full strategy: the thread
    /// path can park and retry; the sync path has no one to park
    /// for and drops the payload with a debug log, leaving the
    /// entry at `.queued` for a later acquire to retry. In practice
    /// the ring is sized to `NUM_WORKERS × ring_capacity` and
    /// `pump()` runs every frame, so the sync drop path is only
    /// reachable if a game holds thousands of outstanding requests
    /// without pumping — a real caller bug, not a valid state.
    fn decodeAndPublish(
        self: *AssetWorker,
        request: WorkRequest,
        comptime mode: enum { thread, sync },
    ) void {
        const result = buildResult(self.allocator, request);

        while (true) {
            if (self.results.tryEnqueue(result)) |_| {
                return;
            } else |_| {
                switch (mode) {
                    .thread => {
                        if (self.shutdown.load(.acquire)) {
                            // Shutdown path: hand the payload back to
                            // the loader's drop hook so the allocator
                            // can reclaim it before the catalog tears
                            // down.
                            if (result.decoded) |payload| {
                                request.vtable.drop(self.allocator, payload);
                            }
                            return;
                        }
                        sleepNs(idle_park_ns);
                    },
                    .sync => {
                        // Defensive fallback. `runOnce` checks
                        // `results.isFull()` before dequeueing, so
                        // this branch is only reachable if some
                        // other code path dequeued a request and
                        // tried to publish while the ring filled up
                        // underneath it — not a valid state today.
                        // Drop the payload so the allocator doesn't
                        // leak. The entry is left at `.queued`; a
                        // warning surfaces the bookkeeping bug
                        // rather than hiding it.
                        if (result.decoded) |payload| {
                            request.vtable.drop(self.allocator, payload);
                        }
                        std.log.warn(
                            "assets: result ring full during sync publish for '{s}' — bookkeeping drift, entry '{s}' stranded at .queued",
                            .{ request.entry_name, request.entry_name },
                        );
                        return;
                    },
                }
            }
        }
    }

    fn buildResult(allocator: Allocator, request: WorkRequest) WorkResult {
        const decoded_or_err = request.vtable.decode(
            request.file_type,
            request.bytes,
            request.params,
            allocator,
        );
        return if (decoded_or_err) |decoded|
            .{ .entry_name = request.entry_name, .vtable = request.vtable, .decoded = decoded, .err = null }
        else |err|
            .{ .entry_name = request.entry_name, .vtable = request.vtable, .decoded = null, .err = err };
    }
};

// ---------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------

const testing = std.testing;

test "SpscRing empty dequeue returns null" {
    var ring = SpscRing(u32, 4).init();
    try testing.expectEqual(@as(?u32, null), ring.tryDequeue());
}

test "SpscRing fills to capacity then returns QueueFull" {
    var ring = SpscRing(u32, 4).init();
    try ring.tryEnqueue(10);
    try ring.tryEnqueue(20);
    try ring.tryEnqueue(30);
    try ring.tryEnqueue(40);
    try testing.expectError(error.QueueFull, ring.tryEnqueue(50));

    try testing.expectEqual(@as(?u32, 10), ring.tryDequeue());
    try ring.tryEnqueue(50); // slot freed
    try testing.expectEqual(@as(?u32, 20), ring.tryDequeue());
    try testing.expectEqual(@as(?u32, 30), ring.tryDequeue());
    try testing.expectEqual(@as(?u32, 40), ring.tryDequeue());
    try testing.expectEqual(@as(?u32, 50), ring.tryDequeue());
    try testing.expectEqual(@as(?u32, null), ring.tryDequeue());
}

test "SpscRing preserves order across producer/consumer threads" {
    if (builtin.single_threaded) return error.SkipZigTest;

    const Ring = SpscRing(u32, 8);
    var ring = Ring.init();

    const total: u32 = 10_000;

    const Producer = struct {
        fn run(r: *Ring, n: u32) void {
            var i: u32 = 0;
            while (i < n) {
                r.tryEnqueue(i) catch {
                    std.Thread.yield() catch {};
                    continue;
                };
                i += 1;
            }
        }
    };

    const producer = try std.Thread.spawn(.{}, Producer.run, .{ &ring, total });

    var expected: u32 = 0;
    while (expected < total) {
        if (ring.tryDequeue()) |value| {
            try testing.expectEqual(expected, value);
            expected += 1;
        } else {
            std.Thread.yield() catch {};
        }
    }
    producer.join();
    try testing.expect(ring.isEmpty());
}

test "AssetWorker decodes a stub request and publishes a result" {
    // The threaded happy-path test. `runOnce` is covered below for
    // single_threaded targets (WASM) where `start()` is a no-op
    // and this test would otherwise hang waiting for a worker
    // thread that never spawns.
    if (builtin.single_threaded) return error.SkipZigTest;

    const image_loader = @import("loaders/image.zig");
    // Leave the image backend unset so the real loader surfaces its
    // "not initialised" error instead of actually decoding bytes.
    image_loader.clearBackend();

    var requests = RequestRing.init();
    var results = ResultRing.init();

    var worker = AssetWorker.init(testing.allocator, &requests, &results);
    try worker.start();
    defer worker.stop();

    try requests.tryEnqueue(.{
        .entry_name = "stub",
        .vtable = &image_loader.vtable,
        .file_type = "png",
        .bytes = "not-really-png",
    });

    // Spin up to 200ms waiting for the worker to publish.
    const deadline_ns: u64 = 200 * std.time.ns_per_ms;
    var waited_ns: u64 = 0;
    const step_ns: u64 = 1 * std.time.ns_per_ms;
    const result = while (waited_ns < deadline_ns) {
        if (results.tryDequeue()) |r| break r;
        sleepNs(step_ns);
        waited_ns += step_ns;
    } else {
        return error.WorkerDidNotRespond;
    };

    try testing.expectEqualStrings("stub", result.entry_name);
    try testing.expectEqual(@as(?DecodedPayload, null), result.decoded);
    try testing.expectEqual(@as(?anyerror, error.ImageBackendNotInitialized), result.err);
}

test "AssetWorker.runOnce drains a request synchronously (single-threaded path, #461)" {
    const image_loader = @import("loaders/image.zig");
    image_loader.clearBackend();

    var requests = RequestRing.init();
    var results = ResultRing.init();

    var worker = AssetWorker.init(testing.allocator, &requests, &results);
    // Intentionally do NOT call worker.start() — `runOnce` is the
    // path WASM / emscripten take because `start()` is a no-op
    // under single_threaded.

    try requests.tryEnqueue(.{
        .entry_name = "stub",
        .vtable = &image_loader.vtable,
        .file_type = "png",
        .bytes = "not-really-png",
    });

    worker.runOnce();

    const result = results.tryDequeue() orelse return error.ResultNotPublished;
    try testing.expectEqualStrings("stub", result.entry_name);
    try testing.expectEqual(@as(?DecodedPayload, null), result.decoded);
    try testing.expectEqual(@as(?anyerror, error.ImageBackendNotInitialized), result.err);

    // Ring should now be empty — `runOnce` drains exhaustively.
    try testing.expect(requests.isEmpty());
}

test "AssetWorker shuts down cleanly with a request still in flight" {
    var requests = RequestRing.init();
    var results = ResultRing.init();

    var worker = AssetWorker.init(testing.allocator, &requests, &results);
    try worker.start();

    const image_loader = @import("loaders/image.zig");
    // Drop a pending request in and immediately stop without draining.
    try requests.tryEnqueue(.{
        .entry_name = "pending",
        .vtable = &image_loader.vtable,
        .file_type = "png",
        .bytes = "",
    });

    worker.stop(); // must not deadlock, must not leak
    // The result may or may not have landed depending on scheduling;
    // either way we should be able to drain what's there without
    // tripping the testing allocator.
    while (results.tryDequeue()) |_| {}
}
