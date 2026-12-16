const std = @import("std");
const errors = @import("../errors.zig");
const timeutil = @import("../timeutil.zig");
const domain = @import("../domain.zig");
const store = @import("store.zig");
const Store = store.Store;
const Timestamp = timeutil.Timestamp;
const shared = @import("shared.zig");
const records = @import("records.zig");
const history = @import("history.zig");

fn configIdValid(s: []const u8) bool {
    if (s.len == 0 or s.len > 64) return false;
    if (s[0] < 'a' or s[0] > 'z') return false;
    for (s[1..]) |ch| {
        const ok = (ch >= 'a' and ch <= 'z') or (ch >= '0' and ch <= '9') or
            ch == '_' or ch == ':' or ch == '.' or ch == '-';
        if (!ok) return false;
    }
    return true;
}

const config_id_msg = "must start with a lowercase letter and use only a-z 0-9 _ : . - (max 64 chars, no , | or =)";

pub fn validateScopeCmd(id: []const u8, kind: []const u8) !void {
    if (!configIdValid(id)) {
        return errors.invalid("scope id " ++ config_id_msg, .{});
    }
    const ok = std.mem.eql(u8, kind, "personal") or std.mem.eql(u8, kind, "work") or
        std.mem.eql(u8, kind, "client") or std.mem.eql(u8, kind, "opensource");
    if (!ok) return errors.invalid("unknown scope kind \"{s}\" (personal, work, client or opensource)", .{kind});
}

fn validateProfileCmd(id: []const u8, kind: []const u8, actor: []const u8, scopes: []const []const u8) !void {
    if (!configIdValid(id)) return errors.invalid("profile id " ++ config_id_msg, .{});
    const ok = std.mem.eql(u8, kind, "personal") or std.mem.eql(u8, kind, "work_client");
    if (!ok) return errors.invalid("unknown profile kind \"{s}\" (personal or work_client)", .{kind});
    if (shared.trimmed(actor).len == 0) return errors.invalid("profile {s} needs an owner actor", .{id});
    if (scopes.len == 0) return errors.invalid("profile {s} needs at least one scope", .{id});
    for (scopes, 0..) |sc, i| {
        if (!configIdValid(sc)) {
            return errors.invalid("profile {s} references an invalid scope id \"{s}\"", .{ id, sc });
        }
        for (scopes[0..i]) |prev| {
            if (std.mem.eql(u8, prev, sc)) {
                return errors.invalid("profile {s} lists scope {s} twice", .{ id, sc });
            }
        }
    }
    if (std.mem.eql(u8, kind, "work_client") and scopes.len != 1) {
        return errors.invalid("work_client profile {s} needs exactly one scope, got {d}", .{ id, scopes.len });
    }
}

pub const ScopeCmd = struct { id: []const u8, name: []const u8 = "", kind: []const u8 };
pub const ProfileCmd = struct { id: []const u8, name: []const u8 = "", kind: []const u8, actor: []const u8, scopes: []const []const u8 };
const ConfigResult = struct { scopes: []domain.ConfigEntry, profiles: []domain.ConfigEntry };

pub fn applyConfig(
    s: *Store,
    a: std.mem.Allocator,
    scopes: []const ScopeCmd,
    profiles: []const ProfileCmd,
    now: Timestamp,
) !ConfigResult {
    for (scopes) |sc| try validateScopeCmd(sc.id, sc.kind);
    for (profiles) |p| try validateProfileCmd(p.id, p.kind, p.actor, p.scopes);

    var scope_entries = try a.alloc(domain.ConfigEntry, scopes.len);
    var profile_entries = try a.alloc(domain.ConfigEntry, profiles.len);

    try s.begin();
    errdefer s.rollback();

    const now_s = try shared.fmtTs(a, now);
    for (scopes, 0..) |sc, i| {
        const name = if (sc.name.len == 0) sc.id else sc.name;
        var sel = try s.db.prepare("SELECT kind, name FROM scopes WHERE id = ?");
        defer sel.finalize();
        try shared.bindParams(sel, .{sc.id});
        if (try sel.step()) {
            const existing_kind = sel.text(0);
            const existing_name = sel.text(1);
            if (!std.mem.eql(u8, existing_kind, sc.kind) or !std.mem.eql(u8, existing_name, name)) {
                return errors.fail(.conflict, "scope {s} already exists with a different kind or name", .{sc.id});
            }
            scope_entries[i] = .{ .id = sc.id, .existed = true };
        } else {
            var ins = try s.db.prepare("INSERT INTO scopes (id, name, kind, created_at) VALUES (?, ?, ?, ?)");
            defer ins.finalize();
            try shared.bindParams(ins, .{ sc.id, name, sc.kind, now_s });
            _ = try ins.step();
            scope_entries[i] = .{ .id = sc.id, .existed = false };
        }
    }

    for (profiles, 0..) |p, i| {
        const name = if (p.name.len == 0) p.id else p.name;
        var found = false;
        var existing_kind: []const u8 = "";
        var existing_owner: []const u8 = "";
        {
            var sel = try s.db.prepare("SELECT kind, owner_actor_id FROM profiles WHERE id = ?");
            defer sel.finalize();
            try shared.bindParams(sel, .{p.id});
            if (try sel.step()) {
                found = true;
                existing_kind = try shared.dup(a, sel.text(0));
                existing_owner = try shared.dup(a, sel.text(1));
            }
        }
        if (found) {
            if (!std.mem.eql(u8, existing_kind, p.kind)) {
                return errors.fail(.conflict, "profile {s} already exists as kind {s}", .{ p.id, existing_kind });
            }
            if (!std.mem.eql(u8, existing_owner, p.actor)) {
                return errors.fail(.conflict, "profile {s} is owned by actor {s}, not {s}", .{ p.id, existing_owner, p.actor });
            }
        }
        // Every referenced scope must exist; kind rules need the declared kinds.
        var kinds = std.StringHashMap([]const u8).init(a);
        for (p.scopes) |sc| {
            if (kinds.contains(sc)) continue;
            var sel = try s.db.prepare("SELECT kind FROM scopes WHERE id = ?");
            defer sel.finalize();
            try shared.bindParams(sel, .{sc});
            if (!try sel.step()) return errors.invalid("unknown scope reference {s}", .{sc});
            try kinds.put(sc, try shared.dup(a, sel.text(0)));
        }
        if (std.mem.eql(u8, p.kind, "work_client")) {
            const k = kinds.get(p.scopes[0]).?;
            if (!std.mem.eql(u8, k, "client")) {
                return errors.invalid("work_client profile {s} needs a client scope, {s} is {s}", .{ p.id, p.scopes[0], k });
            }
        }
        if (found) {
            var missing: usize = 0;
            for (p.scopes) |sc| {
                var has = try s.db.prepare("SELECT 1 FROM profile_scopes WHERE profile_id = ? AND scope_id = ?");
                defer has.finalize();
                try shared.bindParams(has, .{ p.id, sc });
                if (try has.step()) continue;
                var ins = try s.db.prepare("INSERT INTO profile_scopes (profile_id, scope_id) VALUES (?, ?)");
                defer ins.finalize();
                try shared.bindParams(ins, .{ p.id, sc });
                _ = try ins.step();
                missing += 1;
            }
            profile_entries[i] = .{ .id = p.id, .existed = missing == 0 };
        } else {
            var tz_buf: [256]u8 = undefined;
            const tz = try shared.dup(a, timeutil.localTimezone(&tz_buf));
            var ins = try s.db.prepare(
                "INSERT INTO profiles (id, name, kind, owner_actor_id, timezone, status) VALUES (?, ?, ?, ?, ?, 'active')",
            );
            defer ins.finalize();
            try shared.bindParams(ins, .{ p.id, name, p.kind, p.actor, tz });
            _ = try ins.step();
            for (p.scopes) |sc| {
                var link = try s.db.prepare("INSERT INTO profile_scopes (profile_id, scope_id) VALUES (?, ?)");
                defer link.finalize();
                try shared.bindParams(link, .{ p.id, sc });
                _ = try link.step();
            }
            profile_entries[i] = .{ .id = p.id, .existed = false };
        }
    }

    try s.commit();
    return .{ .scopes = scope_entries, .profiles = profile_entries };
}

pub fn profileScopes(s: *Store, a: std.mem.Allocator, profile: []const u8) ![]const []const u8 {
    {
        var check = try s.db.prepare("SELECT 1 FROM profiles WHERE id = ?");
        defer check.finalize();
        try shared.bindParams(check, .{profile});
        if (!try check.step()) return errors.fail(.not_found, "profile {s} not found", .{profile});
    }
    var list = std.ArrayList([]const u8).empty;
    var stmt = try s.db.prepare("SELECT scope_id FROM profile_scopes WHERE profile_id = ? ORDER BY rowid");
    defer stmt.finalize();
    try shared.bindParams(stmt, .{profile});
    while (try stmt.step()) try list.append(a, try shared.dup(a, stmt.text(0)));
    return list.items;
}

pub fn listScopes(s: *Store, a: std.mem.Allocator) ![]domain.Scope {
    var list = std.ArrayList(domain.Scope).empty;
    var stmt = try s.db.prepare("SELECT id, name, kind, created_at FROM scopes ORDER BY id ASC");
    defer stmt.finalize();
    while (try stmt.step()) {
        try list.append(a, .{
            .id = try shared.dup(a, stmt.text(0)),
            .name = try shared.dup(a, stmt.text(1)),
            .kind = try shared.dup(a, stmt.text(2)),
            .created_at = try shared.reformat(a, stmt.text(3), "scopes.created_at"),
        });
    }
    return list.items;
}

pub fn requireScopeDeclared(s: *Store, scope: []const u8) !void {
    var stmt = try s.db.prepare("SELECT 1 FROM scopes WHERE id = ?");
    defer stmt.finalize();
    try shared.bindParams(stmt, .{scope});
    if (!try stmt.step()) return errors.invalid("unknown scope reference {s}", .{scope});
}

pub fn addScope(s: *Store, a: std.mem.Allocator, cmd: ScopeCmd, now: Timestamp) !domain.Scope {
    if (!configIdValid(cmd.id)) return errors.invalid("scope id must start with a lowercase letter and use only a-z 0-9 _ : . - (max 64 chars, no , | or =)", .{});
    var kind_ok = false;
    for ([_][]const u8{ "personal", "work", "client", "opensource" }) |k| {
        if (std.mem.eql(u8, k, cmd.kind)) kind_ok = true;
    }
    if (!kind_ok) return errors.invalid("unknown scope kind \"{s}\" (personal, work, client or opensource)", .{cmd.kind});
    const name = if (cmd.name.len > 0) cmd.name else cmd.id;
    var existing: ?domain.Scope = null;
    {
        var q = try s.db.prepare("SELECT id, name, kind, created_at FROM scopes WHERE id = ?");
        defer q.finalize();
        try shared.bindParams(q, .{cmd.id});
        if (try q.step()) existing = .{
            .id = try shared.dup(a, q.text(0)),
            .name = try shared.dup(a, q.text(1)),
            .kind = try shared.dup(a, q.text(2)),
            .created_at = try shared.reformat(a, q.text(3), "scopes.created_at"),
        };
    }
    if (existing) |e| {
        if (!std.mem.eql(u8, e.kind, cmd.kind) or !std.mem.eql(u8, e.name, name)) {
            return errors.fail(.conflict, "scope {s} already exists with a different kind or name", .{cmd.id});
        }
        return e;
    }
    const out: domain.Scope = .{
        .id = try shared.dup(a, cmd.id),
        .name = try shared.dup(a, name),
        .kind = try shared.dup(a, cmd.kind),
        .created_at = try shared.fmtTs(a, now),
    };
    var ins = try s.db.prepare("INSERT INTO scopes (id, name, kind, created_at) VALUES (?, ?, ?, ?)");
    defer ins.finalize();
    try shared.bindParams(ins, .{ out.id, out.name, out.kind, out.created_at });
    _ = try ins.step();
    return out;
}

const ContextCmd = struct { binding: domain.Binding, name: []const u8 };

pub fn addContext(s: *Store, a: std.mem.Allocator, cmd: ContextCmd, now: Timestamp) !domain.Context {
    try shared.validateBinding(cmd.binding);
    if (shared.trimmed(cmd.name).len == 0) return errors.invalid("context name is required", .{});
    const scope = cmd.binding.scopes[0];
    try s.begin();
    errdefer s.rollback();
    try requireScopeDeclared(s, scope);
    {
        var q = try s.db.prepare("SELECT id, scope_id, name, revision FROM contexts WHERE scope_id = ? AND name = ?");
        defer q.finalize();
        try shared.bindParams(q, .{ scope, cmd.name });
        if (try q.step()) {
            const existing: domain.Context = .{
                .id = try shared.dup(a, q.text(0)),
                .scope = try shared.dup(a, q.text(1)),
                .name = try shared.dup(a, q.text(2)),
                .revision = q.int(3),
            };
            try s.commit();
            return existing;
        }
    }
    const out: domain.Context = .{
        .id = try std.fmt.allocPrint(a, "ctx:{s}:{s}", .{ scope, cmd.name }),
        .scope = try shared.dup(a, scope),
        .name = try shared.dup(a, cmd.name),
        .revision = 1,
    };
    var ins = try s.db.prepare("INSERT INTO contexts (id, scope_id, name, revision) VALUES (?, ?, ?, 1)");
    defer ins.finalize();
    try shared.bindParams(ins, .{ out.id, out.scope, out.name });
    _ = try ins.step();
    try history.insertHistory(s, a, "context", out.id, "created", scope, "", 1, .{ .context = out }, now);
    try s.commit();
    return out;
}

pub fn listContexts(s: *Store, a: std.mem.Allocator, b: domain.Binding) ![]const domain.Context {
    try shared.validateBinding(b);
    const sql = try std.fmt.allocPrint(a, "SELECT id, scope_id, name, revision FROM contexts WHERE scope_id IN ({s}) ORDER BY name", .{try shared.scopeFilter(a, b.scopes.len)});
    var q = try s.db.prepare(sql);
    defer q.finalize();
    _ = try shared.scopeArgs(q, 1, b);
    var out: std.ArrayList(domain.Context) = .empty;
    while (try q.step()) {
        try out.append(a, .{
            .id = try shared.dup(a, q.text(0)),
            .scope = try shared.dup(a, q.text(1)),
            .name = try shared.dup(a, q.text(2)),
            .revision = q.int(3),
        });
    }
    return out.items;
}

const ProjectCmd = struct {
    binding: domain.Binding,
    id: []const u8,
    desired_outcome: []const u8 = "",
    status: []const u8 = "active",
    repo_url: []const u8 = "",
    clone_path: []const u8 = "",
};

fn clonePathValid(p: []const u8) bool {
    if (!(p.len > 0 and (p[0] == '/' or p[0] == '\\')) and
        !(p.len >= 3 and p[1] == ':' and (p[2] == '/' or p[2] == '\\') and std.ascii.isAlphabetic(p[0])))
    {
        return false;
    }
    var it = std.mem.tokenizeAny(u8, p, "/\\");
    while (it.next()) |seg| if (std.mem.eql(u8, seg, "..")) return false;
    return true;
}

fn repoUrlHasCredentials(u: []const u8) bool {
    const start = std.mem.indexOf(u8, u, "://") orelse return false;
    var i = start + 3;
    while (i < u.len) : (i += 1) {
        const ch = u[i];
        if (ch == '/' or ch == '?' or ch == '#') return false;
        if (ch == '@') return true;
    }
    return false;
}

fn repoUrlScp(u: []const u8) bool {
    const at = std.mem.indexOfScalar(u8, u, '@') orelse return false;
    if (at == 0) return false;
    for (u[0..at]) |ch| {
        if (!(std.ascii.isAlphanumeric(ch) or ch == '.' or ch == '_' or ch == '-')) return false;
    }
    const rest = u[at + 1 ..];
    const colon = std.mem.indexOfScalar(u8, rest, ':') orelse return false;
    if (colon == 0) return false;
    for (rest[0..colon]) |ch| {
        if (!(std.ascii.isAlphanumeric(ch) or ch == '.' or ch == '-')) return false;
    }
    const path = rest[colon + 1 ..];
    if (path.len == 0) return false;
    for (path) |ch| if (std.ascii.isWhitespace(ch)) return false;
    return true;
}

fn repoUrlValid(u: []const u8) bool {
    if (repoUrlScp(u)) return true;
    return std.mem.indexOf(u8, u, "://") != null and !repoUrlHasCredentials(u);
}

fn validateProjectCmd(cmd: ProjectCmd) !void {
    try shared.validateBinding(cmd.binding);
    if (shared.trimmed(cmd.id).len == 0) return errors.invalid("project id is required", .{});
    var ok = false;
    for ([_][]const u8{ "active", "paused", "completed", "cancelled" }) |st| {
        if (std.mem.eql(u8, st, cmd.status)) ok = true;
    }
    if (!ok) return errors.invalid("project status must be active, paused, completed or cancelled, got \"{s}\"", .{cmd.status});
    if (cmd.clone_path.len > 0 and !clonePathValid(cmd.clone_path)) {
        return errors.invalid("clone path must be an absolute path without .. segments, got \"{s}\"", .{cmd.clone_path});
    }
    if (cmd.repo_url.len > 0 and !repoUrlValid(cmd.repo_url)) {
        if (repoUrlHasCredentials(cmd.repo_url)) return errors.invalid("repository url must not contain credentials", .{});
        return errors.invalid("repository url must include a scheme or use user@host:path, got \"{s}\"", .{cmd.repo_url});
    }
}

fn sameProjectConfig(p: domain.Project, cmd: ProjectCmd, scope: []const u8) bool {
    return std.mem.eql(u8, p.scope, scope) and
        std.mem.eql(u8, p.desired_outcome, cmd.desired_outcome) and
        std.mem.eql(u8, p.status, cmd.status) and
        std.mem.eql(u8, p.repo_url, cmd.repo_url) and
        std.mem.eql(u8, p.clone_path, cmd.clone_path);
}

fn scanProjectRow(a: std.mem.Allocator, stmt: anytype) !domain.Project {
    return records.scanEntity(domain.Project, &domain.project_specs, a, stmt);
}

const project_columns = "id, scope_id, area_id, desired_outcome, status, repo_url, clone_path, revision";

pub fn addProject(s: *Store, a: std.mem.Allocator, cmd: ProjectCmd, now: Timestamp) !domain.Project {
    try validateProjectCmd(cmd);
    const scope = cmd.binding.scopes[0];
    try s.begin();
    errdefer s.rollback();
    try requireScopeDeclared(s, scope);
    {
        var q = try s.db.prepare("SELECT " ++ project_columns ++ " FROM projects WHERE id = ?");
        defer q.finalize();
        try shared.bindParams(q, .{cmd.id});
        if (try q.step()) {
            const existing = try scanProjectRow(a, q);
            if (!sameProjectConfig(existing, cmd, scope)) {
                return errors.fail(.conflict, "project {s} already exists with a different configuration", .{cmd.id});
            }
            try s.commit();
            return existing;
        }
    }
    const out: domain.Project = .{
        .id = try shared.dup(a, cmd.id),
        .scope = try shared.dup(a, scope),
        .area_id = null,
        .desired_outcome = try shared.dup(a, cmd.desired_outcome),
        .status = try shared.dup(a, cmd.status),
        .repo_url = try shared.dup(a, cmd.repo_url),
        .clone_path = try shared.dup(a, cmd.clone_path),
        .revision = 1,
    };
    var ins = try s.db.prepare(
        "INSERT INTO projects (id, scope_id, area_id, desired_outcome, status, repo_url, clone_path, revision) " ++
            "VALUES (?, ?, NULL, ?, ?, ?, ?, 1)",
    );
    defer ins.finalize();
    try shared.bindParams(ins, .{ out.id, out.scope, out.desired_outcome, out.status, out.repo_url, out.clone_path });
    _ = try ins.step();
    try history.insertHistory(s, a, "project", out.id, "created", scope, "", 1, .{ .project = out }, now);
    try s.commit();
    return out;
}

pub fn listProjects(s: *Store, a: std.mem.Allocator, b: domain.Binding) ![]const domain.Project {
    try shared.validateBinding(b);
    const sql = try std.fmt.allocPrint(a, "SELECT " ++ project_columns ++ " FROM projects WHERE scope_id IN ({s}) ORDER BY id", .{try shared.scopeFilter(a, b.scopes.len)});
    var q = try s.db.prepare(sql);
    defer q.finalize();
    _ = try shared.scopeArgs(q, 1, b);
    var out: std.ArrayList(domain.Project) = .empty;
    while (try q.step()) try out.append(a, try scanProjectRow(a, q));
    return out.items;
}

pub fn getProject(s: *Store, a: std.mem.Allocator, b: domain.Binding, id: []const u8) !domain.Project {
    try shared.validateBinding(b);
    const sql = try std.fmt.allocPrint(a, "SELECT " ++ project_columns ++ " FROM projects WHERE id = ? AND scope_id IN ({s})", .{try shared.scopeFilter(a, b.scopes.len)});
    var q = try s.db.prepare(sql);
    defer q.finalize();
    try shared.bindParams(q, .{id});
    _ = try shared.scopeArgs(q, 2, b);
    if (!try q.step()) return errors.fail(.not_found, "project {s} not found", .{id});
    return try scanProjectRow(a, q);
}
