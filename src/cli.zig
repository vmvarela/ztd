const std = @import("std");
const Io = std.Io;
const errors = @import("errors.zig");
const jsonw = @import("json.zig");
const mcp = @import("mcp.zig");
const version = @import("version.zig").version;
const config = @import("config.zig");
const Cli = @import("cli/context.zig").Cli;
const flags = @import("cli/flags.zig");
const setup = @import("cli/setup.zig");
const tasks = @import("cli/tasks.zig");
const planning = @import("cli/planning.zig");
const maintenance = @import("cli/maintenance.zig");
const documents = @import("cli/documents.zig");
const sources = @import("cli/sources.zig");

fn envGet(init: std.process.Init, key: []const u8) ?[]const u8 {
    return init.environ_map.get(key);
}

fn defaultActor(init: std.process.Init) []const u8 {
    return envGet(init, "USER") orelse "operator";
}

/// --db > ZTD_DB > ~/.ztd/ztd.db, resolved before any command runs.
fn resolveDb(c: *Cli, init: std.process.Init) errors.Ztd!void {
    if (c.db.len > 0) return;
    if (envGet(init, "ZTD_DB")) |p| {
        c.db = p;
        return;
    }
    const home = envGet(init, "HOME") orelse return errors.fail(.io_error, "cannot resolve the home directory", .{});
    c.db = std.fmt.allocPrint(c.arena, "{s}/.ztd/ztd.db", .{home}) catch
        return errors.fail(.io_error, "out of memory", .{});
}

pub fn run(init: std.process.Init, w: *Io.Writer, ew: *Io.Writer, args: []const []const u8) !u8 {
    const a = init.arena.allocator();
    var c = Cli{
        .arena = a,
        .io = init.io,
        .out = w,
        .err = ew,
        .actor = defaultActor(init),
        .ztd_scopes = envGet(init, "ZTD_SCOPES"),
        .home = envGet(init, "HOME"),
        .sources_path = envGet(init, "ZTD_SOURCES"),
    };

    var workspace = false;
    var explicit_db = false;
    var rest = std.ArrayList([]const u8).empty;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--")) {
            try rest.appendSlice(a, args[i..]);
            break;
        }
        if (rest.items.len == 0 and std.mem.eql(u8, arg, "--workspace")) {
            workspace = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--json")) {
            c.json = true;
            continue;
        }
        const eq = std.mem.indexOfScalar(u8, arg, '=');
        const name = if (eq) |at| arg[0..at] else arg;
        if (std.mem.eql(u8, name, "--db") or std.mem.eql(u8, name, "--actor")) {
            const value = if (eq) |at| arg[at + 1 ..] else if (i + 1 < args.len) blk: {
                i += 1;
                break :blk args[i];
            } else {
                try c.fail("", .invalid_input, if (std.mem.eql(u8, name, "--db")) "--db needs a value" else "--actor needs a value", null);
                return 1;
            };
            if (std.mem.eql(u8, name, "--db")) {
                explicit_db = true;
                c.db = value;
            } else {
                c.actor = value;
            }
            continue;
        }
        try rest.append(a, arg);
    }

    if (rest.items.len == 0) {
        try ew.writeAll(usage);
        return 2;
    }
    const command = rest.items[0];
    const cmd_args = rest.items[1..];
    if (workspace) {
        if (explicit_db or envGet(init, "ZTD_DB") != null or c.sources_path != null) {
            try c.fail(command, .invalid_input, "--workspace cannot be combined with --db, ZTD_DB or ZTD_SOURCES", null);
            return 1;
        }
        c.workspace = config.load(a, c.io) catch {
            try c.fail(command, errors.getFamily(), errors.detail(), null);
            return 1;
        };
    }

    dispatch(&c, init, command, cmd_args) catch |e| switch (e) {
        error.Ztd => {
            try c.fail(command, errors.getFamily(), errors.detail(), null);
            return 1;
        },
        else => return e,
    };
    return c.exit_code;
}

fn dispatch(c: *Cli, init: std.process.Init, command: []const u8, args: []const []const u8) !void {
    if (std.mem.eql(u8, command, "version") or std.mem.eql(u8, command, "--version") or std.mem.eql(u8, command, "-v")) {
        var aw = Io.Writer.Allocating.init(c.arena);
        var o = try jsonw.Obj.init(&aw.writer);
        try o.str("version", version);
        try o.end();
        return c.succeedData("version", aw.written());
    }
    if (std.mem.eql(u8, command, "help") or std.mem.eql(u8, command, "--help") or std.mem.eql(u8, command, "-h")) {
        try c.out.writeAll(usage);
        return;
    }
    if (c.workspace) |id| {
        const home = c.home orelse envGet(init, "USERPROFILE") orelse return errors.invalid("--workspace needs a home directory", .{});
        c.create = std.mem.eql(u8, command, "init") or std.mem.eql(u8, command, "restore");
        const dir = try config.directory(c.arena, c.io, home, id, c.create);
        c.db = try std.fs.path.join(c.arena, &.{ dir, "ztd.db" });
        c.sources_path = try std.fs.path.join(c.arena, &.{ dir, "sources.json" });
    } else try resolveDb(c, init);
    if (std.mem.eql(u8, command, "init")) return setup.cmdInit(c, args);
    if (std.mem.eql(u8, command, "status")) return setup.cmdStatus(c, args);
    if (std.mem.eql(u8, command, "capture")) return tasks.cmdCapture(c, args);
    if (std.mem.eql(u8, command, "inbox")) return tasks.cmdInbox(c, args);
    if (std.mem.eql(u8, command, "process")) return tasks.cmdProcess(c, args);
    if (std.mem.eql(u8, command, "show")) return tasks.cmdShow(c, args);
    if (std.mem.eql(u8, command, "find")) return tasks.cmdFind(c, args);
    if (std.mem.eql(u8, command, "list")) return tasks.cmdList(c, args);
    if (std.mem.eql(u8, command, "move")) return tasks.cmdMove(c, args);
    if (std.mem.eql(u8, command, "goal")) return planning.cmdGoal(c, args);
    if (std.mem.eql(u8, command, "prepare")) return planning.cmdPrepare(c, args);
    if (std.mem.eql(u8, command, "plan")) return planning.cmdPlan(c, args);
    if (std.mem.eql(u8, command, "focus")) return planning.cmdFocus(c, args);
    if (std.mem.eql(u8, command, "review")) return planning.cmdReview(c, args);
    if (std.mem.eql(u8, command, "routines")) return planning.cmdRoutines(c, args);
    if (std.mem.eql(u8, command, "due")) {
        const forwarded = try c.arena.alloc([]const u8, args.len + 1);
        forwarded[0] = "due";
        @memcpy(forwarded[1..], args);
        return planning.cmdRoutines(c, forwarded);
    }
    if (std.mem.eql(u8, command, "routine")) {
        if (args.len == 0 or (!std.mem.eql(u8, args[0], "done") and !std.mem.eql(u8, args[0], "add"))) {
            return errors.invalid("usage: routine done [flags] <routine-id> | routine add --id ID --cadence daily|weekly:<day> [--last YYYY-MM-DD]", .{});
        }
        return planning.cmdRoutines(c, args);
    }
    if (std.mem.eql(u8, command, "check")) return maintenance.cmdCheck(c, args);
    if (std.mem.eql(u8, command, "override")) return planning.cmdOverride(c, args);
    if (std.mem.eql(u8, command, "learn")) return planning.cmdLearn(c, args);
    if (std.mem.eql(u8, command, "doc")) return documents.cmdDoc(c, args);
    if (std.mem.eql(u8, command, "trace")) return tasks.cmdTrace(c, args);
    if (std.mem.eql(u8, command, "mcp")) return cmdMcp(c, args);
    if (std.mem.eql(u8, command, "install")) return maintenance.cmdInstall(c, args);
    if (std.mem.eql(u8, command, "export") or std.mem.eql(u8, command, "snapshot")) return maintenance.cmdBackup(c, command, args);
    if (std.mem.eql(u8, command, "restore")) return maintenance.cmdRestore(c, args);
    if (std.mem.eql(u8, command, "recover")) return maintenance.cmdRecover(c, args);
    if (std.mem.eql(u8, command, "scope")) return setup.cmdScope(c, args);
    if (std.mem.eql(u8, command, "context")) return setup.cmdContext(c, args);
    if (std.mem.eql(u8, command, "project")) return setup.cmdProject(c, args);
    if (std.mem.eql(u8, command, "source")) return sources.cmdSource(c, args);
    return errors.invalid("unknown command \"{s}\" (see usage)", .{command});
}

const usage =
    \\ztd — personal ZTD system
    \\
    \\usage: ztd [--json] [--workspace | --db PATH] [--actor ID] <command> [flags]
    \\  --workspace   use the current directory's .ztd/config.json profile
    \\
    \\commands:
    \\  init        declare scopes and the planning profile
    \\  status      report the local environment
    \\  capture     add one inbox entry
    \\  inbox next  show the oldest capture awaiting processing
    \\  process     commit one typed outcome for a capture
    \\  show        show a capture or work item
    \\  find        search work item titles
    \\  list        list work items or the inbox
    \\  move        move a work item between lifecycles
    \\  goal        set, show, complete or cancel the primary goal
    \\  prepare     build the daily brief (--packet for a compact decision packet)
    \\  plan        read the plan or commit one (plan commit)
    \\  focus       start, checkpoint or finish a focus session
    \\  review      record a review (--derive for metrics) or show its metrics
    \\  override    record a daily limit override
    \\  learn       propose draft knowledge from a review
    \\  routines    list due routines and mark them done
    \\  due         alias for routines due
    \\  trace       show the provenance edges of one entity
    \\  doc         put, get, list, search, relate, log, lint, archive, supersede
    \\  source      add, apply, list, review, scan or delete an ingestion source
    \\  scope       add or list scopes
    \\  context     add or list contexts
    \\  project     add, list or show projects
    \\  check       verify database integrity
    \\  export      write a portable JSON export
    \\  restore     load an export into an empty database
    \\  snapshot    copy the database with VACUUM INTO
    \\  install     publish the opencode integration or the method templates
    \\  mcp         serve MCP over stdio
    \\  version     print the version
    \\
;

fn cmdMcp(c: *Cli, args: []const []const u8) !void {
    const specs = [_]flags.Spec{
        .{ .name = "allow-delete-source", .value = false },
        .{ .name = "scope", .value = true },
    };
    const p = try flags.parse(c.arena, args, &specs);
    if (p.positional.len != 0) return errors.invalid("usage: mcp [--scope S] [--allow-delete-source]", .{});
    var r = try c.bound(p.get("scope", ""));
    defer r.st.close();
    try mcp.serve(c.arena, c.io, c.out, &r.st, r.b, p.has("allow-delete-source"), c.workspace);
    try c.out.flush();
}
