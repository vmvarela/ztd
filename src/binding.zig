const std = @import("std");
const Io = std.Io;
const errors = @import("errors.zig");
const jsonw = @import("json.zig");
const domain = @import("domain.zig");
const core = @import("store/core.zig");

pub const Hint = struct { value: ?std.json.Value = null, json: []const u8, warning: []const u8 = "" };

pub fn readHint(a: std.mem.Allocator, io: Io) Hint {
    const raw = Io.Dir.cwd().readFileAlloc(io, ".ztd.json", a, .limited(1024 * 1024)) catch |e| switch (e) {
        error.FileNotFound => return .{ .json = "null", .warning = ".ztd.json not found in the current directory" },
        else => return .{ .json = "null", .warning = ".ztd.json cannot be read" },
    };
    const parsed = std.json.parseFromSlice(std.json.Value, a, raw, .{}) catch {
        return .{ .json = "null", .warning = ".ztd.json is not a valid JSON object" };
    };
    if (parsed.value != .object) return .{ .json = "null", .warning = ".ztd.json is not a JSON object" };
    var aw = Io.Writer.Allocating.init(a);
    // Sorted keys and HTML escaping, exactly like every other JSON we emit.
    jsonw.writeValue(a, &aw.writer, parsed.value) catch return .{ .json = "null" };
    return .{ .value = parsed.value, .json = aw.written() };
}

// -------------------------------------------------------- binding resolution

pub fn resolve(
    a: std.mem.Allocator,
    env: ?[]const u8,
    hint: ?Hint,
    owned: []const []const u8,
    declared: []const domain.Scope,
    explicit: []const []const u8,
) ![]const []const u8 {
    if (explicit.len > 0) return narrowToProfile(owned, explicit);
    if (env) |v| {
        var list = std.ArrayList([]const u8).empty;
        var it = std.mem.splitScalar(u8, v, ',');
        while (it.next()) |part| {
            const t = core.trimmed(part);
            if (t.len == 0) return errors.invalid("ZTD_SCOPES must be a comma-separated list of scope ids, got \"{s}\"", .{v});
            try list.append(a, t);
        }
        return narrowToProfile(owned, list.items);
    }
    if (hint) |h| {
        if (h.value) |v| {
            if (hintScope(v, declared)) |id| {
                if (covers(owned, id)) return a.dupe([]const u8, &.{id});
            }
        }
    }
    return defaultView(a, owned, declared);
}

fn hintScope(v: std.json.Value, declared: []const domain.Scope) ?[]const u8 {
    if (v != .object) return null;
    const obj = v.object;
    const context = blk: {
        const raw = obj.get("context") orelse break :blk "";
        if (raw != .string) return null;
        break :blk core.trimmed(raw.string);
    };
    const client = blk: {
        const raw = obj.get("client") orelse break :blk "";
        if (raw != .string) return null;
        break :blk core.trimmed(raw.string);
    };
    if (context.len > 0) {
        for (declared) |s| if (std.mem.eql(u8, s.id, context)) return s.id;
    }
    if (client.len > 0) {
        for (declared) |s| {
            if (std.mem.startsWith(u8, s.id, "client:") and std.mem.eql(u8, s.id[7..], client)) return s.id;
        }
    }
    if (context.len == 0 and client.len == 0) {
        for (declared) |s| if (std.mem.eql(u8, s.id, "personal")) return s.id;
    }
    return null;
}

fn covers(owned: []const []const u8, id: []const u8) bool {
    for (owned) |sc| if (std.mem.eql(u8, sc, id)) return true;
    return false;
}

fn narrowToProfile(owned: []const []const u8, want: []const []const u8) ![]const []const u8 {
    for (want) |sc| {
        if (!covers(owned, sc)) {
            return errors.fail(.scope_denied, "scope {s} is not covered by the planning profile", .{sc});
        }
    }
    return want;
}

fn defaultView(a: std.mem.Allocator, owned: []const []const u8, declared: []const domain.Scope) ![]const []const u8 {
    var out = std.ArrayList([]const u8).empty;
    for (owned) |id| {
        const kind = for (declared) |s| {
            if (std.mem.eql(u8, s.id, id)) break s.kind;
        } else continue;
        if (isClientOrWork(id, kind)) continue;
        try out.append(a, id);
    }
    return out.items;
}

fn isClientOrWork(id: []const u8, kind: []const u8) bool {
    return std.mem.eql(u8, kind, "client") or std.mem.eql(u8, kind, "work") or
        std.mem.startsWith(u8, id, "client:") or std.mem.eql(u8, id, "work");
}
