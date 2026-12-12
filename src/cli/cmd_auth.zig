const std = @import("std");
const core = @import("plastiq_core");
const main = @import("main.zig");
const services = @import("services.zig");
const term = @import("term.zig");

pub const exit_signed_out: u8 = 4;

fn readLine(ctx: *main.Ctx, r: *std.Io.File.Reader, prompt: []const u8, out: *std.ArrayList(u8)) !bool {
    try ctx.out.writeAll(prompt);
    try ctx.out.flush();
    const line = r.interface.takeDelimiter('\n') catch return false;
    const l = line orelse return false;
    out.clearRetainingCapacity();
    try out.appendSlice(ctx.gpa, std.mem.trim(u8, l, " \t\r"));
    return out.items.len > 0;
}

pub fn login(ctx: *main.Ctx, args: []const []const u8) !u8 {
    const gpa = ctx.gpa;
    const svc = try services.Services.create(ctx);
    defer svc.destroy();
    var stdin_buf: [512]u8 = undefined;
    var stdin = std.Io.File.stdin().reader(ctx.io, &stdin_buf);
    var email: std.ArrayList(u8) = .empty;
    defer email.deinit(gpa);
    if (args.len > 0) {
        try email.appendSlice(gpa, args[0]);
    } else if (!try readLine(ctx, &stdin, "Email: ", &email)) {
        try ctx.err.writeAll("plastiq: email required\n");
        return 2;
    }
    svc.auth.requestCode(email.items) catch |e| {
        try ctx.err.print("plastiq: could not request a code: {s}\n", .{@errorName(e)});
        return 1;
    };
    try ctx.out.writeAll("A code was sent to your email.\n");
    var code: std.ArrayList(u8) = .empty;
    defer code.deinit(gpa);
    if (!try readLine(ctx, &stdin, "Code: ", &code)) {
        try ctx.err.writeAll("plastiq: code required\n");
        return 2;
    }
    svc.session.signIn(email.items, code.items) catch |e| switch (e) {
        error.AuthRejected => {
            try ctx.err.writeAll("plastiq: the code was wrong or has expired\n");
            return 1;
        },
        else => {
            try ctx.err.print("plastiq: sign-in failed: {s}\n", .{@errorName(e)});
            return 1;
        },
    };
    if (term.cols() > 0) {
        try ctx.out.writeAll("\x1b[2J\x1b[3J\x1b[H");
    } else {
        try ctx.out.writeAll("Signed in\n");
    }
    try ctx.out.flush();
    return 0;
}

pub fn logout(ctx: *main.Ctx) !u8 {
    const svc = try services.Services.create(ctx);
    defer svc.destroy();
    svc.session.signOut();
    try ctx.out.writeAll("Signed out\n");
    return 0;
}

pub fn whoami(ctx: *main.Ctx) !u8 {
    const svc = try services.Services.create(ctx);
    defer svc.destroy();
    const user = svc.session.username;
    if (ctx.global.json) {
        try ctx.out.print("{f}\n", .{std.json.fmt(.{ .signed_in = svc.session.signedIn(), .username = user }, .{})});
    } else if (svc.session.signedIn()) {
        try ctx.out.print("{s}\n", .{user orelse "(unknown)"});
    } else {
        try ctx.out.writeAll("not signed in\n");
    }
    return if (svc.session.signedIn()) 0 else exit_signed_out;
}
