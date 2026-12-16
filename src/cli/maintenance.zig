const std = @import("std");
const Io = std.Io;
const errors = @import("../errors.zig");
const jsonw = @import("../json.zig");
const domain = @import("../domain.zig");
const store_mod = @import("../store/store.zig");
const backup = @import("../store/backup.zig");
const check = @import("../store/check.zig");
const registry = @import("../store/registry.zig");
const version = @import("../version.zig").version;
const install_mod = @import("../install.zig");
const config = @import("../config.zig");
const Store = store_mod.Store;
const Cli = @import("context.zig").Cli;
const flags = @import("flags.zig");

pub fn cmdCheck(c: *Cli, args: []const []const u8) !void {
    const specs = [_]flags.Spec{ .{ .name = "scope", .value = true }, .{ .name = "bindings", .value = false } };
    const p = try flags.parse(c.arena, args, &specs);
    if (p.positional.len != 0) return errors.invalid("usage: check [--scope S] [--bindings]", .{});
    const scope = p.get("scope", "");
    if (p.has("bindings")) {
        if (c.workspace == null) return checkBindings(c);
        var opened = try c.bound(scope);
        defer opened.st.close();
        return c.succeedData("check", "{\"ok\":true}");
    }
    var aw = Io.Writer.Allocating.init(c.arena);
    var o = try jsonw.Obj.init(&aw.writer);
    if (scope.len > 0) {
        var opened = try c.bound(scope);
        defer opened.st.close();
        const report = try check.runCheck(&opened.st, c.arena, opened.b);
        try o.boolean("ok", report.ok);
        if (report.errors.len > 0) try Cli.writeStringArray(&o, "errors", report.errors);
    } else {
        var opened = try c.openStore();
        defer opened.close();
        const report = try check.runCheck(&opened, c.arena, null);
        try o.boolean("ok", report.ok);
        if (report.errors.len > 0) try Cli.writeStringArray(&o, "errors", report.errors);
    }
    try o.end();
    return c.succeedData("check", aw.written());
}

fn checkBindings(c: *Cli) !void {
    const raw = Io.Dir.cwd().readFileAlloc(c.io, ".ztd.json", c.arena, .limited(1 << 20)) catch |e| switch (e) {
        error.FileNotFound => return errors.invalid(".ztd.json not found", .{}),
        else => return errors.fail(.io_error, "read .ztd.json: {s}", .{@errorName(e)}),
    };
    const parsed = std.json.parseFromSlice(std.json.Value, c.arena, raw, .{}) catch
        return errors.invalid(".ztd.json is not valid JSON", .{});
    const hint = switch (parsed.value) {
        .object => |obj| obj,
        else => return errors.invalid(".ztd.json must be a JSON object", .{}),
    };
    for (hint.keys()) |key| {
        if (!std.mem.eql(u8, key, "context") and !std.mem.eql(u8, key, "client") and !std.mem.eql(u8, key, "project")) {
            return errors.invalid(".ztd.json has unexpected field \"{s}\" (want context, client, project)", .{key});
        }
    }
    const context_val = try hintField(hint, "context", true);
    const client_val = try hintField(hint, "client", false);
    const project_val = try hintField(hint, "project", true);

    var scopes: []const domain.Scope = &.{};
    var st_val: Store = undefined;
    var have_store = false;
    defer if (have_store) st_val.close();
    if (Io.Dir.cwd().access(c.io, c.db, .{})) |_| {
        st_val = try c.openStore();
        have_store = true;
        scopes = try registry.listScopes(&st_val, c.arena);
    } else |_| {}

    var resolved: ?[]const u8 = null;
    for (scopes) |sc| {
        if (std.mem.eql(u8, sc.id, context_val)) resolved = sc.id;
    }
    if (resolved == null and client_val.len > 0) {
        const client_scope = try std.fmt.allocPrint(c.arena, "client:{s}", .{client_val});
        for (scopes) |sc| {
            if (std.mem.eql(u8, sc.id, client_scope)) resolved = sc.id;
        }
    }
    if (resolved == null) {
        for (scopes) |sc| {
            if (std.mem.eql(u8, sc.id, "personal")) resolved = sc.id;
        }
    }
    const scope_id = resolved orelse
        return errors.invalid("no scope matches .ztd.json (context \"{s}\", client \"{s}\")", .{ context_val, client_val });
    if (!have_store) return errors.fail(.not_found, "project {s} not found", .{project_val});
    const project = try registry.getProject(&st_val, c.arena, .{
        .profile = c.profile(),
        .actor = c.actor,
        .scopes = c.oneScope(scope_id),
    }, project_val);

    var aw = Io.Writer.Allocating.init(c.arena);
    var o = try jsonw.Obj.init(&aw.writer);
    var binding_aw = Io.Writer.Allocating.init(c.arena);
    try jsonw.writeValue(c.arena, &binding_aw.writer, .{ .object = hint });
    try o.raw("binding", binding_aw.written());
    try o.boolean("ok", true);
    try o.str("project", project.id);
    try o.str("scope", scope_id);
    try o.end();
    try c.succeedData("check", aw.written());
}

fn hintField(hint: std.json.ObjectMap, name: []const u8, required: bool) ![]const u8 {
    const v = hint.get(name) orelse {
        if (required) return errors.invalid(".ztd.json is missing \"{s}\"", .{name});
        return "";
    };
    const s = switch (v) {
        .string => |sv| sv,
        else => return errors.invalid(".ztd.json field \"{s}\" must be a string", .{name}),
    };
    if (required and std.mem.trim(u8, s, " \t\n\r\x0b\x0c").len == 0) {
        return errors.invalid(".ztd.json field \"{s}\" must be non-empty", .{name});
    }
    return s;
}

fn pathEnvelope(c: *Cli, command: []const u8, path: []const u8) !void {
    var aw = Io.Writer.Allocating.init(c.arena);
    var o = try jsonw.Obj.init(&aw.writer);
    try o.str("path", path);
    try o.end();
    try c.succeedData(command, aw.written());
}

pub fn cmdBackup(c: *Cli, command: []const u8, args: []const []const u8) !void {
    const specs = [_]flags.Spec{.{ .name = "out", .value = true }};
    const p = try flags.parse(c.arena, args, &specs);
    if (p.positional.len != 0) return errors.invalid("unexpected argument to {s}", .{command});
    var out = p.get("out", "");
    if (c.workspace == null and out.len == 0) return errors.invalid("--out is required", .{});
    if (c.workspace != null and p.has("out")) return errors.invalid("--workspace writes to the profile's backups directory; omit --out", .{});

    var st = try c.openStore();
    defer st.close();
    const snapshot = std.mem.eql(u8, command, "snapshot");
    if (c.workspace != null) {
        const dir = try std.fs.path.join(c.arena, &.{ parentOf(c.db), "backups" });
        try config.ensureDirectory(c.io, dir, true);
        const name = try std.fmt.allocPrint(c.arena, "ztd-{d}.{s}", .{ Io.Timestamp.now(c.io, .real).nanoseconds, if (snapshot) "db" else "json" });
        out = try std.fs.path.join(c.arena, &.{ dir, name });
    }
    if (snapshot) {
        _ = try backup.snapshot(&st, c.arena, c.io, out);
    } else {
        try checkExportDestination(c, out);
        try backup.exportTo(&st, c.arena, c.io, out);
    }
    try pathEnvelope(c, command, out);
}

fn checkExportDestination(c: *Cli, out: []const u8) !void {
    const db_path = Io.Dir.cwd().realPathFileAlloc(c.io, c.db, c.arena) catch |e|
        return errors.fail(.io_error, "resolve database: {s}", .{@errorName(e)});
    for ([_][]const u8{ "-wal", "-shm", "-journal" }) |suffix| {
        if (out.len <= suffix.len or !std.ascii.eqlIgnoreCase(out[out.len - suffix.len ..], suffix)) continue;
        // Resolve the database part of the name, even if its sidecar does not
        // yet exist. The filesystem handles case and symlink aliases.
        const base = Io.Dir.cwd().realPathFileAlloc(c.io, out[0 .. out.len - suffix.len], c.arena) catch |e| switch (e) {
            error.FileNotFound => continue,
            else => return errors.fail(.io_error, "resolve export destination: {s}", .{@errorName(e)}),
        };
        if (std.mem.eql(u8, base, db_path))
            return errors.fail(.destination_not_empty, "export destination is reserved for the database", .{});
    }
}

fn lessCount(_: void, x: backup.TableCount, y: backup.TableCount) bool {
    return std.mem.order(u8, x.name, y.name) == .lt;
}

pub fn cmdRestore(c: *Cli, args: []const []const u8) !void {
    const specs = [_]flags.Spec{.{ .name = "from", .value = true }};
    const p = try flags.parse(c.arena, args, &specs);
    const from = p.get("from", "");
    if (from.len == 0) return errors.invalid("--from is required", .{});
    var st = try c.openStore();
    defer st.close();
    const counts = try backup.restoreFrom(&st, c.arena, c.io, from, c.workspace);
    const sorted = try c.arena.dupe(backup.TableCount, counts);
    std.mem.sort(backup.TableCount, sorted, {}, lessCount);
    var aw = Io.Writer.Allocating.init(c.arena);
    var o = try jsonw.Obj.init(&aw.writer);
    var tables = try o.obj("tables");
    for (sorted) |tc| try tables.int(tc.name, tc.count);
    try tables.end();
    try o.end();
    try c.succeedData("restore", aw.written());
}

pub fn cmdRecover(c: *Cli, args: []const []const u8) !void {
    if (args.len != 0) return errors.invalid("usage: recover", .{});
    var aw = Io.Writer.Allocating.init(c.arena);
    var o = try jsonw.Obj.init(&aw.writer);
    try o.boolean("recovered", false);
    try o.end();
    try c.succeedData("recover", aw.written());
}

pub fn cmdInstall(c: *Cli, args: []const []const u8) !void {
    const use_line = "usage: install opencode|templates [--dry-run]";
    if (args.len == 0) return errors.invalid(use_line, .{});
    const target = args[0];
    const specs = [_]flags.Spec{.{ .name = "dry-run", .value = false }};
    const p = try flags.parse(c.arena, args[1..], &specs);
    if (p.positional.len != 0) return errors.invalid(use_line, .{});
    var cfg = install_mod.Config{ .prefix = "", .root = "", .version = version, .dry_run = p.has("dry-run") };
    if (std.mem.eql(u8, target, "opencode")) {
        const home = c.home orelse return errors.fail(.io_error, "resolve home directory: not set", .{});
        cfg.prefix = "integrations/opencode";
        cfg.root = try std.fmt.allocPrint(c.arena, "{s}/.config/opencode", .{home});
    } else if (std.mem.eql(u8, target, "templates")) {
        cfg.prefix = "method";
        cfg.root = parentOf(c.db);
        cfg.require_root = true;
    } else {
        return errors.invalid(use_line, .{});
    }
    const report = install_mod.run(c.arena, c.io, cfg) catch |e| switch (e) {
        error.Ztd => return e,
        else => return errors.fail(.io_error, "install: {s}", .{@errorName(e)}),
    };
    if (report.conflicts.len > 0) {
        var aw = Io.Writer.Allocating.init(c.arena);
        var o = try jsonw.Obj.init(&aw.writer);
        try report.write(&o);
        try o.end();
        return c.fail("install", .conflict, try std.fmt.allocPrint(c.arena, "install aborted, no files written:\n{s}", .{try std.mem.join(c.arena, "\n", report.conflicts)}), aw.written());
    }
    if (!c.json) {
        var buf: [128]u8 = undefined;
        const summary = try std.fmt.bufPrint(&buf, "installed {d}, updated {d}, unchanged {d}{s}", .{
            report.installed,                                       report.updated, report.unchanged,
            if (cfg.dry_run) " (dry run, nothing written)" else "",
        });
        return c.succeedData("install", try quoteJson(c.arena, summary));
    }
    return c.writeJson("install", report);
}

fn parentOf(path: []const u8) []const u8 {
    return std.fs.path.dirname(path) orelse path;
}

fn quoteJson(a: std.mem.Allocator, s: []const u8) ![]const u8 {
    var aw = Io.Writer.Allocating.init(a);
    try jsonw.writeString(&aw.writer, s);
    return aw.written();
}
