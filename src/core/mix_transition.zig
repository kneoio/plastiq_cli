const std = @import("std");
const Allocator = std.mem.Allocator;
const json = std.json;
const models = @import("models.zig");
const pcm = @import("pcm.zig");

pub const SongInfo = models.SongInfo;

pub const MixTransition = struct {
    a_start_us: i64,
    duration_us: i64,
    c_resume_us: i64,
    clip_path: []const u8,
    strategy: ?[]const u8 = null,
    decided_by: ?[]const u8 = null,
    heard: ?[]const u8 = null,
    without_ai: ?[]const u8 = null,
    reasons: []const []const u8 = &.{},
    info_a: ?SongInfo = null,
    info_c: ?SongInfo = null,

    pub fn byAi(self: MixTransition) bool {
        return if (self.decided_by) |d| std.mem.eql(u8, d, "ai") else false;
    }

    pub fn aStartFrames(self: MixTransition) u64 {
        return pcm.samplesOf(self.a_start_us);
    }

    pub fn durationFrames(self: MixTransition) u64 {
        return pcm.samplesOf(self.duration_us);
    }

    pub fn cResumeFrames(self: MixTransition) u64 {
        return pcm.samplesOf(self.c_resume_us);
    }

    pub fn withInfo(self: MixTransition, a: ?SongInfo, c: ?SongInfo) MixTransition {
        var t = self;
        t.info_a = self.info_a orelse a;
        t.info_c = self.info_c orelse c;
        return t;
    }
};

/// A transition with the memory behind its strings.
pub const Mix = struct {
    arena: std.heap.ArenaAllocator,
    t: MixTransition,

    pub fn deinit(self: *Mix) void {
        const gpa = self.arena.child_allocator;
        self.arena.deinit();
        gpa.destroy(self);
    }
};

fn seconds(v: ?json.Value) !i64 {
    const x = v orelse return error.BadTransition;
    const f: f64 = switch (x) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        else => return error.BadTransition,
    };
    return @intFromFloat(@round(f * 1_000_000.0));
}

fn str(a: Allocator, v: ?json.Value) !?[]const u8 {
    const x = v orelse return null;
    return switch (x) {
        .string => |s| try a.dupe(u8, s),
        else => null,
    };
}

fn strings(a: Allocator, v: ?json.Value) ![]const []const u8 {
    const x = v orelse return &.{};
    const arr = switch (x) {
        .array => |arr| arr,
        else => return &.{},
    };
    var out: std.ArrayList([]const u8) = .empty;
    for (arr.items) |e| if (e == .string) try out.append(a, try a.dupe(u8, e.string));
    return out.toOwnedSlice(a);
}

fn parseAnalysis(a: Allocator, text: ?[]const u8) struct { ?SongInfo, ?SongInfo } {
    const t = text orelse return .{ null, null };
    const root = json.parseFromSliceLeaky(json.Value, a, t, .{}) catch return .{ null, null };
    if (root != .object) return .{ null, null };
    const ia = if (root.object.get("a")) |v| models.songInfoParse(a, v) else null;
    const ic = if (root.object.get("c")) |v| models.songInfoParse(a, v) else null;
    return .{ ia, ic };
}

/// From the `x-mix-transition` header (and `x-mix-analysis`, if sent).
pub fn fromSpectra(gpa: Allocator, header: []const u8, clip_path: []const u8, analysis: ?[]const u8) !*Mix {
    const m = try gpa.create(Mix);
    errdefer gpa.destroy(m);
    m.arena = std.heap.ArenaAllocator.init(gpa);
    errdefer m.arena.deinit();
    const a = m.arena.allocator();
    const root = json.parseFromSliceLeaky(json.Value, a, header, .{}) catch return error.BadTransition;
    if (root != .object) return error.BadTransition;
    const o = root.object;
    const decision: ?json.ObjectMap = if (o.get("decision")) |d| (if (d == .object) d.object else null) else null;
    const infos = parseAnalysis(a, analysis);
    m.t = .{
        .a_start_us = try seconds(o.get("a_start_sec")),
        .duration_us = try seconds(o.get("duration_sec")),
        .c_resume_us = try seconds(o.get("c_resume_sec")),
        .clip_path = try a.dupe(u8, clip_path),
        .strategy = try str(a, o.get("strategy_name")),
        .decided_by = if (decision) |d| try str(a, d.get("by")) else null,
        .heard = if (decision) |d| try str(a, d.get("heard")) else null,
        .without_ai = if (decision) |d| try str(a, d.get("without_ai")) else null,
        .reasons = if (decision) |d| try strings(a, d.get("reasons")) else &.{},
        .info_a = infos[0],
        .info_c = infos[1],
    };
    return m;
}

fn dupeInfo(a: Allocator, i: ?SongInfo) !?SongInfo {
    const v = i orelse return null;
    return .{
        .bpm = v.bpm,
        .key = try a.dupe(u8, v.key),
        .scale = try a.dupe(u8, v.scale),
        .camelot = try a.dupe(u8, v.camelot),
        .genre = try a.dupe(u8, v.genre),
        .style = try a.dupe(u8, v.style),
        .mood = if (v.mood) |m| try a.dupe(u8, m) else null,
    };
}

pub fn dupeInfoInto(a: Allocator, i: SongInfo) !SongInfo {
    return (try dupeInfo(a, i)).?;
}

pub fn derive(gpa: Allocator, t: MixTransition, a_start_us: i64, duration_us: i64, c_resume_us: i64, clip_path: []const u8, info_a: ?SongInfo, info_c: ?SongInfo) !*Mix {
    const m = try gpa.create(Mix);
    errdefer gpa.destroy(m);
    m.arena = std.heap.ArenaAllocator.init(gpa);
    errdefer m.arena.deinit();
    const a = m.arena.allocator();
    var reasons: std.ArrayList([]const u8) = .empty;
    for (t.reasons) |r| try reasons.append(a, try a.dupe(u8, r));
    m.t = .{
        .a_start_us = a_start_us,
        .duration_us = duration_us,
        .c_resume_us = c_resume_us,
        .clip_path = try a.dupe(u8, clip_path),
        .strategy = if (t.strategy) |v| try a.dupe(u8, v) else null,
        .decided_by = if (t.decided_by) |v| try a.dupe(u8, v) else null,
        .heard = if (t.heard) |v| try a.dupe(u8, v) else null,
        .without_ai = if (t.without_ai) |v| try a.dupe(u8, v) else null,
        .reasons = reasons.items,
        .info_a = try dupeInfo(a, t.info_a orelse info_a),
        .info_c = try dupeInfo(a, t.info_c orelse info_c),
    };
    return m;
}

pub fn fromJson(gpa: Allocator, text: []const u8) !*Mix {
    const m = try gpa.create(Mix);
    errdefer gpa.destroy(m);
    m.arena = std.heap.ArenaAllocator.init(gpa);
    errdefer m.arena.deinit();
    const a = m.arena.allocator();
    const root = json.parseFromSliceLeaky(json.Value, a, text, .{}) catch return error.BadTransition;
    if (root != .object) return error.BadTransition;
    const o = root.object;
    const us = struct {
        fn get(v: ?json.Value) !i64 {
            const x = v orelse return error.BadTransition;
            return switch (x) {
                .integer => |i| i,
                else => error.BadTransition,
            };
        }
    }.get;
    m.t = .{
        .a_start_us = try us(o.get("aStartUs")),
        .duration_us = try us(o.get("durationUs")),
        .c_resume_us = try us(o.get("cResumeUs")),
        .clip_path = (try str(a, o.get("clipPath"))) orelse return error.BadTransition,
        .strategy = try str(a, o.get("strategy")),
        .decided_by = try str(a, o.get("decidedBy")),
        .heard = try str(a, o.get("heard")),
        .without_ai = try str(a, o.get("withoutAi")),
        .reasons = try strings(a, o.get("reasons")),
        .info_a = if (o.get("infoA")) |v| models.songInfoParse(a, v) else null,
        .info_c = if (o.get("infoC")) |v| models.songInfoParse(a, v) else null,
    };
    return m;
}

pub fn toJson(t: MixTransition, w: *std.Io.Writer) !void {
    const Wire = struct {
        aStartUs: i64,
        durationUs: i64,
        cResumeUs: i64,
        clipPath: []const u8,
        strategy: ?[]const u8,
        decidedBy: ?[]const u8,
        heard: ?[]const u8,
        withoutAi: ?[]const u8,
        reasons: []const []const u8,
        infoA: ?SongInfo,
        infoC: ?SongInfo,
    };
    try w.print("{f}", .{json.fmt(Wire{
        .aStartUs = t.a_start_us,
        .durationUs = t.duration_us,
        .cResumeUs = t.c_resume_us,
        .clipPath = t.clip_path,
        .strategy = t.strategy,
        .decidedBy = t.decided_by,
        .heard = t.heard,
        .withoutAi = t.without_ai,
        .reasons = t.reasons,
        .infoA = t.info_a,
        .infoC = t.info_c,
    }, .{})});
}

pub fn pairKey(gpa: Allocator, a_id: []const u8, c_id: []const u8) ![]u8 {
    return std.fmt.allocPrint(gpa, "{s}__{s}", .{ a_id, c_id });
}

/// ", strategy: X" for a log line; nothing for none.
pub fn strategyNote(buf: []u8, strategy: ?[]const u8) []const u8 {
    const s = strategy orelse return "";
    return std.fmt.bufPrint(buf, ", strategy: {s}", .{s}) catch "";
}

/// Who chose the strategy and why, for the log; null if the server did not say.
pub fn decisionNote(gpa: Allocator, by: ?[]const u8, heard: ?[]const u8, reasons: []const []const u8, without_ai: ?[]const u8) !?[]u8 {
    const b = by orelse return null;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.print(gpa, "Decided by {s}", .{if (std.mem.eql(u8, b, "ai")) "AI" else "rules"});
    var first = true;
    const sep = struct {
        fn put(o: *std.ArrayList(u8), g: Allocator, f: *bool) !void {
            try o.appendSlice(g, if (f.*) ": " else "; ");
            f.* = false;
        }
    }.put;
    if (heard) |h| {
        try sep(&out, gpa, &first);
        try out.print(gpa, "AI heard {s}", .{h});
    }
    for (reasons) |r| {
        try sep(&out, gpa, &first);
        try out.appendSlice(gpa, r);
    }
    if (without_ai) |w| {
        var covered = false;
        for (reasons) |r| if (std.mem.indexOf(u8, r, w) != null) {
            covered = true;
        };
        if (!covered) {
            try sep(&out, gpa, &first);
            try out.print(gpa, "without AI: {s}", .{w});
        }
    }
    return try out.toOwnedSlice(gpa);
}

const header_text =
    \\{"a_start_sec":180.8,"duration_sec":32.2,"c_resume_sec":24.8,"strategy":"tempo_ramp","strategy_name":"Tempo Ramp",
    \\ "decision":{"by":"ai","without_ai":"Echo Out","heard":"House into Techno: both danceable, they sound alike",
    \\ "reasons":["The beats match, but a blend would clash","AI chose Tempo Ramp"]}}
;

test "the decision is read from the header and kept with the mix" {
    const gpa = std.testing.allocator;
    const m = try fromSpectra(gpa, header_text, "/clip.wav", null);
    defer m.deinit();
    try std.testing.expect(m.t.byAi());
    try std.testing.expectEqual(@as(usize, 2), m.t.reasons.len);
    try std.testing.expectEqual(@as(i64, 180_800_000), m.t.a_start_us);
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try toJson(m.t, &aw.writer);
    const saved = try fromJson(gpa, aw.written());
    defer saved.deinit();
    try std.testing.expectEqualStrings("ai", saved.t.decided_by.?);
    try std.testing.expectEqualStrings(m.t.heard.?, saved.t.heard.?);
    try std.testing.expectEqual(@as(usize, 2), saved.t.reasons.len);
    try std.testing.expectEqualStrings("Echo Out", saved.t.without_ai.?);
    try std.testing.expectEqualStrings("Tempo Ramp", saved.t.strategy.?);
    try std.testing.expectEqual(m.t.c_resume_us, saved.t.c_resume_us);
}

test "a header without a decision still parses" {
    const gpa = std.testing.allocator;
    const m = try fromSpectra(gpa, "{\"a_start_sec\":1,\"duration_sec\":2,\"c_resume_sec\":3}", "/clip.wav", null);
    defer m.deinit();
    try std.testing.expect(m.t.decided_by == null);
    try std.testing.expectEqual(@as(usize, 0), m.t.reasons.len);
    try std.testing.expect((try decisionNote(gpa, m.t.decided_by, m.t.heard, m.t.reasons, null)) == null);
    try std.testing.expectError(error.BadTransition, fromSpectra(gpa, "{}", "x", null));
}

test "the log tells who decided and why" {
    const gpa = std.testing.allocator;
    const a = (try decisionNote(gpa, "ai", "House into Techno", &.{"AI chose Tempo Ramp"}, null)).?;
    defer gpa.free(a);
    try std.testing.expectEqualStrings("Decided by AI: AI heard House into Techno; AI chose Tempo Ramp", a);
    const b = (try decisionNote(gpa, "rules", null, &.{}, null)).?;
    defer gpa.free(b);
    try std.testing.expectEqualStrings("Decided by rules", b);
    const c = (try decisionNote(gpa, "ai", null, &.{"AI chose Tape Stop"}, "Echo Out")).?;
    defer gpa.free(c);
    try std.testing.expectEqualStrings("Decided by AI: AI chose Tape Stop; without AI: Echo Out", c);
}

test "the strategy is kept with the mix and the analysis headers are read" {
    const gpa = std.testing.allocator;
    const m = try fromSpectra(gpa, "{\"a_start_sec\":1,\"duration_sec\":2,\"c_resume_sec\":3,\"strategy\":\"filter_sweep\",\"strategy_name\":\"Filter Sweep\"}", "clip", "{\"a\":{\"bpm\":120,\"key\":\"A\",\"scale\":\"minor\",\"camelot\":\"8A\",\"genre\":\"Electronic\",\"style\":\"House\"},\"c\":5}");
    defer m.deinit();
    try std.testing.expectEqualStrings("Filter Sweep", m.t.strategy.?);
    try std.testing.expect(m.t.info_a != null);
    try std.testing.expect(m.t.info_c == null);
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings(", strategy: Filter Sweep", strategyNote(&buf, m.t.strategy));
    try std.testing.expectEqualStrings("", strategyNote(&buf, null));
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try toJson(m.t, &aw.writer);
    const saved = try fromJson(gpa, aw.written());
    defer saved.deinit();
    try std.testing.expectEqualStrings("Filter Sweep", saved.t.strategy.?);
    try std.testing.expect(saved.t.info_a != null);
}
