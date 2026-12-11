const std = @import("std");
const pcm = @import("pcm.zig");

pub const bands = 10;
pub const freqs = [bands]f64{ 31, 62, 125, 250, 500, 1000, 2000, 4000, 8000, 16000 };
pub const max_db: i32 = 12;
const q = 1.414;

const Coef = struct { b0: f64, b1: f64, b2: f64, a1: f64, a2: f64 };
const State = struct { z1: f64 = 0, z2: f64 = 0 };

pub const Eq = struct {
    gains: [bands]std.atomic.Value(i32) = @splat(.init(0)),
    version: std.atomic.Value(u32) = .init(1),
    applied: u32 = 0,
    coefs: [bands]Coef = undefined,
    active: [bands]bool = @splat(false),
    state: [bands][2]State = @splat(.{ .{}, .{} }),

    pub fn set(self: *Eq, band: usize, db: i32) void {
        self.gains[band].store(std.math.clamp(db, -max_db, max_db), .monotonic);
        _ = self.version.fetchAdd(1, .release);
    }

    pub fn get(self: *const Eq, band: usize) i32 {
        return self.gains[band].load(.monotonic);
    }

    fn design(db: i32, f: f64) Coef {
        const a = std.math.pow(f64, 10.0, @as(f64, @floatFromInt(db)) / 40.0);
        const w0 = 2.0 * std.math.pi * f / @as(f64, pcm.rate);
        const alpha = @sin(w0) / (2.0 * q);
        const cw = @cos(w0);
        const a0 = 1.0 + alpha / a;
        return .{
            .b0 = (1.0 + alpha * a) / a0,
            .b1 = (-2.0 * cw) / a0,
            .b2 = (1.0 - alpha * a) / a0,
            .a1 = (-2.0 * cw) / a0,
            .a2 = (1.0 - alpha / a) / a0,
        };
    }

    fn refresh(self: *Eq) void {
        const v = self.version.load(.acquire);
        if (v == self.applied) return;
        for (0..bands) |i| {
            const db = self.get(i);
            self.active[i] = db != 0;
            self.coefs[i] = design(db, freqs[i]);
        }
        self.applied = v;
    }

    pub fn process(self: *Eq, buf: []i16) void {
        self.refresh();
        var any = false;
        for (self.active) |a| any = any or a;
        if (!any) return;
        var i: usize = 0;
        while (i + 1 < buf.len) : (i += 2) {
            var l: f64 = @floatFromInt(buf[i]);
            var r: f64 = @floatFromInt(buf[i + 1]);
            for (0..bands) |b| {
                if (!self.active[b]) continue;
                const c = self.coefs[b];
                const sl = &self.state[b][0];
                const yl = c.b0 * l + sl.z1;
                sl.z1 = c.b1 * l - c.a1 * yl + sl.z2;
                sl.z2 = c.b2 * l - c.a2 * yl;
                l = yl;
                const sr = &self.state[b][1];
                const yr = c.b0 * r + sr.z1;
                sr.z1 = c.b1 * r - c.a1 * yr + sr.z2;
                sr.z2 = c.b2 * r - c.a2 * yr;
                r = yr;
            }
            buf[i] = @intFromFloat(std.math.clamp(l, -32768.0, 32767.0));
            buf[i + 1] = @intFromFloat(std.math.clamp(r, -32768.0, 32767.0));
        }
    }
};

fn rms(buf: []const i16) f64 {
    var s: f64 = 0;
    for (buf) |v| s += @as(f64, @floatFromInt(v)) * @as(f64, @floatFromInt(v));
    return @sqrt(s / @as(f64, @floatFromInt(buf.len)));
}

test "flat is a bypass and a boost raises its band" {
    var eq = Eq{};
    var buf: [44100 * 2]i16 = undefined;
    for (0..44100) |i| {
        const v: i16 = @intFromFloat(8000.0 * @sin(2.0 * std.math.pi * 1000.0 * @as(f64, @floatFromInt(i)) / 44100.0));
        buf[i * 2] = v;
        buf[i * 2 + 1] = v;
    }
    var flat = buf;
    eq.process(&flat);
    try std.testing.expectEqualSlices(i16, &buf, &flat);
    eq.set(5, 12);
    var boosted = buf;
    eq.process(&boosted);
    const gain = rms(boosted[20000..]) / rms(buf[20000..]);
    try std.testing.expect(gain > 3.0 and gain < 5.0);
    eq.set(5, 0);
    eq.set(0, 12);
    eq.state = @splat(.{ .{}, .{} });
    var far = buf;
    eq.process(&far);
    const g2 = rms(far[20000..]) / rms(buf[20000..]);
    try std.testing.expect(g2 > 0.95 and g2 < 1.1);
}
