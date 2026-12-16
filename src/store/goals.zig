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

const goal_columns = "id, profile_id, kind, start_on, end_on, statement, status";

const GoalCmd = struct {
    binding: domain.Binding,
    key: []const u8,
    kind: []const u8,
    start_on: []const u8 = "",
    end_on: []const u8 = "",
    statement: []const u8,
};

fn writeGoalRequest(w: *std.Io.Writer, cmd: GoalCmd) !void {
    var o = try jsonw.Obj.init(w);
    try history.writeBinding(&o, cmd.binding);
    try o.str("Key", cmd.key);
    try o.str("Kind", cmd.kind);
    try o.str("StartOn", cmd.start_on);
    try o.str("EndOn", cmd.end_on);
    try o.str("Statement", cmd.statement);
    try o.end();
}

pub fn setGoal(s: *Store, a: std.mem.Allocator, cmd_in: GoalCmd, now: Timestamp) !domain.Goal {
    try shared.validateBinding(cmd_in.binding);
    try shared.requireKey(cmd_in.key);
    if (!std.mem.eql(u8, cmd_in.kind, "primary") and !std.mem.eql(u8, cmd_in.kind, "subgoal")) {
        return errors.invalid("goal kind must be primary or subgoal", .{});
    }
    if (shared.trimmed(cmd_in.statement).len == 0) return errors.invalid("goal statement is required", .{});
    var cmd = cmd_in;
    if (cmd.start_on.len == 0) {
        var dbuf: [10]u8 = undefined;
        cmd.start_on = try shared.dup(a, timeutil.localDate(now, &dbuf));
    }
    _ = timeutil.parseDate(cmd.start_on) catch return errors.invalid("start_on must be YYYY-MM-DD", .{});
    if (cmd.end_on.len > 0) {
        _ = timeutil.parseDate(cmd.end_on) catch return errors.invalid("end_on must be YYYY-MM-DD", .{});
    }
    var aw = std.Io.Writer.Allocating.init(a);
    try writeGoalRequest(&aw.writer, cmd);
    const hash = store.sha256hex(aw.written());
    const now_s = try shared.fmtTs(a, now);

    try s.begin();
    errdefer s.rollback();
    if (try history.lookupIdemStmt(s, a, "goal", cmd.key, &hash)) |stored| {
        try s.commit();
        const parsed = std.json.parseFromSlice(std.json.Value, a, stored, .{}) catch
            return errors.fail(.io_error, "stored result is unreadable", .{});
        return records.parseStored(domain.Goal, a, parsed.value);
    }
    {
        var stmt = try s.db.prepare("SELECT 1 FROM profiles WHERE id = ?");
        defer stmt.finalize();
        try shared.bindParams(stmt, .{cmd.binding.profile});
        if (!try stmt.step()) return errors.fail(.not_found, "profile {s} does not exist", .{cmd.binding.profile});
    }
    if (std.mem.eql(u8, cmd.kind, "primary")) {
        var stmt = try s.db.prepare(
            "SELECT id FROM goals WHERE profile_id = ? AND kind = 'primary' AND status = 'active' LIMIT 1",
        );
        defer stmt.finalize();
        try shared.bindParams(stmt, .{cmd.binding.profile});
        if (try stmt.step()) {
            return errors.fail(.conflict, "profile {s} already has active primary goal {s}", .{ cmd.binding.profile, stmt.text(0) });
        }
    }
    const date = try shared.idDate(a, now);
    const seq = try store.nextDailySeq(s.db, "goals", try std.fmt.allocPrint(a, "G-{s}-", .{date}));
    const id = try std.fmt.allocPrint(a, "G-{s}-{d:0>3}", .{ date, @as(u32, @intCast(seq)) });
    {
        var ins = try s.db.prepare(
            "INSERT INTO goals (id, profile_id, kind, start_on, end_on, statement, status, created_at, updated_at) " ++
                "VALUES (?, ?, ?, ?, ?, ?, 'active', ?, ?)",
        );
        defer ins.finalize();
        try shared.bindParams(ins, .{ id, cmd.binding.profile, cmd.kind, cmd.start_on, if (cmd.end_on.len == 0) null else cmd.end_on, cmd.statement, now_s, now_s });
        _ = try ins.step();
    }
    const goal = domain.Goal{
        .id = id,
        .profile_id = cmd.binding.profile,
        .kind = cmd.kind,
        .start_on = cmd.start_on,
        .end_on = if (cmd.end_on.len == 0) null else cmd.end_on,
        .statement = cmd.statement,
        .status = "active",
    };
    try history.insertHistory(s, a, "goal", id, "created", "", cmd.binding.profile, 1, .{ .goal = goal }, now);
    try history.writeIdem(s, a, "goal", cmd.key, &hash, .{ .goal = goal }, now);
    try s.commit();
    return goal;
}

pub fn activeGoal(s: *Store, a: std.mem.Allocator, b: domain.Binding) !?domain.Goal {
    try shared.validateBinding(b);
    var stmt = try s.db.prepare(
        "SELECT " ++ goal_columns ++ " FROM goals WHERE profile_id = ? AND kind = 'primary' AND status = 'active' LIMIT 1",
    );
    defer stmt.finalize();
    try shared.bindParams(stmt, .{b.profile});
    if (!try stmt.step()) return null;
    return try records.scan(domain.Goal, a, stmt);
}

pub fn activeSubgoals(s: *Store, a: std.mem.Allocator, profile: []const u8) ![]const domain.Goal {
    var stmt = try s.db.prepare(
        "SELECT " ++ goal_columns ++ " FROM goals WHERE profile_id = ? AND kind = 'subgoal' AND status = 'active' " ++
            "ORDER BY start_on ASC, id ASC",
    );
    defer stmt.finalize();
    try shared.bindParams(stmt, .{profile});
    var goals: std.ArrayList(domain.Goal) = .empty;
    while (try stmt.step()) try goals.append(a, try records.scan(domain.Goal, a, stmt));
    return goals.items;
}

pub fn setGoalStatus(s: *Store, a: std.mem.Allocator, b: domain.Binding, status: []const u8, now: Timestamp) !domain.Goal {
    try shared.validateBinding(b);
    if (!std.mem.eql(u8, status, "completed") and !std.mem.eql(u8, status, "cancelled")) {
        return errors.invalid("goal status must be completed or cancelled, got \"{s}\"", .{status});
    }
    const verb: []const u8 = if (std.mem.eql(u8, status, "completed")) "complete" else "cancel";
    const goal = (try activeGoal(s, a, b)) orelse
        return errors.fail(.not_found, "profile {s} has no primary goal to {s}", .{ b.profile, verb });
    const now_s = try shared.fmtTs(a, now);
    try s.begin();
    errdefer s.rollback();
    {
        var upd = try s.db.prepare("UPDATE goals SET status = ?, updated_at = ? WHERE id = ? AND status = 'active'");
        defer upd.finalize();
        try shared.bindParams(upd, .{ status, now_s, goal.id });
        _ = try upd.step();
        if (s.db.changes() != 1) return errors.fail(.conflict, "goal {s} changed concurrently", .{goal.id});
    }
    var out = goal;
    out.status = status;
    try history.insertHistory(s, a, "goal", goal.id, status, "", b.profile, 2, .{ .goal = out }, now);
    try s.commit();
    return out;
}
