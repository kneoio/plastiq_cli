const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Saved = struct {
    gpa: Allocator,
    io: Io,
    path: []u8,
    arena: std.heap.ArenaAllocator,
    root: std.json.ObjectMap,

    pub fn load(gpa: Allocator, io: Io, state_dir: []const u8) !Saved {
        const path = try std.fs.path.join(gpa, &.{ state_dir, "player.json" });
        errdefer gpa.free(path);
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        var root: std.json.ObjectMap = .empty;
        if (Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(1 << 20))) |bytes| {
            defer gpa.free(bytes);
            if (std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{})) |v| {
                if (v == .object) root = v.object;
            } else |_| {}
        } else |_| {}
        return .{ .gpa = gpa, .io = io, .path = path, .arena = arena, .root = root };
    }

    pub fn deinit(self: *Saved) void {
        self.arena.deinit();
        self.gpa.free(self.path);
    }

    fn section(self: *Saved, name: []const u8) !*std.json.ObjectMap {
        const a = self.arena.allocator();
        const gop = try self.root.getOrPut(a, name);
        if (!gop.found_existing or gop.value_ptr.* != .object) gop.value_ptr.* = .{ .object = .empty };
        return &gop.value_ptr.object;
    }

    fn peek(self: *const Saved, sec: []const u8, key: []const u8) ?std.json.Value {
        const s = self.root.get(sec) orelse return null;
        if (s != .object) return null;
        return s.object.get(key);
    }

    pub fn getBool(self: *const Saved, sec: []const u8, key: []const u8) ?bool {
        const v = self.peek(sec, key) orelse return null;
        return if (v == .bool) v.bool else null;
    }

    pub fn getStr(self: *const Saved, sec: []const u8, key: []const u8) ?[]const u8 {
        const v = self.peek(sec, key) orelse return null;
        return if (v == .string) v.string else null;
    }

    pub fn getNum(self: *const Saved, sec: []const u8, key: []const u8) ?f64 {
        const v = self.peek(sec, key) orelse return null;
        return switch (v) {
            .integer => |i| @floatFromInt(i),
            .float => |f| f,
            else => null,
        };
    }

    fn put(self: *Saved, sec: []const u8, key: []const u8, v: std.json.Value) !void {
        const s = try self.section(sec);
        try s.put(self.arena.allocator(), key, v);
    }

    pub fn setBool(self: *Saved, sec: []const u8, key: []const u8, v: bool) !void {
        try self.put(sec, key, .{ .bool = v });
    }

    pub fn setNum(self: *Saved, sec: []const u8, key: []const u8, v: i64) !void {
        try self.put(sec, key, .{ .integer = v });
    }

    pub fn setFloat(self: *Saved, sec: []const u8, key: []const u8, v: f64) !void {
        try self.put(sec, key, .{ .float = v });
    }

    pub fn setStr(self: *Saved, sec: []const u8, key: []const u8, v: []const u8) !void {
        try self.put(sec, key, .{ .string = try self.arena.allocator().dupe(u8, v) });
    }

    pub fn setInts(self: *Saved, sec: []const u8, key: []const u8, vals: []const i32) !void {
        const a = self.arena.allocator();
        var arr = try std.json.Array.initCapacity(a, vals.len);
        for (vals) |v| arr.appendAssumeCapacity(.{ .integer = v });
        try self.put(sec, key, .{ .array = arr });
    }

    pub fn setStrs(self: *Saved, sec: []const u8, key: []const u8, vals: []const []const u8) !void {
        const a = self.arena.allocator();
        var arr = try std.json.Array.initCapacity(a, vals.len);
        for (vals) |v| arr.appendAssumeCapacity(.{ .string = try a.dupe(u8, v) });
        try self.put(sec, key, .{ .array = arr });
    }

    pub fn strAt(self: *const Saved, sec: []const u8, key: []const u8, idx: usize) ?[]const u8 {
        const v = self.peek(sec, key) orelse return null;
        if (v != .array or idx >= v.array.items.len) return null;
        return switch (v.array.items[idx]) {
            .string => |t| t,
            else => null,
        };
    }

    pub fn len(self: *const Saved, sec: []const u8, key: []const u8) usize {
        const v = self.peek(sec, key) orelse return 0;
        return if (v == .array) v.array.items.len else 0;
    }

    pub fn getInt(self: *const Saved, sec: []const u8, key: []const u8, idx: usize) ?i32 {
        const v = self.peek(sec, key) orelse return null;
        if (v != .array or idx >= v.array.items.len) return null;
        return switch (v.array.items[idx]) {
            .integer => |i| @intCast(std.math.clamp(i, -1000, 1000)),
            else => null,
        };
    }

    pub fn save(self: *Saved) !void {
        try self.root.put(self.arena.allocator(), "version", .{ .integer = 1 });
        const dir = std.fs.path.dirname(self.path) orelse ".";
        try Io.Dir.cwd().createDirPath(self.io, dir);
        var aw: Io.Writer.Allocating = .init(self.gpa);
        defer aw.deinit();
        try aw.writer.print("{f}\n", .{std.json.fmt(std.json.Value{ .object = self.root }, .{ .whitespace = .indent_2 })});
        const tmp = try std.fmt.allocPrint(self.gpa, "{s}.part", .{self.path});
        defer self.gpa.free(tmp);
        const f = try Io.Dir.cwd().createFile(self.io, tmp, .{});
        defer f.close(self.io);
        try f.writeStreamingAll(self.io, aw.written());
        try Io.Dir.rename(.cwd(), tmp, .cwd(), self.path, self.io);
    }
};
