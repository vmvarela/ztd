//! Domain values shared by the CLI and the store, plus their JSON form.
//!
//! Optional fields are omitted when unset; the golden corpus compares JSON
//! semantically, so field order does not matter.

const std = @import("std");
const json = @import("json.zig");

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

/// Schema-driven JSON output. One `FieldSpec` per struct field; `column` is
/// the SELECT ordinal for fields backed by a column. The store scans rows with
/// the same table, so the JSON form and the row form cannot drift apart.
pub const FieldKind = union(enum) {
    text,
    opt_text,
    empty_text,
    int,
    int_nonzero,
    boolean,
    ts: []const u8,
    opt_ts: []const u8,
    raw,
    raw_nonempty,
    opt_json,
    opt_json_nonempty,
    obj,
    opt_obj,
    array_str,
    array_str_or_null,
    array_str_nonempty,
    array_obj_nonempty,
    array_obj_or_null,
    opt_array_obj,
    opt_array_str,
    truncated,
};

pub const FieldSpec = struct {
    json: []const u8,
    field: []const u8,
    kind: FieldKind,
    column: ?u8 = null,
    /// Nested struct specs for `obj`, `opt_obj` and the object-array kinds.
    sub: ?[]const FieldSpec = null,
    /// Value used when a stored JSON object omits this key.
    fallback: ?[]const u8 = null,
};

pub fn validateSpecs(comptime T: type, comptime specs: []const FieldSpec) void {
    @setEvalBranchQuota(20_000);
    const names = @typeInfo(T).@"struct".field_names;
    for (names) |name| {
        var found = false;
        for (specs) |s| {
            if (std.mem.eql(u8, s.field, name)) {
                found = true;
                break;
            }
        }
        if (!found) @compileError("FieldSpec for " ++ @typeName(T) ++ " is missing field " ++ name);
    }
    for (specs, 0..) |s, i| {
        for (specs[i + 1 ..]) |later| {
            if (std.mem.eql(u8, s.field, later.field)) @compileError("duplicate FieldSpec field " ++ s.field);
            if (std.mem.eql(u8, s.json, later.json)) @compileError("duplicate FieldSpec json key " ++ s.json);
        }
    }
}

pub fn writeEntity(self: anytype, o: *json.Obj, comptime specs: []const FieldSpec) !void {
    comptime validateSpecs(@TypeOf(self), specs);
    inline for (specs) |spec| try writeField(o, spec, @field(self, spec.field));
}

fn writeField(o: *json.Obj, comptime spec: FieldSpec, value: anytype) !void {
    switch (spec.kind) {
        .text => try o.str(spec.json, value),
        .opt_text => try o.optStr(spec.json, value),
        .empty_text => if (value.len > 0) try o.str(spec.json, value),
        .int => try o.int(spec.json, value),
        .int_nonzero => if (value > 0) try o.int(spec.json, @intCast(value)),
        .boolean => try o.boolean(spec.json, value),
        .ts => try o.str(spec.json, value),
        .opt_ts => try o.optStr(spec.json, value),
        .raw => if (value) |v| try o.raw(spec.json, v),
        .raw_nonempty => if (value.len > 0 and !std.mem.eql(u8, value, "{}")) try o.raw(spec.json, value),
        .opt_json => if (value) |v| try o.raw(spec.json, v),
        .opt_json_nonempty => if (value) |v| try o.raw(spec.json, v),
        .obj => {
            var inner = try o.obj(spec.json);
            try value.write(&inner);
            try inner.end();
        },
        .opt_obj => if (value) |v| {
            var inner = try o.obj(spec.json);
            try v.write(&inner);
            try inner.end();
        },
        .array_str => {
            var arr = try o.arr(spec.json);
            for (value) |s| try arr.str(s);
            try arr.end();
        },
        .array_str_or_null => if (value) |list| {
            var arr = try o.arr(spec.json);
            for (list) |s| try arr.str(s);
            try arr.end();
        } else try o.raw(spec.json, "null"),
        .array_str_nonempty => if (value.len > 0) {
            var arr = try o.arr(spec.json);
            for (value) |s| try arr.str(s);
            try arr.end();
        },
        .array_obj_nonempty => if (value.len > 0) {
            var arr = try o.arr(spec.json);
            for (value) |item| {
                var io = try arr.obj();
                try item.write(&io);
                try io.end();
            }
            try arr.end();
        },
        .array_obj_or_null => if (value.len == 0) {
            try o.raw(spec.json, "null");
        } else {
            var arr = try o.arr(spec.json);
            for (value) |item| {
                var io = try arr.obj();
                try item.write(&io);
                try io.end();
            }
            try arr.end();
        },
        .opt_array_obj => if (value) |list| {
            var arr = try o.arr(spec.json);
            for (list) |item| {
                var io = try arr.obj();
                try item.write(&io);
                try io.end();
            }
            try arr.end();
        },
        .opt_array_str => if (value) |list| {
            var arr = try o.arr(spec.json);
            for (list) |s| try arr.str(s);
            try arr.end();
        },
        .truncated => if (value > 0) {
            try o.boolean("truncated", true);
            try o.int("omitted", @intCast(value));
        },
    }
}

pub const Scope = struct {
    id: []const u8,
    name: []const u8,
    kind: []const u8,
    created_at: []const u8,

    pub fn write(self: Scope, o: *json.Obj) !void {
        try writeEntity(self, o, &scope_specs);
    }
};

pub const scope_specs = [_]FieldSpec{
    .{ .json = "id", .field = "id", .kind = .text },
    .{ .json = "name", .field = "name", .kind = .text },
    .{ .json = "kind", .field = "kind", .kind = .text },
    .{ .json = "created_at", .field = "created_at", .kind = .text },
};

pub const Profile = struct {
    id: []const u8,
    name: []const u8,
    kind: []const u8,
    owner_actor: []const u8,
    timezone: []const u8,
    status: []const u8,
    scopes: []const []const u8,

    pub fn write(self: Profile, o: *json.Obj) !void {
        try writeEntity(self, o, &profile_specs);
    }
};

pub const profile_specs = [_]FieldSpec{
    .{ .json = "id", .field = "id", .kind = .text },
    .{ .json = "name", .field = "name", .kind = .text },
    .{ .json = "kind", .field = "kind", .kind = .text },
    .{ .json = "owner_actor_id", .field = "owner_actor", .kind = .text },
    .{ .json = "timezone", .field = "timezone", .kind = .text },
    .{ .json = "status", .field = "status", .kind = .text },
    .{ .json = "scopes", .field = "scopes", .kind = .array_str },
};

pub const ExternalRef = struct {
    provider: []const u8,
    id: []const u8,
    url: []const u8,

    pub fn write(self: ExternalRef, o: *json.Obj) !void {
        try writeEntity(self, o, &external_ref_specs);
    }
};

pub const external_ref_specs = [_]FieldSpec{
    .{ .json = "id", .field = "id", .kind = .text },
    .{ .json = "provider", .field = "provider", .kind = .text },
    .{ .json = "url", .field = "url", .kind = .text },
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

    pub fn write(self: Outcome, o: *json.Obj) !void {
        try writeEntity(self, o, &outcome_specs);
    }
};

pub const outcome_specs = [_]FieldSpec{
    .{ .json = "kind", .field = "kind", .kind = .text },
    .{ .json = "titles", .field = "titles", .kind = .array_str_nonempty },
    .{ .json = "project_id", .field = "project_id", .kind = .opt_text },
    .{ .json = "area_id", .field = "area_id", .kind = .opt_text },
    .{ .json = "context_id", .field = "context_id", .kind = .opt_text },
    .{ .json = "waiting_on", .field = "waiting_on", .kind = .empty_text },
    .{ .json = "review_after", .field = "review_after", .kind = .opt_text },
    .{ .json = "reason", .field = "reason", .kind = .empty_text },
    .{ .json = "result_evidence", .field = "result_evidence", .kind = .empty_text },
    .{ .json = "external_ref", .field = "external_ref", .kind = .opt_obj, .sub = &external_ref_specs },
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

    pub fn write(self: Capture, o: *json.Obj) !void {
        try writeEntity(self, o, &capture_specs);
    }
};

pub const capture_specs = [_]FieldSpec{
    .{ .json = "id", .field = "id", .kind = .text },
    .{ .json = "scope", .field = "scope", .kind = .text },
    .{ .json = "source_id", .field = "source_id", .kind = .text },
    .{ .json = "external_id", .field = "external_id", .kind = .opt_text },
    .{ .json = "external_revision", .field = "external_revision", .kind = .opt_text },
    .{ .json = "original_text", .field = "original_text", .kind = .text },
    .{ .json = "content_hash", .field = "content_hash", .kind = .text },
    .{ .json = "source_uri", .field = "source_uri", .kind = .opt_text },
    .{ .json = "occurred_at", .field = "occurred_at", .kind = .opt_text },
    .{ .json = "captured_at", .field = "captured_at", .kind = .text },
    .{ .json = "processing_state", .field = "state", .kind = .text, .fallback = "pending" },
    .{ .json = "processing_outcome", .field = "outcome", .kind = .opt_obj, .sub = &outcome_specs },
    .{ .json = "review_after", .field = "review_after", .kind = .opt_text },
    .{ .json = "revision", .field = "revision", .kind = .int },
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

    pub fn write(self: WorkItem, o: *json.Obj) !void {
        try writeEntity(self, o, &work_item_specs);
    }
};

pub const work_item_specs = [_]FieldSpec{
    .{ .json = "id", .field = "id", .kind = .text, .column = 0 },
    .{ .json = "scope", .field = "scope", .kind = .text, .column = 1 },
    .{ .json = "area_id", .field = "area_id", .kind = .opt_text, .column = 2 },
    .{ .json = "project_id", .field = "project_id", .kind = .opt_text, .column = 3 },
    .{ .json = "context_id", .field = "context_id", .kind = .opt_text, .column = 4 },
    .{ .json = "title", .field = "title", .kind = .text, .column = 5 },
    .{ .json = "origin_capture_id", .field = "origin_capture_id", .kind = .opt_text, .column = 6 },
    .{ .json = "lifecycle", .field = "lifecycle", .kind = .text, .column = 7, .fallback = "next" },
    .{ .json = "waiting_on", .field = "waiting_on", .kind = .empty_text, .column = 8 },
    .{ .json = "due_at", .field = "due_at", .kind = .opt_text, .column = 9 },
    .{ .json = "closure_kind", .field = "closure_kind", .kind = .empty_text, .column = 10 },
    .{ .json = "closed_at", .field = "closed_at", .kind = .opt_text, .column = 11 },
    .{ .json = "resolution", .field = "resolution", .kind = .empty_text, .column = 12 },
    .{ .json = "custom_fields", .field = "custom_fields_json", .kind = .opt_json_nonempty, .column = 16 },
    .{ .json = "external_ref", .field = "external_ref_json", .kind = .opt_json_nonempty, .column = 17 },
    .{ .json = "revision", .field = "revision", .kind = .int, .column = 13 },
    .{ .json = "created_at", .field = "created_at", .kind = .{ .ts = "work_items.created_at" }, .column = 14 },
    .{ .json = "updated_at", .field = "updated_at", .kind = .{ .ts = "work_items.updated_at" }, .column = 15 },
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

    pub fn write(self: Checkpoint, o: *json.Obj) !void {
        try writeEntity(self, o, &checkpoint_specs);
    }
};

pub const checkpoint_specs = [_]FieldSpec{
    .{ .json = "id", .field = "id", .kind = .text, .column = 0 },
    .{ .json = "scope", .field = "scope", .kind = .text, .column = 1 },
    .{ .json = "work_item_id", .field = "work_item_id", .kind = .text, .column = 2 },
    .{ .json = "result", .field = "result", .kind = .text, .column = 3 },
    .{ .json = "evidence_refs", .field = "evidence_refs_json", .kind = .opt_json, .column = 4 },
    .{ .json = "uncertainties", .field = "uncertainties", .kind = .empty_text, .column = 5 },
    .{ .json = "next_action", .field = "next_action", .kind = .empty_text, .column = 6 },
    .{ .json = "created_at", .field = "created_at", .kind = .{ .ts = "checkpoints.created_at" }, .column = 8 },
    .{ .json = "revision", .field = "revision", .kind = .int, .column = 7 },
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

    pub fn write(self: Document, o: *json.Obj) !void {
        try writeEntity(self, o, &document_specs);
    }
};

pub const document_specs = [_]FieldSpec{
    .{ .json = "id", .field = "id", .kind = .text, .column = 0 },
    .{ .json = "scope", .field = "scope", .kind = .text, .column = 1 },
    .{ .json = "kind", .field = "kind", .kind = .text, .column = 2 },
    .{ .json = "slug", .field = "slug", .kind = .text, .column = 3 },
    .{ .json = "title", .field = "title", .kind = .text, .column = 4 },
    .{ .json = "body", .field = "body", .kind = .text, .column = 5 },
    .{ .json = "status", .field = "status", .kind = .text, .column = 6 },
    .{ .json = "revision", .field = "revision", .kind = .int, .column = 7 },
    .{ .json = "created_at", .field = "created_at", .kind = .{ .ts = "documents.created_at" }, .column = 8 },
    .{ .json = "updated_at", .field = "updated_at", .kind = .{ .ts = "documents.updated_at" }, .column = 9 },
    .{ .json = "record_kind", .field = "record_kind", .kind = .opt_text, .column = 10 },
    .{ .json = "rationale", .field = "rationale", .kind = .opt_text, .column = 11 },
    .{ .json = "options", .field = "options_json", .kind = .raw, .column = 12 },
    .{ .json = "approved_by", .field = "approved_by", .kind = .opt_text, .column = 13 },
    .{ .json = "approved_at", .field = "approved_at", .kind = .opt_text, .column = 14 },
    .{ .json = "valid_from", .field = "valid_from", .kind = .opt_text, .column = 15 },
    .{ .json = "supersedes_id", .field = "supersedes_id", .kind = .opt_text, .column = 16 },
};

pub const Context = struct {
    id: []const u8,
    scope: []const u8,
    name: []const u8,
    revision: i64,

    pub fn write(self: Context, o: *json.Obj) !void {
        try writeEntity(self, o, &context_specs);
    }
};

pub const context_specs = [_]FieldSpec{
    .{ .json = "id", .field = "id", .kind = .text },
    .{ .json = "scope", .field = "scope", .kind = .text },
    .{ .json = "name", .field = "name", .kind = .text },
    .{ .json = "revision", .field = "revision", .kind = .int },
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

    pub fn write(self: Project, o: *json.Obj) !void {
        try writeEntity(self, o, &project_specs);
    }
};

pub const project_specs = [_]FieldSpec{
    .{ .json = "id", .field = "id", .kind = .text, .column = 0 },
    .{ .json = "scope", .field = "scope", .kind = .text, .column = 1 },
    .{ .json = "area_id", .field = "area_id", .kind = .opt_text, .column = 2 },
    .{ .json = "desired_outcome", .field = "desired_outcome", .kind = .text, .column = 3 },
    .{ .json = "status", .field = "status", .kind = .text, .column = 4 },
    .{ .json = "repo_url", .field = "repo_url", .kind = .empty_text, .column = 5 },
    .{ .json = "clone_path", .field = "clone_path", .kind = .empty_text, .column = 6 },
    .{ .json = "revision", .field = "revision", .kind = .int, .column = 7 },
};

pub const Goal = struct {
    id: []const u8,
    profile_id: []const u8,
    kind: []const u8,
    start_on: []const u8,
    end_on: ?[]const u8 = null,
    statement: []const u8,
    status: []const u8,

    pub fn write(self: Goal, o: *json.Obj) !void {
        try writeEntity(self, o, &goal_specs);
    }
};

pub const goal_specs = [_]FieldSpec{
    .{ .json = "id", .field = "id", .kind = .text, .column = 0 },
    .{ .json = "profile_id", .field = "profile_id", .kind = .text, .column = 1 },
    .{ .json = "kind", .field = "kind", .kind = .text, .column = 2 },
    .{ .json = "start_on", .field = "start_on", .kind = .text, .column = 3 },
    .{ .json = "end_on", .field = "end_on", .kind = .opt_text, .column = 4 },
    .{ .json = "statement", .field = "statement", .kind = .text, .column = 5 },
    .{ .json = "status", .field = "status", .kind = .text, .column = 6 },
};

pub const PlanItem = struct {
    work_item_id: []const u8,
    role: []const u8,
    position: i64,

    pub fn write(self: PlanItem, o: *json.Obj) !void {
        try writeEntity(self, o, &plan_item_specs);
    }
};

pub const plan_item_specs = [_]FieldSpec{
    .{ .json = "work_item_id", .field = "work_item_id", .kind = .text },
    .{ .json = "role", .field = "role", .kind = .text },
    .{ .json = "position", .field = "position", .kind = .int },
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

    pub fn write(self: Plan, o: *json.Obj) !void {
        try writeEntity(self, o, &plan_specs);
    }
};

pub const plan_specs = [_]FieldSpec{
    .{ .json = "id", .field = "id", .kind = .text, .column = 0 },
    .{ .json = "profile", .field = "profile", .kind = .text, .column = 1 },
    .{ .json = "kind", .field = "kind", .kind = .text, .column = 2 },
    .{ .json = "period", .field = "period", .kind = .text, .column = 3 },
    .{ .json = "status", .field = "status", .kind = .text, .column = 4 },
    .{ .json = "revision", .field = "revision", .kind = .int, .column = 5 },
    .{ .json = "items", .field = "items", .kind = .array_obj_nonempty },
    .{ .json = "created_at", .field = "created_at", .kind = .{ .ts = "plans.created_at" }, .column = 6 },
    .{ .json = "updated_at", .field = "updated_at", .kind = .{ .ts = "plans.updated_at" }, .column = 7 },
};

pub const PlanBrief = struct {
    profile: []const u8,
    date: []const u8,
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

    pub fn write(self: PlanBrief, o: *json.Obj) !void {
        try writeEntity(self, o, &plan_brief_specs);
    }
};

pub const plan_brief_specs = [_]FieldSpec{
    .{ .json = "profile", .field = "profile", .kind = .text },
    .{ .json = "date", .field = "date", .kind = .text },
    .{ .json = "goal", .field = "goal", .kind = .opt_obj, .sub = &goal_specs },
    .{ .json = "mits", .field = "mits", .kind = .array_obj_or_null },
    .{ .json = "next", .field = "next", .kind = .array_obj_or_null },
    .{ .json = "waiting", .field = "waiting", .kind = .array_obj_or_null },
    .{ .json = "sources", .field = "sources", .kind = .opt_array_obj },
    .{ .json = "checkpoints", .field = "checkpoints", .kind = .opt_array_obj },
    .{ .json = "plan", .field = "plan", .kind = .opt_obj, .sub = &plan_specs },
    .{ .json = "needs_human", .field = "needs_human", .kind = .opt_array_str },
    .{ .json = "subgoals", .field = "subgoals", .kind = .opt_array_obj },
    .{ .json = "weekly_plan", .field = "weekly_plan", .kind = .opt_obj, .sub = &plan_specs },
    .{ .json = "weekly_items", .field = "weekly_items", .kind = .opt_array_obj },
};

pub const FocusSession = struct {
    id: []const u8,
    profile: []const u8,
    actor: []const u8,
    work_item_id: []const u8,
    started_at: []const u8,
    ended_at: ?[]const u8 = null,
    outcome: ?[]const u8 = null,

    pub fn write(self: FocusSession, o: *json.Obj) !void {
        try writeEntity(self, o, &focus_session_specs);
    }
};

pub const focus_session_specs = [_]FieldSpec{
    .{ .json = "id", .field = "id", .kind = .text },
    .{ .json = "profile", .field = "profile", .kind = .text },
    .{ .json = "actor", .field = "actor", .kind = .text },
    .{ .json = "work_item_id", .field = "work_item_id", .kind = .text },
    .{ .json = "started_at", .field = "started_at", .kind = .text },
    .{ .json = "ended_at", .field = "ended_at", .kind = .opt_text },
    .{ .json = "outcome", .field = "outcome", .kind = .opt_text },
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

    pub fn write(self: Review, o: *json.Obj) !void {
        try writeEntity(self, o, &review_specs);
    }
};

pub const review_specs = [_]FieldSpec{
    .{ .json = "id", .field = "id", .kind = .text },
    .{ .json = "profile", .field = "profile", .kind = .text },
    .{ .json = "kind", .field = "kind", .kind = .text },
    .{ .json = "period", .field = "period", .kind = .text },
    .{ .json = "outcomes", .field = "outcomes", .kind = .text },
    .{ .json = "coverage", .field = "coverage", .kind = .text },
    .{ .json = "completion_state", .field = "completion_state", .kind = .text },
    .{ .json = "created_at", .field = "created_at", .kind = .text },
    .{ .json = "metrics", .field = "metrics_json", .kind = .raw_nonempty },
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

    pub fn write(self: Source, o: *json.Obj) !void {
        try writeEntity(self, o, &source_specs);
    }
};

pub const source_specs = [_]FieldSpec{
    .{ .json = "id", .field = "id", .kind = .text, .column = 0 },
    .{ .json = "name", .field = "name", .kind = .text, .column = 1 },
    .{ .json = "scope", .field = "scope", .kind = .text, .column = 2 },
    .{ .json = "kind", .field = "kind", .kind = .text, .column = 3 },
    .{ .json = "connector", .field = "connector", .kind = .text, .column = 4 },
    .{ .json = "provider", .field = "provider", .kind = .text, .column = 5 },
    .{ .json = "connection_ref", .field = "connection_ref", .kind = .text, .column = 6 },
    .{ .json = "non_secret_query", .field = "non_secret_query", .kind = .text, .column = 7 },
    .{ .json = "cadence", .field = "cadence", .kind = .text, .column = 8 },
    .{ .json = "auth_state", .field = "auth_state", .kind = .text, .column = 9 },
    .{ .json = "coverage", .field = "coverage", .kind = .text, .column = 10 },
    .{ .json = "cursor", .field = "cursor", .kind = .text, .column = 11 },
    .{ .json = "last_attempt_at", .field = "last_attempt_at", .kind = .opt_text, .column = 12 },
    .{ .json = "last_success_at", .field = "last_success_at", .kind = .opt_text, .column = 13 },
    .{ .json = "created_at", .field = "created_at", .kind = .{ .ts = "sources.created_at" }, .column = 14 },
    .{ .json = "updated_at", .field = "updated_at", .kind = .{ .ts = "sources.updated_at" }, .column = 15 },
    .{ .json = "last_reported_at", .field = "last_reported_at", .kind = .opt_text, .column = 17 },
    .{ .json = "reported_cursor", .field = "reported_cursor", .kind = .empty_text, .column = 16 },
};

pub const Routine = struct {
    id: []const u8,
    scope: []const u8,
    kind: []const u8,
    cadence: []const u8,
    last_completed_at: ?[]const u8 = null,
    active: bool,
    revision: i64,

    pub fn write(self: Routine, o: *json.Obj) !void {
        try writeEntity(self, o, &routine_specs);
    }
};

pub const routine_specs = [_]FieldSpec{
    .{ .json = "id", .field = "id", .kind = .text, .column = 0 },
    .{ .json = "scope", .field = "scope", .kind = .text, .column = 1 },
    .{ .json = "kind", .field = "kind", .kind = .text, .column = 2 },
    .{ .json = "cadence", .field = "cadence", .kind = .text, .column = 3 },
    .{ .json = "last_completed_at", .field = "last_completed_at", .kind = .{ .opt_ts = "routines.last_completed_at" }, .column = 4 },
    .{ .json = "active", .field = "active", .kind = .boolean, .column = 5 },
    .{ .json = "revision", .field = "revision", .kind = .int, .column = 6 },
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

    pub fn write(self: SourceRetrieval, o: *json.Obj) !void {
        try writeEntity(self, o, &source_retrieval_specs);
    }
};

pub const source_retrieval_specs = [_]FieldSpec{
    .{ .json = "window", .field = "window", .kind = .text },
    .{ .json = "cursor", .field = "cursor", .kind = .text },
    .{ .json = "requested_limit", .field = "requested_limit", .kind = .int },
    .{ .json = "provider_returned_limit", .field = "provider_returned_limit", .kind = .int },
    .{ .json = "complete_window", .field = "complete_window", .kind = .boolean },
    .{ .json = "truncated", .field = "truncated", .kind = .boolean },
    .{ .json = "skipped", .field = "skipped", .kind = .int_nonzero },
    .{ .json = "failures", .field = "failures", .kind = .array_str_or_null },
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

    pub fn write(self: SourceReview, o: *json.Obj) !void {
        try writeEntity(self, o, &source_review_specs);
    }
};

pub const source_review_specs = [_]FieldSpec{
    .{ .json = "id", .field = "id", .kind = .text },
    .{ .json = "source_id", .field = "source_id", .kind = .text },
    .{ .json = "batch_id", .field = "batch_id", .kind = .text },
    .{ .json = "result_kind", .field = "result_kind", .kind = .text },
    .{ .json = "coverage", .field = "coverage", .kind = .text },
    .{ .json = "retrieval", .field = "retrieval", .kind = .obj, .sub = &source_retrieval_specs },
    .{ .json = "capture_ids", .field = "capture_ids", .kind = .array_str_or_null },
    .{ .json = "created_at", .field = "created_at", .kind = .text },
    .{ .json = "omitted", .field = "omitted", .kind = .truncated },
};
