//! The private chat with the DJ of the user's running party.
const std = @import("std");
const Allocator = std.mem.Allocator;
const json = std.json;

pub const Who = enum { user, dj, system, problem };

pub const Message = struct {
    id: []u8,
    who: Who,
    text: []u8,
};

/// The messages so far, built from the server's events.
pub const Log = struct {
    gpa: Allocator,
    messages: std.ArrayList(Message) = .empty,
    /// What the DJ is busy with, when anything.
    busy: ?[]u8 = null,
    /// The id of the reply that is arriving in pieces.
    streaming: ?[]u8 = null,
    /// That reply was interrupted: more pieces start a new one, but the
    /// finished message still replaces it.
    interrupted: bool = false,
    /// The server has no running party any more.
    no_party: bool = false,

    pub fn deinit(self: *Log) void {
        self.clear();
        self.messages.deinit(self.gpa);
        self.setBusy(null) catch {};
        self.endStream();
    }

    fn clear(self: *Log) void {
        for (self.messages.items) |m| {
            self.gpa.free(m.id);
            self.gpa.free(m.text);
        }
        self.messages.clearRetainingCapacity();
    }

    fn setBusy(self: *Log, text: ?[]const u8) !void {
        const new = if (text) |t| try self.gpa.dupe(u8, t) else null;
        if (self.busy) |b| self.gpa.free(b);
        self.busy = new;
    }

    fn endStream(self: *Log) void {
        if (self.streaming) |s| self.gpa.free(s);
        self.streaming = null;
        self.interrupted = false;
    }

    fn find(self: *Log, id: []const u8) ?usize {
        for (self.messages.items, 0..) |m, i| if (std.mem.eql(u8, m.id, id)) return i;
        return null;
    }

    fn append(self: *Log, id: []const u8, who: Who, text: []const u8) !void {
        const i = try self.gpa.dupe(u8, id);
        errdefer self.gpa.free(i);
        const t = try self.gpa.dupe(u8, text);
        errdefer self.gpa.free(t);
        try self.messages.append(self.gpa, .{ .id = i, .who = who, .text = t });
    }

    const Data = struct {
        id: []const u8 = "",
        type: []const u8 = "USER",
        content: []const u8 = "",

        fn who(self: Data) Who {
            if (std.ascii.eqlIgnoreCase(self.type, "BOT")) return .dj;
            if (std.ascii.eqlIgnoreCase(self.type, "SYSTEM")) return .system;
            if (std.ascii.eqlIgnoreCase(self.type, "ERROR")) return .problem;
            return .user;
        }
    };

    const Event = struct {
        type: []const u8 = "",
        data: ?Data = null,
        messages: []const struct { data: ?Data = null } = &.{},
        id: []const u8 = "",
        content: ?[]const u8 = null,
        message: ?[]const u8 = null,
        @"error": ?[]const u8 = null,
        status: ?[]const u8 = null,
    };

    /// Takes one server event; anything else is ignored.
    pub fn apply(self: *Log, text: []const u8) !void {
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const e = json.parseFromSliceLeaky(Event, arena.allocator(), text, .{ .ignore_unknown_fields = true }) catch return;
        const eql = std.mem.eql;
        if (eql(u8, e.type, "history")) {
            self.clear();
            self.endStream();
            for (e.messages) |m| {
                if (m.data) |d| try self.append(d.id, d.who(), d.content);
            }
        } else if (eql(u8, e.type, "message")) {
            const d = e.data orelse return;
            try self.setBusy(null);
            // The finished reply replaces the one that arrived in pieces.
            if (self.streaming) |s| {
                if (d.who() == .dj) {
                    if (self.find(s)) |i| {
                        const m = self.messages.orderedRemove(i);
                        self.gpa.free(m.id);
                        self.gpa.free(m.text);
                    }
                    self.endStream();
                }
            }
            try self.append(d.id, d.who(), d.content);
        } else if (eql(u8, e.type, "CHUNK")) {
            const piece = e.content orelse "";
            if (self.interrupted) self.endStream();
            if (self.streaming) |s| {
                if (self.find(s)) |i| {
                    const old = self.messages.items[i].text;
                    self.messages.items[i].text = try std.mem.concat(self.gpa, u8, &.{ old, piece });
                    self.gpa.free(old);
                    return;
                }
                self.endStream();
            }
            self.streaming = try self.gpa.dupe(u8, e.id);
            try self.append(e.id, .dj, piece);
        } else if (eql(u8, e.type, "PROCESSING")) {
            self.interrupted = self.streaming != null;
            try self.setBusy(e.status orelse "Processing...");
        } else if (eql(u8, e.type, "ERROR")) {
            self.interrupted = self.streaming != null;
            try self.setBusy(null);
            const why = e.content orelse e.message orelse e.@"error" orelse text;
            if (eql(u8, why, "No running party")) self.no_party = true;
            try self.append("", .problem, why);
        }
    }
};

pub fn historyRequest() []const u8 {
    return "{\"action\":\"getHistory\",\"limit\":50}";
}

pub fn sendRequest(gpa: Allocator, content: []const u8) ![]u8 {
    return std.fmt.allocPrint(gpa, "{f}", .{json.fmt(.{ .action = "sendMessage", .content = content }, .{})});
}

test "history, streamed reply, errors" {
    const gpa = std.testing.allocator;
    var log = Log{ .gpa = gpa };
    defer log.deinit();
    try log.apply("{\"type\":\"history\",\"messages\":[{\"data\":{\"id\":\"1\",\"type\":\"USER\",\"content\":\"hi\"}},{\"data\":{\"id\":\"2\",\"type\":\"BOT\",\"content\":\"hello\"}}]}");
    try std.testing.expectEqual(@as(usize, 2), log.messages.items.len);
    try std.testing.expect(log.messages.items[1].who == .dj);
    try log.apply("{\"type\":\"PROCESSING\",\"status\":\"Thinking\"}");
    try std.testing.expectEqualStrings("Thinking", log.busy.?);
    try log.apply("{\"type\":\"CHUNK\",\"id\":\"c\",\"content\":\"Next: \"}");
    try log.apply("{\"type\":\"CHUNK\",\"id\":\"c\",\"content\":\"disco\"}");
    try std.testing.expectEqualStrings("Next: disco", log.messages.items[2].text);
    try log.apply("{\"type\":\"message\",\"data\":{\"id\":\"3\",\"type\":\"BOT\",\"content\":\"Next: disco.\"}}");
    try std.testing.expectEqual(@as(usize, 3), log.messages.items.len);
    try std.testing.expectEqualStrings("Next: disco.", log.messages.items[2].text);
    try std.testing.expect(log.busy == null);
    try log.apply("{\"type\":\"CHUNK\",\"id\":\"d\",\"content\":\"Done\"}");
    try log.apply("{\"type\":\"PROCESSING\",\"status\":\"Thinking\"}");
    try log.apply("{\"type\":\"message\",\"data\":{\"id\":\"4\",\"type\":\"BOT\",\"content\":\"Done.\"}}");
    try std.testing.expectEqual(@as(usize, 4), log.messages.items.len);
    try log.apply("not json");
    try log.apply("{\"type\":\"ERROR\",\"content\":\"No running party\"}");
    try std.testing.expect(log.no_party);
    const req = try sendRequest(gpa, "skip \"this\"");
    defer gpa.free(req);
    try std.testing.expectEqualStrings("{\"action\":\"sendMessage\",\"content\":\"skip \\\"this\\\"\"}", req);
}
