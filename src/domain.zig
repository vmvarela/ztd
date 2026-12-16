const std = @import("std");
const json = @import("json.zig");
const schema = @import("schema.zig");

pub const Binding = struct {
    profile: []const u8,
    actor: []const u8,
    scopes: []const []const u8,

    pub fn validate(self: Binding) error{Invalid}!void {
        if (std.mem.trim(u8, self.profile, " \t\n\r").len == 0) return error.Invalid;
        if (std.mem.trim(u8, self.actor, " \t\n\r").len == 0) return error.Invalid;
        if (self.scopes.len == 0) return error.Invalid;
    }

    pub fn allows(self: Binding, scope: []const u8) bool {
        for (self.scopes) |s| if (std.mem.eql(u8, s, scope)) return true;
        return false;
    }
};

pub const Scope = struct {
    id: []const u8,
    name: []const u8,
    kind: []const u8,
    created_at: []const u8,

    pub const write = schema.write;
    pub const fields = [_]schema.FieldSpec{
        .{ .name = "id", .kind = .text },
        .{ .name = "name", .kind = .text },
        .{ .name = "kind", .kind = .text },
        .{ .name = "created_at", .kind = .text },
    };
};

pub const Profile = struct {
    id: []const u8,
    name: []const u8,
    kind: []const u8,
    owner_actor: []const u8,
    timezone: []const u8,
    status: []const u8,
    scopes: []const []const u8,

    pub const write = schema.write;
    pub const fields = [_]schema.FieldSpec{
        .{ .name = "id", .kind = .text },
        .{ .name = "name", .kind = .text },
        .{ .name = "kind", .kind = .text },
        .{ .name = "owner_actor", .json_key = "owner_actor_id", .kind = .text },
        .{ .name = "timezone", .kind = .text },
        .{ .name = "status", .kind = .text },
        .{ .name = "scopes", .kind = .array_str },
    };
};

pub const ExternalRef = struct {
    provider: []const u8,
    id: []const u8,
    url: []const u8,

    pub const write = schema.write;
    pub const fields = [_]schema.FieldSpec{
        .{ .name = "id", .kind = .text },
        .{ .name = "provider", .kind = .text },
        .{ .name = "url", .kind = .text },
    };
};

pub const Outcome = struct {
    kind: []const u8 = "",
    titles: []const []const u8 = &.{},
    project_id: ?[]const u8 = null,
    area_id: ?[]const u8 = null,
    context_id: ?[]const u8 = null,
    waiting_on: []const u8 = "",
    review_after: ?[]const u8 = null,
    reason: []const u8 = "",
    result_evidence: []const u8 = "",
    external_ref: ?ExternalRef = null,

    pub const write = schema.write;
    pub const fields = [_]schema.FieldSpec{
        .{ .name = "kind", .kind = .text },
        .{ .name = "titles", .kind = .array_str_nonempty },
        .{ .name = "project_id", .kind = .opt_text },
        .{ .name = "area_id", .kind = .opt_text },
        .{ .name = "context_id", .kind = .opt_text },
        .{ .name = "waiting_on", .kind = .empty_text },
        .{ .name = "review_after", .kind = .opt_text },
        .{ .name = "reason", .kind = .empty_text },
        .{ .name = "result_evidence", .kind = .empty_text },
        .{ .name = "external_ref", .kind = .opt_obj },
    };
};

pub const Capture = struct {
    id: []const u8,
    scope: []const u8,
    source_id: []const u8,
    external_id: ?[]const u8 = null,
    external_revision: ?[]const u8 = null,
    original_text: []const u8,
    content_hash: []const u8,
    source_uri: ?[]const u8 = null,
    occurred_at: ?[]const u8 = null,
    captured_at: []const u8,
    state: []const u8,
    outcome: ?*const Outcome = null,
    review_after: ?[]const u8 = null,
    revision: i64,

    pub const write = schema.write;
    pub const fields = [_]schema.FieldSpec{
        .{ .name = "id", .kind = .text },
        .{ .name = "scope", .kind = .text },
        .{ .name = "source_id", .kind = .text },
        .{ .name = "external_id", .kind = .opt_text },
        .{ .name = "external_revision", .kind = .opt_text },
        .{ .name = "original_text", .kind = .text },
        .{ .name = "content_hash", .kind = .text },
        .{ .name = "source_uri", .kind = .opt_text },
        .{ .name = "occurred_at", .kind = .opt_text },
        .{ .name = "captured_at", .kind = .text },
        .{ .name = "state", .json_key = "processing_state", .kind = .text, .fallback = "pending" },
        .{ .name = "outcome", .json_key = "processing_outcome", .kind = .opt_obj },
        .{ .name = "review_after", .kind = .opt_text },
        .{ .name = "revision", .kind = .int },
    };
};

pub const WorkItem = struct {
    id: []const u8,
    scope: []const u8,
    area_id: ?[]const u8 = null,
    project_id: ?[]const u8 = null,
    context_id: ?[]const u8 = null,
    title: []const u8,
    origin_capture_id: ?[]const u8 = null,
    lifecycle: []const u8,
    waiting_on: []const u8 = "",
    due_at: ?[]const u8 = null,
    closure_kind: []const u8 = "",
    closed_at: ?[]const u8 = null,
    resolution: []const u8 = "",
    custom_fields_json: ?[]const u8 = null,
    external_ref_json: ?[]const u8 = null,
    revision: i64,
    created_at: []const u8,
    updated_at: []const u8,

    pub const write = schema.write;
    pub const fields = [_]schema.FieldSpec{
        .{ .name = "id", .kind = .text, .column = 0 },
        .{ .name = "scope", .kind = .text, .column = 1 },
        .{ .name = "area_id", .kind = .opt_text, .column = 2 },
        .{ .name = "project_id", .kind = .opt_text, .column = 3 },
        .{ .name = "context_id", .kind = .opt_text, .column = 4 },
        .{ .name = "title", .kind = .text, .column = 5 },
        .{ .name = "origin_capture_id", .kind = .opt_text, .column = 6 },
        .{ .name = "lifecycle", .kind = .text, .column = 7, .fallback = "next" },
        .{ .name = "waiting_on", .kind = .empty_text, .column = 8 },
        .{ .name = "due_at", .kind = .opt_text, .column = 9 },
        .{ .name = "closure_kind", .kind = .empty_text, .column = 10 },
        .{ .name = "closed_at", .kind = .opt_text, .column = 11 },
        .{ .name = "resolution", .kind = .empty_text, .column = 12 },
        .{ .name = "custom_fields_json", .json_key = "custom_fields", .kind = .opt_json_nonempty, .column = 16 },
        .{ .name = "external_ref_json", .json_key = "external_ref", .kind = .opt_json_nonempty, .column = 17 },
        .{ .name = "revision", .kind = .int, .column = 13 },
        .{ .name = "created_at", .kind = .{ .ts = "work_items.created_at" }, .column = 14 },
        .{ .name = "updated_at", .kind = .{ .ts = "work_items.updated_at" }, .column = 15 },
    };
};

pub const Checkpoint = struct {
    id: []const u8,
    scope: []const u8,
    work_item_id: []const u8,
    result: []const u8,
    evidence_refs_json: ?[]const u8 = null,
    uncertainties: []const u8 = "",
    next_action: []const u8 = "",
    created_at: []const u8,
    revision: i64,

    pub const write = schema.write;
    pub const fields = [_]schema.FieldSpec{
        .{ .name = "id", .kind = .text, .column = 0 },
        .{ .name = "scope", .kind = .text, .column = 1 },
        .{ .name = "work_item_id", .kind = .text, .column = 2 },
        .{ .name = "result", .kind = .text, .column = 3 },
        .{ .name = "evidence_refs_json", .json_key = "evidence_refs", .kind = .opt_json, .column = 4 },
        .{ .name = "uncertainties", .kind = .empty_text, .column = 5 },
        .{ .name = "next_action", .kind = .empty_text, .column = 6 },
        .{ .name = "created_at", .kind = .{ .ts = "checkpoints.created_at" }, .column = 8 },
        .{ .name = "revision", .kind = .int, .column = 7 },
    };
};

pub const ConfigEntry = struct {
    id: []const u8,
    existed: bool,
};

/// One Markdown-shaped record identified by (scope, kind, slug). The v3
/// record fields stay absent from JSON when unset, so v2-shaped documents
/// keep their exact output.
pub const Document = struct {
    id: []const u8,
    scope: []const u8,
    kind: []const u8,
    slug: []const u8,
    title: []const u8,
    body: []const u8,
    status: []const u8,
    revision: i64,
    created_at: []const u8,
    updated_at: []const u8,
    record_kind: ?[]const u8 = null,
    rationale: ?[]const u8 = null,
    options_json: ?[]const u8 = null,
    approved_by: ?[]const u8 = null,
    approved_at: ?[]const u8 = null,
    valid_from: ?[]const u8 = null,
    supersedes_id: ?[]const u8 = null,

    pub const write = schema.write;
    pub const fields = [_]schema.FieldSpec{
        .{ .name = "id", .kind = .text, .column = 0 },
        .{ .name = "scope", .kind = .text, .column = 1 },
        .{ .name = "kind", .kind = .text, .column = 2 },
        .{ .name = "slug", .kind = .text, .column = 3 },
        .{ .name = "title", .kind = .text, .column = 4 },
        .{ .name = "body", .kind = .text, .column = 5 },
        .{ .name = "status", .kind = .text, .column = 6 },
        .{ .name = "revision", .kind = .int, .column = 7 },
        .{ .name = "created_at", .kind = .{ .ts = "documents.created_at" }, .column = 8 },
        .{ .name = "updated_at", .kind = .{ .ts = "documents.updated_at" }, .column = 9 },
        .{ .name = "record_kind", .kind = .opt_text, .column = 10 },
        .{ .name = "rationale", .kind = .opt_text, .column = 11 },
        .{ .name = "options_json", .json_key = "options", .kind = .raw, .column = 12 },
        .{ .name = "approved_by", .kind = .opt_text, .column = 13 },
        .{ .name = "approved_at", .kind = .opt_text, .column = 14 },
        .{ .name = "valid_from", .kind = .opt_text, .column = 15 },
        .{ .name = "supersedes_id", .kind = .opt_text, .column = 16 },
    };
};

pub const Context = struct {
    id: []const u8,
    scope: []const u8,
    name: []const u8,
    revision: i64,

    pub const write = schema.write;
    pub const fields = [_]schema.FieldSpec{
        .{ .name = "id", .kind = .text },
        .{ .name = "scope", .kind = .text },
        .{ .name = "name", .kind = .text },
        .{ .name = "revision", .kind = .int },
    };
};

pub const Project = struct {
    id: []const u8,
    scope: []const u8,
    area_id: ?[]const u8,
    desired_outcome: []const u8,
    status: []const u8,
    repo_url: []const u8,
    clone_path: []const u8,
    revision: i64,

    pub const write = schema.write;
    pub const fields = [_]schema.FieldSpec{
        .{ .name = "id", .kind = .text, .column = 0 },
        .{ .name = "scope", .kind = .text, .column = 1 },
        .{ .name = "area_id", .kind = .opt_text, .column = 2 },
        .{ .name = "desired_outcome", .kind = .text, .column = 3 },
        .{ .name = "status", .kind = .text, .column = 4 },
        .{ .name = "repo_url", .kind = .empty_text, .column = 5 },
        .{ .name = "clone_path", .kind = .empty_text, .column = 6 },
        .{ .name = "revision", .kind = .int, .column = 7 },
    };
};

pub const Goal = struct {
    id: []const u8,
    profile_id: []const u8,
    kind: []const u8,
    start_on: []const u8,
    end_on: ?[]const u8 = null,
    statement: []const u8,
    status: []const u8,

    pub const write = schema.write;
    pub const fields = [_]schema.FieldSpec{
        .{ .name = "id", .kind = .text, .column = 0 },
        .{ .name = "profile_id", .kind = .text, .column = 1 },
        .{ .name = "kind", .kind = .text, .column = 2 },
        .{ .name = "start_on", .kind = .text, .column = 3 },
        .{ .name = "end_on", .kind = .opt_text, .column = 4 },
        .{ .name = "statement", .kind = .text, .column = 5 },
        .{ .name = "status", .kind = .text, .column = 6 },
    };
};

pub const PlanItem = struct {
    work_item_id: []const u8,
    role: []const u8,
    position: i64,

    pub const write = schema.write;
    pub const fields = [_]schema.FieldSpec{
        .{ .name = "work_item_id", .kind = .text },
        .{ .name = "role", .kind = .text },
        .{ .name = "position", .kind = .int },
    };
};

pub const Plan = struct {
    id: []const u8,
    profile: []const u8,
    kind: []const u8,
    period: []const u8,
    status: []const u8,
    revision: i64,
    items: []const PlanItem = &.{},
    created_at: []const u8,
    updated_at: []const u8,

    pub const write = schema.write;
    pub const fields = [_]schema.FieldSpec{
        .{ .name = "id", .kind = .text, .column = 0 },
        .{ .name = "profile", .kind = .text, .column = 1 },
        .{ .name = "kind", .kind = .text, .column = 2 },
        .{ .name = "period", .kind = .text, .column = 3 },
        .{ .name = "status", .kind = .text, .column = 4 },
        .{ .name = "revision", .kind = .int, .column = 5 },
        .{ .name = "items", .kind = .array_obj_nonempty },
        .{ .name = "created_at", .kind = .{ .ts = "plans.created_at" }, .column = 6 },
        .{ .name = "updated_at", .kind = .{ .ts = "plans.updated_at" }, .column = 7 },
    };
};

pub const ActiveFocus = struct {
    id: []const u8,
    work_item_id: []const u8,
    next_action: []const u8,

    pub const write = schema.write;
    pub const fields = [_]schema.FieldSpec{
        .{ .name = "id", .kind = .text, .column = 0 },
        .{ .name = "work_item_id", .kind = .text, .column = 1 },
        .{ .name = "next_action", .kind = .empty_text, .column = 2 },
    };
};

pub const PlanBrief = struct {
    profile: []const u8,
    date: []const u8,
    active_focus: ?ActiveFocus = null,
    goal: ?Goal = null,
    mits: []const WorkItem = &.{},
    next: []const WorkItem = &.{},
    waiting: []const WorkItem = &.{},
    sources: ?[]const Source = null,
    checkpoints: ?[]const Checkpoint = null,
    plan: ?Plan = null,
    needs_human: ?[]const []const u8 = null,
    subgoals: ?[]const Goal = null,
    weekly_plan: ?Plan = null,
    weekly_items: ?[]const WorkItem = null,

    pub fn isMit(self: *const PlanBrief, id: []const u8) bool {
        for (self.mits) |mit| if (std.mem.eql(u8, mit.id, id)) return true;
        return false;
    }

    pub const write = schema.write;
    pub const fields = [_]schema.FieldSpec{
        .{ .name = "profile", .kind = .text },
        .{ .name = "date", .kind = .text },
        .{ .name = "active_focus", .kind = .opt_obj },
        .{ .name = "goal", .kind = .opt_obj },
        .{ .name = "mits", .kind = .array_obj_or_null },
        .{ .name = "next", .kind = .array_obj_or_null },
        .{ .name = "waiting", .kind = .array_obj_or_null },
        .{ .name = "sources", .kind = .opt_array_obj },
        .{ .name = "checkpoints", .kind = .opt_array_obj },
        .{ .name = "plan", .kind = .opt_obj },
        .{ .name = "needs_human", .kind = .opt_array_str },
        .{ .name = "subgoals", .kind = .opt_array_obj },
        .{ .name = "weekly_plan", .kind = .opt_obj },
        .{ .name = "weekly_items", .kind = .opt_array_obj },
    };
};

pub const FocusSession = struct {
    id: []const u8,
    profile: []const u8,
    actor: []const u8,
    work_item_id: []const u8,
    started_at: []const u8,
    ended_at: ?[]const u8 = null,
    outcome: ?[]const u8 = null,

    pub const write = schema.write;
    pub const fields = [_]schema.FieldSpec{
        .{ .name = "id", .kind = .text },
        .{ .name = "profile", .kind = .text },
        .{ .name = "actor", .kind = .text },
        .{ .name = "work_item_id", .kind = .text },
        .{ .name = "started_at", .kind = .text },
        .{ .name = "ended_at", .kind = .opt_text },
        .{ .name = "outcome", .kind = .opt_text },
    };
};

pub const Review = struct {
    id: []const u8,
    profile: []const u8,
    kind: []const u8,
    period: []const u8,
    outcomes: []const u8,
    coverage: []const u8,
    completion_state: []const u8,
    created_at: []const u8,
    metrics_json: []const u8 = "",

    pub const write = schema.write;
    pub const fields = [_]schema.FieldSpec{
        .{ .name = "id", .kind = .text },
        .{ .name = "profile", .kind = .text },
        .{ .name = "kind", .kind = .text },
        .{ .name = "period", .kind = .text },
        .{ .name = "outcomes", .kind = .text },
        .{ .name = "coverage", .kind = .text },
        .{ .name = "completion_state", .kind = .text },
        .{ .name = "created_at", .kind = .text },
        .{ .name = "metrics_json", .json_key = "metrics", .kind = .raw_nonempty },
    };
};

pub const Source = struct {
    id: []const u8,
    name: []const u8,
    scope: []const u8,
    kind: []const u8,
    connector: []const u8,
    provider: []const u8,
    connection_ref: []const u8,
    non_secret_query: []const u8,
    cadence: []const u8,
    auth_state: []const u8,
    coverage: []const u8,
    cursor: []const u8,
    last_attempt_at: ?[]const u8 = null,
    last_success_at: ?[]const u8 = null,
    created_at: []const u8,
    updated_at: []const u8,
    // Advisory watermark from reported batches (v3). Omitted from JSON when
    // empty so v2 responses stay byte-identical.
    reported_cursor: []const u8 = "",
    last_reported_at: ?[]const u8 = null,

    pub const write = schema.write;
    pub const fields = [_]schema.FieldSpec{
        .{ .name = "id", .kind = .text, .column = 0 },
        .{ .name = "name", .kind = .text, .column = 1 },
        .{ .name = "scope", .kind = .text, .column = 2 },
        .{ .name = "kind", .kind = .text, .column = 3 },
        .{ .name = "connector", .kind = .text, .column = 4 },
        .{ .name = "provider", .kind = .text, .column = 5 },
        .{ .name = "connection_ref", .kind = .text, .column = 6 },
        .{ .name = "non_secret_query", .kind = .text, .column = 7 },
        .{ .name = "cadence", .kind = .text, .column = 8 },
        .{ .name = "auth_state", .kind = .text, .column = 9 },
        .{ .name = "coverage", .kind = .text, .column = 10 },
        .{ .name = "cursor", .kind = .text, .column = 11 },
        .{ .name = "last_attempt_at", .kind = .opt_text, .column = 12 },
        .{ .name = "last_success_at", .kind = .opt_text, .column = 13 },
        .{ .name = "created_at", .kind = .{ .ts = "sources.created_at" }, .column = 14 },
        .{ .name = "updated_at", .kind = .{ .ts = "sources.updated_at" }, .column = 15 },
        .{ .name = "last_reported_at", .kind = .opt_text, .column = 17 },
        .{ .name = "reported_cursor", .kind = .empty_text, .column = 16 },
    };
};

pub const Routine = struct {
    id: []const u8,
    scope: []const u8,
    kind: []const u8,
    cadence: []const u8,
    last_completed_at: ?[]const u8 = null,
    active: bool,
    revision: i64,

    pub const write = schema.write;
    pub const fields = [_]schema.FieldSpec{
        .{ .name = "id", .kind = .text, .column = 0 },
        .{ .name = "scope", .kind = .text, .column = 1 },
        .{ .name = "kind", .kind = .text, .column = 2 },
        .{ .name = "cadence", .kind = .text, .column = 3 },
        .{ .name = "last_completed_at", .kind = .{ .opt_ts = "routines.last_completed_at" }, .column = 4 },
        .{ .name = "active", .kind = .boolean, .column = 5 },
        .{ .name = "revision", .kind = .int, .column = 6 },
    };
};

test "capture emits Go field order and omits empty optionals" {
    var aw = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer aw.deinit();
    var o = try json.Obj.init(&aw.writer);
    const cap = Capture{
        .id = "C-1",
        .scope = "personal",
        .source_id = "manual",
        .original_text = "x",
        .content_hash = "h",
        .captured_at = "2026-01-01T00:00:00Z",
        .state = "pending",
        .revision = 1,
    };
    try cap.write(&o);
    try o.end();
    try std.testing.expectEqualStrings(
        "{\"id\":\"C-1\",\"scope\":\"personal\",\"source_id\":\"manual\",\"original_text\":\"x\",\"content_hash\":\"h\",\"captured_at\":\"2026-01-01T00:00:00Z\",\"processing_state\":\"pending\",\"revision\":1}",
        aw.written(),
    );
}

pub const SourceRetrieval = struct {
    window: []const u8 = "",
    cursor: []const u8 = "",
    requested_limit: i64 = 0,
    provider_returned_limit: i64 = 0,
    complete_window: bool = false,
    truncated: bool = false,
    /// Files the connector recognised but did not ingest (binary content).
    skipped: usize = 0,
    failures: ?[]const []const u8 = null,

    /// Borrows strings from the parsed value. `a` owns only the failure list.
    pub fn fromValue(a: std.mem.Allocator, value: ?std.json.Value) !SourceRetrieval {
        const v = value orelse return .{};
        var out: SourceRetrieval = .{
            .window = json.strField(v, "window") orelse "",
            .cursor = json.strField(v, "cursor") orelse "",
            .requested_limit = json.intField(v, "requested_limit") orelse 0,
            .provider_returned_limit = json.intField(v, "provider_returned_limit") orelse 0,
            .complete_window = json.boolField(v, "complete_window") orelse false,
            .truncated = json.boolField(v, "truncated") orelse false,
            .skipped = std.math.cast(usize, @max(0, json.intField(v, "skipped") orelse 0)) orelse std.math.maxInt(usize),
        };
        if (json.arrField(v, "failures")) |items| {
            const failures = try a.alloc([]const u8, items.len);
            // Keep the CLI/MCP canonical payload (and therefore old hashes).
            for (items, failures) |item, *failure| failure.* = if (item == .string) item.string else "";
            out.failures = failures;
        }
        return out;
    }

    pub const write = schema.write;
    pub const fields = [_]schema.FieldSpec{
        .{ .name = "window", .kind = .text },
        .{ .name = "cursor", .kind = .text },
        .{ .name = "requested_limit", .kind = .int },
        .{ .name = "provider_returned_limit", .kind = .int },
        .{ .name = "complete_window", .kind = .boolean },
        .{ .name = "truncated", .kind = .boolean },
        .{ .name = "skipped", .kind = .int_nonzero },
        .{ .name = "failures", .kind = .array_str_or_null },
    };
};

test "source retrieval keeps canonical failure entries and defaults" {
    const a = std.testing.allocator;
    const parsed = try std.json.parseFromSlice(std.json.Value, a,
        \\{"skipped":3,"failures":["read error",null]}
    , .{});
    defer parsed.deinit();
    const retrieval = try SourceRetrieval.fromValue(a, parsed.value);
    const failures = retrieval.failures.?;
    defer a.free(failures);
    try std.testing.expectEqual(@as(usize, 3), retrieval.skipped);
    try std.testing.expectEqualStrings("read error", failures[0]);
    try std.testing.expectEqualStrings("", failures[1]);
    try std.testing.expectEqual(@as(?[]const []const u8, null), (try SourceRetrieval.fromValue(a, null)).failures);
}

pub const SourceItem = struct {
    external_id: []const u8 = "",
    external_revision: []const u8 = "",
    original_text: []const u8 = "",
    source_uri: ?[]const u8 = null,
    occurred_at: ?[]const u8 = null,
    provider_metadata_summary: ?[]const u8 = null,
};

pub const SourceReview = struct {
    id: []const u8,
    source_id: []const u8,
    batch_id: []const u8,
    result_kind: []const u8,
    coverage: []const u8,
    retrieval: SourceRetrieval,
    capture_ids: ?[]const []const u8 = null,
    created_at: []const u8,
    // Set only on a truncated presentation of the review (v3 cap); never stored.
    omitted: usize = 0,

    pub const write = schema.write;
    pub const fields = [_]schema.FieldSpec{
        .{ .name = "id", .kind = .text },
        .{ .name = "source_id", .kind = .text },
        .{ .name = "batch_id", .kind = .text },
        .{ .name = "result_kind", .kind = .text },
        .{ .name = "coverage", .kind = .text },
        .{ .name = "retrieval", .kind = .obj },
        .{ .name = "capture_ids", .kind = .array_str_or_null },
        .{ .name = "created_at", .kind = .text },
        .{ .name = "omitted", .kind = .truncated },
    };
};
