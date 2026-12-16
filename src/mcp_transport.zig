//! Small MCP transport values shared by the stdio server.

const std = @import("std");

pub const supported_protocol_version = "2025-06-18";

pub fn supportsProtocolVersion(value: []const u8) bool {
    return std.mem.eql(u8, value, supported_protocol_version);
}

pub fn sameId(a: std.json.Value, b: std.json.Value) bool {
    return switch (a) {
        .integer => |n| b == .integer and n == b.integer,
        .float => |n| b == .float and n == b.float,
        .number_string => |n| b == .number_string and std.mem.eql(u8, n, b.number_string),
        .string => |s| b == .string and std.mem.eql(u8, s, b.string),
        else => false,
    };
}

test "cancellation IDs distinguish strings from numeric IDs" {
    try std.testing.expect(sameId(.{ .integer = 7 }, .{ .integer = 7 }));
    try std.testing.expect(!sameId(.{ .integer = 7 }, .{ .string = "7" }));
    try std.testing.expect(!sameId(.{ .string = "7" }, .{ .integer = 7 }));
}

test "protocol negotiation only accepts the supported revision" {
    try std.testing.expect(supportsProtocolVersion("2025-06-18"));
    try std.testing.expect(!supportsProtocolVersion("2030-01-01"));
}
