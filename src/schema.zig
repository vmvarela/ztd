//! A field's position in the list sets JSON order; column indexes follow the SELECT.
const std = @import("std");
const json = @import("json.zig");

pub const FieldKind = union(enum) {
    text,
    opt_text,
    empty_text,
    int,
    int_nonzero,
    boolean,
    ts: []const u8,
    opt_ts: []const u8,
    raw,
    raw_nonempty,
    opt_json,
    opt_json_nonempty,
    obj,
    opt_obj,
    array_str,
    array_str_or_null,
    array_str_nonempty,
    array_obj_nonempty,
    array_obj_or_null,
    opt_array_obj,
    opt_array_str,
    truncated,
};

pub const FieldSpec = struct {
    name: []const u8,
    json_key: ?[]const u8 = null,
    kind: FieldKind,
    column: ?u8 = null,
    /// Value used when a stored JSON object omits this key.
    fallback: ?[]const u8 = null,

    pub fn key(self: FieldSpec) []const u8 {
        return self.json_key orelse self.name;
    }
};

pub fn validate(comptime T: type) void {
    @setEvalBranchQuota(20_000);
    if (T.fields.len != @typeInfo(T).@"struct".field_names.len)
        @compileError("expected one field spec per field in " ++ @typeName(T));
    var columns = std.mem.zeroes([T.fields.len]bool);
    var count: usize = 0;
    for (T.fields, 0..) |field, i| {
        if (!@hasField(T, field.name)) @compileError("unknown field " ++ field.name);
        if (field.column) |col| {
            if (col >= columns.len or columns[col]) @compileError("invalid column for " ++ field.name);
            columns[col] = true;
            count += 1;
        }
        for (T.fields[i + 1 ..]) |other| {
            if (std.mem.eql(u8, field.name, other.name)) @compileError("duplicate field " ++ field.name);
            if (std.mem.eql(u8, field.key(), other.key())) @compileError("duplicate JSON key " ++ field.key());
        }
    }
    for (columns[0..count]) |present| if (!present) @compileError("gap in column indexes for " ++ @typeName(T));
}

pub fn write(self: anytype, o: *json.Obj) !void {
    const T = @TypeOf(self.*);
    comptime validate(T);
    inline for (T.fields) |field| {
        const key = comptime field.key();
        const value = @field(self, field.name);
        switch (field.kind) {
            .text, .ts => try o.str(key, value),
            .opt_text, .opt_ts => try o.optStr(key, value),
            .empty_text => if (value.len > 0) try o.str(key, value),
            .int => try o.int(key, value),
            .int_nonzero => if (value > 0) try o.int(key, @intCast(value)),
            .boolean => try o.boolean(key, value),
            .raw, .opt_json, .opt_json_nonempty => if (value) |v| try o.raw(key, v),
            .raw_nonempty => if (value.len > 0 and !std.mem.eql(u8, value, "{}")) try o.raw(key, value),
            .obj => try object(o, key, value),
            .opt_obj => if (value) |v| try object(o, key, v),
            .array_str => try strings(o, key, value),
            .array_str_nonempty => if (value.len > 0) try strings(o, key, value),
            .array_str_or_null => if (value) |v| try strings(o, key, v) else try o.raw(key, "null"),
            .opt_array_str => if (value) |v| try strings(o, key, v),
            .array_obj_nonempty => if (value.len > 0) try objects(o, key, value),
            .array_obj_or_null => if (value.len > 0) try objects(o, key, value) else try o.raw(key, "null"),
            .opt_array_obj => if (value) |v| try objects(o, key, v),
            .truncated => if (value > 0) {
                try o.boolean("truncated", true);
                try o.int(key, @intCast(value));
            },
        }
    }
}

fn object(o: *json.Obj, key: []const u8, value: anytype) !void {
    var child = try o.obj(key);
    try value.write(&child);
    try child.end();
}

fn strings(o: *json.Obj, key: []const u8, values: []const []const u8) !void {
    var arr = try o.arr(key);
    for (values) |value| try arr.str(value);
    try arr.end();
}

fn objects(o: *json.Obj, key: []const u8, values: anytype) !void {
    var arr = try o.arr(key);
    for (values) |value| {
        var child = try arr.obj();
        try value.write(&child);
        try child.end();
    }
    try arr.end();
}
