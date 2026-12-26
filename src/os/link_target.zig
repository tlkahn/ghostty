//! Helpers to turn a clicked link (a `path[:line[:column]]` match or a
//! local `file://` OSC 8 URI) into a file target, and to open text files
//! in an editor at a position.
//!
//! Local patch (not upstream): see `link-editor` in Config.zig.
const std = @import("std");
const Allocator = std.mem.Allocator;
const builtin = @import("builtin");

const log = std.log.scoped(.link_target);

/// A path with an optional position, as split from link text.
pub const Position = struct {
    path: []const u8,
    line: ?u32 = null,
    column: ?u32 = null,
};

/// An existing file or directory, with an optional position.
pub const Target = struct {
    /// Absolute path, owned by the allocator passed to the constructor.
    abs_path: []const u8,
    line: ?u32 = null,
    column: ?u32 = null,

    pub fn deinit(self: *const Target, alloc: Allocator) void {
        alloc.free(self.abs_path);
    }
};

/// Split a trailing `:line[:column]` off of text. Only the last path
/// component is searched, from the right. A trailing `:in` (from Ruby
/// backtraces) or a lone trailing `:` is dropped first; any other trailing
/// word means no position. Then up
/// to two `:digits` fields are taken: two are line and column, one is the
/// line. A last field that is not all digits, an overflow or a line of 0
/// means no position. A column of 0 means no column.
pub fn splitPosition(text: []const u8) Position {
    const none: Position = .{ .path = text };
    const last_start = if (std.mem.lastIndexOfScalar(u8, text, '/')) |i| i + 1 else 0;

    var end = text.len;
    if (lastColon(text, last_start, end)) |c| {
        const word = text[c + 1 .. end];
        if (word.len == 0 or std.mem.eql(u8, word, "in")) end = c;
    }

    const c1 = lastColon(text, last_start, end) orelse return none;
    const f1 = text[c1 + 1 .. end];
    const n1 = parseField(f1) catch return none;

    // A second field before the first makes line:column.
    if (lastColon(text, last_start, c1)) |c2| {
        if (parseField(text[c2 + 1 .. c1])) |n2| {
            if (c2 == last_start or n2 == 0) return none;
            return .{
                .path = text[0..c2],
                .line = n2,
                .column = if (n1 == 0) null else n1,
            };
        } else |_| {}
    }

    if (c1 == last_start or n1 == 0) return none;
    return .{ .path = text[0..c1], .line = n1 };
}

/// The last `:` in text[start..end], as an index into text.
fn lastColon(text: []const u8, start: usize, end: usize) ?usize {
    const i = std.mem.lastIndexOfScalar(u8, text[start..end], ':') orelse return null;
    return start + i;
}

/// Parse a non-empty field of only ASCII digits as a u32.
fn parseField(s: []const u8) error{Invalid}!u32 {
    if (s.len == 0) return error.Invalid;
    for (s) |ch| if (!std.ascii.isDigit(ch)) return error.Invalid;
    return std.fmt.parseInt(u32, s, 10) catch error.Invalid;
}

/// The leading run of ASCII digits in s.
fn digits(s: []const u8) []const u8 {
    var n: usize = 0;
    while (n < s.len and std.ascii.isDigit(s[n])) n += 1;
    return s[0..n];
}

/// Make path absolute and canonical, and check it exists. A `~/` prefix
/// is replaced by home, and any other relative path is joined with pwd.
/// The path is canonicalized by the filesystem, so `..` after a symlink
/// goes to the symlink target's parent. Returns an owned path or null.
fn existingAbs(
    io: std.Io,
    alloc: Allocator,
    pwd: ?[]const u8,
    home: ?[]const u8,
    path: []const u8,
) Allocator.Error!?[]u8 {
    if (path.len == 0) return null;
    const joined = if (std.mem.startsWith(u8, path, "~/"))
        try std.fs.path.join(alloc, &.{ home orelse return null, path[2..] })
    else if (std.fs.path.isAbsolute(path))
        try alloc.dupe(u8, path)
    else
        try std.fs.path.join(alloc, &.{ pwd orelse return null, path });
    defer alloc.free(joined);

    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = std.Io.Dir.cwd().realPathFile(io, joined, &buf) catch return null;
    return try alloc.dupe(u8, buf[0..n]);
}

/// Resolve link text to an existing file or directory. In order, this
/// tries the full text (so a file with a `:` in its name wins), then the
/// text with a `:line[:column]` suffix removed, then, for `path:N:M`, the
/// file `path:N` at line M. `~/` is replaced by home and other relative
/// text is joined with `pwd`. Returns null if nothing exists.
pub fn resolve(
    io: std.Io,
    alloc: Allocator,
    pwd: ?[]const u8,
    home: ?[]const u8,
    text: []const u8,
) Allocator.Error!?Target {
    if (try existingAbs(io, alloc, pwd, home, text)) |abs| return .{ .abs_path = abs };

    const pos = splitPosition(text);
    if (pos.line == null) return null;
    if (try existingAbs(io, alloc, pwd, home, pos.path)) |abs| {
        return .{ .abs_path = abs, .line = pos.line, .column = pos.column };
    }

    // `notes:12:5` may be line 5 of the file `notes:12`.
    if (pos.column) |column| {
        const line_start = pos.path.len + 1;
        const file = text[0 .. line_start + digits(text[line_start..]).len];
        if (try existingAbs(io, alloc, pwd, home, file)) |abs| {
            return .{ .abs_path = abs, .line = column };
        }
    }
    return null;
}

/// Resolve a `file:` URI with an empty, `localhost` or local hostname to
/// an existing file or directory. The position comes from a `#L12`,
/// `#L12C5`, `#12` or `#12:5` fragment, or from a trailing `:12[:5]` on the
/// path; any other fragment gives no position. Returns null for any other
/// URI, for one with a query (the link is not just a file), or if nothing
/// exists.
pub fn fromFileUri(io: std.Io, alloc: Allocator, uri_text: []const u8) Allocator.Error!?Target {
    const uri = std.Uri.parse(uri_text) catch return null;
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "file")) return null;
    if (uri.user != null or uri.password != null or uri.port != null) return null;
    if (uri.query != null) return null;

    if (uri.host) |host_component| {
        var host_buf: [256]u8 = undefined;
        const host = host_component.toRaw(&host_buf) catch return null;
        if (host.len > 0 and !isLocalHost(host)) return null;
    }

    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = uri.path.toRaw(&path_buf) catch return null;
    if (!std.fs.path.isAbsolute(path)) return null;

    const frag: Position = frag: {
        const component = uri.fragment orelse break :frag .{ .path = "" };
        var frag_buf: [64]u8 = undefined;
        const f = component.toRaw(&frag_buf) catch break :frag .{ .path = "" };
        break :frag parseFragment(f);
    };

    var target = try resolve(io, alloc, null, null, path) orelse return null;
    if (frag.line != null) {
        target.line = frag.line;
        target.column = frag.column;
    }
    return target;
}

/// True if text starts with one of schemes (such as `https://`), ignoring
/// case. Such links are URLs, never paths, so they are not resolved.
pub fn isSchemeUrl(text: []const u8, schemes: []const []const u8) bool {
    for (schemes) |scheme| {
        if (std.ascii.startsWithIgnoreCase(text, scheme)) return true;
    }
    return false;
}

/// True for `localhost` or this machine's hostname, ignoring case
/// (hostnames are case-insensitive). `hostname.isLocal` is case-sensitive
/// and is left alone because OSC 7 uses it.
fn isLocalHost(host: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(host, "localhost")) return true;
    switch (builtin.os.tag) {
        .windows => {
            const windows = @import("windows.zig");
            var buf: [256:0]u8 = undefined;
            var size: windows.DWORD = buf.len;
            if (windows.exp.kernel32.GetComputerNameA(&buf, &size) == windows.FALSE) return false;
            return std.ascii.eqlIgnoreCase(host, buf[0..size]);
        },
        else => {
            var buf: [std.posix.HOST_NAME_MAX]u8 = undefined;
            const ours = std.posix.gethostname(&buf) catch return false;
            return std.ascii.eqlIgnoreCase(host, ours);
        },
    }
}

/// Parse a fragment that is exactly `L12`, `L12C5`, `12` or `12:5` (`L`
/// and `C` in either case), with numbers above 0. Anything else, such as
/// `#section`, gives no position. Only line and column are set.
fn parseFragment(f: []const u8) Position {
    const none: Position = .{ .path = "" };
    var s = f;
    var sep: u8 = ':';
    if (s.len > 0 and std.ascii.toUpper(s[0]) == 'L') {
        s = s[1..];
        sep = 'C';
    }
    const line_str = digits(s);
    const line = parseField(line_str) catch return none;
    if (line == 0) return none;
    s = s[line_str.len..];
    if (s.len == 0) return .{ .path = "", .line = line };
    if (std.ascii.toUpper(s[0]) != sep) return none;
    const column = parseField(s[1..]) catch return none;
    if (column == 0) return none;
    return .{ .path = "", .line = line, .column = column };
}

/// Extensions of files that are never opened in the editor, even if
/// their first bytes look like text.
const non_text_extensions = [_][]const u8{
    // audio
    "mp3",  "m4a",   "wav",  "flac",  "aac",  "ogg",   "opus",   "aiff",  "aif",
    // video
    "mp4",  "m4v",   "mov",  "mkv",   "webm", "avi",
    // images
      "png",    "jpg",   "jpeg",
    "gif",  "webp",  "heic", "tif",   "tiff", "bmp",   "ico",    "psd",
    // documents
      "pdf",
    "doc",  "docx",  "xls",  "xlsx",  "ppt",  "pptx",  "key",    "pages", "numbers",
    "epub",
    // archives
    "zip",   "tar",  "gz",    "tgz",  "bz2",   "xz",     "7z",    "rar",
    "dmg",  "iso",
    // fonts
      "ttf",  "otf",   "woff", "woff2",
    // databases
    "sqlite", "db",
    // compiled
       "o",
    "a",    "dylib", "so",   "class", "pyc",  "wasm",
};

fn hasNonTextExtension(path: []const u8) bool {
    const ext = std.fs.path.extension(path);
    if (ext.len < 2) return false;
    for (non_text_extensions) |e| {
        if (std.ascii.eqlIgnoreCase(ext[1..], e)) return true;
    }
    return false;
}

/// Returns true if the path is a regular file that looks like text: its
/// extension is not a known non-text type, and its first 8 KiB has no NUL
/// byte and is valid UTF-8.
///
/// The path is checked to be a regular file before it is opened, so a
/// FIFO or device is never opened (opening a FIFO blocks until a writer
/// appears). On POSIX it is opened non-blocking, and checked again after
/// opening in case it was swapped in between.
pub fn isTextFile(io: std.Io, path: []const u8) bool {
    if (hasNonTextExtension(path)) return false;

    const path_stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    if (path_stat.kind != .file) return false;

    const file = openForSniffing(io, path) catch return false;
    defer file.close(io);
    const stat = file.stat(io) catch return false;
    if (stat.kind != .file) return false;

    // Read 3 bytes past 8 KiB, so that a character cut at the edge can be
    // told apart from a byte that is invalid whatever follows it.
    var buf: [sniff_len + 3]u8 = undefined;
    const n = file.readPositionalAll(io, &buf, 0) catch return false;
    return looksLikeText(buf[0..n], stat.size > n);
}

/// How much of a file `isTextFile` checks.
const sniff_len = 8192;

fn openForSniffing(io: std.Io, path: []const u8) !std.Io.File {
    switch (builtin.os.tag) {
        .windows, .wasi => return std.Io.Dir.cwd().openFile(io, path, .{}),
        else => {
            const fd = try std.posix.openat(std.posix.AT.FDCWD, path, .{
                .ACCMODE = .RDONLY,
                .NONBLOCK = true,
                .CLOEXEC = true,
            }, 0);
            return .{ .handle = fd, .flags = .{ .nonblocking = true } };
        },
    }
}

/// No NUL byte and valid UTF-8. If data was cut from a longer file, a
/// character cut off at the end is allowed: it is enough that a prefix of
/// at least `sniff_len` bytes, at most 3 bytes shorter than data, is valid.
fn looksLikeText(data: []const u8, truncated: bool) bool {
    if (std.mem.indexOfScalar(u8, data, 0) != null) return false;
    if (std.unicode.utf8ValidateSlice(data)) return true;
    if (!truncated) return false;

    const shortest = @max(sniff_len, data.len -| 3);
    var len = data.len;
    while (len > shortest) {
        len -= 1;
        if (std.unicode.utf8ValidateSlice(data[0..len])) return true;
    }
    return false;
}

pub const SplitError = Allocator.Error || error{UnmatchedQuote};

/// Split s into words, like a POSIX shell but with no expansion. Unquoted
/// whitespace separates words. Text in `'...'` is literal. In `"..."`,
/// `\"` and `\\` stand for `"` and `\`, and any other backslash is kept.
/// Outside quotes, `\x` stands for x. Quoted and unquoted parts next to
/// each other make one word, and `""` or `''` alone is an empty word. A
/// quote that is never closed is an error.
pub fn tokenize(alloc: Allocator, s: []const u8) SplitError![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (list.items) |w| alloc.free(w);
        list.deinit(alloc);
    }
    var word: std.ArrayList(u8) = .empty;
    defer word.deinit(alloc);
    var in_word = false;

    var i: usize = 0;
    while (i < s.len) {
        const ch = s[i];
        if (std.ascii.isWhitespace(ch)) {
            if (in_word) try list.append(alloc, try word.toOwnedSlice(alloc));
            in_word = false;
            i += 1;
            continue;
        }
        in_word = true;
        switch (ch) {
            '\'' => {
                const close = std.mem.indexOfScalarPos(u8, s, i + 1, '\'') orelse
                    return error.UnmatchedQuote;
                try word.appendSlice(alloc, s[i + 1 .. close]);
                i = close + 1;
            },
            '"' => {
                i += 1;
                while (true) : (i += 1) {
                    if (i >= s.len) return error.UnmatchedQuote;
                    if (s[i] == '"') break;
                    if (s[i] == '\\' and i + 1 < s.len and
                        (s[i + 1] == '"' or s[i + 1] == '\\')) i += 1;
                    try word.append(alloc, s[i]);
                }
                i += 1;
            },
            '\\' => {
                // A trailing backslash is kept as is.
                if (i + 1 < s.len) i += 1;
                try word.append(alloc, s[i]);
                i += 1;
            },
            else => {
                try word.append(alloc, ch);
                i += 1;
            },
        }
    }
    if (in_word) try list.append(alloc, try word.toOwnedSlice(alloc));
    return try list.toOwnedSlice(alloc);
}

/// Split a command string into argv with `tokenize`, after putting back
/// outer quotes that the config reader stripped (see `lostOuterQuotes`).
///
/// The split always comes first. Only when its first word is not an
/// executable file, or the string does not split, is the whole string
/// used as the one argument, if it is an absolute path with whitespace
/// that names an executable file (an unquoted path with spaces). So
/// `/opt/ed -n` runs `/opt/ed` whenever that exists.
///
/// All memory is allocated with alloc: an arena is recommended.
pub fn splitCommand(io: std.Io, alloc: Allocator, cmd: []const u8) SplitError![]const []const u8 {
    const trimmed = std.mem.trim(u8, cmd, &std.ascii.whitespace);
    const split = splitRepaired(alloc, trimmed);

    if (std.fs.path.isAbsolute(trimmed) and
        std.mem.indexOfAny(u8, trimmed, &std.ascii.whitespace) != null)
    {
        const split_runs = if (split) |argv|
            argv.len > 0 and isExecutableFile(io, argv[0])
        else |_|
            false;
        if (!split_runs and isExecutableFile(io, trimmed)) {
            if (split) |argv| {
                for (argv) |arg| alloc.free(arg);
                alloc.free(argv);
            } else |_| {}
            const argv = try alloc.alloc([]const u8, 1);
            argv[0] = try alloc.dupe(u8, trimmed);
            return argv;
        }
    }
    return split;
}

/// `tokenize`, after putting back outer quotes the config reader stripped.
fn splitRepaired(alloc: Allocator, s: []const u8) SplitError![]const []const u8 {
    if (!lostOuterQuotes(s)) return tokenize(alloc, s);
    const repaired = try std.mem.concat(alloc, u8, &.{ "\"", s, "\"" });
    defer alloc.free(repaired);
    return tokenize(alloc, repaired);
}

/// True for a regular file (after symlinks) that we may execute.
fn isExecutableFile(io: std.Io, path: []const u8) bool {
    const cwd = std.Io.Dir.cwd();
    const stat = cwd.statFile(io, path, .{}) catch return false;
    if (stat.kind != .file) return false;
    cwd.access(io, path, .{ .execute = true }) catch return false;
    return true;
}

/// Ghostty's config reader (`LineIterator` in src/cli/args.zig) strips
/// the outer `"` from any value that starts and ends with one, even when
/// they belong to two different words. So `"/a b/ed" "--new-window"`
/// arrives here as `/a b/ed" "--new-window`. Detect that damage: an even
/// number of `"`, the first of which closes a word (a non-space before it,
/// a space or the end after it). An intact value never has a closing
/// quote first. The caller puts the outer quotes back.
///
/// TODO: the real fix belongs in `LineIterator`: strip the outer quotes
/// only when the value has no inner `"`. That also fixes Ghostty's
/// `command` option, which has the same problem.
fn lostOuterQuotes(s: []const u8) bool {
    if (std.mem.count(u8, s, "\"") % 2 != 0) return false;
    const first = std.mem.indexOfScalar(u8, s, '"') orelse return false;
    if (first == 0 or std.ascii.isWhitespace(s[first - 1])) return false;
    return first + 1 == s.len or std.ascii.isWhitespace(s[first + 1]);
}

/// The editor from `$VISUAL`, then `$EDITOR`, split into argv, or null.
pub fn editorFromEnv(io: std.Io, alloc: Allocator, environ: std.process.Environ) SplitError!?[]const []const u8 {
    var values: [2]?[]u8 = .{ null, null };
    defer for (values) |v| if (v) |value| alloc.free(value);
    for ([_][]const u8{ "VISUAL", "EDITOR" }, &values) |key, *out| {
        out.* = environ.getAlloc(alloc, key) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => null,
        };
    }
    return editorFromValues(io, alloc, values[0], values[1]);
}

/// The editor from the values of `$VISUAL` and `$EDITOR`, split into
/// argv, or null. An unset or blank `$VISUAL` falls back to `$EDITOR`.
pub fn editorFromValues(
    io: std.Io,
    alloc: Allocator,
    visual: ?[]const u8,
    editor: ?[]const u8,
) SplitError!?[]const []const u8 {
    for ([_]?[]const u8{ visual, editor }) |maybe| {
        const value = maybe orelse continue;
        const argv = try splitCommand(io, alloc, value);
        if (argv.len > 0) return argv;
        alloc.free(argv);
    }
    return null;
}

/// Position templates chosen by editor basename when none is configured.
const presets = [_]struct { names: []const []const u8, template: []const u8 }{
    .{ .names = &.{ "subl", "sublime_text", "zed" }, .template = "{path}:{line}:{column}" },
    .{ .names = &.{ "code", "code-insiders", "cursor", "codium", "windsurf" }, .template = "-g {path}:{line}:{column}" },
    .{ .names = &.{ "emacs", "emacsclient" }, .template = "+{line}:{column} {path}" },
    .{ .names = &.{"mate"}, .template = "-l {line}:{column} {path}" },
    .{ .names = &.{"bbedit"}, .template = "+{line} {path}" },
};

fn presetTemplate(editor0: []const u8) []const u8 {
    const base = std.fs.path.basename(editor0);
    for (presets) |p| for (p.names) |name| {
        if (std.mem.eql(u8, base, name)) return p.template;
    };
    return "{path}";
}

/// Build the argv to open target in the editor. The position template is
/// split like a command (`tokenize`, with the same repair of stripped
/// outer quotes) and `{path}`, `{line}` and `{column}` are replaced in each
/// argument (line and column default to 1). Without a template, a preset
/// is chosen by the editor's basename.
///
/// All memory is allocated with alloc: an arena is recommended.
pub fn editorArgv(
    alloc: Allocator,
    editor: []const []const u8,
    position_template: ?[]const u8,
    target: Target,
) SplitError![]const []const u8 {
    std.debug.assert(editor.len > 0);
    const template = position_template orelse presetTemplate(editor[0]);

    var line_buf: [16]u8 = undefined;
    var col_buf: [16]u8 = undefined;
    const line = std.fmt.bufPrint(&line_buf, "{d}", .{target.line orelse 1}) catch unreachable;
    const col = std.fmt.bufPrint(&col_buf, "{d}", .{target.column orelse 1}) catch unreachable;

    var list: std.ArrayList([]const u8) = .empty;
    for (editor) |arg| try list.append(alloc, try alloc.dupe(u8, arg));

    const words = try splitRepaired(alloc, std.mem.trim(u8, template, &std.ascii.whitespace));
    for (words) |arg| {
        var out: std.Io.Writer.Allocating = .init(alloc);
        var rest: []const u8 = arg;
        while (std.mem.indexOfScalar(u8, rest, '{')) |open| {
            out.writer.writeAll(rest[0..open]) catch return error.OutOfMemory;
            rest = rest[open..];
            const value: ?[]const u8 = if (std.mem.startsWith(u8, rest, "{path}"))
                target.abs_path
            else if (std.mem.startsWith(u8, rest, "{line}"))
                line
            else if (std.mem.startsWith(u8, rest, "{column}"))
                col
            else
                null;
            if (value) |v| {
                out.writer.writeAll(v) catch return error.OutOfMemory;
                rest = rest[std.mem.indexOfScalar(u8, rest, '}').? + 1 ..];
            } else {
                out.writer.writeByte('{') catch return error.OutOfMemory;
                rest = rest[1..];
            }
        }
        out.writer.writeAll(rest) catch return error.OutOfMemory;
        try list.append(alloc, try out.toOwnedSlice());
    }

    return try list.toOwnedSlice(alloc);
}

// ---------------------------------------------------------------------------
// Tests

const testing = std.testing;

fn expectPosition(expected: Position, actual: Position) !void {
    try testing.expectEqualStrings(expected.path, actual.path);
    try testing.expectEqual(expected.line, actual.line);
    try testing.expectEqual(expected.column, actual.column);
}

test "splitPosition" {
    try expectPosition(.{ .path = "x.md" }, splitPosition("x.md"));
    try expectPosition(.{ .path = "x.md", .line = 1 }, splitPosition("x.md:1"));
    try expectPosition(.{ .path = "src/x.ts", .line = 42, .column = 15 }, splitPosition("src/x.ts:42:15"));
    try expectPosition(.{ .path = "/a/base.rb", .line = 35 }, splitPosition("/a/base.rb:35:in"));
    try expectPosition(.{ .path = "a.py", .line = 3 }, splitPosition("a.py:3:"));
    // Only the last component is searched.
    try expectPosition(.{ .path = "a:1/b.md" }, splitPosition("a:1/b.md"));
    try expectPosition(.{ .path = "a:1/b.md", .line = 2 }, splitPosition("a:1/b.md:2"));
    // A colon not followed by a digit is part of the path.
    try expectPosition(.{ .path = "a:b.md", .line = 7 }, splitPosition("a:b.md:7"));
    // Nothing before the colon: not a position.
    try expectPosition(.{ .path = ":12" }, splitPosition(":12"));
    // Overflow: no position.
    try expectPosition(.{ .path = "a.md:99999999999" }, splitPosition("a.md:99999999999"));
    try expectPosition(.{ .path = "a.py:12:99999999999" }, splitPosition("a.py:12:99999999999"));
    // A field that is not all digits: no position.
    try expectPosition(.{ .path = "report:2026.md" }, splitPosition("report:2026.md"));
    try expectPosition(.{ .path = "a.py:12abc" }, splitPosition("a.py:12abc"));
    try expectPosition(.{ .path = "report:2026.md", .line = 12 }, splitPosition("report:2026.md:12"));
    // One trailing word or lone colon is dropped.
    try expectPosition(.{ .path = "base.rb", .line = 35 }, splitPosition("base.rb:35:in"));
    try expectPosition(.{ .path = "x.ts", .line = 3, .column = 4 }, splitPosition("x.ts:3:4:in"));
    try expectPosition(.{ .path = "a.rb:in" }, splitPosition("a.rb:in"));
    // Only `:in` is dropped: another word means no position.
    try expectPosition(.{ .path = "report.md:12:backup" }, splitPosition("report.md:12:backup"));
    try expectPosition(.{ .path = "report.md:12:IN" }, splitPosition("report.md:12:IN"));
    try expectPosition(.{ .path = "a.rb", .line = 35 }, splitPosition("a.rb:35:in"));
    try expectPosition(.{ .path = "a.py", .line = 3 }, splitPosition("a.py:3:"));
    try expectPosition(.{ .path = "x.ts", .line = 42, .column = 15 }, splitPosition("x.ts:42:15"));
    // Line 0 is no position; column 0 is no column.
    try expectPosition(.{ .path = "a.md:0" }, splitPosition("a.md:0"));
    try expectPosition(.{ .path = "a.md", .line = 3 }, splitPosition("a.md:3:0"));
}

const TestDir = struct {
    tmp: testing.TmpDir,
    /// Allocated so that it stays valid when TestDir is copied.
    path: []const u8,

    fn init() !TestDir {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const len = try tmp.dir.realPath(testing.io, &buf);
        return .{ .tmp = tmp, .path = try testing.allocator.dupe(u8, buf[0..len]) };
    }

    fn deinit(self: *TestDir) void {
        testing.allocator.free(self.path);
        self.tmp.cleanup();
    }

    fn write(self: *TestDir, name: []const u8, data: []const u8) !void {
        try self.tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = data });
    }

    fn abs(self: *const TestDir, alloc: Allocator, name: []const u8) ![]u8 {
        return std.fs.path.join(alloc, &.{ self.path, name });
    }
};

fn expectTarget(
    expected_path: []const u8,
    line: ?u32,
    column: ?u32,
    actual: ?Target,
) !void {
    const t = actual orelse return error.TestExpectedTarget;
    defer t.deinit(testing.allocator);
    try testing.expectEqualStrings(expected_path, t.abs_path);
    try testing.expectEqual(line, t.line);
    try testing.expectEqual(column, t.column);
}

test "resolve" {
    const alloc = testing.allocator;
    var td: TestDir = try .init();
    defer td.deinit();
    try td.write("a.md", "# hi\n");
    try td.write("b.py:3", "weird name\n");
    try td.tmp.dir.createDir(testing.io, "sub", .default_dir);

    const a = try td.abs(alloc, "a.md");
    defer alloc.free(a);
    const b = try td.abs(alloc, "b.py:3");
    defer alloc.free(b);
    const sub = try td.abs(alloc, "sub");
    defer alloc.free(sub);

    // Relative
    try expectTarget(a, null, null, try resolve(testing.io, alloc, td.path, null, "a.md"));
    try expectTarget(a, 1, null, try resolve(testing.io, alloc, td.path, null, "a.md:1"));
    try expectTarget(a, 12, 5, try resolve(testing.io, alloc, td.path, null, "a.md:12:5"));
    try expectTarget(a, null, null, try resolve(testing.io, alloc, td.path, null, "./sub/../a.md"));
    // Absolute, pwd ignored
    try expectTarget(a, null, null, try resolve(testing.io, alloc, null, null, a));
    {
        const with_line = try std.fmt.allocPrint(alloc, "{s}:3", .{a});
        defer alloc.free(with_line);
        try expectTarget(a, 3, null, try resolve(testing.io, alloc, "/nonexistent", null, with_line));
    }
    // A real file with a colon in its name wins.
    try expectTarget(b, null, null, try resolve(testing.io, alloc, td.path, null, "b.py:3"));
    // Directories resolve too.
    try expectTarget(sub, null, null, try resolve(testing.io, alloc, td.path, null, "sub"));
    // Missing
    try testing.expect(try resolve(testing.io, alloc, td.path, null, "nope/missing.md:4") == null);
    try testing.expect(try resolve(testing.io, alloc, td.path, null, "https://ghostty.org") == null);
    // Relative with no pwd
    try testing.expect(try resolve(testing.io, alloc, null, null, "a.md") == null);
}

test "resolve: colons in names" {
    const alloc = testing.allocator;
    var td: TestDir = try .init();
    defer td.deinit();
    try td.write("notes:12", "n\n");
    try td.write("report:2026.md", "r\n");

    const notes = try td.abs(alloc, "notes:12");
    defer alloc.free(notes);
    const report = try td.abs(alloc, "report:2026.md");
    defer alloc.free(report);

    // path:N is the file, the last field is the line.
    try expectTarget(notes, 5, null, try resolve(testing.io, alloc, td.path, null, "notes:12:5"));
    try expectTarget(notes, null, null, try resolve(testing.io, alloc, td.path, null, "notes:12"));
    try expectTarget(report, null, null, try resolve(testing.io, alloc, td.path, null, "report:2026.md"));
    try expectTarget(report, 12, null, try resolve(testing.io, alloc, td.path, null, "report:2026.md:12"));
    try expectTarget(report, 12, 3, try resolve(testing.io, alloc, td.path, null, "report:2026.md:12:3"));
}

test "resolve: .. follows symlinks" {
    const alloc = testing.allocator;
    var td: TestDir = try .init();
    defer td.deinit();
    // link -> real/inner, so link/.. is real, not the top directory.
    try td.tmp.dir.createDirPath(testing.io, "real/inner");
    try td.write("real/f.md", "real\n");
    try td.write("f.md", "decoy\n");
    try td.tmp.dir.symLink(testing.io, "real/inner", "link", .{ .is_directory = true });

    const real_f = try td.abs(alloc, "real/f.md");
    defer alloc.free(real_f);
    try expectTarget(real_f, 4, null, try resolve(testing.io, alloc, td.path, null, "link/../f.md:4"));
}

test "resolve: home" {
    const alloc = testing.allocator;
    var td: TestDir = try .init();
    defer td.deinit();
    try td.write("a.md", "a\n");
    const a = try td.abs(alloc, "a.md");
    defer alloc.free(a);

    try expectTarget(a, 3, null, try resolve(testing.io, alloc, "/nonexistent", td.path, "~/a.md:3"));
    try expectTarget(a, null, null, try resolve(testing.io, alloc, null, td.path, "~/a.md"));
    // No home: not resolved, even if pwd has a `~` folder.
    try td.tmp.dir.createDir(testing.io, "~", .default_dir);
    try td.write("~/a.md", "tilde\n");
    try testing.expect(try resolve(testing.io, alloc, td.path, null, "~/a.md:3") == null);
}

test "isTextFile" {
    const alloc = testing.allocator;
    var td: TestDir = try .init();
    defer td.deinit();

    const Case = struct { name: []const u8, data: []const u8, text: bool };
    const cases = [_]Case{
        .{ .name = "a.md", .data = "# Title\n\nhello\n", .text = true },
        .{ .name = "a.py", .data = "#!/usr/bin/env python\nprint('é')\n", .text = true },
        .{ .name = "empty.txt", .data = "", .text = true },
        .{ .name = "noext", .data = "plain\n", .text = true },
        .{ .name = "icon.svg", .data = "<svg xmlns=\"http://www.w3.org/2000/svg\"/>\n", .text = true },
        // ID3 tag: all ASCII up front, caught by extension.
        .{ .name = "song.mp3", .data = "ID3\x03\x00\x00\x00\x00\x00\x00", .text = false },
        .{ .name = "SONG.MP3", .data = "ID3", .text = false },
        .{ .name = "pic.png", .data = "\x89PNG\r\n\x1a\n\x00\x00", .text = false },
        // All-ASCII PDF: caught by extension.
        .{ .name = "doc.pdf", .data = "%PDF-1.4\n1 0 obj\n<<>>\nendobj\n", .text = false },
        .{ .name = "latin1.txt", .data = "caf\xe9\n", .text = false },
        .{ .name = "nul.txt", .data = "a\x00b", .text = false },
    };
    for (cases) |c| {
        try td.write(c.name, c.data);
        const p = try td.abs(alloc, c.name);
        defer alloc.free(p);
        testing.expectEqual(c.text, isTextFile(testing.io, p)) catch |err| {
            std.debug.print("case {s}\n", .{c.name});
            return err;
        };
    }

    // A multi-byte character cut at the 8 KiB edge is still text.
    {
        var buf: [8192 + 16]u8 = undefined;
        @memset(&buf, 'a');
        // "é" is 0xC3 0xA9: put 0xC3 as the last byte of the first 8 KiB.
        buf[8191] = 0xC3;
        buf[8192] = 0xA9;
        try td.write("cut.txt", &buf);
        const p = try td.abs(alloc, "cut.txt");
        defer alloc.free(p);
        try testing.expect(isTextFile(testing.io, p));
    }
    // A file of exactly 8 KiB is read whole: a cut-off last character
    // makes it not text.
    {
        var buf: [8192]u8 = undefined;
        @memset(&buf, 'a');
        buf[8191] = 0xC3;
        try td.write("exact.txt", &buf);
        const p = try td.abs(alloc, "exact.txt");
        defer alloc.free(p);
        try testing.expect(!isTextFile(testing.io, p));
    }
    // So is a file of a few bytes over 8 KiB, which fits in the read.
    {
        var buf: [8194]u8 = undefined;
        @memset(&buf, 'a');
        buf[8193] = 0xC3;
        try td.write("over.txt", &buf);
        const p = try td.abs(alloc, "over.txt");
        defer alloc.free(p);
        try testing.expect(!isTextFile(testing.io, p));
    }
    // A byte that can never start a character, at the edge, is not text:
    // it is invalid whatever follows it.
    for ([_]u8{ 0xC0, 0xC1, 0xF5, 0xFF }) |bad| {
        var buf: [8192 + 16]u8 = undefined;
        @memset(&buf, 'a');
        buf[8191] = bad;
        try td.write("bad-edge.txt", &buf);
        const p = try td.abs(alloc, "bad-edge.txt");
        defer alloc.free(p);
        testing.expect(!isTextFile(testing.io, p)) catch |err| {
            std.debug.print("byte 0x{X}\n", .{bad});
            return err;
        };
    }
    // An overlong pair across the edge is not text either.
    {
        var buf: [8192 + 16]u8 = undefined;
        @memset(&buf, 'a');
        buf[8191] = 0xC0;
        buf[8192] = 0x80;
        try td.write("overlong.txt", &buf);
        const p = try td.abs(alloc, "overlong.txt");
        defer alloc.free(p);
        try testing.expect(!isTextFile(testing.io, p));
    }
    // A 4-byte character cut after 3 bytes at the edge is still text.
    {
        var buf: [8192 + 16]u8 = undefined;
        @memset(&buf, 'a');
        // U+1F600 is F0 9F 98 80.
        @memcpy(buf[8192..8196], "\xF0\x9F\x98\x80");
        try td.write("emoji.txt", &buf);
        const p = try td.abs(alloc, "emoji.txt");
        defer alloc.free(p);
        try testing.expect(isTextFile(testing.io, p));
    }
    // ...but a lone lead byte at the end of a short file is not.
    {
        try td.write("short.txt", "abc\xC3");
        const p = try td.abs(alloc, "short.txt");
        defer alloc.free(p);
        try testing.expect(!isTextFile(testing.io, p));
    }

    // Directories and missing files are not text.
    try testing.expect(!isTextFile(testing.io, td.path));
    {
        const p = try td.abs(alloc, "missing.md");
        defer alloc.free(p);
        try testing.expect(!isTextFile(testing.io, p));
    }
}

test "isTextFile: a FIFO is not opened" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const c = struct {
        extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;
    };
    const alloc = testing.allocator;
    var td: TestDir = try .init();
    defer td.deinit();
    const p = try std.fs.path.joinZ(alloc, &.{ td.path, "pipe.txt" });
    defer alloc.free(p);
    try testing.expectEqual(@as(c_int, 0), c.mkfifo(p, 0o600));
    // Opening a FIFO for reading blocks until a writer appears: this
    // must return at once.
    try testing.expect(!isTextFile(testing.io, p));
}

test "isLocalHost" {
    try testing.expect(isLocalHost("localhost"));
    try testing.expect(isLocalHost("LOCALHOST"));
    try testing.expect(!isLocalHost("not-the-local-hostname.example"));
    if (builtin.os.tag == .windows) return;

    var buf: [std.posix.HOST_NAME_MAX]u8 = undefined;
    const ours = try std.posix.gethostname(&buf);
    try testing.expect(isLocalHost(ours));
    // The same name in a different case.
    var swapped_buf: [std.posix.HOST_NAME_MAX]u8 = undefined;
    const swapped = swapped_buf[0..ours.len];
    for (ours, swapped) |ch, *out| out.* = if (std.ascii.isUpper(ch))
        std.ascii.toLower(ch)
    else
        std.ascii.toUpper(ch);
    try testing.expect(isLocalHost(swapped));
}

test "fromFileUri" {
    const alloc = testing.allocator;
    var td: TestDir = try .init();
    defer td.deinit();
    try td.write("a b.py", "print(1)\n");
    try td.write("c.md", "c\n");

    const ab = try td.abs(alloc, "a b.py");
    defer alloc.free(ab);
    const c = try td.abs(alloc, "c.md");
    defer alloc.free(c);

    // Paths from realPath have no characters other than the space that
    // need encoding in these tests.
    const dir_enc = try std.mem.replaceOwned(u8, alloc, td.path, " ", "%20");
    defer alloc.free(dir_enc);

    const Case = struct { fmt: []const u8, path: ?[]const u8, line: ?u32 = null, column: ?u32 = null };
    const cases = [_]Case{
        .{ .fmt = "file://{s}/c.md", .path = c },
        .{ .fmt = "file://localhost{s}/c.md", .path = c },
        .{ .fmt = "file://LOCALHOST{s}/c.md", .path = c },
        .{ .fmt = "file:{s}/c.md", .path = c },
        .{ .fmt = "file://{s}/a%20b.py", .path = ab },
        .{ .fmt = "file://{s}/a%20b.py#L12", .path = ab, .line = 12 },
        .{ .fmt = "file://{s}/a%20b.py#L12C5", .path = ab, .line = 12, .column = 5 },
        .{ .fmt = "file://{s}/a%20b.py#12", .path = ab, .line = 12 },
        .{ .fmt = "file://{s}/a%20b.py:12:5", .path = ab, .line = 12, .column = 5 },
        .{ .fmt = "file://{s}/c.md#section", .path = c },
        .{ .fmt = "file://{s}/a%20b.py#12:5", .path = ab, .line = 12, .column = 5 },
        .{ .fmt = "file://{s}/a%20b.py#l12c5", .path = ab, .line = 12, .column = 5 },
        // A fragment that is not exactly a position gives none.
        .{ .fmt = "file://{s}/c.md#L12abc", .path = c },
        .{ .fmt = "file://{s}/c.md#L12C", .path = c },
        .{ .fmt = "file://{s}/c.md#L0C0", .path = c },
        .{ .fmt = "file://{s}/c.md#L12C0", .path = c },
        .{ .fmt = "file://{s}/c.md#12x", .path = c },
        .{ .fmt = "file://{s}/c.md#12C5", .path = c },
        .{ .fmt = "file://{s}/c.md#L12:5", .path = c },
        .{ .fmt = "file://{s}/c.md#L99999999999", .path = c },
        // A query: not a plain file, so not an editor target.
        .{ .fmt = "file://{s}/c.md?revision=2", .path = null },
        .{ .fmt = "file://{s}/c.md?x#L3", .path = null },
        .{ .fmt = "FILE://{s}/c.md", .path = c },
        .{ .fmt = "file://otherhost.example{s}/c.md", .path = null },
        .{ .fmt = "file://{s}/missing.md", .path = null },
        .{ .fmt = "https://example.com{s}/c.md", .path = null },
        .{ .fmt = "vscode://file{s}/c.md", .path = null },
    };
    for (cases) |cs| {
        const uri = try std.mem.replaceOwned(u8, alloc, cs.fmt, "{s}", dir_enc);
        defer alloc.free(uri);
        const result = try fromFileUri(testing.io, alloc, uri);
        (if (cs.path) |p|
            expectTarget(p, cs.line, cs.column, result)
        else blk: {
            if (result) |r| r.deinit(alloc);
            break :blk testing.expect(result == null);
        }) catch |err| {
            std.debug.print("case {s}\n", .{uri});
            return err;
        };
    }
    try testing.expect(try fromFileUri(testing.io, alloc, "not a uri") == null);
}

test "isSchemeUrl" {
    const schemes: []const []const u8 = &.{ "https://", "http://", "mailto:", "file:" };
    try testing.expect(isSchemeUrl("https://x.org:443", schemes));
    try testing.expect(isSchemeUrl("HTTP://x", schemes));
    try testing.expect(isSchemeUrl("mailto:a@b", schemes));
    try testing.expect(isSchemeUrl("file:///a.md:3", schemes));
    try testing.expect(!isSchemeUrl("notes:12", schemes));
    try testing.expect(!isSchemeUrl("src/a.md:3", schemes));
    try testing.expect(!isSchemeUrl("C:x", schemes));
    try testing.expect(!isSchemeUrl("http:/x", schemes));
    try testing.expect(!isSchemeUrl("", schemes));
}

fn expectArgv(expected: []const []const u8, actual: []const []const u8) !void {
    testing.expectEqual(expected.len, actual.len) catch |err| {
        std.debug.print("expected:", .{});
        for (expected) |e| std.debug.print(" [{s}]", .{e});
        std.debug.print("\nactual:  ", .{});
        for (actual) |a| std.debug.print(" [{s}]", .{a});
        std.debug.print("\n", .{});
        return err;
    };
    for (expected, actual) |e, a| try testing.expectEqualStrings(e, a);
}

test "splitCommand" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    try expectArgv(&.{"subl"}, try splitCommand(testing.io, alloc, "subl"));
    try expectArgv(&.{ "code", "-n" }, try splitCommand(testing.io, alloc, "  code   -n "));
    try expectArgv(
        &.{ "/Applications/Sublime Text.app/subl", "-n" },
        try splitCommand(testing.io, alloc, "\"/Applications/Sublime Text.app/subl\" -n"),
    );
    try expectArgv(
        &.{"/Applications/Sublime Text.app/subl"},
        try splitCommand(testing.io, alloc, "'/Applications/Sublime Text.app/subl'"),
    );

    // Ghostty's config reader strips the outer quotes from
    // `"/a b/ed" "--new-window"`: they are put back.
    try expectArgv(
        &.{ "/a b/ed", "--new-window" },
        try splitCommand(testing.io, alloc, "/a b/ed\" \"--new-window"),
    );
    try expectArgv(
        &.{ "/a b/ed", "-n", "x y" },
        try splitCommand(testing.io, alloc, "/a b/ed\" \"-n\" \"x y"),
    );
    // Quotes that do not close a word are left alone.
    try expectArgv(&.{ "code", "--opt=a b" }, try splitCommand(testing.io, alloc, "code --opt=\"a b\""));
    try expectArgv(&.{ "subl", "-n", "x" }, try splitCommand(testing.io, alloc, "subl -n \"x\""));
    try expectArgv(&.{ "/a b/ed", "-n" }, try splitCommand(testing.io, alloc, "\"/a b/ed\" -n"));
}

test "tokenize: quote contexts" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // A `'` inside double quotes does not end the group, and the reverse.
    try expectArgv(&.{ "/John's Tools/ed", "-n" }, try tokenize(alloc, "\"/John's Tools/ed\" -n"));
    try expectArgv(&.{"say \"hi\""}, try tokenize(alloc, "'say \"hi\"'"));
    // Backslash escapes: any character outside quotes, `"` and `\` inside
    // double quotes, none inside single quotes.
    try expectArgv(&.{"a b"}, try tokenize(alloc, "a\\ b"));
    try expectArgv(&.{"a\"b"}, try tokenize(alloc, "\"a\\\"b\""));
    try expectArgv(&.{ "a\\b", "c\\d" }, try tokenize(alloc, "\"a\\\\b\" \"c\\d\""));
    try expectArgv(&.{"a\\b"}, try tokenize(alloc, "'a\\b'"));
    try expectArgv(&.{"a\\"}, try tokenize(alloc, "a\\"));
    // Adjacent parts make one word; empty quotes make an empty word.
    try expectArgv(&.{ "-gx y", "" }, try tokenize(alloc, "-g\"x y\" ''"));
    try expectArgv(&.{ "a", "b" }, try tokenize(alloc, " \ta\t b\n"));
    try expectArgv(&[_][]const u8{}, try tokenize(alloc, "  \t "));
}

test "tokenize: unmatched quote" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const io = testing.io;

    try testing.expectError(error.UnmatchedQuote, tokenize(alloc, "\"a b"));
    try testing.expectError(error.UnmatchedQuote, tokenize(alloc, "'a"));
    try testing.expectError(error.UnmatchedQuote, tokenize(alloc, "\"a\\\""));
    try testing.expectError(error.UnmatchedQuote, splitCommand(io, alloc, "ed 'x"));
    try testing.expectError(error.UnmatchedQuote, editorFromValues(io, alloc, "subl 'x", "vim"));
    try testing.expectError(error.UnmatchedQuote, editorArgv(alloc, &.{"ed"}, "'{path}", .{ .abs_path = "/a" }));
}

test "splitCommand: split first" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const io = testing.io;
    var td: TestDir = try .init();
    defer td.deinit();
    const exe: std.Io.Dir.CreateFileOptions = .{ .permissions = .executable_file };

    // Both `ed` and `ed -n` are programs: the split wins.
    try td.tmp.dir.writeFile(io, .{ .sub_path = "ed", .data = "", .flags = exe });
    try td.tmp.dir.writeFile(io, .{ .sub_path = "ed -n", .data = "", .flags = exe });
    try expectArgv(
        &.{ try td.abs(alloc, "ed"), "-n" },
        try splitCommand(io, alloc, try td.abs(alloc, "ed -n")),
    );

    // Only the whole string is a program: an unquoted path with spaces.
    try td.tmp.dir.writeFile(io, .{ .sub_path = "my editor", .data = "", .flags = exe });
    const mine = try td.abs(alloc, "my editor");
    try expectArgv(&.{mine}, try splitCommand(io, alloc, mine));
    try expectArgv(&.{mine}, try splitCommand(io, alloc, try std.fmt.allocPrint(alloc, "  {s} ", .{mine})));

    // ...even if it does not split.
    try td.tmp.dir.writeFile(io, .{ .sub_path = "John's ed", .data = "", .flags = exe });
    const johns = try td.abs(alloc, "John's ed");
    try expectArgv(&.{johns}, try splitCommand(io, alloc, johns));

    // A whole path that is not executable, or is a folder, still splits.
    try td.write("plain file", "");
    try expectArgv(
        &.{ try td.abs(alloc, "plain"), "file" },
        try splitCommand(io, alloc, try td.abs(alloc, "plain file")),
    );
    try td.tmp.dir.createDir(io, "a dir", .default_dir);
    try expectArgv(
        &.{ try td.abs(alloc, "a"), "dir" },
        try splitCommand(io, alloc, try td.abs(alloc, "a dir")),
    );
}

test "editorArgv" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const t: Target = .{ .abs_path = "/p/a b.md", .line = 12, .column = 5 };
    const t0: Target = .{ .abs_path = "/p/a.md" };

    // Presets
    try expectArgv(&.{ "subl", "/p/a b.md:12:5" }, try editorArgv(alloc, &.{"subl"}, null, t));
    try expectArgv(&.{ "subl", "/p/a.md:1:1" }, try editorArgv(alloc, &.{"subl"}, null, t0));
    try expectArgv(
        &.{ "/Applications/Sublime Text.app/Contents/SharedSupport/bin/subl", "/p/a.md:1:1" },
        try editorArgv(alloc, &.{"/Applications/Sublime Text.app/Contents/SharedSupport/bin/subl"}, null, t0),
    );
    try expectArgv(&.{ "/usr/local/bin/zed", "/p/a b.md:12:5" }, try editorArgv(alloc, &.{"/usr/local/bin/zed"}, null, t));
    try expectArgv(&.{ "code", "-n", "-g", "/p/a b.md:12:5" }, try editorArgv(alloc, &.{ "code", "-n" }, null, t));
    try expectArgv(&.{ "cursor", "-g", "/p/a b.md:12:5" }, try editorArgv(alloc, &.{"cursor"}, null, t));
    try expectArgv(&.{ "codium", "-g", "/p/a b.md:12:5" }, try editorArgv(alloc, &.{"codium"}, null, t));
    try expectArgv(&.{ "emacsclient", "-n", "+12:5", "/p/a b.md" }, try editorArgv(alloc, &.{ "emacsclient", "-n" }, null, t));
    try expectArgv(&.{ "emacs", "+12:5", "/p/a b.md" }, try editorArgv(alloc, &.{"emacs"}, null, t));
    try expectArgv(&.{ "mate", "-l", "12:5", "/p/a b.md" }, try editorArgv(alloc, &.{"mate"}, null, t));
    try expectArgv(&.{ "bbedit", "+12", "/p/a b.md" }, try editorArgv(alloc, &.{"bbedit"}, null, t));
    try expectArgv(&.{ "unknown-ed", "/p/a b.md" }, try editorArgv(alloc, &.{"unknown-ed"}, null, t));

    // An explicit template wins over a preset.
    try expectArgv(
        &.{ "subl", "--line", "12", "--file=/p/a b.md", "c5" },
        try editorArgv(alloc, &.{"subl"}, "--line {line} \"--file={path}\" c{column}", t),
    );
    try expectArgv(
        &.{ "nvim", "+1", "/p/a.md" },
        try editorArgv(alloc, &.{"nvim"}, "+{line} {path}", t0),
    );

    // A template whose outer quotes the config reader stripped.
    try expectArgv(
        &.{ "code", "-g", "/p/a b.md:12:5" },
        try editorArgv(alloc, &.{"code"}, "-g\" \"{path}:{line}:{column}", t),
    );
}

test "editorFromValues" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const io = testing.io;

    try expectArgv(&.{"subl"}, (try editorFromValues(io, alloc, "subl", "vim")).?);
    try expectArgv(&.{"vim"}, (try editorFromValues(io, alloc, "", "vim")).?);
    try expectArgv(&.{"vim"}, (try editorFromValues(io, alloc, "   ", "vim")).?);
    try expectArgv(&.{"vim"}, (try editorFromValues(io, alloc, null, "vim")).?);
    try expectArgv(&.{ "code", "-w", "-n" }, (try editorFromValues(io, alloc, "code -w -n", null)).?);
    try testing.expect(try editorFromValues(io, alloc, null, null) == null);
    try testing.expect(try editorFromValues(io, alloc, "", "") == null);
}

test "editorFromEnv" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // On Windows the environment block cannot be made up.
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    const Case = struct { visual: ?[]const u8, editor: ?[]const u8, expected: ?[]const []const u8 };
    const cases = [_]Case{
        .{ .visual = "subl -w", .editor = "vim", .expected = &.{ "subl", "-w" } },
        .{ .visual = null, .editor = "vim", .expected = &.{"vim"} },
        .{ .visual = "", .editor = "vim", .expected = &.{"vim"} },
        .{ .visual = null, .editor = null, .expected = null },
    };
    for (cases) |c| {
        var map: std.process.Environ.Map = .init(alloc);
        try map.put("HOME", "/home/x");
        if (c.visual) |v| try map.put("VISUAL", v);
        if (c.editor) |v| try map.put("EDITOR", v);
        const environ: std.process.Environ = .{ .block = try map.createPosixBlock(alloc, .{}) };
        const result = try editorFromEnv(testing.io, alloc, environ);
        if (c.expected) |e| {
            try expectArgv(e, result orelse return error.TestExpectedEditor);
        } else try testing.expect(result == null);
    }
}
