const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const c = @import("c.zig");

pub const max_lines = 300;

pub const MixLog = struct {
    gpa: Allocator,
    io: Io,
    mutex: Io.Mutex = .init,
    lines: std.ArrayList([]u8) = .empty,
    path: ?[]u8 = null,
    fixed_time_s: ?i64 = null,

    pub fn init(gpa: Allocator, io: Io, path: ?[]const u8) !MixLog {
        return .{ .gpa = gpa, .io = io, .path = if (path) |p| try gpa.dupe(u8, p) else null };
    }

    pub fn deinit(self: *MixLog) void {
        for (self.lines.items) |l| self.gpa.free(l);
        self.lines.deinit(self.gpa);
        if (self.path) |p| self.gpa.free(p);
    }

    fn stamp(self: *MixLog, buf: []u8) []const u8 {
        const now_s = self.fixed_time_s orelse Io.Clock.real.now(self.io).toSeconds();
        var h: c_int = 0;
        var m: c_int = 0;
        var s: c_int = 0;
        if (c.pq_local_hms(now_s, &h, &m, &s) != 0) {
            const day = @mod(now_s, 86400);
            h = @intCast(@divTrunc(day, 3600));
            m = @intCast(@divTrunc(@mod(day, 3600), 60));
            s = @intCast(@mod(day, 60));
        }
        return std.fmt.bufPrint(buf, "{d:0>2}:{d:0>2}:{d:0>2}", .{ @as(u32, @intCast(h)), @as(u32, @intCast(m)), @as(u32, @intCast(s)) }) catch "";
    }

    pub fn add(self: *MixLog, comptime fmt: []const u8, args: anytype) void {
        var tbuf: [16]u8 = undefined;
        const ts = self.stamp(&tbuf);
        const line = std.fmt.allocPrint(self.gpa, "{s} " ++ fmt, .{ts} ++ args) catch return;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.lines.append(self.gpa, line) catch {
            self.gpa.free(line);
            return;
        };
        if (self.lines.items.len > max_lines) self.gpa.free(self.lines.orderedRemove(0));
        if (self.path) |p| self.appendToFile(p, line);
    }

    fn appendToFile(self: *MixLog, path: []const u8, line: []const u8) void {
        if (std.fs.path.dirname(path)) |d| Io.Dir.cwd().createDirPath(self.io, d) catch return;
        const f = Io.Dir.cwd().createFile(self.io, path, .{ .truncate = false }) catch return;
        defer f.close(self.io);
        const len = f.length(self.io) catch return;
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(self.gpa);
        buf.appendSlice(self.gpa, line) catch return;
        buf.append(self.gpa, '\n') catch return;
        f.writePositionalAll(self.io, buf.items, len) catch {};
    }

    /// Copies of the last `n` lines; free each and the slice.
    pub fn tail(self: *MixLog, gpa: Allocator, n: usize) ![][]u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const start = self.lines.items.len -| n;
        var out: std.ArrayList([]u8) = .empty;
        errdefer {
            for (out.items) |l| gpa.free(l);
            out.deinit(gpa);
        }
        for (self.lines.items[start..]) |l| try out.append(gpa, try gpa.dupe(u8, l));
        return out.toOwnedSlice(gpa);
    }
};

test "keeps the last 300 lines and appends to the file" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const path = "/tmp/pq-mixlog-test/mix.log";
    defer Io.Dir.cwd().deleteTree(io, "/tmp/pq-mixlog-test") catch {};
    var log = try MixLog.init(gpa, io, path);
    defer log.deinit();
    for (0..305) |i| log.add("line {d}", .{i});
    try std.testing.expectEqual(@as(usize, 300), log.lines.items.len);
    try std.testing.expect(std.mem.endsWith(u8, log.lines.items[0], "line 5"));
    try std.testing.expect(log.lines.items[0][2] == ':' and log.lines.items[0][5] == ':' and log.lines.items[0][8] == ' ');
    const t = try log.tail(gpa, 2);
    defer {
        for (t) |l| gpa.free(l);
        gpa.free(t);
    }
    try std.testing.expect(std.mem.endsWith(u8, t[1], "line 304"));
    const data = try Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(1 << 20));
    defer gpa.free(data);
    try std.testing.expectEqual(@as(usize, 305), std.mem.count(u8, data, "\n"));
}
