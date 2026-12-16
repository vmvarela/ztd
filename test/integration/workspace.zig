//! Black-box coverage for workspace profiles and profile-local state.

const std = @import("std");
const Io = std.Io;
const json = std.json;
const harness = @import("harness.zig");
const mcp = @import("mcpclient.zig");

const Ctx = harness.Ctx;
const scopes = [_][]const u8{ "id=personal,kind=personal", "id=work,kind=work" };
const Profile = struct { id: []const u8, cwd: []const u8, export_path: []const u8, snapshot: []const u8 };

pub fn testWorkspaceProfiles(ctx: *Ctx) anyerror!void {
    const home = try ctx.tempDir("-workspace-home");
    const ids = [_][]const u8{ "alpha", "beta", "gamma" };
    var profiles: [3]Profile = undefined;
    for (ids, 0..) |id, i| {
        const cwd = try workspaceDir(ctx, id);
        _ = try ctx.wantOK(try run(ctx, home, cwd, &.{ "init", "--scope", scopes[0], "--scope", scopes[1] }), "init");
        const dir = try profileDir(ctx, home, id);
        const db = try std.fmt.allocPrint(ctx.arena, "{s}/ztd.db", .{dir});
        const sources = try std.fmt.allocPrint(ctx.arena, "{s}/sources.json", .{dir});
        const backups = try std.fmt.allocPrint(ctx.arena, "{s}/backups", .{dir});
        if (!ctx.exists(db) or ctx.exists(sources) or ctx.exists(backups))
            return ctx.fatal("init should create only the workspace database for {s}", .{id});

        try ctx.writeFile(sources,
            \\{"sources":[{"id":"synthetic-feed","name":"Synthetic feed","scope":"personal","kind":"capture","connector":"manual","provider":"synthetic","connection_ref":"","non_secret_query":"","cadence":"daily"}]}
        );
        const applied = try ctx.wantOK(try run(ctx, home, cwd, &.{ "source", "apply" }), "source apply");
        if (!harness.containsString(applied, "synthetic-feed")) return ctx.fatal("source apply omitted synthetic source", .{});

        const status = try ctx.wantOK(try run(ctx, home, cwd, &.{"status"}), "status");
        if (!eq(harness.jstr(status, "profile") orelse "", id) or
            !eq(harness.jstr(status, "actor") orelse "", "ztd-test"))
            return ctx.fatal("status profile/actor mismatch: {s}", .{harness.dump(ctx.arena, status)});
        const effective = harness.jarr(status, "effective_scopes") orelse return ctx.fatal("status omitted effective_scopes", .{});
        if (!has(effective, "personal") or has(effective, "work")) return ctx.fatal("work unexpectedly implicit", .{});

        const capture = try ctx.wantOK(try run(ctx, home, cwd, &.{
            "capture", "--key", id, try fmt(ctx, "workspace capture {s}", .{id}),
        }), "capture");
        const capture_id = harness.jstr(capture, "id") orelse return ctx.fatal("capture omitted id", .{});
        _ = try ctx.wantOK(try run(ctx, home, cwd, &.{
            "capture", "--scope", "work", "--key", "explicit-work", try fmt(ctx, "work capture {s}", .{id}),
        }), "capture");
        const external_ref = try fmt(ctx,
            \\{{"provider":"ztd-test","id":"workspace-{s}","url":"https://example.org/workspace/{s}"}}
        , .{ id, id });
        const processed = try ctx.wantOK(try run(ctx, home, cwd, &.{
            "process",                                      "--key",          "process",    "--outcome", "work_items", "--title",
            try fmt(ctx, "workspace plan item {s}", .{id}), "--external-ref", external_ref, capture_id,
        }), "process");
        const items = harness.jarr(processed, "work_items") orelse return ctx.fatal("process omitted work_items", .{});
        if (items.len == 0) return ctx.fatal("process created no work item", .{});
        const item_ref = try fmt(ctx, "{s}:mit", .{harness.jstr(items[0], "id") orelse return ctx.fatal("work item omitted id", .{})});
        _ = try ctx.wantOK(try run(ctx, home, cwd, &.{
            "plan", "commit", "--key", "workspace-plan", "--period", "2026-12-15", "--item", item_ref,
        }), "plan commit");
        _ = try ctx.wantOK(try run(ctx, home, cwd, &.{
            "doc",     "put",                "--scope", "personal",                                    "--kind", "knowledge", "--slug", "workspace-isolation",
            "--title", "Workspace document", "--body",  try fmt(ctx, "workspace document {s}", .{id}),
        }), "doc put");
        _ = try ctx.wantOK(try run(ctx, home, cwd, &.{
            "review",     "weekly",                                    "--key",      "workspace-review",   "--period", "2026-W50",
            "--outcomes", try fmt(ctx, "workspace review {s}", .{id}), "--coverage", "synthetic coverage",
        }), "review");

        const exported = try ctx.wantOK(try run(ctx, home, cwd, &.{"export"}), "export");
        const export_path = harness.jstr(exported, "path") orelse return ctx.fatal("export omitted path", .{});
        if (!std.mem.startsWith(u8, export_path, backups) or !ctx.exists(export_path))
            return ctx.fatal("export path is outside profile backups", .{});
        const snap = try ctx.wantOK(try run(ctx, home, cwd, &.{"snapshot"}), "snapshot");
        const snapshot_path = harness.jstr(snap, "path") orelse return ctx.fatal("snapshot omitted path", .{});
        if (!std.mem.startsWith(u8, snapshot_path, backups) or !ctx.exists(snapshot_path))
            return ctx.fatal("snapshot path is outside profile backups", .{});
        profiles[i] = .{ .id = id, .cwd = cwd, .export_path = export_path, .snapshot = snapshot_path };
    }

    for (profiles, 0..) |p, i| {
        const data = try exportData(ctx, p.export_path);
        for ([_][]const u8{
            try fmt(ctx, "workspace capture {s}", .{p.id}),
            try fmt(ctx, "workspace plan item {s}", .{p.id}),
            try fmt(ctx, "workspace document {s}", .{p.id}),
            try fmt(ctx, "workspace review {s}", .{p.id}),
        }) |own| if (!harness.containsString(data, own)) return ctx.fatal("profile {s} export omitted {s}", .{ p.id, own });
        for (profiles, 0..) |other, j| {
            if (i == j) continue;
            for ([_][]const u8{
                try fmt(ctx, "workspace capture {s}", .{other.id}),
                try fmt(ctx, "workspace plan item {s}", .{other.id}),
                try fmt(ctx, "workspace document {s}", .{other.id}),
                try fmt(ctx, "workspace review {s}", .{other.id}),
            }) |foreign| if (harness.containsString(data, foreign)) return ctx.fatal("profile {s} leaked profile {s}", .{ p.id, other.id });
        }
    }
    try refuse(ctx, try run(ctx, home, profiles[0].cwd, &.{ "restore", "--from", profiles[0].export_path }), "restore into nonempty profile");

    const restore_home = try ctx.tempDir("-restore-home");
    const restore_cwd = try workspaceDir(ctx, "alpha");
    _ = try ctx.wantOK(try run(ctx, restore_home, restore_cwd, &.{ "restore", "--from", profiles[0].export_path }), "restore");
    const restored_export = try ctx.wantOK(try run(ctx, restore_home, restore_cwd, &.{"export"}), "export");
    const restored_path = harness.jstr(restored_export, "path") orelse return ctx.fatal("restore export omitted path", .{});
    const restored_data = try exportData(ctx, restored_path);
    if (!harness.containsString(restored_data, "workspace capture alpha"))
        return ctx.fatal("same-profile restore omitted alpha data", .{});
    try checkExternalRef(ctx, restored_data, "workspace plan item alpha", "workspace-alpha");

    const mismatch_home = try ctx.tempDir("-mismatch-home");
    const mismatch_cwd = try workspaceDir(ctx, "beta");
    try refuse(ctx, try run(ctx, mismatch_home, mismatch_cwd, &.{ "restore", "--from", profiles[0].export_path }), "mismatched restore before init");
    _ = try ctx.wantOK(try run(ctx, mismatch_home, mismatch_cwd, &.{ "init", "--scope", scopes[0], "--scope", scopes[1] }), "init");
    const empty = try ctx.wantOK(try run(ctx, mismatch_home, mismatch_cwd, &.{"export"}), "export");
    if (harness.containsString(try exportData(ctx, harness.jstr(empty, "path") orelse return ctx.fatal("empty export omitted path", .{})), "workspace capture alpha"))
        return ctx.fatal("mismatched restore wrote alpha data into beta", .{});

    const copied_home = try ctx.tempDir("-copied-db-home");
    const copied_cwd = try workspaceDir(ctx, "gamma");
    const copied_dir = try profileDir(ctx, copied_home, "gamma");
    try Io.Dir.createDirAbsolute(ctx.io, try fmt(ctx, "{s}/.ztd", .{copied_home}), .default_dir);
    try Io.Dir.createDirAbsolute(ctx.io, try fmt(ctx, "{s}/.ztd/profiles", .{copied_home}), .default_dir);
    try Io.Dir.createDirAbsolute(ctx.io, copied_dir, .default_dir);
    try ctx.writeFile(try fmt(ctx, "{s}/ztd.db", .{copied_dir}), try ctx.readFile(profiles[0].snapshot, 8 << 20));
    try refuse(ctx, try run(ctx, copied_home, copied_cwd, &.{"status"}), "copied database from another profile");
}

pub fn testWorkspaceValidationAndOverride(ctx: *Ctx) anyerror!void {
    const home = try ctx.tempDir("-validation-home");
    const missing = try ctx.tempDir("-missing-config");
    try refuse(ctx, try run(ctx, home, missing, &.{"status"}), "missing config");
    for ([_][]const u8{ "uninitialized", "../escape", "bad/name", "" }) |id| {
        const cwd = try workspaceDir(ctx, id);
        try refuse(ctx, try run(ctx, home, cwd, &.{"status"}), "invalid or missing profile");
    }
    const no_profile = try workspaceDir(ctx, "");
    try ctx.writeFile(try fmt(ctx, "{s}/.ztd/config.json", .{no_profile}), "{}\n");
    try refuse(ctx, try run(ctx, home, no_profile, &.{"status"}), "missing profile field");

    const valid = try workspaceDir(ctx, "alpha");
    _ = try ctx.wantOK(try run(ctx, home, valid, &.{ "init", "--scope", scopes[0], "--scope", scopes[1] }), "init");
    const override = try fmt(ctx, "{s}/override.db", .{home});
    try refuse(ctx, try run(ctx, home, valid, &.{ "--db", override, "status" }), "explicit database override");
    if (ctx.exists(override)) return ctx.fatal("workspace --db override created a database", .{});

    const work_home = try ctx.tempDir("-work-home");
    const work = try workspaceDir(ctx, "workonly");
    _ = try ctx.wantOK(try run(ctx, work_home, work, &.{ "init", "--scope", scopes[1] }), "init");
    try refuse(ctx, try run(ctx, work_home, work, &.{ "capture", "--key", "implicit", "synthetic work item" }), "implicit work scope");
    _ = try ctx.wantOK(try run(ctx, work_home, work, &.{ "capture", "--scope", "work", "--key", "explicit", "synthetic work item" }), "capture");
}

pub fn testWorkspaceMCPStaleBinding(ctx: *Ctx) anyerror!void {
    const home = try ctx.tempDir("-mcp-home");
    const cwd = try workspaceDir(ctx, "alpha");
    _ = try ctx.wantOK(try run(ctx, home, cwd, &.{ "init", "--scope", scopes[0], "--scope", scopes[1] }), "init");
    const client = try mcp.Client.connectWorkspace(ctx, home, cwd);
    defer client.close();
    const status = try client.callTool("status", try mcp.obj(ctx.arena, &.{}));
    const value = status.structured orelse return ctx.fatal("MCP status omitted structuredContent", .{});
    if (status.is_error or !eq(harness.jstr(value, "profile") orelse "", "alpha") or
        !eq(harness.jstr(value, "actor") orelse "", "ztd-test"))
        return ctx.fatal("MCP status profile/actor mismatch: {s}", .{harness.dump(ctx.arena, value)});
    const effective = harness.jarr(value, "effective_scopes") orelse return ctx.fatal("MCP status omitted effective_scopes", .{});
    if (!has(effective, "personal") or has(effective, "work")) return ctx.fatal("MCP work scope was implicit", .{});
    try ctx.writeFile(try fmt(ctx, "{s}/.ztd/config.json", .{cwd}), "{\"profile\":\"beta\"}\n");
    const stale = client.callTool("status", try mcp.obj(ctx.arena, &.{})) catch |err| {
        if (err == error.McpProtocol) return;
        return ctx.fatal("stale MCP request: {s}", .{@errorName(err)});
    };
    if (stale.is_error and stale.structured == null) return;
    if (stale.is_error) return ctx.fatal("stale MCP refusal leaked structured data", .{});
    return ctx.fatal("stale MCP connection succeeded after profile switch", .{});
}

fn workspaceDir(ctx: *Ctx, profile: []const u8) ![]const u8 {
    const cwd = try ctx.tempDir("-workspace");
    const ztd = try fmt(ctx, "{s}/.ztd", .{cwd});
    try Io.Dir.createDirAbsolute(ctx.io, ztd, .default_dir);
    try ctx.writeFile(try fmt(ctx, "{s}/config.json", .{ztd}), try fmt(ctx, "{{\"profile\":\"{s}\"}}\n", .{profile}));
    return cwd;
}

fn profileDir(ctx: *Ctx, home: []const u8, profile: []const u8) ![]const u8 {
    return fmt(ctx, "{s}/.ztd/profiles/{s}", .{ home, profile });
}

fn run(ctx: *Ctx, home: []const u8, cwd: []const u8, args: []const []const u8) !Ctx.Res {
    return ctx.runWorkspaceAt(home, cwd, args);
}

fn exportData(ctx: *Ctx, path: []const u8) !json.Value {
    return json.parseFromSliceLeaky(json.Value, ctx.arena, try ctx.readFile(path, 8 << 20), .{});
}

fn checkExternalRef(ctx: *Ctx, data: json.Value, title: []const u8, id: []const u8) !void {
    const tables = harness.jget(data, "tables") orelse return ctx.fatal("export omitted tables", .{});
    const rows = harness.jarr(tables, "work_items") orelse return ctx.fatal("export omitted work_items", .{});
    for (rows) |row| {
        if (!eq(harness.jstr(row, "title") orelse "", title)) continue;
        const raw = harness.jstr(row, "external_ref") orelse return ctx.fatal("work item omitted external_ref", .{});
        const ref = json.parseFromSliceLeaky(json.Value, ctx.arena, raw, .{}) catch
            return ctx.fatal("work item external_ref was not JSON", .{});
        if (eq(harness.jstr(ref, "provider") orelse "", "ztd-test") and
            eq(harness.jstr(ref, "id") orelse "", id) and
            eq(harness.jstr(ref, "url") orelse "", "https://example.org/workspace/alpha"))
            return;
        return ctx.fatal("restored work item external_ref changed: {s}", .{harness.dump(ctx.arena, ref)});
    }
    return ctx.fatal("restored export omitted work item {s}", .{title});
}

fn refuse(ctx: *Ctx, result: Ctx.Res, label: []const u8) !void {
    if (result.code == 0 or harness.jbool(result.env, "ok") or harness.jget(result.env, "error") == null)
        return ctx.fatal("{s} unexpectedly succeeded: {s}", .{ label, result.stdout });
}

fn has(values: []json.Value, wanted: []const u8) bool {
    for (values) |v| if (v == .string and eq(v.string, wanted)) return true;
    return false;
}

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn fmt(ctx: *Ctx, comptime format: []const u8, args: anytype) ![]const u8 {
    return std.fmt.allocPrint(ctx.arena, format, args);
}
