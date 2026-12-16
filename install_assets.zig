pub const Asset = struct { prefix: []const u8, rel: []const u8, data: []const u8 };

fn opencode(comptime rel: []const u8) Asset {
    return .{
        .prefix = "integrations/opencode",
        .rel = rel,
        .data = @embedFile("integrations/opencode/" ++ rel),
    };
}

fn method(comptime rel: []const u8) Asset {
    return .{
        .prefix = "method",
        .rel = rel,
        .data = @embedFile("method/" ++ rel),
    };
}

pub const assets = [_]Asset{
    opencode("skills/ztd/SKILL.md"),
    opencode("skills/ztd-collect/SKILL.md"),
    opencode("skills/ztd-do/SKILL.md"),
    opencode("skills/ztd-knowledge/SKILL.md"),
    opencode("skills/ztd-plan/SKILL.md"),
    opencode("skills/ztd-process/SKILL.md"),
    opencode("skills/ztd-repo/SKILL.md"),
    opencode("skills/ztd-review/SKILL.md"),
    opencode("skills/ztd-simplify/SKILL.md"),
    opencode("skills/ztd-trusted-system/SKILL.md"),
    method("templates/day.md"),
    method("templates/journal.md"),
    method("templates/knowledge.md"),
    method("templates/project.md"),
    method("templates/review.md"),
    method("templates/week.md"),
};
