//! Loopback editor endpoint for preview tests.
const std = @import("std");
const Io = std.Io;
const io = std.testing.io;
const Loopback = @This();

server: Io.net.Server,
connection: ?Io.net.Stream = null,
read_buffer: [4096]u8 = undefined,
read_len: usize = 0,

pub fn init() !Loopback {
    const addr = Io.net.IpAddress{ .ip4 = .loopback(0) };
    return .{ .server = try addr.listen(io, .{ .reuse_address = true }) };
}

pub fn deinit(self: *Loopback) void {
    if (self.connection) |stream| stream.close(io);
    self.server.deinit(io);
}

pub fn hostPort(self: *const Loopback, buf: []u8) ![]const u8 {
    return std.mem.print(buf, "127.0.0.1:{d}", .{self.server.socket.address.getPort()});
}

pub fn accept(self: *Loopback) !void {
    self.connection = try self.server.accept(io);
}

pub fn readLine(self: *Loopback, out: []u8) ![]const u8 {
    while (true) {
        if (std.mem.indexOfScalar(u8, self.read_buffer[0..self.read_len], '\n')) |end| {
            if (end > out.len) return error.LineTooLong;
            @memcpy(out[0..end], self.read_buffer[0..end]);
            self.consume(end + 1);
            return out[0..end];
        }
        if (self.read_len == self.read_buffer.len) return error.LineTooLong;
        try self.fill();
    }
}

pub fn readExact(self: *Loopback, out: []u8) !void {
    var remaining = out;
    while (remaining.len != 0) {
        if (self.read_len == 0) try self.fill();
        const count = @min(remaining.len, self.read_len);
        @memcpy(remaining[0..count], self.read_buffer[0..count]);
        self.consume(count);
        remaining = remaining[count..];
    }
}

pub fn readBinaryFrame(self: *Loopback, out: []u8) !struct { kind: u8, payload: []u8 } {
    var header: [6]u8 = undefined;
    try self.readExact(&header);
    if (header[0] != @import("engine").preview_mode_mod.binary_magic) return error.NotBinaryFrame;
    const len = std.mem.readInt(u32, header[2..6], .little);
    if (len > out.len) return error.PayloadBufferTooSmall;
    try self.readExact(out[0..len]);
    return .{ .kind = header[1], .payload = out[0..len] };
}

pub fn peekByte(self: *Loopback) !u8 {
    if (self.read_len == 0) try self.fill();
    return self.read_buffer[0];
}

pub fn send(self: *Loopback, bytes: []const u8) !void {
    const stream = self.connection orelse return error.NotConnected;
    var writer = stream.writer(io, &.{});
    try writer.interface.writeAll(bytes);
}

pub fn writeJsonLine(self: *Loopback, line: []const u8) !void {
    try self.send(line);
    try self.send("\n");
}

fn fill(self: *Loopback) !void {
    const stream = self.connection orelse return error.NotConnected;
    var buffers = [_][]u8{self.read_buffer[self.read_len..]};
    const count = try stream.read(io, &buffers);
    if (count == 0) return error.EndOfStream;
    self.read_len += count;
}

fn consume(self: *Loopback, count: usize) void {
    std.mem.copyForwards(u8, &self.read_buffer, self.read_buffer[count..self.read_len]);
    self.read_len -= count;
}

pub fn monotonicMs() i64 {
    return Io.Clock.awake.now(io).toMilliseconds();
}

pub fn sleepMs(ms: u64) void {
    io.sleep(.fromMilliseconds(@intCast(ms)), .awake) catch unreachable;
}
