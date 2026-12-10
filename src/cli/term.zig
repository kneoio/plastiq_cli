const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;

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
    saved: ?posix.termios = null,

    pub fn enter() !PosixTerm {
        const fd = posix.STDIN_FILENO;
        const orig = try posix.tcgetattr(fd);
        var raw = orig;
        raw.lflag.ICANON = false;
        raw.lflag.ECHO = false;
        raw.lflag.ISIG = false;
        raw.cc[@intFromEnum(posix.V.MIN)] = 0;
        raw.cc[@intFromEnum(posix.V.TIME)] = 0;
        try posix.tcsetattr(fd, .FLUSH, raw);
        return .{ .saved = orig };
    }

    pub fn leave(self: *PosixTerm) void {
        if (self.saved) |s| posix.tcsetattr(posix.STDIN_FILENO, .FLUSH, s) catch {};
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
