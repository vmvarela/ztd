const std = @import("std");
const Io = std.Io;
const errors = @import("../errors.zig");
const jsonw = @import("../json.zig");
const domain = @import("../domain.zig");
const registry = @import("../store/registry.zig");
const shared = @import("../store/shared.zig");
const binding = @import("../binding.zig");
const Cli = @import("context.zig").Cli;
const flags = @import("flags.zig");

fn parseScopeDecl(raw: []const u8) !registry.ScopeCmd {
    if (shared.trimmed(raw).len == 0) return errors.invalid("scope declaration is empty", .{});
    var id: ?[]const u8 = null;
    var kind: ?[]const u8 = null;
    var name: []const u8 = "";
    var it = std.mem.splitScalar(u8, raw, ',');
    while (it.next()) |part| {
        const eq = std.mem.indexOfScalar(u8, part, '=') orelse
            return errors.invalid("scope declaration \"{s}\": every field must be key=value", .{raw});
        const key = shared.trimmed(part[0..eq]);
        const value = shared.trimmed(part[eq + 1 ..]);
        if (key.len == 0 or value.len == 0) {
            return errors.invalid("scope declaration \"{s}\": every field must be key=value", .{raw});
        }
        if (std.mem.eql(u8, key, "id")) {
            if (id != null) return errors.invalid("scope declaration \"{s}\": duplicate field \"id\"", .{raw});
            id = value;
        } else if (std.mem.eql(u8, key, "kind")) {
            if (kind != null) return errors.invalid("scope declaration \"{s}\": duplicate field \"kind\"", .{raw});
            kind = value;
        } else if (std.mem.eql(u8, key, "name")) {
            if (name.len > 0) return errors.invalid("scope declaration \"{s}\": duplicate field \"name\"", .{raw});
            name = value;
        } else {
            return errors.invalid("scope declaration \"{s}\": unknown field \"{s}\"", .{ raw, key });
        }
    }
    const cmd = registry.ScopeCmd{ .id = id orelse "", .kind = kind orelse "", .name = name };
    try registry.validateScopeCmd(cmd.id, cmd.kind);
    return cmd;
}

pub fn cmdInit(c: *Cli, args: []const []const u8) !void {
    const specs = [_]flags.Spec{
        .{ .name = "scope", .value = true, .multi = true },
        .{ .name = "actor", .value = true },
        .{ .name = "non-interactive", .value = false },
    };
    var parsed = try flags.parse(c.arena, args, &specs);
    if (parsed.positional.len != 0) return errors.invalid("init takes no positional arguments", .{});
    if (parsed.get("actor", "").len > 0) c.actor = parsed.get("actor", "");
    const raw_scopes = parsed.multi.get("scope");

    var scopes = std.ArrayList(registry.ScopeCmd).empty;
    if (raw_scopes) |list| {
        for (list.items) |raw| try scopes.append(c.arena, try parseScopeDecl(raw));
    }
    // shortcut: the interactive prompt is not ported; a bare init without a
    // terminal (or with --non-interactive) fails exactly like the script path.
    _ = parsed.has("non-interactive");
    if (scopes.items.len == 0) {
        return errors.invalid("init needs at least one scope declaration (pass --scope id=...,kind=...)", .{});
    }
    if (c.actor.len == 0) return errors.invalid("actor is required", .{});

    var ids = std.ArrayList([]const u8).empty;
    for (scopes.items) |s| try ids.append(c.arena, s.id);
    var profiles = [_]registry.ProfileCmd{.{
        .id = c.profile(),
        .kind = "personal",
        .actor = c.actor,
        .scopes = ids.items,
    }};

    var st = try c.openStore();
    defer st.close();
    const res = try registry.applyConfig(&st, c.arena, scopes.items, &profiles, c.nowSeconds());

    var aw = Io.Writer.Allocating.init(c.arena);
    var o = try jsonw.Obj.init(&aw.writer);
    // Go marshals the init map with sorted keys.
    try o.str("actor", c.actor);
    try o.str("database", c.db);
    try writeEntries(&o, "profiles", res.profiles);
    try writeEntries(&o, "scopes", res.scopes);
    try o.end();
    try c.succeedData("init", aw.written());
}

fn writeEntries(o: *jsonw.Obj, name: []const u8, entries: []domain.ConfigEntry) !void {
    var arr = try o.arr(name);
    for (entries) |e| {
        var obj = try arr.obj();
        try obj.str("id", e.id);
        try obj.boolean("existed", e.existed);
        try obj.end();
    }
    try arr.end();
}

pub fn cmdStatus(c: *Cli, args: []const []const u8) !void {
    const parsed = try flags.parse(c.arena, args, &.{});
    if (parsed.positional.len != 0) return errors.invalid("usage: status", .{});

    const hint = if (c.workspace == null) binding.readHint(c.arena, c.io) else null;
    var scopes: []domain.Scope = &.{};
    var effective: []const []const u8 = &.{};
    const db_exists = if (c.workspace != null) true else blk: {
        _ = Io.Dir.cwd().statFile(c.io, c.db, .{}) catch break :blk false;
        break :blk true;
    };
    if (db_exists) {
        var st = try c.openStore();
        defer st.close();
        scopes = try registry.listScopes(&st, c.arena);
        const owned = registry.profileScopes(&st, c.arena, c.profile()) catch |e| blk: {
            if (e == error.Ztd and errors.getFamily() == .not_found) break :blk &.{};
            return e;
        };
        effective = try binding.resolve(c.arena, c.ztd_scopes, hint, owned, scopes, &.{});
    }

    var aw = Io.Writer.Allocating.init(c.arena);
    var o = try jsonw.Obj.init(&aw.writer);
    try o.str("database", c.db);
    try o.str("profile", c.profile());
    try o.str("actor", c.actor);
    try Cli.writeStringArray(&o, "scopes", try Cli.scopeIds(c.arena, scopes));
    try Cli.writeStringArray(&o, "effective_scopes", effective);
    if (hint) |h| {
        try o.raw("binding", h.json);
        if (h.warning.len > 0) try o.str("warning", h.warning);
    }
    try o.end();
    try c.succeedData("status", aw.written());
}

test "scope declarations parse id and kind" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const cmd = try parseScopeDecl("id=personal,kind=personal");
    try std.testing.expectEqualStrings("personal", cmd.id);
    try std.testing.expectEqualStrings("personal", cmd.kind);
    try std.testing.expectError(error.Ztd, parseScopeDecl("id=Bad,kind=personal"));
}

pub fn cmdScope(c: *Cli, args: []const []const u8) !void {
    const use_line = "usage: scope add --id ID --kind KIND [--name NAME] | scope list";
    if (args.len == 0) return errors.invalid(use_line, .{});
    const sub = args[0];
    if (std.mem.eql(u8, sub, "add")) {
        const specs = [_]flags.Spec{
            .{ .name = "id", .value = true },
            .{ .name = "kind", .value = true },
            .{ .name = "name", .value = true },
        };
        const p = try flags.parse(c.arena, args[1..], &specs);
        if (p.positional.len != 0) return errors.invalid("usage: scope add --id ID --kind KIND [--name NAME]", .{});
        var st = try c.openStore();
        defer st.close();
        const out = try registry.addScope(&st, c.arena, .{
            .id = p.get("id", ""),
            .kind = p.get("kind", ""),
            .name = p.get("name", ""),
        }, c.nowSeconds());
        return c.writeJson("scope add", out);
    }
    if (std.mem.eql(u8, sub, "list")) {
        const p = try flags.parse(c.arena, args[1..], &[_]flags.Spec{});
        if (p.positional.len != 0) return errors.invalid("usage: scope list", .{});
        var st = try c.openStore();
        defer st.close();
        const out = try registry.listScopes(&st, c.arena);
        return c.writeArray("scope list", out);
    }
    return errors.invalid(use_line, .{});
}

pub fn cmdContext(c: *Cli, args: []const []const u8) !void {
    const use_line = "usage: context add NAME [--scope S] | context list [--scope S]";
    if (args.len == 0) return errors.invalid(use_line, .{});
    const sub = args[0];
    const split = try flags.split(c, args[1..], &.{"--scope"});
    const specs = [_]flags.Spec{.{ .name = "scope", .value = true }};
    const p = try flags.parse(c.arena, split.flags, &specs);
    if (std.mem.eql(u8, sub, "add")) {
        if (split.positional.len != 1) return errors.invalid("usage: context add NAME [--scope S]", .{});
        var r = try c.bound(p.get("scope", ""));
        defer r.st.close();
        const out = try registry.addContext(&r.st, c.arena, .{ .binding = r.b, .name = split.positional[0] }, c.nowSeconds());
        return c.writeJson("context add", out);
    }
    if (std.mem.eql(u8, sub, "list")) {
        if (split.positional.len != 0) return errors.invalid("usage: context list [--scope S]", .{});
        var r = try c.bound(p.get("scope", ""));
        defer r.st.close();
        const out = try registry.listContexts(&r.st, c.arena, r.b);
        return c.writeArray("context list", out);
    }
    return errors.invalid(use_line, .{});
}

pub fn cmdProject(c: *Cli, args: []const []const u8) !void {
    const use_line = "usage: project add ID [flags] | project list [--scope S] | project show ID [--scope S]";
    if (args.len == 0) return errors.invalid(use_line, .{});
    const sub = args[0];
    const split = try flags.split(c, args[1..], &.{ "--scope", "--desired-outcome", "--status", "--repo-url", "--clone-path" });
    const specs = [_]flags.Spec{
        .{ .name = "scope", .value = true },
        .{ .name = "desired-outcome", .value = true },
        .{ .name = "status", .value = true },
        .{ .name = "repo-url", .value = true },
        .{ .name = "clone-path", .value = true },
    };
    const p = try flags.parse(c.arena, split.flags, &specs);
    if (std.mem.eql(u8, sub, "add")) {
        if (split.positional.len != 1) {
            return errors.invalid("usage: project add ID [--scope S] [--desired-outcome TEXT] [--status ...] [--repo-url URL] [--clone-path PATH]", .{});
        }
        var r = try c.bound(p.get("scope", ""));
        defer r.st.close();
        const out = try registry.addProject(&r.st, c.arena, .{
            .binding = r.b,
            .id = split.positional[0],
            .desired_outcome = p.get("desired-outcome", ""),
            .status = p.get("status", "active"),
            .repo_url = p.get("repo-url", ""),
            .clone_path = p.get("clone-path", ""),
        }, c.nowSeconds());
        return c.writeJson("project add", out);
    }
    if (std.mem.eql(u8, sub, "list")) {
        if (split.positional.len != 0) return errors.invalid("usage: project list [--scope S]", .{});
        var r = try c.bound(p.get("scope", ""));
        defer r.st.close();
        const out = try registry.listProjects(&r.st, c.arena, r.b);
        return c.writeArray("project list", out);
    }
    if (std.mem.eql(u8, sub, "show")) {
        if (split.positional.len != 1) return errors.invalid("usage: project show ID [--scope S]", .{});
        var r = try c.bound(p.get("scope", ""));
        defer r.st.close();
        const out = try registry.getProject(&r.st, c.arena, r.b, split.positional[0]);
        return c.writeJson("project show", out);
    }
    return errors.invalid(use_line, .{});
}
