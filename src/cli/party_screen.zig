//! The party option of the source chooser: start a party from a preset file.
//! A preset ({"scriptSlug": "...", "variables": {...}}) goes straight to the
//! server's start, without the assess step.
const std = @import("std");
const core = @import("plastiq_core");
const main = @import("main.zig");
const services = @import("services.zig");

fn failed(w: *std.Io.Writer, api: *const core.party.Api, what: []const u8) !void {
    switch (api.status) {
        0 => try w.writeAll("Something went wrong, try again.\n"),
        401 => try w.writeAll("Sign in again (run `plastiq login`).\n"),
        400, 409 => try w.print("The server refused the {s} ({d}): {s}\n", .{ what, api.status, api.error_text }),
        413 => try w.writeAll("The script is too long.\n"),
        else => try w.print("Something went wrong ({d}), try again.\n", .{api.status}),
    }
}

fn printPreset(w: *std.Io.Writer, p: core.party.Preset) !void {
    try w.print("Party: {s}\n", .{std.mem.trim(u8, p.scriptSlug, " \t\r\n")});
    var it = p.variables.map.iterator();
    var buf: [64]u8 = undefined;
    while (it.next()) |v| try w.print("  {s}: {s}\n", .{ core.party.readableName(&buf, v.key_ptr.*), v.value_ptr.* });
}

/// The values of a preset as a script for the DJ.
fn presetText(arena: std.mem.Allocator, p: core.party.Preset) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    try out.writer.print("{s}\n", .{std.mem.trim(u8, p.scriptSlug, " \t\r\n")});
    var it = p.variables.map.iterator();
    var buf: [64]u8 = undefined;
    while (it.next()) |v| try out.writer.print("{s}: {s}\n", .{ core.party.readableName(&buf, v.key_ptr.*), v.value_ptr.* });
    return out.written();
}

fn printList(w: *std.Io.Writer, title: []const u8, items: []const []const u8) !void {
    if (items.len == 0) return;
    try w.print("{s}:\n", .{title});
    for (items) |i| try w.print("  - {s}\n", .{i});
}

/// A started party: where its stream is, and who the DJ is.
pub const Running = struct {
    url: []u8,
    dj: []u8,
};

/// The user's text that tells the DJ what the party should be.
pub fn isScriptFile(path: []const u8) bool {
    return std.ascii.endsWithIgnoreCase(path, ".txt");
}

fn readFile(ctx: *main.Ctx, arena: std.mem.Allocator, path: []const u8, w: *std.Io.Writer) !?[]const u8 {
    const bytes = std.Io.Dir.cwd().readFileAlloc(ctx.io, path, arena, .limited(core.party.max_body + 1)) catch |e| {
        if (e == error.StreamTooLong) try w.writeAll("The file is too long.\n") else try w.print("Cannot read the file: {s}\n", .{@errorName(e)});
        return null;
    };
    // Notepad starts UTF-8 files with a byte order mark.
    const bom = "\xef\xbb\xbf";
    return if (std.mem.startsWith(u8, bytes, bom)) bytes[bom.len..] else bytes;
}

/// Starts the party from the file at `path`: a .txt script goes to the DJ
/// first, a .json preset is sent as it is. Everything the user should read
/// goes to `w`; null means the party did not start.
pub fn submit(ctx: *main.Ctx, svc: *services.Services, path: []const u8, w: *std.Io.Writer) !?Running {
    var arena_state = std.heap.ArenaAllocator.init(ctx.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const text = (try readFile(ctx, arena, path, w)) orelse return null;
    var preset: core.party.Preset = undefined;
    const as_script = isScriptFile(path);
    if (!as_script) {
        preset = core.party.parsePreset(arena, text) catch {
            try w.writeAll(
                \\This is not a party preset. It must look like
                \\{"scriptSlug": "birthday-party", "djId": "...", "variables": {"age": "30"}}
                \\
            );
            return null;
        };
        try printPreset(w, preset);
    }

    const signed_out = "Sign in to start a party (run `plastiq login`).\n";
    const token = (svc.session.accessTokenOwned(arena) catch return fail(w)) orelse return signedOut(w, signed_out);
    var api = core.party.Api{ .gpa = ctx.gpa, .http = svc.http, .base = svc.loaded.effective.jesoos_base };

    var dj_name: []const u8 = "";
    // A preset without a DJ goes through the DJ check too, with its values as the script.
    const check_text: ?[]const u8 = if (as_script) text else if (preset.djId.len == 0) try presetText(arena, preset) else null;
    if (check_text) |script| {
        const a = api.assess(arena, token, script) catch |e| {
            if (e == error.TooLong) try w.writeAll("The script is too long.\n") else try failed(w, &api, "script");
            return null;
        };
        switch (a.verdict) {
            .allow => {},
            .clarify => {
                try w.print("The DJ needs more.\n{s}\n", .{a.reason});
                try printList(w, "Add", a.add);
                try printList(w, "Take out", a.remove);
                return null;
            },
            .reject => {
                try w.print("The DJ did not accept the script{s}{s}.\n{s}\n", .{ if (a.category != null) ": " else "", a.category orelse "", a.reason });
                return null;
            },
        }
        const slug = if (as_script) a.scriptSlug orelse {
            try w.writeAll("The DJ accepted the script but named no party to start.\n");
            return null;
        } else preset.scriptSlug;
        if (a.djId.len == 0) {
            try w.writeAll("The DJ accepted the script but did not name itself.\n");
            return null;
        }
        preset = .{ .scriptSlug = slug, .djId = a.djId, .variables = if (as_script) a.details else preset.variables };
        dj_name = a.djName;
        try w.print("Accepted by the DJ {s}.\n", .{if (a.djName.len > 0) a.djName else a.djId});
        if (as_script) try printPreset(w, preset);
    }

    const started = api.start(arena, token, preset) catch {
        try failed(w, &api, "party");
        return null;
    };
    if (started.djName.len > 0) dj_name = started.djName;
    try w.print("\nYour party is starting ({s}):\n", .{started.status});
    for (started.scenes) |scene| {
        try w.print("  {s} ({d} {s})\n", .{ scene.title, scene.entries, if (scene.entries == 1) "track" else "tracks" });
    }

    // The agenda build can take long enough for the token to run out.
    const play_token = (svc.session.accessTokenOwned(arena) catch return fail(w)) orelse return signedOut(w, signed_out);
    const playing = api.play(arena, play_token) catch {
        try failed(w, &api, "party");
        return null;
    };
    return .{ .url = try ctx.gpa.dupe(u8, playing.streamUrl), .dj = try ctx.gpa.dupe(u8, dj_name) };
}

fn fail(w: *std.Io.Writer) !?Running {
    try w.writeAll("Something went wrong, try again.\n");
    return null;
}

fn signedOut(w: *std.Io.Writer, text: []const u8) !?Running {
    try w.writeAll(text);
    return null;
}

/// Ends the user's running party on the server.
pub fn stop(ctx: *main.Ctx, svc: *services.Services, w: *std.Io.Writer) !void {
    var arena_state = std.heap.ArenaAllocator.init(ctx.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const token = (svc.session.accessTokenOwned(arena) catch return w.writeAll("Something went wrong, try again.\n")) orelse
        return w.writeAll("Sign in to stop a party (run `plastiq login`).\n");
    var api = core.party.Api{ .gpa = ctx.gpa, .http = svc.http, .base = svc.loaded.effective.jesoos_base };
    api.stop(arena, token) catch return failed(w, &api, "stop");
    try w.writeAll("The party is stopped.\n");
}

/// The party playlist now, or null when it cannot be read.
pub fn playlist(ctx: *main.Ctx, svc: *services.Services, arena: std.mem.Allocator, url: []const u8) ?core.party_timeline.Timeline {
    var api = core.party.Api{ .gpa = ctx.gpa, .http = svc.http, .base = svc.loaded.effective.jesoos_base };
    const text = api.playlist(arena, url) catch return null;
    return core.party_timeline.parse(arena, text) catch null;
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
