const std = @import("std");
const Io = std.Io;
const errors = @import("../errors.zig");
const timeutil = @import("../timeutil.zig");
const jsonw = @import("../json.zig");
const domain = @import("../domain.zig");
const store_mod = @import("../store/store.zig");
const directory = @import("../store/directory.zig");
const registry = @import("../store/registry.zig");
const sources = @import("../store/sources.zig");
const compact = @import("../compact.zig");
const config = @import("../config.zig");
const Store = store_mod.Store;
const Cli = @import("context.zig").Cli;
const flags = @import("flags.zig");

fn declaredScopes(c: *Cli, st: *Store) ![]const []const u8 {
    return Cli.scopeIds(c.arena, try registry.listScopes(st, c.arena));
}

pub fn cmdSource(c: *Cli, args: []const []const u8) !void {
    if (args.len == 0) return errors.invalid("usage: source add|apply|list|review|scan|delete [flags]", .{});
    const sub = args[0];
    const rest = args[1..];
    if (std.mem.eql(u8, sub, "add")) return sourceAdd(c, rest);
    if (std.mem.eql(u8, sub, "list")) return sourceList(c, rest);
    if (std.mem.eql(u8, sub, "review")) return sourceReview(c, rest);
    if (std.mem.eql(u8, sub, "scan")) return sourceScan(c, rest);
    if (std.mem.eql(u8, sub, "delete")) return sourceDelete(c, rest);
    if (std.mem.eql(u8, sub, "apply")) return sourceApply(c, rest);
    return errors.invalid("usage: source add|apply|list|review|scan|delete [flags]", .{});
}

fn sourceAdd(c: *Cli, args: []const []const u8) !void {
    const specs = [_]flags.Spec{
        .{ .name = "id", .value = true },             .{ .name = "name", .value = true },
        .{ .name = "scope", .value = true },          .{ .name = "kind", .value = true },
        .{ .name = "connector", .value = true },      .{ .name = "provider", .value = true },
        .{ .name = "connection-ref", .value = true }, .{ .name = "query", .value = true },
        .{ .name = "cadence", .value = true },
    };
    const p = try flags.parse(c.arena, args, &specs);
    const scope = p.get("scope", "");
    if (scope.len == 0) return errors.invalid("--scope is required", .{});
    var r = try c.boundOperator(c.oneScope(scope));
    defer r.st.close();
    const src = try sources.addSource(&r.st, c.arena, .{
        .binding = r.b,
        .id = p.get("id", ""),
        .name = p.get("name", ""),
        .scope = scope,
        .kind = p.get("kind", ""),
        .connector = p.get("connector", ""),
        .provider = p.get("provider", ""),
        .connection_ref = p.get("connection-ref", ""),
        .non_secret_query = p.get("query", ""),
        .cadence = p.get("cadence", ""),
    }, c.nowSeconds());
    try c.writeJson("source add", src);
}

fn sourceList(c: *Cli, args: []const []const u8) !void {
    const specs = [_]flags.Spec{ .{ .name = "all", .value = false }, .{ .name = "scope", .value = true, .multi = true } };
    const p = try flags.parse(c.arena, args, &specs);
    const explicit = p.multi.get("scope");
    if (p.has("all") and explicit != null) {
        return errors.invalid("source list takes either --all or --scope, not both", .{});
    }
    var r = try c.boundOperator(&.{});
    defer r.st.close();
    const scopes: []const []const u8 = if (explicit) |list| list.items else try declaredScopes(c, &r.st);
    const b = domain.Binding{ .profile = "operator", .actor = c.actor, .scopes = scopes };
    const list = try sources.listSources(&r.st, c.arena, b);
    var aw = Io.Writer.Allocating.init(c.arena);
    {
        var arr = try jsonw.Arr.init(&aw.writer);
        for (list) |src| {
            var o = try arr.obj();
            try src.write(&o);
            try o.end();
        }
        try arr.end();
    }
    try c.succeedData("source list", aw.written());
}

fn sourceReview(c: *Cli, args: []const []const u8) !void {
    const specs = [_]flags.Spec{
        .{ .name = "scope", .value = true }, .{ .name = "source", .value = true },
        .{ .name = "batch", .value = true }, .{ .name = "key", .value = true },
        .{ .name = "file", .value = true },  .{ .name = "full", .value = false },
    };
    const p = try flags.parse(c.arena, args, &specs);
    const file = p.get("file", "");
    if (file.len == 0) return errors.invalid("--file is required", .{});
    const raw = Io.Dir.cwd().readFileAlloc(c.io, file, c.arena, .limited(1 << 30)) catch |e|
        return errors.fail(.io_error, "read batch file: {s}", .{@errorName(e)});
    const parsed = std.json.parseFromSlice(std.json.Value, c.arena, raw, .{}) catch
        return errors.invalid("parse batch file: invalid JSON", .{});
    const batch = parsed.value;
    var source_id = p.get("source", "");
    if (source_id.len == 0) source_id = jsonw.strField(batch, "source_id") orelse "";
    var batch_id = p.get("batch", "");
    if (batch_id.len == 0) batch_id = jsonw.strField(batch, "batch_id") orelse "";
    var key = p.get("key", "");
    if (key.len == 0) key = jsonw.strField(batch, "idempotency_key") orelse "";
    if (source_id.len == 0) return errors.invalid("--source is required", .{});
    if (batch_id.len == 0) return errors.invalid("--batch is required", .{});
    if (key.len == 0) key = try c.newKey("source-review");
    var result_kind = jsonw.strField(batch, "result_kind") orelse "";
    if (result_kind.len == 0) result_kind = "reported";
    const retrieval = try domain.SourceRetrieval.fromValue(c.arena, jsonw.field(batch, "retrieval"));
    var items: std.ArrayList(domain.SourceItem) = .empty;
    if (jsonw.arrField(batch, "items")) |list| {
        for (list) |it| {
            var occurred: ?[]const u8 = null;
            if (jsonw.strField(it, "occurred_at")) |s| {
                const ts = timeutil.parseTime(s) catch return errors.invalid("source item occurred_at must be RFC3339", .{});
                var buf: [20]u8 = undefined;
                occurred = try c.arena.dupe(u8, timeutil.fmtTime(ts, &buf));
            }
            try items.append(c.arena, .{
                .external_id = jsonw.strField(it, "external_id") orelse "",
                .external_revision = jsonw.strField(it, "external_revision") orelse "",
                .original_text = jsonw.strField(it, "original_text") orelse "",
                .source_uri = jsonw.strField(it, "source_uri"),
                .occurred_at = occurred,
                .provider_metadata_summary = jsonw.strField(it, "provider_metadata_summary"),
            });
        }
    }
    var r = try c.bound(p.get("scope", ""));
    defer r.st.close();
    const out = try sources.recordSourceReview(&r.st, c.arena, .{
        .binding = r.b,
        .source_id = source_id,
        .batch_id = batch_id,
        .key = key,
        .result_kind = result_kind,
        .retrieval = retrieval,
        .items = items.items,
    }, c.nowSeconds());
    try c.succeedData("source review", try compact.sourceReview(c.arena, out, p.has("full")));
}

fn sourceScan(c: *Cli, args: []const []const u8) !void {
    const specs = [_]flags.Spec{
        .{ .name = "scope", .value = true }, .{ .name = "id", .value = true },
        .{ .name = "key", .value = true },   .{ .name = "full", .value = false },
    };
    const p = try flags.parse(c.arena, args, &specs);
    if (p.positional.len != 0) return errors.invalid("usage: source scan --id ID [flags]", .{});
    const id = p.get("id", "");
    if (id.len == 0) return errors.invalid("--id is required", .{});
    var r = try c.bound(p.get("scope", ""));
    defer r.st.close();
    const out = try directory.scanDirectory(&r.st, c.arena, c.io, r.b, id, p.get("key", ""), c.nowSeconds());
    try c.succeedData("source scan", try compact.sourceReview(c.arena, out, p.has("full")));
}

fn sourceDelete(c: *Cli, args: []const []const u8) !void {
    const specs = [_]flags.Spec{.{ .name = "id", .value = true }};
    const p = try flags.parse(c.arena, args, &specs);
    if (p.positional.len != 0) return errors.invalid("usage: source delete --id ID", .{});
    const id = p.get("id", "");
    if (id.len == 0) return errors.invalid("--id is required", .{});
    var r = try c.boundOperator(&.{});
    defer r.st.close();
    const scopes = try declaredScopes(c, &r.st);
    const b = domain.Binding{ .profile = "operator", .actor = c.actor, .scopes = scopes };
    const src = try sources.deleteSource(&r.st, c.arena, b, id, "", c.nowSeconds());
    try c.writeJson("source delete", src);
}

fn sourceApply(c: *Cli, args: []const []const u8) !void {
    const specs = [_]flags.Spec{.{ .name = "file", .value = true }};
    const p = try flags.parse(c.arena, args, &specs);
    const path = blk: {
        if (c.workspace != null and p.has("file")) return errors.invalid("--workspace uses the profile's sources.json", .{});
        if (p.has("file")) break :blk p.get("file", "");
        if (c.sources_path) |v| break :blk v;
        break :blk try std.fmt.allocPrint(c.arena, "{s}/.ztd/sources.json", .{c.home orelse ""});
    };
    if (c.workspace != null) _ = try config.exists(c.io, path);
    const raw = Io.Dir.cwd().readFileAlloc(c.io, path, c.arena, .limited(1 << 20)) catch |e|
        return errors.fail(.io_error, "read source configuration: {s}", .{@errorName(e)});
    const parsed = std.json.parseFromSlice(std.json.Value, c.arena, raw, .{}) catch
        return errors.invalid("parse source configuration: invalid JSON", .{});
    if (parsed.value != .object) return errors.invalid("parse source configuration: expected an object", .{});
    const list_val = jsonw.field(parsed.value, "sources") orelse
        return errors.invalid("parse source configuration: missing sources", .{});
    if (list_val != .array) return errors.invalid("parse source configuration: sources must be an array", .{});
    const entries = list_val.array.items;

    var scopes: std.ArrayList([]const u8) = .empty;
    for (entries) |e| {
        const sc = jsonw.strField(e, "scope") orelse "";
        if (sc.len == 0) continue;
        var seen = false;
        for (scopes.items) |s| {
            if (std.mem.eql(u8, s, sc)) {
                seen = true;
                break;
            }
        }
        if (!seen) try scopes.append(c.arena, sc);
    }

    var r = try c.boundOperator(scopes.items);
    defer r.st.close();
    const declared = try registry.listScopes(&r.st, c.arena);
    for (scopes.items) |sc| {
        var ok = false;
        for (declared) |d| {
            if (std.mem.eql(u8, d.id, sc)) {
                ok = true;
                break;
            }
        }
        if (!ok) return errors.invalid("unknown scope reference {s}", .{sc});
    }

    var cmds: std.ArrayList(sources.SourceCmd) = .empty;
    for (entries) |e| {
        try cmds.append(c.arena, .{
            .binding = r.b,
            .id = jsonw.strField(e, "id") orelse "",
            .name = jsonw.strField(e, "name") orelse "",
            .scope = jsonw.strField(e, "scope") orelse "",
            .kind = jsonw.strField(e, "kind") orelse "",
            .connector = jsonw.strField(e, "connector") orelse "",
            .provider = jsonw.strField(e, "provider") orelse "",
            .connection_ref = jsonw.strField(e, "connection_ref") orelse "",
            .non_secret_query = jsonw.strField(e, "non_secret_query") orelse "",
            .cadence = jsonw.strField(e, "cadence") orelse "",
        });
    }
    const out = try sources.applySources(&r.st, c.arena, cmds.items, c.nowSeconds());
    var aw = Io.Writer.Allocating.init(c.arena);
    var arr = try jsonw.Arr.init(&aw.writer);
    for (out) |src| {
        var o = try arr.obj();
        try src.write(&o);
        try o.end();
    }
    try arr.end();
    try c.succeedData("source apply", aw.written());
}
