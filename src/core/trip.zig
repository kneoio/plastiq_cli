//! A phone's GPS readings for testing the vibe without a phone: typed by hand,
//! or one built-in drive from Lisbon to Leiria.
const std = @import("std");

pub const Fix = struct {
    lat: f64,
    lon: f64,
    /// Null when the phone would have none.
    speed_kmh: ?f64 = null,
};

const Leg = struct {
    /// Where the leg ends.
    lat: f64,
    lon: f64,
    name: []const u8,
    minutes: f64,
    speed_kmh: f64,
    /// No GPS on this leg: nothing is sent.
    lost: bool = false,
};

const start_lat = 38.7139;
const start_lon = -9.1394;

const legs = [_]Leg{
    .{ .lat = 38.7600, .lon = -9.1565, .name = "Lisbon city", .minutes = 12, .speed_kmh = 18 },
    .{ .lat = 38.7600, .lon = -9.1565, .name = "stopped in Lisbon", .minutes = 4, .speed_kmh = 0 },
    .{ .lat = 38.8970, .lon = -9.0390, .name = "A1 to Alverca", .minutes = 12, .speed_kmh = 90 },
    .{ .lat = 38.9550, .lon = -8.9890, .name = "A1 to Vila Franca de Xira", .minutes = 5, .speed_kmh = 100 },
    .{ .lat = 39.1340, .lon = -8.8960, .name = "A1 to Aveiras", .minutes = 11, .speed_kmh = 118 },
    .{ .lat = 39.1340, .lon = -8.8960, .name = "service area at Aveiras", .minutes = 8, .speed_kmh = 0 },
    .{ .lat = 39.2360, .lon = -8.6850, .name = "A1 to Santarem", .minutes = 12, .speed_kmh = 120 },
    .{ .lat = 39.4790, .lon = -8.5940, .name = "towards Torres Novas", .minutes = 15, .speed_kmh = 115, .lost = true },
    .{ .lat = 39.6300, .lon = -8.6730, .name = "A1 to Fatima", .minutes = 11, .speed_kmh = 110 },
    .{ .lat = 39.7380, .lon = -8.7950, .name = "towards Leiria", .minutes = 12, .speed_kmh = 95 },
    .{ .lat = 39.7443, .lon = -8.8072, .name = "Leiria city", .minutes = 8, .speed_kmh = 14 },
};

pub const Point = struct {
    /// Null while the GPS is lost.
    fix: ?Fix,
    name: []const u8,
};

/// Where the car is `seconds` after it left; past the end it stands in Leiria.
pub fn at(seconds: f64) Point {
    var lat: f64 = start_lat;
    var lon: f64 = start_lon;
    var left = @max(seconds, 0);
    for (legs) |leg| {
        const length = leg.minutes * 60;
        if (left < length) {
            if (leg.lost) return .{ .fix = null, .name = leg.name };
            const part = left / length;
            return .{ .name = leg.name, .fix = .{
                .lat = lat + (leg.lat - lat) * part,
                .lon = lon + (leg.lon - lon) * part,
                .speed_kmh = leg.speed_kmh,
            } };
        }
        left -= length;
        lat = leg.lat;
        lon = leg.lon;
    }
    return .{ .name = "arrived in Leiria", .fix = .{ .lat = lat, .lon = lon, .speed_kmh = 0 } };
}

/// "lat lon [speed in km/h]", separated by spaces or commas.
pub fn parse(text: []const u8) !Fix {
    var it = std.mem.tokenizeAny(u8, text, " ,\t");
    const lat = try std.fmt.parseFloat(f64, it.next() orelse return error.BadFix);
    const lon = try std.fmt.parseFloat(f64, it.next() orelse return error.BadFix);
    const speed: ?f64 = if (it.next()) |s| try std.fmt.parseFloat(f64, s) else null;
    if (it.next() != null) return error.BadFix;
    if (!(@abs(lat) <= 90 and @abs(lon) <= 180)) return error.BadFix;
    if (speed) |s| if (!(s >= 0 and s < 1000)) return error.BadFix;
    return .{ .lat = lat, .lon = lon, .speed_kmh = speed };
}

/// The body jesoos takes: speed in metres a second, and how old the reading is.
pub fn body(buf: []u8, fix: Fix) ![]u8 {
    if (fix.speed_kmh) |s| {
        return std.fmt.bufPrint(buf, "{{\"lat\":{d:.5},\"lon\":{d:.5},\"speed\":{d:.2},\"ageSec\":0}}", .{ fix.lat, fix.lon, s / 3.6 });
    }
    return std.fmt.bufPrint(buf, "{{\"lat\":{d:.5},\"lon\":{d:.5},\"ageSec\":0}}", .{ fix.lat, fix.lon });
}

test "the drive starts slow, stops, loses GPS and ends in Leiria" {
    try std.testing.expectEqual(@as(f64, 18), at(0).fix.?.speed_kmh.?);
    try std.testing.expectEqual(@as(f64, 0), at(13 * 60).fix.?.speed_kmh.?);
    try std.testing.expectEqual(@as(?Fix, null), at(70 * 60).fix);
    const end = at(10 * 3600);
    try std.testing.expectEqualStrings("arrived in Leiria", end.name);
    try std.testing.expectApproxEqAbs(@as(f64, 39.7443), end.fix.?.lat, 0.0001);
}

test "typed readings" {
    const f = try parse("39.7443, -8.8072 50");
    try std.testing.expectEqual(@as(f64, -8.8072), f.lon);
    try std.testing.expectEqual(@as(f64, 50), f.speed_kmh.?);
    try std.testing.expectEqual(@as(?f64, null), (try parse("40 -8")).speed_kmh);
    try std.testing.expectError(error.BadFix, parse("91 0"));
    try std.testing.expectError(error.BadFix, parse("40"));
    try std.testing.expectError(error.BadFix, parse("40 -8 -1"));
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("{\"lat\":40.00000,\"lon\":-8.00000,\"speed\":10.00,\"ageSec\":0}", try body(&buf, .{ .lat = 40, .lon = -8, .speed_kmh = 36 }));
}
