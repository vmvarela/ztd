const std = @import("std");
const errors = @import("../errors.zig");
const schema = @import("../schema.zig");
const jsonw = @import("../json.zig");
const shared = @import("shared.zig");

/// For stored results whose JSON keys and values already match the Zig struct.
pub fn parseStored(comptime T: type, a: std.mem.Allocator, v: std.json.Value) !T {
    return std.json.parseFromValueLeaky(T, a, v, .{ .ignore_unknown_fields = true }) catch |e| switch (e) {
        error.OutOfMemory => return e,
        else => return errors.invalid("stored result is not valid JSON", .{}),
    };
}

fn renderJson(a: std.mem.Allocator, v: std.json.Value) ![]const u8 {
    var aw = std.Io.Writer.Allocating.init(a);
    try jsonw.writeValue(a, &aw.writer, v);
    return aw.written();
}

/// Rebuilds a stored result from its JSON using the same field specs as the writer.
pub fn decode(comptime T: type, a: std.mem.Allocator, v: std.json.Value) !T {
    comptime schema.validate(T);
    var out: T = std.mem.zeroes(T);
    inline for (T.fields) |spec| {
        if (jsonw.field(v, spec.key())) |value| {
            @field(out, spec.name) = try fieldFromValue(@TypeOf(@field(out, spec.name)), spec, a, value);
        } else if (spec.fallback) |fallback| {
            @field(out, spec.name) = try shared.dup(a, fallback);
        }
    }
    return out;
}

fn fieldFromValue(comptime FieldT: type, comptime spec: schema.FieldSpec, a: std.mem.Allocator, v: std.json.Value) !FieldT {
    return switch (spec.kind) {
        .text, .empty_text, .ts => try shared.dup(a, if (v == .string) v.string else ""),
        .opt_text, .opt_ts => if (v != .string) null else try shared.dup(a, v.string),
        .int => if (v == .integer) v.integer else 0,
        .int_nonzero, .truncated => if (v == .integer) @intCast(@max(0, v.integer)) else 0,
        .boolean => if (v == .bool) v.bool else false,
        .raw, .opt_json, .opt_json_nonempty => if (v == .null) null else try renderJson(a, v),
        .raw_nonempty => try renderJson(a, v),
        .obj => try decode(FieldT, a, v),
        .opt_obj => blk: {
            if (v == .null) break :blk null;
            const Child = @typeInfo(FieldT).optional.child;
            if (@typeInfo(Child) == .pointer) {
                const Target = @typeInfo(Child).pointer.child;
                const p = try a.create(Target);
                p.* = try decode(Target, a, v);
                break :blk p;
            }
            break :blk try decode(Child, a, v);
        },
        .array_str, .array_str_nonempty => try stringArray(a, v),
        .array_str_or_null, .opt_array_str => if (v == .null) null else try stringArray(a, v),
        .array_obj_nonempty => try objectArray(FieldT, a, v),
        .array_obj_or_null => if (v == .null) &.{} else try objectArray(FieldT, a, v),
        .opt_array_obj => if (v == .null) null else try objectArray(@typeInfo(FieldT).optional.child, a, v),
    };
}

fn stringArray(a: std.mem.Allocator, v: std.json.Value) ![]const []const u8 {
    if (v != .array) return &.{};
    const items = try a.alloc([]const u8, v.array.items.len);
    // Non-string entries replay as "" like the canonical SourceRetrieval payload.
    for (v.array.items, items) |item, *slot| slot.* = try shared.dup(a, if (item == .string) item.string else "");
    return items;
}

fn objectArray(comptime Slices: type, a: std.mem.Allocator, v: std.json.Value) !Slices {
    const Elem = @typeInfo(Slices).pointer.child;
    if (v != .array) return &.{};
    const items = try a.alloc(Elem, v.array.items.len);
    for (v.array.items, items) |item, *slot| slot.* = try decode(Elem, a, item);
    return items;
}

pub fn scan(comptime T: type, a: std.mem.Allocator, stmt: anytype) !T {
    comptime schema.validate(T);
    var out: T = std.mem.zeroes(T);
    inline for (T.fields) |spec| {
        if (spec.column) |col| {
            @field(out, spec.name) = try scanField(spec.kind, @TypeOf(@field(out, spec.name)), a, stmt, col);
        }
    }
    return out;
}

fn scanField(comptime kind: schema.FieldKind, comptime T: type, a: std.mem.Allocator, stmt: anytype, col: c_int) !T {
    return switch (kind) {
        .text, .empty_text, .raw_nonempty => try shared.dup(a, stmt.text(col)),
        .opt_text, .raw => try shared.dupOpt(a, stmt.optText(col)),
        .int, .int_nonzero => stmt.int(col),
        .boolean => stmt.int(col) != 0,
        .ts => |ctx| try shared.reformat(a, stmt.text(col), ctx),
        .opt_ts => |ctx| if (stmt.optText(col)) |v| try shared.reformat(a, v, ctx) else null,
        .opt_json => blk: {
            const v = stmt.optText(col) orelse break :blk null;
            if (v.len == 0 or std.mem.eql(u8, v, "[]") or std.mem.eql(u8, v, "null")) break :blk null;
            break :blk try shared.dup(a, v);
        },
        .opt_json_nonempty => blk: {
            const v = stmt.optText(col) orelse break :blk null;
            if (v.len == 0 or std.mem.eql(u8, v, "{}")) break :blk null;
            break :blk try shared.dup(a, v);
        },
        .obj, .opt_obj, .array_str, .array_str_or_null, .array_str_nonempty, .array_obj_nonempty, .array_obj_or_null, .opt_array_obj, .opt_array_str, .truncated => @compileError("JSON-only field cannot be scanned"),
    };
}
