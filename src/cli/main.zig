const std = @import("std");
const builtin = @import("builtin");
const core = @import("plastiq_core");
const args_mod = @import("args.zig");
const cmd_config = @import("cmd_config.zig");
const cmd_play = @import("cmd_play.zig");
const term = @import("term.zig");
const cmd_auth = @import("cmd_auth.zig");
const cmd_library = @import("cmd_library.zig");
const cmd_misc = @import("cmd_misc.zig");
const vibe_screen = @import("vibe_screen.zig");

pub const Ctx = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    dirs: core.paths.Dirs,
    global: args_mod.Global,
    out: *std.Io.Writer,
    err: *std.Io.Writer,
};

const usage =
    \\usage: plastiq [command]
    \\
    \\  plastiq               choose what to play: your songs, a folder or a party
    \\  plastiq play [path]   play a folder or file; "plastiq play mixpla" for your songs
    \\  plastiq login | logout | whoami
    \\  plastiq library       list your Mixpla songs
    \\  plastiq log | cache clear | config
    \\
    \\while playing: space pause, n/p skip, up/down volume, q quit
    \\more: plastiq help play
    \\
;

const play_usage =
    \\usage: plastiq play [folder|file|mixpla|mixpla:<slug>]... [options]
    \\
    \\  --no-mix              play without mixing (mixing is on when signed in)
    \\  --mix-chance 0.7      how often songs are mixed
    \\  --shuffle             shuffle the songs
    \\  --autoplay            start playing at once (default: start paused, space plays)
    \\  --repeat off|all|one
    \\  --tempo slow,medium,fast  --mood m  --genre g   filter Mixpla songs
    \\
    \\keys: space pause, n/p skip, left/right seek, up/down volume, s shuffle, r repeat,
    \\      m mixing, +/- mix chance, e equalizer, o open source, l mix log, esc or q quit
    \\
;

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const io = init.io;

    var out_buf: [4096]u8 = undefined;
    var err_buf: [1024]u8 = undefined;
    var out_w = std.Io.File.stdout().writer(io, &out_buf);
    var err_w = std.Io.File.stderr().writer(io, &err_buf);
    const out = &out_w.interface;
    const err = &err_w.interface;
    defer out.flush() catch {};
    defer err.flush() catch {};
    const prev_cp = term.setupConsole();
    defer term.restoreConsole(prev_cp);

    const argv = try init.minimal.args.toSlice(init.arena.allocator());
    const parsed = try args_mod.parse(gpa, argv[1..]);
    defer gpa.free(parsed.rest);

    const dirs = core.paths.Dirs.resolve(gpa, init.environ_map, builtin.os.tag) catch |e| {
        try err.print("plastiq: cannot resolve directories: {s}\n", .{@errorName(e)});
        return 1;
    };
    defer dirs.deinit(gpa);

    var ctx = Ctx{
        .gpa = gpa,
        .io = io,
        .env = init.environ_map,
        .dirs = dirs,
        .global = parsed.global,
        .out = out,
        .err = err,
    };

    if (parsed.rest.len == 0) return cmd_play.run(&ctx, &.{});
    const cmd = parsed.rest[0];
    if (std.mem.eql(u8, cmd, "help") or std.mem.eql(u8, cmd, "--help") or std.mem.eql(u8, cmd, "-h")) {
        if (parsed.rest.len > 1 and std.mem.eql(u8, parsed.rest[1], "play")) {
            try out.writeAll(play_usage);
        } else try out.writeAll(usage);
        return 0;
    }
    const rest = parsed.rest[1..];
    if (std.mem.eql(u8, cmd, "config")) return cmd_config.run(&ctx, rest);
    if (std.mem.eql(u8, cmd, "login")) {
        const rc = try cmd_auth.login(&ctx, rest);
        if (rc != 0) return rc;
        return cmd_play.run(&ctx, &.{});
    }
    if (std.mem.eql(u8, cmd, "logout")) return cmd_auth.logout(&ctx);
    if (std.mem.eql(u8, cmd, "whoami")) return cmd_auth.whoami(&ctx);
    if (std.mem.eql(u8, cmd, "library")) return cmd_library.run(&ctx, rest);
    if (std.mem.eql(u8, cmd, "log")) return cmd_misc.log(&ctx, rest);
    if (std.mem.eql(u8, cmd, "cache")) return cmd_misc.cache(&ctx, rest);
    if (std.mem.eql(u8, cmd, "play")) return cmd_play.run(&ctx, rest);
    try err.print("plastiq: unknown command '{s}'\n{s}", .{ cmd, usage });
    return 2;
}

test {
    _ = args_mod;
    _ = cmd_config;
    _ = cmd_play;
    _ = @import("scan.zig");
    _ = term;
    _ = cmd_auth;
    _ = cmd_library;
    _ = cmd_misc;
    _ = vibe_screen;
}
