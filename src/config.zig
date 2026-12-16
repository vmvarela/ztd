const std = @import("std");
const Io = std.Io;
const errors = @import("errors.zig");

const file = ".ztd/config.json";

fn validProfile(id: []const u8) bool {
    if (id.len == 0 or id.len > 64 or !std.ascii.isLower(id[0])) return false;
    for (id[1..]) |c| {
        if (!std.ascii.isLower(c) and !std.ascii.isDigit(c) and c != '-' and c != '_') return false;
    }
    for ([_][]const u8{ "aux", "con", "nul", "prn" }) |reserved| {
        if (std.mem.eql(u8, id, reserved)) return false;
    }
    return !(id.len == 4 and std.ascii.isDigit(id[3]) and
        (std.mem.eql(u8, id[0..3], "com") or std.mem.eql(u8, id[0..3], "lpt")));
}

pub fn load(a: std.mem.Allocator, io: Io) ![]const u8 {
    const raw = Io.Dir.cwd().readFileAlloc(io, file, a, .limited(4096)) catch |err|
        return errors.invalid("cannot read " ++ file ++ ": {s}", .{@errorName(err)});
    const cfg = std.json.parseFromSliceLeaky(struct { profile: []const u8 }, a, raw, .{}) catch
        return errors.invalid("expected only a profile in " ++ file, .{});
    if (!validProfile(cfg.profile)) return errors.invalid("invalid workspace profile in " ++ file, .{});
    return cfg.profile;
}

pub fn check(io: Io, profile: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    if (!std.mem.eql(u8, profile, try load(arena.allocator(), io)))
        return errors.fail(.scope_denied, "workspace profile changed; reconnect", .{});
}

pub fn directory(a: std.mem.Allocator, io: Io, home: []const u8, profile: []const u8, create: bool) ![]const u8 {
    if (!std.fs.path.isAbsolute(home)) return errors.invalid("--workspace needs an absolute home directory", .{});
    var path = home;
    for ([_][]const u8{ ".ztd", "profiles", profile }) |part| {
        path = try std.fs.path.join(a, &.{ path, part });
        try ensureDirectory(io, path, create);
    }
    return path;
}

pub fn ensureDirectory(io: Io, path: []const u8, create: bool) !void {
    if (create) {
        const mode: Io.File.Permissions = if (@hasDecl(Io.File.Permissions, "fromMode")) .fromMode(0o700) else .default_dir;
        Io.Dir.createDirAbsolute(io, path, mode) catch |e| switch (e) {
            error.PathAlreadyExists => {},
            else => return errors.fail(.io_error, "create profile directory: {s}", .{@errorName(e)}),
        };
    }
    const stat = Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch |e| switch (e) {
        error.FileNotFound => return,
        else => return errors.fail(.io_error, "inspect profile directory: {s}", .{@errorName(e)}),
    };
    if (stat.kind != .directory) return errors.invalid("expected a profile directory, not a link or file", .{});
}

pub fn exists(io: Io, path: []const u8) !bool {
    const stat = Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch |e| switch (e) {
        error.FileNotFound => return false,
        else => return errors.fail(.io_error, "inspect profile file: {s}", .{@errorName(e)}),
    };
    if (stat.kind != .file or stat.nlink > 1) return errors.invalid("profile files must not be links", .{});
    return true;
}

test "workspace profiles name one portable directory" {
    for ([_][]const u8{ "", ".", "..", "../home", "x/y", "x\\y", "x:y", "A", "a.", "con", "lpt1", "0" }) |id|
        try std.testing.expect(!validProfile(id));
    try std.testing.expect(validProfile("team_1-new"));
}
