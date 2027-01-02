const std = @import("std");
const core = @import("plastiq_core");
const main = @import("main.zig");
const saved_state = @import("saved_state.zig");
const term_mod = @import("term.zig");
const services = @import("services.zig");
const cmd_library = @import("cmd_library.zig");
const vibe_screen = @import("vibe_screen.zig");
const cmd_auth = @import("cmd_auth.zig");
const scan_mod = @import("scan.zig");

pub const Options = struct {
    mix: bool = false,
    no_mix: bool = false,
    autoplay: bool = false,
    mix_chance: ?f64 = null,
    shuffle: bool = false,
    repeat: core.player.Repeat = .off,
    items: []const []const u8 = &.{},
    filter: cmd_library.Filter = .{},
    output: ?[]const u8 = null,
};

pub fn parseOptions(gpa: std.mem.Allocator, args: []const []const u8) !Options {
    var o = Options{};
    var items: std.ArrayList([]const u8) = .empty;
    errdefer items.deinit(gpa);
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (try o.filter.take(gpa, args, &i)) continue;
        if (std.mem.eql(u8, a, "--mix")) {
            o.mix = true;
        } else if (std.mem.eql(u8, a, "--autoplay")) {
            o.autoplay = true;
        } else if (std.mem.eql(u8, a, "--no-mix")) {
            o.no_mix = true;
        } else if (std.mem.eql(u8, a, "-o")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            o.output = args[i];
        } else if (std.mem.eql(u8, a, "--shuffle")) {
            o.shuffle = true;
        } else if (std.mem.eql(u8, a, "--mix-chance")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            const v = std.fmt.parseFloat(f64, args[i]) catch return error.InvalidValue;
            if (!(v >= 0 and v <= 1)) return error.InvalidValue;
            o.mix_chance = v;
        } else if (std.mem.eql(u8, a, "--repeat")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            o.repeat = std.meta.stringToEnum(core.player.Repeat, args[i]) orelse return error.InvalidValue;
        } else if (std.mem.startsWith(u8, a, "--")) {
            return error.UnknownFlag;
        } else try items.append(gpa, a);
    }
    o.items = try items.toOwnedSlice(gpa);
    return o;
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

pub fn expandItems(gpa: std.mem.Allocator, io: std.Io, specs: []const []const u8, out: *std.ArrayList([]u8)) !void {
    for (specs) |spec| {
        const cwd = std.Io.Dir.cwd();
        const st = cwd.statFile(io, spec, .{}) catch return error.ItemNotFound;
        if (st.kind == .directory) {
            var dir = try cwd.openDir(io, spec, .{ .iterate = true });
            defer dir.close(io);
            var walker = try dir.walk(gpa);
            defer walker.deinit();
            var found: std.ArrayList([]u8) = .empty;
            defer found.deinit(gpa);
            errdefer for (found.items) |f| gpa.free(f);
            while (try walker.next(io)) |e| {
                if (e.kind != .file or !scan_mod.isAudio(e.basename)) continue;
                try found.append(gpa, try std.fs.path.join(gpa, &.{ spec, e.path }));
            }
            std.mem.sort([]u8, found.items, {}, struct {
                fn lt(_: void, a: []u8, b: []u8) bool {
                    return std.mem.lessThan(u8, a, b);
                }
            }.lt);
            try out.appendSlice(gpa, found.items);
        } else {
            try out.append(gpa, try gpa.dupe(u8, spec));
        }
    }
}

fn clock(buf: []u8, frames: u64) []const u8 {
    const s = frames / core.pcm.rate;
    return std.fmt.bufPrint(buf, "{d:0>2}:{d:0>2}", .{ s / 60, s % 60 }) catch "";
}

const Rgb = struct { []const u8, u8, u8, u8 };
const strategy_colors = [_]Rgb{
    .{ "Crossfade", 0xB0, 0xBE, 0xC5 },
    .{ "Beat Match", 0x39, 0xFF, 0x77 },
    .{ "Kick Hold", 0xFF, 0x8A, 0x00 },
    .{ "Bass Hold", 0xFF, 0xB3, 0x00 },
    .{ "Pad Hold", 0x7C, 0x9C, 0xFF },
    .{ "Pad Blend", 0x22, 0xD3, 0xEE },
    .{ "Echo Out", 0xE8, 0x79, 0xF9 },
    .{ "Big Echo Out", 0xFF, 0x4D, 0x9A },
    .{ "Reverb Out", 0xA9, 0x80, 0xEF },
    .{ "Big Reverb Out", 0x9B, 0x5C, 0xFF },
    .{ "Filter Sweep", 0xFF, 0xE1, 0x4A },
};

fn strategyColor(buf: []u8, name: ?[]const u8) []const u8 {
    const n = name orelse return "";
    for (strategy_colors) |c| {
        if (std.mem.eql(u8, c[0], n)) return std.fmt.bufPrint(buf, "\x1b[38;2;{d};{d};{d}m", .{ c[1], c[2], c[3] }) catch "";
    }
    return "";
}

fn amber() []const u8 {
    return if (truecolor()) "\x1b[38;2;255;176;0m" else "\x1b[38;5;214m";
}

fn truecolor() bool {
    const v = std.c.getenv("COLORTERM") orelse return false;
    const t = std.mem.span(v);
    return std.mem.eql(u8, t, "truecolor") or std.mem.eql(u8, t, "24bit");
}

pub const Meter = struct {
    pub const width = 8;
    const steps = width * 2;
    left: u8 = 0,
    right: u8 = 0,

    fn level(peak: u32) u8 {
        const f = @sqrt(@as(f32, @floatFromInt(peak)) / 32768.0);
        return @intFromFloat(@min(steps, @round(f * steps)));
    }

    pub fn push(self: *Meter, peak_l: u32, peak_r: u32) void {
        self.left = @max(level(peak_l), self.left -| 2);
        self.right = @max(level(peak_r), self.right -| 2);
    }

    pub fn write(self: *const Meter, w: *std.Io.Writer, active: bool) !void {
        const l: usize = if (active) @max(self.left, 1) else 0;
        const r: usize = if (active) @max(self.right, 1) else 0;
        try w.writeAll("\x1b[38;5;245m");
        for (0..width) |i| {
            if (i == width - 2) try w.writeAll(amber());
            var m: u8 = 0;
            if (l > i * 2) m |= 0x01;
            if (l > i * 2 + 1) m |= 0x08;
            if (r > i * 2) m |= 0x40;
            if (r > i * 2 + 1) m |= 0x80;
            var buf: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(0x2800 + @as(u21, m), &buf) catch 0;
            try w.writeAll(buf[0..n]);
        }
        try w.writeAll("\x1b[0m");
    }
};

const Line = struct {
    gpa: std.mem.Allocator,
    buf: std.ArrayList(u8) = .empty,
    vis: usize = 0,
    max: usize,

    fn deinit(self: *Line) void {
        self.buf.deinit(self.gpa);
    }

    fn raw(self: *Line, s: []const u8) !void {
        try self.buf.appendSlice(self.gpa, s);
    }

    fn room(self: *const Line) usize {
        return self.max -| self.vis;
    }

    fn text(self: *Line, s: []const u8) !void {
        var i: usize = 0;
        while (i < s.len and self.vis < self.max) {
            const n = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
            const end = @min(s.len, i + n);
            try self.buf.appendSlice(self.gpa, s[i..end]);
            self.vis += 1;
            i = end;
        }
    }

    fn cut(self: *Line, s: []const u8, n: usize) !void {
        const total = std.unicode.utf8CountCodepoints(s) catch s.len;
        if (total <= n) return self.text(s);
        if (n == 0) return;
        var i: usize = 0;
        var k: usize = 0;
        while (k < n - 1 and i < s.len) : (k += 1) i += std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        try self.text(s[0..@min(i, s.len)]);
        try self.text("…");
    }

    fn print(self: *Line, comptime fmt: []const u8, args: anytype) !void {
        var tmp: [512]u8 = undefined;
        try self.text(std.fmt.bufPrint(&tmp, fmt, args) catch "");
    }
};

fn blend(c: core.models.Rgba) [3]u8 {
    const a: u32 = c.a;
    return .{ @intCast(@as(u32, c.r) * a / 255), @intCast(@as(u32, c.g) * a / 255), @intCast(@as(u32, c.b) * a / 255) };
}

/// A label's background and text colour; gray when it has none of its own.
pub fn pillColors(color: ?core.models.Rgba, font: ?core.models.Rgba) struct { bg: [3]u8, fg: [3]u8 } {
    const c = color orelse return .{ .bg = .{ 45, 45, 45 }, .fg = .{ 200, 200, 200 } };
    const bg = blend(c);
    const fg: [3]u8 = if (font) |f| .{ f.r, f.g, f.b } else if ((@as(u32, bg[0]) * 299 + @as(u32, bg[1]) * 587 + @as(u32, bg[2]) * 114) / 1000 < 128) .{ 255, 255, 255 } else .{ 0, 0, 0 };
    return .{ .bg = bg, .fg = fg };
}

fn pill(line: *Line, name: []const u8, color: ?core.models.Rgba, font: ?core.models.Rgba) !void {
    if (line.room() < name.len + 3) return;
    var b: [96]u8 = undefined;
    const c = pillColors(color, font);
    try line.raw(std.fmt.bufPrint(&b, "\x1b[48;2;{d};{d};{d}m\x1b[38;2;{d};{d};{d}m", .{ c.bg[0], c.bg[1], c.bg[2], c.fg[0], c.fg[1], c.fg[2] }) catch "");
    try line.text(" ");
    try line.text(name);
    try line.text(" ");
    try line.raw("\x1b[0m ");
    line.vis += 1;
}

fn lower(buf: []u8, s: []const u8) []const u8 {
    const n = @min(buf.len, s.len);
    return std.ascii.lowerString(buf[0..n], s[0..n]);
}

fn tagsLine(line: *Line, it: *core.player.Item, info: ?core.models.SongInfo) !void {
    for (it.genres) |t| try pill(line, t.name, t.color, t.font_color);
    for (it.labels) |t| try pill(line, t.name, t.color, t.font_color);
    const i = info orelse return;
    var lb: [96]u8 = undefined;
    var tb: [96]u8 = undefined;
    const bpm = std.fmt.bufPrint(&tb, "{d} bpm", .{@as(i64, @intFromFloat(@round(i.bpm)))}) catch "";
    try pill(line, bpm, null, null);
    var kb: [128]u8 = undefined;
    const key = std.fmt.bufPrint(&kb, "{s} {s} · {s}", .{ i.key, i.scale, i.camelot }) catch "";
    try pill(line, lower(&lb, key), null, null);
    if (it.genres.len == 0) {
        try pill(line, lower(&lb, i.genre), null, null);
        if (!std.mem.eql(u8, i.style, i.genre)) try pill(line, lower(&lb, i.style), null, null);
    }
    if (i.mood) |m| try pill(line, lower(&lb, m), null, null);
}

fn cc(s: []const u8) usize {
    return std.unicode.utf8CountCodepoints(s) catch s.len;
}

pub const eq_labels = [core.eq.bands][]const u8{ "31", "62", "125", "250", "500", "1k", "2k", "4k", "8k", "16k" };
pub const eq_names = [core.eq.bands][]const u8{ "31 Hz", "62 Hz", "125 Hz", "250 Hz", "500 Hz", "1k Hz", "2k Hz", "4k Hz", "8k Hz", "16k Hz" };
const eq_cell = 6;

pub fn eqDb(buf: []u8, db: i32) []const u8 {
    if (db == 0) return "0";
    return std.fmt.bufPrint(buf, "{s}{d}", .{ if (db < 0) "\u{2212}" else "+", @abs(db) }) catch "";
}

fn eqPad(l: *Line, s: []const u8, width: usize) !void {
    const n = cc(s);
    const left = (width -| n) / 2;
    for (0..left) |_| try l.text(" ");
    try l.text(s);
    for (0..width -| n -| left) |_| try l.text(" ");
}

pub fn eqBars(n: usize) []const u8 {
    return switch (n) {
        0 => "\u{2800}\u{2800}",
        1 => "\u{28C0}\u{28C0}",
        2 => "\u{28E4}\u{28E4}",
        3 => "\u{28F6}\u{28F6}",
        else => "\u{28FF}\u{28FF}",
    };
}

fn drawEq(ctx: *main.Ctx, engine: *core.engine.Engine, sel: usize) !void {
    term_mod.keepUtf8();
    const gpa = ctx.gpa;
    const cols_raw = term_mod.cols();
    const cols: usize = if (cols_raw > 20) @intCast(cols_raw - 1) else 100;
    const gray = "\x1b[38;5;245m";
    const dim = "\x1b[38;5;240m";
    var lines: [10]Line = undefined;
    for (&lines) |*l| l.* = Line{ .gpa = gpa, .max = cols };
    defer for (&lines) |*l| l.deinit();
    var db: [core.eq.bands]i32 = undefined;
    for (0..core.eq.bands) |i| db[i] = engine.eq.get(i);

    var nb: [16]u8 = undefined;
    try lines[0].raw(dim);
    try lines[0].text("Equalizer  ");
    try lines[0].raw(amber());
    try lines[0].print("{s}  {s} dB", .{ eq_names[sel], eqDb(&nb, db[sel]) });
    try lines[0].raw("\x1b[0m");

    for (0..6) |j| {
        const l = &lines[1 + j];
        const rb: usize = 5 - j;
        for (0..core.eq.bands) |i| {
            const h: usize = @intCast(db[i] + core.eq.max_db);
            try l.raw(if (i == sel) amber() else gray);
            try l.text("  ");
            try l.text(eqBars(@min(4, h -| rb * 4)));
            try l.text("  ");
        }
        try l.raw("\x1b[0m");
    }
    for (0..core.eq.bands) |i| {
        try lines[7].raw(if (i == sel) amber() else gray);
        try eqPad(&lines[7], eq_labels[i], eq_cell);
        var vb: [16]u8 = undefined;
        try lines[8].raw(if (i == sel) amber() else dim);
        try eqPad(&lines[8], eqDb(&vb, db[i]), eq_cell);
    }
    try lines[7].raw("\x1b[0m");
    try lines[8].raw("\x1b[0m");
    try lines[9].raw("\x1b[2m");
    try lines[9].text("\u{2190}/\u{2192} band \u{00B7} \u{2191}/\u{2193} level \u{00B7} 0 reset \u{00B7} e/esc done");
    try lines[9].raw("\x1b[0m");

    for (&lines, 0..) |*l, i| {
        try ctx.out.writeAll(if (i == 0) "\r\x1b[K" else "\n\r\x1b[K");
        try ctx.out.writeAll(l.buf.items);
    }
    try ctx.out.writeAll("\x1b[9A");
    try ctx.out.flush();
}

fn partBytes(io: std.Io, path: []const u8) u64 {
    const dir_path = std.fs.path.dirname(path) orelse return 0;
    const base = std.fs.path.basename(path);
    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return 0;
    defer dir.close(io);
    var best: u64 = 0;
    var it = dir.iterate();
    while (it.next(io) catch null) |e| {
        if (e.kind != .file) continue;
        if (!std.mem.startsWith(u8, e.name, base) or !std.mem.endsWith(u8, e.name, ".part")) continue;
        const st = dir.statFile(io, e.name, .{}) catch continue;
        best = @max(best, st.size);
    }
    return best;
}

fn drawStatus(ctx: *main.Ctx, p: *core.player.Player, flash: []const u8, meter: *const Meter, volume: u32, frame: usize, signed_in: bool) !void {
    term_mod.keepUtf8();
    const gpa = ctx.gpa;
    const st = p.state();
    const cur = p.current() orelse return;
    const cols_raw = term_mod.cols();
    const cols: usize = if (cols_raw > 20) @intCast(cols_raw - 1) else 100;
    var b1: [16]u8 = undefined;
    var b2: [16]u8 = undefined;
    const pos = clock(&b1, st.position);
    var dur: []const u8 = if (st.duration) |d| clock(&b2, d) else "--:--";
    if (st.duration == null and st.position == 0 and !st.finished and st.playing) {
        if (cur.cloud != null) {
            const got = partBytes(ctx.io, cur.path);
            const spin = spin_frames[frame % spin_frames.len];
            dur = if (got > 0)
                std.fmt.bufPrint(&b2, "{s} {d:.1} MB", .{ spin, @as(f64, @floatFromInt(got)) / 1048576.0 }) catch dur
            else
                std.fmt.bufPrint(&b2, "{s} loading", .{spin}) catch dur;
        }
    }
    const waiting = st.playing and !st.finished and (st.buffering or p.audible == null);
    const icon: []const u8 = if (st.finished) "■" else if (!st.playing) "⏸" else if (waiting) spin_frames[frame % spin_frames.len] else "▶";
    const next_title = if (p.nextItem()) |n| n.title else "none";

    var l1 = Line{ .gpa = gpa, .max = cols };
    defer l1.deinit();
    try l1.print("{s} ", .{icon});
    var mw: std.Io.Writer.Allocating = .init(gpa);
    defer mw.deinit();
    try meter.write(&mw.writer, st.playing and !st.finished);
    try l1.raw(mw.written());
    l1.vis += Meter.width;
    var hb: [32]u8 = undefined;
    const head = std.fmt.bufPrint(&hb, " {d}/{d} ", .{ st.index + 1, st.count }) catch "";
    var tb: [96]u8 = undefined;
    var ob: [96]u8 = undefined;
    var mb: [24]u8 = undefined;
    const mixs = if (p.mix_on) (if (p.chance) |c| std.fmt.bufPrint(&mb, "on {d}%", .{@as(i64, @intFromFloat(@round(c.value * 100)))}) catch "on" else "on") else "off";
    var opts = std.fmt.bufPrint(&ob, " | shuffle {s}, repeat {s}, mix {s}", .{
        if (st.shuffle) "on" else "off",
        @tagName(st.repeat),
        mixs,
    }) catch "";
    if (l1.vis + cc(head) + 24 + cc(opts) + 8 > cols) opts = std.fmt.bufPrint(&ob, " | mix {s}", .{mixs}) catch "";
    const flash_len = if (flash.len > 0) 3 + cc(flash) else 0;
    var show_next = true;
    var tail = std.fmt.bufPrint(&tb, " {s}/{s} vol {d}% | next: ", .{ pos, dur, volume }) catch "";
    if (l1.vis + cc(head) + cc(tail) + cc(opts) + flash_len + 16 > cols) {
        show_next = false;
        tail = std.fmt.bufPrint(&tb, " {s}/{s} vol {d}%", .{ pos, dur, volume }) catch "";
    }
    const fixed = l1.vis + cc(head) + cc(tail) + cc(opts) + flash_len;
    const avail = cols -| fixed;
    const title_len = cc(cur.title);
    const next_len = if (show_next) cc(next_title) else 0;
    var title_room = title_len;
    var next_room = next_len;
    if (title_len + next_len > avail) {
        title_room = if (show_next) @min(title_len, @max(8, avail / 2)) else avail;
        next_room = avail -| title_room;
    }
    const quiet = "\x1b[38;5;242m";
    try l1.raw(quiet);
    try l1.text(head);
    try l1.raw("\x1b[1;97m");
    try l1.cut(cur.title, title_room);
    const split = std.mem.indexOf(u8, tail, " vol ") orelse tail.len;
    try l1.text(tail[0..split]);
    try l1.raw("\x1b[0m");
    try l1.raw(quiet);
    const link_at = if (show_next) tail.len - " | next: ".len else tail.len;
    try l1.text(tail[split..link_at]);
    if (show_next) {
        const link_status: ?core.transition_manager.Status = if (p.nextChange()) |nc| nc.status else null;
        try l1.text(" ");
        var sym: []const u8 = "|";
        if (link_status) |ls| switch (ls) {
            .ready => {
                sym = "\u{2192}";
                try l1.raw(if (truecolor()) "\x1b[38;2;57;255;119m" else "\x1b[38;5;83m");
            },
            .failed => {
                sym = "!";
                try l1.raw(if (truecolor()) "\x1b[38;2;255;59;48m" else "\x1b[38;5;203m");
            },
            .pending => {
                sym = "\u{2026}";
                try l1.raw(if (@divFloor(frame, 9) % 2 == 0) amber() else "\x1b[38;5;240m");
            },
        };
        try l1.text(sym);
        try l1.raw("\x1b[0m");
        try l1.raw(quiet);
        try l1.text(" next: ");
        try l1.cut(next_title, next_room);
    }
    try l1.text(opts);
    if (flash.len > 0) try l1.print(" | {s}", .{flash});
    const who: []const u8 = if (signed_in) " | signed in" else " | signed out";
    if (l1.vis + cc(who) <= cols) try l1.text(who);
    try l1.raw("\x1b[0m");

    var l2 = Line{ .gpa = gpa, .max = cols };
    defer l2.deinit();
    const st_next: ?core.transition_manager.Status = if (p.nextChange()) |nc| nc.status else null;
    const sym: []const u8 = if (st_next != null and st_next.? == .ready) "\u{28FF} mix req." else "\u{2809} mix req.";
    if (st_next) |sn| switch (sn) {
        .ready => try l2.raw(if (truecolor()) "\x1b[38;2;57;255;119m" else "\x1b[38;5;83m"),
        .failed => try l2.raw(if (truecolor()) "\x1b[38;2;255;59;48m" else "\x1b[38;5;203m"),
        .pending => try l2.raw(if (@divFloor(frame, 9) % 2 == 0) amber() else "\x1b[38;5;240m"),
    } else try l2.raw("\x1b[38;5;240m");
    try l2.text(sym);
    try l2.raw("\x1b[0m");

    if (p.mixStage()) |ms| {
        try l2.text("  ·  ");
        var cb: [32]u8 = undefined;
        if (ms.playing) {
            try l2.raw(amber());
            try l2.text("MIXING ");
            const total = @max(ms.total_frames, 1);
            const done: usize = @intCast((ms.elapsed_frames * 8 + total / 2) / total);
            for (0..8) |i| {
                if (i == done) try l2.raw("\x1b[38;5;240m");
                try l2.text(if (i < done) "⠒" else "⠂");
            }
            try l2.raw("\x1b[0m");
            const left = (total -| ms.elapsed_frames + core.pcm.rate - 1) / core.pcm.rate;
            try l2.print(" {d} S", .{left});
        } else {
            try l2.raw(amber());
            try l2.print("MIX IN {d} S", .{(ms.until_frames + core.pcm.rate - 1) / core.pcm.rate});
            try l2.raw("\x1b[0m");
        }
        if (ms.strategy) |sname| {
            const col = strategyColor(&cb, ms.strategy);
            try l2.text("  ·  ");
            try l2.raw(col);
            try l2.text(sname);
            if (col.len > 0) try l2.raw("\x1b[0m");
        }
        try l2.text("  ·  ");
        try l2.text(ms.to_title);
    }

    var l3 = Line{ .gpa = gpa, .max = cols };
    defer l3.deinit();
    const info = cur.info orelse (if (p.mixer) |m| m.infoOf(cur.id) else null);
    try tagsLine(&l3, cur, info);

    var l4 = Line{ .gpa = gpa, .max = cols };
    defer l4.deinit();
    try l4.raw("\x1b[2m");
    try l4.text(if (signed_in)
        "space pause · n/p skip · ←/→ seek · ↑/↓ volume · s shuffle · r repeat · m mix · +/- chance · e eq · o open · l log · q quit"
    else
        "space pause · n/p skip · ←/→ seek · ↑/↓ volume · s shuffle · r repeat · m mix · +/- chance · e eq · o open · i sign in · l log · q quit");
    try l4.raw("\x1b[0m");

    try ctx.out.writeAll("\r\x1b[K");
    try ctx.out.writeAll(l1.buf.items);
    try ctx.out.writeAll("\n\r\x1b[K");
    try ctx.out.writeAll(l2.buf.items);
    try ctx.out.writeAll("\n\r\x1b[K");
    try ctx.out.writeAll(l3.buf.items);
    try ctx.out.writeAll("\n\r\x1b[K");
    try ctx.out.writeAll(l4.buf.items);
    try ctx.out.writeAll("\x1b[3A");
    try ctx.out.flush();
}

/// Hands the songs of a running folder scan to the player.
const Feed = struct {
    gpa: std.mem.Allocator,
    scan: ?*scan_mod.Scan = null,
    paths: std.ArrayList([]u8) = .empty,
    /// The song to resume, queued first; what the scan finds before it goes in front.
    anchor: ?*core.player.Item = null,
    over: bool = false,

    fn deinit(self: *Feed) void {
        if (self.scan) |s| s.destroy();
        for (self.paths.items) |p| self.gpa.free(p);
        self.paths.deinit(self.gpa);
    }

    fn busy(self: *const Feed) bool {
        return self.scan != null and !self.over;
    }

    /// Returns as soon as there is one song to play.
    fn open(self: *Feed, io: std.Io, specs: []const []const u8, resume_path: ?[]const u8, player: *core.player.Player, out: *std.ArrayList(*core.player.Item)) !u8 {
        for (specs) |spec| _ = std.Io.Dir.cwd().statFile(io, spec, .{}) catch return error.ItemNotFound;
        self.scan = try scan_mod.Scan.start(self.gpa, io, specs);
        if (resume_path) |p| if (std.Io.Dir.cwd().statFile(io, p, .{})) |_| {
            const it = try core.player.Player.makeItem(player.gpa, p);
            try out.append(player.gpa, it);
            self.anchor = it;
            return 0;
        } else |_| {};
        while (out.items.len == 0 and !self.over) {
            self.over = try self.scan.?.take(&self.paths);
            for (self.paths.items) |p| {
                try out.append(player.gpa, try core.player.Player.makeItem(player.gpa, p));
                self.gpa.free(p);
            }
            self.paths.clearRetainingCapacity();
            if (out.items.len == 0 and !self.over) try io.sleep(.fromMilliseconds(5), .awake);
        }
        return 0;
    }

    fn pump(self: *Feed, player: *core.player.Player) !void {
        if (!self.busy()) return;
        self.over = try self.scan.?.take(&self.paths);
        if (self.paths.items.len == 0) return;
        var items: std.ArrayList(*core.player.Item) = .empty;
        defer items.deinit(self.gpa);
        for (self.paths.items) |p| {
            if (self.anchor) |a| if (std.mem.eql(u8, a.path, p)) {
                try player.addItems(items.items, a);
                items.clearRetainingCapacity();
                self.anchor = null;
                continue;
            };
            try items.append(self.gpa, try core.player.Player.makeItem(player.gpa, p));
        }
        for (self.paths.items) |p| self.gpa.free(p);
        self.paths.clearRetainingCapacity();
        try player.addItems(items.items, self.anchor);
        if (player.state().finished and player.nextItem() != null) try player.next();
    }
};

const Entry = struct {
    label: []u8,
    path: ?[]u8,
    kind: enum { cloud, vibe, here, up, folder },
    count: usize = 0,
};

fn freeEntries(gpa: std.mem.Allocator, list: *std.ArrayList(Entry)) void {
    for (list.items) |e| {
        gpa.free(e.label);
        if (e.path) |p| gpa.free(p);
    }
    list.clearRetainingCapacity();
}

fn listEntries(gpa: std.mem.Allocator, io: std.Io, cwd: []const u8, out: *std.ArrayList(Entry)) !void {
    try out.append(gpa, .{ .label = try gpa.dupe(u8, "My Cloud"), .path = null, .kind = .cloud });
    try out.append(gpa, .{ .label = try gpa.dupe(u8, "Vibe"), .path = null, .kind = .vibe });
    try out.append(gpa, .{ .label = try gpa.dupe(u8, "Play this folder"), .path = try gpa.dupe(u8, cwd), .kind = .here });
    if (std.fs.path.dirname(cwd)) |parent| {
        try out.append(gpa, .{ .label = try gpa.dupe(u8, ".."), .path = try gpa.dupe(u8, parent), .kind = .up });
    }
    var dir = std.Io.Dir.cwd().openDir(io, cwd, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |n| gpa.free(n);
        names.deinit(gpa);
    }
    var it = dir.iterate();
    while (it.next(io) catch null) |e| {
        if (e.kind != .directory or e.name[0] == '.') continue;
        try names.append(gpa, try gpa.dupe(u8, e.name));
    }
    std.mem.sort([]u8, names.items, {}, lessThan);
    for (names.items) |n| {
        const full = try std.fs.path.join(gpa, &.{ cwd, n });
        try out.append(gpa, .{ .label = try gpa.dupe(u8, n), .path = full, .kind = .folder });
    }
}

fn countSongs(entries: []Entry, cwd: []const u8, paths: []const []u8) void {
    for (paths) |p| {
        const rel = std.mem.trimStart(u8, p[cwd.len..], "/\\");
        const top = rel[0 .. std.mem.indexOfAny(u8, rel, "/\\") orelse 0];
        for (entries) |*e| {
            if (e.kind == .here or (e.kind == .folder and std.mem.eql(u8, e.label, top))) e.count += 1;
        }
    }
}

/// Folders without music leave the list once all of it is counted; the selected one stays.
fn dropEmpty(gpa: std.mem.Allocator, entries: *std.ArrayList(Entry), sel: *usize) void {
    var i = entries.items.len;
    while (i > 0) {
        i -= 1;
        const e = entries.items[i];
        if (e.kind != .folder or e.count > 0 or i == sel.*) continue;
        gpa.free(e.label);
        gpa.free(e.path.?);
        _ = entries.orderedRemove(i);
        if (i < sel.*) sel.* -= 1;
    }
}

/// The Android app's colors for the same sources.
fn sourceColor(kind: @FieldType(Entry, "kind")) []const u8 {
    const rgb = truecolor();
    return switch (kind) {
        .cloud => if (rgb) "\x1b[38;2;169;128;239m" else "\x1b[38;5;141m",
        .vibe => if (rgb) "\x1b[38;2;179;107;255m" else "\x1b[38;5;135m",
        .here, .up, .folder => if (rgb) "\x1b[38;2;255;71;87m" else "\x1b[38;5;203m",
    };
}

const SignedOutChoice = enum { sign_in, folder, quit };

fn askSignedOut(ctx: *main.Ctx) !SignedOutChoice {
    try ctx.out.writeAll("You are not signed in.\n  1) Sign in to play your Mixpla songs\n  2) Play a folder on this computer\nChoice [1]: ");
    try ctx.out.flush();
    var buf: [128]u8 = undefined;
    var stdin = std.Io.File.stdin().reader(ctx.io, &buf);
    const line = stdin.interface.takeDelimiter('\n') catch return .quit;
    const l = std.mem.trim(u8, line orelse return .quit, " \t\r");
    if (l.len == 0 or l[0] == '1') return .sign_in;
    if (l[0] == '2') return .folder;
    return .quit;
}

fn chooseSource(ctx: *main.Ctx, svc: *services.Services, player: ?*core.player.Player) !?[]u8 {
    const gpa = ctx.gpa;
    var tty = term_mod.Term.enter() catch return error.NoSource;
    defer tty.leave();
    const real = try std.Io.Dir.cwd().realPathFileAlloc(ctx.io, ".", gpa);
    var cwd: []u8 = try gpa.dupe(u8, real);
    gpa.free(real);
    defer gpa.free(cwd);
    var entries: std.ArrayList(Entry) = .empty;
    defer {
        freeEntries(gpa, &entries);
        entries.deinit(gpa);
    }
    var sel: usize = 0;
    var note: []const u8 = "";
    var rescan = true;
    var redraw = true;
    var counter: ?*scan_mod.Scan = null;
    defer if (counter) |c| c.destroy();
    var batch: std.ArrayList([]u8) = .empty;
    defer batch.deinit(gpa);
    while (true) {
        if (rescan) {
            if (counter) |c| c.destroy();
            counter = null;
            freeEntries(gpa, &entries);
            try listEntries(gpa, ctx.io, cwd, &entries);
            counter = try scan_mod.Scan.start(gpa, ctx.io, &.{cwd});
            rescan = false;
            redraw = true;
        }
        if (counter) |c| {
            const last = try c.take(&batch);
            if (batch.items.len > 0 or last) redraw = true;
            countSongs(entries.items, cwd, batch.items);
            for (batch.items) |p| gpa.free(p);
            batch.clearRetainingCapacity();
            if (last) {
                dropEmpty(gpa, &entries, &sel);
                c.destroy();
                counter = null;
            }
        }
        if (redraw) {
            const rows: usize = 14;
            const first = if (sel >= rows) sel + 1 - rows else 0;
            try ctx.out.writeAll("\x1b[H\x1b[J");
            term_mod.keepUtf8();
            const grey = if (truecolor()) "\x1b[38;2;162;164;171m" else "\x1b[38;5;248m";
            try ctx.out.print("{s}\x1b[1;7m Choose source \x1b[0m\r\n\r\n{s}\x1b[1mCloud\x1b[0m\r\n", .{ grey, sourceColor(.cloud) });
            for (entries.items, 0..) |e, i| {
                if (i == 2) try ctx.out.print("\r\n{s}\x1b[1mOn this computer: {s}\x1b[0m\r\n", .{ sourceColor(.folder), cwd });
                if (i < first or i >= first + rows) continue;
                if (i == sel) try ctx.out.print("{s}\x1b[1;7m> {s}", .{ sourceColor(e.kind), e.label }) else try ctx.out.print("{s}  {s}", .{ sourceColor(e.kind), e.label });
                if (e.kind == .here or e.kind == .folder) try ctx.out.print("  ({d}{s})", .{ e.count, if (counter != null) "…" else "" });
                try ctx.out.writeAll("\x1b[0m\r\n");
            }
            try ctx.out.print("\r\n{s}\r\nup/down move, enter open or play, left back, q quit\r\n", .{note});
            try ctx.out.flush();
            redraw = false;
        }
        const k = tty.readKey(200) orelse continue;
        redraw = true;
        note = "";
        switch (k) {
            .up => sel = if (sel > 0) sel - 1 else 0,
            .down => sel = @min(sel + 1, entries.items.len - 1),
            .quit, .escape => return null,
            .left => if (std.fs.path.dirname(cwd)) |parent| {
                const np = try gpa.dupe(u8, parent);
                gpa.free(cwd);
                cwd = np;
                sel = 2;
                rescan = true;
            },
            .char => |ch| switch (ch) {
                'q' => return null,
                'k' => sel = if (sel > 0) sel - 1 else 0,
                'j' => sel = @min(sel + 1, entries.items.len - 1),
                127 => if (std.fs.path.dirname(cwd)) |parent| {
                    const np = try gpa.dupe(u8, parent);
                    gpa.free(cwd);
                    cwd = np;
                    sel = 2;
                    rescan = true;
                },
                '\r', '\n' => {
                    const e = entries.items[sel];
                    switch (e.kind) {
                        .cloud => {
                            try ctx.out.writeAll("\x1b[H\x1b[J");
                            try ctx.out.flush();
                            return try gpa.dupe(u8, "mixpla:all");
                        },
                        .here => {
                            if (e.count == 0 and counter == null) {
                                note = "no audio in this folder";
                            } else {
                                try ctx.out.writeAll("\x1b[H\x1b[J");
                                return try gpa.dupe(u8, e.path.?);
                            }
                        },
                        .vibe => {
                            try ctx.out.writeAll("\x1b[H\x1b[J");
                            try ctx.out.flush();
                            tty.leave();
                            // One sound at a time: the music waits while the vibe screen is open.
                            const was_playing = if (player) |p| p.state().playing else false;
                            if (was_playing) player.?.togglePause();
                            const quit = try vibe_screen.run(ctx, svc);
                            if (was_playing) player.?.togglePause();
                            // The volume or equalizer may have changed there.
                            if (player) |p| {
                                var now = try saved_state.Saved.load(gpa, ctx.io, ctx.dirs.state);
                                defer now.deinit();
                                loadAudio(&now, p.engine);
                            }
                            if (quit) return error.Quit;
                            tty = term_mod.Term.enter() catch return error.NoSource;
                        },
                        .up, .folder => {
                            const np = try gpa.dupe(u8, e.path.?);
                            gpa.free(cwd);
                            cwd = np;
                            sel = 2;
                            rescan = true;
                        },
                    }
                },
                else => {},
            },
            else => {},
        }
    }
}

pub const spin_frames = [_][]const u8{ "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" };

const Spinner = struct {
    io: std.Io,
    label: []const u8,
    stop_flag: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,

    fn loop(self: *Spinner) void {
        const f = std.Io.File.stderr();
        var i: usize = 0;
        while (!self.stop_flag.load(.acquire)) : (i += 1) {
            var b: [96]u8 = undefined;
            const line = std.fmt.bufPrint(&b, "\r{s} {s}", .{ spin_frames[i % spin_frames.len], self.label }) catch "";
            f.writeStreamingAll(self.io, line) catch {};
            self.io.sleep(.fromMilliseconds(80), .awake) catch {};
        }
        f.writeStreamingAll(self.io, "\r\x1b[K") catch {};
    }

    fn start(self: *Spinner) void {
        const tty = std.Io.File.stderr().isTty(self.io) catch false;
        if (!tty) return;
        self.thread = std.Thread.spawn(.{}, loop, .{self}) catch null;
    }

    fn stop(self: *Spinner) void {
        self.stop_flag.store(true, .release);
        if (self.thread) |t| t.join();
        self.thread = null;
    }
};

pub const MixStack = struct {
    gpa: std.mem.Allocator,
    client: core.mix_client.MixClient,
    backend: core.mix_backend.Real,
    mgr: *core.transition_manager.Manager,
    chance: core.mix_chance.MixChance,
    mixes_dir: []u8,
    infos_path: []u8,

    pub fn create(ctx: *main.Ctx, svc: *services.Services, store: *core.pcm_store.Store, chance_value: f64) !*MixStack {
        const gpa = ctx.gpa;
        const self = try gpa.create(MixStack);
        errdefer gpa.destroy(self);
        self.gpa = gpa;
        self.client = .{ .gpa = gpa, .io = ctx.io, .http = svc.http, .base = svc.loaded.effective.datanest_base, .log = &svc.log };
        const cloud: ?*core.cloud_store.CloudStore = svc.cloud;
        self.backend = core.mix_backend.Real.init(gpa, ctx.io, store, cloud, &self.client, &svc.session);
        errdefer self.backend.deinit();
        self.mixes_dir = try std.fs.path.join(gpa, &.{ ctx.dirs.cache, "mixes" });
        errdefer gpa.free(self.mixes_dir);
        self.infos_path = try std.fs.path.join(gpa, &.{ ctx.dirs.state, "infos.json" });
        errdefer gpa.free(self.infos_path);
        self.mgr = try core.transition_manager.Manager.init(gpa, ctx.io, self.backend.backend(), self.mixes_dir, self.infos_path, &svc.log, true);
        errdefer self.mgr.deinit();
        var seed: [8]u8 = undefined;
        ctx.io.random(&seed);
        self.chance = core.mix_chance.MixChance.init(gpa, std.mem.readInt(u64, &seed, .little));
        self.chance.value = chance_value;
        self.chance.log = &svc.log;
        return self;
    }

    pub fn busy(self: *MixStack) bool {
        return self.mgr.pendingCount() > 0;
    }

    pub fn destroy(self: *MixStack) void {
        self.mgr.deinit();
        self.chance.deinit();
        self.backend.deinit();
        self.gpa.free(self.mixes_dir);
        self.gpa.free(self.infos_path);
        self.gpa.destroy(self);
    }
};

fn infoNote(buf: []u8, p: *core.player.Player) []const u8 {
    const m = p.mixer orelse return "";
    const cur = p.current() orelse return "";
    const i = m.infoOf(cur.id) orelse return "";
    return std.fmt.bufPrint(buf, " [{s} {d} bpm {s}]", .{ i.camelot, @as(i64, @intFromFloat(@round(i.bpm))), i.genre }) catch "";
}

pub fn buildItems(ctx: *main.Ctx, opts: Options, out: *std.ArrayList(*core.player.Item), svc_out: *?*services.Services) !u8 {
    const gpa = ctx.gpa;
    var listing: ?core.cloud_api.Listing = null;
    defer if (listing) |*l| l.deinit();
    for (opts.items) |spec| {
        if (!std.mem.startsWith(u8, spec, "mixpla:")) {
            var paths: std.ArrayList([]u8) = .empty;
            defer {
                for (paths.items) |x| gpa.free(x);
                paths.deinit(gpa);
            }
            try expandItems(gpa, ctx.io, &.{spec}, &paths);
            for (paths.items) |p| try out.append(gpa, try core.player.Player.makeItem(gpa, p));
            continue;
        }
        if (svc_out.* == null) {
            svc_out.* = try services.Services.create(ctx);
            if (!svc_out.*.?.session.signedIn()) return cmd_library.signedOut(ctx);
        }
        const svc = svc_out.*.?;
        const store = try svc.cloudStore(ctx.io);
        const what = spec["mixpla:".len..];
        if (listing == null) {
            listing = cmd_library.fetchList(ctx, svc) catch |e| return if (e == error.SignedOut) cmd_library.signedOut(ctx) else 1;
        }
        if (std.mem.eql(u8, what, "all")) {
            const f = opts.filter.view();
            for (listing.?.songs) |s| {
                if (!f.matches(s.info)) continue;
                const it = try core.player.Player.makeCloudItem(gpa, store, s.slug, s.title, s.artist);
                errdefer core.player.Player.destroyItem(gpa, it);
                try core.player.setMeta(gpa, it, s.genres, s.labels, s.info);
                try out.append(gpa, it);
            }
        } else {
            var title: []const u8 = what;
            var artist: []const u8 = "";
            var found: ?core.models.CloudSong = null;
            for (listing.?.songs) |s| if (std.mem.eql(u8, s.slug, what)) {
                title = s.title;
                artist = s.artist;
                found = s;
            };
            const it = try core.player.Player.makeCloudItem(gpa, store, what, title, artist);
            errdefer core.player.Player.destroyItem(gpa, it);
            if (found) |f| try core.player.setMeta(gpa, it, f.genres, f.labels, f.info);
            try out.append(gpa, it);
        }
    }
    return 0;
}

/// The saved volume and equalizer, shared with the Vibe screen.
fn loadAudio(saved: *const saved_state.Saved, engine: *core.engine.Engine) void {
    for (0..core.eq.bands) |i| if (saved.getInt("audio", "equalizer", i)) |g| engine.eq.set(i, g);
    if (saved.getNum("audio", "volume")) |v| engine.setVolume(@intFromFloat(@max(0, @min(100, v))));
}

fn saveState(saved: *saved_state.Saved, p: *core.player.Player, engine: *core.engine.Engine, source_key: []const u8) void {
    const cur = p.current() orelse return;
    const st = p.state();
    const pos: i64 = if (st.finished) 0 else @intCast(st.position / core.pcm.rate);
    saved.setStr("playback", "source", source_key) catch return;
    saved.setStr("playback", "song_id", cur.id) catch return;
    saved.setStr("playback", "song_path", cur.path) catch return;
    saved.setNum("playback", "position_sec", pos) catch return;
    saved.setBool("playback", "shuffle", p.shuffle) catch return;
    saved.setStr("playback", "repeat", @tagName(p.repeat)) catch return;
    if (p.mixer != null) saved.setBool("playback", "mix", p.mix_on) catch return;
    if (p.chance) |c| saved.setFloat("playback", "mix_chance", c.value) catch return;
    saved.setNum("audio", "volume", engine.volume()) catch return;
    var gains: [core.eq.bands]i32 = undefined;
    for (0..core.eq.bands) |i| gains[i] = engine.eq.get(i);
    saved.setInts("audio", "equalizer", &gains) catch return;
    saved.save() catch {};
}

var pending_switch: ?[]u8 = null;

pub fn run(ctx: *main.Ctx, args: []const []const u8) !u8 {
    var cur: []const []const u8 = args;
    var next_args: [2][]const u8 = undefined;
    var owned: ?[]u8 = null;
    defer if (owned) |o| ctx.gpa.free(o);
    while (true) {
        const rc = try runOnce(ctx, cur);
        const next = pending_switch orelse return rc;
        pending_switch = null;
        if (owned) |o| ctx.gpa.free(o);
        owned = next;
        next_args = .{ "--autoplay", next };
        cur = &next_args;
    }
}

fn sessionAlive(ctx: *main.Ctx, svc: *services.Services) bool {
    if (!svc.session.signedIn()) return false;
    const token = svc.session.accessTokenOwned(ctx.gpa) catch return true;
    const t = token orelse return false;
    ctx.gpa.free(t);
    return true;
}

fn runOnce(ctx: *main.Ctx, args: []const []const u8) !u8 {
    const gpa = ctx.gpa;
    var opts = parseOptions(gpa, args) catch |e| {
        try ctx.err.print("plastiq: bad play arguments: {s}\n", .{@errorName(e)});
        return 2;
    };
    defer gpa.free(opts.items);
    defer opts.filter.deinit(gpa);
    var svc: ?*services.Services = null;
    defer if (svc) |sv| sv.destroy();
    svc = try services.Services.create(ctx);
    var chosen: ?[]u8 = null;
    defer if (chosen) |c| gpa.free(c);
    if (opts.items.len == 0) {
        var folder_only = false;
        if (!sessionAlive(ctx, svc.?)) {
            switch (try askSignedOut(ctx)) {
                .quit => return 0,
                .folder => folder_only = true,
                .sign_in => {
                    const rc = try cmd_auth.login(ctx, &.{});
                    if (rc != 0) return rc;
                    svc.?.destroy();
                    svc = try services.Services.create(ctx);
                },
            }
        }
        chosen = chooseSource(ctx, svc.?, null) catch |e| switch (e) {
            // Without a terminal there is nothing to choose with.
            error.NoSource => if (folder_only) {
                try ctx.err.writeAll("usage: plastiq play [folder|file|mixpla]\n");
                return 2;
            } else try gpa.dupe(u8, "mixpla:all"),
            error.Quit => return 0,
            else => return e,
        } orelse return 0;
        const one = try gpa.alloc([]const u8, 1);
        one[0] = chosen.?;
        gpa.free(opts.items);
        opts.items = one;
        opts.autoplay = true;
    }
    for (@constCast(opts.items)) |*it| {
        if (std.mem.eql(u8, it.*, "mixpla")) it.* = "mixpla:all";
    }
    const signed_in = svc.?.session.signedIn();
    const source_key = try std.mem.join(gpa, "|", opts.items);
    defer gpa.free(source_key);
    var saved = try saved_state.Saved.load(gpa, ctx.io, ctx.dirs.state);
    defer saved.deinit();
    const want_mix = if (opts.mix) true else if (opts.no_mix) false else if (saved.getBool("playback", "mix")) |m| signed_in and m else signed_in;

    const cfg_path = try ctx.dirs.configFile(gpa);
    defer gpa.free(cfg_path);
    var loaded = try core.config.load(gpa, ctx.io, cfg_path, ctx.env);
    defer loaded.deinit();

    const store = try core.pcm_store.Store.init(gpa, ctx.io, ctx.dirs.cache, loaded.effective.pcm_cache_limit);
    defer store.deinit();
    const engine = try core.engine.Engine.init(gpa, ctx.io);
    defer engine.deinit();
    const use_null = if (ctx.env.get("PLASTIQ_AUDIO")) |v| std.mem.eql(u8, v, "null") else false;
    engine.openDevice(use_null) catch |e| {
        try ctx.err.print("plastiq: cannot open audio device: {s}\n", .{@errorName(e)});
        return 1;
    };
    try engine.startThread();
    loadAudio(&saved, engine);

    var player = core.player.Player.init(gpa, ctx.io, store, engine);
    defer player.deinit();
    player.shuffle = false;
    player.repeat = if (opts.repeat != .off) opts.repeat else if (saved.getStr("playback", "repeat")) |r| std.meta.stringToEnum(core.player.Repeat, r) orelse .off else .off;
    var stack: ?*MixStack = null;
    defer if (stack) |st| st.destroy();
    const chance_value = opts.mix_chance orelse (if (saved.getNum("playback", "mix_chance")) |c| @min(1.0, @max(0.0, c)) else loaded.effective.mix_chance);

    if (opts.mix and !signed_in) return cmd_library.signedOut(ctx);

    var item_list: std.ArrayList(*core.player.Item) = .empty;
    defer item_list.deinit(gpa);
    var feed = Feed{ .gpa = gpa };
    defer feed.deinit();
    const local = for (opts.items) |spec| {
        if (std.mem.startsWith(u8, spec, "mixpla:")) break false;
    } else true;
    const same_source = if (saved.getStr("playback", "source")) |s0| std.mem.eql(u8, s0, source_key) else false;
    var spinner = Spinner{ .io = ctx.io, .label = if (local) "Looking for music..." else "Loading..." };
    spinner.start();
    const resume_path = if (local and same_source) saved.getStr("playback", "song_path") else null;
    const built = (if (local) feed.open(ctx.io, opts.items, resume_path, &player, &item_list) else buildItems(ctx, opts, &item_list, &svc)) catch |e| {
        spinner.stop();
        for (item_list.items) |it| player.freeItemPublic(it);
        try ctx.err.print("plastiq: cannot read items: {s}\n", .{@errorName(e)});
        return 1;
    };
    spinner.stop();
    if (built != 0) {
        for (item_list.items) |it| player.freeItemPublic(it);
        return built;
    }
    if (item_list.items.len == 0) {
        try ctx.err.writeAll("plastiq: nothing to play\n");
        return 1;
    }
    if (svc) |sv| player.log = &sv.log;
    player.shuffle = opts.shuffle or (saved.getBool("playback", "shuffle") orelse false);
    if (want_mix) {
        stack = try MixStack.create(ctx, svc.?, store, chance_value);
        player.mixer = stack.?.mgr;
        player.chance = &stack.?.chance;
        player.mix_on = true;
    }
    var resume_idx: usize = 0;
    var resume_pos: u64 = 0;
    if (same_source) if (saved.getStr("playback", "song_id")) |sid| {
        for (item_list.items, 0..) |it, i| if (std.mem.eql(u8, it.id, sid)) {
            resume_idx = i;
            if (saved.getNum("playback", "position_sec")) |ps| resume_pos = @as(u64, @intFromFloat(@max(0, ps))) * core.pcm.rate;
        };
    };
    try player.setQueue(item_list.items, resume_idx, opts.autoplay);
    if (resume_pos > 0) try player.startAt(player.index, resume_pos, opts.autoplay);

    var tty = term_mod.Term.enter() catch null;
    defer if (tty) |*t| t.leave();

    var events: std.ArrayList(core.player.Event) = .empty;
    defer events.deinit(gpa);
    var flash_buf: [160]u8 = undefined;
    var flash: []const u8 = "";
    var quit = false;
    var idle_after_finish: usize = 0;
    var meter = Meter{};
    var meter_ticks: usize = 0;
    var eq_open = false;
    var eq_band: usize = 0;
    while (!quit) {
        try player.tick();
        try feed.pump(&player);
        if (feed.scan) |sc| if (sc.takeProblem()) |p| {
            defer gpa.free(p);
            flash = flash_buf[0..@min(p.len, flash_buf.len)];
            @memcpy(flash_buf[0..flash.len], p[0..flash.len]);
        };
        events.clearRetainingCapacity();
        try player.takeEvents(&events);
        for (events.items) |e| switch (e) {
            .load_failed => |i| flash = std.fmt.bufPrint(&flash_buf, "cannot load {s}", .{player.queue.items[i].title}) catch "",
            else => {},
        };
        meter_ticks += 1;
        if (meter_ticks % 100 == 0) saveState(&saved, &player, engine, source_key);
        meter.push(engine.peak_l.swap(0, .monotonic), engine.peak_r.swap(0, .monotonic));
        if (eq_open) {
            try drawEq(ctx, engine, eq_band);
        } else {
            try drawStatus(ctx, &player, flash, &meter, engine.volume(), meter_ticks, if (svc) |sv| sv.session.signedIn() else false);
        }
        if (player.state().finished and !feed.busy()) {
            idle_after_finish += 1;
            if (idle_after_finish > 2) break;
        }
        if (tty) |*t| {
            if (t.readKey(50)) |k| {
                defer saveState(&saved, &player, engine, source_key);
                flash = "";
                if (eq_open) switch (k) {
                    .quit => quit = true,
                    .escape => {
                        eq_open = false;
                        try ctx.out.writeAll("\r\x1b[J");
                    },
                    .left => eq_band = (eq_band + core.eq.bands - 1) % core.eq.bands,
                    .right => eq_band = (eq_band + 1) % core.eq.bands,
                    .up => engine.eq.set(eq_band, engine.eq.get(eq_band) + 1),
                    .down => engine.eq.set(eq_band, engine.eq.get(eq_band) - 1),
                    .char => |ch| switch (ch) {
                        'e' => {
                            eq_open = false;
                            try ctx.out.writeAll("\r\x1b[J");
                        },
                        '0' => for (0..core.eq.bands) |i| engine.eq.set(i, 0),
                        'q' => quit = true,
                        else => {},
                    },
                } else switch (k) {
                    .quit, .escape => quit = true,
                    .right => try player.seekBy(true),
                    .up => engine.setVolume(@min(100, engine.volume() + 5)),
                    .down => engine.setVolume(engine.volume() -| 5),
                    .left => try player.seekBy(false),
                    .char => |ch| switch (ch) {
                        ' ' => player.togglePause(),
                        'n' => try player.next(),
                        'p' => try player.previous(),
                        's' => player.setShuffle(!player.shuffle),
                        'r' => player.cycleRepeat(),
                        'm' => {
                            if (stack == null) {
                                if (svc == null) svc = try services.Services.create(ctx);
                                if (!svc.?.session.signedIn()) {
                                    flash = "sign in to mix (press i)";
                                } else {
                                    player.log = &svc.?.log;
                                    stack = try MixStack.create(ctx, svc.?, store, chance_value);
                                    player.mixer = stack.?.mgr;
                                    player.chance = &stack.?.chance;
                                }
                            }
                            if (stack != null) player.setMixing(!player.mix_on);
                        },
                        '+', '=' => if (player.chance) |c| {
                            c.value = @min(1.0, @round((c.value + 0.05) * 20) / 20);
                            player.dirty = true;
                        },
                        '-' => if (player.chance) |c| {
                            c.value = @max(0.0, @round((c.value - 0.05) * 20) / 20);
                            player.dirty = true;
                        },
                        'l' => if (svc) |sv| {
                            const lines = try sv.log.tail(gpa, 5);
                            defer {
                                for (lines) |l| gpa.free(l);
                                gpa.free(lines);
                            }
                            try ctx.out.writeAll("\n\n\n\n");
                            for (lines) |l| try ctx.out.print("\r\x1b[K{s}\n", .{l});
                            try ctx.out.writeAll("\n\n\n");
                        },
                        'e' => {
                            eq_open = true;
                            try ctx.out.writeAll("\r\x1b[J");
                        },
                        'i' => {
                            if (svc != null and svc.?.session.signedIn()) {
                                flash = "already signed in";
                            } else {
                                tty.?.leave();
                                try ctx.out.writeAll("\x1b[2J\x1b[H");
                                try ctx.out.flush();
                                const rc = cmd_auth.login(ctx, &.{}) catch 1;
                                if (svc) |sv| sv.destroy();
                                svc = try services.Services.create(ctx);
                                player.log = &svc.?.log;
                                tty = term_mod.Term.enter() catch null;
                                try ctx.out.writeAll("\x1b[2J\x1b[H");
                                if (rc != 0) flash = "sign-in failed";
                            }
                        },
                        'o' => {
                            try ctx.out.writeAll("\r\x1b[J");
                            const picked = chooseSource(ctx, svc.?, &player) catch |e| blk: {
                                if (e == error.Quit) quit = true;
                                break :blk null;
                            };
                            if (picked) |src| {
                                pending_switch = src;
                                quit = true;
                            } else {
                                try ctx.out.writeAll("\x1b[2J\x1b[H");
                            }
                        },
                        'q' => quit = true,
                        else => {},
                    },
                }
            }
        } else {
            try ctx.io.sleep(.fromMilliseconds(50), .awake);
        }
    }
    saveState(&saved, &player, engine, source_key);
    if (eq_open or pending_switch != null) try ctx.out.writeAll("\r\x1b[J");
    player.stop();
    if (pending_switch == null) try ctx.out.writeAll("\n\n\n\n");
    if (stack) |st| if (st.busy() and pending_switch == null) {
        try ctx.out.flush();
        if (tty) |*t| t.leave();
        std.process.exit(0);
    };
    return 0;
}

test "options" {
    const gpa = std.testing.allocator;
    const o = try parseOptions(gpa, &.{ "a.mp3", "--shuffle", "--repeat", "all", "--mix-chance", "0.5", "dir" });
    defer gpa.free(o.items);
    try std.testing.expect(o.shuffle);
    try std.testing.expectEqual(core.player.Repeat.all, o.repeat);
    try std.testing.expectEqual(@as(?f64, 0.5), o.mix_chance);
    try std.testing.expectEqual(@as(usize, 2), o.items.len);
    try std.testing.expectError(error.UnknownFlag, parseOptions(gpa, &.{"--nope"}));
    try std.testing.expectError(error.InvalidValue, parseOptions(gpa, &.{ "--repeat", "x" }));
}

test "folders expand recursively, sorted" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var out: std.ArrayList([]u8) = .empty;
    defer {
        for (out.items) |x| gpa.free(x);
        out.deinit(gpa);
    }
    try expandItems(gpa, io, &.{"test/fixtures"}, &out);
    try std.testing.expect(out.items.len >= 6);
    try std.testing.expect(std.mem.lessThan(u8, out.items[0], out.items[1]));
}
