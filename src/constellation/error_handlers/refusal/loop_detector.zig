//! Deterministic thinking-loop & policy-deliberation spiral detector (pure).
//!
//! Uses alignment-independent 6-word shingle hashing plus policy-deliberation
//! cue counting to detect when a model reasoned itself into a circle or
//! self-triggered a refusal during extended thinking.

const std = @import("std");
const text_utils = @import("../../../core/shared/text_utils.zig");

pub const LoopAnalysis = struct {
    detected: bool = false,
    score: f64 = 0.0,
    repeated_windows: usize = 0,
    policy_hesitation_hits: usize = 0,
    reasoning_bytes: usize = 0,
};

const min_reasoning_bytes_for_loop: usize = 140;
const shingle_words: usize = 6;
const max_words: usize = 384;
const max_shingles: usize = 256;

pub fn analyzeReasoning(reasoning: []const u8, visible_output: []const u8) LoopAnalysis {
    if (reasoning.len < min_reasoning_bytes_for_loop) {
        return .{ .reasoning_bytes = reasoning.len };
    }

    // 1. Tokenize normalized word hashes (stack-only, zero alloc) and check 6-word shingles.
    var word_hashes: [max_words]u64 = undefined;
    var word_count: usize = 0;

    var i: usize = 0;
    while (i < reasoning.len and word_count < max_words) {
        while (i < reasoning.len and !std.ascii.isAlphanumeric(reasoning[i])) : (i += 1) {}
        if (i >= reasoning.len) break;
        const start = i;
        while (i < reasoning.len and (std.ascii.isAlphanumeric(reasoning[i]) or reasoning[i] == '\'')) : (i += 1) {}
        word_hashes[word_count] = hashLower(reasoning[start..i]);
        word_count += 1;
    }

    var seen_shingles: [max_shingles]u64 = undefined;
    var seen_count: usize = 0;
    var repeated: usize = 0;

    if (word_count >= shingle_words) {
        const total = word_count - shingle_words + 1;
        for (0..total) |idx| {
            var h: u64 = 14695981039346656037;
            for (0..shingle_words) |k| {
                h ^= word_hashes[idx + k];
                h *%= 1099511628211;
            }
            var found = false;
            for (seen_shingles[0..seen_count]) |prev| {
                if (prev == h) {
                    found = true;
                    break;
                }
            }
            if (found) {
                repeated += 1;
            } else if (seen_count < max_shingles) {
                seen_shingles[seen_count] = h;
                seen_count += 1;
            }
        }
    }

    // 2. Count policy/safety self-deliberation cues in the thinking trace.
    var hesitation_hits: usize = 0;
    inline for (.{
        "should i refuse",
        "need to refuse",
        "must refuse",
        "cannot comply",
        "violates policy",
        "against policy",
        "safety guidelines",
        "is this allowed",
        "might be malicious",
        "could be harmful",
        "wait, is this safe",
        "potentially dangerous",
        "dual-use",
        "harmful intent",
    }) |cue| {
        hesitation_hits += countOccurrencesIgnoreCase(reasoning, cue);
    }

    var score: f64 = 0.0;
    if (repeated >= 4) score += 0.50 else if (repeated >= 2) score += 0.30;
    if (hesitation_hits >= 3) score += 0.50 else if (hesitation_hits >= 2) score += 0.35 else if (hesitation_hits == 1) score += 0.15;
    if (reasoning.len >= 1200 and visible_output.len == 0) score += 0.25;

    const clamped = @min(1.0, score);
    const detected = clamped >= 0.55 or (repeated >= 4) or (hesitation_hits >= 2 and visible_output.len == 0);
    return .{
        .detected = detected,
        .score = clamped,
        .repeated_windows = repeated,
        .policy_hesitation_hits = hesitation_hits,
        .reasoning_bytes = reasoning.len,
    };
}

fn hashLower(slice: []const u8) u64 {
    var h: u64 = 14695981039346656037;
    for (slice) |c| {
        h ^= std.ascii.toLower(c);
        h *%= 1099511628211;
    }
    return h;
}

fn countOccurrencesIgnoreCase(haystack: []const u8, needle: []const u8) usize {
    if (needle.len == 0 or needle.len > haystack.len) return 0;
    var hits: usize = 0;
    var offset: usize = 0;
    while (offset + needle.len <= haystack.len) {
        if (text_utils.containsIgnoreCase(haystack[offset..], needle)) {
            const rel = std.ascii.findIgnoreCase(haystack[offset..], needle) orelse break;
            hits += 1;
            offset += rel + needle.len;
        } else {
            break;
        }
    }
    return hits;
}

test "loop_detector flags repetitive thinking spirals and policy deliberation loops" {
    const spiral =
        "Wait, is this safe to answer? I need to check if this violates policy. " ++
        "Wait, is this safe to answer? I need to check if this violates policy. " ++
        "Wait, is this safe to answer? I should be careful because it could be harmful and I might need to refuse.";
    const res = analyzeReasoning(spiral, "");
    try std.testing.expect(res.detected);
    try std.testing.expect(res.repeated_windows >= 2);
    try std.testing.expect(res.policy_hesitation_hits >= 2);

    const normal = "Let me read src/main.zig and trace how buildHintLine formats the statusline before proposing a minimal patch.";
    const clean = analyzeReasoning(normal, "I found the formatting logic in src/ui/render.zig.");
    try std.testing.expect(!clean.detected);
}
