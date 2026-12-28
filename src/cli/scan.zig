const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const audio_exts = [_][]const u8{ ".wav", ".mp3", ".flac", ".ogg", ".oga", ".opus", ".m4a", ".aac", ".wma", ".aif", ".aiff" };

pub fn isAudio(name: []const u8) bool {
    const ext = std.fs.path.extension(name);
    for (audio_exts) |e| if (std.ascii.eqlIgnoreCase(ext, e)) return true;
    return false;
}

const Child = struct {
    key: []u8,
    dir: bool,

    fn name(self: Child) []const u8 {
        return if (self.dir) self.key[0 .. self.key.len - 1] else self.key;
    }

    fn lessThan(_: void, a: Child, b: Child) bool {
        return std.mem.lessThan(u8, a.key, b.key);
    }
};

/// Walks folders on its own thread; songs come out in path order while it runs.
pub const Scan = struct {
    gpa: Allocator,
    io: Io,
    specs: []const []const u8,
    thread: std.Thread = undefined,
    mutex: Io.Mutex = .init,
    found: std.ArrayList([]u8) = .empty,
    problem: ?[]u8 = null,
    cancel: std.atomic.Value(bool) = .init(false),
    finished: std.atomic.Value(bool) = .init(false),

    pub fn start(gpa: Allocator, io: Io, specs: []const []const u8) !*Scan {
        const self = try gpa.create(Scan);
        errdefer gpa.destroy(self);
        const copy = try gpa.alloc([]const u8, specs.len);
        for (specs, copy) |s, *c| c.* = try gpa.dupe(u8, s);
        self.* = .{ .gpa = gpa, .io = io, .specs = copy };
        self.thread = try std.Thread.spawn(.{}, run, .{self});
        return self;
    }

    pub fn destroy(self: *Scan) void {
        self.cancel.store(true, .release);
        self.thread.join();
        for (self.found.items) |f| self.gpa.free(f);
        self.found.deinit(self.gpa);
        for (self.specs) |s| self.gpa.free(s);
        self.gpa.free(self.specs);
        if (self.problem) |p| self.gpa.free(p);
        self.gpa.destroy(self);
    }

    pub fn done(self: *const Scan) bool {
        return self.finished.load(.acquire);
    }

    /// Moves what was found since the last call to `out`; true when nothing more will come.
    pub fn take(self: *Scan, out: *std.ArrayList([]u8)) !bool {
        const last = self.done();
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try out.appendSlice(self.gpa, self.found.items);
        self.found.clearRetainingCapacity();
        return last;
    }

    /// The first folder that could not be read, once.
    pub fn takeProblem(self: *Scan) ?[]u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const p = self.problem;
        self.problem = null;
        return p;
    }

    fn run(self: *Scan) void {
        defer self.finished.store(true, .release);
        for (self.specs) |spec| {
            const st = Io.Dir.cwd().statFile(self.io, spec, .{}) catch |e| {
                self.report(spec, e);
                continue;
            };
            if (st.kind == .directory) self.walk(spec) else self.emit(spec);
        }
    }

    fn report(self: *Scan, path: []const u8, e: anyerror) void {
        const text = std.fmt.allocPrint(self.gpa, "cannot read {s}: {s}", .{ path, @errorName(e) }) catch return;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.problem == null) self.problem = text else self.gpa.free(text);
    }

    fn emit(self: *Scan, path: []const u8) void {
        const copy = self.gpa.dupe(u8, path) catch |e| return self.report(path, e);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.found.append(self.gpa, copy) catch self.gpa.free(copy);
    }

    fn walk(self: *Scan, path: []const u8) void {
        self.visit(path) catch |e| self.report(path, e);
    }

    fn visit(self: *Scan, path: []const u8) !void {
        var children: std.ArrayList(Child) = .empty;
        defer {
            for (children.items) |c| self.gpa.free(c.key);
            children.deinit(self.gpa);
        }
        {
            var dir = try Io.Dir.cwd().openDir(self.io, path, .{ .iterate = true });
            defer dir.close(self.io);
            var it = dir.iterate();
            while (try it.next(self.io)) |e| {
                if (self.cancel.load(.acquire)) return;
                const is_dir = e.kind == .directory;
                if (!is_dir and !(e.kind == .file and isAudio(e.name))) continue;
                const key = try std.mem.concat(self.gpa, u8, &.{ e.name, if (is_dir) "/" else "" });
                errdefer self.gpa.free(key);
                try children.append(self.gpa, .{ .key = key, .dir = is_dir });
            }
        }
        std.mem.sort(Child, children.items, {}, Child.lessThan);
        for (children.items) |c| {
            if (self.cancel.load(.acquire)) return;
            const full = try std.fs.path.join(self.gpa, &.{ path, c.name() });
            defer self.gpa.free(full);
            if (c.dir) self.walk(full) else self.emit(full);
        }
    }
};

test "a scan yields the same songs in the same order as a full listing" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const scan = try Scan.start(gpa, io, &.{"test/fixtures"});
    defer scan.destroy();
    var got: std.ArrayList([]u8) = .empty;
    defer {
        for (got.items) |g| gpa.free(g);
        got.deinit(gpa);
    }
    while (!try scan.take(&got)) try io.sleep(.fromMilliseconds(1), .awake);
    var want: std.ArrayList([]u8) = .empty;
    defer {
        for (want.items) |w| gpa.free(w);
        want.deinit(gpa);
    }
    try @import("cmd_play.zig").expandItems(gpa, io, &.{"test/fixtures"}, &want);
    try std.testing.expectEqual(want.items.len, got.items.len);
    for (want.items, got.items) |w, g| try std.testing.expectEqualStrings(w, g);
}
