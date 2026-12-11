//! `cxn upgrade`: installs the newest cxn from the GitHub releases of the cxn
//! repository (see `release.zig`). cxn has only a stable channel and never
//! downgrades. Bare `fx upgrade` keeps using `src/core/upgrade/` unchanged.
const std = @import("std");
const builtin = @import("builtin");
const io_mod = @import("../core/shared/io.zig");
const output_contracts = @import("../core/output/output_contracts.zig");
const upgrade_helpers = @import("../core/upgrade/upgrade_helpers.zig");
const update_target = @import("../core/upgrade/update_target.zig");
const release = @import("release.zig");
const runtime = @import("runtime.zig");

const Allocator = std.mem.Allocator;

pub const dev_channel_unavailable_message = "the dev channel is not available for cxn; cxn installs stable releases only";

pub const RunResult = struct {
    snapshot: output_contracts.UpgradeSnapshot,
    target_owned: ?update_target.Target = null,

    pub fn deinit(self: *RunResult, alloc: Allocator) void {
        if (self.target_owned) |*target| target.deinit(alloc);
        self.* = undefined;
    }
};

const Error = error{
    FetchFailed,
    DownloadFailed,
    ChecksumFetchFailed,
    ChecksumMismatch,
    ExtractionFailed,
    MissingBinary,
    SelfExeNotFound,
    ReplaceFailed,
    OutOfMemory,
};

/// Checks the latest cxn release and installs it over the running executable
/// when it is newer than `runtime.version`. `revision` is the running build's
/// commit, reported in the snapshot. Never fails: errors become a `failed`
/// snapshot that renders as text or JSON like `fx upgrade`.
pub fn run(alloc: Allocator, revision: []const u8, format: output_contracts.OutputFormat) RunResult {
    var result: RunResult = .{ .snapshot = baseSnapshot(revision, "", .failed) };
    runInner(alloc, revision, format, &result) catch |err| {
        result.snapshot.status = .failed;
        result.snapshot.err_message = failureMessage(err);
    };
    return result;
}

fn baseSnapshot(revision: []const u8, latest: []const u8, status: output_contracts.UpgradeSnapshot.Status) output_contracts.UpgradeSnapshot {
    return .{
        .current = runtime.version,
        .latest = latest,
        .channel = "stable",
        .current_channel = "stable",
        .current_revision = revision,
        .status = status,
    };
}

fn runInner(alloc: Allocator, revision: []const u8, format: output_contracts.OutputFormat, result: *RunResult) Error!void {
    const origin = release.resolveOrigin();
    const index = try release.latestIndexBase(alloc, origin);
    defer alloc.free(index);

    result.target_owned = upgrade_helpers.fetchTarget(alloc, .stable, index, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.FetchFailed,
    };
    const latest = result.target_owned.?.version();
    result.snapshot = baseSnapshot(revision, latest, .failed);

    if (!release.isNewer(latest, runtime.version)) {
        result.snapshot.status = .up_to_date;
        return;
    }

    if (format == .text and stderrIsTerminal()) {
        var line_buf: [128]u8 = undefined;
        const line = std.mem.print(&line_buf, "cxn {s} -> {s}\n", .{ runtime.version, latest }) catch "";
        // Progress is best effort; the result line still reports the outcome.
        std.Io.File.stderr().writeStreamingAll(io_mod.getIo(), line) catch {};
    }

    try install(alloc, origin, latest);
    result.snapshot.status = .upgraded;
}

/// Downloads, verifies, and unpacks the release for this platform, then
/// atomically replaces the running executable. Nothing touches the executable
/// until the archive passed its checksum and holds a regular, executable
/// `cxn` at its root.
fn install(alloc: Allocator, origin: []const u8, version: []const u8) Error!void {
    const zio = io_mod.getIo();
    // A relative or empty TMPDIR counts as unset: `createDirAbsolute` asserts
    // an absolute path, and "" would put the temp dir at the filesystem root.
    const tmp_base: []const u8 = io_mod.getenvAbsolutePath("TMPDIR") orelse "/tmp";
    var rand_buf: [8]u8 = undefined;
    zio.random(&rand_buf);
    const rand_hex = std.fmt.bytesToHex(rand_buf, .lower);
    const tmp_dir = try alloc.print("{s}/cxn-upgrade-{s}", .{ std.mem.trimEnd(u8, tmp_base, "/"), rand_hex });
    defer alloc.free(tmp_dir);
    std.Io.Dir.createDirAbsolute(zio, tmp_dir, .default_dir) catch return error.ExtractionFailed;
    // Cleanup is best effort; a leftover temp dir holds only release files.
    defer std.Io.Dir.cwd().deleteTree(zio, tmp_dir) catch {};

    const archive_path = try alloc.print("{s}/cxn.tar.gz", .{tmp_dir});
    defer alloc.free(archive_path);
    const extract_dir = try alloc.print("{s}/extract", .{tmp_dir});
    defer alloc.free(extract_dir);

    const archive_url = try release.archiveUrl(alloc, origin, version, upgrade_helpers.platform);
    defer alloc.free(archive_url);
    const checksum_url = try release.checksumUrl(alloc, origin, version, upgrade_helpers.platform);
    defer alloc.free(checksum_url);

    var client: std.http.Client = .{ .allocator = alloc, .io = zio };
    defer client.deinit();

    upgrade_helpers.downloadFileStreaming(&client, archive_url, archive_path, .{}) catch
        return error.DownloadFailed;
    upgrade_helpers.verifyChecksum(&client, archive_path, checksum_url, .{}) catch |err| return switch (err) {
        error.ChecksumMismatch => error.ChecksumMismatch,
        else => error.ChecksumFetchFailed,
    };

    std.Io.Dir.createDirAbsolute(zio, extract_dir, .default_dir) catch return error.ExtractionFailed;
    upgrade_helpers.extractTarGz(alloc, archive_path, extract_dir) catch return error.ExtractionFailed;

    const extracted_bin = try alloc.print("{s}/{s}", .{ extract_dir, release.binary_name });
    defer alloc.free(extracted_bin);
    try requireExecutableFile(extracted_bin);

    var self_exe_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const self_exe = upgrade_helpers.currentExecutablePath(&self_exe_buf) catch return error.SelfExeNotFound;

    io_mod.copyFileAtomic(alloc, extracted_bin, self_exe) catch return error.ReplaceFailed;
}

/// The extracted `cxn` must be a regular file (not a symlink, directory, or
/// missing) with an execute bit, or the upgrade stops before the swap.
fn requireExecutableFile(path: []const u8) Error!void {
    const stat = std.Io.Dir.cwd().statFile(io_mod.getIo(), path, .{ .follow_symlinks = false }) catch
        return error.MissingBinary;
    if (stat.kind != .file) return error.MissingBinary;
    if (stat.permissions.toMode() & 0o111 == 0) return error.MissingBinary;
}

fn stderrIsTerminal() bool {
    if (comptime builtin.target.os.tag == .windows or !builtin.link_libc) return false;
    return std.c.isatty(std.posix.STDERR_FILENO) != 0;
}

fn failureMessage(err: Error) []const u8 {
    return switch (err) {
        error.FetchFailed => "failed to fetch the latest cxn release from GitHub",
        error.DownloadFailed => "failed to download the cxn release archive",
        error.ChecksumFetchFailed => "failed to fetch the cxn release checksum",
        error.ChecksumMismatch => "downloaded archive failed integrity check",
        error.ExtractionFailed => "failed to extract the cxn release archive",
        error.MissingBinary => "release archive does not contain an executable cxn binary",
        error.SelfExeNotFound => "could not determine path of running binary",
        error.ReplaceFailed => "failed to replace binary (permission denied?)",
        error.OutOfMemory => "out of memory",
    };
}

test "constellation upgrade rejects an archive without an executable cxn" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const zio = std.testing.io;
    const alloc = std.testing.allocator;
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);

    const missing = try alloc.print("{s}/cxn", .{root});
    defer alloc.free(missing);
    try std.testing.expectError(error.MissingBinary, requireExecutableFile(missing));

    try tmp.dir.createDir(zio, "cxn", .default_dir);
    try std.testing.expectError(error.MissingBinary, requireExecutableFile(missing));
    try tmp.dir.deleteDir(zio, "cxn");

    {
        var file = try tmp.dir.createFile(zio, "cxn", .{ .permissions = .fromMode(0o644) });
        file.close(zio);
    }
    try std.testing.expectError(error.MissingBinary, requireExecutableFile(missing));
    try tmp.dir.deleteFile(zio, "cxn");

    {
        var file = try tmp.dir.createFile(zio, "cxn", .{ .permissions = .fromMode(0o755) });
        file.close(zio);
    }
    try requireExecutableFile(missing);
}

test "constellation upgrade failure messages name cxn" {
    try std.testing.expect(std.mem.find(u8, failureMessage(error.FetchFailed), "cxn") != null);
    try std.testing.expect(std.mem.find(u8, failureMessage(error.MissingBinary), "cxn") != null);
}

test "constellation upgrade output names cxn and links its github release" {
    const alloc = std.testing.allocator;
    runtime.setCxnMode(true);
    defer runtime.setCxnMode(false);

    const upgraded = try (output_contracts.UpgradeSnapshot{
        .current = runtime.version,
        .latest = "9.9.9",
        .status = .upgraded,
    }).render(alloc, .text);
    defer alloc.free(upgraded);
    try std.testing.expectEqualStrings(
        "upgraded to v9.9.9\nnotes: https://github.com/OpenSecurity-Infosec/cxn/releases/tag/v9.9.9\n",
        upgraded,
    );

    const current = try (output_contracts.UpgradeSnapshot{
        .current = runtime.version,
        .latest = runtime.version,
        .status = .up_to_date,
    }).render(alloc, .text);
    defer alloc.free(current);
    try std.testing.expectEqualStrings("cxn is already up to date (v" ++ runtime.version ++ ")\n", current);

    const json = try (output_contracts.UpgradeSnapshot{
        .current = runtime.version,
        .latest = "9.9.9",
        .status = .upgraded,
    }).render(alloc, .json);
    defer alloc.free(json);
    try std.testing.expectEqualStrings(
        "{\"kind\":\"upgrade\",\"current\":\"" ++ runtime.version ++ "\",\"latest\":\"9.9.9\",\"status\":\"upgraded\"}",
        json,
    );

    const header = try output_contracts.oneOffHeaderMessageStyled(alloc, false);
    defer alloc.free(header);
    try std.testing.expect(std.mem.startsWith(u8, header, "cxn v" ++ runtime.version ++ " (fx "));
}
