const std = @import("std");
const Allocator = std.mem.Allocator;
const http = @import("http.zig");

pub const Tokens = struct {
    access: []u8,
    refresh: []u8,
    expires_in_s: i64,

    pub fn deinit(self: Tokens, gpa: Allocator) void {
        gpa.free(self.access);
        gpa.free(self.refresh);
    }
};

pub const Error = error{ AuthRejected, RequestFailed, BadResponse };

pub const Endpoints = struct {
    datanest: []const u8,
    keycloak: []const u8,
    client_id: []const u8,
};

pub fn formEncode(gpa: Allocator, pairs: []const [2][]const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (pairs, 0..) |p, i| {
        if (i > 0) try out.append(gpa, '&');
        for (p, 0..) |part, k| {
            if (k == 1) try out.append(gpa, '=');
            for (part) |ch| {
                if (std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_' or ch == '.' or ch == '~') {
                    try out.append(gpa, ch);
                } else {
                    try out.print(gpa, "%{X:0>2}", .{ch});
                }
            }
        }
    }
    return out.toOwnedSlice(gpa);
}

pub const Client = struct {
    gpa: Allocator,
    http: *http.Client,
    ep: Endpoints,

    pub fn requestCode(self: *Client, email: []const u8) !void {
        const url = try std.fmt.allocPrint(self.gpa, "{s}/auth/otp/request", .{self.ep.datanest});
        defer self.gpa.free(url);
        var aw: std.Io.Writer.Allocating = .init(self.gpa);
        defer aw.deinit();
        try aw.writer.print("{f}", .{std.json.fmt(.{ .email = email }, .{})});
        var r = try self.http.send(.{
            .method = .POST,
            .url = url,
            .body = .{ .content_type = "application/json", .bytes = aw.written() },
        });
        defer r.deinit();
        if (!r.ok()) return error.RequestFailed;
    }

    pub fn exchangeCode(self: *Client, email: []const u8, code: []const u8) !Tokens {
        return self.token(&.{
            .{ "grant_type", "password" },
            .{ "username", email },
            .{ "otp", code },
            .{ "scope", "openid email profile" },
        });
    }

    pub fn refresh(self: *Client, refresh_token: []const u8) !Tokens {
        return self.token(&.{
            .{ "grant_type", "refresh_token" },
            .{ "refresh_token", refresh_token },
        });
    }

    pub fn logout(self: *Client, refresh_token: []const u8) !void {
        const url = try std.fmt.allocPrint(self.gpa, "{s}/logout", .{self.ep.keycloak});
        defer self.gpa.free(url);
        const form = try formEncode(self.gpa, &.{
            .{ "client_id", self.ep.client_id },
            .{ "refresh_token", refresh_token },
        });
        defer self.gpa.free(form);
        var r = try self.http.send(.{
            .method = .POST,
            .url = url,
            .body = .{ .content_type = "application/x-www-form-urlencoded", .bytes = form },
        });
        defer r.deinit();
        if (!r.ok()) return error.RequestFailed;
    }

    pub fn ensureAccount(self: *Client, access: []const u8) !void {
        const url = try std.fmt.allocPrint(self.gpa, "{s}/public/brands?page=1&size=1", .{self.ep.datanest});
        defer self.gpa.free(url);
        const auth = try std.fmt.allocPrint(self.gpa, "Bearer {s}", .{access});
        defer self.gpa.free(auth);
        var r = try self.http.send(.{ .url = url, .headers = &.{.{ .name = "Authorization", .value = auth }} });
        defer r.deinit();
        if (!r.ok()) return error.RequestFailed;
    }

    fn token(self: *Client, form: []const [2][]const u8) !Tokens {
        const url = try std.fmt.allocPrint(self.gpa, "{s}/token", .{self.ep.keycloak});
        defer self.gpa.free(url);
        var pairs: std.ArrayList([2][]const u8) = .empty;
        defer pairs.deinit(self.gpa);
        try pairs.append(self.gpa, .{ "client_id", self.ep.client_id });
        try pairs.appendSlice(self.gpa, form);
        const body = try formEncode(self.gpa, pairs.items);
        defer self.gpa.free(body);
        var r = try self.http.send(.{
            .method = .POST,
            .url = url,
            .body = .{ .content_type = "application/x-www-form-urlencoded", .bytes = body },
        });
        defer r.deinit();
        if (r.status == 400 or r.status == 401) return error.AuthRejected;
        if (!r.ok()) return error.RequestFailed;
        return parseTokens(self.gpa, r.body);
    }
};

pub fn parseTokens(gpa: Allocator, body: []const u8) !Tokens {
    const T = struct { access_token: []const u8, refresh_token: []const u8, expires_in: f64 };
    var parsed = std.json.parseFromSlice(T, gpa, body, .{ .ignore_unknown_fields = true }) catch return error.BadResponse;
    defer parsed.deinit();
    const access = try gpa.dupe(u8, parsed.value.access_token);
    errdefer gpa.free(access);
    const refresh_token = try gpa.dupe(u8, parsed.value.refresh_token);
    return .{ .access = access, .refresh = refresh_token, .expires_in_s = @intFromFloat(parsed.value.expires_in) };
}

test "form encoding" {
    const gpa = std.testing.allocator;
    const s = try formEncode(gpa, &.{ .{ "a", "x y" }, .{ "b", "q&=+é" } });
    defer gpa.free(s);
    try std.testing.expectEqualStrings("a=x%20y&b=q%26%3D%2B%C3%A9", s);
}

test "token response parsing" {
    const gpa = std.testing.allocator;
    const t = try parseTokens(gpa, "{\"access_token\":\"A\",\"refresh_token\":\"R\",\"expires_in\":300,\"x\":1}");
    defer t.deinit(gpa);
    try std.testing.expectEqualStrings("A", t.access);
    try std.testing.expectEqual(@as(i64, 300), t.expires_in_s);
    try std.testing.expectError(error.BadResponse, parseTokens(gpa, "{}"));
}
