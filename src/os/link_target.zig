//! Helpers to turn a clicked link (a `path[:line[:column]]` match or a
//! local `file://` OSC 8 URI) into a file target, and to open text files
//! in an editor at a position.
//!
//! Local patch (not upstream): see `link-editor` in Config.zig.
const std = @import("std");
const Allocator = std.mem.Allocator;
const hostname = @import("hostname.zig");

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
/// component is searched, for the first `:` followed by a digit. Any text
/// after the line and column (such as Ruby's `:in`) is ignored.
pub fn splitPosition(text: []const u8) Position {
    const last_start = if (std.mem.lastIndexOfScalar(u8, text, '/')) |i| i + 1 else 0;
    var i: usize = last_start;
    const colon = while (std.mem.indexOfScalarPos(u8, text, i, ':')) |c| {
        if (c + 1 < text.len and std.ascii.isDigit(text[c + 1])) break c;
        i = c + 1;
    } else return .{ .path = text };
    if (colon == 0) return .{ .path = text };

    const line_str = digits(text[colon + 1 ..]);
    const line = std.fmt.parseInt(u32, line_str, 10) catch return .{ .path = text };
    var result: Position = .{ .path = text[0..colon], .line = line };

    const rest = text[colon + 1 + line_str.len ..];
    if (rest.len >= 2 and rest[0] == ':' and std.ascii.isDigit(rest[1])) {
        result.column = std.fmt.parseInt(u32, digits(rest[1..]), 10) catch null;
    }
    return result;
}

/// The leading run of ASCII digits in s.
fn digits(s: []const u8) []const u8 {
    var n: usize = 0;
    while (n < s.len and std.ascii.isDigit(s[n])) n += 1;
    return s[0..n];
}

fn exists(io: std.Io, abs_path: []const u8) bool {
    _ = std.Io.Dir.cwd().statFile(io, abs_path, .{}) catch return false;
    return true;
}

/// Make path absolute (joined with pwd if relative) and check it exists.
/// Returns an owned path or null.
fn existingAbs(io: std.Io, alloc: Allocator, pwd: ?[]const u8, path: []const u8) Allocator.Error!?[]u8 {
    if (path.len == 0) return null;
    const abs = if (std.fs.path.isAbsolute(path))
        try std.fs.path.resolve(alloc, &.{path})
    else
        try std.fs.path.resolve(alloc, &.{ pwd orelse return null, path });
    if (exists(io, abs)) return abs;
    alloc.free(abs);
    return null;
}

/// Resolve link text to an existing file or directory. The full text is
/// tried first (so a file with a `:` in its name wins), then the text with
/// a `:line[:column]` suffix removed. Relative text is joined with `pwd`.
/// Returns null if nothing exists.
pub fn resolve(
    io: std.Io,
    alloc: Allocator,
    pwd: ?[]const u8,
    text: []const u8,
) Allocator.Error!?Target {
    if (try existingAbs(io, alloc, pwd, text)) |abs| return .{ .abs_path = abs };

    const pos = splitPosition(text);
    if (pos.line == null) return null;
    const abs = try existingAbs(io, alloc, pwd, pos.path) orelse return null;
    return .{ .abs_path = abs, .line = pos.line, .column = pos.column };
}

/// Resolve a `file:` URI with an empty, `localhost` or local hostname to
/// an existing file or directory. The position comes from a `#L12`,
/// `#L12C5` or `#12` fragment, or from a trailing `:12[:5]` on the path.
/// Returns null for any other URI or if nothing exists.
pub fn fromFileUri(io: std.Io, alloc: Allocator, uri_text: []const u8) Allocator.Error!?Target {
    const uri = std.Uri.parse(uri_text) catch return null;
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "file")) return null;
    if (uri.user != null or uri.password != null or uri.port != null) return null;

    if (uri.host) |host_component| {
        var host_buf: [256]u8 = undefined;
        const host = host_component.toRaw(&host_buf) catch return null;
        if (host.len > 0 and !(hostname.isLocal(host) catch false)) return null;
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

    var target = try resolve(io, alloc, null, path) orelse return null;
    if (frag.line != null) {
        target.line = frag.line;
        target.column = frag.column;
    }
    return target;
}

/// Parse a `L12`, `L12C5` or `12` fragment. Only line and column are set.
fn parseFragment(f: []const u8) Position {
    var s = f;
    if (s.len > 0 and (s[0] == 'L' or s[0] == 'l')) s = s[1..];
    const line_str = digits(s);
    if (line_str.len == 0) return .{ .path = "" };
    const line = std.fmt.parseInt(u32, line_str, 10) catch return .{ .path = "" };
    s = s[line_str.len..];
    var column: ?u32 = null;
    if (s.len > 0 and (s[0] == 'C' or s[0] == 'c' or s[0] == ':')) {
        column = std.fmt.parseInt(u32, digits(s[1..]), 10) catch null;
    }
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
pub fn isTextFile(io: std.Io, path: []const u8) bool {
    if (hasNonTextExtension(path)) return false;

    const file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return false;
    defer file.close(io);
    const stat = file.stat(io) catch return false;
    if (stat.kind != .file) return false;

    var buf: [8192]u8 = undefined;
    const n = file.readPositionalAll(io, &buf, 0) catch return false;
    return looksLikeText(buf[0..n], n == buf.len);
}

/// No NUL byte and valid UTF-8. If truncated, a multi-byte character cut
/// off at the end is allowed.
fn looksLikeText(data: []const u8, truncated: bool) bool {
    if (std.mem.indexOfScalar(u8, data, 0) != null) return false;
    if (std.unicode.utf8ValidateSlice(data)) return true;
    if (!truncated) return false;

    // Find the start of the last character, at most 3 bytes back.
    var back: usize = 1;
    while (back <= 4 and back <= data.len) : (back += 1) {
        const b = data[data.len - back];
        if (b & 0xC0 == 0x80) continue; // continuation byte
        const len = std.unicode.utf8ByteSequenceLength(b) catch return false;
        // The last character is complete, so the error is elsewhere.
        if (len <= back) return false;
        return std.unicode.utf8ValidateSlice(data[0 .. data.len - back]);
    }
    return false;
}

const ArgIterator = std.process.Args.IteratorGeneral(.{ .single_quotes = true });

/// Split a command string into argv. Double and single quotes group
/// words. If the whole string names an existing file (for example an
/// unquoted path with spaces), it is used as the only argument.
pub fn splitCommand(io: std.Io, alloc: Allocator, cmd: []const u8) Allocator.Error![]const []const u8 {
    const trimmed = std.mem.trim(u8, cmd, &std.ascii.whitespace);
    if (std.fs.path.isAbsolute(trimmed) and
        std.mem.indexOfAny(u8, trimmed, &std.ascii.whitespace) != null and
        exists(io, trimmed))
    {
        const argv = try alloc.alloc([]const u8, 1);
        argv[0] = try alloc.dupe(u8, trimmed);
        return argv;
    }

    var list: std.ArrayList([]const u8) = .empty;
    errdefer list.deinit(alloc);
    var it = try ArgIterator.init(alloc, trimmed);
    defer it.deinit();
    while (it.next()) |arg| try list.append(alloc, try alloc.dupe(u8, arg));
    return try list.toOwnedSlice(alloc);
}

/// The editor from `$VISUAL`, then `$EDITOR`, split into argv, or null.
pub fn editorFromEnv(io: std.Io, alloc: Allocator, environ: std.process.Environ) Allocator.Error!?[]const []const u8 {
    for ([_][]const u8{ "VISUAL", "EDITOR" }) |key| {
        const value = environ.getAlloc(alloc, key) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        defer alloc.free(value);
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
/// split like a command and `{path}`, `{line}` and `{column}` are replaced
/// in each argument (line and column default to 1). Without a template, a
/// preset is chosen by the editor's basename.
///
/// All memory is allocated with alloc: an arena is recommended.
pub fn editorArgv(
    alloc: Allocator,
    editor: []const []const u8,
    position_template: ?[]const u8,
    target: Target,
) Allocator.Error![]const []const u8 {
    std.debug.assert(editor.len > 0);
    const template = position_template orelse presetTemplate(editor[0]);

    var line_buf: [16]u8 = undefined;
    var col_buf: [16]u8 = undefined;
    const line = std.fmt.bufPrint(&line_buf, "{d}", .{target.line orelse 1}) catch unreachable;
    const col = std.fmt.bufPrint(&col_buf, "{d}", .{target.column orelse 1}) catch unreachable;

    var list: std.ArrayList([]const u8) = .empty;
    for (editor) |arg| try list.append(alloc, try alloc.dupe(u8, arg));

    var it = try ArgIterator.init(alloc, template);
    defer it.deinit();
    while (it.next()) |arg| {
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
    try expectTarget(a, null, null, try resolve(testing.io, alloc, td.path, "a.md"));
    try expectTarget(a, 1, null, try resolve(testing.io, alloc, td.path, "a.md:1"));
    try expectTarget(a, 12, 5, try resolve(testing.io, alloc, td.path, "a.md:12:5"));
    try expectTarget(a, null, null, try resolve(testing.io, alloc, td.path, "./sub/../a.md"));
    // Absolute, pwd ignored
    try expectTarget(a, null, null, try resolve(testing.io, alloc, null, a));
    {
        const with_line = try std.fmt.allocPrint(alloc, "{s}:3", .{a});
        defer alloc.free(with_line);
        try expectTarget(a, 3, null, try resolve(testing.io, alloc, "/nonexistent", with_line));
    }
    // A real file with a colon in its name wins.
    try expectTarget(b, null, null, try resolve(testing.io, alloc, td.path, "b.py:3"));
    // Directories resolve too.
    try expectTarget(sub, null, null, try resolve(testing.io, alloc, td.path, "sub"));
    // Missing
    try testing.expect(try resolve(testing.io, alloc, td.path, "nope/missing.md:4") == null);
    try testing.expect(try resolve(testing.io, alloc, td.path, "https://ghostty.org") == null);
    // Relative with no pwd
    try testing.expect(try resolve(testing.io, alloc, null, "a.md") == null);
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
        .{ .fmt = "file:{s}/c.md", .path = c },
        .{ .fmt = "file://{s}/a%20b.py", .path = ab },
        .{ .fmt = "file://{s}/a%20b.py#L12", .path = ab, .line = 12 },
        .{ .fmt = "file://{s}/a%20b.py#L12C5", .path = ab, .line = 12, .column = 5 },
        .{ .fmt = "file://{s}/a%20b.py#12", .path = ab, .line = 12 },
        .{ .fmt = "file://{s}/a%20b.py:12:5", .path = ab, .line = 12, .column = 5 },
        .{ .fmt = "file://{s}/c.md#section", .path = c },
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

fn expectArgv(expected: []const []const u8, actual: []const []const u8) !void {
    testing.expectEqual(expected.len, actual.len) catch |err| {
        std.debug.print("expected {any}\nactual   {any}\n", .{ expected, actual });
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

    // An unquoted path with spaces that exists is a single argument.
    var td: TestDir = try .init();
    defer td.deinit();
    try td.write("my editor", "");
    const p = try td.abs(alloc, "my editor");
    try expectArgv(&.{p}, try splitCommand(testing.io, alloc, p));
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
}

test "editorFromEnv" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // The test environment may or may not set an editor: if it does, the
    // result is a non-empty argv.
    if (try editorFromEnv(testing.io, alloc, testing.environ)) |argv| {
        try testing.expect(argv.len > 0);
    }
}
