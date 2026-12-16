//! MCP JSON-RPC 2.0 server over stdio.

const std = @import("std");
const Io = std.Io;
const jsonw = @import("json.zig");
const domain = @import("domain.zig");
const core = @import("store/core.zig");
const compact = @import("compact.zig");
const store_mod = @import("store/store.zig");
const errors = @import("errors.zig");
const timeutil = @import("timeutil.zig");
const version = @import("version.zig").version;
const config = @import("config.zig");
const transport = @import("mcp_transport.zig");

const Store = store_mod.Store;

const tools_default = std.mem.trimEnd(u8, @embedFile("mcp_assets/tools.json"), " \n\r\t");
const tools_delete = tools_default[0 .. tools_default.len - 2] ++
    "," ++ @embedFile("mcp_assets/delete_source.json") ++ "]}";
const prompts_json = @embedFile("mcp_assets/prompts.json");
const prompt_texts = @embedFile("mcp_assets/prompt_texts.json");

const max_doc_put_bytes = 512 << 10;

const max_line_bytes = 4 << 20;
const profile_error = "workspace profile changed; MCP session invalidated";

const Task = struct {
    arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator),
    params: ?std.json.Value = null,
    kind: enum { request, parse_error, invalid_request } = .request,
    id: ?std.json.Value = null,
    method: []const u8 = "",
    cancelled: bool = false,

    fn parse(line: []const u8) Task {
        var task = Task{};
        const msg = std.json.parseFromSliceLeaky(std.json.Value, task.arena.allocator(), line, .{ .allocate = .alloc_always }) catch {
            task.kind = .parse_error;
            return task;
        };
        task.id = jsonw.field(msg, "id");
        task.method = jsonw.strField(msg, "method") orelse {
            task.kind = .invalid_request;
            return task;
        };
        task.params = jsonw.field(msg, "params");
        return task;
    }

    fn cancel(self: *Task, id: std.json.Value) bool {
        if (!transport.sameId(self.id orelse return false, id)) return false;
        self.cancelled = true;
        return true;
    }
};

const Server = struct {
    io: Io,
    out: *Io.Writer,
    store: *Store,
    binding: domain.Binding,
    allow_delete: bool,
    workspace_profile: ?[]const u8,
    arena: std.mem.Allocator,
    tools: ?std.json.Value = null,
    prompts: ?std.json.Value = null,
    mutex: Io.Mutex = .init,
    wake: Io.Condition = .init,
    queue: std.ArrayList(Task),
    active: ?*Task = null,
    input_closed: bool = false,
    worker_error: ?anyerror = null,
    invalidated: bool = false,
};

pub fn serve(
    arena: std.mem.Allocator,
    io: Io,
    w: *Io.Writer,
    st: *Store,
    b: domain.Binding,
    allow_delete: bool,
    workspace_profile: ?[]const u8,
) !void {
    var pending: [16]Task = undefined;
    var server = Server{
        .arena = arena,
        .queue = .initBuffer(&pending),
        .io = io,
        .out = w,
        .store = st,
        .binding = b,
        .allow_delete = allow_delete,
        .workspace_profile = workspace_profile,
    };
    st.commit_guard = .{ .context = &server, .acquire = commitGuardBegin, .release = commitGuardEnd };
    defer st.commit_guard = null;
    const in_buf = try arena.alloc(u8, max_line_bytes);
    const worker = try std.Thread.spawn(.{}, workerMain, .{&server});
    const result = readRequests(&server, in_buf);
    lock(&server);
    server.input_closed = true;
    server.wake.signal(io);
    unlock(&server);
    worker.join();
    if (server.worker_error) |err| return err;
    return result;
}

fn readRequests(server: *Server, in_buf: []u8) !void {
    var input: Io.File.Reader = .init(.stdin(), server.io, in_buf);
    while (true) {
        const line = input.interface.takeDelimiterInclusive('\n') catch |err| switch (err) {
            error.EndOfStream => return,
            error.StreamTooLong => {
                lock(server);
                defer unlock(server);
                try writeRpcError(server.arena, server.out, null, -32600, "Request too large");
                try server.out.flush();
                return err;
            },
            else => return err,
        };
        var task = Task.parse(line);
        if (task.kind == .request and (task.id == null or std.mem.startsWith(u8, task.method, "notifications/"))) {
            defer task.arena.deinit();
            if (std.mem.eql(u8, task.method, "notifications/cancelled"))
                handleCancellation(server, task.params);
            continue;
        }
        lock(server);
        defer unlock(server);
        if (server.worker_error) |err| {
            task.arena.deinit();
            return err;
        }
        server.queue.appendBounded(task) catch {
            defer task.arena.deinit();
            try writeRpcError(task.arena.allocator(), server.out, task.id, -32000, "MCP request queue is full");
            try server.out.flush();
            continue;
        };
        server.wake.signal(server.io);
    }
}

fn handleCancellation(server: *Server, params: ?std.json.Value) void {
    const id = jsonw.field(params orelse return, "requestId") orelse return;
    lock(server);
    defer unlock(server);
    for (server.queue.items) |*task| if (task.cancel(id)) return;
    const active = server.active orelse return;
    if (active.cancel(id)) _ = @import("sqlite.zig").c.sqlite3_interrupt(server.store.db.handle);
}

fn workerMain(server: *Server) void {
    lock(server);
    defer unlock(server);
    while (true) {
        while (server.queue.items.len == 0) {
            if (server.input_closed) return;
            server.wake.waitUncancelable(server.io, &server.mutex);
        }
        var task = server.queue.orderedRemove(0);
        defer task.arena.deinit();
        if (task.cancelled) continue;
        server.active = &task;
        unlock(server);
        const result = processTask(server, &task);
        lock(server);
        server.active = null;
        result catch |err| {
            server.worker_error = err;
            for (server.queue.items) |*pending| pending.arena.deinit();
            server.queue.clearRetainingCapacity();
            return;
        };
    }
}

fn processTask(server: *Server, task: *Task) !void {
    const a = task.arena.allocator();
    var out = Io.Writer.Allocating.init(a);
    if (profileCheck(server)) try writeResponse(server, task, &out.writer);
    const valid = profileCheck(server);
    lock(server);
    defer unlock(server);
    if (task.cancelled) return;
    if (valid) {
        try server.out.writeAll(out.written());
    } else {
        try writeRpcError(a, server.out, task.id, -32000, profile_error);
    }
    try server.out.flush();
}

fn writeResponse(server: *Server, task: *Task, w: *Io.Writer) !void {
    const a = task.arena.allocator();
    const params = task.params;
    if (task.kind == .parse_error) return writeRpcError(a, w, task.id, -32700, "Parse error");
    if (task.kind == .invalid_request) return writeRpcError(a, w, task.id, -32600, "Invalid Request");

    if (std.mem.eql(u8, task.method, "initialize")) {
        if (!transport.supportsProtocolVersion(argStr(params, "protocolVersion")))
            return writeRpcError(a, w, task.id, -32602, "Unsupported protocol version; supported versions: " ++ transport.supported_protocol_version);
        try header(a, w, task.id);
        try w.writeAll(",\"result\":{\"capabilities\":{\"logging\":{},\"prompts\":{\"listChanged\":true},\"tools\":{\"listChanged\":true}},\"protocolVersion\":");
        try jsonw.writeString(w, transport.supported_protocol_version);
        try w.writeAll(",\"serverInfo\":{\"name\":\"ztd\",\"version\":");
        try jsonw.writeString(w, version);
        try w.writeAll("}}}\n");
    } else if (std.mem.eql(u8, task.method, "ping")) {
        try header(a, w, task.id);
        try w.writeAll(",\"result\":{}}\n");
    } else if (std.mem.eql(u8, task.method, "tools/list")) {
        try header(a, w, task.id);
        try w.writeAll(",\"result\":");
        try w.writeAll(if (server.allow_delete) tools_delete else tools_default);
        try w.writeAll("}\n");
    } else if (std.mem.eql(u8, task.method, "prompts/list")) {
        try header(a, w, task.id);
        try w.writeAll(",\"result\":");
        try w.writeAll(prompts_json);
        try w.writeAll("}\n");
    } else if (std.mem.eql(u8, task.method, "prompts/get")) {
        const name = argStr(params, "name");
        if (server.prompts == null)
            server.prompts = std.json.parseFromSliceLeaky(std.json.Value, server.arena, prompt_texts, .{}) catch
                return writeRpcError(a, w, task.id, -32603, "prompt catalog is not available");
        const prompt = jsonw.field(server.prompts.?, name) orelse {
            const text = try std.fmt.allocPrint(a, "unknown prompt \"{s}\"", .{name});
            return writeRpcError(a, w, task.id, -32602, text);
        };
        try header(a, w, task.id);
        try w.writeAll(",\"result\":");
        try jsonw.writeValue(a, w, prompt);
        try w.writeAll("}\n");
    } else if (std.mem.eql(u8, task.method, "tools/call")) {
        const p = params orelse return writeRpcError(a, w, task.id, -32602, "missing params");
        if (p != .object) return writeRpcError(a, w, task.id, -32602, "invalid params");
        const name = argStr(p, "name");
        const args = switch (p.object.get("arguments") orelse std.json.Value.null) {
            .null => null,
            else => |value| value,
        };
        if (server.tools == null)
            server.tools = try std.json.parseFromSliceLeaky(std.json.Value, server.arena, if (server.allow_delete) tools_delete else tools_default, .{});
        try header(a, w, task.id);
        try w.writeAll(",\"result\":{\"content\":[{\"type\":\"text\",\"text\":");
        const payload = callTool(a, server.io, server.store, server.binding, server.allow_delete, server.tools.?, name, args) catch |err| {
            const text = if (err == error.Ztd)
                (if (errors.getFamily() == .scope_denied)
                    "not_found: not found"
                else
                    try std.fmt.allocPrint(a, "{s}: {s}", .{ errors.getFamily().text(), errors.detail() }))
            else
                try std.fmt.allocPrint(a, "io_error: {s}", .{@errorName(err)});
            try jsonw.writeString(w, text);
            return w.writeAll("}],\"isError\":true}}\n");
        };
        const sorted = try sortBytes(a, payload);
        try jsonw.writeString(w, sorted);
        try w.writeAll("}],\"structuredContent\":");
        try w.writeAll(sorted);
        try w.writeAll("}}\n");
    } else {
        try writeRpcError(a, w, task.id, -32601, "Method not found");
    }
}

fn commitGuardBegin(raw: *anyopaque) bool {
    const server: *Server = @ptrCast(@alignCast(raw));
    if (!profileCheck(server)) return false;
    lock(server);
    if (server.active.?.cancelled) {
        unlock(server);
        return false;
    }
    return true;
}

fn commitGuardEnd(raw: *anyopaque) void {
    const server: *Server = @ptrCast(@alignCast(raw));
    unlock(server);
}

fn profileCheck(server: *Server) bool {
    const profile = server.workspace_profile orelse return true;
    if (server.invalidated) return false;
    config.check(server.io, profile) catch {
        server.invalidated = true;
        return false;
    };
    return true;
}

fn writeRpcError(a: std.mem.Allocator, w: *Io.Writer, id: ?std.json.Value, code: i64, message: []const u8) !void {
    try header(a, w, id);
    try w.writeAll(",\"error\":{\"code\":");
    try w.print("{d}", .{code});
    try w.writeAll(",\"message\":");
    try jsonw.writeString(w, message);
    try w.writeAll("}}\n");
}

fn lock(server: *Server) void {
    server.mutex.lockUncancelable(server.io);
}

fn unlock(server: *Server) void {
    server.mutex.unlock(server.io);
}

test "MCP cancellation matches JSON IDs and suppresses the active response" {
    var store = try Store.open(":memory:");
    defer store.close();
    var output: [128]u8 = undefined;
    var writer = Io.Writer.fixed(&output);
    var pending: [1]Task = undefined;
    var server = Server{
        .arena = std.testing.allocator,
        .queue = .initBuffer(&pending),
        .io = std.testing.io,
        .out = &writer,
        .store = &store,
        .binding = undefined,
        .allow_delete = false,
        .workspace_profile = null,
    };

    var request_line = "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"ping\"}".*;
    try server.queue.appendBounded(Task.parse(&request_line));
    const queued = &server.queue.items[0];
    defer queued.arena.deinit();
    @memset(&request_line, 'x');
    try std.testing.expectEqualStrings("ping", queued.method);
    var string_cancel = Task.parse("{\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":\"7\"}}");
    defer string_cancel.arena.deinit();
    handleCancellation(&server, string_cancel.params);
    try std.testing.expect(!queued.cancelled);
    var numeric_cancel = Task.parse("{\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":7}}");
    defer numeric_cancel.arena.deinit();
    handleCancellation(&server, numeric_cancel.params);
    try std.testing.expect(queued.cancelled);

    var active = Task.parse("{\"id\":\"7\",\"method\":\"ping\"}");
    defer active.arena.deinit();
    server.active = &active;
    handleCancellation(&server, string_cancel.params);
    try std.testing.expect(active.cancelled);
    try processTask(&server, &active);
    try std.testing.expectEqual(@as(usize, 0), writer.buffered().len);
}

/// Re-serializes a result payload with sorted object keys, as the Go SDK's
/// map-based structuredContent does.
fn sortBytes(a: std.mem.Allocator, raw: []const u8) ![]const u8 {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{}) catch return raw;
    var aw = Io.Writer.Allocating.init(a);
    try jsonw.writeValue(a, &aw.writer, parsed);
    return aw.written();
}

fn header(a: std.mem.Allocator, w: *Io.Writer, id: ?std.json.Value) !void {
    try w.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
    try jsonw.writeValue(a, w, id orelse .null);
}

// ---------------------------------------------------------------- arguments

fn optArg(a: std.mem.Allocator, args: ?std.json.Value, name: []const u8) !?[]const u8 {
    const v = argStr(args, name);
    if (v.len == 0) return null;
    return try core.dup(a, v);
}

fn argStr(args: ?std.json.Value, name: []const u8) []const u8 {
    const a = args orelse return "";
    return jsonw.strField(a, name) orelse "";
}

fn argOpt(args: ?std.json.Value, name: []const u8) ?[]const u8 {
    const a = args orelse return null;
    return jsonw.strField(a, name);
}

fn argInt(args: ?std.json.Value, name: []const u8) i64 {
    const a = args orelse return 0;
    return jsonw.intField(a, name) orelse 0;
}

fn argRevision(args: ?std.json.Value) !i64 {
    const value = jsonw.field(args orelse return 0, "expected_revision") orelse return 0;
    return switch (value) {
        .integer => |n| if (n >= 0) n else errors.invalid("expected_revision must be a nonnegative integer", .{}),
        else => errors.invalid("expected_revision must be a nonnegative integer", .{}),
    };
}

fn argOptBool(args: ?std.json.Value, name: []const u8) ?bool {
    const a = args orelse return null;
    return jsonw.boolField(a, name);
}

fn argArr(args: ?std.json.Value, name: []const u8) ?[]std.json.Value {
    const a = args orelse return null;
    return jsonw.arrField(a, name);
}

fn argStrings(a: std.mem.Allocator, args: ?std.json.Value, name: []const u8) ![]const []const u8 {
    const raw = argArr(args, name) orelse return &.{};
    const values = try a.alloc([]const u8, raw.len);
    for (raw, values) |item, *value| value.* = if (item == .string) item.string else "";
    return values;
}

fn parseItems(a: std.mem.Allocator, v: ?std.json.Value) ![]const domain.SourceItem {
    const items = argArr(v, "items") orelse return &.{};
    const out = try a.alloc(domain.SourceItem, items.len);
    for (items, 0..) |item, i| {
        out[i] = .{
            .external_id = try core.dup(a, argStr(item, "external_id")),
            .external_revision = try core.dup(a, argStr(item, "external_revision")),
            .original_text = try core.dup(a, argStr(item, "original_text")),
            .source_uri = try core.dupOpt(a, argOpt(item, "source_uri")),
            .occurred_at = try core.dupOpt(a, argOpt(item, "occurred_at")),
            .provider_metadata_summary = try core.dupOpt(a, argOpt(item, "provider_metadata_summary")),
        };
    }
    return out;
}

// ------------------------------------------------------------------- tools

fn callTool(
    arena: std.mem.Allocator,
    io: Io,
    st: *Store,
    b: domain.Binding,
    allow_delete: bool,
    catalog: std.json.Value,
    name: []const u8,
    args: ?std.json.Value,
) ![]const u8 {
    const now = timeutil.now(io);
    try validateToolArgs(catalog, name, args);
    if (std.mem.eql(u8, name, "status")) return std.json.Stringify.valueAlloc(arena, .{
        .profile = b.profile,
        .actor = b.actor,
        .effective_scopes = b.scopes,
    }, .{});
    if (std.mem.eql(u8, name, "capture")) return try toolCapture(arena, st, b, args, now);
    if (std.mem.eql(u8, name, "inbox_next")) return try toolInboxNext(arena, st, b, now);
    if (std.mem.eql(u8, name, "process_capture")) return try toolProcess(arena, st, b, args, now);
    if (std.mem.eql(u8, name, "prepare")) return try toolPrepare(arena, st, b, args, now);
    if (std.mem.eql(u8, name, "commit_plan")) return try toolCommitPlan(arena, st, b, args, now);
    if (std.mem.eql(u8, name, "focus_start")) return try toolFocusStart(arena, st, b, args, now);
    if (std.mem.eql(u8, name, "checkpoint")) return try toolCheckpoint(arena, st, b, args, now);
    if (std.mem.eql(u8, name, "focus_finish")) return try toolFocusFinish(arena, st, b, args, now);
    if (std.mem.eql(u8, name, "record_review")) return try toolReview(arena, st, b, args, now);
    if (std.mem.eql(u8, name, "sources")) return try toolSources(arena, st, b);
    if (std.mem.eql(u8, name, "record_source_review")) return try toolSourceReview(arena, st, b, args, now);
    if (std.mem.eql(u8, name, "find")) return try toolFind(arena, st, b, args);
    if (std.mem.eql(u8, name, "read")) return try toolRead(arena, st, b, args);
    if (std.mem.eql(u8, name, "doc_search")) return try toolDocSearch(arena, st, b, args);
    if (std.mem.eql(u8, name, "doc_get")) return try toolDocGet(arena, st, b, args);
    if (std.mem.eql(u8, name, "doc_related")) return try toolDocRelated(arena, st, b, args);
    if (std.mem.eql(u8, name, "doc_put")) return try toolDocPut(arena, st, b, args, now);
    if (std.mem.eql(u8, name, "trace")) return try toolTrace(arena, st, b, args);
    if (allow_delete and std.mem.eql(u8, name, "delete_source")) return try toolDeleteSource(arena, st, b, args, now);
    return errors.invalid("unknown tool \"{s}\"", .{name});
}

/// Rejects the arguments a tool's own inputSchema forbids: unknown properties
/// when `additionalProperties` is false, and any missing `required` entry.
/// Only the two rules the schemas state are enforced; the typed handlers
/// validate the values themselves.
fn validateToolArgs(root: std.json.Value, name: []const u8, args: ?std.json.Value) !void {
    if (root != .object) return;
    const tools = jsonw.arrField(root, "tools") orelse return;
    for (tools) |tool| {
        if (tool != .object) continue;
        const tool_name = jsonw.strField(tool, "name") orelse continue;
        if (!std.mem.eql(u8, tool_name, name)) continue;
        const schema = jsonw.field(tool, "inputSchema") orelse return;
        if (schema != .object) return;
        const props = jsonw.field(schema, "properties");

        if (args) |given| {
            if (given != .object) return errors.invalid("tool arguments must be an object", .{});
            if (props) |p| {
                if (p == .object) {
                    const closed = jsonw.boolField(schema, "additionalProperties") orelse true;
                    if (!closed) {
                        var it = given.object.iterator();
                        while (it.next()) |kv| {
                            if (p.object.get(kv.key_ptr.*) == null) {
                                return errors.invalid("additional properties: \"{s}\" is not part of the {s} schema", .{ kv.key_ptr.*, name });
                            }
                        }
                    }
                }
            }
        }
        const required = jsonw.arrField(schema, "required") orelse return;
        for (required) |field| {
            if (field != .string) continue;
            const present = if (args) |given|
                (given == .object and given.object.get(field.string) != null)
            else
                false;
            if (!present) return errors.invalid("required: missing \"{s}\" for {s}", .{ field.string, name });
        }
        return;
    }
}

fn toolCapture(a: std.mem.Allocator, st: *Store, b: domain.Binding, args: ?std.json.Value, now: timeutil.Timestamp) ![]const u8 {
    const source = argStr(args, "source_id");
    const cap = core.capture(st, a, .{
        .binding = b,
        .key = try core.dup(a, argStr(args, "idempotency_key")),
        .text = try core.dup(a, argStr(args, "text")),
        .source_id = try core.dup(a, source),
    }, now) catch |err| {
        // A missing source answers the same not_found as an out-of-scope one.
        if (source.len > 0 and err == error.Ztd) {
            const fam = errors.getFamily();
            if (fam == .not_found or fam == .scope_denied) return errors.fail(.not_found, "not found", .{});
        }
        return err;
    };
    return jsonw.encodeObject(a, cap);
}

fn toolInboxNext(a: std.mem.Allocator, st: *Store, b: domain.Binding, now: timeutil.Timestamp) ![]const u8 {
    const cap = try core.inboxNext(st, a, b, now);
    const stats = try core.inboxStats(st, a, b, now);
    return compact.inbox(a, cap, stats);
}

fn toolProcess(a: std.mem.Allocator, st: *Store, b: domain.Binding, args: ?std.json.Value, now: timeutil.Timestamp) ![]const u8 {
    var outcome = domain.Outcome{
        .kind = argStr(args, "outcome"),
        .titles = try argStrings(a, args, "titles"),
    };
    outcome.project_id = try optArg(a, args, "project_id");
    if (args) |value| {
        if (jsonw.field(value, "external_ref")) |raw_ref| {
            const ref = std.json.parseFromValue(domain.ExternalRef, a, raw_ref, .{}) catch
                return errors.invalid("external_ref must be an object with valid provider, id and HTTPS url", .{});
            outcome.external_ref = ref.value;
        }
    }
    outcome.area_id = try optArg(a, args, "area_id");
    outcome.context_id = try optArg(a, args, "context_id");
    outcome.waiting_on = (try optArg(a, args, "waiting_on")) orelse "";
    outcome.reason = (try optArg(a, args, "reason")) orelse "";
    outcome.result_evidence = (try optArg(a, args, "result_evidence")) orelse "";
    if (argStr(args, "review_after").len > 0) {
        const t = timeutil.parseDate(argStr(args, "review_after")) catch
            return errors.invalid("review_after must be YYYY-MM-DD", .{});
        outcome.review_after = try core.fmtTs(a, t);
    }
    const res = try core.process(st, a, .{
        .binding = b,
        .key = try core.dup(a, argStr(args, "idempotency_key")),
        .id = try core.dup(a, argStr(args, "capture_id")),
        .expected = try argRevision(args),
        .outcome = outcome,
    }, (try optArg(a, args, "decision")) orelse "", now);
    var aw = Io.Writer.Allocating.init(a);
    var o = try jsonw.Obj.init(&aw.writer);
    var c = try o.obj("capture");
    try res.capture.write(&c);
    try c.end();
    if (res.work_items.len > 0) {
        var arr = try o.arr("work_items");
        for (res.work_items) |item| {
            var io_item = try arr.obj();
            try item.write(&io_item);
            try io_item.end();
        }
        try arr.end();
    }
    try o.end();
    return aw.written();
}

fn toolPrepare(a: std.mem.Allocator, st: *Store, b: domain.Binding, args: ?std.json.Value, now: timeutil.Timestamp) ![]const u8 {
    if (argOptBool(args, "packet") orelse false) {
        return core.preparePacket(st, a, b, try core.dup(a, argStr(args, "date")), now);
    }
    const brief = try core.prepare(st, a, b, try core.dup(a, argStr(args, "date")), now, false);
    return jsonw.encodeObject(a, brief);
}

fn toolCommitPlan(a: std.mem.Allocator, st: *Store, b: domain.Binding, args: ?std.json.Value, now: timeutil.Timestamp) ![]const u8 {
    var items: []const core.PlanItemCmd = &.{};
    if (argArr(args, "items")) |raw| {
        const list = try a.alloc(core.PlanItemCmd, raw.len);
        for (raw, 0..) |it, i| {
            list[i] = .{
                .work_item_id = try core.dup(a, argStr(it, "work_item_id")),
                .role = try core.dup(a, argStr(it, "role")),
                .position = @intCast(i),
            };
        }
        items = list;
    }
    const plan = try core.commitPlan(st, a, .{
        .binding = b,
        .key = try core.dup(a, argStr(args, "idempotency_key")),
        .kind = try core.dup(a, argStr(args, "kind")),
        .period = try core.dup(a, argStr(args, "period")),
        .expected = try argRevision(args),
        .override_id = try core.dup(a, argStr(args, "override_id")),
        .items = items,
    }, (try optArg(a, args, "decision")) orelse "", now);
    return jsonw.encodeObject(a, plan);
}

fn toolFocusStart(a: std.mem.Allocator, st: *Store, b: domain.Binding, args: ?std.json.Value, now: timeutil.Timestamp) ![]const u8 {
    const res = try core.startFocus(st, a, .{
        .binding = b,
        .key = try core.dup(a, argStr(args, "idempotency_key")),
        .item = try core.dup(a, argStr(args, "work_item_id")),
    }, now);
    var aw = Io.Writer.Allocating.init(a);
    var o = try jsonw.Obj.init(&aw.writer);
    var f = try o.obj("focus");
    try res.focus.write(&f);
    try f.end();
    if (res.checkpoints.len > 0) {
        var arr = try o.arr("checkpoints");
        for (res.checkpoints) |cp| {
            var item = try arr.obj();
            try cp.write(&item);
            try item.end();
        }
        try arr.end();
    }
    try o.end();
    return aw.written();
}

fn toolCheckpoint(a: std.mem.Allocator, st: *Store, b: domain.Binding, args: ?std.json.Value, now: timeutil.Timestamp) ![]const u8 {
    const cp = try core.recordCheckpoint(st, a, .{
        .binding = b,
        .key = try core.dup(a, argStr(args, "idempotency_key")),
        .item = try core.dup(a, argStr(args, "work_item_id")),
        .result = try core.dup(a, argStr(args, "result")),
        .evidence = try argStrings(a, args, "evidence"),
        .uncertain = try core.dup(a, argStr(args, "uncertainties")),
        .next_action = try core.dup(a, argStr(args, "next_action")),
    }, now);
    return jsonw.encodeObject(a, cp);
}

fn toolFocusFinish(a: std.mem.Allocator, st: *Store, b: domain.Binding, args: ?std.json.Value, now: timeutil.Timestamp) ![]const u8 {
    const f = try core.finishFocus(st, a, .{
        .binding = b,
        .key = try core.dup(a, argStr(args, "idempotency_key")),
        .focus = try core.dup(a, argStr(args, "focus_id")),
        .outcome = try core.dup(a, argStr(args, "outcome")),
    }, now);
    return jsonw.encodeObject(a, f);
}

fn toolReview(a: std.mem.Allocator, st: *Store, b: domain.Binding, args: ?std.json.Value, now: timeutil.Timestamp) ![]const u8 {
    const r = try core.recordReview(st, a, .{
        .binding = b,
        .key = try core.dup(a, argStr(args, "idempotency_key")),
        .kind = try core.dup(a, argStr(args, "kind")),
        .period = try core.dup(a, argStr(args, "period")),
        .outcomes = try core.dup(a, argStr(args, "outcomes")),
        .coverage = try core.dup(a, argStr(args, "coverage")),
        .complete = argOptBool(args, "complete") orelse true,
    }, argOptBool(args, "derive") orelse false, "", now);
    return jsonw.encodeObject(a, r);
}

fn toolSources(a: std.mem.Allocator, st: *Store, b: domain.Binding) ![]const u8 {
    const sources = try core.listSources(st, a, b);
    var aw = Io.Writer.Allocating.init(a);
    var o = try jsonw.Obj.init(&aw.writer);
    var arr = try o.arr("sources");
    for (sources) |src| {
        var item = try arr.obj();
        try src.write(&item);
        try item.end();
    }
    try arr.end();
    try o.end();
    return aw.written();
}

fn toolSourceReview(a: std.mem.Allocator, st: *Store, b: domain.Binding, args: ?std.json.Value, now: timeutil.Timestamp) ![]const u8 {
    var kind = try core.dup(a, argStr(args, "result_kind"));
    if (kind.len == 0) kind = "reported";
    if (!std.mem.eql(u8, kind, "reported")) {
        return errors.invalid("observed coverage requires a trusted host adapter; only reported is accepted here", .{});
    }
    const res = try core.recordSourceReview(st, a, .{
        .binding = b,
        .source_id = try core.dup(a, argStr(args, "source_id")),
        .batch_id = try core.dup(a, argStr(args, "batch_id")),
        .key = try core.dup(a, argStr(args, "idempotency_key")),
        .result_kind = kind,
        .retrieval = try domain.SourceRetrieval.fromValue(a, jsonw.field(args orelse .null, "retrieval")),
        .items = try parseItems(a, args),
    }, now);
    return compact.sourceReview(a, res, false);
}

fn toolFind(a: std.mem.Allocator, st: *Store, b: domain.Binding, args: ?std.json.Value) ![]const u8 {
    var limit = argInt(args, "limit");
    if (limit <= 0) limit = 8;
    if (limit > 20) limit = 20;
    const items = try core.find(st, a, b, try core.dup(a, argStr(args, "query")), limit);
    var aw = Io.Writer.Allocating.init(a);
    var o = try jsonw.Obj.init(&aw.writer);
    if (items.len == 0) {
        try o.raw("items", "null");
    } else {
        var arr = try o.arr("items");
        for (items) |item| {
            var w = try arr.obj();
            try item.write(&w);
            try w.end();
        }
        try arr.end();
    }
    try o.end();
    return aw.written();
}

fn toolRead(a: std.mem.Allocator, st: *Store, b: domain.Binding, args: ?std.json.Value) ![]const u8 {
    const ids = argArr(args, "ids") orelse {
        return errors.invalid("ids is required", .{});
    };
    if (ids.len == 0) return errors.invalid("ids is required", .{});
    if (ids.len > 5) return errors.invalid("at most 5 ids", .{});

    var aw = Io.Writer.Allocating.init(a);
    var o = try jsonw.Obj.init(&aw.writer);
    var captures: std.ArrayList(domain.Capture) = .empty;
    var work_items: std.ArrayList(domain.WorkItem) = .empty;
    var checkpoints = std.StringHashMap(?domain.Checkpoint).init(a);
    for (ids) |idv| {
        const id = switch (idv) {
            .string => |s| s,
            else => "",
        };
        if (std.mem.startsWith(u8, id, "C-")) {
            const cap = core.getCapture(st, a, b, id) catch |err| {
                if (err == error.Ztd) return readError(err);
                return err;
            };
            try captures.append(a, cap);
        } else if (std.mem.startsWith(u8, id, "T-")) {
            const pair = core.getWorkItemWithCheckpoint(st, a, b, id) catch |err| {
                if (err == error.Ztd) return readError(err);
                return err;
            };
            try work_items.append(a, pair.item);
            try checkpoints.put(try core.dup(a, id), pair.checkpoint);
        } else {
            return errors.invalid("unknown id \"{s}\"", .{id});
        }
    }
    if (captures.items.len > 0) {
        var arr = try o.arr("captures");
        for (captures.items) |cap| {
            var item = try arr.obj();
            try cap.write(&item);
            try item.end();
        }
        try arr.end();
    }
    if (work_items.items.len > 0) {
        var arr = try o.arr("work_items");
        for (work_items.items) |wi| {
            var item = try arr.obj();
            try wi.write(&item);
            try item.end();
        }
        try arr.end();
    }
    if (checkpoints.count() > 0) {
        var map_obj = try o.obj("checkpoints");
        var it = checkpoints.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.*) |cp| {
                var item = try map_obj.obj(entry.key_ptr.*);
                try cp.write(&item);
                try item.end();
            } else {
                try map_obj.raw(entry.key_ptr.*, "null");
            }
        }
        try map_obj.end();
    }
    try o.end();
    return aw.written();
}

fn readError(err: anyerror) anyerror {
    if (err != error.Ztd) return err;
    const fam = errors.getFamily();
    if (fam == .not_found or fam == .scope_denied) return errors.fail(.not_found, "not found", .{});
    return err;
}

fn toolDocSearch(a: std.mem.Allocator, st: *Store, b: domain.Binding, args: ?std.json.Value) ![]const u8 {
    const hits = try core.searchDocumentsBy(
        st,
        a,
        b,
        try core.dup(a, argStr(args, "query")),
        try core.dup(a, argStr(args, "kind")),
        (try optArg(a, args, "record_kind")) orelse "",
        argInt(args, "limit"),
    );
    var shown = hits.len;
    while (true) {
        var aw = Io.Writer.Allocating.init(a);
        var o = try jsonw.Obj.init(&aw.writer);
        var arr = try o.arr("hits");
        for (hits[0..shown]) |h| {
            var item = try arr.obj();
            var d = try item.obj("document");
            try h.document.write(&d);
            try d.end();
            try item.float("rank", h.rank);
            try item.str("snippet", h.snippet);
            try item.end();
        }
        try arr.end();
        if (shown < hits.len) {
            try o.boolean("truncated", true);
            try o.int("omitted", @intCast(hits.len - shown));
        }
        try o.end();
        if (aw.written().len <= core.doc_search_cap or shown <= 1) return aw.written();
        shown -= 1;
    }
}

fn docScope(args: ?std.json.Value) ![]const u8 {
    const scope = argOpt(args, "scope") orelse return "";
    if (std.mem.trim(u8, scope, " \t\n\r\x0b\x0c").len == 0) {
        return errors.invalid("scope must not be blank", .{});
    }
    return scope;
}

fn toolDocGet(a: std.mem.Allocator, st: *Store, b: domain.Binding, args: ?std.json.Value) ![]const u8 {
    const d = try core.getDocument(st, a, b, try core.dup(a, argStr(args, "kind")), try core.dup(a, argStr(args, "slug")), try docScope(args));
    return jsonw.encodeObject(a, d);
}

fn toolDocRelated(a: std.mem.Allocator, st: *Store, b: domain.Binding, args: ?std.json.Value) ![]const u8 {
    const source = try core.getDocument(st, a, b, try core.dup(a, argStr(args, "kind")), try core.dup(a, argStr(args, "slug")), try docScope(args));
    const all = try core.listDocuments(st, a, b, "");
    const doc = @import("docs.zig");
    const rel = try doc.relatedDocuments(a, all, source);
    var aw = Io.Writer.Allocating.init(a);
    var o = try jsonw.Obj.init(&aw.writer);
    try doc.writeRelations(&o, rel);
    try o.end();
    return aw.written();
}

/// `options` may arrive as a JSON array (schema) or as a pre-encoded string.
fn optionsArg(a: std.mem.Allocator, args: ?std.json.Value) ![]const u8 {
    const v = jsonw.field(args orelse return "", "options") orelse return "";
    return switch (v) {
        .null => "",
        .string => |str| try core.dup(a, str),
        else => blk: {
            var aw = Io.Writer.Allocating.init(a);
            try jsonw.writeValue(a, &aw.writer, v);
            break :blk aw.written();
        },
    };
}

fn toolTrace(a: std.mem.Allocator, st: *Store, b: domain.Binding, args: ?std.json.Value) ![]const u8 {
    const id = argStr(args, "id");
    const t = core.traceEntity(st, a, b, id) catch |err| return readError(err);
    return compact.trace(a, t);
}

fn toolDocPut(a: std.mem.Allocator, st: *Store, b: domain.Binding, args: ?std.json.Value, now: timeutil.Timestamp) ![]const u8 {
    const scope = argStr(args, "scope");
    if (std.mem.trim(u8, scope, " \t\n\r\x0b\x0c").len == 0) {
        return errors.invalid("scope is required", .{});
    }
    const slug = argStr(args, "slug");
    const title = argStr(args, "title");
    const body = argStr(args, "body");
    if (slug.len + title.len + body.len > max_doc_put_bytes) {
        return errors.invalid("combined slug, title and body exceed {d} bytes", .{max_doc_put_bytes});
    }
    const d = try core.putDocument(st, a, .{
        .binding = b,
        .scope = try core.dup(a, scope),
        .kind = "knowledge",
        .slug = try core.dup(a, slug),
        .title = try core.dup(a, title),
        .body = try core.dup(a, body),
        .status = "draft",
        .expected = try argRevision(args),
        .draft_only = true,
        .record_kind = (try optArg(a, args, "record_kind")) orelse "",
        .rationale = (try optArg(a, args, "rationale")) orelse "",
        .options_json = try optionsArg(a, args),
        .evidence = try argStrings(a, args, "evidence"),
    }, now);
    return jsonw.encodeObject(a, d);
}

fn toolDeleteSource(a: std.mem.Allocator, st: *Store, b: domain.Binding, args: ?std.json.Value, now: timeutil.Timestamp) ![]const u8 {
    const src = core.deleteSource(st, a, b, try core.dup(a, argStr(args, "source_id")), try core.dup(a, argStr(args, "idempotency_key")), now) catch |err| {
        // A missing source and one outside the binding answer alike, so a
        // model cannot probe the registry through deletion.
        if (err == error.Ztd) {
            const fam = errors.getFamily();
            if (fam == .not_found or fam == .scope_denied) return errors.fail(.not_found, "not found", .{});
        }
        return err;
    };
    var aw = Io.Writer.Allocating.init(a);
    var o = try jsonw.Obj.init(&aw.writer);
    var inner = try o.obj("source");
    try src.write(&inner);
    try inner.end();
    try o.end();
    return aw.written();
}

test "each MCP source schema declares every field the source writer can emit" {
    const catalog = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, tools_delete, .{});
    defer catalog.deinit();
    var checked: usize = 0;
    for (jsonw.arrField(catalog.value, "tools").?) |tool| {
        const output = jsonw.field(tool, "outputSchema") orelse continue;
        const variants = jsonw.arrField(output, "oneOf") orelse &.{output};
        for (variants) |variant| {
            const props = jsonw.field(variant, "properties") orelse continue;
            const source = if (std.mem.eql(u8, argStr(tool, "name"), "delete_source"))
                jsonw.field(props, "source").?
            else
                jsonw.field(jsonw.field(props, "sources") orelse continue, "items").?;
            const fields = jsonw.field(source, "properties").?;
            for (domain.source_specs) |spec| try std.testing.expect(fields.object.contains(spec.json));
            checked += 1;
        }
    }
    try std.testing.expectEqual(3, checked);
}

test "the delete bundle is the default bundle plus delete_source" {
    const a = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const ar = arena_state.allocator();

    const base = try std.json.parseFromSlice(std.json.Value, ar, tools_default, .{});
    const with_delete = try std.json.parseFromSlice(std.json.Value, ar, tools_delete, .{});
    const base_tools = base.value.object.get("tools").?.array.items;
    const del_tools = with_delete.value.object.get("tools").?.array.items;
    try std.testing.expectEqual(base_tools.len + 1, del_tools.len);

    var names = std.StringHashMap(void).init(ar);
    for (base_tools) |tool| try names.put(tool.object.get("name").?.string, {});
    var extra: ?[]const u8 = null;
    for (del_tools) |tool| {
        const name = tool.object.get("name").?.string;
        if (names.contains(name)) continue;
        try std.testing.expect(extra == null);
        extra = name;
    }
    try std.testing.expectEqualStrings("delete_source", extra.?);
}
