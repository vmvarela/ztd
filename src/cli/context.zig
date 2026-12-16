const std = @import("std");
const Io = std.Io;
const errors = @import("../errors.zig");
const timeutil = @import("../timeutil.zig");
const jsonw = @import("../json.zig");
const domain = @import("../domain.zig");
const store_mod = @import("../store/store.zig");
const registry = @import("../store/registry.zig");
const config = @import("../config.zig");
const binding = @import("../binding.zig");
const Store = store_mod.Store;

pub const Cli = struct {
    arena: std.mem.Allocator,
    io: Io,
    out: *Io.Writer,
    err: *Io.Writer,
    json: bool = false,
    db: []const u8 = "",
    workspace: ?[]const u8 = null,
    create: bool = false,
    actor: []const u8 = "",
    ztd_scopes: ?[]const u8 = null,
    exit_code: u8 = 0,
    home: ?[]const u8 = null,
    sources_path: ?[]const u8 = null,
    one_scope: [1][]const u8 = undefined,

    pub fn profile(c: *const Cli) []const u8 {
        return c.workspace orelse "personal";
    }

    pub fn succeedData(c: *Cli, command: []const u8, data: []const u8) !void {
        if (!c.json) {
            // shortcut: text mode prints compact JSON instead of Go's indented
            // form; the corpus and hosts read --json, revisit for human output.
            try c.out.writeAll(data);
            try c.out.writeByte('\n');
            return;
        }
        var o = try jsonw.Obj.init(c.out);
        try o.boolean("ok", true);
        try o.str("command", command);
        try o.raw("data", data);
        try o.end();
        try c.out.writeByte('\n');
    }

    pub fn openStore(c: *Cli) !Store {
        const path = c.arena.dupeSentinel(u8, c.db, 0) catch return errors.fail(.io_error, "out of memory", .{});
        if (c.workspace) |id| {
            if (!try config.exists(c.io, path) and !c.create)
                return errors.fail(.not_found, "run `ztd --workspace init` first", .{});
            return Store.openProfile(path, id, c.create);
        }
        const dir_end = std.mem.lastIndexOfScalar(u8, path, '/');
        if (dir_end) |idx| {
            const dir = path[0..idx];
            // createDirPath is relative-only; walk the absolute prefix instead.
            var i: usize = 1;
            while (i <= dir.len) : (i += 1) {
                if (i == dir.len or dir[i] == '/') {
                    _ = std.Io.Dir.createDirAbsolute(c.io, dir[0..i], .default_dir) catch {};
                }
            }
        }
        return Store.open(path);
    }

    pub fn nowSeconds(c: *Cli) timeutil.Timestamp {
        return timeutil.now(c.io);
    }

    pub fn newKey(c: *Cli, prefix: []const u8) ![]const u8 {
        const nanos = Io.Timestamp.now(c.io, .real).nanoseconds;
        return std.fmt.allocPrint(c.arena, "{s}-{d}", .{ prefix, nanos }) catch
            return errors.fail(.io_error, "out of memory", .{});
    }

    pub fn scopeIds(a: std.mem.Allocator, scopes: []domain.Scope) ![][]const u8 {
        const out = try a.alloc([]const u8, scopes.len);
        for (scopes, 0..) |s, i| out[i] = s.id;
        return out;
    }

    pub fn writeStringArray(o: *jsonw.Obj, name: []const u8, items: []const []const u8) !void {
        var arr = try o.arr(name);
        for (items) |it| try arr.str(it);
        try arr.end();
    }

    /// Opens the database and resolves the implicit planning profile binding.
    pub fn bound(c: *Cli, scope: []const u8) !struct { st: Store, b: domain.Binding } {
        var st = try c.openStore();
        errdefer st.close();
        const owned = registry.profileScopes(&st, c.arena, c.profile()) catch |e| {
            if (e == error.Ztd and errors.getFamily() == .not_found) {
                return errors.fail(.not_found, "planning profile {s} not found: run `ztd init` first", .{c.profile()});
            }
            return e;
        };
        const declared = try registry.listScopes(&st, c.arena);
        const hint = if (c.workspace == null and scope.len == 0 and c.ztd_scopes == null) binding.readHint(c.arena, c.io) else null;
        const ids = try binding.resolve(c.arena, c.ztd_scopes, hint, owned, declared, c.oneScope(scope));
        if (ids.len == 0) return errors.fail(.scope_denied, "no default scope; select an explicit --scope", .{});
        return .{ .st = st, .b = .{ .profile = c.profile(), .actor = c.actor, .scopes = ids } };
    }

    pub fn oneScope(c: *Cli, scope: []const u8) []const []const u8 {
        if (scope.len == 0) return &.{};
        c.one_scope[0] = scope;
        return &c.one_scope;
    }

    pub fn writeJson(c: *Cli, command: []const u8, value: anytype) !void {
        try c.succeedData(command, try jsonw.encodeObject(c.arena, value));
    }

    pub fn fail(c: *Cli, command: []const u8, family: errors.Family, detail: []const u8, data: ?[]const u8) !void {
        c.exit_code = 1;
        if (!c.json) {
            try c.err.print("{s}: {s}\n", .{ family.text(), detail });
            return;
        }
        var o = try jsonw.Obj.init(c.out);
        try o.boolean("ok", false);
        if (command.len > 0) try o.str("command", command);
        if (data) |value| try o.raw("data", value);
        var e = try o.obj("error");
        try e.str("family", family.text());
        try e.str("detail", detail);
        try e.end();
        try o.end();
        try c.out.writeByte('\n');
    }

    pub fn readBodyFile(c: *Cli, path: []const u8) ![]const u8 {
        return Io.Dir.cwd().readFileAlloc(c.io, path, c.arena, .limited(1 << 30)) catch |e|
            return errors.fail(.io_error, "read body file: {s}", .{@errorName(e)});
    }

    pub fn boundOperator(c: *Cli, scopes: []const []const u8) !struct { st: Store, b: domain.Binding } {
        const st = try c.openStore();
        return .{ .st = st, .b = .{ .profile = "operator", .actor = c.actor, .scopes = scopes } };
    }

    pub fn writeArray(c: *Cli, command: []const u8, items: anytype) !void {
        var aw = Io.Writer.Allocating.init(c.arena);
        var arr = try jsonw.Arr.init(&aw.writer);
        for (items) |item| {
            var o = try arr.obj();
            try item.write(&o);
            try o.end();
        }
        try arr.end();
        try c.succeedData(command, aw.written());
    }
};
