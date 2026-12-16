const std = @import("std");
const sqlite = @import("../sqlite.zig");
const errors = @import("../errors.zig");
const timeutil = @import("../timeutil.zig");
const domain = @import("../domain.zig");
const store = @import("store.zig");
const Store = store.Store;
const Timestamp = timeutil.Timestamp;

pub fn dup(a: std.mem.Allocator, s: []const u8) ![]const u8 {
    return a.dupe(u8, s) catch errors.fail(.io_error, "out of memory", .{});
}

pub fn dupOpt(a: std.mem.Allocator, s: ?[]const u8) !?[]const u8 {
    const v = s orelse return null;
    return try dup(a, v);
}

pub fn fmtTs(a: std.mem.Allocator, ts: Timestamp) ![]const u8 {
    const buf = a.alloc(u8, 20) catch return errors.fail(.io_error, "out of memory", .{});
    return timeutil.fmtTime(ts, buf[0..20]);
}

pub fn idDate(a: std.mem.Allocator, ts: Timestamp) ![]const u8 {
    const buf = a.alloc(u8, 8) catch return errors.fail(.io_error, "out of memory", .{});
    return timeutil.idDate(ts, buf[0..8]);
}

pub fn trimmed(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\n\r");
}

pub fn validateBinding(b: domain.Binding) !void {
    if (trimmed(b.profile).len == 0) return errors.invalid("profile is required", .{});
    if (trimmed(b.actor).len == 0) return errors.invalid("actor is required", .{});
    if (b.scopes.len == 0) return errors.invalid("at least one scope is required", .{});
}

pub fn requireKey(key: []const u8) !void {
    if (trimmed(key).len == 0) return errors.invalid("idempotency key is required", .{});
}

pub fn scopeFilter(a: std.mem.Allocator, n: usize) ![]const u8 {
    const buf = a.alloc(u8, n * 2) catch return errors.fail(.io_error, "out of memory", .{});
    return store.scopeFilter(buf, n);
}

pub fn scopeArgs(stmt: sqlite.Statement, start: c_int, b: domain.Binding) !c_int {
    var idx = start;
    for (b.scopes) |s| {
        try stmt.bindText(idx, s);
        idx += 1;
    }
    return idx;
}

/// Binds a tuple in order, picking the SQLite type from the Zig type:
/// `[]const u8` binds text, `?[]const u8` binds nullable text, integers bind
/// as integers. The index is positional, so the tuple must mirror the SQL.
pub fn bindParams(stmt: sqlite.Statement, params: anytype) !void {
    var idx: c_int = 1;
    inline for (params) |value| {
        switch (@typeInfo(@TypeOf(value))) {
            .pointer => try stmt.bindText(idx, value),
            .optional => try stmt.bindOptText(idx, value),
            .int, .comptime_int => try stmt.bindInt(idx, value),
            else => @compileError("bindParams: unsupported type " ++ @typeName(@TypeOf(value))),
        }
        idx += 1;
    }
}

pub fn isBusyMessage(msg: []const u8) bool {
    return std.mem.indexOf(u8, msg, "busy") != null or std.mem.indexOf(u8, msg, "locked") != null;
}

pub fn reformat(a: std.mem.Allocator, stored: []const u8, column: []const u8) ![]const u8 {
    const t = timeutil.parseTime(stored) catch
        return errors.fail(.io_error, "invalid timestamp in {s}: \"{s}\"", .{ column, stored });
    return try fmtTs(a, t);
}

pub fn rowAccessError(s: *Store, table: []const u8, noun: []const u8, id: []const u8) errors.Ztd {
    var sql_buf: [96]u8 = undefined;
    const sql = std.fmt.bufPrint(&sql_buf, "SELECT 1 FROM {s} WHERE id = ?", .{table}) catch unreachable;
    var stmt = s.db.prepare(sql) catch return errors.fail(.io_error, "sqlite prepare failed", .{});
    defer stmt.finalize();
    stmt.bindText(1, id) catch return errors.fail(.io_error, "sqlite bind failed", .{});
    const found = stmt.step() catch return errors.fail(.io_error, "sqlite step failed", .{});
    if (found) return errors.fail(.scope_denied, "{s} {s} is outside the active scopes", .{ noun, id });
    return errors.fail(.not_found, "{s} {s} not found", .{ noun, id });
}

pub fn clip(a: std.mem.Allocator, text: []const u8, max: usize) ![]const u8 {
    if (text.len <= max) return dup(a, text);
    return dup(a, errors.utf8Prefix(text, max));
}

pub fn lessStr(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}
