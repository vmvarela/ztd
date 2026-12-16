const std = @import("std");
const sqlite = @import("../sqlite.zig");
const errors = @import("../errors.zig");
const timeutil = @import("../timeutil.zig");
const domain = @import("../domain.zig");
const jsonw = @import("../json.zig");
const store = @import("store.zig");
const Store = store.Store;
const c = sqlite.c;
const Timestamp = timeutil.Timestamp;
const shared = @import("shared.zig");
const records = @import("records.zig");
const history = @import("history.zig");
const registry = @import("registry.zig");
const work = @import("work.zig");
const trace = @import("trace.zig");

const capture_columns = "id, scope_id, source_id, external_id, external_revision, " ++
    "original_text, content_hash, source_uri, occurred_at, captured_at, " ++
    "processing_state, processing_outcome, review_after, revision";

const CaptureCmd = struct {
    binding: domain.Binding,
    key: []const u8,
    text: []const u8,
    source_id: []const u8 = "",
    external_id: ?[]const u8 = null,
    external_rev: ?[]const u8 = null,
    source_uri: ?[]const u8 = null,
    occurred_at: ?Timestamp = null,
};

fn outcomeFromValue(a: std.mem.Allocator, stored: []const u8) !domain.Outcome {
    const parsed = std.json.parseFromSlice(std.json.Value, a, stored, .{}) catch
        return .{ .kind = try shared.dup(a, stored) };
    if (parsed.value != .object) return .{ .kind = try shared.dup(a, stored) };
    return records.entityFromValue(domain.Outcome, &domain.outcome_specs, a, parsed.value);
}

fn scanCapture(a: std.mem.Allocator, stmt: sqlite.Statement) !domain.Capture {
    const occurred: ?[]const u8 = if (stmt.optText(8)) |occ| try shared.reformat(a, occ, "captures.occurred_at") else null;
    const review_after = try shared.dupOpt(a, stmt.optText(12));
    var outcome: ?*const domain.Outcome = null;
    if (stmt.optText(11)) |stored| {
        const out = try a.create(domain.Outcome);
        if (stored.len > 0 and stored[0] == '{') {
            out.* = try outcomeFromValue(a, stored);
        } else {
            // Rows written before the outcome was stored whole hold its kind.
            out.* = .{ .kind = try shared.dup(a, stored) };
            if (std.mem.eql(u8, stored, "defer")) out.review_after = review_after;
        }
        outcome = out;
    }
    return .{
        .id = try shared.dup(a, stmt.text(0)),
        .scope = try shared.dup(a, stmt.text(1)),
        .source_id = try shared.dup(a, stmt.text(2)),
        .external_id = try shared.dupOpt(a, stmt.optText(3)),
        .external_revision = try shared.dupOpt(a, stmt.optText(4)),
        .original_text = try shared.dup(a, stmt.text(5)),
        .content_hash = try shared.dup(a, stmt.text(6)),
        .source_uri = try shared.dupOpt(a, stmt.optText(7)),
        .occurred_at = occurred,
        .captured_at = try shared.reformat(a, stmt.text(9), "captures.captured_at"),
        .state = try shared.dup(a, stmt.text(10)),
        .outcome = outcome,
        .review_after = review_after,
        .revision = stmt.int(13),
    };
}

pub fn capture(s: *Store, a: std.mem.Allocator, cmd: CaptureCmd, now: Timestamp) !domain.Capture {
    try shared.validateBinding(cmd.binding);
    try shared.requireKey(cmd.key);
    if (shared.trimmed(cmd.text).len == 0) return errors.invalid("capture text is required", .{});
    if (!std.unicode.utf8ValidateSlice(cmd.text)) return errors.invalid("capture text must be valid UTF-8", .{});
    if (cmd.text.len > 64 * 1024) return errors.invalid("capture text exceeds 64 KiB", .{});
    if ((cmd.external_id == null) != (cmd.external_rev == null)) {
        return errors.invalid("external id and external revision must be provided together", .{});
    }
    if (cmd.external_id) |v| if (v.len == 0) return errors.invalid("external id cannot be empty", .{});
    if (cmd.external_rev) |v| if (v.len == 0) return errors.invalid("external revision cannot be empty", .{});
    const source = if (cmd.source_id.len == 0) "MANUAL" else cmd.source_id;
    const now_s = try shared.fmtTs(a, now);
    const scope = cmd.binding.scopes[0];

    var hash_req = std.Io.Writer.Allocating.init(a);
    try writeCaptureRequest(&hash_req.writer, cmd, cmd.source_id);
    const hash = store.sha256hex(hash_req.written());

    try s.begin();
    errdefer s.rollback();

    {
        var q = try s.db.prepare("SELECT request_hash, result_json FROM idempotency_records WHERE command = 'capture' AND idempotency_key = ?");
        defer q.finalize();
        try shared.bindParams(q, .{cmd.key});
        if (try q.step()) {
            const cap = try parseCaptureResult(a, q.text(1));
            if (!std.mem.eql(u8, q.text(0), &hash))
                return errors.fail(.idempotency_conflict, "idempotency key \"{s}\" was already used with a different payload", .{cmd.key});
            try s.commit();
            return cap;
        }
    }

    if (cmd.source_id.len != 0) {
        var ref = try s.db.prepare("SELECT scope_id FROM sources WHERE id = ?");
        defer ref.finalize();
        try shared.bindParams(ref, .{source});
        if (!try ref.step()) return errors.fail(.not_found, "source {s} not found", .{source});
        if (!std.mem.eql(u8, ref.text(0), scope)) {
            return errors.fail(.scope_denied, "source {s} belongs to scope {s}, not {s}", .{ source, ref.text(0), scope });
        }
    }

    if (cmd.external_id) |ext_id| {
        var dupq = try s.db.prepare(
            "SELECT 1 FROM captures WHERE scope_id = ? AND source_id = ? AND external_id = ? AND external_revision = ?",
        );
        defer dupq.finalize();
        try shared.bindParams(dupq, .{ scope, source, ext_id, cmd.external_rev.? });
        if (try dupq.step()) {
            return errors.fail(.conflict, "capture with external identity {s}/{s}/{s} already exists in scope {s}", .{
                source, ext_id, cmd.external_rev.?, scope,
            });
        }
    }

    const date = try shared.idDate(a, now);
    var prefix_buf: [16]u8 = undefined;
    const prefix = std.fmt.bufPrint(&prefix_buf, "C-{s}-", .{date}) catch unreachable;
    const seq = try store.nextDailySeq(s.db, "captures", prefix);
    const id = try std.fmt.allocPrint(a, "{s}{d:0>3}", .{ prefix, @as(u32, @intCast(seq)) });
    const content_hash = try a.dupe(u8, &store.sha256hex(cmd.text));

    const occurred = if (cmd.occurred_at) |t| try shared.fmtTs(a, t) else null;
    {
        var ins = try s.db.prepare(
            "INSERT INTO captures (id, scope_id, source_id, external_id, external_revision, original_text, " ++
                "content_hash, source_uri, occurred_at, captured_at, processing_state, processing_outcome, review_after, revision) " ++
                "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'pending', NULL, NULL, 1)",
        );
        defer ins.finalize();
        try shared.bindParams(ins, .{
            id,           scope,          source,   cmd.external_id, cmd.external_rev, cmd.text,
            content_hash, cmd.source_uri, occurred, now_s,
        });
        _ = try ins.step();
    }

    const cap = domain.Capture{
        .id = id,
        .scope = scope,
        .source_id = source,
        .external_id = cmd.external_id,
        .external_revision = cmd.external_rev,
        .original_text = cmd.text,
        .content_hash = content_hash,
        .source_uri = cmd.source_uri,
        .occurred_at = occurred,
        .captured_at = now_s,
        .state = "pending",
        .revision = 1,
    };
    try history.insertHistory(s, a, "capture", id, "captured", scope, "", 1, .{ .capture = cap }, now);
    try history.writeIdem(s, a, "capture", cmd.key, &hash, .{ .capture = cap }, now);
    try s.commit();
    return cap;
}

fn writeCaptureRequest(w: *std.Io.Writer, cmd: CaptureCmd, source: []const u8) !void {
    var o = try jsonw.Obj.init(w);
    try o.int("Version", 2);
    var inner = try o.obj("Cmd");
    try writeCaptureFields(&inner, cmd, source);
    try inner.end();
    try o.end();
}

fn writeCaptureFields(inner: *jsonw.Obj, cmd: CaptureCmd, source: []const u8) !void {
    try history.writeBinding(inner, cmd.binding);
    try inner.str("Key", cmd.key);
    try inner.str("Text", cmd.text);
    try inner.str("SourceID", source);
    try history.writeOptString(inner, "ExternalID", cmd.external_id);
    try history.writeOptString(inner, "ExternalRev", cmd.external_rev);
    try history.writeOptString(inner, "SourceURI", cmd.source_uri);
    if (cmd.occurred_at) |t| {
        var tb: [20]u8 = undefined;
        try inner.str("OccurredAt", timeutil.fmtTime(t, &tb));
    } else {
        try inner.raw("OccurredAt", "null");
    }
}

fn parseCaptureResult(a: std.mem.Allocator, result: []const u8) !domain.Capture {
    const parsed = std.json.parseFromSlice(std.json.Value, a, result, .{}) catch
        return errors.fail(.io_error, "stored result is unreadable", .{});
    return captureFromValue(a, parsed.value);
}

pub fn captureFromValue(a: std.mem.Allocator, v: std.json.Value) !domain.Capture {
    return records.entityFromValue(domain.Capture, &domain.capture_specs, a, v);
}

pub fn inboxNext(s: *Store, a: std.mem.Allocator, b: domain.Binding, now: Timestamp) !domain.Capture {
    try shared.validateBinding(b);
    const clause = try shared.scopeFilter(a, b.scopes.len);
    const sql = try std.fmt.allocPrint(a, "SELECT " ++ capture_columns ++ " FROM captures WHERE scope_id IN ({s}) " ++
        "AND (processing_state = 'pending' OR (processing_state = 'deferred' AND review_after <= ?)) " ++
        "ORDER BY captured_at ASC, id ASC LIMIT 1", .{clause});
    var stmt = try s.db.prepare(sql);
    defer stmt.finalize();
    _ = try shared.scopeArgs(stmt, 1, b);
    try stmt.bindText(@intCast(1 + b.scopes.len), try shared.fmtTs(a, now));
    if (!try stmt.step()) {
        return errors.fail(.not_found, "no capture is awaiting processing in the active scopes", .{});
    }
    return scanCapture(a, stmt);
}

pub fn listInbox(s: *Store, a: std.mem.Allocator, b: domain.Binding, now: Timestamp) ![]domain.Capture {
    try shared.validateBinding(b);
    const clause = try shared.scopeFilter(a, b.scopes.len);
    const sql = try std.fmt.allocPrint(a, "SELECT " ++ capture_columns ++ " FROM captures WHERE scope_id IN ({s}) " ++
        "AND (processing_state = 'pending' OR (processing_state = 'deferred' AND review_after <= ?)) " ++
        "ORDER BY captured_at ASC, id ASC LIMIT 200", .{clause});
    var stmt = try s.db.prepare(sql);
    defer stmt.finalize();
    _ = try shared.scopeArgs(stmt, 1, b);
    try stmt.bindText(@intCast(1 + b.scopes.len), try shared.fmtTs(a, now));
    var list = std.ArrayList(domain.Capture).empty;
    while (try stmt.step()) try list.append(a, try scanCapture(a, stmt));
    return list.items;
}

pub fn getCapture(s: *Store, a: std.mem.Allocator, b: domain.Binding, id: []const u8) !domain.Capture {
    try shared.validateBinding(b);
    const clause = try shared.scopeFilter(a, b.scopes.len);
    const sql = try std.fmt.allocPrint(a, "SELECT " ++ capture_columns ++ " FROM captures WHERE id = ? AND scope_id IN ({s})", .{clause});
    var stmt = try s.db.prepare(sql);
    defer stmt.finalize();
    try shared.bindParams(stmt, .{id});
    _ = try shared.scopeArgs(stmt, 2, b);
    if (!try stmt.step()) return shared.rowAccessError(s, "captures", "capture", id);
    return scanCapture(a, stmt);
}

const ProcessCmd = struct {
    binding: domain.Binding,
    key: []const u8,
    id: []const u8,
    expected: i64 = 0,
    outcome: domain.Outcome,
};

fn validateOutcome(o: domain.Outcome) !void {
    if (std.mem.eql(u8, o.kind, "work_items")) {
        if (o.titles.len == 0) return errors.invalid("work_items outcome requires at least one title", .{});
        for (o.titles) |t| {
            if (shared.trimmed(t).len == 0) return errors.invalid("work item titles cannot be blank", .{});
        }
    } else if (std.mem.eql(u8, o.kind, "reference")) {
        // A reference points at content the host already holds; no extra field.
    } else if (std.mem.eql(u8, o.kind, "immediate")) {
        if (shared.trimmed(o.result_evidence).len == 0) return errors.invalid("immediate outcome requires result evidence", .{});
    } else if (std.mem.eql(u8, o.kind, "discard")) {
        if (shared.trimmed(o.reason).len == 0) return errors.invalid("discard outcome requires a reason", .{});
    } else if (std.mem.eql(u8, o.kind, "defer")) {
        if (o.review_after == null) return errors.invalid("defer outcome requires review_after", .{});
    } else {
        return errors.invalid("unknown outcome kind \"{s}\"", .{o.kind});
    }
    if (o.external_ref) |ref| {
        if (!std.mem.eql(u8, o.kind, "work_items")) return errors.invalid("external_ref requires a work_items outcome", .{});
        if (!validExternalRef(ref)) return errors.invalid("external_ref must contain a valid provider, id and HTTPS URL", .{});
    }
}

fn validExternalRef(ref: domain.ExternalRef) bool {
    if (ref.provider.len == 0 or ref.provider.len > 64 or ref.id.len == 0 or ref.id.len > 256 or ref.url.len > 2048) return false;
    for (ref.provider) |ch| if (!((ch >= 'a' and ch <= 'z') or (ch >= '0' and ch <= '9') or ch == '-' or ch == '_')) return false;
    for (ref.id) |ch| if (ch <= 0x20 or ch == 0x7f) return false;
    for (ref.url) |ch| if (ch <= 0x20 or ch == 0x7f or ch == '\\' or ch == '"' or ch == '<' or ch == '>') return false;
    const uri = std.Uri.parse(ref.url) catch return false;
    return std.mem.eql(u8, uri.scheme, "https") and uri.host != null and !uri.host.?.isEmpty() and uri.user == null and uri.password == null;
}

test "process request omits absent external_ref and rejects unsafe references" {
    const binding = domain.Binding{ .profile = "personal", .actor = "tester", .scopes = &.{"personal"} };
    var aw = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer aw.deinit();
    try writeProcessRequest(&aw.writer, .{
        .binding = binding,
        .key = "key",
        .id = "C-1",
        .outcome = .{ .kind = "work_items", .titles = &.{"synthetic"} },
    }, "");
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "external_ref") == null);
    try std.testing.expectError(error.Ztd, validateOutcome(.{
        .kind = "work_items",
        .titles = &.{"synthetic"},
        .external_ref = .{ .provider = "github", .id = "59", .url = "javascript:alert(1)" },
    }));
    for ([_][]const u8{ "https:///missing-host", "https://user@host/path" }) |url| {
        try std.testing.expectError(error.Ztd, validateOutcome(.{
            .kind = "work_items",
            .titles = &.{"synthetic"},
            .external_ref = .{ .provider = "github", .id = "59", .url = url },
        }));
    }
    try std.testing.expectEqual(errors.Family.invalid_input, errors.getFamily());
}

fn dueAfter(cap: domain.Capture, now: Timestamp) bool {
    if (!std.mem.eql(u8, cap.state, "deferred")) return false;
    const r = cap.review_after orelse return false;
    const t = timeutil.parseTime(r) catch return false;
    return t <= now;
}

test "process stores and replays structured external_ref on generated work items" {
    var s = try Store.open(":memory:");
    defer s.close();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    _ = try registry.applyConfig(&s, a, &.{.{ .id = "personal", .kind = "personal" }}, &.{
        .{ .id = "personal", .kind = "personal", .actor = "tester", .scopes = &.{"personal"} },
    }, 1_700_000_000);
    const b = domain.Binding{ .profile = "personal", .actor = "tester", .scopes = &.{"personal"} };
    const cap = try capture(&s, a, .{ .binding = b, .key = "capture-key", .text = "synthetic" }, 1_700_000_000);
    const cmd = ProcessCmd{
        .binding = b,
        .key = "process-key",
        .id = cap.id,
        .outcome = .{
            .kind = "work_items",
            .titles = &.{"synthetic task"},
            .external_ref = .{
                .provider = "github",
                .id = "59",
                .url = "https://github.com/vmvarela/ztd/issues/59",
            },
        },
    };
    const result = try process(&s, a, cmd, "", 1_700_000_000);
    try std.testing.expectEqualStrings(
        "{\"id\":\"59\",\"provider\":\"github\",\"url\":\"https://github.com/vmvarela/ztd/issues/59\"}",
        result.work_items[0].external_ref_json.?,
    );
    const replay = try process(&s, a, cmd, "", 1_700_000_001);
    try std.testing.expectEqualStrings(result.work_items[0].external_ref_json.?, replay.work_items[0].external_ref_json.?);
    try std.testing.expectEqualStrings("59", replay.capture.outcome.?.external_ref.?.id);
    const loaded = try work.getWorkItem(&s, a, b, result.work_items[0].id);
    try std.testing.expectEqualStrings(result.work_items[0].external_ref_json.?, loaded.external_ref_json.?);
    const moved = try work.moveWorkItem(&s, a, .{ .binding = b, .key = "move-key", .id = loaded.id, .target = "next" }, 1_700_000_002);
    try std.testing.expectEqualStrings(loaded.external_ref_json.?, moved.external_ref_json.?);
}

pub fn process(s: *Store, a: std.mem.Allocator, cmd: ProcessCmd, decision: []const u8, now: Timestamp) !history.ProcessResult {
    try shared.validateBinding(cmd.binding);
    try shared.requireKey(cmd.key);
    if (cmd.id.len == 0) return errors.invalid("capture id is required", .{});
    try validateOutcome(cmd.outcome);

    var aw = std.Io.Writer.Allocating.init(a);
    try writeProcessRequest(&aw.writer, cmd, decision);
    const hash = store.sha256hex(aw.written());
    const now_s = try shared.fmtTs(a, now);

    try s.begin();
    errdefer s.rollback();

    if (decision.len > 0) try trace.requireDecision(s, decision, cmd.binding.scopes[0]);

    if (try history.lookupIdemStmt(s, a, "process", cmd.key, &hash)) |stored| {
        try s.commit();
        return parseProcessResult(a, stored);
    }

    const cap = getCaptureInTx(s, a, cmd.binding, cmd.id) catch |e| {
        return e;
    };
    if (cmd.expected != 0 and cmd.expected != cap.revision) {
        return errors.fail(.stale_revision, "capture {s} is at revision {d}, expected {d}", .{ cmd.id, cap.revision, cmd.expected });
    }
    if (std.mem.eql(u8, cap.state, "pending")) {
        // ready
    } else if (std.mem.eql(u8, cap.state, "deferred") and dueAfter(cap, now)) {
        // ready
    } else if (std.mem.eql(u8, cap.state, "deferred")) {
        return errors.fail(.invalid_transition, "capture {s} is deferred until {s}", .{ cmd.id, cap.review_after.? });
    } else {
        return errors.fail(.invalid_transition, "capture {s} is already {s}", .{ cmd.id, cap.state });
    }
    try checkOutcomeRefs(s, cap.scope, cmd.outcome);

    const state = if (std.mem.eql(u8, cmd.outcome.kind, "discard"))
        "discarded"
    else if (std.mem.eql(u8, cmd.outcome.kind, "defer"))
        "deferred"
    else
        "processed";
    const review_after = if (std.mem.eql(u8, state, "deferred")) cmd.outcome.review_after else null;

    var items = std.ArrayList(domain.WorkItem).empty;
    if (std.mem.eql(u8, cmd.outcome.kind, "work_items")) {
        var external_ref_json: ?[]const u8 = null;
        if (cmd.outcome.external_ref) |ref| {
            var ref_aw = std.Io.Writer.Allocating.init(a);
            var ref_obj = try jsonw.Obj.init(&ref_aw.writer);
            try ref.write(&ref_obj);
            try ref_obj.end();
            external_ref_json = ref_aw.written();
        }
        const date = try shared.idDate(a, now);
        var prefix_buf: [16]u8 = undefined;
        const prefix = std.fmt.bufPrint(&prefix_buf, "T-{s}-", .{date}) catch unreachable;
        const seq = try store.nextDailySeq(s.db, "work_items", prefix);
        for (cmd.outcome.titles, 0..) |title, i| {
            const id = try std.fmt.allocPrint(a, "{s}{d:0>3}", .{ prefix, @as(u32, @intCast(seq + @as(i64, @intCast(i)))) });
            {
                var ins = try s.db.prepare(
                    "INSERT INTO work_items (id, scope_id, area_id, project_id, context_id, title, origin_capture_id, " ++
                        "lifecycle, waiting_on, due_at, closure_kind, closed_at, resolution, revision, created_at, updated_at, custom_fields, external_ref) " ++
                        "VALUES (?, ?, ?, ?, ?, ?, ?, 'next', NULL, NULL, NULL, NULL, NULL, 1, ?, ?, '{}', ?)",
                );
                defer ins.finalize();
                try shared.bindParams(ins, .{ id, cap.scope, cmd.outcome.area_id, cmd.outcome.project_id, cmd.outcome.context_id, title, cap.id, now_s, now_s, external_ref_json });
                _ = try ins.step();
            }
            const item = domain.WorkItem{
                .id = id,
                .scope = cap.scope,
                .area_id = cmd.outcome.area_id,
                .project_id = cmd.outcome.project_id,
                .context_id = cmd.outcome.context_id,
                .title = title,
                .origin_capture_id = cap.id,
                .lifecycle = "next",
                .external_ref_json = external_ref_json,
                .revision = 1,
                .created_at = now_s,
                .updated_at = now_s,
            };
            try history.insertHistory(s, a, "work_item", id, "created", cap.scope, "", 1, .{ .work_item = item }, now);
            try history.insertLink(s, a, "capture", cap.id, "work_item", id, "produced", cap.scope, now);
            if (decision.len > 0) {
                try history.insertLink(s, a, "document", decision, "work_item", id, "produced", cap.scope, now);
            }
            try items.append(a, item);
        }
    }

    {
        var upd = try s.db.prepare(
            "UPDATE captures SET processing_state = ?, processing_outcome = ?, review_after = ?, revision = ? " ++
                "WHERE id = ? AND scope_id = ? AND revision = ?",
        );
        defer upd.finalize();
        // The whole outcome, not just its kind: the reason and evidence the
        // command demanded must survive somewhere a reader can see them.
        var oj = std.Io.Writer.Allocating.init(a);
        var oo = try jsonw.Obj.init(&oj.writer);
        try cmd.outcome.write(&oo);
        try oo.end();
        try shared.bindParams(upd, .{ state, oj.written(), review_after, cap.revision + 1, cap.id, cap.scope, cap.revision });
        _ = try upd.step();
        if (c.sqlite3_changes(s.db.handle) != 1) {
            return errors.fail(.stale_revision, "capture {s} changed concurrently", .{cmd.id});
        }
    }

    var updated = cap;
    updated.state = state;
    updated.review_after = review_after;
    updated.revision = cap.revision + 1;
    const out_copy = try a.create(domain.Outcome);
    out_copy.* = cmd.outcome;
    updated.outcome = out_copy;
    try history.insertHistory(s, a, "capture", cap.id, "processed", cap.scope, "", updated.revision, .{ .capture = updated }, now);
    const result = history.ProcessResult{ .capture = updated, .work_items = items.items };
    try history.writeIdem(s, a, "process", cmd.key, &hash, .{ .process_result = result }, now);
    try s.commit();
    return result;
}

fn getCaptureInTx(s: *Store, a: std.mem.Allocator, b: domain.Binding, id: []const u8) !domain.Capture {
    const clause = try shared.scopeFilter(a, b.scopes.len);
    const sql = try std.fmt.allocPrint(a, "SELECT " ++ capture_columns ++ " FROM captures WHERE id = ? AND scope_id IN ({s})", .{clause});
    var stmt = try s.db.prepare(sql);
    defer stmt.finalize();
    try shared.bindParams(stmt, .{id});
    _ = try shared.scopeArgs(stmt, 2, b);
    if (!try stmt.step()) return shared.rowAccessError(s, "captures", "capture", id);
    return scanCapture(a, stmt);
}

fn checkOutcomeRefs(s: *Store, scope: []const u8, o: domain.Outcome) !void {
    if (o.project_id) |id| try checkSameScope(s, "projects", "project", id, scope);
    if (o.area_id) |id| try checkSameScope(s, "areas", "area", id, scope);
    if (o.context_id) |id| try checkSameScope(s, "contexts", "context", id, scope);
}

fn checkSameScope(s: *Store, table: []const u8, noun: []const u8, id: []const u8, scope: []const u8) !void {
    var sql_buf: [96]u8 = undefined;
    const sql = std.fmt.bufPrint(&sql_buf, "SELECT scope_id FROM {s} WHERE id = ?", .{table}) catch unreachable;
    var stmt = try s.db.prepare(sql);
    defer stmt.finalize();
    try shared.bindParams(stmt, .{id});
    if (!try stmt.step()) return errors.invalid("unknown {s} reference {s}", .{ noun, id });
    if (!std.mem.eql(u8, stmt.text(0), scope)) {
        return errors.fail(.scope_denied, "{s} {s} belongs to scope {s}, not {s}", .{ noun, id, stmt.text(0), scope });
    }
}

fn writeProcessRequest(w: *std.Io.Writer, cmd: ProcessCmd, decision: []const u8) !void {
    var o = try jsonw.Obj.init(w);
    try history.writeBinding(&o, cmd.binding);
    try o.str("Key", cmd.key);
    // Emitted only when set so a request of the pre-v3 shape hashes as it did.
    if (decision.len > 0) try o.str("Decision", decision);
    try o.str("ID", cmd.id);
    try o.int("Expected", cmd.expected);
    var inner = try o.obj("Outcome");
    try cmd.outcome.write(&inner);
    try inner.end();
    try o.end();
}

fn parseProcessResult(a: std.mem.Allocator, stored: []const u8) !history.ProcessResult {
    const parsed = std.json.parseFromSlice(std.json.Value, a, stored, .{}) catch
        return errors.fail(.io_error, "stored result is unreadable", .{});
    const cap_val = jsonw.field(parsed.value, "capture") orelse return errors.fail(.io_error, "stored result is unreadable", .{});
    var items = std.ArrayList(domain.WorkItem).empty;
    if (jsonw.arrField(parsed.value, "work_items")) |list| {
        for (list) |v| try items.append(a, try work.workItemFromValueFull(a, v));
    }
    return .{ .capture = try captureFromValue(a, cap_val), .work_items = items.items };
}

test "capture writes one pending row and replays idempotently" {
    var s = try Store.open(":memory:");
    defer s.close();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    _ = try registry.applyConfig(&s, a, &.{.{ .id = "personal", .kind = "personal" }}, &.{
        .{ .id = "personal", .kind = "personal", .actor = "tester", .scopes = &.{"personal"} },
    }, 1_700_000_000);
    const b = domain.Binding{ .profile = "personal", .actor = "tester", .scopes = &.{"personal"} };
    const cap = try capture(&s, a, .{ .binding = b, .key = "k1", .text = "hello" }, 1_700_000_000);
    try std.testing.expectEqualStrings("C-20231114-001", cap.id);
    try std.testing.expectEqualStrings("pending", cap.state);
    const again = try capture(&s, a, .{ .binding = b, .key = "k1", .text = "hello" }, 1_700_000_000);
    try std.testing.expectEqualStrings(cap.id, again.id);
    try std.testing.expectError(error.Ztd, capture(&s, a, .{ .binding = b, .key = "k1", .text = "other" }, 1_700_000_000));
    try std.testing.expectEqual(errors.Family.idempotency_conflict, errors.getFamily());
}

pub const InboxStats = struct { pending: i64, due: i64, remaining: i64 };

pub fn inboxStats(s: *Store, a: std.mem.Allocator, b: domain.Binding, now: Timestamp) !InboxStats {
    try shared.validateBinding(b);
    const sql = try std.fmt.allocPrint(a, "SELECT COALESCE(SUM(CASE WHEN processing_state = 'pending' THEN 1 ELSE 0 END), 0), " ++
        "COALESCE(SUM(CASE WHEN processing_state = 'deferred' AND review_after <= ? THEN 1 ELSE 0 END), 0) " ++
        "FROM captures WHERE scope_id IN ({s})", .{try shared.scopeFilter(a, b.scopes.len)});
    var stmt = try s.db.prepare(sql);
    defer stmt.finalize();
    try shared.bindParams(stmt, .{try shared.fmtTs(a, now)});
    _ = try shared.scopeArgs(stmt, 2, b);
    _ = try stmt.step();
    const pending = stmt.int(0);
    const due = stmt.int(1);
    return .{ .pending = pending, .due = due, .remaining = pending + due };
}
