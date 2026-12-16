const std = @import("std");
const Io = std.Io;
const errors = @import("../errors.zig");
const timeutil = @import("../timeutil.zig");
const jsonw = @import("../json.zig");
const domain = @import("../domain.zig");
const compact = @import("../compact.zig");
const documents = @import("../store/documents.zig");
const trace = @import("../store/trace.zig");
const doc = @import("../docs.zig");
const Cli = @import("context.zig").Cli;
const flags = @import("flags.zig");

pub fn cmdDoc(c: *Cli, args: []const []const u8) !void {
    if (args.len == 0) return errors.invalid("usage: doc put|get|list|search|related|log|lint|archive [flags]", .{});
    const sub = args[0];
    const rest = args[1..];
    if (std.mem.eql(u8, sub, "put")) return docPut(c, rest);
    if (std.mem.eql(u8, sub, "get")) return docGet(c, rest);
    if (std.mem.eql(u8, sub, "list")) return docList(c, rest);
    if (std.mem.eql(u8, sub, "search")) return docSearch(c, rest);
    if (std.mem.eql(u8, sub, "related")) return docRelated(c, rest);
    if (std.mem.eql(u8, sub, "log")) return docLog(c, rest);
    if (std.mem.eql(u8, sub, "lint")) return docLint(c, rest);
    if (std.mem.eql(u8, sub, "archive")) return docArchive(c, rest);
    if (std.mem.eql(u8, sub, "supersede")) return docSupersede(c, rest);
    return errors.invalid("usage: doc put|get|list|search|related|log|lint|archive [flags]", .{});
}

fn docPut(c: *Cli, args: []const []const u8) !void {
    const specs = [_]flags.Spec{
        .{ .name = "scope", .value = true },       .{ .name = "kind", .value = true },
        .{ .name = "slug", .value = true },        .{ .name = "title", .value = true },
        .{ .name = "body", .value = true },        .{ .name = "file", .value = true },
        .{ .name = "status", .value = true },      .{ .name = "expected", .value = true },
        .{ .name = "record-kind", .value = true }, .{ .name = "rationale", .value = true },
        .{ .name = "options", .value = true },     .{ .name = "evidence", .value = true, .multi = true },
        .{ .name = "approved-by", .value = true }, .{ .name = "valid-from", .value = true },
    };
    const p = try flags.parse(c.arena, args, &specs);
    if (p.positional.len != 0) return errors.invalid("usage: doc put --kind K --slug S [flags]", .{});
    const kind = p.get("kind", "");
    const slug = p.get("slug", "");
    if (kind.len == 0) return errors.invalid("--kind is required", .{});
    if (slug.len == 0) return errors.invalid("--slug is required", .{});
    if (p.has("body") and p.has("file")) return errors.invalid("--body and --file are mutually exclusive", .{});
    var body = p.get("body", "");
    if (p.has("file")) body = try c.readBodyFile(p.get("file", ""));
    const expected = try flags.intFlag("expected", p.get("expected", "0"));
    var r = try c.bound(p.get("scope", ""));
    defer r.st.close();
    const out = try documents.putDocument(&r.st, c.arena, .{
        .binding = r.b,
        .scope = p.get("scope", ""),
        .kind = kind,
        .slug = slug,
        .title = p.get("title", slug),
        .body = body,
        .status = p.get("status", "draft"),
        .expected = expected,
        .record_kind = p.get("record-kind", ""),
        .rationale = p.get("rationale", ""),
        .options_json = p.get("options", ""),
        .evidence = if (p.multi.get("evidence")) |ev| ev.items else &.{},
        .approved_by = p.get("approved-by", ""),
        .valid_from = p.get("valid-from", ""),
    }, c.nowSeconds());
    try c.writeJson("doc put", out);
}

fn docGet(c: *Cli, args: []const []const u8) !void {
    const specs = [_]flags.Spec{
        .{ .name = "scope", .value = true },
        .{ .name = "kind", .value = true },
        .{ .name = "slug", .value = true },
    };
    const p = try flags.parse(c.arena, args, &specs);
    if (p.positional.len != 0) return errors.invalid("usage: doc get --kind K --slug S [--scope X]", .{});
    const kind = p.get("kind", "");
    const slug = p.get("slug", "");
    if (kind.len == 0) return errors.invalid("--kind is required", .{});
    if (slug.len == 0) return errors.invalid("--slug is required", .{});
    var r = try c.bound(p.get("scope", ""));
    defer r.st.close();
    const out = try documents.getDocument(&r.st, c.arena, r.b, kind, slug, p.get("scope", ""));
    try c.writeJson("doc get", out);
}

fn writeDocuments(c: *Cli, command: []const u8, items: []const domain.Document) !void {
    var aw = Io.Writer.Allocating.init(c.arena);
    var arr = try jsonw.Arr.init(&aw.writer);
    for (items) |d| {
        var o = try arr.obj();
        try d.write(&o);
        try o.end();
    }
    try arr.end();
    try c.succeedData(command, aw.written());
}

fn docList(c: *Cli, args: []const []const u8) !void {
    const specs = [_]flags.Spec{ .{ .name = "scope", .value = true }, .{ .name = "kind", .value = true } };
    const p = try flags.parse(c.arena, args, &specs);
    if (p.positional.len != 0) return errors.invalid("usage: doc list [--kind K] [--scope X]", .{});
    var r = try c.bound(p.get("scope", ""));
    defer r.st.close();
    const items = try documents.listDocuments(&r.st, c.arena, r.b, p.get("kind", ""));
    try writeDocuments(c, "doc list", items);
}

fn docSearch(c: *Cli, args: []const []const u8) !void {
    const specs = [_]flags.Spec{
        .{ .name = "scope", .value = true },       .{ .name = "query", .value = true },
        .{ .name = "kind", .value = true },        .{ .name = "limit", .value = true },
        .{ .name = "record-kind", .value = true },
    };
    const p = try flags.parse(c.arena, args, &specs);
    if (p.positional.len != 0) return errors.invalid("usage: doc search --query Q [--kind K] [--scope X] [--limit N]", .{});
    const query = std.mem.trim(u8, p.get("query", ""), " \t\n\r\x0b\x0c");
    if (query.len == 0) return errors.invalid("--query is required", .{});
    const limit = try flags.intFlag("limit", p.get("limit", "10"));
    var r = try c.bound(p.get("scope", ""));
    defer r.st.close();
    const hits = try documents.searchDocumentsBy(&r.st, c.arena, r.b, query, p.get("kind", ""), p.get("record-kind", ""), limit);
    // The CLI keeps its v2 array shape, so over-cap results drop trailing hits
    // and say so on stderr; shortcuts: no `omitted` field in the array, add one
    // by moving `doc search` to the object shape the MCP tool already uses.
    var shown = hits.len;
    while (true) {
        var aw = Io.Writer.Allocating.init(c.arena);
        var arr = try jsonw.Arr.init(&aw.writer);
        for (hits[0..shown]) |h| {
            var o = try arr.obj();
            var inner = try o.obj("document");
            try h.document.write(&inner);
            try inner.end();
            try o.float("rank", h.rank);
            try o.str("snippet", h.snippet);
            try o.end();
        }
        try arr.end();
        if (aw.written().len <= compact.doc_search_cap or shown <= 1) {
            if (shown < hits.len) {
                try c.err.print("doc search: showing {d} of {d} hits to stay under the {d}-byte cap\n", .{ shown, hits.len, compact.doc_search_cap });
            }
            return c.succeedData("doc search", aw.written());
        }
        shown -= 1;
    }
}

fn docRelated(c: *Cli, args: []const []const u8) !void {
    const specs = [_]flags.Spec{
        .{ .name = "scope", .value = true },
        .{ .name = "kind", .value = true },
        .{ .name = "slug", .value = true },
    };
    const p = try flags.parse(c.arena, args, &specs);
    if (p.positional.len != 0) return errors.invalid("usage: doc related --kind K --slug S [--scope X]", .{});
    const kind = p.get("kind", "");
    const slug = p.get("slug", "");
    if (kind.len == 0) return errors.invalid("--kind is required", .{});
    if (slug.len == 0) return errors.invalid("--slug is required", .{});
    var r = try c.bound(p.get("scope", ""));
    defer r.st.close();
    const source = try documents.getDocument(&r.st, c.arena, r.b, kind, slug, p.get("scope", ""));
    const all = try documents.listDocuments(&r.st, c.arena, r.b, "");
    const rel = try doc.relatedDocuments(c.arena, all, source);
    const edges = try trace.externalEdges(&r.st, c.arena, r.b, source.id);
    var aw = Io.Writer.Allocating.init(c.arena);
    var o = try jsonw.Obj.init(&aw.writer);
    try doc.writeRelations(&o, rel);
    // v3: non-document edges. Omitted when empty so v2 goldens stay identical.
    if (edges.len > 0) {
        var arr = try o.arr("links");
        for (edges) |e| {
            var item = try arr.obj();
            try item.str("relation", e.relation);
            try item.str("from_type", e.from_type);
            try item.str("from_id", e.from_id);
            try item.str("to_type", e.to_type);
            try item.str("to_id", e.to_id);
            try item.end();
        }
        try arr.end();
    }
    try o.end();
    try c.succeedData("doc related", aw.written());
}

fn docLog(c: *Cli, args: []const []const u8) !void {
    const specs = [_]flags.Spec{
        .{ .name = "scope", .value = true }, .{ .name = "kind", .value = true },
        .{ .name = "slug", .value = true },  .{ .name = "limit", .value = true },
    };
    const p = try flags.parse(c.arena, args, &specs);
    if (p.positional.len != 0) return errors.invalid("usage: doc log [--scope X] [--kind K] [--slug S] [--limit N]", .{});
    const limit = try flags.intFlag("limit", p.get("limit", "50"));
    var r = try c.bound(p.get("scope", ""));
    defer r.st.close();
    const entries = try documents.listDocumentHistory(&r.st, c.arena, r.b, p.get("kind", ""), p.get("slug", ""), limit);
    var aw = Io.Writer.Allocating.init(c.arena);
    var arr = try jsonw.Arr.init(&aw.writer);
    for (entries) |e| {
        var o = try arr.obj();
        try o.int("seq", e.seq);
        try o.str("event", e.event);
        try o.int("revision", e.revision);
        try o.str("created_at", e.created_at);
        try o.str("scope", e.scope);
        try o.str("kind", e.kind);
        try o.str("slug", e.slug);
        try o.end();
    }
    try arr.end();
    try c.succeedData("doc log", aw.written());
}

fn docLint(c: *Cli, args: []const []const u8) !void {
    const specs = [_]flags.Spec{ .{ .name = "scope", .value = true }, .{ .name = "strict", .value = false } };
    const p = try flags.parse(c.arena, args, &specs);
    if (p.positional.len != 0) return errors.invalid("usage: doc lint [--scope X] [--strict]", .{});
    var r = try c.bound(p.get("scope", ""));
    defer r.st.close();
    const all = try documents.listDocuments(&r.st, c.arena, r.b, "");
    const report = try doc.lintDocuments(c.arena, all);
    var aw = Io.Writer.Allocating.init(c.arena);
    var o = try jsonw.Obj.init(&aw.writer);
    try doc.writeReport(&o, report);
    try o.end();
    const strict = p.has("strict");
    if (report.errors.len > 0) {
        const detail = try std.fmt.allocPrint(c.arena, "doc lint reported {d} error(s)", .{report.errors.len});
        return c.fail("doc lint", .conflict, detail, aw.written());
    }
    if (strict and report.warnings.len > 0) {
        const detail = try std.fmt.allocPrint(c.arena, "doc lint reported {d} warning(s) in strict mode", .{report.warnings.len});
        return c.fail("doc lint", .conflict, detail, aw.written());
    }
    try c.succeedData("doc lint", aw.written());
}

fn docArchive(c: *Cli, args: []const []const u8) !void {
    const specs = [_]flags.Spec{
        .{ .name = "scope", .value = true },    .{ .name = "slug", .value = true },
        .{ .name = "title", .value = true },    .{ .name = "question", .value = true },
        .{ .name = "body", .value = true },     .{ .name = "file", .value = true },
        .{ .name = "expected", .value = true },
    };
    const p = try flags.parse(c.arena, args, &specs);
    if (p.positional.len != 0) return errors.invalid("usage: doc archive --slug S [flags]", .{});
    const raw_slug = p.get("slug", "");
    if (raw_slug.len == 0) return errors.invalid("--slug is required", .{});
    if (p.has("body") and p.has("file")) return errors.invalid("--body and --file are mutually exclusive", .{});
    var body = p.get("body", "");
    if (p.has("file")) body = try c.readBodyFile(p.get("file", ""));
    const bare = if (std.mem.startsWith(u8, raw_slug, "answers/")) raw_slug["answers/".len..] else raw_slug;
    const slug = try std.fmt.allocPrint(c.arena, "answers/{s}", .{bare});
    var title = p.get("title", "");
    if (title.len == 0) title = slug;
    const question = std.mem.trim(u8, p.get("question", ""), " \t\n\r\x0b\x0c");
    if (question.len > 0) {
        const buf: [10]u8 = undefined;
        var day_buf = buf;
        body = try std.fmt.allocPrint(c.arena, "# {s}\n\nQuestion: {s}\nArchived: {s}\n\n{s}", .{
            title, question, timeutil.localDate(c.nowSeconds(), &day_buf), body,
        });
    }
    const expected = try flags.intFlag("expected", p.get("expected", "0"));
    var r = try c.bound(p.get("scope", ""));
    defer r.st.close();
    const out = try documents.putDocument(&r.st, c.arena, .{
        .binding = r.b,
        .scope = p.get("scope", ""),
        .kind = "knowledge",
        .slug = slug,
        .title = title,
        .body = body,
        .status = "draft",
        .expected = expected,
    }, c.nowSeconds());
    try c.writeJson("doc archive", out);
}

fn docSupersede(c: *Cli, args: []const []const u8) !void {
    const specs = [_]flags.Spec{
        .{ .name = "scope", .value = true },
        .{ .name = "kind", .value = true },
    };
    const p = try flags.parse(c.arena, args, &specs);
    if (p.positional.len != 2) return errors.invalid("usage: doc supersede OLD NEW [--kind K] [--scope X]", .{});
    const kind = p.get("kind", "knowledge");
    var r = try c.bound(p.get("scope", ""));
    defer r.st.close();
    const out = try documents.supersedeDocument(
        &r.st,
        c.arena,
        r.b,
        kind,
        p.get("scope", ""),
        p.positional[0],
        p.positional[1],
        c.nowSeconds(),
    );
    try c.writeJson("doc supersede", out);
}
