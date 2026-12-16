const std = @import("std");
const errors = @import("../errors.zig");
const timeutil = @import("../timeutil.zig");
const domain = @import("../domain.zig");
const jsonw = @import("../json.zig");
const store = @import("store.zig");
const Store = store.Store;
const Timestamp = timeutil.Timestamp;
const shared = @import("shared.zig");

pub const ProcessResult = struct { capture: domain.Capture, work_items: []domain.WorkItem };

pub const FocusStartResult = struct { focus: domain.FocusSession, checkpoints: []const domain.Checkpoint };

pub const SourceReviewResult = struct {
    review: domain.SourceReview,
    captures: []const domain.Capture,
};

const HistoryPayload = union(enum) {
    capture: domain.Capture,
    outcome: domain.Capture,
    work_item: domain.WorkItem,
    move: struct { target: []const u8, fields: []const u8 },
    goal: domain.Goal,
    plan: domain.Plan,
    focus: domain.FocusSession,
    focus_start: FocusStartResult,
    checkpoint: domain.Checkpoint,
    review: domain.Review,
    document: domain.Document,
    source: domain.Source,
    source_review: domain.SourceReview,
    process_result: ProcessResult,
    source_review_result: SourceReviewResult,
    context: domain.Context,
    project: domain.Project,
};

fn writeHistoryPayload(w: *std.Io.Writer, payload: HistoryPayload) !void {
    var o = try jsonw.Obj.init(w);
    switch (payload) {
        .capture => |cap| try cap.write(&o),
        .outcome => |cap| try cap.write(&o),
        .work_item => |item| try item.write(&o),
        // The history payload is stored JSON, not a CLI envelope: field order
        // here matches Go's map marshaling (sorted keys).
        .move => |m| {
            try o.raw("fields", m.fields);
            try o.str("target", m.target);
        },
        .goal => |g| try g.write(&o),
        .plan => |p| try p.write(&o),
        .focus => |f| try f.write(&o),
        // focus start stores the CLI result as a Go map: sorted keys.
        .focus_start => |r| {
            if (r.checkpoints.len > 0) {
                var arr = try o.arr("checkpoints");
                for (r.checkpoints) |cp| {
                    var inner = try arr.obj();
                    try cp.write(&inner);
                    try inner.end();
                }
                try arr.end();
            }
            var inner = try o.obj("focus");
            try r.focus.write(&inner);
            try inner.end();
        },
        .checkpoint => |cp| try cp.write(&o),
        .review => |r| try r.write(&o),
        .document => |d| try d.write(&o),
        .context => |ctx| try ctx.write(&o),
        .project => |p| try p.write(&o),
        .source => |src| try src.write(&o),
        .source_review => |rev| try rev.write(&o),
        // Stored result: Go struct order (review, then captures).
        .source_review_result => |r| {
            var rev = try o.obj("review");
            try r.review.write(&rev);
            try rev.end();
            if (r.captures.len == 0) {
                try o.raw("captures", "null");
            } else {
                var arr = try o.arr("captures");
                for (r.captures) |cap| {
                    var item = try arr.obj();
                    try cap.write(&item);
                    try item.end();
                }
                try arr.end();
            }
        },
        .process_result => |r| {
            var capo = try o.obj("capture");
            try r.capture.write(&capo);
            try capo.end();
            if (r.work_items.len > 0) {
                var arr = try o.arr("work_items");
                for (r.work_items) |item| {
                    var inner = try arr.obj();
                    try item.write(&inner);
                    try inner.end();
                }
                try arr.end();
            }
        },
    }
    try o.end();
}

/// Looks a stored result up under a key whose hash was not part of the key.
/// A mismatch means a different request, so it returns null instead of failing;
/// callers treat that as "no replay" and continue with the write.
pub fn lookupLegacyIdem(
    s: *Store,
    a: std.mem.Allocator,
    command: []const u8,
    key: []const u8,
    hash: *const [64]u8,
) !?[]const u8 {
    var stmt = try s.db.prepare(
        "SELECT request_hash, result_json FROM idempotency_records WHERE command = ? AND idempotency_key = ?",
    );
    defer stmt.finalize();
    try shared.bindParams(stmt, .{ command, key });
    if (try stmt.step() and std.mem.eql(u8, stmt.text(0), hash)) return try shared.dup(a, stmt.text(1));
    return null;
}

pub fn insertHistory(
    s: *Store,
    a: std.mem.Allocator,
    entity: []const u8,
    id: []const u8,
    event: []const u8,
    scope: []const u8,
    profile: []const u8,
    rev: i64,
    payload: HistoryPayload,
    now: Timestamp,
) !void {
    var aw = std.Io.Writer.Allocating.init(a);
    writeHistoryPayload(&aw.writer, payload) catch return errors.invalid("history payload is not serializable", .{});
    const now_s = try shared.fmtTs(a, now);
    var stmt = try s.db.prepare(
        "INSERT INTO history_events (entity_type, entity_id, scope_id, profile_id, event, revision, payload_json, created_at) " ++
            "VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
    );
    defer stmt.finalize();
    try shared.bindParams(stmt, .{
        entity,
        id,
        if (scope.len == 0) null else scope,
        if (profile.len == 0) null else profile,
        event,
        rev,
        aw.written(),
        now_s,
    });
    _ = try stmt.step();
}

/// Records one provenance edge. Links are a set: a repeated edge is ignored.
pub fn insertLink(
    s: *Store,
    a: std.mem.Allocator,
    from_type: []const u8,
    from_id: []const u8,
    to_type: []const u8,
    to_id: []const u8,
    relation: []const u8,
    scope: []const u8,
    now: Timestamp,
) !void {
    var stmt = try s.db.prepare(
        "INSERT OR IGNORE INTO links (from_type, from_id, to_type, to_id, relation, scope_id, created_at) VALUES (?, ?, ?, ?, ?, ?, ?)",
    );
    defer stmt.finalize();
    try shared.bindParams(stmt, .{ from_type, from_id, to_type, to_id, relation, scope, try shared.fmtTs(a, now) });
    _ = try stmt.step();
}

/// Returns the stored result JSON when the key replays, null when the key is
/// new, and a conflict when the payload hash differs.
pub fn lookupIdemStmt(
    s: *Store,
    a: std.mem.Allocator,
    command: []const u8,
    key: []const u8,
    hash: *const [64]u8,
) !?[]const u8 {
    var stmt = try s.db.prepare(
        "SELECT request_hash, result_json FROM idempotency_records WHERE command = ? AND idempotency_key = ?",
    );
    defer stmt.finalize();
    try shared.bindParams(stmt, .{ command, key });
    if (!try stmt.step()) return null;
    if (!std.mem.eql(u8, stmt.text(0), hash)) {
        return errors.fail(.idempotency_conflict, "idempotency key \"{s}\" was already used with a different payload", .{key});
    }
    return try shared.dup(a, stmt.text(1));
}

pub fn writeIdem(
    s: *Store,
    a: std.mem.Allocator,
    command: []const u8,
    key: []const u8,
    hash: *const [64]u8,
    result: HistoryPayload,
    now: Timestamp,
) !void {
    var aw = std.Io.Writer.Allocating.init(a);
    writeHistoryPayload(&aw.writer, result) catch return errors.invalid("result is not serializable", .{});
    const now_s = try shared.fmtTs(a, now);
    var stmt = try s.db.prepare(
        "INSERT INTO idempotency_records (command, idempotency_key, request_hash, result_json, created_at) VALUES (?, ?, ?, ?, ?)",
    );
    defer stmt.finalize();
    try shared.bindParams(stmt, .{ command, key, hash, aw.written(), now_s });
    _ = try stmt.step();
}

pub fn writeBinding(o: *jsonw.Obj, b: domain.Binding) !void {
    var inner = try o.obj("Binding");
    try inner.str("profile", b.profile);
    try inner.str("actor", b.actor);
    if (b.scopes.len == 0) {
        // Go marshals a nil slice as null; hashed payloads depend on it.
        try inner.raw("scopes", "null");
    } else {
        var a = try inner.arr("scopes");
        for (b.scopes) |s| try a.str(s);
        try a.end();
    }
    try inner.end();
}

pub fn writeOptString(o: *jsonw.Obj, name: []const u8, value: ?[]const u8) !void {
    if (value) |v| try o.str(name, v) else try o.raw(name, "null");
}
