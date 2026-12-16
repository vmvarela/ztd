const std = @import("std");
const json = @import("json.zig");
const shared = @import("store/shared.zig");
const history = @import("store/history.zig");
const inbox_store = @import("store/inbox.zig");
const trace_store = @import("store/trace.zig");
const domain = @import("domain.zig");

/// Byte caps for the token-economical reads (spec §3).
const inbox_cap = 1024;
pub const doc_search_cap = 2048;
const source_review_cap = 1024;
const inbox_excerpt = 280;
const compact_capture_ids = 10;

/// A copy of `cap` whose text is cut to `max` bytes on a character boundary.
fn clipCapture(a: std.mem.Allocator, cap: domain.Capture, max: usize) !domain.Capture {
    var out = cap;
    out.original_text = try shared.clip(a, cap.original_text, max);
    return out;
}

pub fn inbox(a: std.mem.Allocator, capture: domain.Capture, stats: ?inbox_store.InboxStats) ![]const u8 {
    var out = std.Io.Writer.Allocating.init(a);
    var shown = capture;
    var truncated = false;
    while (true) {
        out.clearRetainingCapacity();
        var root = try json.Obj.init(&out.writer);
        if (stats) |counts| {
            var item = try root.obj("capture");
            try shown.write(&item);
            try item.end();
            var totals = try root.obj("stats");
            try totals.int("pending", counts.pending);
            try totals.int("due", counts.due);
            try totals.int("remaining", counts.remaining);
            try totals.end();
        } else {
            try shown.write(&root);
        }
        if (truncated) try root.boolean("truncated", true);
        try root.end();
        if (truncated or out.written().len <= inbox_cap) return out.written();
        shown = try clipCapture(a, capture, inbox_excerpt);
        truncated = true;
    }
}

pub fn sourceReview(a: std.mem.Allocator, result: history.SourceReviewResult, full: bool) ![]const u8 {
    var out = std.Io.Writer.Allocating.init(a);
    var shown = result.captures.len;
    retry: while (true) {
        out.clearRetainingCapacity();
        var root = try json.Obj.init(&out.writer);
        var captures = try root.arr("captures");
        for (result.captures[0..shown], 0..) |capture, i| {
            var item = try captures.obj();
            try capture.write(&item);
            try item.end();
            if (!full and out.written().len > source_review_cap) {
                shown = @min(compact_capture_ids, i);
                continue :retry;
            }
        }
        try captures.end();
        var review = result.review;
        if (review.capture_ids) |ids| {
            if (shown < result.captures.len and shown < ids.len) {
                review.capture_ids = ids[0..shown];
                review.omitted = ids.len - shown;
            }
        }
        var obj = try root.obj("review");
        try review.write(&obj);
        try obj.end();
        try root.end();
        if (full or out.written().len <= source_review_cap or shown == 0) return out.written();
        shown = @min(compact_capture_ids, shown - 1);
    }
}

pub fn trace(a: std.mem.Allocator, result: trace_store.TraceResult) ![]const u8 {
    const cap = 1024;
    var out = std.Io.Writer.Allocating.init(a);
    var shown = result.edges.len;
    retry: while (true) {
        out.clearRetainingCapacity();
        var root = try json.Obj.init(&out.writer);
        try root.str("id", result.id);
        try root.str("kind", result.kind);
        if (result.label.len > 0) try root.str("label", result.label);
        var edges = try root.arr("edges");
        for (result.edges[0..shown], 0..) |edge, i| {
            var item = try edges.obj();
            try item.str("relation", edge.relation);
            try item.str("from_type", edge.from_type);
            try item.str("from_id", edge.from_id);
            try item.str("to_type", edge.to_type);
            try item.str("to_id", edge.to_id);
            try item.end();
            if (out.written().len > cap) {
                shown = i;
                continue :retry;
            }
        }
        try edges.end();
        if (shown < result.edges.len) {
            try root.int("omitted", @intCast(result.edges.len - shown));
            try root.boolean("truncated", true);
        }
        try root.end();
        if (out.written().len <= cap or shown == 0) return out.written();
        shown -= 1;
    }
}

test "compact trace counts omitted edges within the byte limit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const edges: [40]trace_store.TraceEdge = @splat(.{
        .relation = "from_capture",
        .from_type = "work_item",
        .from_id = "T-1",
        .to_type = "capture",
        .to_id = "C-1",
    });
    const raw = try trace(a, .{ .id = "T-1", .kind = "work_item", .edges = &edges });
    try std.testing.expect(raw.len <= 1024);
    const data = try std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{});
    const shown = json.arrField(data, "edges").?.len;
    try std.testing.expect(shown > 0 and json.boolField(data, "truncated").?);
    const omitted: i64 = @intCast(edges.len - shown);
    try std.testing.expectEqual(omitted, json.intField(data, "omitted").?);
}
