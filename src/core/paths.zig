const std = @import("std");
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;

pub const Dirs = struct {
    config: []const u8,
    cache: []const u8,
    state: []const u8,

    pub fn deinit(self: Dirs, gpa: Allocator) void {
        gpa.free(self.config);
        gpa.free(self.cache);
        gpa.free(self.state);
    }

    pub fn resolve(gpa: Allocator, env: *const Environ.Map, os: std.Target.Os.Tag) !Dirs {
        return switch (os) {
            .windows => try windows(gpa, env),
            .macos => try macos(gpa, env),
            else => try xdg(gpa, env),
        };
    }

    pub fn configFile(self: Dirs, gpa: Allocator) ![]u8 {
        return std.fs.path.join(gpa, &.{ self.config, "config.json" });
    }

    pub fn sessionFile(self: Dirs, gpa: Allocator) ![]u8 {
        return std.fs.path.join(gpa, &.{ self.config, "session.json" });
    }
};

fn nonEmpty(env: *const Environ.Map, key: []const u8) ?[]const u8 {
    const v = env.get(key) orelse return null;
    return if (v.len == 0) null else v;
}

fn xdg(gpa: Allocator, env: *const Environ.Map) !Dirs {
    const cfg = try xdgDir(gpa, env, "XDG_CONFIG_HOME", ".config");
    errdefer gpa.free(cfg);
    const cache = try xdgDir(gpa, env, "XDG_CACHE_HOME", ".cache");
    errdefer gpa.free(cache);
    const state = try xdgDir(gpa, env, "XDG_STATE_HOME", ".local/state");
    return .{ .config = cfg, .cache = cache, .state = state };
}

fn xdgDir(gpa: Allocator, env: *const Environ.Map, key: []const u8, fallback: []const u8) ![]u8 {
    if (nonEmpty(env, key)) |base| return std.fs.path.join(gpa, &.{ base, "plastiq" });
    const home = nonEmpty(env, "HOME") orelse return error.NoHomeDir;
    return std.fs.path.join(gpa, &.{ home, fallback, "plastiq" });
}

fn macos(gpa: Allocator, env: *const Environ.Map) !Dirs {
    const home = nonEmpty(env, "HOME") orelse return error.NoHomeDir;
    const cfg = try std.fs.path.join(gpa, &.{ home, "Library/Application Support/plastiq" });
    errdefer gpa.free(cfg);
    const cache = try std.fs.path.join(gpa, &.{ home, "Library/Caches/plastiq" });
    errdefer gpa.free(cache);
    const state = try gpa.dupe(u8, cfg);
    return .{ .config = cfg, .cache = cache, .state = state };
}

fn windows(gpa: Allocator, env: *const Environ.Map) !Dirs {
    const appdata = nonEmpty(env, "APPDATA") orelse return error.NoHomeDir;
    const local = nonEmpty(env, "LOCALAPPDATA") orelse return error.NoHomeDir;
    const cfg = try std.fs.path.join(gpa, &.{ appdata, "plastiq" });
    errdefer gpa.free(cfg);
    const cache = try std.fs.path.join(gpa, &.{ local, "plastiq", "cache" });
    errdefer gpa.free(cache);
    const state = try std.fs.path.join(gpa, &.{ local, "plastiq", "state" });
    return .{ .config = cfg, .cache = cache, .state = state };
}

test "linux dirs honour XDG" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var env = Environ.Map.init(gpa);
    defer env.deinit();
    try env.put("HOME", "/home/u");
    try env.put("XDG_CONFIG_HOME", "/x/cfg");
    const d = try Dirs.resolve(gpa, &env, .linux);
    defer d.deinit(gpa);
    try std.testing.expectEqualStrings("/x/cfg/plastiq", d.config);
    try std.testing.expectEqualStrings("/home/u/.cache/plastiq", d.cache);
    try std.testing.expectEqualStrings("/home/u/.local/state/plastiq", d.state);
}

test "macos dirs" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var env = Environ.Map.init(gpa);
    defer env.deinit();
    try env.put("HOME", "/Users/u");
    const d = try Dirs.resolve(gpa, &env, .macos);
    defer d.deinit(gpa);
    try std.testing.expectEqualStrings("/Users/u/Library/Application Support/plastiq", d.config);
    try std.testing.expectEqualStrings("/Users/u/Library/Caches/plastiq", d.cache);
}

test "windows dirs" {
    const gpa = std.testing.allocator;
    var env = Environ.Map.init(gpa);
    defer env.deinit();
    try env.put("APPDATA", "C:\\A");
    try env.put("LOCALAPPDATA", "C:\\L");
    const d = try Dirs.resolve(gpa, &env, .windows);
    defer d.deinit(gpa);
    try std.testing.expect(std.mem.startsWith(u8, d.config, "C:\\A"));
    try std.testing.expect(std.mem.indexOf(u8, d.cache, "cache") != null);
}
