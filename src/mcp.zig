//! MCP JSON-RPC 2.0 server over stdio.

const std = @import("std");
const Io = std.Io;
const jsonw = @import("json.zig");
const domain = @import("domain.zig");

const store_mod = @import("store/store.zig");
const errors = @import("errors.zig");
const version = @import("version.zig").version;
const config = @import("config.zig");
const tools = @import("mcp/tools.zig");

const supported_protocol_version = "2025-06-18";

fn supportsProtocolVersion(value: []const u8) bool {
    return std.mem.eql(u8, value, supported_protocol_version);
}

fn sameId(a: std.json.Value, b: std.json.Value) bool {
    return switch (a) {
        .integer => |n| b == .integer and n == b.integer,
        .float => |n| b == .float and n == b.float,
        .number_string => |n| b == .number_string and std.mem.eql(u8, n, b.number_string),
        .string => |s| b == .string and std.mem.eql(u8, s, b.string),
        else => false,
    };
}

test "cancellation IDs distinguish strings from numeric IDs" {
    try std.testing.expect(sameId(.{ .integer = 7 }, .{ .integer = 7 }));
    try std.testing.expect(!sameId(.{ .integer = 7 }, .{ .string = "7" }));
    try std.testing.expect(!sameId(.{ .string = "7" }, .{ .integer = 7 }));
}

test "protocol negotiation only accepts the supported revision" {
    try std.testing.expect(supportsProtocolVersion("2025-06-18"));
    try std.testing.expect(!supportsProtocolVersion("2030-01-01"));
}

const Store = store_mod.Store;

const max_line_bytes = 4 << 20;
const profile_error = "workspace profile changed; MCP session invalidated";
const prompts_json = @embedFile("mcp/assets/prompts.json");
const prompt_texts = @embedFile("mcp/assets/prompt_texts.json");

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
        if (!sameId(self.id orelse return false, id)) return false;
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
        if (!supportsProtocolVersion(tools.argStr(params, "protocolVersion")))
            return writeRpcError(a, w, task.id, -32602, "Unsupported protocol version; supported versions: " ++ supported_protocol_version);
        try header(a, w, task.id);
        try w.writeAll(",\"result\":{\"capabilities\":{\"logging\":{},\"prompts\":{\"listChanged\":true},\"tools\":{\"listChanged\":true}},\"protocolVersion\":");
        try jsonw.writeString(w, supported_protocol_version);
        try w.writeAll(",\"serverInfo\":{\"name\":\"ztd\",\"version\":");
        try jsonw.writeString(w, version);
        try w.writeAll("}}}\n");
    } else if (std.mem.eql(u8, task.method, "ping")) {
        try header(a, w, task.id);
        try w.writeAll(",\"result\":{}}\n");
    } else if (std.mem.eql(u8, task.method, "tools/list")) {
        try header(a, w, task.id);
        try w.writeAll(",\"result\":");
        try w.writeAll(if (server.allow_delete) tools.tools_delete else tools.tools_default);
        try w.writeAll("}\n");
    } else if (std.mem.eql(u8, task.method, "prompts/list")) {
        try header(a, w, task.id);
        try w.writeAll(",\"result\":");
        try w.writeAll(prompts_json);
        try w.writeAll("}\n");
    } else if (std.mem.eql(u8, task.method, "prompts/get")) {
        const name = tools.argStr(params, "name");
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
        const name = tools.argStr(p, "name");
        const args = switch (p.object.get("arguments") orelse std.json.Value.null) {
            .null => null,
            else => |value| value,
        };
        if (server.tools == null)
            server.tools = try std.json.parseFromSliceLeaky(std.json.Value, server.arena, if (server.allow_delete) tools.tools_delete else tools.tools_default, .{});
        try header(a, w, task.id);
        try w.writeAll(",\"result\":{\"content\":[{\"type\":\"text\",\"text\":");
        const payload = tools.callTool(a, server.io, server.store, server.binding, server.allow_delete, server.tools.?, name, args) catch |err| {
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
