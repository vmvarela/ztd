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
const work = @import("work.zig");

const FocusStartCmd = struct { binding: domain.Binding, key: []const u8, item: []const u8 };
const CheckpointCmd = struct {
    binding: domain.Binding,
    key: []const u8,
    item: []const u8,
    result: []const u8,
    evidence: []const []const u8 = &.{},
    uncertain: []const u8 = "",
    next_action: []const u8 = "",
};
const FocusFinishCmd = struct { binding: domain.Binding, key: []const u8, focus: []const u8, outcome: []const u8 = "" };

fn writeStringArrayField(o: *jsonw.Obj, name: []const u8, items: []const []const u8) !void {
    var arr = try o.arr(name);
    for (items) |s| try arr.str(s);
    try arr.end();
}

fn writeFocusStartRequest(w: *std.Io.Writer, cmd: FocusStartCmd) !void {
    var o = try jsonw.Obj.init(w);
    try history.writeBinding(&o, cmd.binding);
    try o.str("Key", cmd.key);
    try o.str("Item", cmd.item);
    try o.end();
}

fn writeCheckpointRequest(w: *std.Io.Writer, cmd: CheckpointCmd) !void {
    var o = try jsonw.Obj.init(w);
    try history.writeBinding(&o, cmd.binding);
    try o.str("Key", cmd.key);
    try o.str("Item", cmd.item);
    try o.str("Result", cmd.result);
    try writeStringArrayField(&o, "Evidence", cmd.evidence);
    try o.str("Uncertain", cmd.uncertain);
    try o.str("NextAction", cmd.next_action);
    try o.end();
}

fn writeFocusFinishRequest(w: *std.Io.Writer, cmd: FocusFinishCmd) !void {
    var o = try jsonw.Obj.init(w);
    try history.writeBinding(&o, cmd.binding);
    try o.str("Key", cmd.key);
    try o.str("Focus", cmd.focus);
    try o.str("Outcome", cmd.outcome);
    try o.end();
}

pub fn activeFocus(s: *Store, a: std.mem.Allocator, b: domain.Binding) !?domain.ActiveFocus {
    const sql = try std.fmt.allocPrint(a,
        \\SELECT f.id, f.work_item_id, c.next_action
        \\FROM focus_sessions f JOIN work_items w ON w.id = f.work_item_id
        \\LEFT JOIN checkpoints c ON c.work_item_id = w.id AND c.scope_id = w.scope_id
        \\WHERE f.profile_id = ? AND f.actor_id = ? AND f.ended_at IS NULL AND w.scope_id IN ({s})
        \\ORDER BY c.revision DESC LIMIT 1
    , .{try shared.scopeFilter(a, b.scopes.len)});
    var stmt = try s.db.prepare(sql);
    defer stmt.finalize();
    try shared.bindParams(stmt, .{ b.profile, b.actor });
    _ = try shared.scopeArgs(stmt, 3, b);
    if (!try stmt.step()) return null;
    return try records.scan(domain.ActiveFocus, a, stmt);
}

pub fn lastCheckpoint(s: *Store, a: std.mem.Allocator, work_item_id: []const u8) !?domain.Checkpoint {
    var stmt = try s.db.prepare(
        "SELECT id, scope_id, work_item_id, result, evidence_json, uncertainties, next_action, revision, created_at " ++
            "FROM checkpoints WHERE work_item_id = ? ORDER BY revision DESC LIMIT 1",
    );
    defer stmt.finalize();
    try shared.bindParams(stmt, .{work_item_id});
    if (!try stmt.step()) return null;
    return try records.scan(domain.Checkpoint, a, stmt);
}

pub fn startFocus(s: *Store, a: std.mem.Allocator, cmd: FocusStartCmd, now: Timestamp) !history.FocusStartResult {
    try shared.validateBinding(cmd.binding);
    try shared.requireKey(cmd.key);
    if (shared.trimmed(cmd.item).len == 0) return errors.invalid("work item is required", .{});
    var aw = std.Io.Writer.Allocating.init(a);
    try writeFocusStartRequest(&aw.writer, cmd);
    const hash = store.sha256hex(aw.written());
    const now_s = try shared.fmtTs(a, now);

    try s.begin();
    errdefer s.rollback();
    if (try history.lookupIdemStmt(s, a, "focus_start", cmd.key, &hash)) |stored| {
        try s.commit();
        const parsed = std.json.parseFromSlice(std.json.Value, a, stored, .{}) catch
            return errors.fail(.io_error, "stored result is unreadable", .{});
        const fv = jsonw.field(parsed.value, "focus") orelse return errors.fail(.io_error, "stored result is unreadable", .{});
        var cps = std.ArrayList(domain.Checkpoint).empty;
        if (jsonw.arrField(parsed.value, "checkpoints")) |list| {
            for (list) |v| try cps.append(a, try records.decode(domain.Checkpoint, a, v));
        }
        return .{ .focus = try records.parseStored(domain.FocusSession, a, fv), .checkpoints = cps.items };
    }
    const item = try work.getWorkItem(s, a, cmd.binding, cmd.item);
    if (!std.mem.eql(u8, item.lifecycle, "next")) {
        return errors.fail(.invalid_transition, "work item {s} is {s}, not actionable", .{ item.id, item.lifecycle });
    }
    {
        var stmt = try s.db.prepare("SELECT id FROM focus_sessions WHERE actor_id = ? AND ended_at IS NULL");
        defer stmt.finalize();
        try shared.bindParams(stmt, .{cmd.binding.actor});
        if (try stmt.step()) {
            return errors.fail(.focus_conflict, "actor {s} already has open focus {s}", .{ cmd.binding.actor, stmt.text(0) });
        }
    }
    const date = try shared.idDate(a, now);
    const seq = try store.nextDailySeq(s.db, "focus_sessions", try std.fmt.allocPrint(a, "F-{s}-", .{date}));
    const id = try std.fmt.allocPrint(a, "F-{s}-{d:0>3}", .{ date, @as(u32, @intCast(seq)) });
    {
        var ins = try s.db.prepare(
            "INSERT INTO focus_sessions (id, profile_id, actor_id, work_item_id, started_at, ended_at, outcome, revision) " ++
                "VALUES (?, ?, ?, ?, ?, NULL, NULL, 1)",
        );
        defer ins.finalize();
        try shared.bindParams(ins, .{ id, cmd.binding.profile, cmd.binding.actor, item.id, now_s });
        _ = try ins.step();
    }
    try history.insertLink(s, a, "work_item", item.id, "focus_session", id, "produced", item.scope, now);
    const focus = domain.FocusSession{
        .id = id,
        .profile = cmd.binding.profile,
        .actor = cmd.binding.actor,
        .work_item_id = item.id,
        .started_at = now_s,
    };
    var cps = std.ArrayList(domain.Checkpoint).empty;
    if (try lastCheckpoint(s, a, item.id)) |cp| try cps.append(a, cp);
    const result = history.FocusStartResult{ .focus = focus, .checkpoints = cps.items };
    try history.insertHistory(s, a, "focus_session", id, "started", item.scope, cmd.binding.profile, 1, .{ .focus = focus }, now);
    try history.writeIdem(s, a, "focus_start", cmd.key, &hash, .{ .focus_start = result }, now);
    try s.commit();
    return result;
}

pub fn recordCheckpoint(s: *Store, a: std.mem.Allocator, cmd: CheckpointCmd, now: Timestamp) !domain.Checkpoint {
    try shared.validateBinding(cmd.binding);
    try shared.requireKey(cmd.key);
    if (shared.trimmed(cmd.item).len == 0) return errors.invalid("work item is required", .{});
    if (shared.trimmed(cmd.result).len == 0) return errors.invalid("checkpoint result is required", .{});
    var aw = std.Io.Writer.Allocating.init(a);
    try writeCheckpointRequest(&aw.writer, cmd);
    const hash = store.sha256hex(aw.written());
    const now_s = try shared.fmtTs(a, now);

    try s.begin();
    errdefer s.rollback();
    if (try history.lookupIdemStmt(s, a, "checkpoint", cmd.key, &hash)) |stored| {
        try s.commit();
        const parsed = std.json.parseFromSlice(std.json.Value, a, stored, .{}) catch
            return errors.fail(.io_error, "stored result is unreadable", .{});
        return records.decode(domain.Checkpoint, a, parsed.value);
    }
    const item = try work.getWorkItem(s, a, cmd.binding, cmd.item);
    if (std.mem.eql(u8, item.lifecycle, "archived")) {
        return errors.fail(.invalid_transition, "work item {s} is archived", .{item.id});
    }
    var focus_id: []const u8 = undefined;
    {
        var stmt = try s.db.prepare("SELECT id FROM focus_sessions WHERE actor_id = ? AND work_item_id = ? AND ended_at IS NULL");
        defer stmt.finalize();
        try shared.bindParams(stmt, .{ cmd.binding.actor, item.id });
        if (!try stmt.step()) {
            return errors.fail(.focus_conflict, "actor {s} has no open focus on work item {s}", .{ cmd.binding.actor, item.id });
        }
        focus_id = try shared.dup(a, stmt.text(0));
    }
    var rev: i64 = 1;
    {
        var stmt = try s.db.prepare("SELECT COALESCE(MAX(revision), 0) + 1 FROM checkpoints WHERE work_item_id = ?");
        defer stmt.finalize();
        try shared.bindParams(stmt, .{item.id});
        if (try stmt.step()) rev = stmt.int(0);
    }
    var evidence_json = std.Io.Writer.Allocating.init(a);
    try writeStringArrayRaw(&evidence_json.writer, cmd.evidence);
    const date = try shared.idDate(a, now);
    const seq = try store.nextDailySeq(s.db, "checkpoints", try std.fmt.allocPrint(a, "CP-{s}-", .{date}));
    const id = try std.fmt.allocPrint(a, "CP-{s}-{d:0>3}", .{ date, @as(u32, @intCast(seq)) });
    {
        var ins = try s.db.prepare(
            "INSERT INTO checkpoints (id, scope_id, work_item_id, focus_id, result, evidence_json, uncertainties, next_action, revision, created_at) " ++
                "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
        );
        defer ins.finalize();
        try shared.bindParams(ins, .{ id, item.scope, item.id, focus_id, cmd.result, evidence_json.written(), if (cmd.uncertain.len == 0) null else cmd.uncertain, if (cmd.next_action.len == 0) null else cmd.next_action, rev, now_s });
        _ = try ins.step();
    }
    try history.insertLink(s, a, "focus_session", focus_id, "checkpoint", id, "produced", item.scope, now);
    const cp = domain.Checkpoint{
        .id = id,
        .scope = item.scope,
        .work_item_id = item.id,
        .result = cmd.result,
        .evidence_refs_json = if (cmd.evidence.len > 0) evidence_json.written() else null,
        .uncertainties = cmd.uncertain,
        .next_action = cmd.next_action,
        .created_at = now_s,
        .revision = rev,
    };
    try history.insertHistory(s, a, "checkpoint", id, "recorded", item.scope, cmd.binding.profile, rev, .{ .checkpoint = cp }, now);
    try history.writeIdem(s, a, "checkpoint", cmd.key, &hash, .{ .checkpoint = cp }, now);
    try s.commit();
    return cp;
}

fn writeStringArrayRaw(w: *std.Io.Writer, items: []const []const u8) !void {
    var arr = try jsonw.Arr.init(w);
    for (items) |s| try arr.str(s);
    try arr.end();
}

pub fn finishFocus(s: *Store, a: std.mem.Allocator, cmd: FocusFinishCmd, now: Timestamp) !domain.FocusSession {
    try shared.validateBinding(cmd.binding);
    try shared.requireKey(cmd.key);
    if (shared.trimmed(cmd.focus).len == 0) return errors.invalid("focus id is required", .{});
    var aw = std.Io.Writer.Allocating.init(a);
    try writeFocusFinishRequest(&aw.writer, cmd);
    const hash = store.sha256hex(aw.written());
    const now_s = try shared.fmtTs(a, now);

    try s.begin();
    errdefer s.rollback();
    if (try history.lookupIdemStmt(s, a, "focus_finish", cmd.key, &hash)) |stored| {
        try s.commit();
        const parsed = std.json.parseFromSlice(std.json.Value, a, stored, .{}) catch
            return errors.fail(.io_error, "stored result is unreadable", .{});
        return records.parseStored(domain.FocusSession, a, parsed.value);
    }
    var focus = domain.FocusSession{ .id = "", .profile = "", .actor = "", .work_item_id = "", .started_at = "" };
    var revision: i64 = 0;
    var ended = false;
    {
        var stmt = try s.db.prepare(
            "SELECT profile_id, actor_id, work_item_id, started_at, ended_at, outcome, revision FROM focus_sessions WHERE id = ?",
        );
        defer stmt.finalize();
        try shared.bindParams(stmt, .{cmd.focus});
        if (!try stmt.step()) return errors.fail(.not_found, "focus {s} does not exist", .{cmd.focus});
        focus.profile = try shared.dup(a, stmt.text(0));
        focus.actor = try shared.dup(a, stmt.text(1));
        focus.work_item_id = try shared.dup(a, stmt.text(2));
        focus.started_at = try shared.reformat(a, stmt.text(3), "focus_sessions.started_at");
        focus.ended_at = try shared.dupOpt(a, stmt.optText(4));
        focus.outcome = try shared.dupOpt(a, stmt.optText(5));
        revision = stmt.int(6);
        ended = !stmt.isNull(4);
    }
    focus.id = cmd.focus;
    if (!std.mem.eql(u8, focus.actor, cmd.binding.actor)) {
        return errors.fail(.scope_denied, "focus {s} belongs to another actor", .{cmd.focus});
    }
    const item = try work.getWorkItem(s, a, cmd.binding, focus.work_item_id);
    if (ended) return errors.fail(.invalid_transition, "focus {s} is already finished", .{cmd.focus});
    {
        var upd = try s.db.prepare("UPDATE focus_sessions SET ended_at = ?, outcome = ?, revision = ? WHERE id = ? AND ended_at IS NULL");
        defer upd.finalize();
        try shared.bindParams(upd, .{ now_s, if (cmd.outcome.len == 0) null else cmd.outcome, revision + 1, cmd.focus });
        _ = try upd.step();
        if (s.db.changes() != 1) return errors.fail(.invalid_transition, "focus {s} is already finished", .{cmd.focus});
    }
    focus.ended_at = now_s;
    focus.outcome = if (cmd.outcome.len == 0) null else cmd.outcome;
    try history.insertHistory(s, a, "focus_session", cmd.focus, "finished", item.scope, cmd.binding.profile, revision + 1, .{ .focus = focus }, now);
    try history.writeIdem(s, a, "focus_finish", cmd.key, &hash, .{ .focus = focus }, now);
    try s.commit();
    return focus;
}

pub fn getWorkItemWithCheckpoint(
    s: *Store,
    a: std.mem.Allocator,
    b: domain.Binding,
    id: []const u8,
) !struct { item: domain.WorkItem, checkpoint: ?domain.Checkpoint } {
    const item = try work.getWorkItem(s, a, b, id);
    // Same decoder as `prepare`/`focus start`: one row, one shape.
    return .{ .item = item, .checkpoint = try lastCheckpoint(s, a, item.id) };
}
