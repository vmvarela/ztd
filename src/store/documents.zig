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
const trace = @import("trace.zig");

const document_columns = "id, scope_id, kind, slug, title, body, status, revision, created_at, updated_at, record_kind, rationale, options_json, approved_by, approved_at, valid_from, supersedes_id";
const joined_document_columns = "documents.id, documents.scope_id, documents.kind, documents.slug, documents.title, documents.body, documents.status, documents.revision, documents.created_at, documents.updated_at, documents.record_kind, documents.rationale, documents.options_json, documents.approved_by, documents.approved_at, documents.valid_from, documents.supersedes_id";

pub const document_kinds = [_][]const u8{
    "knowledge", "knowledge_index", "project_note", "plan_daily", "plan_weekly",
    "review",    "journal",         "calendar",     "adoption",   "passion",
    "routine",
};

fn validDocumentKind(kind: []const u8) bool {
    for (document_kinds) |k| if (std.mem.eql(u8, k, kind)) return true;
    return false;
}

fn validDocumentStatus(status: []const u8) bool {
    return std.mem.eql(u8, status, "draft") or
        std.mem.eql(u8, status, "verified") or
        std.mem.eql(u8, status, "superseded");
}

fn validDocumentSlug(slug: []const u8) bool {
    if (slug.len == 0) return false;
    for (slug) |ch| {
        if (!(std.ascii.isAlphanumeric(ch) or ch == '.' or ch == '_' or ch == '/' or ch == '-')) return false;
    }
    return true;
}

fn scanDocument(a: std.mem.Allocator, stmt: anytype) !domain.Document {
    return records.scanEntity(domain.Document, &domain.document_specs, a, stmt);
}

fn documentFromValue(a: std.mem.Allocator, v: std.json.Value) !domain.Document {
    if (jsonw.strField(v, "id") == null) return errors.invalid("document result is missing id", .{});
    return records.entityFromValue(domain.Document, &domain.document_specs, a, v);
}

const DocumentCmd = struct {
    binding: domain.Binding,
    scope: []const u8 = "",
    kind: []const u8,
    slug: []const u8,
    title: []const u8,
    body: []const u8,
    status: []const u8 = "draft",
    expected: i64 = 0,
    draft_only: bool = false,
    record_kind: []const u8 = "",
    rationale: []const u8 = "",
    options_json: []const u8 = "",
    evidence: []const []const u8 = &.{},
    approved_by: []const u8 = "",
    valid_from: []const u8 = "",
};

const record_kinds = [_][]const u8{ "fact", "decision", "constraint", "procedure", "reference" };

fn validRecordKind(kind: []const u8) bool {
    for (record_kinds) |k| if (std.mem.eql(u8, k, kind)) return true;
    return false;
}

fn validateDocumentCmd(cmd: DocumentCmd) !void {
    try shared.validateBinding(cmd.binding);
    if (cmd.scope.len > 0 and !cmd.binding.allows(cmd.scope)) {
        return errors.fail(.scope_denied, "document scope is outside this binding", .{});
    }
    if (!validDocumentKind(cmd.kind)) {
        return errors.invalid("unknown document kind \"{s}\"", .{cmd.kind});
    }
    if (!validDocumentStatus(cmd.status)) {
        return errors.invalid("unknown document status \"{s}\" (want draft, verified or superseded)", .{cmd.status});
    }
    // Superseded is a verdict produced by `doc supersede`, never a plain write:
    // setting it directly can leave a dead document or two live versions.
    if (std.mem.eql(u8, cmd.status, "superseded")) {
        return errors.invalid("use `doc supersede OLD NEW` to supersede a document", .{});
    }
    if (!validDocumentSlug(cmd.slug)) {
        return errors.invalid("document slug must be non-empty and use only letters, digits, -, _, / and .", .{});
    }
    if (shared.trimmed(cmd.title).len == 0) return errors.invalid("document title is required", .{});
    if (shared.trimmed(cmd.body).len == 0) return errors.invalid("document body is required", .{});
    if (cmd.expected < 0) return errors.invalid("expected revision cannot be negative", .{});
    if (cmd.draft_only and !std.mem.eql(u8, cmd.status, "draft")) {
        return errors.invalid("draft-only write cannot set status \"{s}\" (want draft)", .{cmd.status});
    }
    if (cmd.record_kind.len > 0 and !validRecordKind(cmd.record_kind)) {
        return errors.invalid("unknown record kind \"{s}\" (want fact, decision, constraint, procedure or reference)", .{cmd.record_kind});
    }
    if (cmd.options_json.len > 0) {
        const parsed = std.json.parseFromSlice(std.json.Value, std.heap.page_allocator, cmd.options_json, .{}) catch
            return errors.invalid("options must be a JSON array", .{});
        defer parsed.deinit();
        if (parsed.value != .array) return errors.invalid("options must be a JSON array", .{});
    }
    for (cmd.evidence) |id| {
        if (shared.trimmed(id).len == 0) return errors.invalid("evidence id must not be blank", .{});
    }
}

fn writeDocumentRequest(w: *std.Io.Writer, cmd: DocumentCmd) !void {
    var o = try jsonw.Obj.init(w);
    try history.writeBinding(&o, .{ .profile = "", .actor = "", .scopes = &.{} });
    try o.str("Kind", cmd.kind);
    try o.str("Slug", cmd.slug);
    try o.str("Title", cmd.title);
    try o.str("Body", cmd.body);
    try o.str("Status", cmd.status);
    try o.int("Expected", cmd.expected);
    try o.str("RecordKind", cmd.record_kind);
    try o.str("Rationale", cmd.rationale);
    try o.str("Options", cmd.options_json);
    var ev = try o.arr("Evidence");
    for (cmd.evidence) |id| try ev.str(id);
    try ev.end();
    try o.str("ApprovedBy", cmd.approved_by);
    try o.str("ValidFrom", cmd.valid_from);
    try o.end();
}

pub fn putDocument(s: *Store, a: std.mem.Allocator, cmd: DocumentCmd, now: Timestamp) !domain.Document {
    try s.begin();
    errdefer s.rollback();
    const out = try putDocumentInTransaction(s, a, cmd, now);
    try s.commit();
    return out;
}

fn putDocumentInTransaction(s: *Store, a: std.mem.Allocator, cmd: DocumentCmd, now: Timestamp) !domain.Document {
    try validateDocumentCmd(cmd);
    const scope = if (cmd.scope.len > 0) cmd.scope else cmd.binding.scopes[0];

    var aw = std.Io.Writer.Allocating.init(a);
    try writeDocumentRequest(&aw.writer, cmd);
    const hash = store.sha256hex(aw.written());
    const key = try std.fmt.allocPrint(a, "{s}|{s}|{s}|{d}|{s}", .{ scope, cmd.kind, cmd.slug, cmd.expected, &hash });
    const keyed = cmd.expected != 0 or cmd.draft_only;
    if (keyed) {
        if (try history.lookupIdemStmt(s, a, "doc put", key, &hash)) |stored| return docFromStored(a, stored);
        // Releases before this key carried the hash stored the same request
        // under scope|kind|slug|expected; a retry after upgrade must replay.
        const legacy_key = try std.fmt.allocPrint(a, "{s}|{s}|{s}|{d}", .{ scope, cmd.kind, cmd.slug, cmd.expected });
        if (try history.lookupLegacyIdem(s, a, "doc put", legacy_key, &hash)) |stored| return docFromStored(a, stored);
    }
    try registry.requireScopeDeclared(s, scope);

    var existing: ?domain.Document = null;
    {
        var q = try s.db.prepare("SELECT " ++ document_columns ++ " FROM documents WHERE scope_id = ? AND kind = ? AND slug = ?");
        defer q.finalize();
        try shared.bindParams(q, .{ scope, cmd.kind, cmd.slug });
        if (try q.step()) existing = try scanDocument(a, q);
    }

    const now_s = try shared.fmtTs(a, now);
    const event: []const u8 = if (existing) |e| blk: {
        if (cmd.draft_only and cmd.expected == 0) {
            return errors.fail(
                .stale_revision,
                "document {s}/{s} already exists at revision {d} in scope {s}, so expected must be its current revision",
                .{ cmd.kind, cmd.slug, e.revision, scope },
            );
        }
        if (cmd.expected != 0 and cmd.expected != e.revision) {
            return errors.fail(.stale_revision, "document {s}/{s} is at revision {d}, expected {d}", .{ cmd.kind, cmd.slug, e.revision, cmd.expected });
        }
        if (cmd.draft_only and !std.mem.eql(u8, e.status, "draft")) {
            return errors.fail(.invalid_transition, "document {s}/{s} is {s}, so a draft-only write cannot update it", .{ cmd.kind, cmd.slug, e.status });
        }
        if (std.mem.eql(u8, e.status, "superseded")) {
            return errors.fail(.invalid_transition, "document {s}/{s} is superseded; write its successor instead", .{ cmd.kind, cmd.slug });
        }
        break :blk "updated";
    } else blk: {
        if (cmd.expected != 0) {
            return errors.fail(.stale_revision, "no document {s}/{s} exists in scope {s}, so expected must be 0", .{ cmd.kind, cmd.slug, scope });
        }
        break :blk "created";
    };

    const rec_kind: ?[]const u8 = if (cmd.record_kind.len > 0) try shared.dup(a, cmd.record_kind) else if (existing) |e| e.record_kind else null;
    const rationale: ?[]const u8 = if (cmd.rationale.len > 0) try shared.dup(a, cmd.rationale) else if (existing) |e| e.rationale else null;
    const options: ?[]const u8 = if (cmd.options_json.len > 0) try shared.dup(a, cmd.options_json) else if (existing) |e| e.options_json else null;
    const valid_from: ?[]const u8 = if (cmd.valid_from.len > 0) try shared.dup(a, cmd.valid_from) else if (existing) |e| e.valid_from else null;
    var evidence_changed = false;
    for (cmd.evidence) |ev_id| {
        const ev_kind = trace.entityKind(ev_id) orelse return errors.invalid("unknown evidence id \"{s}\"", .{ev_id});
        if (!try trace.entityLinkedInScope(s, ev_kind, ev_id, scope)) return errors.fail(.not_found, "evidence {s} not found", .{ev_id});
        if (existing) |e| {
            var q = try s.db.prepare("SELECT 1 FROM links WHERE from_type = 'document' AND from_id = ? AND to_type = ? AND to_id = ? AND relation = 'evidence'");
            defer q.finalize();
            try shared.bindParams(q, .{ e.id, ev_kind, ev_id });
            if (!try q.step()) evidence_changed = true;
        } else evidence_changed = true;
    }
    const same_content = if (existing) |e| std.mem.eql(u8, e.title, cmd.title) and
        std.mem.eql(u8, e.body, cmd.body) and optionalEqual(e.record_kind, rec_kind) and
        optionalEqual(e.rationale, rationale) and optionalEqual(e.options_json, options) and
        optionalEqual(e.valid_from, valid_from) and !evidence_changed else false;
    const verified = std.mem.eql(u8, cmd.status, "verified");
    const was_decision = if (existing) |e| std.mem.eql(u8, e.record_kind orelse "", "decision") else false;
    const protected = was_decision or std.mem.eql(u8, rec_kind orelse "", "decision");
    const existing_approval = if (existing) |e| same_content and
        std.mem.eql(u8, e.status, "verified") and e.approved_by != null and e.approved_at != null and
        (cmd.approved_by.len == 0 or std.mem.eql(u8, cmd.approved_by, e.approved_by.?)) else false;
    if (verified and protected and !existing_approval) {
        if (shared.trimmed(cmd.approved_by).len == 0)
            return errors.invalid("approved_by is required to verify a decision", .{});
        if (existing == null or cmd.expected == 0)
            return errors.invalid("decision approval requires the current document revision", .{});
    }
    const approved_by: ?[]const u8 = if (!verified) null else if (cmd.approved_by.len > 0)
        try shared.dup(a, cmd.approved_by)
    else if (existing) |e|
        (if (same_content and std.mem.eql(u8, e.status, "verified")) e.approved_by else null)
    else
        null;
    const approved_at: ?[]const u8 = if (approved_by == null) null else if (existing) |e|
        (if (same_content and std.mem.eql(u8, e.status, "verified") and optionalEqual(approved_by, e.approved_by)) e.approved_at else now_s)
    else
        now_s;
    if (!keyed) if (existing) |e| {
        if (same_content and std.mem.eql(u8, e.status, cmd.status) and
            optionalEqual(e.approved_by, approved_by) and optionalEqual(e.approved_at, approved_at)) return e;
    };

    var out: domain.Document = undefined;
    if (existing) |e| {
        out = .{
            .id = e.id,
            .scope = e.scope,
            .kind = e.kind,
            .slug = e.slug,
            .title = try shared.dup(a, cmd.title),
            .body = try shared.dup(a, cmd.body),
            .status = try shared.dup(a, cmd.status),
            .revision = e.revision + 1,
            .created_at = e.created_at,
            .updated_at = now_s,
            .record_kind = rec_kind,
            .rationale = rationale,
            .options_json = options,
            .approved_by = approved_by,
            .approved_at = approved_at,
            .valid_from = valid_from,
            .supersedes_id = e.supersedes_id,
        };
        var up = try s.db.prepare(
            "UPDATE documents SET title = ?, body = ?, status = ?, revision = ?, updated_at = ?, record_kind = ?, " ++
                "rationale = ?, options_json = ?, approved_by = ?, approved_at = ?, valid_from = ? " ++
                "WHERE id = ? AND scope_id = ? AND kind = ? AND slug = ?",
        );
        defer up.finalize();
        try shared.bindParams(up, .{ out.title, out.body, out.status, out.revision, out.updated_at, out.record_kind, out.rationale, out.options_json, out.approved_by, out.approved_at, out.valid_from, out.id, scope, cmd.kind, cmd.slug });
        _ = try up.step();
    } else {
        const id = try std.fmt.allocPrint(a, "doc:{s}:{s}:{s}", .{ scope, cmd.kind, cmd.slug });
        out = .{
            .id = id,
            .scope = try shared.dup(a, scope),
            .kind = try shared.dup(a, cmd.kind),
            .slug = try shared.dup(a, cmd.slug),
            .title = try shared.dup(a, cmd.title),
            .body = try shared.dup(a, cmd.body),
            .status = try shared.dup(a, cmd.status),
            .revision = 1,
            .created_at = now_s,
            .updated_at = now_s,
            .record_kind = rec_kind,
            .rationale = rationale,
            .options_json = options,
            .approved_by = approved_by,
            .approved_at = approved_at,
            .valid_from = valid_from,
        };
        var ins = try s.db.prepare(
            "INSERT INTO documents (id, scope_id, kind, slug, title, body, status, revision, created_at, updated_at, " ++
                "record_kind, rationale, options_json, approved_by, approved_at, valid_from) " ++
                "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
        );
        defer ins.finalize();
        try shared.bindParams(ins, .{ out.id, out.scope, out.kind, out.slug, out.title, out.body, out.status, out.revision, out.created_at, out.updated_at, out.record_kind, out.rationale, out.options_json, out.approved_by, out.approved_at, out.valid_from });
        _ = try ins.step();
    }

    try addDocumentEvidence(s, a, out.id, scope, cmd.evidence, now);

    try history.insertHistory(s, a, "document", out.id, event, scope, "", out.revision, .{ .document = out }, now);
    if (keyed) try history.writeIdem(s, a, "doc put", key, &hash, .{ .document = out }, now);
    return out;
}

fn optionalEqual(a: ?[]const u8, b: ?[]const u8) bool {
    if (a) |x| return if (b) |y| std.mem.eql(u8, x, y) else false;
    return b == null;
}

test "unconditional document put compares current state" {
    var s = try Store.open(":memory:");
    defer s.close();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    _ = try registry.applyConfig(&s, a, &.{.{ .id = "personal", .kind = "personal" }}, &.{
        .{ .id = "personal", .kind = "personal", .actor = "tester", .scopes = &.{"personal"} },
    }, 1_700_000_000);
    const b = domain.Binding{ .profile = "personal", .actor = "tester", .scopes = &.{"personal"} };
    var cmd = DocumentCmd{ .binding = b, .kind = "knowledge", .slug = "example", .title = "Example", .body = "A" };
    try std.testing.expectEqual(@as(i64, 1), (try putDocument(&s, a, cmd, 1_700_000_000)).revision);
    cmd.body = "B";
    try std.testing.expectEqual(@as(i64, 2), (try putDocument(&s, a, cmd, 1_700_000_001)).revision);
    cmd.body = "A";
    try std.testing.expectEqual(@as(i64, 3), (try putDocument(&s, a, cmd, 1_700_000_002)).revision);
    try std.testing.expectEqual(@as(i64, 3), (try putDocument(&s, a, cmd, 1_700_000_003)).revision);
}

test "document put replays a row stored under the pre-hash key" {
    var s = try Store.open(":memory:");
    defer s.close();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    _ = try registry.applyConfig(&s, a, &.{.{ .id = "personal", .kind = "personal" }}, &.{
        .{ .id = "personal", .kind = "personal", .actor = "tester", .scopes = &.{"personal"} },
    }, 1_700_000_000);
    const b = domain.Binding{ .profile = "personal", .actor = "tester", .scopes = &.{"personal"} };
    var cmd = DocumentCmd{ .binding = b, .kind = "knowledge", .slug = "example", .title = "Example", .body = "A" };
    _ = try putDocument(&s, a, cmd, 1_700_000_000);
    cmd.body = "B";
    cmd.expected = 1;
    _ = try putDocument(&s, a, cmd, 1_700_000_001);

    // Older releases keyed the write without the request hash; the retry must
    // still replay the stored revision instead of reporting a stale document.
    var upd = try s.db.prepare("UPDATE idempotency_records SET idempotency_key = 'personal|knowledge|example|1' WHERE command = 'doc put'");
    defer upd.finalize();
    _ = try upd.step();
    const replay = try putDocument(&s, a, cmd, 1_700_000_002);
    try std.testing.expectEqual(@as(i64, 2), replay.revision);
    try std.testing.expectEqualStrings("B", replay.body);

    cmd.expected = 2;
    try std.testing.expectEqual(@as(i64, 3), (try putDocument(&s, a, cmd, 1_700_000_003)).revision);
}

fn addDocumentEvidence(s: *Store, a: std.mem.Allocator, doc_id: []const u8, scope: []const u8, evidence: []const []const u8, now: Timestamp) !void {
    for (evidence) |ev_id| {
        const ev_kind = trace.entityKind(ev_id) orelse return errors.invalid("unknown evidence id \"{s}\"", .{ev_id});
        if (!try trace.entityLinkedInScope(s, ev_kind, ev_id, scope)) return errors.fail(.not_found, "evidence {s} not found", .{ev_id});
        try history.insertLink(s, a, "document", doc_id, ev_kind, ev_id, "evidence", scope, now);
    }
}

fn docFromStored(a: std.mem.Allocator, stored: []const u8) !domain.Document {
    const parsed = std.json.parseFromSlice(std.json.Value, a, stored, .{}) catch
        return errors.invalid("stored document result is not valid JSON", .{});
    return try documentFromValue(a, parsed.value);
}

pub fn getDocument(s: *Store, a: std.mem.Allocator, b: domain.Binding, kind: []const u8, slug: []const u8, scope: []const u8) !domain.Document {
    try shared.validateBinding(b);
    var sql_buf = std.Io.Writer.Allocating.init(a);
    try sql_buf.writer.writeAll("SELECT " ++ document_columns ++ " FROM documents WHERE scope_id ");
    if (scope.len > 0) {
        if (!b.allows(scope)) return errors.fail(.scope_denied, "document scope is outside this binding", .{});
        try sql_buf.writer.writeAll("= ?");
    } else {
        try sql_buf.writer.print("IN ({s})", .{try shared.scopeFilter(a, b.scopes.len)});
    }
    try sql_buf.writer.writeAll(" AND kind = ? AND slug = ? ORDER BY scope_id LIMIT 2");
    var q = try s.db.prepare(sql_buf.written());
    defer q.finalize();
    var idx: c_int = 1;
    if (scope.len > 0) {
        try q.bindText(idx, scope);
        idx += 1;
    } else {
        idx = try shared.scopeArgs(q, idx, b);
    }
    try q.bindText(idx, kind);
    try q.bindText(idx + 1, slug);
    if (!try q.step()) return errors.fail(.not_found, "document {s}/{s} not found", .{ kind, slug });
    const doc = try scanDocument(a, q);
    if (try q.step()) {
        return errors.fail(.conflict, "document {s}/{s} exists in multiple bound scopes; specify scope", .{ kind, slug });
    }
    return doc;
}

pub fn listDocuments(s: *Store, a: std.mem.Allocator, b: domain.Binding, kind: []const u8) ![]const domain.Document {
    try shared.validateBinding(b);
    var sql_buf = std.Io.Writer.Allocating.init(a);
    try sql_buf.writer.print("SELECT " ++ document_columns ++ " FROM documents WHERE scope_id IN ({s})", .{try shared.scopeFilter(a, b.scopes.len)});
    if (kind.len > 0) try sql_buf.writer.writeAll(" AND kind = ?");
    try sql_buf.writer.writeAll(" ORDER BY kind, slug");
    var q = try s.db.prepare(sql_buf.written());
    defer q.finalize();
    var idx = try shared.scopeArgs(q, 1, b);
    if (kind.len > 0) {
        try q.bindText(idx, kind);
        idx += 1;
    }
    var out: std.ArrayList(domain.Document) = .empty;
    while (try q.step()) try out.append(a, try scanDocument(a, q));
    return out.items;
}

const DocumentSearchHit = struct {
    document: domain.Document,
    rank: f64,
    snippet: []const u8,
};

fn ftsQuery(a: std.mem.Allocator, query: []const u8) ![]const u8 {
    var aw = std.Io.Writer.Allocating.init(a);
    var it = std.mem.tokenizeAny(u8, query, " \t\n\r\x0b\x0c");
    var first = true;
    while (it.next()) |token| {
        if (!first) try aw.writer.writeAll(" AND ");
        first = false;
        try aw.writer.writeByte('"');
        for (token) |ch| {
            if (ch == '"') try aw.writer.writeByte('"');
            try aw.writer.writeByte(ch);
        }
        try aw.writer.writeByte('"');
    }
    return aw.written();
}

const DocumentLogEntry = struct {
    seq: i64,
    event: []const u8,
    revision: i64,
    created_at: []const u8,
    scope: []const u8,
    kind: []const u8,
    slug: []const u8,
};

pub fn listDocumentHistory(s: *Store, a: std.mem.Allocator, b: domain.Binding, kind: []const u8, slug: []const u8, limit: i64) ![]const DocumentLogEntry {
    try shared.validateBinding(b);
    if (kind.len > 0 and !validDocumentKind(kind)) return errors.invalid("unknown document kind \"{s}\"", .{kind});
    const n: i64 = if (limit <= 0) 50 else if (limit > 500) 500 else limit;
    var sql_buf = std.Io.Writer.Allocating.init(a);
    try sql_buf.writer.print(
        "SELECT h.seq, h.event, h.revision, h.created_at, d.scope_id, d.kind, d.slug " ++
            "FROM history_events h JOIN documents d ON d.id = h.entity_id " ++
            "WHERE h.entity_type = 'document' AND d.scope_id IN ({s})",
        .{try shared.scopeFilter(a, b.scopes.len)},
    );
    if (kind.len > 0) try sql_buf.writer.writeAll(" AND d.kind = ?");
    if (slug.len > 0) try sql_buf.writer.writeAll(" AND d.slug = ?");
    try sql_buf.writer.writeAll(" ORDER BY h.seq DESC LIMIT ?");
    var q = try s.db.prepare(sql_buf.written());
    defer q.finalize();
    var idx = try shared.scopeArgs(q, 1, b);
    if (kind.len > 0) {
        try q.bindText(idx, kind);
        idx += 1;
    }
    if (slug.len > 0) {
        try q.bindText(idx, slug);
        idx += 1;
    }
    try q.bindInt(idx, n);
    var out: std.ArrayList(DocumentLogEntry) = .empty;
    while (try q.step()) {
        try out.append(a, .{
            .seq = q.int(0),
            .event = try shared.dup(a, q.text(1)),
            .revision = q.int(2),
            .created_at = try shared.reformat(a, q.text(3), "history_events.created_at"),
            .scope = try shared.dup(a, q.text(4)),
            .kind = try shared.dup(a, q.text(5)),
            .slug = try shared.dup(a, q.text(6)),
        });
    }
    return out.items;
}

pub fn supersedeDocument(
    s: *Store,
    a: std.mem.Allocator,
    b: domain.Binding,
    kind: []const u8,
    scope_in: []const u8,
    old_slug: []const u8,
    new_slug: []const u8,
    now: Timestamp,
) !domain.Document {
    try shared.validateBinding(b);
    const scope = if (scope_in.len > 0) scope_in else b.scopes[0];
    if (!b.allows(scope)) return errors.fail(.scope_denied, "document scope is outside this binding", .{});
    if (std.mem.eql(u8, old_slug, new_slug)) return errors.invalid("a document cannot supersede itself", .{});

    try s.begin();
    errdefer s.rollback();
    const now_s = try shared.fmtTs(a, now);
    var old = try getDocument(s, a, b, kind, old_slug, scope);
    var new = try getDocument(s, a, b, kind, new_slug, scope);
    if (new.supersedes_id != null) {
        return errors.fail(.invalid_transition, "document {s}/{s} already supersedes another document", .{ kind, new_slug });
    }
    if (std.mem.eql(u8, new.status, "superseded")) {
        return errors.fail(.invalid_transition, "document {s}/{s} is already superseded", .{ kind, new_slug });
    }
    if (std.mem.eql(u8, old.status, "superseded")) {
        return errors.fail(.invalid_transition, "document {s}/{s} is already superseded", .{ kind, old_slug });
    }

    new.supersedes_id = try shared.dup(a, old.id);
    new.revision += 1;
    new.updated_at = now_s;
    old.status = "superseded";
    old.revision += 1;
    old.updated_at = now_s;

    for ([_]*domain.Document{ &new, &old }) |doc| {
        var up = try s.db.prepare(
            "UPDATE documents SET status = ?, revision = ?, updated_at = ?, supersedes_id = ? WHERE id = ?",
        );
        defer up.finalize();
        try shared.bindParams(up, .{ doc.status, doc.revision, doc.updated_at, doc.supersedes_id, doc.id });
        _ = try up.step();
    }
    try history.insertLink(s, a, "document", new.id, "document", old.id, "supersedes", scope, now);
    try history.insertHistory(s, a, "document", new.id, "updated", scope, "", new.revision, .{ .document = new }, now);
    try history.insertHistory(s, a, "document", old.id, "superseded", scope, "", old.revision, .{ .document = old }, now);
    try s.commit();
    return new;
}

const LearnCmd = struct {
    binding: domain.Binding,
    review: []const u8,
    slug: []const u8,
    title: []const u8 = "",
    body: []const u8,
    record_kind: []const u8 = "",
    evidence: []const []const u8 = &.{},
};

/// `learn propose`: stores the knowledge card a human wrote while closing a
/// review, as a draft tied to that review (`learned`). Promotion stays a human
/// `doc put --status verified --approved-by`.
pub fn proposeLearning(s: *Store, a: std.mem.Allocator, cmd: LearnCmd, now: Timestamp) !domain.Document {
    try shared.validateBinding(cmd.binding);
    if (cmd.review.len == 0) return errors.invalid("--review is required", .{});
    if (cmd.slug.len == 0) return errors.invalid("--slug is required", .{});
    try s.begin();
    errdefer s.rollback();

    var profile: ?[]const u8 = null;
    {
        var q = try s.db.prepare("SELECT profile_id FROM reviews WHERE id = ?");
        defer q.finalize();
        try shared.bindParams(q, .{cmd.review});
        if (try q.step()) profile = try shared.dup(a, q.text(0));
    }
    const review_profile = profile orelse
        return errors.fail(.not_found, "review {s} not found", .{cmd.review});
    if (!std.mem.eql(u8, review_profile, cmd.binding.profile)) {
        return errors.fail(.scope_denied, "review {s} belongs to another profile", .{cmd.review});
    }

    const scope = cmd.binding.scopes[0];
    var existing: ?domain.Document = null;
    {
        var q = try s.db.prepare("SELECT " ++ document_columns ++ " FROM documents WHERE scope_id = ? AND kind = ? AND slug = ?");
        defer q.finalize();
        try shared.bindParams(q, .{ scope, "knowledge", cmd.slug });
        if (try q.step()) existing = try scanDocument(a, q);
    }
    const want_title = if (cmd.title.len > 0) cmd.title else cmd.slug;
    if (existing) |e| {
        if (!std.mem.eql(u8, e.status, "draft")) {
            return errors.fail(.invalid_transition, "document {s}/{s} is {s}; learn propose only writes drafts", .{ "knowledge", cmd.slug, e.status });
        }
        const cur_kind = e.record_kind orelse "";
        if (std.mem.eql(u8, e.title, want_title) and std.mem.eql(u8, e.body, cmd.body) and
            std.mem.eql(u8, cur_kind, cmd.record_kind))
        {
            try addDocumentEvidence(s, a, e.id, scope, cmd.evidence, now);
            try history.insertLink(s, a, "review", cmd.review, "document", e.id, "learned", scope, now);
            try s.commit();
            return e;
        }
    }
    const doc = try putDocumentInTransaction(s, a, .{
        .binding = cmd.binding,
        .kind = "knowledge",
        .slug = cmd.slug,
        .title = want_title,
        .body = cmd.body,
        .expected = if (existing) |e| e.revision else 0,
        .draft_only = true,
        .record_kind = cmd.record_kind,
        .evidence = cmd.evidence,
    }, now);
    // Reached on replay too: putDocument returns early there, the edge is still owed.
    try history.insertLink(s, a, "review", cmd.review, "document", doc.id, "learned", scope, now);
    try s.commit();
    return doc;
}

pub fn searchDocumentsBy(
    s: *Store,
    a: std.mem.Allocator,
    b: domain.Binding,
    query: []const u8,
    kind: []const u8,
    record_kind: []const u8,
    limit: i64,
) ![]const DocumentSearchHit {
    try shared.validateBinding(b);
    const match = try ftsQuery(a, query);
    if (match.len == 0) return errors.invalid("search query is required", .{});
    if (kind.len > 0 and !validDocumentKind(kind)) return errors.invalid("unknown document kind \"{s}\"", .{kind});
    if (record_kind.len > 0 and !validRecordKind(record_kind)) {
        return errors.invalid("unknown record kind \"{s}\"", .{record_kind});
    }
    const n: i64 = if (limit <= 0) 10 else if (limit > 50) 50 else limit;

    var sql_buf = std.Io.Writer.Allocating.init(a);
    try sql_buf.writer.print(
        "SELECT " ++ joined_document_columns ++ ", bm25(documents_fts), snippet(documents_fts, 5, '[', ']', '…', 20) " ++
            "FROM documents_fts JOIN documents ON documents.id = documents_fts.doc_id " ++
            "WHERE documents_fts MATCH ? AND documents_fts.scope_id IN ({s})",
        .{try shared.scopeFilter(a, b.scopes.len)},
    );
    if (kind.len > 0) try sql_buf.writer.writeAll(" AND documents_fts.kind = ?");
    if (record_kind.len > 0) try sql_buf.writer.writeAll(" AND documents.record_kind = ?");
    try sql_buf.writer.writeAll(" ORDER BY bm25(documents_fts) ASC, documents.kind, documents.slug LIMIT ?");
    var q = try s.db.prepare(sql_buf.written());
    defer q.finalize();
    try q.bindText(1, match);
    var idx = try shared.scopeArgs(q, 2, b);
    if (kind.len > 0) {
        try q.bindText(idx, kind);
        idx += 1;
    }
    if (record_kind.len > 0) {
        try q.bindText(idx, record_kind);
        idx += 1;
    }
    try q.bindInt(idx, n);
    var out: std.ArrayList(DocumentSearchHit) = .empty;
    while (try q.step()) {
        try out.append(a, .{
            .document = try scanDocument(a, q),
            .rank = q.real(17),
            .snippet = try shared.dup(a, q.text(18)),
        });
    }
    return out.items;
}
