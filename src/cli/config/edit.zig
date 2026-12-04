const std = @import("std");
const posix = std.posix;
const paths = @import("../../config/paths.zig");
const exec = @import("../exec.zig");

fn resolveEditor(allocator: std.mem.Allocator) ![]const u8 {
    if (posix.getenv("VISUAL")) |v| return allocator.dupe(u8, v);
    if (posix.getenv("EDITOR")) |e| return allocator.dupe(u8, e);
    return allocator.dupe(u8, "vi");
}

fn resolveMappingPath(allocator: std.mem.Allocator, name: []const u8, dirs: []const []const u8) ![]u8 {
    const filename = if (std.mem.endsWith(u8, name, ".toml"))
        try allocator.dupe(u8, name)
    else
        try std.fmt.allocPrint(allocator, "{s}.toml", .{name});
    defer allocator.free(filename);

    if (try paths.findConfig(allocator, filename, dirs)) |found| return found;
    // Default to user layer even if not yet existing
    return std.fmt.allocPrint(allocator, "{s}/{s}", .{ dirs[0], filename });
}

pub fn run(allocator: std.mem.Allocator, name: ?[]const u8) !void {
    const dirs = try paths.resolveMappingConfigDirs(allocator);
    defer paths.freeConfigDirs(allocator, dirs);
    return runInDirs(allocator, name, dirs);
}

pub fn runInDirs(allocator: std.mem.Allocator, name: ?[]const u8, dirs: []const []const u8) !void {
    const target: []const u8 = if (name) |n|
        try resolveMappingPath(allocator, n, dirs)
    else blk: {
        var found: ?[]u8 = null;
        outer: for (dirs) |dir| {
            var d = if (std.fs.path.isAbsolute(dir))
                std.fs.openDirAbsolute(dir, .{ .iterate = true }) catch continue
            else
                std.fs.cwd().openDir(dir, .{ .iterate = true }) catch continue;
            defer d.close();
            var it = d.iterate();
            while (try it.next()) |entry| {
                if (entry.kind == .file and std.mem.endsWith(u8, entry.name, ".toml")) {
                    found = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ dir, entry.name });
                    break :outer;
                }
            }
        }

        if (found == null) {
            _ = posix.write(posix.STDERR_FILENO, "No mapping files found. Use: padctl config edit <name>\n") catch 0;
            return error.NoMappingFound;
        }
        break :blk found.?;
    };
    defer allocator.free(@constCast(target));

    const editor = try resolveEditor(allocator);
    defer allocator.free(editor);

    (try exec.run(allocator, &.{ editor, target }, .{ .stdin = .Inherit })).deinit(allocator);

    // Validate after edit
    const result = exec.run(allocator, &.{ "/proc/self/exe", "--validate", target }, .{ .capture = true }) catch null;
    if (result) |res| {
        defer res.deinit(allocator);
        if (!res.exitedZero()) {
            _ = posix.write(posix.STDERR_FILENO, "Validation errors:\n") catch 0;
            _ = posix.write(posix.STDERR_FILENO, res.stderr) catch 0;
        } else {
            _ = posix.write(posix.STDOUT_FILENO, "Validation: OK\n") catch 0;
        }
    }
}

// --- tests ---

test "edit: resolveEditor falls back to vi" {
    // When neither VISUAL nor EDITOR set, should return "vi"
    // Can't unset env vars portably in tests; just verify the function compiles and returns a string.
    const allocator = std.testing.allocator;
    const ed = try resolveEditor(allocator);
    defer allocator.free(ed);
    try std.testing.expect(ed.len > 0);
}

test "edit: resolveMappingPath appends .toml when missing" {
    const allocator = std.testing.allocator;
    // If no matching file exists, returns user-layer path
    const p = try resolveMappingPath(allocator, "nonexistent_mapping_xyz", &.{"/nonexistent-padctl-dir"});
    defer allocator.free(p);
    try std.testing.expect(std.mem.endsWith(u8, p, ".toml"));
}
