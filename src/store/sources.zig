const std = @import("std");
const errors = @import("../errors.zig");
const timeutil = @import("../timeutil.zig");
const domain = @import("../domain.zig");
const jsonw = @import("../json.zig");
const store = @import("store.zig");
const Store = store.Store;
const Timestamp = timeutil.Timestamp;
const shared = @import("shared.zig");
const records = @import("records.zig");
const history = @import("history.zig");
const registry = @import("registry.zig");
const inbox = @import("inbox.zig");

const source_columns = "id, name, scope_id, kind, connector, provider, connection_ref, non_secret_query, cadence, " ++
    "auth_state, coverage_state, cursor, last_attempt_at, last_success_at, created_at, updated_at, reported_cursor, last_reported_at";

fn scanSource(a: std.mem.Allocator, stmt: anytype) !domain.Source {
    return records.scanEntity(domain.Source, &domain.source_specs, a, stmt);
}

pub fn listSources(s: *Store, a: std.mem.Allocator, b: domain.Binding) ![]domain.Source {
    try shared.validateBinding(b);
    const clause = try shared.scopeFilter(a, b.scopes.len);
    const sql = try std.fmt.allocPrint(a, "SELECT " ++ source_columns ++ " FROM sources WHERE scope_id IN ({s}) ORDER BY id ASC", .{clause});
    var stmt = try s.db.prepare(sql);
    defer stmt.finalize();
    _ = try shared.scopeArgs(stmt, 1, b);
    var list = std.ArrayList(domain.Source).empty;
    while (try stmt.step()) try list.append(a, try scanSource(a, stmt));
    return list.items;
}

fn validSourceId(id: []const u8) bool {
    if (id.len < 2 or id.len > 64) return false;
    if (!std.ascii.isLower(id[0])) return false;
    for (id[1..]) |ch| {
        if (!(std.ascii.isLower(ch) or std.ascii.isDigit(ch) or ch == '_' or ch == '-')) return false;
    }
    return true;
}

pub const SourceCmd = struct {
    binding: domain.Binding,
    id: []const u8,
    name: []const u8,
    scope: []const u8,
    kind: []const u8,
    connector: []const u8,
    provider: []const u8 = "",
    connection_ref: []const u8 = "",
    non_secret_query: []const u8 = "",
    cadence: []const u8 = "",
};

fn validateSourceCmd(a: std.mem.Allocator, cmd: SourceCmd) !void {
    try shared.validateBinding(cmd.binding);
    if (!validSourceId(cmd.id)) return errors.invalid("source id must match [a-z][a-z0-9_-]{{1,63}}", .{});
    if (shared.trimmed(cmd.name).len == 0) return errors.invalid("source name is required", .{});
    if (!std.mem.eql(u8, cmd.kind, "capture") and !std.mem.eql(u8, cmd.kind, "calendar")) {
        return errors.invalid("unknown source kind \"{s}\"", .{cmd.kind});
    }
    if (!std.mem.eql(u8, cmd.connector, "manual") and
        !std.mem.eql(u8, cmd.connector, "directory") and
        !std.mem.eql(u8, cmd.connector, "host_mcp") and
        !std.mem.eql(u8, cmd.connector, "host_cli"))
    {
        return errors.invalid("unknown source connector \"{s}\"", .{cmd.connector});
    }
    if (cmd.scope.len == 0) return errors.invalid("source scope is required", .{});
    if (!cmd.binding.allows(cmd.scope)) {
        return errors.fail(.scope_denied, "scope {s} is outside the active scopes", .{cmd.scope});
    }
    if (std.mem.eql(u8, cmd.connector, "directory")) {
        _ = parseDirectoryRoots(a, cmd.id, cmd.connection_ref) catch |e| return e;
    }
}

fn sameSourceConfig(a: domain.Source, cmd: SourceCmd) bool {
    return std.mem.eql(u8, a.name, cmd.name) and
        std.mem.eql(u8, a.scope, cmd.scope) and
        std.mem.eql(u8, a.kind, cmd.kind) and
        std.mem.eql(u8, a.connector, cmd.connector) and
        std.mem.eql(u8, a.provider, cmd.provider) and
        std.mem.eql(u8, a.connection_ref, cmd.connection_ref) and
        std.mem.eql(u8, a.non_secret_query, cmd.non_secret_query) and
        std.mem.eql(u8, a.cadence, cmd.cadence);
}

fn loadSourceAny(s: *Store, a: std.mem.Allocator, id: []const u8) !?domain.Source {
    var q = try s.db.prepare("SELECT " ++ source_columns ++ " FROM sources WHERE id = ?");
    defer q.finalize();
    try shared.bindParams(q, .{id});
    if (!try q.step()) return null;
    return try scanSource(a, q);
}

pub fn loadSourceScope(s: *Store, a: std.mem.Allocator, b: domain.Binding, id: []const u8) !domain.Source {
    const clause = try shared.scopeFilter(a, b.scopes.len);
    const sql = try std.fmt.allocPrint(a, "SELECT " ++ source_columns ++ " FROM sources WHERE id = ? AND scope_id IN ({s})", .{clause});
    var q = try s.db.prepare(sql);
    defer q.finalize();
    try shared.bindParams(q, .{id});
    _ = try shared.scopeArgs(q, 2, b);
    if (!try q.step()) return shared.rowAccessError(s, "sources", "source", id);
    return try scanSource(a, q);
}

fn refuseReusedSourceId(s: *Store, id: []const u8) !void {
    var q = try s.db.prepare("SELECT 1 FROM history_events WHERE entity_type = 'source' AND entity_id = ? AND event = 'deleted' LIMIT 1");
    defer q.finalize();
    try shared.bindParams(q, .{id});
    if (try q.step()) {
        return errors.fail(.conflict, "source id {s} was deleted and cannot be reused; choose another id", .{id});
    }
}

pub fn addSource(s: *Store, a: std.mem.Allocator, cmd: SourceCmd, now: Timestamp) !domain.Source {
    try validateSourceCmd(a, cmd);
    const now_s = try shared.fmtTs(a, now);

    try s.begin();
    errdefer s.rollback();
    try registry.requireScopeDeclared(s, cmd.scope);
    if (try loadSourceAny(s, a, cmd.id)) |existing| {
        try s.commit();
        if (sameSourceConfig(existing, cmd)) return existing;
        return errors.fail(.conflict, "source id {s} is already registered; choose another id", .{cmd.id});
    }
    try refuseReusedSourceId(s, cmd.id);
    const src = domain.Source{
        .id = try shared.dup(a, cmd.id),
        .name = try shared.dup(a, cmd.name),
        .scope = try shared.dup(a, cmd.scope),
        .kind = try shared.dup(a, cmd.kind),
        .connector = try shared.dup(a, cmd.connector),
        .provider = try shared.dup(a, cmd.provider),
        .connection_ref = try shared.dup(a, cmd.connection_ref),
        .non_secret_query = try shared.dup(a, cmd.non_secret_query),
        .cadence = try shared.dup(a, cmd.cadence),
        .auth_state = "unknown",
        .coverage = "unknown",
        .cursor = "",
        .created_at = now_s,
        .updated_at = now_s,
    };
    var ins = try s.db.prepare(
        "INSERT INTO sources (id, name, scope_id, kind, connector, provider, connection_ref, non_secret_query, cadence, " ++
            "auth_state, coverage_state, cursor, last_attempt_at, last_success_at, created_at, updated_at) " ++
            "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, '', NULL, NULL, ?, ?)",
    );
    defer ins.finalize();
    try shared.bindParams(ins, .{ src.id, src.name, src.scope, src.kind, src.connector, src.provider, src.connection_ref, src.non_secret_query, src.cadence, src.auth_state, src.coverage, src.created_at, src.updated_at });
    _ = try ins.step();
    try history.insertHistory(s, a, "source", src.id, "created", src.scope, "", 1, .{ .source = src }, now);
    try s.commit();
    return src;
}

fn sourceDeleteCommand(a: std.mem.Allocator, b: domain.Binding) ![64]u8 {
    const scopes = try a.dupe([]const u8, b.scopes);
    std.mem.sort([]const u8, scopes, {}, shared.lessStr);
    var aw = std.Io.Writer.Allocating.init(a);
    try aw.writer.print("source_delete:{s}\x00", .{b.profile});
    try aw.writer.print("{s}\x00", .{b.actor});
    var first = true;
    for (scopes) |sc| {
        if (!first) try aw.writer.writeByte(0);
        first = false;
        try aw.writer.writeAll(sc);
    }
    return store.sha256hex(aw.written());
}

fn sourceFromValue(a: std.mem.Allocator, v: std.json.Value) !domain.Source {
    return records.parseStored(domain.Source, a, v);
}

pub fn deleteSource(s: *Store, a: std.mem.Allocator, b: domain.Binding, id: []const u8, key: []const u8, now: Timestamp) !domain.Source {
    try shared.validateBinding(b);
    if (!validSourceId(id)) return errors.invalid("source id must match [a-z][a-z0-9_-]{{1,63}}", .{});
    const command = try sourceDeleteCommand(a, b);
    var req = std.Io.Writer.Allocating.init(a);
    var ro = try jsonw.Obj.init(&req.writer);
    try ro.str("command", &command);
    try ro.str("id", id);
    try ro.end();
    const hash = store.sha256hex(req.written());

    try s.begin();
    errdefer s.rollback();
    if (key.len > 0) {
        if (try history.lookupIdemStmt(s, a, "source_delete", key, &hash)) |stored| {
            const parsed = std.json.parseFromSlice(std.json.Value, a, stored, .{}) catch
                return errors.invalid("stored source result is not valid JSON", .{});
            const out = try sourceFromValue(a, parsed.value);
            try s.commit();
            return out;
        }
    }
    const src = try loadSourceScope(s, a, b, id);
    const sql = try std.fmt.allocPrint(a, "SELECT " ++
        "(SELECT count(*) FROM captures c WHERE c.source_id = ? AND c.scope_id = ? AND NOT " ++
        "(c.source_id = 'legacy' AND EXISTS (SELECT 1 FROM history_events h WHERE h.entity_type = 'capture' AND h.entity_id = c.id AND h.scope_id = c.scope_id AND h.event = 'imported'))), " ++
        "(SELECT count(*) FROM source_reviews WHERE source_id = ?)", .{});
    var q = try s.db.prepare(sql);
    defer q.finalize();
    try shared.bindParams(q, .{ id, src.scope, id });
    _ = try q.step();
    const captures = q.int(0);
    const reviews = q.int(1);
    if (captures > 0 or reviews > 0) {
        return errors.fail(.conflict, "source {s} is referenced by {d} captures and {d} reviews; it cannot be deleted", .{ id, captures, reviews });
    }
    var del = try s.db.prepare("DELETE FROM sources WHERE id = ? AND scope_id = ?");
    defer del.finalize();
    try shared.bindParams(del, .{ id, src.scope });
    _ = try del.step();
    try history.insertHistory(s, a, "source", src.id, "deleted", src.scope, "", 1, .{ .source = src }, now);
    if (key.len > 0) try history.writeIdem(s, a, "source_delete", key, &hash, .{ .source = src }, now);
    try s.commit();
    return src;
}

const SourceReviewCmd = struct {
    binding: domain.Binding,
    source_id: []const u8,
    batch_id: []const u8,
    key: []const u8,
    result_kind: []const u8 = "reported",
    retrieval: domain.SourceRetrieval = .{},
    items: []const domain.SourceItem = &.{},
};

/// The `body_ref` a provider summary may carry: where the full body lives when
/// only an excerpt was ingested.
fn metadataBodyRef(a: std.mem.Allocator, summary: ?[]const u8) !?[]const u8 {
    const raw = summary orelse return null;
    const parsed = std.json.parseFromSlice(std.json.Value, a, raw, .{}) catch return null;
    if (parsed.value != .object) return null;
    const ref = jsonw.strField(parsed.value, "body_ref") orelse return null;
    if (ref.len == 0) return null;
    return try shared.dup(a, ref);
}

fn validateSourceItem(item: domain.SourceItem) !void {
    if (shared.trimmed(item.original_text).len == 0) return errors.invalid("source item text is required", .{});
    if (item.original_text.len > 64 * 1024) return errors.invalid("source item text exceeds {d} bytes", .{64 * 1024});
    if (!std.unicode.utf8ValidateSlice(item.original_text)) return errors.invalid("source item text must be valid UTF-8", .{});
    const has_id = item.external_id.len > 0;
    const has_rev = item.external_revision.len > 0;
    if (has_id != has_rev) return errors.invalid("external id and external revision must be provided together", .{});
}

fn validateSourceReviewCmd(cmd: SourceReviewCmd) !void {
    try shared.validateBinding(cmd.binding);
    if (!validSourceId(cmd.source_id)) return errors.invalid("source id must match [a-z][a-z0-9_-]{{1,63}}", .{});
    if (shared.trimmed(cmd.batch_id).len == 0) return errors.invalid("batch id is required", .{});
    try shared.requireKey(cmd.key);
    if (!std.mem.eql(u8, cmd.result_kind, "observed") and !std.mem.eql(u8, cmd.result_kind, "reported")) {
        return errors.invalid("unknown result kind \"{s}\"", .{cmd.result_kind});
    }
    if (cmd.items.len > 500) return errors.invalid("source batch exceeds 500 items", .{});
    for (cmd.items, 0..) |item, i| {
        validateSourceItem(item) catch |e| {
            if (e == error.Ztd) {
                var tmp: [4096]u8 = undefined;
                return errors.invalid("source item {d}: {s}", .{ i, errors.detailCopy(&tmp) });
            }
            return e;
        };
    }
}

fn sourceReviewCoverage(cmd: SourceReviewCmd) []const u8 {
    const failures = if (cmd.retrieval.failures) |f| f.len else 0;
    if (std.mem.eql(u8, cmd.result_kind, "observed")) {
        if (cmd.retrieval.complete_window and !cmd.retrieval.truncated and failures == 0) return "complete";
        return "partial";
    }
    if (cmd.items.len == 0 and failures > 0) return "failed";
    if (failures > 0 or cmd.retrieval.truncated) return "partial";
    return "unverified";
}

fn writeSourceReviewRequest(w: *std.Io.Writer, cmd: SourceReviewCmd) !void {
    var o = try jsonw.Obj.init(w);
    try history.writeBinding(&o, cmd.binding);
    try o.str("SourceID", cmd.source_id);
    try o.str("BatchID", cmd.batch_id);
    try o.str("Key", cmd.key);
    try o.str("ResultKind", cmd.result_kind);
    var r = try o.obj("Retrieval");
    try cmd.retrieval.write(&r);
    try r.end();
    var items = try o.arr("Items");
    for (cmd.items) |item| {
        var it = try items.obj();
        try it.str("external_id", item.external_id);
        try it.str("external_revision", item.external_revision);
        try it.str("original_text", item.original_text);
        if (item.source_uri) |v| try it.str("source_uri", v);
        if (item.occurred_at) |v| try it.str("occurred_at", v);
        if (item.provider_metadata_summary) |v| try it.str("provider_metadata_summary", v);
        try it.end();
    }
    try items.end();
    try o.end();
}

pub fn recordSourceReview(s: *Store, a: std.mem.Allocator, cmd: SourceReviewCmd, now: Timestamp) !history.SourceReviewResult {
    try validateSourceReviewCmd(cmd);
    if (!std.mem.eql(u8, cmd.result_kind, "reported")) return errors.invalid("observed reviews require a directory scan", .{});
    var req = std.Io.Writer.Allocating.init(a);
    try writeSourceReviewRequest(&req.writer, cmd);
    const hash = store.sha256hex(req.written());
    return recordSourceReviewWithHash(s, a, cmd, &hash, null, now);
}

pub fn recordSourceReviewWithHash(s: *Store, a: std.mem.Allocator, cmd: SourceReviewCmd, hash: *const [64]u8, source_snapshot: ?domain.Source, now: Timestamp) !history.SourceReviewResult {
    try validateSourceReviewCmd(cmd);
    const now_s = try shared.fmtTs(a, now);
    const date = try shared.idDate(a, now);

    try s.begin();
    errdefer s.rollback();
    const src = try loadSourceScope(s, a, cmd.binding, cmd.source_id);
    if (try history.lookupIdemStmt(s, a, "source_review", cmd.key, hash)) |stored| {
        const parsed = std.json.parseFromSlice(std.json.Value, a, stored, .{}) catch
            return errors.invalid("stored source review result is not valid JSON", .{});
        const out = try sourceReviewResultFromValue(a, parsed.value);
        try s.commit();
        return out;
    }
    if (source_snapshot) |original| {
        if (!std.mem.eql(u8, src.scope, original.scope) or !std.mem.eql(u8, src.connector, original.connector) or
            !std.mem.eql(u8, src.connection_ref, original.connection_ref))
            return errors.fail(.conflict, "source configuration changed during scan", .{});
    }
    const coverage = sourceReviewCoverage(cmd);

    const failure_count = if (cmd.retrieval.failures) |f| f.len else 0;
    var cursor = src.cursor;
    if (std.mem.eql(u8, cmd.result_kind, "observed") and cmd.retrieval.complete_window and
        !cmd.retrieval.truncated and failure_count == 0)
    {
        if (cmd.retrieval.cursor.len > 0 and
            (src.cursor.len == 0 or std.mem.order(u8, cmd.retrieval.cursor, src.cursor) == .gt))
            cursor = try shared.dup(a, cmd.retrieval.cursor);
    }
    var last_success = src.last_success_at;
    if (std.mem.eql(u8, cmd.result_kind, "observed") and failure_count == 0) {
        last_success = try shared.dup(a, now_s);
    }
    // The reported watermark is an advisory hint: it records where the host
    // said it read, without claiming coverage.
    var reported_cursor = src.reported_cursor;
    var last_reported = src.last_reported_at;
    if (std.mem.eql(u8, cmd.result_kind, "reported")) {
        reported_cursor = try shared.dup(a, cmd.retrieval.cursor);
        last_reported = try shared.dup(a, now_s);
    }

    var rid = std.Io.Writer.Allocating.init(a);
    try rid.writer.print("SR-{s}-{d:0>3}", .{ date, @as(u32, @intCast(try store.nextDailySeq(s.db, "source_reviews", try std.fmt.allocPrint(a, "SR-{s}-", .{date})))) });

    var review = domain.SourceReview{
        .id = rid.written(),
        .source_id = src.id,
        .batch_id = try shared.dup(a, cmd.batch_id),
        .result_kind = try shared.dup(a, cmd.result_kind),
        .coverage = coverage,
        .retrieval = cmd.retrieval,
        .capture_ids = null,
        .created_at = now_s,
    };
    if (source_snapshot != null) {
        review.retrieval.cursor = cursor;
        review.retrieval.window = try std.fmt.allocPrint(a, "{s}..{s}", .{ src.cursor, cursor });
    }

    var ins = try s.db.prepare(
        "INSERT INTO source_reviews (id, source_id, batch_id, idempotency_key, request_hash, result_kind, coverage_state, retrieval_json, created_at) " ++
            "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
    );
    defer ins.finalize();
    var rj = std.Io.Writer.Allocating.init(a);
    var rjo = try jsonw.Obj.init(&rj.writer);
    try review.retrieval.write(&rjo);
    try rjo.end();
    try shared.bindParams(ins, .{ review.id, review.source_id, review.batch_id, cmd.key, hash, review.result_kind, review.coverage, rj.written(), review.created_at });
    _ = ins.step() catch |e| {
        if (e == error.Ztd) {
            const msg = errors.detail();
            if (std.mem.indexOf(u8, msg, "source_reviews.batch_id") != null) {
                return errors.fail(.conflict, "batch {s} was already recorded for source {s}", .{ cmd.batch_id, cmd.source_id });
            }
            if (std.mem.indexOf(u8, msg, "source_reviews.idempotency_key") != null) {
                return errors.fail(.conflict, "idempotency key was already recorded for source {s}", .{cmd.source_id});
            }
        }
        return e;
    };

    var captures: std.ArrayList(domain.Capture) = .empty;
    var capture_ids: std.ArrayList([]const u8) = .empty;
    for (cmd.items) |item| {
        if (item.external_id.len > 0) {
            var q = try s.db.prepare(
                "SELECT 1 FROM captures WHERE scope_id = ? AND source_id = ? AND external_id = ? AND external_revision = ?",
            );
            defer q.finalize();
            try shared.bindParams(q, .{ src.scope, src.id, item.external_id, item.external_revision });
            if (try q.step()) continue;
        }
        const cap_id = try std.fmt.allocPrint(a, "C-{s}-{d:0>3}", .{
            date, @as(u32, @intCast(try store.nextDailySeq(s.db, "captures", try std.fmt.allocPrint(a, "C-{s}-", .{date})))),
        });
        // Copied into the arena: the capture outlives this loop iteration, so a
        // pointer to the stack buffer would dangle (garbage on other ABIs).
        const content_hash = try shared.dup(a, &store.sha256hex(item.original_text));
        const ext_id: ?[]const u8 = if (item.external_id.len > 0) item.external_id else null;
        const ext_rev: ?[]const u8 = if (item.external_id.len > 0) item.external_revision else null;
        const cap = domain.Capture{
            .id = cap_id,
            .scope = src.scope,
            .source_id = src.id,
            .external_id = ext_id,
            .external_revision = ext_rev,
            .original_text = item.original_text,
            .content_hash = content_hash,
            .source_uri = item.source_uri,
            .occurred_at = item.occurred_at,
            .captured_at = now_s,
            .state = "pending",
            .outcome = null,
            .review_after = null,
            .revision = 1,
        };
        var ci = try s.db.prepare(
            "INSERT INTO captures (id, scope_id, source_id, source_review_id, batch_id, provider_metadata, external_id, external_revision, original_text, content_hash, source_uri, body_ref, occurred_at, captured_at, processing_state, processing_outcome, review_after, revision) " ++
                "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'pending', NULL, NULL, 1)",
        );
        defer ci.finalize();
        try shared.bindParams(ci, .{ cap.id, cap.scope, cap.source_id, review.id, cmd.batch_id, item.provider_metadata_summary orelse "{}", cap.external_id, cap.external_revision, cap.original_text, cap.content_hash, cap.source_uri, try metadataBodyRef(a, item.provider_metadata_summary), cap.occurred_at, cap.captured_at });
        _ = try ci.step();
        try history.insertHistory(s, a, "capture", cap.id, "captured", cap.scope, "", 1, .{ .capture = cap }, now);
        try history.insertLink(s, a, "source_review", review.id, "capture", cap.id, "produced", cap.scope, now);
        try captures.append(a, cap);
        try capture_ids.append(a, cap.id);
    }
    if (capture_ids.items.len > 0) review.capture_ids = capture_ids.items;

    var up = try s.db.prepare(
        "UPDATE sources SET coverage_state = ?, last_attempt_at = ?, last_success_at = ?, cursor = ?, updated_at = ?, " ++
            "reported_cursor = ?, last_reported_at = ? WHERE id = ?",
    );
    defer up.finalize();
    try shared.bindParams(up, .{ coverage, now_s, last_success, cursor, now_s, reported_cursor, last_reported, src.id });
    _ = try up.step();

    try history.insertHistory(s, a, "source_review", review.id, "recorded", src.scope, "", 1, .{ .source_review = review }, now);
    const out = history.SourceReviewResult{ .review = review, .captures = captures.items };
    try history.writeIdem(s, a, "source_review", cmd.key, hash, .{ .source_review_result = out }, now);
    try s.commit();
    return out;
}

pub fn sourceReviewResultFromValue(a: std.mem.Allocator, v: std.json.Value) !history.SourceReviewResult {
    const rev_value = jsonw.field(v, "review") orelse return errors.invalid("stored source review is missing review", .{});
    var captures: std.ArrayList(domain.Capture) = .empty;
    if (jsonw.arrField(v, "captures")) |list| {
        for (list) |item| try captures.append(a, try inbox.captureFromValue(a, item));
    }
    return .{
        .review = try records.entityFromValue(domain.SourceReview, &domain.source_review_specs, a, rev_value),
        .captures = captures.items,
    };
}

/// Synchronizes a user-owned source configuration: inserts new sources and
/// updates changed ones, keeping coverage, cursor and auth state.
pub fn applySources(s: *Store, a: std.mem.Allocator, cmds: []const SourceCmd, now: Timestamp) ![]const domain.Source {
    if (cmds.len == 0) return errors.invalid("source configuration is empty", .{});
    if (cmds.len > 200) return errors.invalid("source configuration exceeds 200 entries", .{});
    for (cmds, 0..) |cmd, i| {
        try validateSourceCmd(a, cmd);
        for (cmds[0..i]) |prev| {
            if (std.mem.eql(u8, prev.id, cmd.id)) return errors.invalid("duplicate source id {s}", .{cmd.id});
        }
    }
    const now_s = try shared.fmtTs(a, now);
    try s.begin();
    errdefer s.rollback();
    var out: std.ArrayList(domain.Source) = .empty;
    for (cmds) |cmd| {
        try registry.requireScopeDeclared(s, cmd.scope);
        if (try loadSourceAny(s, a, cmd.id)) |existing| {
            if (!std.mem.eql(u8, existing.scope, cmd.scope)) {
                return errors.fail(.conflict, "source id {s} is already registered; choose another id", .{cmd.id});
            }
            if (sameSourceConfig(existing, cmd)) {
                try out.append(a, existing);
                continue;
            }
            var upd = try s.db.prepare(
                "UPDATE sources SET name = ?, kind = ?, connector = ?, provider = ?, connection_ref = ?, " ++
                    "non_secret_query = ?, cadence = ?, updated_at = ? WHERE id = ?",
            );
            defer upd.finalize();
            try shared.bindParams(upd, .{ cmd.name, cmd.kind, cmd.connector, cmd.provider, cmd.connection_ref, cmd.non_secret_query, cmd.cadence, now_s, cmd.id });
            _ = try upd.step();
            const updated = domain.Source{
                .id = existing.id,
                .name = try shared.dup(a, cmd.name),
                .scope = existing.scope,
                .kind = try shared.dup(a, cmd.kind),
                .connector = try shared.dup(a, cmd.connector),
                .provider = try shared.dup(a, cmd.provider),
                .connection_ref = try shared.dup(a, cmd.connection_ref),
                .non_secret_query = try shared.dup(a, cmd.non_secret_query),
                .cadence = try shared.dup(a, cmd.cadence),
                .auth_state = existing.auth_state,
                .coverage = existing.coverage,
                .cursor = existing.cursor,
                .last_attempt_at = existing.last_attempt_at,
                .last_success_at = existing.last_success_at,
                .created_at = existing.created_at,
                .updated_at = now_s,
            };
            try history.insertHistory(s, a, "source", updated.id, "updated", updated.scope, "", 1, .{ .source = updated }, now);
            try out.append(a, updated);
            continue;
        }
        try refuseReusedSourceId(s, cmd.id);
        const src = domain.Source{
            .id = try shared.dup(a, cmd.id),
            .name = try shared.dup(a, cmd.name),
            .scope = try shared.dup(a, cmd.scope),
            .kind = try shared.dup(a, cmd.kind),
            .connector = try shared.dup(a, cmd.connector),
            .provider = try shared.dup(a, cmd.provider),
            .connection_ref = try shared.dup(a, cmd.connection_ref),
            .non_secret_query = try shared.dup(a, cmd.non_secret_query),
            .cadence = try shared.dup(a, cmd.cadence),
            .auth_state = "unknown",
            .coverage = "unknown",
            .cursor = "",
            .created_at = now_s,
            .updated_at = now_s,
        };
        var ins = try s.db.prepare(
            "INSERT INTO sources (id, name, scope_id, kind, connector, provider, connection_ref, non_secret_query, cadence, " ++
                "auth_state, coverage_state, cursor, last_attempt_at, last_success_at, created_at, updated_at) " ++
                "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, '', NULL, NULL, ?, ?)",
        );
        defer ins.finalize();
        try shared.bindParams(ins, .{ src.id, src.name, src.scope, src.kind, src.connector, src.provider, src.connection_ref, src.non_secret_query, src.cadence, src.auth_state, src.coverage, src.created_at, src.updated_at });
        _ = try ins.step();
        try history.insertHistory(s, a, "source", src.id, "created", src.scope, "", 1, .{ .source = src }, now);
        try out.append(a, src);
    }
    try s.commit();
    return out.items;
}

pub fn parseDirectoryRoots(a: std.mem.Allocator, id: []const u8, connection_ref: []const u8) ![]const []const u8 {
    const parsed = std.json.parseFromSlice(std.json.Value, a, connection_ref, .{}) catch
        return errors.invalid("directory source {s} must list its roots as a JSON array of absolute paths in connection_ref", .{id});
    if (parsed.value != .array) {
        return errors.invalid("directory source {s} must list its roots as a JSON array of absolute paths in connection_ref", .{id});
    }
    var roots: std.ArrayList([]const u8) = .empty;
    for (parsed.value.array.items) |item| {
        if (item != .string) {
            return errors.invalid("directory source {s} must list its roots as a JSON array of absolute paths in connection_ref", .{id});
        }
        if (!std.Io.Dir.path.isAbsolute(item.string)) {
            return errors.invalid("directory root {s} must be an absolute path", .{item.string});
        }
        try roots.append(a, try shared.dup(a, item.string));
    }
    if (roots.items.len == 0) return errors.invalid("directory source {s} needs at least one root", .{id});
    return roots.items;
}
