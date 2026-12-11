//! Where cxn releases live: the GitHub releases of the downstream repository.
//!
//! Release contract, shared with the cxn release workflow:
//! - Tag `v<runtime.version>`, published as a non-draft, non-prerelease release.
//! - Assets `latest.txt` (body `v<version>`), `cxn-<platform>.tar.gz` with the
//!   `cxn` binary at the archive root, `cxn-<platform>.tar.gz.sha256`
//!   (`<hex>  <name>`), and `SHA256SUMS`. `<platform>` is the string
//!   `upgrade_helpers.platform` produces, such as `linux-x86_64`.
const std = @import("std");
const upgrade_helpers = @import("../core/upgrade/upgrade_helpers.zig");
const update_target = @import("../core/upgrade/update_target.zig");

const Allocator = std.mem.Allocator;

pub const repo = "OpenSecurity-Infosec/cxn";
pub const github_origin = "https://github.com";
/// The archive name stem and the binary name at the archive root.
pub const binary_name = "cxn";

/// The origin release downloads come from. A loopback `FX_TEST_UPGRADE_BASE_URL`
/// that `upgrade_helpers` accepts replaces only the `https://github.com`
/// origin, so a local stub can serve GitHub's paths unchanged.
pub fn resolveOrigin() []const u8 {
    return originFromCdnBase(upgrade_helpers.resolveCdnBase());
}

/// Maps the base `upgrade_helpers.resolveCdnBase` returned to a release
/// origin: the upstream production CDN means no override, so GitHub.
fn originFromCdnBase(resolved: []const u8) []const u8 {
    if (std.mem.eql(u8, resolved, upgrade_helpers.cdn_base)) return github_origin;
    return resolved;
}

/// The directory `latest.txt` lives under; `upgrade_helpers.fetchTarget`
/// appends `/latest.txt`. Caller owns the result.
pub fn latestIndexBase(alloc: Allocator, origin: []const u8) ![]u8 {
    return alloc.print("{s}/{s}/releases/latest/download", .{ origin, repo });
}

/// Caller owns the result.
pub fn archiveUrl(alloc: Allocator, origin: []const u8, version: []const u8, platform: []const u8) ![]u8 {
    return alloc.print("{s}/{s}/releases/download/v{s}/{s}-{s}.tar.gz", .{
        origin,
        repo,
        update_target.normalizeVersion(version),
        binary_name,
        platform,
    });
}

/// Caller owns the result.
pub fn checksumUrl(alloc: Allocator, origin: []const u8, version: []const u8, platform: []const u8) ![]u8 {
    return alloc.print("{s}/{s}/releases/download/v{s}/{s}-{s}.tar.gz.sha256", .{
        origin,
        repo,
        update_target.normalizeVersion(version),
        binary_name,
        platform,
    });
}

/// The release page for `version`. Always the public GitHub URL, even when a
/// loopback stub serves the downloads.
pub fn writeNotesUrl(writer: *std.Io.Writer, version: []const u8) std.Io.Writer.Error!void {
    try writer.print("{s}/{s}/releases/tag/v{s}", .{
        github_origin,
        repo,
        update_target.normalizeVersion(version),
    });
}

/// True when `latest` is a newer release than `current` by semver. cxn has
/// only a stable channel and never downgrades.
pub fn isNewer(latest: []const u8, current: []const u8) bool {
    return update_target.compareVersions(latest, current) == .gt;
}

test "release urls point at the cxn github releases" {
    const alloc = std.testing.allocator;
    const origin = originFromCdnBase(upgrade_helpers.cdn_base);
    try std.testing.expectEqualStrings(github_origin, origin);

    const index = try latestIndexBase(alloc, origin);
    defer alloc.free(index);
    try std.testing.expectEqualStrings("https://github.com/OpenSecurity-Infosec/cxn/releases/latest/download", index);

    const archive = try archiveUrl(alloc, origin, "0.2.1", "linux-x86_64");
    defer alloc.free(archive);
    try std.testing.expectEqualStrings(
        "https://github.com/OpenSecurity-Infosec/cxn/releases/download/v0.2.1/cxn-linux-x86_64.tar.gz",
        archive,
    );

    const checksum = try checksumUrl(alloc, origin, "v0.2.1", "macos-aarch64");
    defer alloc.free(checksum);
    try std.testing.expectEqualStrings(
        "https://github.com/OpenSecurity-Infosec/cxn/releases/download/v0.2.1/cxn-macos-aarch64.tar.gz.sha256",
        checksum,
    );

    var buf: [128]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeNotesUrl(&w, "v0.2.1");
    try std.testing.expectEqualStrings("https://github.com/OpenSecurity-Infosec/cxn/releases/tag/v0.2.1", w.buffered());
}

test "release urls keep github paths under a loopback origin" {
    const alloc = std.testing.allocator;
    const origin = originFromCdnBase("http://127.0.0.1:4567");
    try std.testing.expectEqualStrings("http://127.0.0.1:4567", origin);

    const index = try latestIndexBase(alloc, origin);
    defer alloc.free(index);
    try std.testing.expectEqualStrings("http://127.0.0.1:4567/OpenSecurity-Infosec/cxn/releases/latest/download", index);

    const archive = try archiveUrl(alloc, origin, "9.9.9", upgrade_helpers.platform);
    defer alloc.free(archive);
    const expected = "http://127.0.0.1:4567/OpenSecurity-Infosec/cxn/releases/download/v9.9.9/cxn-" ++ upgrade_helpers.platform ++ ".tar.gz";
    try std.testing.expectEqualStrings(expected, archive);

    // The notes link stays on github.com.
    var buf: [128]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeNotesUrl(&w, "9.9.9");
    try std.testing.expectEqualStrings("https://github.com/OpenSecurity-Infosec/cxn/releases/tag/v9.9.9", w.buffered());
}

test "release origin ignores the production fx cdn" {
    // Without a valid loopback override, resolveCdnBase returns the fx CDN,
    // which cxn never downloads from.
    try std.testing.expect(!std.mem.eql(u8, resolveOrigin(), upgrade_helpers.cdn_base));
}

test "release version comparison installs only newer releases" {
    try std.testing.expect(isNewer("0.2.1", "0.2.0"));
    try std.testing.expect(isNewer("v1.0.0", "0.9.9"));
    try std.testing.expect(isNewer("0.10.0", "0.9.0"));
    try std.testing.expect(!isNewer("0.2.0", "0.2.0"));
    try std.testing.expect(!isNewer("v0.2.0", "0.2.0"));
    try std.testing.expect(!isNewer("0.1.9", "0.2.0"));
    try std.testing.expect(!isNewer("0.0.18", "0.2.0"));
}
