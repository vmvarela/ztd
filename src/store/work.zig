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

pub const work_item_columns = "id, scope_id, area_id, project_id, context_id, title, " ++
    "origin_capture_id, lifecycle, waiting_on, due_at, closure_kind, closed_at, " ++
    "resolution, revision, created_at, updated_at, custom_fields, external_ref";

const lifecycle_order = "ORDER BY CASE lifecycle " ++
    "WHEN 'next' THEN 0 WHEN 'waiting' THEN 1 WHEN 'someday' THEN 2 ELSE 3 END, ";

pub fn scanWorkItem(a: std.mem.Allocator, stmt: anytype) !domain.WorkItem {
    return records.scanEntity(domain.WorkItem, &domain.work_item_specs, a, stmt);
}

pub fn getWorkItem(s: *Store, a: std.mem.Allocator, b: domain.Binding, id: []const u8) !domain.WorkItem {
    try shared.validateBinding(b);
    const clause = try shared.scopeFilter(a, b.scopes.len);
    const sql = try std.fmt.allocPrint(a, "SELECT " ++ work_item_columns ++ " FROM work_items WHERE id = ? AND scope_id IN ({s})", .{clause});
    var stmt = try s.db.prepare(sql);
    defer stmt.finalize();
    try shared.bindParams(stmt, .{id});
    _ = try shared.scopeArgs(stmt, 2, b);
    if (!try stmt.step()) return shared.rowAccessError(s, "work_items", "work item", id);
    return scanWorkItem(a, stmt);
}

const ListFilter = struct {
    lifecycle: []const u8 = "",
    context: []const u8 = "",
    project: []const u8 = "",
    scope: []const u8 = "",
};

pub fn listWorkItems(
    s: *Store,
    a: std.mem.Allocator,
    b: domain.Binding,
    filter: ListFilter,
) ![]domain.WorkItem {
    try shared.validateBinding(b);
    const clause = try shared.scopeFilter(a, b.scopes.len);
    var sql = std.Io.Writer.Allocating.init(a);
    const w = &sql.writer;
    try w.writeAll("SELECT " ++ work_item_columns ++ " FROM work_items WHERE scope_id IN (");
    try w.writeAll(clause);
    try w.writeAll(")");

    if (filter.lifecycle.len > 0) {
        const ok = std.mem.eql(u8, filter.lifecycle, "next") or std.mem.eql(u8, filter.lifecycle, "waiting") or
            std.mem.eql(u8, filter.lifecycle, "someday") or std.mem.eql(u8, filter.lifecycle, "archived");
        if (!ok) return errors.invalid("unknown lifecycle \"{s}\"", .{filter.lifecycle});
        try w.writeAll(" AND lifecycle = ?");
    }
    if (filter.context.len > 0) {
        try w.writeAll(" AND context_id IN (SELECT id FROM contexts WHERE name = ? AND scope_id IN (");
        try w.writeAll(clause);
        try w.writeAll("))");
    }
    if (filter.project.len > 0) try w.writeAll(" AND project_id = ?");
    if (filter.scope.len > 0) {
        if (!b.allows(filter.scope)) {
            return errors.fail(.scope_denied, "scope {s} is outside the active scopes", .{filter.scope});
        }
        try w.writeAll(" AND scope_id = ?");
    }
    try w.writeAll(" " ++ lifecycle_order ++ "updated_at DESC, id ASC");

    var stmt = try s.db.prepare(sql.written());
    defer stmt.finalize();
    var idx = try shared.scopeArgs(stmt, 1, b);
    if (filter.lifecycle.len > 0) {
        try stmt.bindText(idx, filter.lifecycle);
        idx += 1;
    }
    if (filter.context.len > 0) {
        try stmt.bindText(idx, filter.context);
        idx += 1;
        idx = try shared.scopeArgs(stmt, idx, b);
    }
    if (filter.project.len > 0) {
        try stmt.bindText(idx, filter.project);
        idx += 1;
    }
    if (filter.scope.len > 0) {
        try stmt.bindText(idx, filter.scope);
        idx += 1;
    }
    var list = std.ArrayList(domain.WorkItem).empty;
    while (try stmt.step()) try list.append(a, try scanWorkItem(a, stmt));
    return list.items;
}

pub fn find(s: *Store, a: std.mem.Allocator, b: domain.Binding, query: []const u8, limit_in: i64) ![]domain.WorkItem {
    try shared.validateBinding(b);
    if (shared.trimmed(query).len == 0) return errors.invalid("search query is required", .{});
    const limit: i64 = if (limit_in <= 0) 10 else if (limit_in > 50) 50 else limit_in;
    const clause = try shared.scopeFilter(a, b.scopes.len);
    const sql = try std.fmt.allocPrint(a, "SELECT " ++ work_item_columns ++ " FROM work_items WHERE scope_id IN ({s})" ++
        " AND instr(lower(title), lower(?)) > 0 " ++ lifecycle_order ++ "updated_at DESC, id ASC LIMIT ?", .{clause});
    var stmt = try s.db.prepare(sql);
    defer stmt.finalize();
    const idx = try shared.scopeArgs(stmt, 1, b);
    try stmt.bindText(idx, query);
    try stmt.bindInt(idx + 1, limit);
    var list = std.ArrayList(domain.WorkItem).empty;
    while (try stmt.step()) try list.append(a, try scanWorkItem(a, stmt));
    return list.items;
}

const MoveCmd = struct {
    binding: domain.Binding,
    key: []const u8,
    id: []const u8,
    target: []const u8,
    text: ?[]const u8 = null,
    waiting_on: ?[]const u8 = null,
    resolution: ?[]const u8 = null,
    closure_kind: []const u8 = "",
    fields: []const [2][]const u8 = &.{},
    expected: i64 = 0,
};

fn validateMove(cmd: MoveCmd) !void {
    try shared.validateBinding(cmd.binding);
    try shared.requireKey(cmd.key);
    if (shared.trimmed(cmd.id).len == 0) return errors.invalid("work item id is required", .{});
    const target_ok = std.mem.eql(u8, cmd.target, "next") or std.mem.eql(u8, cmd.target, "waiting") or
        std.mem.eql(u8, cmd.target, "someday") or std.mem.eql(u8, cmd.target, "archived");
    if (!target_ok) return errors.invalid("move target must be next, waiting, someday or archived, got \"{s}\"", .{cmd.target});
    if (cmd.text) |t| if (shared.trimmed(t).len == 0) return errors.invalid("text cannot be empty", .{});
    if (std.mem.eql(u8, cmd.target, "waiting")) {
        if (cmd.waiting_on == null or shared.trimmed(cmd.waiting_on.?).len == 0) return errors.invalid("waiting requires waiting_on", .{});
    }
    if (std.mem.eql(u8, cmd.target, "archived")) {
        if (cmd.resolution == null or shared.trimmed(cmd.resolution.?).len == 0) return errors.invalid("archive requires resolution", .{});
    }
    const closure_ok = cmd.closure_kind.len == 0 or std.mem.eql(u8, cmd.closure_kind, "completed") or
        std.mem.eql(u8, cmd.closure_kind, "cancelled") or std.mem.eql(u8, cmd.closure_kind, "unspecified");
    if (!closure_ok) return errors.invalid("closure kind must be completed, cancelled or unspecified, got \"{s}\"", .{cmd.closure_kind});
    for (cmd.fields, 0..) |kv, i| {
        if (shared.trimmed(kv[0]).len == 0) return errors.invalid("field keys cannot be empty", .{});
        for (cmd.fields[0..i]) |prev| {
            if (std.mem.eql(u8, prev[0], kv[0])) return errors.invalid("duplicate field key \"{s}\"", .{kv[0]});
        }
        if (isReservedField(kv[0])) {
            return errors.invalid("field \"{s}\" is reserved: waiting_on, resolution, context, client, project, captured_at and closed_at have their own columns", .{kv[0]});
        }
        if (std.mem.indexOfAny(u8, kv[0], ":=") != null) {
            return errors.invalid("field {s} must be key:value", .{kv[0]});
        }
    }
}

fn isReservedField(key: []const u8) bool {
    const reserved = [_][]const u8{ "context", "client", "project", "captured_at", "closed_at", "waiting_on", "resolution" };
    for (reserved) |r| if (std.mem.eql(u8, key, r)) return true;
    return false;
}

test "validateMove rejects duplicate field keys" {
    const b = domain.Binding{ .profile = "personal", .actor = "tester", .scopes = &.{"personal"} };
    const duplicate = [_][2][]const u8{ .{ "a", "1" }, .{ "a", "2" } };
    try std.testing.expectError(error.Ztd, validateMove(.{
        .binding = b,
        .key = "k",
        .id = "T-1",
        .target = "next",
        .fields = &duplicate,
    }));
    try std.testing.expectEqual(errors.Family.invalid_input, errors.getFamily());
    const distinct = [_][2][]const u8{ .{ "a", "1" }, .{ "b", "2" } };
    try validateMove(.{ .binding = b, .key = "k", .id = "T-1", .target = "next", .fields = &distinct });
}

pub fn moveWorkItem(s: *Store, a: std.mem.Allocator, cmd: MoveCmd, now: Timestamp) !domain.WorkItem {
    try validateMove(cmd);
    var aw = std.Io.Writer.Allocating.init(a);
    try writeMoveRequest(&aw.writer, cmd);
    const hash = store.sha256hex(aw.written());
    const now_s = try shared.fmtTs(a, now);

    try s.begin();
    errdefer s.rollback();

    if (try history.lookupIdemStmt(s, a, "move", cmd.key, &hash)) |stored| {
        try s.commit();
        const parsed = std.json.parseFromSlice(std.json.Value, a, stored, .{}) catch
            return errors.fail(.io_error, "stored result is unreadable", .{});
        return workItemFromValueFull(a, parsed.value);
    }

    // Same loader as `show`, so a foreign id answers scope_denied either way.
    var item = try getWorkItem(s, a, cmd.binding, cmd.id);
    if (cmd.expected != 0 and cmd.expected != item.revision) {
        return errors.fail(.stale_revision, "work item {s} is at revision {d}, expected {d}", .{ item.id, item.revision, cmd.expected });
    }
    if (cmd.text) |t| item.title = t;

    var merged = std.ArrayList([2][]const u8).empty;
    if (item.custom_fields_json) |existing| {
        const parsed = std.json.parseFromSlice(std.json.Value, a, existing, .{}) catch
            return errors.invalid("work item {s} has invalid custom_fields", .{item.id});
        if (parsed.value == .object) {
            var it = parsed.value.object.iterator();
            while (it.next()) |entry| {
                var replaced = false;
                for (cmd.fields) |kv| if (std.mem.eql(u8, kv[0], entry.key_ptr.*)) {
                    replaced = true;
                };
                if (!replaced) try merged.append(a, .{ entry.key_ptr.*, entry.value_ptr.string });
            }
        }
    }
    for (cmd.fields) |kv| try merged.append(a, kv);

    item.waiting_on = "";
    item.closure_kind = "";
    item.closed_at = null;
    item.resolution = "";
    if (std.mem.eql(u8, cmd.target, "waiting")) {
        item.waiting_on = cmd.waiting_on.?;
    } else if (std.mem.eql(u8, cmd.target, "archived")) {
        const kind = if (cmd.closure_kind.len == 0) "completed" else cmd.closure_kind;
        item.closure_kind = kind;
        item.resolution = cmd.resolution.?;
        item.closed_at = now_s;
    }
    item.lifecycle = cmd.target;
    item.revision += 1;
    item.updated_at = now_s;

    const fields_json = try renderFields(a, merged.items);
    item.custom_fields_json = if (merged.items.len == 0) null else fields_json;

    {
        var upd = try s.db.prepare(
            "UPDATE work_items SET title = ?, lifecycle = ?, waiting_on = ?, closure_kind = ?, closed_at = ?, " ++
                "resolution = ?, custom_fields = ?, revision = ?, updated_at = ? WHERE id = ? AND scope_id = ? AND revision = ?",
        );
        defer upd.finalize();
        try shared.bindParams(upd, .{
            item.title,
            item.lifecycle,
            if (item.waiting_on.len == 0) null else item.waiting_on,
            if (item.closure_kind.len == 0) null else item.closure_kind,
            item.closed_at,
            if (item.resolution.len == 0) null else item.resolution,
            fields_json,
            item.revision,
            item.updated_at,
            item.id,
            item.scope,
            item.revision - 1,
        });
        _ = try upd.step();
        if (c.sqlite3_changes(s.db.handle) != 1) {
            return errors.fail(.stale_revision, "work item {s} changed concurrently", .{item.id});
        }
    }

    var changed = std.Io.Writer.Allocating.init(a);
    {
        var o = try jsonw.Obj.init(&changed.writer);
        if (cmd.text) |t| try o.str("title", t);
        if (std.mem.eql(u8, cmd.target, "waiting")) try o.str("waiting_on", cmd.waiting_on.?);
        if (std.mem.eql(u8, cmd.target, "archived")) {
            try o.str("closure_kind", item.closure_kind);
            try o.str("resolution", item.resolution);
        }
        if (merged.items.len > 0) try o.raw("custom_fields", fields_json);
        try o.end();
    }
    try history.insertHistory(s, a, "work_item", item.id, "moved", item.scope, "", item.revision, .{ .move = .{
        .target = cmd.target,
        .fields = changed.written(),
    } }, now);
    try history.writeIdem(s, a, "move", cmd.key, &hash, .{ .work_item = item }, now);
    try s.commit();
    return item;
}

fn renderFields(a: std.mem.Allocator, fields: []const [2][]const u8) ![]const u8 {
    // Go sorts map keys when marshaling; match it so stored JSON is stable.
    const sorted = try a.dupe([2][]const u8, fields);
    std.mem.sort([2][]const u8, sorted, {}, struct {
        fn less(_: void, x: [2][]const u8, y: [2][]const u8) bool {
            return std.mem.lessThan(u8, x[0], y[0]);
        }
    }.less);
    var aw = std.Io.Writer.Allocating.init(a);
    var o = try jsonw.Obj.init(&aw.writer);
    for (sorted) |kv| try o.str(kv[0], kv[1]);
    try o.end();
    return aw.written();
}

fn writeMoveRequest(w: *std.Io.Writer, cmd: MoveCmd) !void {
    var o = try jsonw.Obj.init(w);
    try history.writeBinding(&o, cmd.binding);
    try o.str("Key", cmd.key);
    try o.str("ID", cmd.id);
    try o.str("Target", cmd.target);
    try history.writeOptString(&o, "Text", cmd.text);
    try history.writeOptString(&o, "WaitingOn", cmd.waiting_on);
    try history.writeOptString(&o, "Resolution", cmd.resolution);
    try o.str("ClosureKind", cmd.closure_kind);
    if (cmd.fields.len == 0) {
        try o.raw("Fields", "null");
    } else {
        var f = try o.obj("Fields");
        const sorted = try std.heap.page_allocator.dupe([2][]const u8, cmd.fields);
        defer std.heap.page_allocator.free(sorted);
        std.mem.sort([2][]const u8, sorted, {}, struct {
            fn less(_: void, x: [2][]const u8, y: [2][]const u8) bool {
                return std.mem.lessThan(u8, x[0], y[0]);
            }
        }.less);
        for (sorted) |kv| try f.str(kv[0], kv[1]);
        try f.end();
    }
    try o.int("Expected", cmd.expected);
    try o.end();
}

pub fn workItemFromValueFull(a: std.mem.Allocator, v: std.json.Value) !domain.WorkItem {
    return records.entityFromValue(domain.WorkItem, &domain.work_item_specs, a, v);
}
