const std = @import("std");
const Io = std.Io;
const errors = @import("../errors.zig");
const timeutil = @import("../timeutil.zig");
const jsonw = @import("../json.zig");
const domain = @import("../domain.zig");
const focus = @import("../store/focus.zig");
const inbox = @import("../store/inbox.zig");
const shared = @import("../store/shared.zig");
const trace = @import("../store/trace.zig");
const work = @import("../store/work.zig");
const compact = @import("../compact.zig");
const Cli = @import("context.zig").Cli;
const flags = @import("flags.zig");

pub fn cmdCapture(c: *Cli, args: []const []const u8) !void {
    const specs = [_]flags.Spec{
        .{ .name = "scope", .value = true },
        .{ .name = "source", .value = true },
        .{ .name = "key", .value = true },
        .{ .name = "stdin", .value = false },
    };
    var parsed = try flags.parse(c.arena, args, &specs);
    var text = std.ArrayList(u8).empty;
    for (parsed.positional, 0..) |arg, idx| {
        if (idx > 0) try text.append(c.arena, ' ');
        try text.appendSlice(c.arena, arg);
    }
    if (parsed.has("stdin")) {
        // shortcut: --stdin reads at most 64 KiB + 1 and rejects the overflow.
        var in_buf: [4096]u8 = undefined;
        var stdin: Io.File.Reader = .init(.stdin(), c.io, &in_buf);
        const raw = stdin.interface.allocRemaining(c.arena, .limited(64 * 1024 + 1)) catch
            return errors.fail(.io_error, "read stdin", .{});
        try text.appendSlice(c.arena, raw);
    }
    if (shared.trimmed(text.items).len == 0) return errors.invalid("capture text is required", .{});
    const key = if (parsed.get("key", "").len > 0) parsed.get("key", "") else try c.newKey("capture");

    var opened = try c.bound(parsed.get("scope", ""));
    defer opened.st.close();
    const cap = try inbox.capture(&opened.st, c.arena, .{
        .binding = opened.b,
        .key = key,
        .text = text.items,
        .source_id = parsed.get("source", ""),
    }, c.nowSeconds());

    var aw = Io.Writer.Allocating.init(c.arena);
    var o = try jsonw.Obj.init(&aw.writer);
    try cap.write(&o);
    try o.end();
    try c.succeedData("capture", aw.written());
}

pub fn cmdInbox(c: *Cli, args: []const []const u8) !void {
    if (args.len == 0 or !std.mem.eql(u8, args[0], "next")) {
        return errors.invalid("usage: inbox next [flags]", .{});
    }
    const parsed = try flags.parse(c.arena, args[1..], &.{.{ .name = "scope", .value = true }});
    var opened = try c.bound(parsed.get("scope", ""));
    defer opened.st.close();
    const cap = try inbox.inboxNext(&opened.st, c.arena, opened.b, c.nowSeconds());
    try c.succeedData("inbox next", try compact.inbox(c.arena, cap, null));
}

pub fn cmdProcess(c: *Cli, args: []const []const u8) !void {
    const specs = [_]flags.Spec{
        .{ .name = "scope", .value = true },
        .{ .name = "key", .value = true },
        .{ .name = "expected", .value = true },
        .{ .name = "outcome", .value = true },
        .{ .name = "project", .value = true },
        .{ .name = "external-ref", .value = true },
        .{ .name = "area", .value = true },
        .{ .name = "context", .value = true },
        .{ .name = "waiting-on", .value = true },
        .{ .name = "review-after", .value = true },
        .{ .name = "reason", .value = true },
        .{ .name = "evidence", .value = true },
        .{ .name = "decision", .value = true },
        .{ .name = "title", .value = true, .multi = true },
    };
    var parsed = try flags.parse(c.arena, args, &specs);
    if (parsed.positional.len != 1) {
        // Go's flag package stops at the first non-flag, so flags precede the ID.
        return errors.invalid("usage: process [flags] <capture-id>", .{});
    }
    const key = if (parsed.get("key", "").len > 0) parsed.get("key", "") else try c.newKey("process");
    const expected = std.fmt.parseInt(i64, parsed.get("expected", "0"), 10) catch
        return errors.invalid("invalid value \"{s}\" for flag -expected", .{parsed.get("expected", "")});

    var outcome = domain.Outcome{
        .kind = parsed.get("outcome", ""),
        .waiting_on = parsed.get("waiting-on", ""),
        .reason = parsed.get("reason", ""),
        .result_evidence = parsed.get("evidence", ""),
    };
    if (parsed.multi.get("title")) |titles| outcome.titles = titles.items;
    if (parsed.get("project", "").len > 0) outcome.project_id = parsed.get("project", "");
    if (parsed.has("external-ref")) {
        const ref = std.json.parseFromSlice(domain.ExternalRef, c.arena, parsed.get("external-ref", ""), .{}) catch
            return errors.invalid("external-ref must be an object with valid provider, id and HTTPS url", .{});
        outcome.external_ref = ref.value;
    }
    if (parsed.get("area", "").len > 0) outcome.area_id = parsed.get("area", "");
    if (parsed.get("context", "").len > 0) outcome.context_id = parsed.get("context", "");
    if (parsed.get("review-after", "").len > 0) {
        const t = timeutil.parseDate(parsed.get("review-after", "")) catch
            return errors.invalid("review-after must be YYYY-MM-DD", .{});
        outcome.review_after = try shared.fmtTs(c.arena, t);
    }

    var opened = try c.bound(parsed.get("scope", ""));
    defer opened.st.close();
    const res = try inbox.process(&opened.st, c.arena, .{
        .binding = opened.b,
        .key = key,
        .id = parsed.positional[0],
        .expected = expected,
        .outcome = outcome,
    }, parsed.get("decision", ""), c.nowSeconds());

    var aw = Io.Writer.Allocating.init(c.arena);
    var o = try jsonw.Obj.init(&aw.writer);
    var cap_obj = try o.obj("capture");
    try res.capture.write(&cap_obj);
    try cap_obj.end();
    if (res.work_items.len > 0) {
        var arr = try o.arr("work_items");
        for (res.work_items) |item| {
            var iobj = try arr.obj();
            try item.write(&iobj);
            try iobj.end();
        }
        try arr.end();
    }
    try o.end();
    try c.succeedData("process", aw.written());
}

pub fn cmdShow(c: *Cli, args: []const []const u8) !void {
    const parsed = try flags.parse(c.arena, args, &.{.{ .name = "scope", .value = true }});
    if (parsed.positional.len != 1) return errors.invalid("usage: show <id> [flags]", .{});
    const id = parsed.positional[0];
    var opened = try c.bound(parsed.get("scope", ""));
    defer opened.st.close();

    var aw = Io.Writer.Allocating.init(c.arena);
    if (std.mem.startsWith(u8, id, "C-")) {
        const cap = try inbox.getCapture(&opened.st, c.arena, opened.b, id);
        var o = try jsonw.Obj.init(&aw.writer);
        try cap.write(&o);
        try o.end();
    } else {
        const result = try focus.getWorkItemWithCheckpoint(&opened.st, c.arena, opened.b, id);
        var o = try jsonw.Obj.init(&aw.writer);
        try result.item.write(&o);
        if (result.checkpoint) |cp| {
            var inner = try o.obj("checkpoint");
            try cp.write(&inner);
            try inner.end();
        } else {
            try o.raw("checkpoint", "null");
        }
        try o.end();
    }
    try c.succeedData("show", aw.written());
}

pub fn cmdFind(c: *Cli, args: []const []const u8) !void {
    const specs = [_]flags.Spec{
        .{ .name = "scope", .value = true },
        .{ .name = "limit", .value = true },
    };
    const parsed = try flags.parse(c.arena, args, &specs);
    if (parsed.positional.len == 0) return errors.invalid("usage: find <query> [flags]", .{});
    const limit = std.fmt.parseInt(i64, parsed.get("limit", "10"), 10) catch
        return errors.invalid("invalid value \"{s}\" for flag -limit", .{parsed.get("limit", "")});
    var query = std.ArrayList(u8).empty;
    for (parsed.positional, 0..) |arg, idx| {
        if (idx > 0) try query.append(c.arena, ' ');
        try query.appendSlice(c.arena, arg);
    }
    var opened = try c.bound(parsed.get("scope", ""));
    defer opened.st.close();
    const items = try work.find(&opened.st, c.arena, opened.b, query.items, limit);
    var aw = Io.Writer.Allocating.init(c.arena);
    var writable = try jsonw.Arr.init(&aw.writer);
    for (items) |item| {
        var iobj = try writable.obj();
        try item.write(&iobj);
        try iobj.end();
    }
    try writable.end();
    try c.succeedData("find", aw.written());
}

pub fn cmdList(c: *Cli, args: []const []const u8) !void {
    const specs = [_]flags.Spec{
        .{ .name = "scope", .value = true },
        .{ .name = "list", .value = true },
        .{ .name = "context", .value = true },
        .{ .name = "project", .value = true },
    };
    const parsed = try flags.parse(c.arena, args, &specs);
    if (parsed.positional.len != 0) {
        return errors.invalid("usage: list [--list L] [--context C] [--project P] [--scope S]", .{});
    }
    var opened = try c.bound(parsed.get("scope", ""));
    defer opened.st.close();
    const name = parsed.get("list", "next");
    var aw = Io.Writer.Allocating.init(c.arena);
    if (std.mem.eql(u8, name, "inbox")) {
        const caps = try inbox.listInbox(&opened.st, c.arena, opened.b, c.nowSeconds());
        var arr = try jsonw.Arr.init(&aw.writer);
        for (caps) |cap| {
            var obj = try arr.obj();
            try cap.write(&obj);
            try obj.end();
        }
        try arr.end();
        return c.succeedData("list", aw.written());
    }
    const lifecycle = blk: {
        if (std.mem.eql(u8, name, "next")) break :blk "next";
        if (std.mem.eql(u8, name, "waiting")) break :blk "waiting";
        if (std.mem.eql(u8, name, "someday")) break :blk "someday";
        if (std.mem.eql(u8, name, "archive")) break :blk "archived";
        return errors.invalid("--list must be inbox, next, waiting, someday or archive, got \"{s}\"", .{name});
    };
    const items = try work.listWorkItems(&opened.st, c.arena, opened.b, .{
        .lifecycle = lifecycle,
        .context = parsed.get("context", ""),
        .project = parsed.get("project", ""),
    });
    var arr = try jsonw.Arr.init(&aw.writer);
    for (items) |item| {
        var obj = try arr.obj();
        try item.write(&obj);
        try obj.end();
    }
    try arr.end();
    try c.succeedData("list", aw.written());
}

pub fn cmdMove(c: *Cli, args: []const []const u8) !void {
    // Move accepts flags anywhere: split them out before parsing.
    const value_flags = [_][]const u8{
        "scope", "text", "field", "waiting-on", "resolution", "closure", "expected", "key",
    };
    var flag_args = std.ArrayList([]const u8).empty;
    var positional = std.ArrayList([]const u8).empty;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        const is_flag = blk: {
            if (arg.len < 2 or arg[0] != '-') break :blk false;
            const name = std.mem.trimStart(u8, arg, "-");
            for (value_flags) |f| if (std.mem.eql(u8, f, name)) break :blk true;
            break :blk false;
        };
        if (is_flag) {
            try flag_args.append(c.arena, arg);
            if (i + 1 < args.len) {
                i += 1;
                try flag_args.append(c.arena, args[i]);
            }
        } else {
            try positional.append(c.arena, arg);
        }
    }
    if (positional.items.len != 2) {
        return errors.invalid("usage: move [flags] ID LIST, where LIST is next|waiting|someday|archive", .{});
    }
    const specs = [_]flags.Spec{
        .{ .name = "scope", .value = true },
        .{ .name = "text", .value = true },
        .{ .name = "field", .value = true, .multi = true },
        .{ .name = "waiting-on", .value = true },
        .{ .name = "resolution", .value = true },
        .{ .name = "closure", .value = true },
        .{ .name = "expected", .value = true },
        .{ .name = "key", .value = true },
    };
    var parsed = try flags.parse(c.arena, flag_args.items, &specs);
    parsed.positional = positional.items;

    const target = blk: {
        const raw = parsed.positional[1];
        if (std.mem.eql(u8, raw, "next")) break :blk "next";
        if (std.mem.eql(u8, raw, "waiting")) break :blk "waiting";
        if (std.mem.eql(u8, raw, "someday")) break :blk "someday";
        if (std.mem.eql(u8, raw, "archive")) break :blk "archived";
        return errors.invalid("LIST must be next, waiting, someday or archive, got \"{s}\" (inbox is not a move target)", .{raw});
    };
    var text: ?[]const u8 = null;
    if (parsed.has("text")) text = parsed.get("text", "");
    var waiting: ?[]const u8 = null;
    if (parsed.has("waiting-on")) waiting = parsed.get("waiting-on", "");
    var resolution: ?[]const u8 = null;
    if (parsed.has("resolution")) resolution = parsed.get("resolution", "");

    var fields = std.ArrayList([2][]const u8).empty;
    if (parsed.multi.get("field")) |raw_fields| {
        for (raw_fields.items) |raw| {
            const colon = std.mem.indexOfScalar(u8, raw, ':') orelse
                return errors.invalid("--field \"{s}\" must be key:value", .{raw});
            const key = shared.trimmed(raw[0..colon]);
            const value = raw[colon + 1 ..];
            if (key.len == 0) return errors.invalid("--field \"{s}\" must be key:value", .{raw});
            if (std.mem.eql(u8, key, "waiting_on")) {
                waiting = value;
                continue;
            }
            if (std.mem.eql(u8, key, "resolution")) {
                resolution = value;
                continue;
            }
            try fields.append(c.arena, .{ key, value });
        }
    }
    const key = if (parsed.get("key", "").len > 0) parsed.get("key", "") else try c.newKey("move");
    const expected = std.fmt.parseInt(i64, parsed.get("expected", "0"), 10) catch
        return errors.invalid("invalid value \"{s}\" for flag -expected", .{parsed.get("expected", "")});

    var opened = try c.bound(parsed.get("scope", ""));
    defer opened.st.close();
    const item = try work.moveWorkItem(&opened.st, c.arena, .{
        .binding = opened.b,
        .key = key,
        .id = parsed.positional[0],
        .target = target,
        .text = text,
        .waiting_on = waiting,
        .resolution = resolution,
        .closure_kind = parsed.get("closure", ""),
        .fields = fields.items,
        .expected = expected,
    }, c.nowSeconds());

    var aw = Io.Writer.Allocating.init(c.arena);
    var o = try jsonw.Obj.init(&aw.writer);
    try item.write(&o);
    try o.end();
    try c.succeedData("move", aw.written());
}

pub fn cmdTrace(c: *Cli, args: []const []const u8) !void {
    const p = try flags.parse(c.arena, args, &.{});
    if (p.positional.len != 1) return errors.invalid("usage: trace ID", .{});
    var r = try c.bound("");
    defer r.st.close();
    const t = try trace.traceEntity(&r.st, c.arena, r.b, p.positional[0]);
    try c.succeedData("trace", try compact.trace(c.arena, t));
}
