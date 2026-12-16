const std = @import("std");
const Io = std.Io;
const errors = @import("../errors.zig");
const timeutil = @import("../timeutil.zig");
const jsonw = @import("../json.zig");
const domain = @import("../domain.zig");
const documents = @import("../store/documents.zig");
const focus_store = @import("../store/focus.zig");
const goals = @import("../store/goals.zig");
const planning = @import("../store/planning.zig");
const reviews = @import("../store/reviews.zig");
const routines = @import("../store/routines.zig");
const Cli = @import("context.zig").Cli;
const flags = @import("flags.zig");

pub fn cmdGoal(c: *Cli, args: []const []const u8) !void {
    if (args.len == 0) return errors.invalid("usage: goal set|show|complete|cancel [flags]", .{});
    const sub = args[0];
    const rest = args[1..];

    if (std.mem.eql(u8, sub, "set")) {
        const specs = [_]flags.Spec{
            .{ .name = "scope", .value = true },
            .{ .name = "key", .value = true },
            .{ .name = "kind", .value = true },
            .{ .name = "start-on", .value = true },
            .{ .name = "end-on", .value = true },
            .{ .name = "statement", .value = true },
        };
        var parsed = try flags.parse(c.arena, rest, &specs);
        var statement = parsed.get("statement", "");
        if (statement.len == 0) statement = try std.mem.join(c.arena, " ", parsed.positional);
        const key = if (parsed.get("key", "").len > 0) parsed.get("key", "") else try c.newKey("goal");
        var opened = try c.bound(parsed.get("scope", ""));
        defer opened.st.close();
        const goal = try goals.setGoal(&opened.st, c.arena, .{
            .binding = opened.b,
            .key = key,
            .kind = parsed.get("kind", "primary"),
            .start_on = parsed.get("start-on", ""),
            .end_on = parsed.get("end-on", ""),
            .statement = statement,
        }, c.nowSeconds());
        return c.writeJson("goal set", goal);
    }
    if (std.mem.eql(u8, sub, "show")) {
        const specs = [_]flags.Spec{.{ .name = "scope", .value = true }};
        const parsed = try flags.parse(c.arena, rest, &specs);
        var opened = try c.bound(parsed.get("scope", ""));
        defer opened.st.close();
        const goal = try goals.activeGoal(&opened.st, c.arena, opened.b);
        var aw = Io.Writer.Allocating.init(c.arena);
        if (goal) |g| {
            var o = try jsonw.Obj.init(&aw.writer);
            try g.write(&o);
            try o.end();
        } else try aw.writer.writeAll("null");
        return c.succeedData("goal show", aw.written());
    }
    if (std.mem.eql(u8, sub, "complete") or std.mem.eql(u8, sub, "cancel")) {
        const specs = [_]flags.Spec{.{ .name = "scope", .value = true }};
        const parsed = try flags.parse(c.arena, rest, &specs);
        if (parsed.positional.len != 0) {
            return errors.invalid("usage: goal {s} [--scope S]", .{sub});
        }
        var opened = try c.bound(parsed.get("scope", ""));
        defer opened.st.close();
        const status: []const u8 = if (std.mem.eql(u8, sub, "complete")) "completed" else "cancelled";
        const goal = try goals.setGoalStatus(&opened.st, c.arena, opened.b, status, c.nowSeconds());
        var aw = Io.Writer.Allocating.init(c.arena);
        var o = try jsonw.Obj.init(&aw.writer);
        try goal.write(&o);
        try o.end();
        return c.succeedData(try std.fmt.allocPrint(c.arena, "goal {s}", .{sub}), aw.written());
    }
    return errors.invalid("unknown goal subcommand \"{s}\"", .{sub});
}

pub fn cmdPrepare(c: *Cli, args: []const []const u8) !void {
    const specs = [_]flags.Spec{
        .{ .name = "scope", .value = true },
        .{ .name = "date", .value = true },
        .{ .name = "packet", .value = false },
        .{ .name = "full", .value = false },
    };
    const parsed = try flags.parse(c.arena, args, &specs);
    if (parsed.positional.len != 0) return errors.invalid("usage: prepare [flags]", .{});
    var opened = try c.bound(parsed.get("scope", ""));
    defer opened.st.close();
    if (parsed.has("packet")) {
        if (parsed.has("full")) return errors.invalid("--packet and --full cannot be combined", .{});
        const packet = try planning.preparePacket(&opened.st, c.arena, opened.b, parsed.get("date", ""), c.nowSeconds());
        return c.succeedData("prepare", packet);
    }
    const human = !c.json and (std.Io.File.stdout().isTty(c.io) catch false);
    const brief = try planning.prepare(&opened.st, c.arena, opened.b, parsed.get("date", ""), c.nowSeconds(), parsed.has("full") or human);
    if (human) return writePrepareText(c, brief);
    return c.writeJson("prepare", brief);
}

fn writePrepareText(c: *Cli, brief: domain.PlanBrief) !void {
    try c.out.print("Hoy — {s}\n", .{brief.date});
    if (brief.active_focus) |active| {
        try c.out.print("Foco abierto: {s} ({s})\n", .{ active.id, active.work_item_id });
        if (active.next_action.len > 0) try c.out.print("  Siguiente paso: {s}\n", .{active.next_action});
    }
    if (brief.goal) |goal| try c.out.print("Meta: {s}\n", .{goal.statement});
    if (brief.subgoals) |subgoals| {
        for (subgoals[0..@min(subgoals.len, 3)]) |goal| try c.out.print("Submeta: {s}\n", .{goal.statement});
        if (subgoals.len > 3) try c.out.print("  +{d} submetas más\n", .{subgoals.len - 3});
    }
    if (brief.weekly_plan) |plan| {
        try c.out.print("Esta semana ({s})\n", .{plan.period});
        if (brief.weekly_items) |items| {
            for (items[0..@min(items.len, 6)]) |item| try c.out.print("  • {s}\n", .{item.title});
            if (items.len > 6) try c.out.print("  +{d} Big Rocks más\n", .{items.len - 6});
        }
    }
    try c.out.writeAll("Prioridades de hoy\n");
    if (brief.mits.len == 0) try c.out.writeAll("  Sin plan diario todavía.\n");
    for (brief.mits) |item| {
        if (std.mem.eql(u8, item.lifecycle, "waiting")) {
            try c.out.print("  • Bloqueada: {s}\n", .{item.title});
            continue;
        }
        if (std.mem.eql(u8, item.lifecycle, "archive")) {
            const label = if (std.mem.eql(u8, item.closure_kind, "completed")) "Cerrada" else "Archivada";
            try c.out.print("  • {s}: {s}\n", .{ label, item.title });
            continue;
        }
        if (!std.mem.eql(u8, item.lifecycle, "next")) {
            try c.out.print("  • No disponible ({s}): {s}\n", .{ item.lifecycle, item.title });
            continue;
        }
        try c.out.print("  • {s}\n", .{item.title});
        if (brief.active_focus) |active| {
            if (std.mem.eql(u8, active.work_item_id, item.id)) continue;
        }
        if (brief.checkpoints) |checkpoints| for (checkpoints) |checkpoint| {
            if (std.mem.eql(u8, checkpoint.work_item_id, item.id) and checkpoint.next_action.len > 0) {
                try c.out.print("    Siguiente paso: {s}\n", .{checkpoint.next_action});
            }
        };
    }
    var candidates: usize = 0;
    var omitted_candidates: usize = 0;
    for (brief.next) |item| {
        if (brief.isMit(item.id)) continue;
        if (candidates >= 3) {
            omitted_candidates += 1;
            continue;
        }
        if (candidates == 0) try c.out.writeAll("Otras candidatas (aún no elegidas)\n");
        try c.out.print("  • {s}\n", .{item.title});
        candidates += 1;
    }
    if (omitted_candidates > 0) try c.out.print("  +{d} candidatas más\n", .{omitted_candidates});
    if (brief.waiting.len > 0) try c.out.print("Bloqueadas: {d}\n", .{brief.waiting.len});
    if (brief.sources) |sources| {
        var shown: usize = 0;
        var omitted: usize = 0;
        for (sources) |source| {
            if (std.mem.eql(u8, source.coverage, "complete")) continue;
            if (shown == 3) {
                omitted += 1;
                continue;
            }
            if (shown == 0) try c.out.writeAll("Fuentes pendientes\n");
            try c.out.print("  • {s} ({s})\n", .{ source.name, source.coverage });
            shown += 1;
        }
        if (omitted > 0) try c.out.print("  +{d} fuentes más\n", .{omitted});
    }
}

pub fn cmdPlan(c: *Cli, args: []const []const u8) !void {
    const is_commit = args.len > 0 and std.mem.eql(u8, args[0], "commit");
    if (!is_commit) {
        const specs = [_]flags.Spec{
            .{ .name = "scope", .value = true },
            .{ .name = "context", .value = true },
            .{ .name = "date", .value = true },
            .{ .name = "client", .value = true },
            .{ .name = "full", .value = false },
        };
        const parsed = try flags.parse(c.arena, args, &specs);
        if (parsed.positional.len != 0) return errors.invalid("usage: plan [flags]", .{});
        var opened = try c.bound(parsed.get("scope", ""));
        defer opened.st.close();
        const human = !c.json and (std.Io.File.stdout().isTty(c.io) catch false);
        var brief = try planning.prepare(&opened.st, c.arena, opened.b, parsed.get("date", ""), c.nowSeconds(), parsed.has("full") or human);
        const context = parsed.get("context", "");
        if (context.len > 0) {
            brief.mits = try filterContext(c.arena, brief.mits, context);
            brief.next = try filterContext(c.arena, brief.next, context);
            brief.waiting = try filterContext(c.arena, brief.waiting, context);
            if (brief.weekly_items) |items| brief.weekly_items = try filterContext(c.arena, items, context);
        }
        if (human) return writePrepareText(c, brief);
        return c.writeJson("plan", brief);
    }

    const specs = [_]flags.Spec{
        .{ .name = "scope", .value = true },
        .{ .name = "kind", .value = true },
        .{ .name = "period", .value = true },
        .{ .name = "expected", .value = true },
        .{ .name = "override", .value = true },
        .{ .name = "decision", .value = true },
        .{ .name = "key", .value = true },
        .{ .name = "item", .value = true, .multi = true },
    };
    const parsed = try flags.parse(c.arena, args[1..], &specs);
    if (parsed.positional.len != 0) return errors.invalid("usage: plan commit [flags]", .{});
    const period = parsed.get("period", "");
    if (period.len == 0) return errors.invalid("--period is required", .{});

    var items = std.ArrayList(domain.PlanItem).empty;
    if (parsed.multi.get("item")) |raw_items| {
        for (raw_items.items, 0..) |raw, idx| {
            const colon = std.mem.indexOfScalar(u8, raw, ':') orelse
                return errors.invalid("item \"{s}\" must be ID:role", .{raw});
            try items.append(c.arena, .{
                .work_item_id = raw[0..colon],
                .role = raw[colon + 1 ..],
                .position = @intCast(idx),
            });
        }
    }
    const key = if (parsed.get("key", "").len > 0) parsed.get("key", "") else try c.newKey("plan");
    const expected = std.fmt.parseInt(i64, parsed.get("expected", "0"), 10) catch
        return errors.invalid("invalid value \"{s}\" for flag -expected", .{parsed.get("expected", "")});
    var opened = try c.bound(parsed.get("scope", ""));
    defer opened.st.close();
    const plan = try planning.commitPlan(&opened.st, c.arena, .{
        .binding = opened.b,
        .key = key,
        .kind = parsed.get("kind", "daily"),
        .period = period,
        .expected = expected,
        .items = items.items,
        .override_id = parsed.get("override", ""),
    }, parsed.get("decision", ""), c.nowSeconds());
    return c.writeJson("plan commit", plan);
}

fn filterContext(a: std.mem.Allocator, items: []const domain.WorkItem, context: []const u8) ![]const domain.WorkItem {
    var suffix_buf = std.Io.Writer.Allocating.init(a);
    try suffix_buf.writer.print(":{s}", .{context});
    const suffix = suffix_buf.written();
    var out = std.ArrayList(domain.WorkItem).empty;
    for (items) |item| {
        const id = item.context_id orelse continue;
        if (std.mem.endsWith(u8, id, suffix)) try out.append(a, item);
    }
    return out.items;
}

pub fn cmdFocus(c: *Cli, args: []const []const u8) !void {
    if (args.len == 0) return errors.invalid("usage: focus start|checkpoint|finish [flags]", .{});
    const sub = args[0];
    const rest = args[1..];
    const specs = [_]flags.Spec{
        .{ .name = "scope", .value = true },
        .{ .name = "key", .value = true },
        .{ .name = "result", .value = true },
        .{ .name = "next", .value = true },
        .{ .name = "evidence", .value = true },
        .{ .name = "outcome", .value = true },
    };
    const parsed = try flags.parse(c.arena, rest, &specs);
    const key = if (parsed.get("key", "").len > 0) parsed.get("key", "") else try c.newKey(sub);

    if (std.mem.eql(u8, sub, "start")) {
        if (parsed.positional.len != 1) return errors.invalid("usage: focus start [flags] <work-item-id>", .{});
        var opened = try c.bound(parsed.get("scope", ""));
        defer opened.st.close();
        const result = try focus_store.startFocus(&opened.st, c.arena, .{
            .binding = opened.b,
            .key = key,
            .item = parsed.positional[0],
        }, c.nowSeconds());
        var aw = Io.Writer.Allocating.init(c.arena);
        var o = try jsonw.Obj.init(&aw.writer);
        // Go builds a map here, so the keys sort alphabetically and a nil
        // checkpoint list marshals as null.
        if (result.checkpoints.len == 0) {
            try o.raw("checkpoints", "null");
        } else {
            var arr = try o.arr("checkpoints");
            for (result.checkpoints) |cp| {
                var aw_cp = Io.Writer.Allocating.init(c.arena);
                var cp_o = try jsonw.Obj.init(&aw_cp.writer);
                try cp.write(&cp_o);
                try cp_o.end();
                try arr.raw(aw_cp.written());
            }
            try arr.end();
        }
        var inner = try o.obj("focus");
        try result.focus.write(&inner);
        try inner.end();
        try o.end();
        return c.succeedData("focus start", aw.written());
    }
    if (std.mem.eql(u8, sub, "checkpoint")) {
        if (parsed.positional.len != 1) return errors.invalid("usage: focus checkpoint [flags] <work-item-id>", .{});
        var evidence = std.ArrayList([]const u8).empty;
        const ev = parsed.get("evidence", "");
        if (ev.len > 0) try evidence.append(c.arena, ev);
        var opened = try c.bound(parsed.get("scope", ""));
        defer opened.st.close();
        const cp = try focus_store.recordCheckpoint(&opened.st, c.arena, .{
            .binding = opened.b,
            .key = key,
            .item = parsed.positional[0],
            .result = parsed.get("result", ""),
            .evidence = evidence.items,
            .next_action = parsed.get("next", ""),
        }, c.nowSeconds());
        return c.writeJson("focus checkpoint", cp);
    }
    if (std.mem.eql(u8, sub, "finish")) {
        if (parsed.positional.len != 1) return errors.invalid("usage: focus finish [flags] <focus-id>", .{});
        var opened = try c.bound(parsed.get("scope", ""));
        defer opened.st.close();
        const focus = try focus_store.finishFocus(&opened.st, c.arena, .{
            .binding = opened.b,
            .key = key,
            .focus = parsed.positional[0],
            .outcome = parsed.get("outcome", ""),
        }, c.nowSeconds());
        return c.writeJson("focus finish", focus);
    }
    return errors.invalid("unknown focus subcommand \"{s}\"", .{sub});
}

pub fn cmdReview(c: *Cli, args: []const []const u8) !void {
    if (args.len == 0) return errors.invalid("usage: review daily|weekly|monthly|yearly [flags]", .{});
    if (std.mem.eql(u8, args[0], "show")) return reviewShowCmd(c, args[1..]);
    const kind = args[0];
    const kind_ok = std.mem.eql(u8, kind, "daily") or std.mem.eql(u8, kind, "weekly") or
        std.mem.eql(u8, kind, "monthly") or std.mem.eql(u8, kind, "yearly");
    if (!kind_ok) return errors.invalid("unknown review kind \"{s}\"", .{kind});
    const specs = [_]flags.Spec{
        .{ .name = "scope", .value = true },
        .{ .name = "key", .value = true },
        .{ .name = "period", .value = true },
        .{ .name = "outcomes", .value = true },
        .{ .name = "coverage", .value = true },
        .{ .name = "derive", .value = false },
        .{ .name = "calendar-assert", .value = true },
    };
    const parsed = try flags.parse(c.arena, args[1..], &specs);
    const key = if (parsed.get("key", "").len > 0) parsed.get("key", "") else try c.newKey("review");
    var opened = try c.bound(parsed.get("scope", ""));
    defer opened.st.close();
    const review = try reviews.recordReview(&opened.st, c.arena, .{
        .binding = opened.b,
        .key = key,
        .kind = kind,
        .period = parsed.get("period", ""),
        .outcomes = parsed.get("outcomes", ""),
        .coverage = parsed.get("coverage", ""),
        .complete = true,
    }, parsed.has("derive"), parsed.get("calendar-assert", ""), c.nowSeconds());
    return c.writeJson("review", review);
}

fn reviewShowCmd(c: *Cli, args: []const []const u8) !void {
    const specs = [_]flags.Spec{
        .{ .name = "scope", .value = true },
        .{ .name = "kind", .value = true },
        .{ .name = "period", .value = true },
        .{ .name = "full", .value = false },
    };
    const parsed = try flags.parse(c.arena, args, &specs);
    if (parsed.positional.len != 0) return errors.invalid("usage: review show --period P [--kind K] [--scope X]", .{});
    const period = parsed.get("period", "");
    if (period.len == 0) return errors.invalid("--period is required", .{});
    const kind = if (parsed.get("kind", "").len > 0) parsed.get("kind", "") else "daily";
    var opened = try c.bound(parsed.get("scope", ""));
    defer opened.st.close();
    const m = try reviews.reviewShow(&opened.st, c.arena, opened.b, kind, period);
    var aw = Io.Writer.Allocating.init(c.arena);
    var o = try jsonw.Obj.init(&aw.writer);
    try o.str("id", m.id);
    try o.str("kind", m.kind);
    try o.str("period", m.period);
    try o.raw("metrics", m.metrics_json);
    if (parsed.has("full")) {
        try o.str("outcomes", m.outcomes);
        try o.str("coverage", m.coverage);
    }
    try o.end();
    return c.succeedData("review show", aw.written());
}

pub fn cmdLearn(c: *Cli, args: []const []const u8) !void {
    const usage_line =
        "usage: learn propose --review ID --slug S [--title T] [--body B | --file F] [--record-kind K] [--evidence ID]... [--scope X]";
    if (args.len == 0 or !std.mem.eql(u8, args[0], "propose")) return errors.invalid("{s}", .{usage_line});
    const specs = [_]flags.Spec{
        .{ .name = "scope", .value = true },       .{ .name = "review", .value = true },
        .{ .name = "slug", .value = true },        .{ .name = "title", .value = true },
        .{ .name = "body", .value = true },        .{ .name = "file", .value = true },
        .{ .name = "record-kind", .value = true }, .{ .name = "evidence", .value = true, .multi = true },
    };
    const p = try flags.parse(c.arena, args[1..], &specs);
    if (p.positional.len != 0) return errors.invalid("{s}", .{usage_line});
    if (p.has("body") and p.has("file")) return errors.invalid("--body and --file are mutually exclusive", .{});
    var body = p.get("body", "");
    if (p.has("file")) body = try c.readBodyFile(p.get("file", ""));
    var r = try c.bound(p.get("scope", ""));
    defer r.st.close();
    const out = try documents.proposeLearning(&r.st, c.arena, .{
        .binding = r.b,
        .review = p.get("review", ""),
        .slug = p.get("slug", ""),
        .title = p.get("title", ""),
        .body = body,
        .record_kind = p.get("record-kind", ""),
        .evidence = if (p.multi.get("evidence")) |ev| ev.items else &.{},
    }, c.nowSeconds());
    try c.writeJson("learn propose", out);
}

pub fn cmdOverride(c: *Cli, args: []const []const u8) !void {
    if (args.len == 0 or !std.mem.eql(u8, args[0], "add")) {
        return errors.invalid("usage: override add --rule mit|focus --date YYYY-MM-DD --reason R [--actor A]", .{});
    }
    const specs = [_]flags.Spec{
        .{ .name = "scope", .value = true },
        .{ .name = "rule", .value = true },
        .{ .name = "date", .value = true },
        .{ .name = "reason", .value = true },
        .{ .name = "actor", .value = true },
    };
    const parsed = try flags.parse(c.arena, args[1..], &specs);
    if (parsed.positional.len != 0) return errors.invalid("usage: override add --rule mit|focus --date YYYY-MM-DD --reason R [--actor A]", .{});
    var opened = try c.bound(parsed.get("scope", ""));
    defer opened.st.close();
    const row = try planning.addOverride(&opened.st, c.arena, opened.b, parsed.get("rule", ""), parsed.get("date", ""), parsed.get("reason", ""), parsed.get("actor", ""), c.nowSeconds());
    var aw = Io.Writer.Allocating.init(c.arena);
    var o = try jsonw.Obj.init(&aw.writer);
    try o.str("actor", row.actor);
    try o.str("created_at", row.created_at);
    try o.str("id", row.id);
    try o.str("local_date", row.local_date);
    try o.str("reason", row.reason);
    try o.str("rule", row.rule);
    try o.end();
    return c.succeedData("override add", aw.written());
}

pub fn cmdRoutines(c: *Cli, args: []const []const u8) !void {
    const a = c.arena;
    if (args.len == 0) return errors.invalid("usage: routines due|done|add [flags]", .{});
    const sub = args[0];
    if (std.mem.eql(u8, sub, "add")) {
        const parsed = try flags.parse(a, args[1..], &.{
            .{ .name = "scope", .value = true },
            .{ .name = "id", .value = true },
            .{ .name = "cadence", .value = true },
            .{ .name = "last", .value = true },
        });
        if (parsed.positional.len != 0) return errors.invalid(
            "usage: routines add --id ID --cadence daily|weekly:<day> [--last YYYY-MM-DD] [--scope S]",
            .{},
        );
        const parsed_scope = parsed.get("scope", "");
        var opened = try c.bound(parsed_scope);
        defer opened.st.close();
        const r = try routines.addRoutine(&opened.st, a, .{
            .binding = opened.b,
            .id = parsed.get("id", ""),
            .cadence = parsed.get("cadence", ""),
            .last = parsed.get("last", ""),
        });
        return c.writeJson("routines add", r);
    }
    if (!std.mem.eql(u8, sub, "due") and !std.mem.eql(u8, sub, "done")) {
        return errors.invalid("unknown routines subcommand \"{s}\" (usage: routines due|done|add)", .{sub});
    }
    const parsed = try flags.parse(a, args[1..], &.{
        .{ .name = "scope", .value = true },
        .{ .name = "date", .value = true },
    });
    var date_buf: [10]u8 = undefined;
    const date_text = blk: {
        const given = parsed.get("date", "");
        if (given.len > 0) break :blk given;
        break :blk timeutil.localDate(c.nowSeconds(), &date_buf);
    };
    var opened = try c.bound(parsed.get("scope", ""));
    defer opened.st.close();

    if (std.mem.eql(u8, sub, "due")) {
        const due = try routines.dueRoutines(&opened.st, a, opened.b, date_text);
        var aw = Io.Writer.Allocating.init(a);
        if (due) |items| {
            var arr = try jsonw.Arr.init(&aw.writer);
            for (items) |r| {
                var o = try arr.obj();
                try r.write(&o);
                try o.end();
            }
            try arr.end();
        } else {
            try aw.writer.writeAll("null");
        }
        return c.succeedData("routines due", aw.written());
    }
    if (parsed.positional.len != 1) return errors.invalid("usage: routines done [flags] <routine-id>", .{});
    const r = try routines.completeRoutine(&opened.st, a, opened.b, parsed.positional[0], date_text);
    return c.writeJson("routines done", r);
}
