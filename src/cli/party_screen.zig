//! The party option of the source chooser: send a text file, show the answer.
const std = @import("std");
const core = @import("plastiq_core");
const main = @import("main.zig");
const services = @import("services.zig");

fn rejection(category: []const u8) []const u8 {
    const texts = std.StaticStringMap([]const u8).initComptime(.{
        .{ "not_event", "This doesn't describe a party or an event." },
        .{ "garbled", "The text can't be understood." },
        .{ "abusive", "The text contains abusive content." },
        .{ "illegal", "The text describes something illegal." },
        .{ "spam", "This looks like spam." },
        .{ "jailbreak", "The text tries to change how the party maker works." },
    });
    return texts.get(category) orelse "The script was not accepted.";
}

fn printList(w: *std.Io.Writer, title: []const u8, items: []const []const u8) !void {
    if (items.len == 0) return;
    try w.print("{s}:\n", .{title});
    for (items) |item| try w.print("  - {s}\n", .{item});
}

fn printAssessment(w: *std.Io.Writer, a: core.party.Assessment) !void {
    if (a.category) |c| {
        try w.print("{s}\n", .{rejection(c)});
    } else if (a.reason.len > 0) {
        try w.print("{s}\n", .{a.reason});
    }
    try printList(w, "Add", a.add);
    try printList(w, "Take out", a.remove);
}

fn failed(w: *std.Io.Writer, status: u16) !void {
    try w.writeAll(if (status == 413) "The script is too long.\n" else "Something went wrong, try again.\n");
}

/// Checks the script in `path` and starts the party when it is accepted.
/// Everything the user should read goes to `w`.
pub fn submit(ctx: *main.Ctx, svc: *services.Services, path: []const u8, w: *std.Io.Writer) !void {
    var arena_state = std.heap.ArenaAllocator.init(ctx.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const bytes = std.Io.Dir.cwd().readFileAlloc(ctx.io, path, arena, .limited(core.party.max_body + 1)) catch |e| {
        if (e == error.StreamTooLong) return w.writeAll("The script is too long.\n");
        return w.print("Cannot read the file: {s}\n", .{@errorName(e)});
    };
    // Notepad starts UTF-8 files with a byte order mark.
    const bom = "\xef\xbb\xbf";
    const raw = if (std.mem.startsWith(u8, bytes, bom)) bytes[bom.len..] else bytes;
    const text = std.mem.trim(u8, raw, " \t\r\n");
    if (text.len == 0) return w.writeAll("The file is empty.\n");
    if (!std.unicode.utf8ValidateSlice(text)) return w.writeAll("This is not a UTF-8 text file.\n");
    const body = core.party.assessBody(arena, text) catch |e| switch (e) {
        error.TooLong => return w.writeAll("The script is too long.\n"),
        else => return e,
    };

    const signed_out = "Sign in to start a party (run `plastiq login`).\n";
    const token = (svc.session.accessTokenOwned(arena) catch return failed(w, 0)) orelse return w.writeAll(signed_out);

    var api = core.party.Api{ .gpa = ctx.gpa, .http = svc.http, .base = svc.loaded.effective.jesoos_base };
    const assessment = api.assess(arena, token, body) catch return failed(w, api.status);
    try printAssessment(w, assessment);
    const ots_slug = (if (assessment.verdict == .allow) assessment.otsSlug else null) orelse
        return w.writeAll("Edit the file and choose it again.\n");

    // The check can take long enough for the token to run out.
    const start_token = (svc.session.accessTokenOwned(arena) catch return failed(w, 0)) orelse return w.writeAll(signed_out);
    var slug = core.party.newSlug(ctx.io);
    const started = api.start(arena, start_token, &slug, ots_slug) catch |e| retry: {
        if (e != error.HttpStatus or api.status != 409) return failed(w, api.status);
        slug = core.party.newSlug(ctx.io);
        break :retry api.start(arena, start_token, &slug, ots_slug) catch return failed(w, api.status);
    };

    try w.print("Your party is warming up: {s}\n", .{&slug});
    for (started.scenes) |scene| {
        try w.print("  {s} ({d} {s})\n", .{ scene.title, scene.entries, if (scene.entries == 1) "track" else "tracks" });
    }
}

/// Writes text to a raw terminal; the server's text must not drive the terminal.
pub fn writeRaw(w: *std.Io.Writer, text: []const u8) !void {
    for (text) |c| {
        if (c == '\n') {
            try w.writeAll("\r\n");
        } else if (c >= 0x20 and c != 0x7f) try w.writeByte(c);
    }
}

test "rejection texts" {
    try std.testing.expectEqualStrings("This looks like spam.", rejection("spam"));
    try std.testing.expectEqualStrings("The script was not accepted.", rejection("new_one"));
}

test "raw output drops escape sequences" {
    var buf: [32]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try writeRaw(&w, "a\x1b[2J\nb");
    try std.testing.expectEqualStrings("a[2J\r\nb", w.buffered());
}
