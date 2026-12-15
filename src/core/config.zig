const std = @import("std");
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;

pub const default_datanest = "https://mixpla.io/datanest";
pub const default_jesoos = "https://mixpla.online/jesoos";
pub const default_keycloak = "https://auth.semantyca.com/realms/mixpla/protocol/openid-connect";
pub const default_client_id = "mixdeck_otp";
pub const default_user_agent = "Plastiq/1.0.0";
pub const default_mix_chance: f64 = 0.7;
pub const default_cloud_cache_limit: u64 = 1 << 30;
pub const default_pcm_cache_limit: u64 = 4 << 30;

pub const keys = [_][]const u8{
    "datanest_base",
    "jesoos_base",
    "keycloak_base",
    "auth_client_id",
    "user_agent",
    "mix_chance",
    "cloud_cache_limit",
    "pcm_cache_limit",
};

pub const Config = struct {
    datanest_base: []const u8 = default_datanest,
    jesoos_base: []const u8 = default_jesoos,
    keycloak_base: []const u8 = default_keycloak,
    auth_client_id: []const u8 = default_client_id,
    user_agent: []const u8 = default_user_agent,
    mix_chance: f64 = default_mix_chance,
    cloud_cache_limit: u64 = default_cloud_cache_limit,
    pcm_cache_limit: u64 = default_pcm_cache_limit,
};

pub const SetError = error{ UnknownKey, InvalidValue };

pub const Loaded = struct {
    arena: std.heap.ArenaAllocator,
    file: Config,
    effective: Config,

    pub fn deinit(self: *Loaded) void {
        self.arena.deinit();
    }
};

const FileConfig = struct {
    datanest_base: ?[]const u8 = null,
    jesoos_base: ?[]const u8 = null,
    keycloak_base: ?[]const u8 = null,
    auth_client_id: ?[]const u8 = null,
    user_agent: ?[]const u8 = null,
    mix_chance: ?f64 = null,
    cloud_cache_limit: ?u64 = null,
    pcm_cache_limit: ?u64 = null,
};

pub fn parseFile(arena: Allocator, bytes: []const u8) !Config {
    const parsed = try std.json.parseFromSliceLeaky(FileConfig, arena, bytes, .{ .ignore_unknown_fields = true });
    var c = Config{};
    if (parsed.datanest_base) |v| c.datanest_base = v;
    if (parsed.jesoos_base) |v| c.jesoos_base = v;
    if (parsed.keycloak_base) |v| c.keycloak_base = v;
    if (parsed.auth_client_id) |v| c.auth_client_id = v;
    if (parsed.user_agent) |v| c.user_agent = v;
    if (parsed.mix_chance) |v| c.mix_chance = v;
    if (parsed.cloud_cache_limit) |v| c.cloud_cache_limit = v;
    if (parsed.pcm_cache_limit) |v| c.pcm_cache_limit = v;
    try validate(c);
    return c;
}

fn validate(c: Config) SetError!void {
    if (!(c.mix_chance >= 0 and c.mix_chance <= 1)) return error.InvalidValue;
}

pub fn applyEnv(c: *Config, env: *const Environ.Map) void {
    if (env.get("PLASTIQ_DATANEST")) |v| if (v.len > 0) {
        c.datanest_base = v;
    };
    if (env.get("PLASTIQ_JESOOS")) |v| if (v.len > 0) {
        c.jesoos_base = v;
    };
    if (env.get("PLASTIQ_KEYCLOAK")) |v| if (v.len > 0) {
        c.keycloak_base = v;
    };
}

pub fn load(gpa: Allocator, io: std.Io, path: []const u8, env: *const Environ.Map) !Loaded {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    var file = Config{};
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1 << 20)) catch |e| switch (e) {
        error.FileNotFound => null,
        else => return e,
    };
    if (bytes) |b| file = try parseFile(a, b);
    var eff = file;
    applyEnv(&eff, env);
    return .{ .arena = arena, .file = file, .effective = eff };
}

pub fn set(a: Allocator, c: *Config, key: []const u8, value: []const u8) (SetError || Allocator.Error)!void {
    if (std.mem.eql(u8, key, "datanest_base")) {
        c.datanest_base = try a.dupe(u8, value);
    } else if (std.mem.eql(u8, key, "jesoos_base")) {
        c.jesoos_base = try a.dupe(u8, value);
    } else if (std.mem.eql(u8, key, "keycloak_base")) {
        c.keycloak_base = try a.dupe(u8, value);
    } else if (std.mem.eql(u8, key, "auth_client_id")) {
        c.auth_client_id = try a.dupe(u8, value);
    } else if (std.mem.eql(u8, key, "user_agent")) {
        c.user_agent = try a.dupe(u8, value);
    } else if (std.mem.eql(u8, key, "mix_chance")) {
        c.mix_chance = std.fmt.parseFloat(f64, value) catch return error.InvalidValue;
        try validate(c.*);
    } else if (std.mem.eql(u8, key, "cloud_cache_limit")) {
        c.cloud_cache_limit = std.fmt.parseInt(u64, value, 10) catch return error.InvalidValue;
    } else if (std.mem.eql(u8, key, "pcm_cache_limit")) {
        c.pcm_cache_limit = std.fmt.parseInt(u64, value, 10) catch return error.InvalidValue;
    } else return error.UnknownKey;
}

pub fn write(c: Config, w: *std.Io.Writer) !void {
    try w.print("{f}\n", .{std.json.fmt(c, .{ .whitespace = .indent_2 })});
}

pub fn save(gpa: Allocator, io: std.Io, dir: []const u8, path: []const u8, c: Config) !void {
    try std.Io.Dir.cwd().createDirPath(io, dir);
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try write(c, &aw.writer);
    const tmp = try std.fmt.allocPrint(gpa, "{s}.part", .{path});
    defer gpa.free(tmp);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = tmp, .data = aw.written() });
    try std.Io.Dir.rename(.cwd(), tmp, .cwd(), path, io);
}

test "defaults" {
    const c = Config{};
    try std.testing.expectEqualStrings("https://mixpla.io/datanest", c.datanest_base);
    try std.testing.expectEqual(@as(f64, 0.7), c.mix_chance);
    try std.testing.expectEqual(@as(u64, 1 << 30), c.cloud_cache_limit);
}

test "file overrides defaults, env overrides file" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var c = try parseFile(arena.allocator(), "{\"datanest_base\":\"http://f\",\"mix_chance\":0.5,\"x\":1}");
    try std.testing.expectEqualStrings("http://f", c.datanest_base);
    try std.testing.expectEqual(@as(f64, 0.5), c.mix_chance);
    var env = Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("PLASTIQ_DATANEST", "http://e");
    applyEnv(&c, &env);
    try std.testing.expectEqualStrings("http://e", c.datanest_base);
    try std.testing.expectEqualStrings(default_keycloak, c.keycloak_base);
}

test "set validates" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var c = Config{};
    try set(arena.allocator(), &c, "mix_chance", "0.25");
    try std.testing.expectEqual(@as(f64, 0.25), c.mix_chance);
    try std.testing.expectError(error.InvalidValue, set(arena.allocator(), &c, "mix_chance", "2"));
    try std.testing.expectError(error.UnknownKey, set(arena.allocator(), &c, "nope", "1"));
    try set(arena.allocator(), &c, "cloud_cache_limit", "123");
    try std.testing.expectEqual(@as(u64, 123), c.cloud_cache_limit);
}
