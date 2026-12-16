const std = @import("std");
const errors = @import("../errors.zig");
const domain = @import("../domain.zig");
const store = @import("store.zig");
const Store = store.Store;
const shared = @import("shared.zig");

pub const TraceEdge = struct {
    relation: []const u8,
    from_type: []const u8,
    from_id: []const u8,
    to_type: []const u8,
    to_id: []const u8,
};

pub const TraceResult = struct {
    id: []const u8,
    kind: []const u8,
    label: []const u8 = "",
    edges: []const TraceEdge,
};

pub fn entityKind(id: []const u8) ?[]const u8 {
    if (std.mem.startsWith(u8, id, "C-")) return "capture";
    if (std.mem.startsWith(u8, id, "CP-")) return "checkpoint";
    if (std.mem.startsWith(u8, id, "T-")) return "work_item";
    if (std.mem.startsWith(u8, id, "SR-")) return "source_review";
    if (std.mem.startsWith(u8, id, "F-")) return "focus_session";
    if (std.mem.startsWith(u8, id, "P-")) return "plan";
    if (std.mem.startsWith(u8, id, "R-")) return "review";
    if (std.mem.startsWith(u8, id, "G-")) return "goal";
    if (std.mem.startsWith(u8, id, "doc:")) return "document";
    return null;
}

fn traceLabel(a: std.mem.Allocator, s: *Store, id: []const u8) ![]const u8 {
    if (std.mem.startsWith(u8, id, "T-")) {
        var q = try s.db.prepare("SELECT title FROM work_items WHERE id = ?");
        defer q.finalize();
        try shared.bindParams(q, .{id});
        if (try q.step()) return shared.dup(a, q.text(0));
        return "";
    }
    if (std.mem.startsWith(u8, id, "doc:")) {
        var q = try s.db.prepare("SELECT title FROM documents WHERE id = ?");
        defer q.finalize();
        try shared.bindParams(q, .{id});
        if (try q.step()) return shared.dup(a, q.text(0));
        return "";
    }
    return "";
}

/// One hop of the provenance graph around `id`, both directions.
/// Edges of a document that point at entities other than documents; the
/// compact extension `doc related` uses for its `links` field.
pub fn externalEdges(s: *Store, a: std.mem.Allocator, b: domain.Binding, id: []const u8) ![]const TraceEdge {
    try shared.validateBinding(b);
    if (!try entityVisible(s, b, "document", id)) return errors.fail(.not_found, "{s} not found", .{id});
    var q = try s.db.prepare(
        "SELECT relation, from_type, from_id, to_type, to_id FROM links " ++
            "WHERE (from_id = ? AND to_type <> 'document') OR (to_id = ? AND from_type <> 'document') " ++
            "ORDER BY relation, from_id, to_id",
    );
    defer q.finalize();
    try shared.bindParams(q, .{ id, id });
    var edges: std.ArrayList(TraceEdge) = .empty;
    while (try q.step()) {
        if (!try entityVisible(s, b, q.text(1), q.text(2)) or !try entityVisible(s, b, q.text(3), q.text(4))) continue;
        try edges.append(a, .{
            .relation = try shared.dup(a, q.text(0)),
            .from_type = try shared.dup(a, q.text(1)),
            .from_id = try shared.dup(a, q.text(2)),
            .to_type = try shared.dup(a, q.text(3)),
            .to_id = try shared.dup(a, q.text(4)),
        });
    }
    return edges.items;
}

pub fn traceEntity(s: *Store, a: std.mem.Allocator, b: domain.Binding, id: []const u8) !TraceResult {
    try shared.validateBinding(b);
    const kind = entityKind(id) orelse return errors.invalid("unknown id \"{s}\"", .{id});
    if (!try entityVisible(s, b, kind, id)) return errors.fail(.not_found, "{s} not found", .{id});
    var q = try s.db.prepare(
        "SELECT relation, from_type, from_id, to_type, to_id FROM links WHERE from_id = ? OR to_id = ? " ++
            "ORDER BY relation, from_id, to_id",
    );
    defer q.finalize();
    try shared.bindParams(q, .{ id, id });
    var edges: std.ArrayList(TraceEdge) = .empty;
    while (try q.step()) {
        if (!try entityVisible(s, b, q.text(1), q.text(2)) or !try entityVisible(s, b, q.text(3), q.text(4))) continue;
        try edges.append(a, .{
            .relation = try shared.dup(a, q.text(0)),
            .from_type = try shared.dup(a, q.text(1)),
            .from_id = try shared.dup(a, q.text(2)),
            .to_type = try shared.dup(a, q.text(3)),
            .to_id = try shared.dup(a, q.text(4)),
        });
    }
    return .{ .id = try shared.dup(a, id), .kind = try shared.dup(a, kind), .label = try traceLabel(a, s, id), .edges = edges.items };
}

pub fn entityVisible(s: *Store, b: domain.Binding, kind: []const u8, id: []const u8) !bool {
    const sql = if (std.mem.eql(u8, kind, "source_review"))
        "SELECT sources.scope_id, NULL FROM source_reviews JOIN sources ON sources.id = source_reviews.source_id WHERE source_reviews.id = ?"
    else if (std.mem.eql(u8, kind, "focus_session"))
        "SELECT work_items.scope_id, focus_sessions.profile_id FROM focus_sessions JOIN work_items ON work_items.id = focus_sessions.work_item_id WHERE focus_sessions.id = ?"
    else if (std.mem.eql(u8, kind, "plan"))
        "SELECT NULL, profile_id FROM plans WHERE id = ?"
    else if (std.mem.eql(u8, kind, "review"))
        "SELECT NULL, profile_id FROM reviews WHERE id = ?"
    else if (std.mem.eql(u8, kind, "goal"))
        "SELECT NULL, profile_id FROM goals WHERE id = ?"
    else if (std.mem.eql(u8, kind, "capture"))
        "SELECT scope_id, NULL FROM captures WHERE id = ?"
    else if (std.mem.eql(u8, kind, "work_item"))
        "SELECT scope_id, NULL FROM work_items WHERE id = ?"
    else if (std.mem.eql(u8, kind, "checkpoint"))
        "SELECT checkpoints.scope_id, NULL FROM checkpoints JOIN work_items ON work_items.id = checkpoints.work_item_id AND work_items.scope_id = checkpoints.scope_id WHERE checkpoints.id = ?"
    else if (std.mem.eql(u8, kind, "document"))
        "SELECT scope_id, NULL FROM documents WHERE id = ?"
    else if (std.mem.eql(u8, kind, "source"))
        "SELECT scope_id, NULL FROM sources WHERE id = ?"
    else if (std.mem.eql(u8, kind, "project"))
        "SELECT scope_id, NULL FROM projects WHERE id = ?"
    else
        return false;
    var q = try s.db.prepare(sql);
    defer q.finalize();
    try shared.bindParams(q, .{id});
    if (!try q.step()) return false;
    if (q.optText(0)) |scope| if (!b.allows(scope)) return false;
    if (q.optText(1)) |profile| if (!std.mem.eql(u8, profile, b.profile)) return false;
    return true;
}

/// Evidence and trace checks only need existence inside the document's scope;
/// profile-scoped entities have no scope column and are checked by id alone.
pub fn requireDecision(s: *Store, decision: []const u8, scope: []const u8) !void {
    const kind = entityKind(decision) orelse return errors.invalid("unknown decision id \"{s}\"", .{decision});
    if (!std.mem.eql(u8, kind, "document")) return errors.invalid("unknown decision id \"{s}\"", .{decision});
    if (!try entityLinkedInScope(s, kind, decision, scope)) {
        return errors.fail(.not_found, "decision {s} not found", .{decision});
    }
}

pub fn entityLinkedInScope(s: *Store, kind: []const u8, id: []const u8, scope: []const u8) !bool {
    const has_scope = std.mem.eql(u8, kind, "capture") or std.mem.eql(u8, kind, "work_item") or
        std.mem.eql(u8, kind, "checkpoint") or std.mem.eql(u8, kind, "document");
    const table = if (std.mem.eql(u8, kind, "capture")) "captures" else if (std.mem.eql(u8, kind, "work_item")) "work_items" else if (std.mem.eql(u8, kind, "checkpoint")) "checkpoints" else if (std.mem.eql(u8, kind, "document")) "documents" else if (std.mem.eql(u8, kind, "plan")) "plans" else if (std.mem.eql(u8, kind, "review")) "reviews" else if (std.mem.eql(u8, kind, "focus_session")) "focus_sessions" else if (std.mem.eql(u8, kind, "goal")) "goals" else if (std.mem.eql(u8, kind, "source_review")) "source_reviews" else return false;
    var buf: [128]u8 = undefined;
    const sql = if (has_scope)
        std.fmt.bufPrint(&buf, "SELECT 1 FROM {s} WHERE id = ? AND scope_id = ?", .{table}) catch unreachable
    else
        std.fmt.bufPrint(&buf, "SELECT 1 FROM {s} WHERE id = ?", .{table}) catch unreachable;
    var q = try s.db.prepare(sql);
    defer q.finalize();
    try q.bindText(1, id);
    if (has_scope) try q.bindText(2, scope);
    return try q.step();
}
