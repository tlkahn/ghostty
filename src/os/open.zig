const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const build_config = @import("../build_config.zig");
const apprt = @import("../apprt.zig");
const global = @import("../global.zig");

const log = std.log.scoped(.@"os-open");

/// Open a URL in the default handling application.
///
/// Any output on stderr is logged as a warning in the application logs.
/// Output on stdout is ignored.
///
/// This function is purposely simple for the sake of providing some portable
/// way to open URLs. If you are implementing an apprt for Ghostty, you should
/// consider doing something special-cased for your platform.
///
/// On macOS, untrusted kinds (`unknown`, `osc8`) return `error.UntrustedLink`
/// because the apprt must check them first.
pub fn open(
    kind: apprt.action.OpenUrl.Kind,
    url: []const u8,
) !void {
    // If an embedder declines an untrusted URL, refuse it rather than skip
    // the apprt's safety checks by passing it to `open`.
    if (comptime builtin.target.os.tag == .macos) {
        switch (kind) {
            .unknown, .osc8 => return error.UntrustedLink,
            .text, .html => {},
        }
    }

    const argv: []const []const u8 = switch (builtin.target.os.tag) {
        .linux, .freebsd => &.{ "xdg-open", url },
        .windows => &.{ "rundll32", "url.dll,FileProtocolHandler", url },
        .macos => switch (kind) {
            .text => &.{ "open", "-t", url },
            .html => &.{ "open", url },
            .unknown, .osc8 => unreachable,
        },
        .ios => return error.Unimplemented,
        else => @compileError("unsupported OS"),
    };
    try spawnDetached(argv, .{ .log_stderr = true });
}

pub const SpawnDetachedOptions = struct {
    /// Log the child's stderr as warnings. The child is then reaped only
    /// once its stderr closes, which a process it leaves behind can delay.
    /// When false, stderr is discarded and the child is reaped as soon as
    /// it exits.
    log_stderr: bool = true,
    /// Give the child `/dev/null` as stdin instead of Ghostty's own. A
    /// GUI-launched Ghostty may have the terminal that started it as stdin,
    /// and a terminal editor started from a link must not read from it.
    ignore_stdin: bool = false,
};

/// Spawn argv without a shell and without waiting for it. Output on stdout
/// is ignored; output on stderr is logged as a warning or discarded, see
/// `SpawnDetachedOptions`. The child is reaped on a detached thread.
///
/// The thread is started before the child: if it cannot start, nothing is
/// spawned and the error is returned, so the caller can fall back without
/// leaving a child that is never reaped.
pub fn spawnDetached(argv: []const []const u8, opts: SpawnDetachedOptions) !void {
    if (comptime builtin.target.os.tag == .ios) return error.Unimplemented;

    const io = global.io();
    const alloc = global.alloc();
    const handoff = try alloc.create(Handoff);
    handoff.* = .{};
    const thread = std.Thread.spawn(.{}, reaperThread, .{ io, alloc, handoff }) catch |err| {
        alloc.destroy(handoff);
        return err;
    };
    thread.detach();

    // Whether or not the spawn works, wake the reaper, which ends at once
    // if there is no child.
    defer {
        handoff.ready.set(io);
        handoff.release(alloc);
    }
    handoff.child = try spawnChild(io, argv, opts);
}

/// The child, passed from `spawnDetached` to its reaper thread once it is
/// spawned (or not).
const Handoff = struct {
    ready: std.Io.Event = .unset,
    child: ?std.process.Child = null,
    /// Each side drops one when done with the handoff, and the last one
    /// frees it, so that `ready.set` never touches freed memory.
    refs: std.atomic.Value(u8) = .init(2),

    fn release(self: *Handoff, alloc: Allocator) void {
        if (self.refs.fetchSub(1, .acq_rel) == 1) alloc.destroy(self);
    }
};

fn spawnChild(
    io: std.Io,
    argv: []const []const u8,
    opts: SpawnDetachedOptions,
) !std.process.Child {
    var spawn_opts: std.process.SpawnOptions = .{ .argv = argv };
    spawn_opts.stdin = if (opts.ignore_stdin) .ignore else .inherit;
    // Ignore anything from stdout. This must be set before spawning the
    // process.
    spawn_opts.stdout = .ignore;
    // Pipe stderr so we can log the stderr from the command, or discard
    // it. This must be set before spawning the process.
    spawn_opts.stderr = if (opts.log_stderr) .pipe else .ignore;

    if (comptime build_config.snap) {
        // In the snap on Linux the launcher exports LD_LIBRARY_PATH
        // pointing at the snap's bundled libraries. Leaking this into
        // child process can can be problematic, so let's drop it from the
        // env.
        //
        // Note that `spawn` copies the passed in `Environ.Map` into a
        // fresh `Environ` block, so this is safe to release immediately
        // after spawn.
        var environ_map = try global.environMap();
        defer environ_map.deinit();
        _ = environ_map.orderedRemove("LD_LIBRARY_PATH");
        spawn_opts.environ_map = &environ_map;
        return try std.process.spawn(io, spawn_opts);
    }

    // Non-snap releases don't need to alter the env.
    return try std.process.spawn(io, spawn_opts);
}

test "macOS untrusted links have no generic opener fallback" {
    if (builtin.target.os.tag != .macos) return error.SkipZigTest;

    try std.testing.expectError(
        error.UntrustedLink,
        open(.osc8, "file:///tmp/payload.command"),
    );
    try std.testing.expectError(
        error.UntrustedLink,
        open(.unknown, "file:///tmp/payload.command"),
    );
}

/// The number of zombie children of this process.
fn zombieChildren() !usize {
    const alloc = std.testing.allocator;
    const result = try std.process.run(alloc, std.testing.io, .{
        .argv = &.{ "ps", "-A", "-o", "ppid=,stat=" },
    });
    defer alloc.free(result.stdout);
    defer alloc.free(result.stderr);
    const me = std.c.getpid();
    var n: usize = 0;
    var lines = std.mem.tokenizeScalar(u8, result.stdout, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.tokenizeAny(u8, line, " \t");
        const ppid = std.fmt.parseInt(std.c.pid_t, fields.next() orelse continue, 10) catch continue;
        const stat = fields.next() orelse continue;
        if (ppid == me and stat[0] == 'Z') n += 1;
    }
    return n;
}

test "spawnDetached: no zombie after a wrapper exits" {
    switch (builtin.target.os.tag) {
        .windows, .ios => return error.SkipZigTest,
        else => {},
    }
    const io = std.testing.io;
    const before = try zombieChildren();
    // The wrapper exits at once but leaves a process that holds its
    // stderr. It must be reaped anyway.
    try spawnDetached(&.{ "/bin/sh", "-c", "sleep 2 & exit 0" }, .{ .log_stderr = false });
    try io.sleep(.fromMilliseconds(300), .awake);
    try std.testing.expectEqual(before, try zombieChildren());
}

test "spawnDetached: spawn error" {
    switch (builtin.target.os.tag) {
        .windows, .ios => return error.SkipZigTest,
        else => {},
    }
    try std.testing.expectError(
        error.FileNotFound,
        spawnDetached(&.{"/nonexistent/editor"}, .{ .log_stderr = false }),
    );
    // The reaper thread frees its handoff when it ends: if it never did,
    // the testing allocator would report a leak.
    try std.testing.io.sleep(.fromMilliseconds(100), .awake);
}

test "spawnDetached: stdin from /dev/null" {
    switch (builtin.target.os.tag) {
        .windows, .ios => return error.SkipZigTest,
        else => {},
    }
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(io, &buf)];

    // The child only compares its stdin with /dev/null and never reads it.
    // It writes the answer to a temporary file and renames it, so the file
    // is never seen half written. The folder is passed as `$1`, so no
    // character in its path can break the script.
    const script =
        "if [ /dev/fd/0 -ef /dev/null ]; then echo null; else echo other; fi " ++
        "> \"$1/out.tmp\" && mv \"$1/out.tmp\" \"$1/out\"";
    try spawnDetached(&.{ "/bin/sh", "-c", script, "sh", dir }, .{
        .log_stderr = false,
        .ignore_stdin = true,
    });

    var waited: u32 = 0;
    const out = while (true) : (waited += 50) {
        if (tmp.dir.readFileAlloc(io, "out", alloc, .limited(64))) |data| {
            break data;
        } else |err| switch (err) {
            error.FileNotFound => {
                if (waited >= 2000) return error.TestTimedOut;
                try io.sleep(.fromMilliseconds(50), .awake);
            },
            else => return err,
        }
    };
    defer alloc.free(out);
    try std.testing.expectEqualStrings("null\n", out);
}

fn reaperThread(io: std.Io, alloc: Allocator, handoff: *Handoff) void {
    handoff.ready.waitUncancelable(io);
    // Copy the child so it is non-const: wait() needs a mutable reference.
    var exe = handoff.child orelse {
        handoff.release(alloc);
        return;
    };
    handoff.release(alloc);

    if (exe.stderr) |stderr| {
        var buffer: [256]u8 = undefined;
        var stream = stderr.readerStreaming(io, &buffer);
        const reader = &stream.interface;
        while (true) {
            // Read inclusively so the delimiter is consumed:
            // takeDelimiterExclusive leaves the '\n' buffered, so once the
            // child writes a line this loop would receive an empty slice
            // forever, pinning a core and spamming empty warnings.
            const line = reader.takeDelimiterInclusive('\n') catch |outer| switch (outer) {
                error.EndOfStream => break,
                error.ReadFailed => break,
                error.StreamTooLong => reader.take(buffer.len) catch |inner| switch (inner) {
                    error.ReadFailed => break,
                    error.EndOfStream => break,
                },
            };
            log.warn("child stderr={s}", .{std.mem.trimEnd(u8, line, "\n")});
        }
    }
    _ = exe.wait(io) catch {};
}
