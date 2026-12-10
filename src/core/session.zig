const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const auth = @import("auth.zig");

pub const expiry_skew_ms: i64 = 30_000;

pub const Session = struct {
    gpa: Allocator,
    io: Io,
    path: []u8,
    client: *auth.Client,
    refresh_token: ?[]u8 = null,
    username: ?[]u8 = null,
    access: ?[]u8 = null,
    expires_at_ms: i64 = 0,
    now_override_ms: ?i64 = null,
    mutex: Io.Mutex = .init,

    const File = struct { refresh_token: ?[]const u8 = null, username: ?[]const u8 = null };

    pub fn init(gpa: Allocator, io: Io, path: []const u8, client: *auth.Client) !Session {
        var s = Session{ .gpa = gpa, .io = io, .path = try gpa.dupe(u8, path), .client = client };
        errdefer gpa.free(s.path);
        const bytes = Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(1 << 16)) catch |e| switch (e) {
            error.FileNotFound => return s,
            else => return e,
        };
        defer gpa.free(bytes);
        var parsed = std.json.parseFromSlice(File, gpa, bytes, .{ .ignore_unknown_fields = true }) catch return s;
        defer parsed.deinit();
        if (parsed.value.refresh_token) |r| if (r.len > 0) {
            s.refresh_token = try gpa.dupe(u8, r);
            if (parsed.value.username) |u| s.username = try gpa.dupe(u8, u);
        };
        return s;
    }

    pub fn deinit(self: *Session) void {
        self.clearMemory();
        self.gpa.free(self.path);
    }

    fn clearMemory(self: *Session) void {
        if (self.refresh_token) |t| self.gpa.free(t);
        if (self.username) |t| self.gpa.free(t);
        if (self.access) |t| self.gpa.free(t);
        self.refresh_token = null;
        self.username = null;
        self.access = null;
        self.expires_at_ms = 0;
    }

    pub fn signedIn(self: *const Session) bool {
        return if (self.refresh_token) |t| t.len > 0 else false;
    }

    fn now(self: *const Session) i64 {
        return self.now_override_ms orelse Io.Clock.real.now(self.io).toMilliseconds();
    }

    fn persist(self: *Session) !void {
        const dir = std.fs.path.dirname(self.path) orelse ".";
        try Io.Dir.cwd().createDirPath(self.io, dir);
        var aw: Io.Writer.Allocating = .init(self.gpa);
        defer aw.deinit();
        try aw.writer.print("{f}\n", .{std.json.fmt(File{ .refresh_token = self.refresh_token, .username = self.username }, .{ .whitespace = .indent_2 })});
        const tmp = try std.fmt.allocPrint(self.gpa, "{s}.part", .{self.path});
        defer self.gpa.free(tmp);
        const f = try Io.Dir.cwd().createFile(self.io, tmp, .{ .permissions = if (builtin.os.tag == .windows) .default_file else .fromMode(0o600) });
        defer f.close(self.io);
        try f.writeStreamingAll(self.io, aw.written());
        try Io.Dir.rename(.cwd(), tmp, .cwd(), self.path, self.io);
    }

    fn setTokens(self: *Session, tokens: auth.Tokens) void {
        if (self.access) |t| self.gpa.free(t);
        self.access = tokens.access;
        self.expires_at_ms = self.now() + tokens.expires_in_s * 1000;
        if (self.refresh_token) |t| self.gpa.free(t);
        self.refresh_token = tokens.refresh;
    }

    /// Throws error.AuthRejected when the code is wrong or expired.
    pub fn signIn(self: *Session, email: []const u8, code: []const u8) !void {
        const tokens = try self.client.exchangeCode(email, code);
        self.clearMemory();
        self.setTokens(tokens);
        self.client.ensureAccount(self.access.?) catch {};
        self.username = try self.gpa.dupe(u8, email);
        try self.persist();
    }

    pub fn signOut(self: *Session) void {
        const rt = self.refresh_token;
        const copy: ?[]u8 = if (rt) |t| self.gpa.dupe(u8, t) catch null else null;
        defer if (copy) |c| self.gpa.free(c);
        self.clearLocal();
        if (copy) |c| self.client.logout(c) catch {};
    }

    fn clearLocal(self: *Session) void {
        self.clearMemory();
        Io.Dir.cwd().deleteFile(self.io, self.path) catch {};
    }

    /// Thread-safe: a copy of the access token, valid now. Null when signed out.
    pub fn accessTokenOwned(self: *Session, gpa: Allocator) !?[]u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const t = (try self.validToken()) orelse return null;
        return try gpa.dupe(u8, t);
    }

    pub fn tokenFn(ctx: ?*anyopaque, gpa: Allocator) anyerror!?[]u8 {
        const self: *Session = @ptrCast(@alignCast(ctx.?));
        return self.accessTokenOwned(gpa);
    }

    /// An access token that is valid now, renewed when it expires within 30 s.
    /// Null when signed out or the refresh token was rejected.
    pub fn validToken(self: *Session) !?[]const u8 {
        if (!self.signedIn()) return null;
        if (self.access) |a| {
            if (self.now() < self.expires_at_ms - expiry_skew_ms) return a;
        }
        const old = try self.gpa.dupe(u8, self.refresh_token.?);
        defer self.gpa.free(old);
        const tokens = self.client.refresh(old) catch |e| switch (e) {
            error.AuthRejected => {
                self.clearLocal();
                return null;
            },
            else => return e,
        };
        self.setTokens(tokens);
        try self.persist();
        return self.access.?;
    }
};

const ts = @import("test_server.zig");
const http = @import("http.zig");

const Fake = struct {
    refresh_status: u16 = 200,
    token_n: u32 = 0,

    fn handle(ctx: ?*anyopaque, req: *const ts.Req) ts.Reply {
        const self: *Fake = @ptrCast(@alignCast(ctx.?));
        if (std.mem.endsWith(u8, req.target, "/token")) {
            if (std.mem.indexOf(u8, req.body, "grant_type=refresh_token") != null and self.refresh_status != 200) {
                return .{ .status = self.refresh_status, .body = "{}" };
            }
            if (std.mem.indexOf(u8, req.body, "otp=bad") != null) return .{ .status = 401, .body = "{}" };
            self.token_n += 1;
            return .{ .body = if (self.token_n == 1)
                "{\"access_token\":\"A1\",\"refresh_token\":\"R1\",\"expires_in\":300}"
            else
                "{\"access_token\":\"A2\",\"refresh_token\":\"R2\",\"expires_in\":300}" };
        }
        return .{ .body = "{}" };
    }
};

fn testClient(gpa: Allocator, io: Io, srv: *ts.Server, h: **http.Client, c: *auth.Client) !void {
    h.* = try http.Client.init(gpa, io, null, "Plastiq/1.0.0");
    const base = try srv.url(gpa, "");
    c.* = .{ .gpa = gpa, .http = h.*, .ep = .{ .datanest = base, .keycloak = base, .client_id = "mixdeck_otp" } };
}

test "sign in, refresh window and rejected refresh" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var fake = Fake{};
    const srv = try ts.Server.start(gpa, io, Fake.handle, &fake);
    defer srv.stop();
    var h: *http.Client = undefined;
    var ac: auth.Client = undefined;
    try testClient(gpa, io, srv, &h, &ac);
    defer h.deinit();
    defer gpa.free(ac.ep.datanest);
    var rnd: [4]u8 = undefined;
    io.random(&rnd);
    var pbuf: [64]u8 = undefined;
    const path = try std.fmt.bufPrint(&pbuf, "/tmp/pq-session-{x}/session.json", .{rnd});
    defer Io.Dir.cwd().deleteTree(io, std.fs.path.dirname(path).?) catch {};

    var s = try Session.init(gpa, io, path, &ac);
    defer s.deinit();
    try std.testing.expect(!s.signedIn());
    try std.testing.expect((try s.validToken()) == null);
    try std.testing.expectError(error.AuthRejected, s.signIn("a@b.c", "bad"));
    try std.testing.expect(!s.signedIn());

    s.now_override_ms = 1_000_000;
    try s.signIn("a@b.c", "123456");
    try std.testing.expect(s.signedIn());
    try std.testing.expectEqualStrings("A1", (try s.validToken()).?);

    const tokreq = srv.requestAt(srv.requestCount() - 2);
    try std.testing.expect(std.mem.indexOf(u8, tokreq.body, "client_id=mixdeck_otp&grant_type=password&username=a%40b.c&otp=123456&scope=openid%20email%20profile") != null);

    s.now_override_ms = 1_000_000 + 269_000;
    try std.testing.expectEqualStrings("A1", (try s.validToken()).?);
    s.now_override_ms = 1_000_000 + 271_000;
    try std.testing.expectEqualStrings("A2", (try s.validToken()).?);

    var s2 = try Session.init(gpa, io, path, &ac);
    defer s2.deinit();
    try std.testing.expect(s2.signedIn());
    try std.testing.expectEqualStrings("a@b.c", s2.username.?);
    try std.testing.expectEqualStrings("R2", s2.refresh_token.?);

    fake.refresh_status = 400;
    s.now_override_ms = 9_000_000;
    try std.testing.expect((try s.validToken()) == null);
    try std.testing.expect(!s.signedIn());
    try std.testing.expectError(error.FileNotFound, Io.Dir.cwd().statFile(io, path, .{}));
}

test "network failure on refresh keeps the session" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var fake = Fake{ .refresh_status = 503 };
    const srv = try ts.Server.start(gpa, io, Fake.handle, &fake);
    defer srv.stop();
    var h: *http.Client = undefined;
    var ac: auth.Client = undefined;
    try testClient(gpa, io, srv, &h, &ac);
    defer h.deinit();
    defer gpa.free(ac.ep.datanest);
    var s = Session{ .gpa = gpa, .io = io, .path = try gpa.dupe(u8, "/tmp/pq-never/session.json"), .client = &ac };
    defer s.deinit();
    s.refresh_token = try gpa.dupe(u8, "R0");
    try std.testing.expectError(error.RequestFailed, s.validToken());
    try std.testing.expect(s.signedIn());
}

test "sign out clears locally and tells the server" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var fake = Fake{};
    const srv = try ts.Server.start(gpa, io, Fake.handle, &fake);
    defer srv.stop();
    var h: *http.Client = undefined;
    var ac: auth.Client = undefined;
    try testClient(gpa, io, srv, &h, &ac);
    defer h.deinit();
    defer gpa.free(ac.ep.datanest);
    var s = Session{ .gpa = gpa, .io = io, .path = try gpa.dupe(u8, "/tmp/pq-never/session.json"), .client = &ac };
    defer s.deinit();
    s.refresh_token = try gpa.dupe(u8, "R0");
    s.signOut();
    try std.testing.expect(!s.signedIn());
    const last = srv.requestAt(srv.requestCount() - 1);
    try std.testing.expect(std.mem.endsWith(u8, last.target, "/logout"));
    try std.testing.expectEqualStrings("client_id=mixdeck_otp&refresh_token=R0", last.body);
}
