const std = @import("std");
const core = @import("plastiq_core");
const main = @import("main.zig");

pub fn run(ctx: *main.Ctx, args: []const []const u8) !u8 {
    if (args.len == 0) return usage(ctx);
    const sub = args[0];
    const cfg_path = try ctx.dirs.configFile(ctx.gpa);
    defer ctx.gpa.free(cfg_path);

    if (std.mem.eql(u8, sub, "path")) {
        try ctx.out.print("{s}\n", .{cfg_path});
        return 0;
    }
    if (std.mem.eql(u8, sub, "show")) {
        var loaded = core.config.load(ctx.gpa, ctx.io, cfg_path, ctx.env) catch |e| {
            try ctx.err.print("plastiq: cannot read config: {s}\n", .{@errorName(e)});
            return 1;
        };
        defer loaded.deinit();
        const c = loaded.effective;
        if (ctx.global.json) {
            try core.config.write(c, ctx.out);
        } else {
            try ctx.out.print("datanest_base = {s}\nkeycloak_base = {s}\nauth_client_id = {s}\nuser_agent = {s}\nmix_chance = {d}\ncloud_cache_limit = {d}\npcm_cache_limit = {d}\n", .{
                c.datanest_base, c.keycloak_base, c.auth_client_id, c.user_agent, c.mix_chance, c.cloud_cache_limit, c.pcm_cache_limit,
            });
        }
        return 0;
    }
    if (std.mem.eql(u8, sub, "set")) {
        if (args.len != 3) return usage(ctx);
        var loaded = core.config.load(ctx.gpa, ctx.io, cfg_path, ctx.env) catch |e| {
            try ctx.err.print("plastiq: cannot read config: {s}\n", .{@errorName(e)});
            return 1;
        };
        defer loaded.deinit();
        var c = loaded.file;
        core.config.set(loaded.arena.allocator(), &c, args[1], args[2]) catch |e| switch (e) {
            error.UnknownKey => {
                try ctx.err.print("plastiq: unknown key '{s}'\n", .{args[1]});
                return 2;
            },
            error.InvalidValue => {
                try ctx.err.print("plastiq: invalid value for '{s}'\n", .{args[1]});
                return 2;
            },
            else => return e,
        };
        core.config.save(ctx.gpa, ctx.io, ctx.dirs.config, cfg_path, c) catch |e| {
            try ctx.err.print("plastiq: cannot write config: {s}\n", .{@errorName(e)});
            return 1;
        };
        return 0;
    }
    return usage(ctx);
}

fn usage(ctx: *main.Ctx) !u8 {
    try ctx.err.writeAll("usage: plastiq config show|path|set <key> <value>\n");
    return 2;
}
