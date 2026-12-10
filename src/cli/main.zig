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
    \\usage: plastiq [--json] [-v] <command> [args]
    \\
    \\commands:
    \\  login [email] | logout | whoami
    \\  library [--tempo slow,medium,fast] [--mood m] [--genre g] | library get <slug>
    \\  play [folder|file|mixpla:all|mixpla:<slug>]... [--mix] [--mix-chance 0.7] [--shuffle] [--repeat off|all|one]
    \\        without a source, choose one: My Cloud (Mixpla) or a folder on this computer
    \\        keys: space pause, n/p next/previous, left/right seek, s shuffle, r repeat,
    \\        m mixing, +/- mix chance, l mix log, esc or q quit
    \\  log [-f] | cache clear [pcm|cloud|mixes]
    \\  config show|path|set <key> <value>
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

    if (parsed.rest.len == 0) {
        try err.writeAll(usage);
        return 2;
    }
    const cmd = parsed.rest[0];
    if (std.mem.eql(u8, cmd, "help") or std.mem.eql(u8, cmd, "--help") or std.mem.eql(u8, cmd, "-h")) {
        try out.writeAll(usage);
        return 0;
    }
    const rest = parsed.rest[1..];
    if (std.mem.eql(u8, cmd, "config")) return cmd_config.run(&ctx, rest);
    if (std.mem.eql(u8, cmd, "login")) return cmd_auth.login(&ctx, rest);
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
    _ = term;
    _ = cmd_auth;
    _ = cmd_library;
    _ = cmd_misc;
}
