//! MCP tool catalog, argument handling, and implementations.

const std = @import("std");
const Io = std.Io;
const jsonw = @import("../json.zig");
const domain = @import("../domain.zig");
const documents = @import("../store/documents.zig");
const focus = @import("../store/focus.zig");
const inbox = @import("../store/inbox.zig");
const planning = @import("../store/planning.zig");
const reviews = @import("../store/reviews.zig");
const shared = @import("../store/shared.zig");
const sources_store = @import("../store/sources.zig");
const trace = @import("../store/trace.zig");
const work = @import("../store/work.zig");
const compact = @import("../compact.zig");
const store_mod = @import("../store/store.zig");
const errors = @import("../errors.zig");
const timeutil = @import("../timeutil.zig");

const Store = store_mod.Store;

pub const tools_default = std.mem.trimEnd(u8, @embedFile("assets/tools.json"), " \n\r\t");
pub const tools_delete = tools_default[0 .. tools_default.len - 2] ++
    "," ++ @embedFile("assets/delete_source.json") ++ "]}";
const max_doc_put_bytes = 512 << 10;

pub fn argStr(args: ?std.json.Value, name: []const u8) []const u8 {
    const a = args orelse return "";
    return jsonw.strField(a, name) orelse "";
}

// ---------------------------------------------------------------- arguments

fn optArg(a: std.mem.Allocator, args: ?std.json.Value, name: []const u8) !?[]const u8 {
    const v = argStr(args, name);
    if (v.len == 0) return null;
    return try shared.dup(a, v);
}

fn argOpt(args: ?std.json.Value, name: []const u8) ?[]const u8 {
    const a = args orelse return null;
    return jsonw.strField(a, name);
}

fn argInt(args: ?std.json.Value, name: []const u8) i64 {
    const a = args orelse return 0;
    return jsonw.intField(a, name) orelse 0;
}

fn argRevision(args: ?std.json.Value) !i64 {
    const value = jsonw.field(args orelse return 0, "expected_revision") orelse return 0;
    return switch (value) {
        .integer => |n| if (n >= 0) n else errors.invalid("expected_revision must be a nonnegative integer", .{}),
        else => errors.invalid("expected_revision must be a nonnegative integer", .{}),
    };
}

fn argOptBool(args: ?std.json.Value, name: []const u8) ?bool {
    const a = args orelse return null;
    return jsonw.boolField(a, name);
}

fn argArr(args: ?std.json.Value, name: []const u8) ?[]std.json.Value {
    const a = args orelse return null;
    return jsonw.arrField(a, name);
}

fn argStrings(a: std.mem.Allocator, args: ?std.json.Value, name: []const u8) ![]const []const u8 {
    const raw = argArr(args, name) orelse return &.{};
    const values = try a.alloc([]const u8, raw.len);
    for (raw, values) |item, *value| value.* = if (item == .string) item.string else "";
    return values;
}

fn parseItems(a: std.mem.Allocator, v: ?std.json.Value) ![]const domain.SourceItem {
    const items = argArr(v, "items") orelse return &.{};
    const out = try a.alloc(domain.SourceItem, items.len);
    for (items, 0..) |item, i| {
        out[i] = .{
            .external_id = try shared.dup(a, argStr(item, "external_id")),
            .external_revision = try shared.dup(a, argStr(item, "external_revision")),
            .original_text = try shared.dup(a, argStr(item, "original_text")),
            .source_uri = try shared.dupOpt(a, argOpt(item, "source_uri")),
            .occurred_at = try shared.dupOpt(a, argOpt(item, "occurred_at")),
            .provider_metadata_summary = try shared.dupOpt(a, argOpt(item, "provider_metadata_summary")),
        };
    }
    return out;
}

// ------------------------------------------------------------------- tools

pub fn callTool(
    arena: std.mem.Allocator,
    io: Io,
    st: *Store,
    b: domain.Binding,
    allow_delete: bool,
    catalog: std.json.Value,
    name: []const u8,
    args: ?std.json.Value,
) ![]const u8 {
    const now = timeutil.now(io);
    try validateToolArgs(catalog, name, args);
    if (std.mem.eql(u8, name, "status")) return std.json.Stringify.valueAlloc(arena, .{
        .profile = b.profile,
        .actor = b.actor,
        .effective_scopes = b.scopes,
    }, .{});
    if (std.mem.eql(u8, name, "capture")) return try toolCapture(arena, st, b, args, now);
    if (std.mem.eql(u8, name, "inbox_next")) return try toolInboxNext(arena, st, b, now);
    if (std.mem.eql(u8, name, "process_capture")) return try toolProcess(arena, st, b, args, now);
    if (std.mem.eql(u8, name, "prepare")) return try toolPrepare(arena, st, b, args, now);
    if (std.mem.eql(u8, name, "commit_plan")) return try toolCommitPlan(arena, st, b, args, now);
    if (std.mem.eql(u8, name, "focus_start")) return try toolFocusStart(arena, st, b, args, now);
    if (std.mem.eql(u8, name, "checkpoint")) return try toolCheckpoint(arena, st, b, args, now);
    if (std.mem.eql(u8, name, "focus_finish")) return try toolFocusFinish(arena, st, b, args, now);
    if (std.mem.eql(u8, name, "record_review")) return try toolReview(arena, st, b, args, now);
    if (std.mem.eql(u8, name, "sources")) return try toolSources(arena, st, b);
    if (std.mem.eql(u8, name, "record_source_review")) return try toolSourceReview(arena, st, b, args, now);
    if (std.mem.eql(u8, name, "find")) return try toolFind(arena, st, b, args);
    if (std.mem.eql(u8, name, "read")) return try toolRead(arena, st, b, args);
    if (std.mem.eql(u8, name, "doc_search")) return try toolDocSearch(arena, st, b, args);
    if (std.mem.eql(u8, name, "doc_get")) return try toolDocGet(arena, st, b, args);
    if (std.mem.eql(u8, name, "doc_related")) return try toolDocRelated(arena, st, b, args);
    if (std.mem.eql(u8, name, "doc_put")) return try toolDocPut(arena, st, b, args, now);
    if (std.mem.eql(u8, name, "trace")) return try toolTrace(arena, st, b, args);
    if (allow_delete and std.mem.eql(u8, name, "delete_source")) return try toolDeleteSource(arena, st, b, args, now);
    return errors.invalid("unknown tool \"{s}\"", .{name});
}

/// Rejects the arguments a tool's own inputSchema forbids: unknown properties
/// when `additionalProperties` is false, and any missing `required` entry.
/// Only the two rules the schemas state are enforced; the typed handlers
/// validate the values themselves.
fn validateToolArgs(root: std.json.Value, name: []const u8, args: ?std.json.Value) !void {
    if (root != .object) return;
    const tools = jsonw.arrField(root, "tools") orelse return;
    for (tools) |tool| {
        if (tool != .object) continue;
        const tool_name = jsonw.strField(tool, "name") orelse continue;
        if (!std.mem.eql(u8, tool_name, name)) continue;
        const schema = jsonw.field(tool, "inputSchema") orelse return;
        if (schema != .object) return;
        const props = jsonw.field(schema, "properties");

        if (args) |given| {
            if (given != .object) return errors.invalid("tool arguments must be an object", .{});
            if (props) |p| {
                if (p == .object) {
                    const closed = jsonw.boolField(schema, "additionalProperties") orelse true;
                    if (!closed) {
                        var it = given.object.iterator();
                        while (it.next()) |kv| {
                            if (p.object.get(kv.key_ptr.*) == null) {
                                return errors.invalid("additional properties: \"{s}\" is not part of the {s} schema", .{ kv.key_ptr.*, name });
                            }
                        }
                    }
                }
            }
        }
        const required = jsonw.arrField(schema, "required") orelse return;
        for (required) |field| {
            if (field != .string) continue;
            const present = if (args) |given|
                (given == .object and given.object.get(field.string) != null)
            else
                false;
            if (!present) return errors.invalid("required: missing \"{s}\" for {s}", .{ field.string, name });
        }
        return;
    }
}

fn toolCapture(a: std.mem.Allocator, st: *Store, b: domain.Binding, args: ?std.json.Value, now: timeutil.Timestamp) ![]const u8 {
    const source = argStr(args, "source_id");
    const cap = inbox.capture(st, a, .{
        .binding = b,
        .key = try shared.dup(a, argStr(args, "idempotency_key")),
        .text = try shared.dup(a, argStr(args, "text")),
        .source_id = try shared.dup(a, source),
    }, now) catch |err| {
        // A missing source answers the same not_found as an out-of-scope one.
        if (source.len > 0 and err == error.Ztd) {
            const fam = errors.getFamily();
            if (fam == .not_found or fam == .scope_denied) return errors.fail(.not_found, "not found", .{});
        }
        return err;
    };
    return jsonw.encodeObject(a, cap);
}

fn toolInboxNext(a: std.mem.Allocator, st: *Store, b: domain.Binding, now: timeutil.Timestamp) ![]const u8 {
    const cap = try inbox.inboxNext(st, a, b, now);
    const stats = try inbox.inboxStats(st, a, b, now);
    return compact.inbox(a, cap, stats);
}

fn toolProcess(a: std.mem.Allocator, st: *Store, b: domain.Binding, args: ?std.json.Value, now: timeutil.Timestamp) ![]const u8 {
    var outcome = domain.Outcome{
        .kind = argStr(args, "outcome"),
        .titles = try argStrings(a, args, "titles"),
    };
    outcome.project_id = try optArg(a, args, "project_id");
    if (args) |value| {
        if (jsonw.field(value, "external_ref")) |raw_ref| {
            const ref = std.json.parseFromValue(domain.ExternalRef, a, raw_ref, .{}) catch
                return errors.invalid("external_ref must be an object with valid provider, id and HTTPS url", .{});
            outcome.external_ref = ref.value;
        }
    }
    outcome.area_id = try optArg(a, args, "area_id");
    outcome.context_id = try optArg(a, args, "context_id");
    outcome.waiting_on = (try optArg(a, args, "waiting_on")) orelse "";
    outcome.reason = (try optArg(a, args, "reason")) orelse "";
    outcome.result_evidence = (try optArg(a, args, "result_evidence")) orelse "";
    if (argStr(args, "review_after").len > 0) {
        const t = timeutil.parseDate(argStr(args, "review_after")) catch
            return errors.invalid("review_after must be YYYY-MM-DD", .{});
        outcome.review_after = try shared.fmtTs(a, t);
    }
    const res = try inbox.process(st, a, .{
        .binding = b,
        .key = try shared.dup(a, argStr(args, "idempotency_key")),
        .id = try shared.dup(a, argStr(args, "capture_id")),
        .expected = try argRevision(args),
        .outcome = outcome,
    }, (try optArg(a, args, "decision")) orelse "", now);
    var aw = Io.Writer.Allocating.init(a);
    var o = try jsonw.Obj.init(&aw.writer);
    var c = try o.obj("capture");
    try res.capture.write(&c);
    try c.end();
    if (res.work_items.len > 0) {
        var arr = try o.arr("work_items");
        for (res.work_items) |item| {
            var io_item = try arr.obj();
            try item.write(&io_item);
            try io_item.end();
        }
        try arr.end();
    }
    try o.end();
    return aw.written();
}

fn toolPrepare(a: std.mem.Allocator, st: *Store, b: domain.Binding, args: ?std.json.Value, now: timeutil.Timestamp) ![]const u8 {
    if (argOptBool(args, "packet") orelse false) {
        return planning.preparePacket(st, a, b, try shared.dup(a, argStr(args, "date")), now);
    }
    const brief = try planning.prepare(st, a, b, try shared.dup(a, argStr(args, "date")), now, false);
    return jsonw.encodeObject(a, brief);
}

fn toolCommitPlan(a: std.mem.Allocator, st: *Store, b: domain.Binding, args: ?std.json.Value, now: timeutil.Timestamp) ![]const u8 {
    var items: []const planning.PlanItemCmd = &.{};
    if (argArr(args, "items")) |raw| {
        const list = try a.alloc(planning.PlanItemCmd, raw.len);
        for (raw, 0..) |it, i| {
            list[i] = .{
                .work_item_id = try shared.dup(a, argStr(it, "work_item_id")),
                .role = try shared.dup(a, argStr(it, "role")),
                .position = @intCast(i),
            };
        }
        items = list;
    }
    const plan = try planning.commitPlan(st, a, .{
        .binding = b,
        .key = try shared.dup(a, argStr(args, "idempotency_key")),
        .kind = try shared.dup(a, argStr(args, "kind")),
        .period = try shared.dup(a, argStr(args, "period")),
        .expected = try argRevision(args),
        .override_id = try shared.dup(a, argStr(args, "override_id")),
        .items = items,
    }, (try optArg(a, args, "decision")) orelse "", now);
    return jsonw.encodeObject(a, plan);
}

fn toolFocusStart(a: std.mem.Allocator, st: *Store, b: domain.Binding, args: ?std.json.Value, now: timeutil.Timestamp) ![]const u8 {
    const res = try focus.startFocus(st, a, .{
        .binding = b,
        .key = try shared.dup(a, argStr(args, "idempotency_key")),
        .item = try shared.dup(a, argStr(args, "work_item_id")),
    }, now);
    var aw = Io.Writer.Allocating.init(a);
    var o = try jsonw.Obj.init(&aw.writer);
    var f = try o.obj("focus");
    try res.focus.write(&f);
    try f.end();
    if (res.checkpoints.len > 0) {
        var arr = try o.arr("checkpoints");
        for (res.checkpoints) |cp| {
            var item = try arr.obj();
            try cp.write(&item);
            try item.end();
        }
        try arr.end();
    }
    try o.end();
    return aw.written();
}

fn toolCheckpoint(a: std.mem.Allocator, st: *Store, b: domain.Binding, args: ?std.json.Value, now: timeutil.Timestamp) ![]const u8 {
    const cp = try focus.recordCheckpoint(st, a, .{
        .binding = b,
        .key = try shared.dup(a, argStr(args, "idempotency_key")),
        .item = try shared.dup(a, argStr(args, "work_item_id")),
        .result = try shared.dup(a, argStr(args, "result")),
        .evidence = try argStrings(a, args, "evidence"),
        .uncertain = try shared.dup(a, argStr(args, "uncertainties")),
        .next_action = try shared.dup(a, argStr(args, "next_action")),
    }, now);
    return jsonw.encodeObject(a, cp);
}

fn toolFocusFinish(a: std.mem.Allocator, st: *Store, b: domain.Binding, args: ?std.json.Value, now: timeutil.Timestamp) ![]const u8 {
    const f = try focus.finishFocus(st, a, .{
        .binding = b,
        .key = try shared.dup(a, argStr(args, "idempotency_key")),
        .focus = try shared.dup(a, argStr(args, "focus_id")),
        .outcome = try shared.dup(a, argStr(args, "outcome")),
    }, now);
    return jsonw.encodeObject(a, f);
}

fn toolReview(a: std.mem.Allocator, st: *Store, b: domain.Binding, args: ?std.json.Value, now: timeutil.Timestamp) ![]const u8 {
    const r = try reviews.recordReview(st, a, .{
        .binding = b,
        .key = try shared.dup(a, argStr(args, "idempotency_key")),
        .kind = try shared.dup(a, argStr(args, "kind")),
        .period = try shared.dup(a, argStr(args, "period")),
        .outcomes = try shared.dup(a, argStr(args, "outcomes")),
        .coverage = try shared.dup(a, argStr(args, "coverage")),
        .complete = argOptBool(args, "complete") orelse true,
    }, argOptBool(args, "derive") orelse false, "", now);
    return jsonw.encodeObject(a, r);
}

fn toolSources(a: std.mem.Allocator, st: *Store, b: domain.Binding) ![]const u8 {
    const sources = try sources_store.listSources(st, a, b);
    var aw = Io.Writer.Allocating.init(a);
    var o = try jsonw.Obj.init(&aw.writer);
    var arr = try o.arr("sources");
    for (sources) |src| {
        var item = try arr.obj();
        try src.write(&item);
        try item.end();
    }
    try arr.end();
    try o.end();
    return aw.written();
}

fn toolSourceReview(a: std.mem.Allocator, st: *Store, b: domain.Binding, args: ?std.json.Value, now: timeutil.Timestamp) ![]const u8 {
    var kind = try shared.dup(a, argStr(args, "result_kind"));
    if (kind.len == 0) kind = "reported";
    if (!std.mem.eql(u8, kind, "reported")) {
        return errors.invalid("observed coverage requires a trusted host adapter; only reported is accepted here", .{});
    }
    const res = try sources_store.recordSourceReview(st, a, .{
        .binding = b,
        .source_id = try shared.dup(a, argStr(args, "source_id")),
        .batch_id = try shared.dup(a, argStr(args, "batch_id")),
        .key = try shared.dup(a, argStr(args, "idempotency_key")),
        .result_kind = kind,
        .retrieval = try domain.SourceRetrieval.fromValue(a, jsonw.field(args orelse .null, "retrieval")),
        .items = try parseItems(a, args),
    }, now);
    return compact.sourceReview(a, res, false);
}

fn toolFind(a: std.mem.Allocator, st: *Store, b: domain.Binding, args: ?std.json.Value) ![]const u8 {
    var limit = argInt(args, "limit");
    if (limit <= 0) limit = 8;
    if (limit > 20) limit = 20;
    const items = try work.find(st, a, b, try shared.dup(a, argStr(args, "query")), limit);
    var aw = Io.Writer.Allocating.init(a);
    var o = try jsonw.Obj.init(&aw.writer);
    if (items.len == 0) {
        try o.raw("items", "null");
    } else {
        var arr = try o.arr("items");
        for (items) |item| {
            var w = try arr.obj();
            try item.write(&w);
            try w.end();
        }
        try arr.end();
    }
    try o.end();
    return aw.written();
}

fn toolRead(a: std.mem.Allocator, st: *Store, b: domain.Binding, args: ?std.json.Value) ![]const u8 {
    const ids = argArr(args, "ids") orelse {
        return errors.invalid("ids is required", .{});
    };
    if (ids.len == 0) return errors.invalid("ids is required", .{});
    if (ids.len > 5) return errors.invalid("at most 5 ids", .{});

    var aw = Io.Writer.Allocating.init(a);
    var o = try jsonw.Obj.init(&aw.writer);
    var captures: std.ArrayList(domain.Capture) = .empty;
    var work_items: std.ArrayList(domain.WorkItem) = .empty;
    var checkpoints = std.StringHashMap(?domain.Checkpoint).init(a);
    for (ids) |idv| {
        const id = switch (idv) {
            .string => |s| s,
            else => "",
        };
        if (std.mem.startsWith(u8, id, "C-")) {
            const cap = inbox.getCapture(st, a, b, id) catch |err| {
                if (err == error.Ztd) return readError(err);
                return err;
            };
            try captures.append(a, cap);
        } else if (std.mem.startsWith(u8, id, "T-")) {
            const pair = focus.getWorkItemWithCheckpoint(st, a, b, id) catch |err| {
                if (err == error.Ztd) return readError(err);
                return err;
            };
            try work_items.append(a, pair.item);
            try checkpoints.put(try shared.dup(a, id), pair.checkpoint);
        } else {
            return errors.invalid("unknown id \"{s}\"", .{id});
        }
    }
    if (captures.items.len > 0) {
        var arr = try o.arr("captures");
        for (captures.items) |cap| {
            var item = try arr.obj();
            try cap.write(&item);
            try item.end();
        }
        try arr.end();
    }
    if (work_items.items.len > 0) {
        var arr = try o.arr("work_items");
        for (work_items.items) |wi| {
            var item = try arr.obj();
            try wi.write(&item);
            try item.end();
        }
        try arr.end();
    }
    if (checkpoints.count() > 0) {
        var map_obj = try o.obj("checkpoints");
        var it = checkpoints.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.*) |cp| {
                var item = try map_obj.obj(entry.key_ptr.*);
                try cp.write(&item);
                try item.end();
            } else {
                try map_obj.raw(entry.key_ptr.*, "null");
            }
        }
        try map_obj.end();
    }
    try o.end();
    return aw.written();
}

fn readError(err: anyerror) anyerror {
    if (err != error.Ztd) return err;
    const fam = errors.getFamily();
    if (fam == .not_found or fam == .scope_denied) return errors.fail(.not_found, "not found", .{});
    return err;
}

fn toolDocSearch(a: std.mem.Allocator, st: *Store, b: domain.Binding, args: ?std.json.Value) ![]const u8 {
    const hits = try documents.searchDocumentsBy(
        st,
        a,
        b,
        try shared.dup(a, argStr(args, "query")),
        try shared.dup(a, argStr(args, "kind")),
        (try optArg(a, args, "record_kind")) orelse "",
        argInt(args, "limit"),
    );
    var shown = hits.len;
    while (true) {
        var aw = Io.Writer.Allocating.init(a);
        var o = try jsonw.Obj.init(&aw.writer);
        var arr = try o.arr("hits");
        for (hits[0..shown]) |h| {
            var item = try arr.obj();
            var d = try item.obj("document");
            try h.document.write(&d);
            try d.end();
            try item.float("rank", h.rank);
            try item.str("snippet", h.snippet);
            try item.end();
        }
        try arr.end();
        if (shown < hits.len) {
            try o.boolean("truncated", true);
            try o.int("omitted", @intCast(hits.len - shown));
        }
        try o.end();
        if (aw.written().len <= compact.doc_search_cap or shown <= 1) return aw.written();
        shown -= 1;
    }
}

fn docScope(args: ?std.json.Value) ![]const u8 {
    const scope = argOpt(args, "scope") orelse return "";
    if (std.mem.trim(u8, scope, " \t\n\r\x0b\x0c").len == 0) {
        return errors.invalid("scope must not be blank", .{});
    }
    return scope;
}

fn toolDocGet(a: std.mem.Allocator, st: *Store, b: domain.Binding, args: ?std.json.Value) ![]const u8 {
    const d = try documents.getDocument(st, a, b, try shared.dup(a, argStr(args, "kind")), try shared.dup(a, argStr(args, "slug")), try docScope(args));
    return jsonw.encodeObject(a, d);
}

fn toolDocRelated(a: std.mem.Allocator, st: *Store, b: domain.Binding, args: ?std.json.Value) ![]const u8 {
    const source = try documents.getDocument(st, a, b, try shared.dup(a, argStr(args, "kind")), try shared.dup(a, argStr(args, "slug")), try docScope(args));
    const all = try documents.listDocuments(st, a, b, "");
    const doc = @import("../docs.zig");
    const rel = try doc.relatedDocuments(a, all, source);
    var aw = Io.Writer.Allocating.init(a);
    var o = try jsonw.Obj.init(&aw.writer);
    try doc.writeRelations(&o, rel);
    try o.end();
    return aw.written();
}

/// `options` may arrive as a JSON array (schema) or as a pre-encoded string.
fn optionsArg(a: std.mem.Allocator, args: ?std.json.Value) ![]const u8 {
    const v = jsonw.field(args orelse return "", "options") orelse return "";
    return switch (v) {
        .null => "",
        .string => |str| try shared.dup(a, str),
        else => blk: {
            var aw = Io.Writer.Allocating.init(a);
            try jsonw.writeValue(a, &aw.writer, v);
            break :blk aw.written();
        },
    };
}

fn toolTrace(a: std.mem.Allocator, st: *Store, b: domain.Binding, args: ?std.json.Value) ![]const u8 {
    const id = argStr(args, "id");
    const t = trace.traceEntity(st, a, b, id) catch |err| return readError(err);
    return compact.trace(a, t);
}

fn toolDocPut(a: std.mem.Allocator, st: *Store, b: domain.Binding, args: ?std.json.Value, now: timeutil.Timestamp) ![]const u8 {
    const scope = argStr(args, "scope");
    if (std.mem.trim(u8, scope, " \t\n\r\x0b\x0c").len == 0) {
        return errors.invalid("scope is required", .{});
    }
    const slug = argStr(args, "slug");
    const title = argStr(args, "title");
    const body = argStr(args, "body");
    if (slug.len + title.len + body.len > max_doc_put_bytes) {
        return errors.invalid("combined slug, title and body exceed {d} bytes", .{max_doc_put_bytes});
    }
    const d = try documents.putDocument(st, a, .{
        .binding = b,
        .scope = try shared.dup(a, scope),
        .kind = "knowledge",
        .slug = try shared.dup(a, slug),
        .title = try shared.dup(a, title),
        .body = try shared.dup(a, body),
        .status = "draft",
        .expected = try argRevision(args),
        .draft_only = true,
        .record_kind = (try optArg(a, args, "record_kind")) orelse "",
        .rationale = (try optArg(a, args, "rationale")) orelse "",
        .options_json = try optionsArg(a, args),
        .evidence = try argStrings(a, args, "evidence"),
    }, now);
    return jsonw.encodeObject(a, d);
}

fn toolDeleteSource(a: std.mem.Allocator, st: *Store, b: domain.Binding, args: ?std.json.Value, now: timeutil.Timestamp) ![]const u8 {
    const src = sources_store.deleteSource(st, a, b, try shared.dup(a, argStr(args, "source_id")), try shared.dup(a, argStr(args, "idempotency_key")), now) catch |err| {
        // A missing source and one outside the binding answer alike, so a
        // model cannot probe the registry through deletion.
        if (err == error.Ztd) {
            const fam = errors.getFamily();
            if (fam == .not_found or fam == .scope_denied) return errors.fail(.not_found, "not found", .{});
        }
        return err;
    };
    var aw = Io.Writer.Allocating.init(a);
    var o = try jsonw.Obj.init(&aw.writer);
    var inner = try o.obj("source");
    try src.write(&inner);
    try inner.end();
    try o.end();
    return aw.written();
}

test "each MCP source schema declares every field the source writer can emit" {
    const catalog = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, tools_delete, .{});
    defer catalog.deinit();
    var checked: usize = 0;
    for (jsonw.arrField(catalog.value, "tools").?) |tool| {
        const output = jsonw.field(tool, "outputSchema") orelse continue;
        const variants = jsonw.arrField(output, "oneOf") orelse &.{output};
        for (variants) |variant| {
            const props = jsonw.field(variant, "properties") orelse continue;
            const source = if (std.mem.eql(u8, argStr(tool, "name"), "delete_source"))
                jsonw.field(props, "source").?
            else
                jsonw.field(jsonw.field(props, "sources") orelse continue, "items").?;
            const fields = jsonw.field(source, "properties").?;
            for (domain.source_specs) |spec| try std.testing.expect(fields.object.contains(spec.json));
            checked += 1;
        }
    }
    try std.testing.expectEqual(3, checked);
}

test "the delete bundle is the default bundle plus delete_source" {
    const a = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const ar = arena_state.allocator();

    const base = try std.json.parseFromSlice(std.json.Value, ar, tools_default, .{});
    const with_delete = try std.json.parseFromSlice(std.json.Value, ar, tools_delete, .{});
    const base_tools = base.value.object.get("tools").?.array.items;
    const del_tools = with_delete.value.object.get("tools").?.array.items;
    try std.testing.expectEqual(base_tools.len + 1, del_tools.len);

    var names = std.StringHashMap(void).init(ar);
    for (base_tools) |tool| try names.put(tool.object.get("name").?.string, {});
    var extra: ?[]const u8 = null;
    for (del_tools) |tool| {
        const name = tool.object.get("name").?.string;
        if (names.contains(name)) continue;
        try std.testing.expect(extra == null);
        extra = name;
    }
    try std.testing.expectEqualStrings("delete_source", extra.?);
}
