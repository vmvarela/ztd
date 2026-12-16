const std = @import("std");
const sqlite = @import("../sqlite.zig");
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
const routines = @import("routines.zig");

const ReviewCmd = struct {
    binding: domain.Binding,
    key: []const u8,
    kind: []const u8,
    period: []const u8,
    outcomes: []const u8,
    coverage: []const u8,
    complete: bool = true,
};

fn writeReviewRequest(w: *std.Io.Writer, cmd: ReviewCmd, derive: bool, calendar_assert: []const u8) !void {
    var o = try jsonw.Obj.init(w);
    try history.writeBinding(&o, cmd.binding);
    try o.str("Key", cmd.key);
    if (derive) try o.boolean("Derive", true);
    if (calendar_assert.len > 0) try o.str("CalendarAssert", calendar_assert);
    try o.str("Kind", cmd.kind);
    try o.str("Period", cmd.period);
    try o.str("Outcomes", cmd.outcomes);
    try o.str("Coverage", cmd.coverage);
    try o.boolean("Complete", cmd.complete);
    try o.end();
}

fn reviewFromValue(a: std.mem.Allocator, v: std.json.Value) !domain.Review {
    return records.entityFromValue(domain.Review, &domain.review_specs, a, v);
}

pub fn recordReview(s: *Store, a: std.mem.Allocator, cmd: ReviewCmd, derive: bool, calendar_assert: []const u8, now: Timestamp) !domain.Review {
    try shared.validateBinding(cmd.binding);
    try shared.requireKey(cmd.key);
    const kind_ok = std.mem.eql(u8, cmd.kind, "daily") or std.mem.eql(u8, cmd.kind, "weekly") or
        std.mem.eql(u8, cmd.kind, "monthly") or std.mem.eql(u8, cmd.kind, "yearly");
    if (!kind_ok) return errors.invalid("unknown review kind \"{s}\"", .{cmd.kind});
    if (cmd.period.len == 0) return errors.invalid("period is required", .{});
    // Validate the label once, so --derive cannot be the only thing that cares.
    _ = try periodRange(a, cmd.kind, cmd.period);
    if (cmd.outcomes.len == 0) return errors.invalid("outcomes are required", .{});
    if (cmd.coverage.len == 0) return errors.invalid("coverage is required", .{});
    var aw = std.Io.Writer.Allocating.init(a);
    try writeReviewRequest(&aw.writer, cmd, derive, calendar_assert);
    const hash = store.sha256hex(aw.written());
    const now_s = try shared.fmtTs(a, now);

    try s.begin();
    errdefer s.rollback();
    if (try history.lookupIdemStmt(s, a, "review", cmd.key, &hash)) |stored| {
        try s.commit();
        const parsed = std.json.parseFromSlice(std.json.Value, a, stored, .{}) catch
            return errors.fail(.io_error, "stored result is unreadable", .{});
        return reviewFromValue(a, parsed.value);
    }
    const owned = registry.profileScopes(s, a, cmd.binding.profile) catch |e| {
        if (errors.getFamily() == .not_found) return errors.fail(.not_found, "profile {s} does not exist", .{cmd.binding.profile});
        return e;
    };
    for (cmd.binding.scopes) |sc| {
        var found = false;
        for (owned) |o| if (std.mem.eql(u8, o, sc)) {
            found = true;
        };
        if (!found) return errors.fail(.scope_denied, "scope {s} is not part of profile {s}", .{ sc, cmd.binding.profile });
    }
    const state: []const u8 = if (cmd.complete) "complete" else "partial";
    // Derived metrics are computed, never claimed: SQL over the period's plans,
    // work items, captures, focus sessions and routines.
    const metrics_json: []const u8 = if (derive) try computeMetrics(s, a, cmd.binding, cmd.kind, cmd.period) else "{}";
    var existing_id: ?[]const u8 = null;
    var rev: i64 = 1;
    var created_at: []const u8 = now_s;
    {
        var stmt = try s.db.prepare(
            "SELECT id, revision, created_at FROM reviews WHERE profile_id = ? AND kind = ? AND period = ?",
        );
        defer stmt.finalize();
        try shared.bindParams(stmt, .{ cmd.binding.profile, cmd.kind, cmd.period });
        if (try stmt.step()) {
            existing_id = try shared.dup(a, stmt.text(0));
            rev = stmt.int(1) + 1;
            created_at = try shared.reformat(a, stmt.text(2), "reviews.created_at");
        }
    }
    const id = existing_id orelse blk: {
        const date = try shared.idDate(a, now);
        const seq = try store.nextDailySeq(s.db, "reviews", try std.fmt.allocPrint(a, "R-{s}-", .{date}));
        break :blk try std.fmt.allocPrint(a, "R-{s}-{d:0>3}", .{ date, @as(u32, @intCast(seq)) });
    };
    if (existing_id != null) {
        var upd = try s.db.prepare(
            "UPDATE reviews SET outcomes = ?, coverage = ?, completion_state = ?, revision = ?, metrics_json = ? WHERE id = ?",
        );
        defer upd.finalize();
        try shared.bindParams(upd, .{ cmd.outcomes, cmd.coverage, state, rev, metrics_json, id });
        _ = try upd.step();
    } else {
        var ins = try s.db.prepare(
            "INSERT INTO reviews (id, profile_id, kind, period, outcomes, coverage, completion_state, created_at, revision, metrics_json) " ++
                "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
        );
        defer ins.finalize();
        try shared.bindParams(ins, .{ id, cmd.binding.profile, cmd.kind, cmd.period, cmd.outcomes, cmd.coverage, state, now_s, rev, metrics_json });
        _ = try ins.step();
    }
    const review = domain.Review{
        .id = id,
        .profile = cmd.binding.profile,
        .kind = cmd.kind,
        .period = cmd.period,
        .outcomes = cmd.outcomes,
        .coverage = cmd.coverage,
        .completion_state = state,
        .created_at = created_at,
        .metrics_json = metrics_json,
    };
    if (derive) try linkMeasured(s, a, cmd.binding, cmd.kind, cmd.period, id, now);
    if (calendar_assert.len > 0 and std.mem.eql(u8, cmd.kind, "daily")) {
        try recordCalendarAssertion(s, a, cmd.binding, cmd.period, calendar_assert, now);
    }
    try history.insertHistory(s, a, "review", id, "recorded", "", cmd.binding.profile, rev, .{ .review = review }, now);
    try history.writeIdem(s, a, "review", cmd.key, &hash, .{ .review = review }, now);
    try s.commit();
    return review;
}

pub fn periodValidFor(kind: []const u8, period: []const u8) bool {
    if (std.mem.eql(u8, kind, "daily")) {
        _ = timeutil.parseDate(period) catch return false;
        return true;
    }
    if (std.mem.eql(u8, kind, "weekly")) return validWeekPeriod(period);
    if (std.mem.eql(u8, kind, "monthly")) {
        if (period.len != 7 or period[4] != '-') return false;
        for (period[0..4]) |ch| if (!std.ascii.isDigit(ch)) return false;
        for (period[5..7]) |ch| if (!std.ascii.isDigit(ch)) return false;
        const month = std.fmt.parseInt(u8, period[5..7], 10) catch return false;
        return month >= 1 and month <= 12;
    }
    if (std.mem.eql(u8, kind, "yearly")) {
        if (period.len != 4) return false;
        for (period) |ch| if (!std.ascii.isDigit(ch)) return false;
        return true;
    }
    return false;
}

const PeriodRange = struct {
    start: Timestamp,
    end: Timestamp,
    start_date: []const u8,
    end_date: []const u8,
};

/// ISO weeks in a year: 28 December always falls in the last one.
fn isoWeeks(year: i32) u8 {
    return timeutil.isoWeek(timeutil.daysFromCivil(year, 12, 28) * 86400).week;
}

/// A weekly period must be a real ISO week of that year: W53 exists only when
/// the year has 53 weeks, and 2025-W53 would otherwise alias 2026-W01.
pub fn validWeekPeriod(period: []const u8) bool {
    if (period.len != 8 or period[4] != '-' or period[5] != 'W') return false;
    // Digits only: parseInt would otherwise accept "2026-W+1" as week 1.
    for (period[0..4]) |ch| if (!std.ascii.isDigit(ch)) return false;
    for (period[6..8]) |ch| if (!std.ascii.isDigit(ch)) return false;
    const year = std.fmt.parseInt(i32, period[0..4], 10) catch return false;
    const week = std.fmt.parseInt(u8, period[6..8], 10) catch return false;
    if (week < 1 or week > isoWeeks(year)) return false;
    return true;
}

fn periodRange(a: std.mem.Allocator, kind: []const u8, period: []const u8) !PeriodRange {
    // The writer and `check` share one rule, so a stored period can never be
    // one that `check` (and therefore `restore`) would later reject.
    if (!periodValidFor(kind, period)) {
        if (std.mem.eql(u8, kind, "daily")) return errors.invalid("period must be YYYY-MM-DD for daily reviews", .{});
        if (std.mem.eql(u8, kind, "weekly")) return errors.invalid("period must be YYYY-Www for weekly reviews", .{});
        if (std.mem.eql(u8, kind, "monthly")) return errors.invalid("period must be YYYY-MM for monthly reviews", .{});
        if (std.mem.eql(u8, kind, "yearly")) return errors.invalid("period must be YYYY for yearly reviews", .{});
        return errors.invalid("unknown review kind \"{s}\"", .{kind});
    }
    var start_days: i64 = 0;
    var end_days: i64 = 0;
    if (std.mem.eql(u8, kind, "daily")) {
        const ts = timeutil.parseDate(period) catch
            return errors.invalid("period must be YYYY-MM-DD for daily reviews", .{});
        start_days = @divFloor(ts, 86400);
        end_days = start_days + 1;
    } else if (std.mem.eql(u8, kind, "weekly")) {
        if (period.len != 8 or period[4] != '-' or period[5] != 'W') {
            return errors.invalid("period must be YYYY-Www for weekly reviews", .{});
        }
        const year = std.fmt.parseInt(i32, period[0..4], 10) catch
            return errors.invalid("period must be YYYY-Www for weekly reviews", .{});
        if (!validWeekPeriod(period)) return errors.invalid("period must be YYYY-Www for weekly reviews", .{});
        const week = std.fmt.parseInt(i64, period[6..8], 10) catch
            return errors.invalid("period must be YYYY-Www for weekly reviews", .{});
        // ISO week 1 is the week holding January 4th.
        const jan4 = timeutil.daysFromCivil(year, 1, 4);
        const monday_offset = @mod(jan4 + 3, 7);
        start_days = jan4 - monday_offset + (week - 1) * 7;
        end_days = start_days + 7;
    } else if (std.mem.eql(u8, kind, "monthly")) {
        if (period.len != 7 or period[4] != '-') return errors.invalid("period must be YYYY-MM for monthly reviews", .{});
        const year = std.fmt.parseInt(i32, period[0..4], 10) catch
            return errors.invalid("period must be YYYY-MM for monthly reviews", .{});
        const month = std.fmt.parseInt(u8, period[5..7], 10) catch
            return errors.invalid("period must be YYYY-MM for monthly reviews", .{});
        if (month < 1 or month > 12) return errors.invalid("period must be YYYY-MM for monthly reviews", .{});
        start_days = timeutil.daysFromCivil(year, month, 1);
        end_days = if (month == 12)
            timeutil.daysFromCivil(year + 1, 1, 1)
        else
            timeutil.daysFromCivil(year, month + 1, 1);
    } else if (std.mem.eql(u8, kind, "yearly")) {
        const year = std.fmt.parseInt(i32, std.mem.trim(u8, period, " \t\n\r"), 10) catch
            return errors.invalid("period must be YYYY for yearly reviews", .{});
        start_days = timeutil.daysFromCivil(year, 1, 1);
        end_days = timeutil.daysFromCivil(year + 1, 1, 1);
    } else {
        return errors.invalid("unknown review kind \"{s}\"", .{kind});
    }
    const start: Timestamp = start_days * 86400;
    const end: Timestamp = end_days * 86400;
    return .{
        .start = start,
        .end = end,
        .start_date = try dateOf(a, start),
        .end_date = try dateOf(a, end - 86400),
    };
}

fn dateOf(a: std.mem.Allocator, ts: Timestamp) ![]const u8 {
    var buf: [10]u8 = undefined;
    return shared.dup(a, timeutil.date(ts, &buf));
}

fn sumInt(stmt: sqlite.Statement, col: c_int) i64 {
    return if (stmt.isNull(col)) 0 else stmt.int(col);
}

/// Computes `metrics_json` from the period's plans, work items, captures,
/// focus sessions and routines. Keys are written alphabetically so the stored
/// block has one stable shape.
fn computeMetrics(s: *Store, a: std.mem.Allocator, b: domain.Binding, kind: []const u8, period: []const u8) ![]const u8 {
    const range = try periodRange(a, kind, period);

    var plan_items: i64 = 0;
    var mit_planned: i64 = 0;
    var completed_items: i64 = 0;
    var mit_completed: i64 = 0;
    {
        var q = try s.db.prepare(
            "SELECT COUNT(*), " ++
                "COALESCE(SUM(CASE WHEN pi.role = 'mit' THEN 1 ELSE 0 END), 0), " ++
                "COALESCE(SUM(CASE WHEN w.lifecycle = 'archived' AND w.closure_kind = 'completed' THEN 1 ELSE 0 END), 0), " ++
                "COALESCE(SUM(CASE WHEN pi.role = 'mit' AND w.lifecycle = 'archived' AND w.closure_kind = 'completed' THEN 1 ELSE 0 END), 0) " ++
                "FROM plan_items pi JOIN plans p ON p.id = pi.plan_id " ++
                "JOIN work_items w ON w.id = pi.work_item_id " ++
                "WHERE p.profile_id = ? AND p.kind = 'daily' AND p.period >= ? AND p.period <= ?",
        );
        defer q.finalize();
        try shared.bindParams(q, .{ b.profile, range.start_date, range.end_date });
        if (try q.step()) {
            plan_items = sumInt(q, 0);
            mit_planned = sumInt(q, 1);
            completed_items = sumInt(q, 2);
            mit_completed = sumInt(q, 3);
        }
    }

    var captures_received: i64 = 0;
    var captures_processed: i64 = 0;
    {
        const scope_sql = try shared.scopeFilter(a, b.scopes.len);
        var sql_buf = std.Io.Writer.Allocating.init(a);
        try sql_buf.writer.print(
            "SELECT COUNT(*), COALESCE(SUM(CASE WHEN processing_state IN ('processed','discarded') THEN 1 ELSE 0 END), 0) " ++
                "FROM captures WHERE scope_id IN ({s}) AND captured_at >= ? AND captured_at < ?",
            .{scope_sql},
        );
        var q = try s.db.prepare(sql_buf.written());
        defer q.finalize();
        const idx = try shared.scopeArgs(q, 1, b);
        try q.bindText(idx, try shared.fmtTs(a, range.start));
        try q.bindText(idx + 1, try shared.fmtTs(a, range.end));
        if (try q.step()) {
            captures_received = sumInt(q, 0);
            captures_processed = sumInt(q, 1);
        }
    }

    var focus_sessions: i64 = 0;
    var focus_minutes: i64 = 0;
    {
        var q = try s.db.prepare(
            "SELECT started_at, ended_at FROM focus_sessions WHERE profile_id = ? AND started_at >= ? AND started_at < ?",
        );
        defer q.finalize();
        try shared.bindParams(q, .{ b.profile, try shared.fmtTs(a, range.start), try shared.fmtTs(a, range.end) });
        while (try q.step()) {
            focus_sessions += 1;
            if (q.optText(1)) |ended| {
                const started_ts = timeutil.parseTime(q.text(0)) catch continue;
                const ended_ts = timeutil.parseTime(ended) catch continue;
                if (ended_ts > started_ts) focus_minutes += @divFloor(ended_ts - started_ts, 60);
            }
        }
    }

    var overdue_routines: i64 = 0;
    {
        const scope_sql = try shared.scopeFilter(a, b.scopes.len);
        var sql_buf = std.Io.Writer.Allocating.init(a);
        try sql_buf.writer.print(
            "SELECT cadence, last_completed_at FROM routines WHERE active = 1 AND scope_id IN ({s})",
            .{scope_sql},
        );
        var q = try s.db.prepare(sql_buf.written());
        defer q.finalize();
        _ = try shared.scopeArgs(q, 1, b);
        while (try q.step()) {
            const last: ?Timestamp = if (q.optText(1)) |text| timeutil.parseTime(text) catch null else null;
            if (try routines.routineDue(q.text(0), last, range.end - 86400)) overdue_routines += 1;
        }
    }

    var aw = std.Io.Writer.Allocating.init(a);
    var o = try jsonw.Obj.init(&aw.writer);
    try o.int("captures_processed", captures_processed);
    try o.int("captures_received", captures_received);
    try o.int("completed_items", completed_items);
    try o.int("focus_minutes", focus_minutes);
    try o.int("focus_sessions", focus_sessions);
    try o.int("mit_completed", mit_completed);
    try o.int("mit_planned", mit_planned);
    try o.int("overdue_routines", overdue_routines);
    try o.int("plan_items", plan_items);
    try o.end();
    return aw.written();
}

fn linkMeasured(s: *Store, a: std.mem.Allocator, b: domain.Binding, kind: []const u8, period: []const u8, review_id: []const u8, now: Timestamp) !void {
    const scope = b.scopes[0];
    {
        var q = try s.db.prepare("SELECT id FROM goals WHERE profile_id = ? AND kind = 'primary' AND status = 'active' LIMIT 1");
        defer q.finalize();
        try shared.bindParams(q, .{b.profile});
        if (try q.step()) try history.insertLink(s, a, "review", review_id, "goal", q.text(0), "measured", scope, now);
    }
    const range = try periodRange(a, kind, period);
    var q = try s.db.prepare(
        "SELECT DISTINCT w.project_id FROM plan_items pi JOIN plans p ON p.id = pi.plan_id " ++
            "JOIN work_items w ON w.id = pi.work_item_id " ++
            "WHERE p.profile_id = ? AND p.kind = 'daily' AND p.period >= ? AND p.period <= ? AND w.project_id IS NOT NULL",
    );
    defer q.finalize();
    try shared.bindParams(q, .{ b.profile, range.start_date, range.end_date });
    while (try q.step()) {
        try history.insertLink(s, a, "review", review_id, "project", q.text(0), "measured", scope, now);
    }
}

fn recordCalendarAssertion(s: *Store, a: std.mem.Allocator, b: domain.Binding, local_date: []const u8, statement: []const u8, now: Timestamp) !void {
    if (timeutil.parseDate(local_date)) |_| {} else |_| {
        return errors.invalid("calendar assertion requires a daily review period", .{});
    }
    const id = try std.fmt.allocPrint(a, "cra:{s}:{s}:{s}", .{ b.profile, b.actor, local_date });
    var q = try s.db.prepare(
        "INSERT INTO calendar_review_assertions (id, profile_id, actor_id, local_date, statement, created_at) " ++
            "VALUES (?, ?, ?, ?, ?, ?) " ++
            "ON CONFLICT(profile_id, actor_id, local_date) DO UPDATE SET statement = excluded.statement",
    );
    defer q.finalize();
    try shared.bindParams(q, .{ id, b.profile, b.actor, local_date, statement, try shared.fmtTs(a, now) });
    _ = try q.step();
}

const ReviewMetrics = struct {
    id: []const u8,
    kind: []const u8,
    period: []const u8,
    metrics_json: []const u8,
    outcomes: []const u8,
    coverage: []const u8,
};

pub fn reviewShow(s: *Store, a: std.mem.Allocator, b: domain.Binding, kind: []const u8, period: []const u8) !ReviewMetrics {
    try shared.validateBinding(b);
    const kind_ok = std.mem.eql(u8, kind, "daily") or std.mem.eql(u8, kind, "weekly") or
        std.mem.eql(u8, kind, "monthly") or std.mem.eql(u8, kind, "yearly");
    if (!kind_ok) return errors.invalid("unknown review kind \"{s}\"", .{kind});
    if (period.len == 0) return errors.invalid("period is required", .{});
    var q = try s.db.prepare(
        "SELECT id, metrics_json, outcomes, coverage FROM reviews WHERE profile_id = ? AND kind = ? AND period = ?",
    );
    defer q.finalize();
    try shared.bindParams(q, .{ b.profile, kind, period });
    if (!try q.step()) return errors.fail(.not_found, "review {s} {s} not found", .{ kind, period });
    return .{
        .id = try shared.dup(a, q.text(0)),
        .kind = kind,
        .period = period,
        .metrics_json = try shared.dup(a, q.text(1)),
        .outcomes = try shared.dup(a, q.text(2)),
        .coverage = try shared.dup(a, q.text(3)),
    };
}
