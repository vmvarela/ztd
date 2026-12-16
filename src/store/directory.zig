const std = @import("std");
const errors = @import("../errors.zig");
const timeutil = @import("../timeutil.zig");
const domain = @import("../domain.zig");
const jsonw = @import("../json.zig");
const store = @import("store.zig");
const Store = store.Store;
const Timestamp = timeutil.Timestamp;
const shared = @import("shared.zig");
const history = @import("history.zig");
const sources = @import("sources.zig");

fn insideRoot(path: []const u8, root: []const u8) bool {
    if (std.mem.eql(u8, path, root)) return true;
    if (root.len > 0 and std.fs.path.isSep(root[root.len - 1])) return std.mem.startsWith(u8, path, root);
    return std.mem.startsWith(u8, path, root) and path.len > root.len and std.fs.path.isSep(path[root.len]);
}

fn readPrefix(io: std.Io, path: []const u8, output: []u8) ![]const u8 {
    var file = try std.Io.Dir.openFileAbsolute(io, path, .{});
    defer file.close(io);
    var buf: [4096]u8 = undefined;
    var fr = file.reader(io, &buf);
    const n = try fr.interface.readSliceShort(output);
    return output[0..n];
}

/// True when this source already has a capture for that file revision. Reads
/// the unique index instead of preloading the whole history of the source.
fn alreadyCaptured(s: *Store, scope: []const u8, source: []const u8, external_id: []const u8, revision: []const u8) !bool {
    var q = try s.db.prepare(
        "SELECT 1 FROM captures WHERE scope_id = ? AND source_id = ? AND external_id = ? AND external_revision = ? LIMIT 1",
    );
    defer q.finalize();
    try shared.bindParams(q, .{ scope, source, external_id, revision });
    return try q.step();
}

/// A file ingested before the nanosecond revision was stored with
/// `seconds:size`; if that row's content hash still matches, it is the same
/// file and must not be captured again just because its mtime moved.
fn legacyCaptureMatches(s: *Store, scope: []const u8, source: []const u8, id: []const u8, revision: []const u8, text: []const u8) !bool {
    var q = try s.db.prepare(
        "SELECT content_hash FROM captures WHERE scope_id = ? AND source_id = ? AND external_id = ? AND external_revision = ?",
    );
    defer q.finalize();
    try shared.bindParams(q, .{ scope, source, id, revision });
    const hash = store.sha256hex(text);
    while (try q.step()) if (std.mem.eql(u8, q.text(0), &hash)) return true;
    return false;
}

/// Walks a directory source and records one observed review. The cursor only
/// moves when the window is complete: every root resolved and listed, no read
/// failures, nothing truncated. A suspicious path (a symlink leaving its root)
/// counts as a failure and never as content.
pub fn scanDirectory(s: *Store, a: std.mem.Allocator, io: std.Io, b: domain.Binding, source_id: []const u8, key_in: []const u8, now: Timestamp) !history.SourceReviewResult {
    try shared.validateBinding(b);
    const src = try sources.loadSourceScope(s, a, b, source_id);
    if (!std.mem.eql(u8, src.connector, "directory")) {
        return errors.invalid("source {s} is not a directory source", .{src.id});
    }
    const stamp = std.Io.Timestamp.now(io, .real).nanoseconds;
    const key = if (key_in.len > 0) key_in else try std.fmt.allocPrint(a, "scan:{s}:{d}", .{ src.id, stamp });
    try shared.requireKey(key);
    var request = std.Io.Writer.Allocating.init(a);
    var object = try jsonw.Obj.init(&request.writer);
    try object.str("operation", "directory_scan_v1");
    try history.writeBinding(&object, b);
    try object.str("source", src.id);
    try object.end();
    const hash = store.sha256hex(request.written());
    if (try history.lookupIdemStmt(s, a, "source_review", key, &hash)) |stored| {
        const parsed = std.json.parseFromSlice(std.json.Value, a, stored, .{}) catch
            return errors.invalid("stored source review result is not valid JSON", .{});
        return sources.sourceReviewResultFromValue(a, parsed.value);
    }
    const roots = try sources.parseDirectoryRoots(a, src.id, src.connection_ref);

    var items: std.ArrayList(domain.SourceItem) = .empty;
    var failures: std.ArrayList([]const u8) = .empty;
    var complete = true;
    var truncated = false;
    var skipped: usize = 0;
    var max_mtime: Timestamp = 0;
    var prefix: [64 * 1024 + 3]u8 = undefined;

    for (roots) |root| {
        const real_root = std.Io.Dir.cwd().realPathFileAlloc(io, root, a) catch {
            try failures.append(a, try std.fmt.allocPrint(a, "root {s} cannot be resolved", .{root}));
            complete = false;
            continue;
        };
        // The root is canonicalised before use, so containment is checked
        // against the directory actually read. A root that only differs by
        // canonicalisation (/tmp -> /private/tmp) is fine; whatever it points
        // at is what the approval covers, and entries are still confined to it.
        var dir = std.Io.Dir.openDirAbsolute(io, real_root, .{ .iterate = true }) catch {
            try failures.append(a, try std.fmt.allocPrint(a, "root {s} cannot be opened", .{root}));
            complete = false;
            continue;
        };
        defer dir.close(io);
        var walker = dir.walk(a) catch {
            try failures.append(a, try std.fmt.allocPrint(a, "root {s} cannot be listed", .{root}));
            complete = false;
            continue;
        };
        defer walker.deinit();
        while (true) {
            const entry = walker.next(io) catch {
                try failures.append(a, try std.fmt.allocPrint(a, "root {s} cannot be listed completely", .{root}));
                complete = false;
                break;
            } orelse break;
            if (entry.kind != .file and entry.kind != .sym_link) continue;
            const full = try std.fs.path.join(a, &.{ real_root, entry.path });
            const real = std.Io.Dir.cwd().realPathFileAlloc(io, full, a) catch {
                try failures.append(a, try std.fmt.allocPrint(a, "path {s} cannot be resolved", .{full}));
                complete = false;
                continue;
            };
            if (!insideRoot(real, real_root)) {
                try failures.append(a, try std.fmt.allocPrint(a, "path {s} resolves outside root {s}", .{ full, real_root }));
                complete = false;
                continue;
            }
            const st = std.Io.Dir.statFile(dir, io, entry.path, .{}) catch {
                try failures.append(a, try std.fmt.allocPrint(a, "path {s} cannot be read", .{full}));
                complete = false;
                continue;
            };
            if (st.kind == .directory) continue;
            if (st.kind != .file) {
                try failures.append(a, try std.fmt.allocPrint(a, "path {s} cannot be read", .{full}));
                complete = false;
                continue;
            }
            const seconds = st.mtime.toSeconds();
            if (seconds > max_mtime) max_mtime = seconds;
            const revision = try std.fmt.allocPrint(a, "ns:{d}:{d}", .{ st.mtime.nanoseconds, st.size });
            const legacy_revision = try std.fmt.allocPrint(a, "{d}:{d}", .{ seconds, st.size });
            // Files this source already ingested are skipped before the cap, so
            // a tree larger than the cap drains across scans instead of
            // re-reading the same head forever.
            if (try alreadyCaptured(s, src.scope, src.id, real, revision)) continue;
            if (items.items.len >= 500 and !try alreadyCaptured(s, src.scope, src.id, real, legacy_revision)) {
                truncated = true;
                continue;
            }
            const text = readPrefix(io, real, &prefix) catch {
                try failures.append(a, try std.fmt.allocPrint(a, "path {s} cannot be read", .{full}));
                complete = false;
                continue;
            };
            // Trim before validating: the cut can split a character, and that
            // repaired tail is what decides whether the file is text at all.
            const limit = @min(text.len, 64 * 1024);
            const tail = errors.utf8Prefix(text, limit);
            if (tail.len < limit) {
                const n = std.unicode.utf8ByteSequenceLength(text[tail.len]) catch 0;
                if (n == 0 or tail.len + n <= limit or tail.len + n > text.len or
                    !std.unicode.utf8ValidateSlice(text[tail.len .. tail.len + n]))
                {
                    skipped += 1;
                    continue;
                }
            }
            if (shared.trimmed(tail).len == 0) continue;
            if (try legacyCaptureMatches(s, src.scope, src.id, real, legacy_revision, tail)) continue;
            if (items.items.len >= 500) {
                truncated = true;
                continue;
            }
            const uri = try std.fmt.allocPrint(a, "file://{s}", .{real});
            var metadata: ?[]const u8 = null;
            if (st.size > 64 * 1024) {
                var json = std.Io.Writer.Allocating.init(a);
                var m = try jsonw.Obj.init(&json.writer);
                try m.str("body_ref", uri);
                try m.int("bytes", @intCast(st.size));
                try m.end();
                metadata = json.written();
            }
            try items.append(a, .{
                .external_id = real,
                .external_revision = revision,
                .original_text = try shared.dup(a, tail),
                .source_uri = uri,
                .occurred_at = null,
                .provider_metadata_summary = metadata,
            });
        }
    }

    // Deterministic order: the capture IDs must not depend on the walk order.
    std.mem.sort(domain.SourceItem, items.items, {}, struct {
        fn less(_: void, lhs: domain.SourceItem, rhs: domain.SourceItem) bool {
            return std.mem.lessThan(u8, lhs.external_id, rhs.external_id);
        }
    }.less);

    const cursor = if (max_mtime > 0) try shared.fmtTs(a, max_mtime) else src.cursor;
    // One batch per scan: the nanosecond stamp keeps two scans in the same
    // second from colliding on the (source, batch) unique key.
    const batch_id = try std.fmt.allocPrint(a, "scan:{s}:{d}", .{ src.id, stamp });
    return sources.recordSourceReviewWithHash(s, a, .{
        .binding = b,
        .source_id = src.id,
        .batch_id = batch_id,
        .key = key,
        .result_kind = "observed",
        .retrieval = .{
            .window = try std.fmt.allocPrint(a, "{s}..{s}", .{ src.cursor, cursor }),
            .cursor = cursor,
            .requested_limit = 0,
            .provider_returned_limit = @intCast(items.items.len),
            .complete_window = complete,
            .truncated = truncated,
            .skipped = skipped,
            .failures = if (failures.items.len > 0) failures.items else null,
        },
        .items = items.items,
    }, &hash, src, now);
}
