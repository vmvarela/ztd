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
        _ = try runOK(ctx, home, cwd, &.{ "init", "--scope", scopes[0], "--scope", scopes[1] });
        const dir = try std.fmt.allocPrint(ctx.arena, "{s}/.ztd/profiles/{s}", .{ home, id });
        const db = try std.fmt.allocPrint(ctx.arena, "{s}/ztd.db", .{dir});
        const sources = try std.fmt.allocPrint(ctx.arena, "{s}/sources.json", .{dir});
        const backups = try std.fmt.allocPrint(ctx.arena, "{s}/backups", .{dir});
        if (!ctx.exists(db) or ctx.exists(sources) or ctx.exists(backups))
            return ctx.fatal("init should create the DB only for {s}; sources and backups are optional", .{id});
        try ctx.writeFile(sources,
            \\{"sources":[{"id":"synthetic-feed","name":"Synthetic feed","scope":"personal","kind":"capture","connector":"manual","provider":"synthetic","connection_ref":"","non_secret_query":"","cadence":"daily"}]}
        );
        const applied = try runOK(ctx, home, cwd, &.{ "source", "apply" });
        if (!harness.containsString(applied, "synthetic-feed")) return ctx.fatal("source apply omitted synthetic source", .{});
        try checkStatus(ctx, try runOK(ctx, home, cwd, &.{"status"}), id);

        const capture_text = try std.fmt.allocPrint(ctx.arena, "workspace capture {s}", .{id});
        const capture = try runOK(ctx, home, cwd, &.{ "capture", "--key", id, capture_text });
        const capture_id = harness.jstr(capture, "id") orelse return ctx.fatal("capture omitted id", .{});
        const title = try std.fmt.allocPrint(ctx.arena, "workspace plan item {s}", .{id});
        const goal = try std.fmt.allocPrint(ctx.arena, "workspace goal {s}", .{id});
        const body = try std.fmt.allocPrint(ctx.arena, "workspace document {s}", .{id});
        const outcomes = try std.fmt.allocPrint(ctx.arena, "workspace review {s}", .{id});
        const external_ref = try std.fmt.allocPrint(ctx.arena,
            \\{{"provider":"ztd-test","id":"workspace-{s}","url":"https://example.org/workspace/{s}"}}
        , .{ id, id });
        const process_args = [_][]const u8{
            "process",
            "--key",
            "process",
            "--outcome",
            "work_items",
            "--title",
            title,
            "--external-ref",
            external_ref,
            capture_id,
        };
        const processed = try runOK(ctx, home, cwd, &process_args);
        const items = harness.jarr(processed, "work_items") orelse
            return ctx.fatal("process omitted work_items", .{});
        if (items.len == 0) return ctx.fatal("process created no work item", .{});
        const item_id = harness.jstr(items[0], "id") orelse return ctx.fatal("work item omitted id", .{});
        const item_ref = try std.fmt.allocPrint(ctx.arena, "{s}:mit", .{item_id});
        _ = try runOK(ctx, home, cwd, &.{ "goal", "set", "--key", "workspace-goal", "--statement", goal });
        _ = try runOK(ctx, home, cwd, &.{ "plan", "commit", "--key", "workspace-plan", "--period", "2026-12-15", "--item", item_ref });
        _ = try runOK(ctx, home, cwd, &.{ "doc", "put", "--scope", "personal", "--kind", "knowledge", "--slug", "workspace-isolation", "--title", "Workspace document", "--body", body });
        _ = try runOK(ctx, home, cwd, &.{ "review", "weekly", "--key", "workspace-review", "--period", "2026-W50", "--outcomes", outcomes, "--coverage", "synthetic coverage" });

        const exported = try runOK(ctx, home, cwd, &.{"export"});
        const export_path = harness.jstr(exported, "path") orelse return ctx.fatal("export omitted path", .{});
        const snap = try runOK(ctx, home, cwd, &.{"snapshot"});
        const snapshot_path = harness.jstr(snap, "path") orelse return ctx.fatal("snapshot omitted path", .{});
        for ([_][]const u8{ export_path, snapshot_path }) |path| {
            if (!std.mem.startsWith(u8, path, backups) or !ctx.exists(path))
                return ctx.fatal("backup output is missing or outside {s}: {s}", .{ backups, path });
        }
        profiles[i] = .{ .id = id, .cwd = cwd, .export_path = export_path, .snapshot = snapshot_path };
    }

    const marker_prefixes = [_][]const u8{ "workspace capture", "workspace plan item", "workspace goal", "workspace document", "workspace review" };
    for (profiles) |p| {
        const data = try exportData(ctx, p.export_path);
        for (profiles) |other| {
            const expected = std.mem.eql(u8, p.id, other.id);
            for (marker_prefixes) |prefix| {
                const marker = try std.fmt.allocPrint(ctx.arena, "{s} {s}", .{ prefix, other.id });
                if (harness.containsString(data, marker) != expected)
                    return ctx.fatal("profile {s} export {s} {s}", .{
                        p.id, if (expected) "omitted" else "leaked", marker,
                    });
            }
        }
    }
    try refuse(ctx, home, profiles[0].cwd, "restore into nonempty profile", &.{ "restore", "--from", profiles[0].export_path });
    const restore_home = try ctx.tempDir("-restore-home");
    const restore_cwd = try workspaceDir(ctx, "alpha");
    _ = try runOK(ctx, restore_home, restore_cwd, &.{ "restore", "--from", profiles[0].export_path });
    const restored_goal = try runOK(ctx, restore_home, restore_cwd, &.{ "goal", "show" });
    if (!harness.containsString(restored_goal, "workspace goal alpha"))
        return ctx.fatal("same-profile restore lost the primary goal", .{});
    const restored_export = try runOK(ctx, restore_home, restore_cwd, &.{"export"});
    const restored_path = harness.jstr(restored_export, "path") orelse return ctx.fatal("restore export omitted path", .{});
    const restored_data = try exportData(ctx, restored_path);
    if (!harness.containsString(restored_data, "workspace capture alpha"))
        return ctx.fatal("same-profile restore omitted alpha data", .{});
    try checkExternalRef(ctx, restored_data, "workspace plan item alpha", "workspace-alpha");

    const mismatch_home = try ctx.tempDir("-mismatch-home");
    const mismatch_cwd = try workspaceDir(ctx, "beta");
    try refuse(ctx, mismatch_home, mismatch_cwd, "mismatched restore before init", &.{ "restore", "--from", profiles[0].export_path });
    _ = try runOK(ctx, mismatch_home, mismatch_cwd, &.{ "init", "--scope", scopes[0], "--scope", scopes[1] });
    const empty = try runOK(ctx, mismatch_home, mismatch_cwd, &.{"export"});
    const empty_path = harness.jstr(empty, "path") orelse return ctx.fatal("empty export omitted path", .{});
    const empty_data = try exportData(ctx, empty_path);
    if (harness.containsString(empty_data, "workspace capture alpha"))
        return ctx.fatal("mismatched restore wrote alpha data into beta", .{});

    const copied_home = try ctx.tempDir("-copied-db-home");
    const copied_cwd = try workspaceDir(ctx, "gamma");
    const copied_dir = try std.fmt.allocPrint(ctx.arena, "{s}/.ztd/profiles/gamma", .{copied_home});
    try Io.Dir.createDirAbsolute(ctx.io, try std.fmt.allocPrint(ctx.arena, "{s}/.ztd", .{copied_home}), .default_dir);
    try Io.Dir.createDirAbsolute(ctx.io, try std.fmt.allocPrint(ctx.arena, "{s}/.ztd/profiles", .{copied_home}), .default_dir);
    try Io.Dir.createDirAbsolute(ctx.io, copied_dir, .default_dir);
    try ctx.writeFile(
        try std.fmt.allocPrint(ctx.arena, "{s}/ztd.db", .{copied_dir}),
        try ctx.readFile(profiles[0].snapshot, 8 << 20),
    );
    try refuse(ctx, copied_home, copied_cwd, "copied database from another profile", &.{"status"});
}

pub fn testWorkspaceValidationAndOverride(ctx: *Ctx) anyerror!void {
    const home = try ctx.tempDir("-validation-home");
    const missing = try ctx.tempDir("-missing-config");
    try refuse(ctx, home, missing, "missing config", &.{"status"});
    for ([_][]const u8{ "uninitialized", "../escape", "bad/name", "" }) |id| {
        const cwd = try workspaceDir(ctx, id);
        try refuse(ctx, home, cwd, "invalid or missing profile", &.{"status"});
    }
    const no_profile = try workspaceDir(ctx, "");
    try ctx.writeFile(try std.fmt.allocPrint(ctx.arena, "{s}/.ztd/config.json", .{no_profile}), "{}\n");
    try refuse(ctx, home, no_profile, "missing profile field", &.{"status"});
    const valid = try workspaceDir(ctx, "alpha");
    _ = try runOK(ctx, home, valid, &.{ "init", "--scope", scopes[0], "--scope", scopes[1] });
    const override = try std.fmt.allocPrint(ctx.arena, "{s}/override.db", .{home});
    try refuse(ctx, home, valid, "explicit database override", &.{ "--db", override, "status" });
    if (ctx.exists(override)) return ctx.fatal("workspace --db override created a database", .{});

    const work_home = try ctx.tempDir("-work-home");
    const work = try workspaceDir(ctx, "workonly");
    _ = try runOK(ctx, work_home, work, &.{ "init", "--scope", scopes[1] });
    try refuse(ctx, work_home, work, "implicit work scope", &.{ "capture", "--key", "implicit", "synthetic work item" });
    _ = try runOK(ctx, work_home, work, &.{ "capture", "--scope", "work", "--key", "explicit", "synthetic work item" });
}

pub fn testWorkspaceMCPStaleBinding(ctx: *Ctx) anyerror!void {
    const home = try ctx.tempDir("-mcp-home");
    const cwd = try workspaceDir(ctx, "alpha");
    _ = try runOK(ctx, home, cwd, &.{ "init", "--scope", scopes[0], "--scope", scopes[1] });
    const client = try mcp.Client.connectWorkspace(ctx, home, cwd);
    defer client.close();
    const status = try client.callTool("status", try mcp.obj(ctx.arena, &.{}));
    const value = status.structured orelse return ctx.fatal("MCP status omitted structuredContent", .{});
    if (status.is_error) return ctx.fatal("MCP status returned an error", .{});
    try checkStatus(ctx, value, "alpha");
    try ctx.writeFile(
        try std.fmt.allocPrint(ctx.arena, "{s}/.ztd/config.json", .{cwd}),
        "{\"profile\":\"beta\"}\n",
    );
    const stale = client.callTool("status", try mcp.obj(ctx.arena, &.{})) catch |err| {
        if (err == error.McpProtocol) return;
        return ctx.fatal("stale MCP request: {s}", .{@errorName(err)});
    };
    if (!stale.is_error) return ctx.fatal("stale MCP connection succeeded after profile switch", .{});
    if (stale.structured != null) return ctx.fatal("stale MCP refusal leaked structured data", .{});
}

fn workspaceDir(ctx: *Ctx, profile: []const u8) ![]const u8 {
    const cwd = try ctx.tempDir("-workspace");
    const ztd = try std.fmt.allocPrint(ctx.arena, "{s}/.ztd", .{cwd});
    try Io.Dir.createDirAbsolute(ctx.io, ztd, .default_dir);
    try ctx.writeFile(
        try std.fmt.allocPrint(ctx.arena, "{s}/config.json", .{ztd}),
        try std.fmt.allocPrint(ctx.arena, "{{\"profile\":\"{s}\"}}\n", .{profile}),
    );
    return cwd;
}

fn exportData(ctx: *Ctx, path: []const u8) !json.Value {
    return json.parseFromSliceLeaky(json.Value, ctx.arena, try ctx.readFile(path, 8 << 20), .{});
}

fn checkExternalRef(ctx: *Ctx, data: json.Value, title: []const u8, id: []const u8) !void {
    const tables = harness.jget(data, "tables") orelse return ctx.fatal("export omitted tables", .{});
    const rows = harness.jarr(tables, "work_items") orelse return ctx.fatal("export omitted work_items", .{});
    for (rows) |row| {
        if (!std.mem.eql(u8, harness.jstr(row, "title") orelse "", title)) continue;
        const raw = harness.jstr(row, "external_ref") orelse return ctx.fatal("work item omitted external_ref", .{});
        const ref = json.parseFromSliceLeaky(json.Value, ctx.arena, raw, .{}) catch
            return ctx.fatal("work item external_ref was not JSON", .{});
        if (std.mem.eql(u8, harness.jstr(ref, "provider") orelse "", "ztd-test") and
            std.mem.eql(u8, harness.jstr(ref, "id") orelse "", id) and
            std.mem.eql(u8, harness.jstr(ref, "url") orelse "", "https://example.org/workspace/alpha"))
            return;
        return ctx.fatal("restored work item external_ref changed: {s}", .{harness.dump(ctx.arena, ref)});
    }
    return ctx.fatal("restored export omitted work item {s}", .{title});
}

fn runOK(ctx: *Ctx, home: []const u8, cwd: []const u8, args: []const []const u8) !json.Value {
    const command = if (std.mem.eql(u8, args[0], "source"))
        "source apply"
    else if (std.mem.eql(u8, args[0], "plan"))
        "plan commit"
    else if (std.mem.eql(u8, args[0], "doc"))
        "doc put"
    else if (std.mem.eql(u8, args[0], "goal") and std.mem.eql(u8, args[1], "set"))
        "goal set"
    else if (std.mem.eql(u8, args[0], "goal"))
        "goal show"
    else
        args[0];
    return ctx.wantOK(try ctx.runWorkspaceAt(home, cwd, args), command);
}

fn refuse(ctx: *Ctx, home: []const u8, cwd: []const u8, label: []const u8, args: []const []const u8) !void {
    const result = try ctx.runWorkspaceAt(home, cwd, args);
    if (result.code == 0 or harness.jbool(result.env, "ok") or harness.jget(result.env, "error") == null)
        return ctx.fatal("{s} unexpectedly succeeded: {s}", .{ label, result.stdout });
}

fn checkStatus(ctx: *Ctx, status: json.Value, profile: []const u8) !void {
    const effective = harness.jarr(status, "effective_scopes") orelse
        return ctx.fatal("status omitted effective_scopes", .{});
    if (!std.mem.eql(u8, harness.jstr(status, "profile") orelse "", profile) or
        !std.mem.eql(u8, harness.jstr(status, "actor") orelse "", "ztd-test") or
        effective.len != 1 or effective[0] != .string or
        !std.mem.eql(u8, effective[0].string, "personal"))
    {
        return ctx.fatal("unexpected profile, actor or scopes in status: {s}", .{harness.dump(ctx.arena, status)});
    }
}
