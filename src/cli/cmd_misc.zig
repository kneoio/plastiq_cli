const std = @import("std");
const main = @import("main.zig");

const kinds = [_][]const u8{ "pcm", "cloud", "mixes" };

pub fn cache(ctx: *main.Ctx, args: []const []const u8) !u8 {
    if (args.len == 0 or !std.mem.eql(u8, args[0], "clear") or args.len > 2) {
        try ctx.err.writeAll("usage: plastiq cache clear [pcm|cloud|mixes]\n");
        return 2;
    }
    if (args.len == 2) {
        var ok = false;
        for (kinds) |k| if (std.mem.eql(u8, k, args[1])) {
            ok = true;
        };
        if (!ok) {
            try ctx.err.print("plastiq: unknown cache '{s}'\n", .{args[1]});
            return 2;
        }
    }
    for (kinds) |k| {
        if (args.len == 2 and !std.mem.eql(u8, k, args[1])) continue;
        const p = try std.fs.path.join(ctx.gpa, &.{ ctx.dirs.cache, k });
        defer ctx.gpa.free(p);
        std.Io.Dir.cwd().deleteTree(ctx.io, p) catch |e| {
            try ctx.err.print("plastiq: cannot clear {s}: {s}\n", .{ k, @errorName(e) });
            return 1;
        };
    }
    return 0;
}

pub fn log(ctx: *main.Ctx, args: []const []const u8) !u8 {
    var follow = false;
    for (args) |a| {
        if (std.mem.eql(u8, a, "-f")) {
            follow = true;
        } else {
            try ctx.err.writeAll("usage: plastiq log [-f]\n");
            return 2;
        }
    }
    const path = try std.fs.path.join(ctx.gpa, &.{ ctx.dirs.state, "mix.log" });
    defer ctx.gpa.free(path);
    var offset: u64 = 0;
    while (true) {
        const f = std.Io.Dir.cwd().openFile(ctx.io, path, .{}) catch |e| switch (e) {
            error.FileNotFound => {
                if (!follow) return 0;
                try ctx.io.sleep(.fromMilliseconds(500), .awake);
                continue;
            },
            else => return e,
        };
        defer f.close(ctx.io);
        const len = try f.length(ctx.io);
        if (len < offset) offset = 0;
        if (len > offset) {
            const buf = try ctx.gpa.alloc(u8, @intCast(len - offset));
            defer ctx.gpa.free(buf);
            const n = try f.readPositionalAll(ctx.io, buf, offset);
            try ctx.out.writeAll(buf[0..n]);
            try ctx.out.flush();
            offset += n;
        }
        if (!follow) return 0;
        try ctx.io.sleep(.fromMilliseconds(500), .awake);
    }
}
