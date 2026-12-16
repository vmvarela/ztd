const std = @import("std");
const errors = @import("../errors.zig");
const Cli = @import("context.zig").Cli;

pub const Spec = struct { name: []const u8, value: bool, multi: bool = false };

const Parsed = struct {
    values: std.StringHashMap([]const u8),
    multi: std.StringHashMap(std.ArrayList([]const u8)),
    positional: []const []const u8,
    seen: std.StringHashMap(void),

    pub fn get(self: Parsed, name: []const u8, default: []const u8) []const u8 {
        return self.values.get(name) orelse default;
    }

    pub fn has(self: Parsed, name: []const u8) bool {
        return self.seen.contains(name);
    }
};

/// Mirrors Go's `flag` package: parsing stops at the first non-flag argument.
pub fn parse(a: std.mem.Allocator, args: []const []const u8, specs: []const Spec) !Parsed {
    var parsed = Parsed{
        .values = std.StringHashMap([]const u8).init(a),
        .multi = std.StringHashMap(std.ArrayList([]const u8)).init(a),
        .positional = &.{},
        .seen = std.StringHashMap(void).init(a),
    };
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (arg.len == 0 or arg[0] != '-' or arg.len == 1) break;
        if (std.mem.eql(u8, arg, "--")) {
            i += 1;
            break;
        }
        const body = std.mem.trimStart(u8, arg, "-");
        // Go's flag package also accepts --name=value.
        const eq = std.mem.indexOfScalar(u8, body, '=');
        const name = if (eq) |at| body[0..at] else body;
        const inline_value = if (eq) |at| body[at + 1 ..] else null;
        var spec: ?Spec = null;
        for (specs) |s| if (std.mem.eql(u8, s.name, name)) {
            spec = s;
        };
        const s = spec orelse return errors.invalid("flag provided but not defined: -{s}", .{name});
        try parsed.seen.put(name, {});
        if (s.value) {
            var value: []const u8 = undefined;
            if (inline_value) |v| {
                value = v;
            } else {
                if (i + 1 >= args.len) return errors.invalid("flag needs an argument: -{s}", .{name});
                i += 1;
                value = args[i];
            }
            if (s.multi) {
                const entry = try parsed.multi.getOrPut(name);
                if (!entry.found_existing) entry.value_ptr.* = std.ArrayList([]const u8).empty;
                try entry.value_ptr.append(a, value);
            }
            try parsed.values.put(name, value);
        } else if (inline_value) |v| {
            if (!std.mem.eql(u8, v, "true") and !std.mem.eql(u8, v, "false")) {
                return errors.invalid("invalid value \"{s}\" for flag -{s}: parse error", .{ v, name });
            }
            try parsed.values.put(name, v);
            // `--flag=false` must read as absent: every boolean consumer asks has().
            if (std.mem.eql(u8, v, "false")) _ = parsed.seen.remove(name);
        } else {
            try parsed.values.put(name, "true");
        }
    }
    parsed.positional = args[i..];
    return parsed;
}

pub fn intFlag(name: []const u8, value: []const u8) !i64 {
    return std.fmt.parseInt(i64, value, 10) catch
        errors.invalid("invalid value \"{s}\" for flag -{s}: parse error", .{ value, name });
}

const SplitArgs = struct { flags: []const []const u8, positional: []const []const u8 };

pub fn split(c: *Cli, args: []const []const u8, value_flags: []const []const u8) !SplitArgs {
    var flags: std.ArrayList([]const u8) = .empty;
    var pos: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (!(arg.len > 0 and arg[0] == '-') or std.mem.eql(u8, arg, "-")) {
            try pos.append(c.arena, arg);
            continue;
        }
        try flags.append(c.arena, arg);
        if (std.mem.indexOfScalar(u8, arg, '=') != null) continue;
        for (value_flags) |vf| {
            if (std.mem.eql(u8, vf, arg) and i + 1 < args.len) {
                i += 1;
                try flags.append(c.arena, args[i]);
                break;
            }
        }
    }
    return .{ .flags = flags.items, .positional = pos.items };
}
