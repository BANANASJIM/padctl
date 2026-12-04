//! Single boundary for running external commands. Production uses the real
//! spawn; tests install a `Recorder` so no test reaches systemctl, sudo, an
//! editor, etc.

const std = @import("std");
const builtin = @import("builtin");

pub const Options = struct {
    stdin: std.process.Child.StdIo = .Ignore,
    /// Capture stdout/stderr (owned by the caller's allocator) instead of inheriting them.
    capture: bool = false,
};

pub const Result = struct {
    term: std.process.Child.Term,
    stdout: []u8 = &.{},
    stderr: []u8 = &.{},

    pub fn exitedZero(self: Result) bool {
        return self.term == .Exited and self.term.Exited == 0;
    }

    pub fn deinit(self: Result, allocator: std.mem.Allocator) void {
        allocator.free(self.stdout);
        allocator.free(self.stderr);
    }
};

pub const Runner = *const fn (std.mem.Allocator, []const []const u8, Options) anyerror!Result;

/// Tests that reach a real spawn without installing a fake fail loudly.
pub var runner: Runner = if (builtin.is_test) denyRun else realRun;

pub fn run(allocator: std.mem.Allocator, argv: []const []const u8, opts: Options) !Result {
    return runner(allocator, argv, opts);
}

fn realRun(allocator: std.mem.Allocator, argv: []const []const u8, opts: Options) !Result {
    if (opts.capture) {
        const r = try std.process.Child.run(.{ .allocator = allocator, .argv = argv });
        return .{ .term = r.term, .stdout = r.stdout, .stderr = r.stderr };
    }
    var child = std.process.Child.init(argv, allocator);
    child.stdin_behavior = opts.stdin;
    child.stdout_behavior = .Inherit;
    child.stderr_behavior = .Inherit;
    return .{ .term = try child.spawnAndWait() };
}

fn denyRun(_: std.mem.Allocator, _: []const []const u8, _: Options) anyerror!Result {
    return error.SpawnDeniedInTest;
}

/// Test fake: records each command as a space-joined string and returns a
/// canned exit code / stdout.
pub const Recorder = struct {
    allocator: std.mem.Allocator,
    calls: std.ArrayList([]u8) = .empty,
    exit_code: u8 = 0,
    stdout: []const u8 = "",

    var active: ?*Recorder = null;

    pub fn install(self: *Recorder) void {
        active = self;
        runner = fakeRun;
    }

    pub fn uninstall(self: *Recorder) void {
        active = null;
        runner = denyRun;
        for (self.calls.items) |c| self.allocator.free(c);
        self.calls.deinit(self.allocator);
    }

    fn fakeRun(allocator: std.mem.Allocator, argv: []const []const u8, opts: Options) anyerror!Result {
        const self = active.?;
        try self.calls.append(self.allocator, try std.mem.join(self.allocator, " ", argv));
        const term: std.process.Child.Term = .{ .Exited = self.exit_code };
        if (!opts.capture) return .{ .term = term };
        return .{ .term = term, .stdout = try allocator.dupe(u8, self.stdout), .stderr = try allocator.dupe(u8, "") };
    }
};

test "exec: recorder captures argv without spawning" {
    var rec = Recorder{ .allocator = std.testing.allocator, .stdout = "out" };
    rec.install();
    defer rec.uninstall();

    const r = try run(std.testing.allocator, &.{ "systemctl", "stop", "padctl.service" }, .{ .capture = true });
    defer r.deinit(std.testing.allocator);
    try std.testing.expect(r.exitedZero());
    try std.testing.expectEqualStrings("out", r.stdout);
    try std.testing.expectEqual(@as(usize, 1), rec.calls.items.len);
    try std.testing.expectEqualStrings("systemctl stop padctl.service", rec.calls.items[0]);
}

test "exec: default runner refuses to spawn in tests" {
    try std.testing.expectError(error.SpawnDeniedInTest, run(std.testing.allocator, &.{"true"}, .{}));
}
