//! The party option of the source chooser: start a party from a preset file.
//! A preset ({"scriptSlug": "...", "variables": {...}}) goes straight to the
//! server's start, without the assess step.
const std = @import("std");
const core = @import("plastiq_core");
const main = @import("main.zig");
const services = @import("services.zig");

fn failed(w: *std.Io.Writer, api: *const core.party.Api) !void {
    switch (api.status) {
        0 => try w.writeAll("Something went wrong, try again.\n"),
        401 => try w.writeAll("Sign in again (run `plastiq login`).\n"),
        400, 409 => try w.print("The server refused the preset ({d}): {s}\n", .{ api.status, api.error_text }),
        else => try w.print("Something went wrong ({d}), try again.\n", .{api.status}),
    }
}

fn printPreset(w: *std.Io.Writer, p: core.party.Preset) !void {
    try w.print("Party: {s}\n", .{std.mem.trim(u8, p.scriptSlug, " \t\r\n")});
    var it = p.variables.map.iterator();
    var buf: [64]u8 = undefined;
    while (it.next()) |v| try w.print("  {s}: {s}\n", .{ core.party.readableName(&buf, v.key_ptr.*), v.value_ptr.* });
}

/// Starts the party in the preset file at `path` and shows its stream URL.
/// Everything the user should read goes to `w`.
pub fn submit(ctx: *main.Ctx, svc: *services.Services, path: []const u8, w: *std.Io.Writer) !void {
    var arena_state = std.heap.ArenaAllocator.init(ctx.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const bytes = std.Io.Dir.cwd().readFileAlloc(ctx.io, path, arena, .limited(core.party.max_body + 1)) catch |e| {
        if (e == error.StreamTooLong) return w.writeAll("The preset is too long.\n");
        return w.print("Cannot read the file: {s}\n", .{@errorName(e)});
    };
    // Notepad starts UTF-8 files with a byte order mark.
    const bom = "\xef\xbb\xbf";
    const text = if (std.mem.startsWith(u8, bytes, bom)) bytes[bom.len..] else bytes;
    const preset = core.party.parsePreset(arena, text) catch return w.writeAll(
        \\This is not a party preset. It must look like
        \\{"scriptSlug": "birthday-party", "variables": {"age": "30"}}
        \\
    );
    try printPreset(w, preset);

    const signed_out = "Sign in to start a party (run `plastiq login`).\n";
    const token = (svc.session.accessTokenOwned(arena) catch return w.writeAll("Something went wrong, try again.\n")) orelse
        return w.writeAll(signed_out);
    var api = core.party.Api{ .gpa = ctx.gpa, .http = svc.http, .base = svc.loaded.effective.jesoos_base };
    const started = api.start(arena, token, preset) catch return failed(w, &api);
    try w.print("\nYour party is starting ({s}):\n", .{started.status});
    for (started.scenes) |scene| {
        try w.print("  {s} ({d} {s})\n", .{ scene.title, scene.entries, if (scene.entries == 1) "track" else "tracks" });
    }

    // The agenda build can take long enough for the token to run out.
    const play_token = (svc.session.accessTokenOwned(arena) catch return w.writeAll("Something went wrong, try again.\n")) orelse
        return w.writeAll(signed_out);
    const playing = api.play(arena, play_token) catch return failed(w, &api);
    try w.print("\nStream: {s}\n", .{playing.streamUrl});
}

/// Writes text to a raw terminal; the server's text must not drive the terminal.
pub fn writeRaw(w: *std.Io.Writer, text: []const u8) !void {
    for (text) |c| {
        if (c == '\n') {
            try w.writeAll("\r\n");
        } else if (c >= 0x20 and c != 0x7f) try w.writeByte(c);
    }
}

test "raw output drops escape sequences" {
    var buf: [32]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try writeRaw(&w, "a\x1b[2J\nb");
    try std.testing.expectEqualStrings("a[2J\r\nb", w.buffered());
}
