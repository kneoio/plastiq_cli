//! The GPS reading of the Vibe screen: typed or emulated, sent to the running
//! vibe as a phone would. It sends on its own thread, so the keys never wait.
const std = @import("std");
const core = @import("plastiq_core");
const main = @import("main.zig");
const services = @import("services.zig");

const trip = core.trip;
/// Real seconds between two sends.
const send_every_ms = 20_000;
const step_ms = 100;
const factors = [_]u8{ 1, 5, 10 };

pub const State = struct {
    source: enum { off, typed, emulator } = .off,
    typed: trip.Fix = .{ .lat = 0, .lon = 0 },
    factor: usize = 0,
    /// Seconds the emulated car has driven.
    driven: f64 = 0,
    ticked: ?std.Io.Clock.Timestamp = null,
    sent: ?std.Io.Clock.Timestamp = null,
    /// Counts changes of source, so a late answer is not shown for a new one.
    turn: u32 = 0,
    result: []const u8 = "",

    fn restart(self: *State) void {
        self.sent = null;
        self.ticked = null;
        self.result = "";
        self.turn +%= 1;
    }

    pub fn toggleEmulator(self: *State) void {
        self.source = if (self.source == .emulator) .off else .emulator;
        self.driven = 0;
        self.restart();
    }

    pub fn nextFactor(self: *State) void {
        self.factor = (self.factor + 1) % factors.len;
    }

    /// Takes a typed "lat lon speed"; an empty line stops sending.
    pub fn enter(self: *State, text: []const u8) void {
        self.restart();
        self.source = .off;
        if (text.len == 0) return;
        self.typed = trip.parse(text) catch {
            self.result = "that is not \"lat lon speed\"";
            return;
        };
        self.source = .typed;
    }

    /// Moves the car and returns a reading when one is due.
    fn step(self: *State, now: std.Io.Clock.Timestamp) ?trip.Fix {
        if (self.source == .off) return null;
        if (self.ticked) |t| {
            self.driven += @as(f64, @floatFromInt(t.durationTo(now).raw.toMilliseconds())) / 1000 * @as(f64, @floatFromInt(factors[self.factor]));
        }
        self.ticked = now;
        if (self.sent) |s| if (s.durationTo(now).raw.toMilliseconds() < send_every_ms) return null;
        const fix = switch (self.source) {
            .typed => self.typed,
            .emulator => trip.at(self.driven).fix orelse return null,
            .off => return null,
        };
        self.sent = now;
        return fix;
    }

    /// The drive's progress; null without one, as a typed position has no destination.
    pub fn progress(self: *const State) ?trip.Progress {
        return if (self.source == .emulator) trip.progress(self.driven) else null;
    }

    /// The line shown on the screen.
    pub fn line(self: *const State, arena: std.mem.Allocator) ![]const u8 {
        var out: std.Io.Writer.Allocating = .init(arena);
        const w = &out.writer;
        switch (self.source) {
            .off => try w.writeAll("GPS off"),
            .typed => {
                try w.writeAll("GPS typed: ");
                try reading(w, self.typed);
            },
            .emulator => {
                const p = trip.at(self.driven);
                const minutes: u64 = @intFromFloat(self.driven / 60);
                try w.print("GPS Lisbon-Leiria x{d}, {d} min, {s}: ", .{ factors[self.factor], minutes, p.name });
                if (p.fix) |f| try reading(w, f) else try w.writeAll("GPS lost, nothing is sent");
            },
        }
        if (self.result.len > 0) try w.print("  [{s}]", .{self.result});
        return out.written();
    }

    fn reading(w: *std.Io.Writer, f: trip.Fix) !void {
        try w.print("{d:.4} {d:.4}", .{ f.lat, f.lon });
        if (f.speed_kmh) |s| try w.print(" {d:.0} km/h", .{s});
    }
};

pub const Gps = struct {
    ctx: *main.Ctx,
    svc: *services.Services,
    mutex: std.Io.Mutex = .init,
    state: State = .{},
    /// A paused vibe gets no readings and the emulated car waits.
    paused: std.atomic.Value(bool) = .init(false),
    quit: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,

    pub fn lock(self: *Gps) *State {
        self.mutex.lockUncancelable(self.ctx.io);
        return &self.state;
    }

    pub fn unlock(self: *Gps) void {
        self.mutex.unlock(self.ctx.io);
    }

    pub fn run(self: *Gps) void {
        while (!self.quit.load(.acquire)) {
            self.tick();
            self.ctx.io.sleep(.fromMilliseconds(step_ms), .awake) catch {};
        }
    }

    fn tick(self: *Gps) void {
        const state = self.lock();
        if (self.paused.load(.acquire)) {
            state.ticked = null;
            return self.unlock();
        }
        const due = state.step(std.Io.Clock.Timestamp.now(self.ctx.io, .awake));
        const turn = state.turn;
        self.unlock();
        const result = self.send(due orelse return);
        const after = self.lock();
        defer self.unlock();
        if (after.turn == turn) after.result = result;
    }

    fn send(self: *Gps, fix: trip.Fix) []const u8 {
        var arena = std.heap.ArenaAllocator.init(self.ctx.gpa);
        defer arena.deinit();
        const token = (self.svc.session.accessTokenOwned(arena.allocator()) catch return "not sent") orelse return "not sent: sign in";
        var api = core.party.Api{ .gpa = self.ctx.gpa, .http = self.svc.http, .base = self.svc.loaded.effective.jesoos_base };
        api.location(token, fix) catch return switch (api.status) {
            404 => "refused: no vibe is running",
            401 => "refused: sign in again",
            else => "not sent",
        };
        return "sent";
    }

    pub fn stop(self: *Gps) void {
        self.quit.store(true, .release);
        if (self.thread) |t| t.join();
    }
};
