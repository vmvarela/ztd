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
const goals = @import("goals.zig");
const focus = @import("focus.zig");
const work = @import("work.zig");
const reviews = @import("reviews.zig");
const sources = @import("sources.zig");
const trace = @import("trace.zig");

const plan_columns = "id, profile_id, kind, period, status, revision, created_at, updated_at";

const CommitPlanCmd = struct {
    binding: domain.Binding,
    key: []const u8,
    kind: []const u8,
    period: []const u8,
    expected: i64 = 0,
    items: []const domain.PlanItem = &.{},
    override_id: []const u8 = "",
};

fn writeCommitPlanRequest(w: *std.Io.Writer, cmd: CommitPlanCmd, decision: []const u8) !void {
    var o = try jsonw.Obj.init(w);
    try history.writeBinding(&o, cmd.binding);
    try o.str("Key", cmd.key);
    if (decision.len > 0) try o.str("Decision", decision);
    try o.str("Kind", cmd.kind);
    try o.str("Period", cmd.period);
    try o.int("Expected", cmd.expected);
    var arr = try o.arr("Items");
    for (cmd.items) |it| {
        var inner = try arr.obj();
        try inner.str("work_item_id", it.work_item_id);
        try inner.str("role", it.role);
        try inner.int("position", it.position);
        try inner.end();
    }
    try arr.end();
    try o.str("OverrideID", cmd.override_id);
    try o.end();
}

fn loadPlan(s: *Store, a: std.mem.Allocator, profile: []const u8, kind: []const u8, period: []const u8) !?domain.Plan {
    var stmt = try s.db.prepare(
        "SELECT " ++ plan_columns ++ " FROM plans WHERE profile_id = ? AND kind = ? AND period = ?",
    );
    defer stmt.finalize();
    try shared.bindParams(stmt, .{ profile, kind, period });
    if (!try stmt.step()) return null;
    var plan = try records.scan(domain.Plan, a, stmt);
    var items = std.ArrayList(domain.PlanItem).empty;
    var q = try s.db.prepare(
        "SELECT work_item_id, role, position FROM plan_items WHERE plan_id = ? ORDER BY position ASC",
    );
    defer q.finalize();
    try shared.bindParams(q, .{plan.id});
    while (try q.step()) {
        try items.append(a, .{
            .work_item_id = try shared.dup(a, q.text(0)),
            .role = try shared.dup(a, q.text(1)),
            .position = q.int(2),
        });
    }
    plan.items = items.items;
    return plan;
}

fn visiblePlanItems(s: *Store, a: std.mem.Allocator, b: domain.Binding, items: []const domain.PlanItem) ![]const domain.PlanItem {
    var visible = std.ArrayList(domain.PlanItem).empty;
    for (items) |item| {
        if (try trace.entityVisible(s, b, "work_item", item.work_item_id)) try visible.append(a, item);
    }
    return visible.items;
}

fn lifecycleItems(s: *Store, a: std.mem.Allocator, b: domain.Binding, lifecycle: []const u8) ![]const domain.WorkItem {
    const clause = try shared.scopeFilter(a, b.scopes.len);
    const sql = try std.fmt.allocPrint(a, "SELECT " ++ work.work_item_columns ++ " FROM work_items WHERE lifecycle = ? AND scope_id IN ({s}) " ++
        "ORDER BY updated_at DESC, id ASC LIMIT 10", .{clause});
    var stmt = try s.db.prepare(sql);
    defer stmt.finalize();
    try stmt.bindText(1, lifecycle);
    _ = try shared.scopeArgs(stmt, 2, b);
    var items: std.ArrayList(domain.WorkItem) = .empty;
    while (try stmt.step()) try items.append(a, try records.scan(domain.WorkItem, a, stmt));
    return items.items;
}

fn requireVisiblePlanItems(s: *Store, b: domain.Binding, items: []const domain.PlanItem) !void {
    for (items) |item| {
        if (!try trace.entityVisible(s, b, "work_item", item.work_item_id)) {
            return errors.fail(.scope_denied, "plan contains items outside this binding", .{});
        }
    }
}

pub fn prepare(s: *Store, a: std.mem.Allocator, b: domain.Binding, date_in: []const u8, now: Timestamp, full: bool) !domain.PlanBrief {
    try shared.validateBinding(b);
    var date = date_in;
    if (date.len == 0) {
        var dbuf: [10]u8 = undefined;
        date = try shared.dup(a, timeutil.localDate(now, &dbuf));
    }
    _ = timeutil.parseDate(date) catch return errors.invalid("date must be YYYY-MM-DD", .{});
    {
        var stmt = try s.db.prepare("SELECT 1 FROM profiles WHERE id = ?");
        defer stmt.finalize();
        try shared.bindParams(stmt, .{b.profile});
        if (!try stmt.step()) return errors.fail(.not_found, "profile {s} not found", .{b.profile});
    }
    var brief = domain.PlanBrief{
        .profile = b.profile,
        .date = date,
        .active_focus = try focus.activeFocus(s, a, b),
        .goal = try goals.activeGoal(s, a, b),
    };
    if (full) {
        brief.subgoals = try goals.activeSubgoals(s, a, b.profile);
        var week_buf: [8]u8 = undefined;
        const week = timeutil.fmtIsoWeek(try timeutil.parseDate(date), &week_buf);
        if (try loadPlan(s, a, b.profile, "weekly", week)) |p| {
            const visible = try visiblePlanItems(s, a, b, p.items);
            var rocks = std.ArrayList(domain.WorkItem).empty;
            for (visible) |it| {
                if (!std.mem.eql(u8, it.role, "big_rock")) continue;
                const item = work.getWorkItem(s, a, b, it.work_item_id) catch |e| {
                    if (errors.getFamily() == .not_found) continue;
                    return e;
                };
                try rocks.append(a, item);
            }
            var scoped = p;
            scoped.items = visible;
            brief.weekly_plan = scoped;
            brief.weekly_items = rocks.items;
        }
    }
    const registered = try sources.listSources(s, a, b);
    if (registered.len > 0) brief.sources = registered;
    if (try loadPlan(s, a, b.profile, "daily", date)) |p| {
        var scoped = p;
        scoped.items = try visiblePlanItems(s, a, b, p.items);
        brief.plan = scoped;
        var mits = std.ArrayList(domain.WorkItem).empty;
        var cps = std.ArrayList(domain.Checkpoint).empty;
        for (scoped.items) |it| {
            if (!std.mem.eql(u8, it.role, "mit")) continue;
            const item = work.getWorkItem(s, a, b, it.work_item_id) catch |e| {
                if (errors.getFamily() == .not_found) continue;
                return e;
            };
            try mits.append(a, item);
            if (try focus.lastCheckpoint(s, a, item.id)) |cp| try cps.append(a, cp);
        }
        brief.mits = mits.items;
        if (cps.items.len > 0) brief.checkpoints = cps.items;
    }
    brief.next = try lifecycleItems(s, a, b, "next");
    brief.waiting = try lifecycleItems(s, a, b, "waiting");
    return brief;
}

/// Byte cap for the `prepare --packet` decision packet (spec §3).
const packet_cap = 1536;

fn countInScopes(s: *Store, a: std.mem.Allocator, b: domain.Binding, table: []const u8, predicate: []const u8) !i64 {
    const clause = try shared.scopeFilter(a, b.scopes.len);
    const sql = try std.fmt.allocPrint(a, "SELECT count(*) FROM {s} WHERE {s} AND scope_id IN ({s})", .{ table, predicate, clause });
    var stmt = try s.db.prepare(sql);
    defer stmt.finalize();
    _ = try shared.scopeArgs(stmt, 1, b);
    if (!try stmt.step()) return 0;
    return stmt.int(0);
}

/// The compact decision packet: what to do now, with IDs only. Same candidates
/// as `prepare` (MITs first, then next), but at most three, titles clipped, no
/// bodies, and trimmed again if the bytes exceed the cap.
pub fn preparePacket(s: *Store, a: std.mem.Allocator, b: domain.Binding, date_in: []const u8, now: Timestamp) ![]const u8 {
    const brief = try prepare(s, a, b, date_in, now, false);
    var candidates: [3]*const domain.WorkItem = undefined;
    var total = brief.mits.len;
    for (brief.mits[0..@min(total, candidates.len)], 0..) |*item, i| candidates[i] = item;
    for (brief.next) |*item| {
        if (brief.isMit(item.id)) continue;
        if (total < candidates.len) candidates[total] = item;
        total += 1;
    }
    const pending = try countInScopes(s, a, b, "captures", "processing_state = 'pending'");
    const waiting = try countInScopes(s, a, b, "work_items", "lifecycle = 'waiting'");

    const shown = @min(total, candidates.len);
    var text_limit: usize = 120;
    while (true) {
        var truncated = shown < total;
        var aw = std.Io.Writer.Allocating.init(a);
        var o = try jsonw.Obj.init(&aw.writer);
        try o.str("profile", brief.profile);
        try o.str("date", brief.date);
        if (brief.active_focus) |active| {
            var summary = active;
            if (active.next_action.len > text_limit) truncated = true;
            summary.next_action = errors.utf8Prefix(active.next_action, text_limit);
            try o.raw("active_focus", try jsonw.encodeObject(a, summary));
        }
        if (brief.goal) |g| {
            var go = try o.obj("goal");
            try go.str("id", g.id);
            if (g.statement.len > text_limit) truncated = true;
            try go.str("statement", errors.utf8Prefix(g.statement, text_limit));
            try go.optStr("end_on", g.end_on);
            try go.end();
        }
        var arr = try o.arr("candidates");
        for (candidates[0..shown], 0..) |item, i| {
            var co = try arr.obj();
            try co.str("id", item.id);
            try co.str("role", if (i < brief.mits.len) "mit" else "next");
            if (item.title.len > text_limit) truncated = true;
            try co.str("title", errors.utf8Prefix(item.title, text_limit));
            try co.end();
        }
        try arr.end();
        try o.int("pending_captures", pending);
        try o.int("waiting", waiting);
        if (truncated) {
            try o.boolean("truncated", true);
            try o.int("omitted", @intCast(total - shown));
        }
        try o.end();
        if (aw.written().len <= packet_cap) return aw.written();
        if (text_limit == 0) return errors.invalid("prepare packet identifiers exceed byte limit", .{});
        text_limit /= 2;
    }
}

fn overrideApplies(s: *Store, actor: []const u8, period: []const u8, override_id: []const u8) !bool {
    const sql = if (override_id.len > 0)
        "SELECT 1 FROM daily_limit_overrides WHERE rule = 'mit' AND actor_id = ? AND local_date = ? AND id = ?"
    else
        "SELECT 1 FROM daily_limit_overrides WHERE rule = 'mit' AND actor_id = ? AND local_date = ?";
    var stmt = try s.db.prepare(sql);
    defer stmt.finalize();
    try stmt.bindText(1, actor);
    try stmt.bindText(2, period);
    if (override_id.len > 0) try stmt.bindText(3, override_id);
    return try stmt.step();
}

pub fn commitPlan(s: *Store, a: std.mem.Allocator, cmd: CommitPlanCmd, decision: []const u8, now: Timestamp) !domain.Plan {
    try shared.validateBinding(cmd.binding);
    try shared.requireKey(cmd.key);
    if (!std.mem.eql(u8, cmd.kind, "daily") and !std.mem.eql(u8, cmd.kind, "weekly")) {
        return errors.invalid("plan kind must be daily or weekly", .{});
    }
    if (cmd.period.len == 0) return errors.invalid("period is required", .{});
    // A plan nothing can look up is worse than a rejection.
    if (std.mem.eql(u8, cmd.kind, "daily")) {
        _ = timeutil.parseDate(cmd.period) catch
            return errors.invalid("period must be a real YYYY-MM-DD date, got \"{s}\"", .{cmd.period});
    } else {
        if (!reviews.validWeekPeriod(cmd.period)) {
            return errors.invalid("period must be a real YYYY-Www week, got \"{s}\"", .{cmd.period});
        }
    }
    var aw = std.Io.Writer.Allocating.init(a);
    try writeCommitPlanRequest(&aw.writer, cmd, decision);
    const hash = store.sha256hex(aw.written());
    const now_s = try shared.fmtTs(a, now);

    try s.begin();
    errdefer s.rollback();
    if (decision.len > 0) try trace.requireDecision(s, decision, cmd.binding.scopes[0]);

    const owned = registry.profileScopes(s, a, cmd.binding.profile) catch |e| {
        if (errors.getFamily() == .not_found) return errors.fail(.not_found, "profile {s} not found", .{cmd.binding.profile});
        return e;
    };
    for (cmd.binding.scopes) |sc| {
        var found = false;
        for (owned) |o| if (std.mem.eql(u8, o, sc)) {
            found = true;
        };
        if (!found) return errors.fail(.scope_denied, "scope {s} is not part of profile {s}", .{ sc, cmd.binding.profile });
    }
    if (try history.lookupIdemStmt(s, a, "commit_plan", cmd.key, &hash)) |stored| {
        const parsed = std.json.parseFromSlice(std.json.Value, a, stored, .{}) catch
            return errors.fail(.io_error, "stored result is unreadable", .{});
        const plan = try records.parseStored(domain.Plan, a, parsed.value);
        try requireVisiblePlanItems(s, cmd.binding, plan.items);
        try s.commit();
        return plan;
    }
    const existing = try loadPlan(s, a, cmd.binding.profile, cmd.kind, cmd.period);
    if (existing) |p| {
        if (cmd.expected != p.revision) {
            return errors.fail(.stale_revision, "plan {s} is at revision {d}, expected {d}", .{ p.id, p.revision, cmd.expected });
        }
        try requireVisiblePlanItems(s, cmd.binding, p.items);
    } else if (cmd.expected != 0) {
        return errors.fail(.stale_revision, "no plan exists for profile {s} {s} {s}, so expected must be 0", .{ cmd.binding.profile, cmd.kind, cmd.period });
    }
    const plan_id = if (existing) |p| p.id else try std.fmt.allocPrint(a, "P-{s}-{s}-{s}", .{ cmd.binding.profile, cmd.kind, cmd.period });
    const next_rev: i64 = if (existing) |p| p.revision + 1 else 1;

    var seen = std.StringHashMap(void).init(a);
    var mit_count: i64 = 0;
    for (cmd.items) |it| {
        if (seen.contains(it.work_item_id)) return errors.invalid("duplicate plan item {s}", .{it.work_item_id});
        try seen.put(it.work_item_id, {});
        const role_ok = std.mem.eql(u8, it.role, "mit") or std.mem.eql(u8, it.role, "big_rock") or std.mem.eql(u8, it.role, "batch");
        if (!role_ok) return errors.invalid("invalid plan role \"{s}\"", .{it.role});
        if (std.mem.eql(u8, cmd.kind, "weekly") and std.mem.eql(u8, it.role, "mit")) {
            return errors.invalid("weekly plans accept big_rock and batch roles, not mit", .{});
        }
        const item = work.getWorkItem(s, a, cmd.binding, it.work_item_id) catch |e| {
            if (errors.getFamily() == .not_found) return errors.fail(.not_found, "work item {s} not found", .{it.work_item_id});
            return e;
        };
        _ = item;
        if (std.mem.eql(u8, it.role, "mit")) mit_count += 1;
    }
    if (std.mem.eql(u8, cmd.kind, "daily")) {
        const needs_override = mit_count < 1 or mit_count > 3 or cmd.override_id.len > 0;
        if (needs_override) {
            const ok = try overrideApplies(s, cmd.binding.actor, cmd.period, cmd.override_id);
            if (!ok) {
                if (cmd.override_id.len > 0) {
                    return errors.invalid("daily limit override \"{s}\" does not apply to {s} for actor {s}", .{ cmd.override_id, cmd.period, cmd.binding.actor });
                }
                return errors.fail(.rules_acknowledgement_required, "daily plan has {d} MITs; 1..3 need no override, otherwise record a daily limit override", .{mit_count});
            }
        }
    }

    var plan = domain.Plan{
        .id = plan_id,
        .profile = cmd.binding.profile,
        .kind = cmd.kind,
        .period = cmd.period,
        .status = "committed",
        .revision = next_rev,
        .items = &.{},
        .created_at = now_s,
        .updated_at = now_s,
    };
    if (existing) |p| {
        plan.created_at = p.created_at;
        var upd = try s.db.prepare("UPDATE plans SET status = 'committed', revision = ?, updated_at = ? WHERE id = ?");
        defer upd.finalize();
        try shared.bindParams(upd, .{ next_rev, now_s, plan_id });
        _ = try upd.step();
    } else {
        var ins = try s.db.prepare(
            "INSERT INTO plans (id, profile_id, kind, period, status, revision, created_at, updated_at) " ++
                "VALUES (?, ?, ?, ?, 'committed', ?, ?, ?)",
        );
        defer ins.finalize();
        try shared.bindParams(ins, .{ plan_id, cmd.binding.profile, cmd.kind, cmd.period, next_rev, now_s, now_s });
        _ = try ins.step();
    }
    {
        var del = try s.db.prepare("DELETE FROM plan_items WHERE plan_id = ?");
        defer del.finalize();
        try shared.bindParams(del, .{plan_id});
        _ = try del.step();
    }
    plan.items = try a.dupe(domain.PlanItem, cmd.items);
    for (cmd.items) |it| {
        var ins = try s.db.prepare(
            "INSERT INTO plan_items (plan_id, work_item_id, role, position) VALUES (?, ?, ?, ?)",
        );
        defer ins.finalize();
        try shared.bindParams(ins, .{ plan_id, it.work_item_id, it.role, it.position });
        _ = try ins.step();
        try history.insertLink(s, a, "plan", plan_id, "work_item", it.work_item_id, "produced", cmd.binding.scopes[0], now);
    }
    if (decision.len > 0) {
        try history.insertLink(s, a, "document", decision, "plan", plan_id, "produced", cmd.binding.scopes[0], now);
    }
    try history.insertHistory(s, a, "plan", plan_id, "committed", "", cmd.binding.profile, next_rev, .{ .plan = plan }, now);
    try history.writeIdem(s, a, "commit_plan", cmd.key, &hash, .{ .plan = plan }, now);
    try s.commit();
    return plan;
}

test "plan replay reauthorizes historical items and profile scopes" {
    var s = try Store.open(":memory:");
    defer s.close();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    _ = try registry.applyConfig(&s, a, &.{
        .{ .id = "personal", .kind = "personal" },
        .{ .id = "opensource", .kind = "opensource" },
    }, &.{.{
        .id = "personal",
        .kind = "personal",
        .actor = "tester",
        .scopes = &.{ "personal", "opensource" },
    }}, 1_700_000_000);
    try s.db.exec(
        \\INSERT INTO work_items (id, scope_id, title, lifecycle, revision, created_at, updated_at)
        \\VALUES ('T-1', 'personal', 'one', 'next', 1, '2023-11-14T00:00:00Z', '2023-11-14T00:00:00Z'),
        \\       ('T-2', 'personal', 'two', 'next', 1, '2023-11-14T00:00:00Z', '2023-11-14T00:00:00Z');
    );
    const binding = domain.Binding{ .profile = "personal", .actor = "tester", .scopes = &.{"personal"} };
    const items = [_]domain.PlanItem{
        .{ .work_item_id = "T-1", .role = "batch", .position = 0 },
        .{ .work_item_id = "T-2", .role = "batch", .position = 1 },
    };
    const original = CommitPlanCmd{ .binding = binding, .key = "old", .kind = "weekly", .period = "2026-W01", .items = &items };
    _ = try commitPlan(&s, a, original, "", 1_700_000_000);
    _ = try commitPlan(&s, a, .{
        .binding = binding,
        .key = "new",
        .kind = "weekly",
        .period = "2026-W01",
        .expected = 1,
        .items = items[0..1],
    }, "", 1_700_000_001);
    const replay = try commitPlan(&s, a, original, "", 1_700_000_002);
    try std.testing.expectEqual(@as(i64, 1), replay.revision);
    try std.testing.expectEqual(@as(usize, 2), replay.items.len);
    try s.db.exec("UPDATE work_items SET scope_id = 'opensource' WHERE id = 'T-2'");
    try std.testing.expectError(error.Ztd, commitPlan(&s, a, original, "", 1_700_000_003));
    try std.testing.expectEqual(errors.Family.scope_denied, errors.getFamily());
    try s.db.exec("UPDATE work_items SET scope_id = 'personal' WHERE id = 'T-2'");
    try s.db.exec("DELETE FROM profile_scopes WHERE profile_id = 'personal' AND scope_id = 'personal'");
    try std.testing.expectError(error.Ztd, commitPlan(&s, a, original, "", 1_700_000_004));
    try std.testing.expectEqual(errors.Family.scope_denied, errors.getFamily());
}

const OverrideRow = struct {
    id: []const u8,
    actor: []const u8,
    rule: []const u8,
    local_date: []const u8,
    reason: []const u8,
    created_at: []const u8,
};

pub fn addOverride(s: *Store, a: std.mem.Allocator, b: domain.Binding, rule: []const u8, date_text: []const u8, reason: []const u8, actor_in: []const u8, now: Timestamp) !OverrideRow {
    try shared.validateBinding(b);
    if (!std.mem.eql(u8, rule, "mit") and !std.mem.eql(u8, rule, "focus")) {
        return errors.invalid("override rule must be mit or focus", .{});
    }
    if (timeutil.parseDate(date_text)) |_| {} else |_| {
        return errors.invalid("date must be YYYY-MM-DD", .{});
    }
    if (shared.trimmed(reason).len == 0) return errors.invalid("reason is required", .{});
    const actor = if (actor_in.len > 0) actor_in else b.actor;
    const id = try std.fmt.allocPrint(a, "override:{s}:{s}:{s}", .{ actor, rule, date_text });
    const created_at = try shared.fmtTs(a, now);
    var q = try s.db.prepare(
        "INSERT OR REPLACE INTO daily_limit_overrides (id, actor_id, local_date, rule, reason, created_by, created_at) " ++
            "VALUES (?, ?, ?, ?, ?, ?, ?)",
    );
    defer q.finalize();
    try shared.bindParams(q, .{ id, actor, date_text, rule, reason, b.actor, created_at });
    _ = try q.step();
    return .{ .id = id, .actor = actor, .rule = rule, .local_date = date_text, .reason = reason, .created_at = created_at };
}
