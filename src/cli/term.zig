const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;
const core_c = @import("plastiq_core").c;

pub const Key = union(enum) {
    char: u8,
    left,
    right,
    up,
    down,
    quit,
    escape,
};

const win = struct {
    const Handle = *anyopaque;
    const Coord = extern struct { x: i16, y: i16 };
    const Rect = extern struct { left: i16, top: i16, right: i16, bottom: i16 };
    const BufferInfo = extern struct { size: Coord, cursor: Coord, attrs: u16, window: Rect, max: Coord };
    extern "kernel32" fn GetConsoleScreenBufferInfo(h: Handle, info: *BufferInfo) callconv(.winapi) i32;
    extern "kernel32" fn GetConsoleOutputCP() callconv(.winapi) u32;
    extern "kernel32" fn SetConsoleOutputCP(cp: u32) callconv(.winapi) i32;
    const std_error: u32 = 0xFFFFFFF4;
    extern "kernel32" fn GetStdHandle(n: u32) callconv(.winapi) ?Handle;
    extern "kernel32" fn GetConsoleMode(h: Handle, mode: *u32) callconv(.winapi) i32;
    extern "kernel32" fn SetConsoleMode(h: Handle, mode: u32) callconv(.winapi) i32;
    extern "kernel32" fn WaitForSingleObject(h: Handle, ms: u32) callconv(.winapi) u32;
    extern "kernel32" fn ReadFile(h: Handle, buf: [*]u8, n: u32, read: *u32, ov: ?*anyopaque) callconv(.winapi) i32;
    const std_input: u32 = 0xFFFFFFF6;
    const std_output: u32 = 0xFFFFFFF5;
    const enable_processed_input: u32 = 0x1;
    const enable_line_input: u32 = 0x2;
    const enable_echo_input: u32 = 0x4;
    const enable_virtual_terminal_input: u32 = 0x200;
    const enable_processed_output: u32 = 0x1;
    const enable_virtual_terminal_processing: u32 = 0x4;
};

const WinTerm = struct {
    in: ?win.Handle = null,
    out: ?win.Handle = null,
    saved_in: u32 = 0,
    saved_out: u32 = 0,

    pub fn enter() !WinTerm {
        const hin = win.GetStdHandle(win.std_input) orelse return error.NotATerminal;
        const hout = win.GetStdHandle(win.std_output) orelse return error.NotATerminal;
        var in_mode: u32 = 0;
        var out_mode: u32 = 0;
        if (win.GetConsoleMode(hin, &in_mode) == 0) return error.NotATerminal;
        _ = win.GetConsoleMode(hout, &out_mode);
        const new_in = (in_mode & ~(win.enable_line_input | win.enable_echo_input | win.enable_processed_input)) | win.enable_virtual_terminal_input;
        if (win.SetConsoleMode(hin, new_in) == 0) return error.NotATerminal;
        _ = win.SetConsoleMode(hout, out_mode | win.enable_processed_output | win.enable_virtual_terminal_processing);
        return .{ .in = hin, .out = hout, .saved_in = in_mode, .saved_out = out_mode };
    }

    pub fn leave(self: *WinTerm) void {
        if (self.in) |h| _ = win.SetConsoleMode(h, self.saved_in);
        if (self.out) |h| _ = win.SetConsoleMode(h, self.saved_out);
        self.in = null;
        self.out = null;
    }

    pub fn readKey(self: *WinTerm, timeout_ms: i32) ?Key {
        const h = self.in orelse return null;
        if (win.WaitForSingleObject(h, @intCast(@max(timeout_ms, 0))) != 0) return null;
        var buf: [8]u8 = undefined;
        var n: u32 = 0;
        if (win.ReadFile(h, &buf, buf.len, &n, null) == 0 or n == 0) return null;
        return parseKey(buf[0..n]);
    }
};

const PosixTerm = struct {
    saved: ?*anyopaque = null,

    pub fn enter() !PosixTerm {
        const saved = core_c.pq_tty_raw() orelse return error.NotATerminal;
        return .{ .saved = saved };
    }

    pub fn leave(self: *PosixTerm) void {
        if (self.saved) |sv| core_c.pq_tty_restore(sv);
        self.saved = null;
    }

    pub fn readKey(self: *PosixTerm, timeout_ms: i32) ?Key {
        _ = self;
        var fds = [_]posix.pollfd{.{ .fd = posix.STDIN_FILENO, .events = posix.POLL.IN, .revents = 0 }};
        const ready = posix.poll(&fds, timeout_ms) catch return null;
        if (ready == 0) return null;
        var buf: [8]u8 = undefined;
        const n = posix.read(posix.STDIN_FILENO, &buf) catch return null;
        if (n == 0) return null;
        return parseKey(buf[0..n]);
    }
};

pub fn cols() i32 {
    if (builtin.os.tag != .windows) return core_c.pq_tty_cols();
    const h = win.GetStdHandle(win.std_output) orelse return 0;
    var info: win.BufferInfo = undefined;
    if (win.GetConsoleScreenBufferInfo(h, &info) == 0) return 0;
    return @as(i32, info.window.right) - @as(i32, info.window.left) + 1;
}

pub fn setupConsole() u32 {
    if (builtin.os.tag != .windows) return 0;
    const prev = win.GetConsoleOutputCP();
    _ = win.SetConsoleOutputCP(65001);
    for ([_]u32{ win.std_output, win.std_error }) |id| {
        const h = win.GetStdHandle(id) orelse continue;
        var mode: u32 = 0;
        if (win.GetConsoleMode(h, &mode) == 0) continue;
        _ = win.SetConsoleMode(h, mode | win.enable_processed_output | win.enable_virtual_terminal_processing);
    }
    return prev;
}

/// The console's code page is shared with other programs, which can change it while we run.
pub fn keepUtf8() void {
    if (builtin.os.tag != .windows) return;
    _ = win.SetConsoleOutputCP(65001);
}

pub fn restoreConsole(prev: u32) void {
    if (builtin.os.tag != .windows or prev == 0) return;
    _ = win.SetConsoleOutputCP(prev);
}

pub const Term = if (builtin.os.tag == .windows) WinTerm else PosixTerm;

pub fn parseKey(bytes: []const u8) ?Key {
    if (bytes.len == 0) return null;
    if (bytes[0] == 0x03) return .quit;
    if (bytes[0] == 0x1b) {
        if (bytes.len >= 3 and bytes[1] == '[') {
            return switch (bytes[2]) {
                'C' => .right,
                'D' => .left,
                'A' => .up,
                'B' => .down,
                else => null,
            };
        }
        if (bytes.len == 1) return .escape;
        return null;
    }
    return .{ .char = bytes[0] };
}

test "parse keys" {
    try std.testing.expectEqual(Key.right, parseKey("\x1b[C").?);
    try std.testing.expectEqual(Key.left, parseKey("\x1b[D").?);
    try std.testing.expectEqual(Key.quit, parseKey("\x03").?);
    try std.testing.expectEqual(@as(u8, ' '), parseKey(" ").?.char);
    try std.testing.expectEqual(Key.escape, parseKey("\x1b").?);
}
