//! Top-level `await` for JS typed into a session, by wrapping it in an async function.
//! Top-level declarations go on `globalThis` so they outlast it.

const std = @import("std");

pub const Form = enum { expression, statements };

/// `await` as a word of its own, not in `awaited` or `my_await`.
pub fn awaits(code: []const u8) bool {
    var at: usize = 0;
    while (std.mem.indexOfPos(u8, code, at, "await")) |i| : (at = i + 1) {
        const before = i == 0 or !isWordChar(code[i - 1]);
        const after = i + 5 >= code.len or !isWordChar(code[i + 5]);
        if (before and after) return true;
    }
    return false;
}

fn isWordChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '$';
}

const show =
    \\(v) => { if (v !== undefined) log.info(typeof v === "string" ? v : (JSON.stringify(v) ?? String(v))); }
;
// QuickJS's stack hasn't the message in it
const fail =
    \\(e) => log.err(String(e) + (e && e.stack ? "\n" + e.stack : ""))
;

/// The caller frees it.
pub fn wrap(gpa: std.mem.Allocator, code: []const u8, form: Form) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    const w = &out.writer;
    switch (form) {
        .expression => {
            const expr = std.mem.trimEnd(u8, code, " \t\r\n;");
            try w.print("(async () => (\n{s}\n))().then({s}, {s})", .{ expr, show, fail });
        },
        .statements => {
            try w.writeAll("(async () => {\n");
            try writeHoisted(w, code);
            try w.print("}})().then(() => {{}}, {s})", .{fail});
        },
    }
    return out.toOwnedSlice();
}

/// Each line, with a top-level declaration put on `globalThis` so it outlasts the function.
fn writeHoisted(w: *std.Io.Writer, code: []const u8) !void {
    var lines = std.mem.splitScalar(u8, code, '\n');
    while (lines.next()) |line| {
        try w.writeAll(hoisted(line));
        if (hoisted(line).ptr != line.ptr) try w.writeAll(line[declarationEnd(line)..]);
        try w.writeByte('\n');
    }
}

/// Keeps what it settles to as JSON in `globalThis.__wraith_http` under its key: `{"ok":true,"value":...}`
/// or `{"ok":false,"error":"..."}`. 64-bit numbers too big for JS numbers go as strings.
const keep_json =
    \\(() => {
    \\const h = globalThis.__wraith_http ??= { done: new Map(), take(k) { const v = this.done.get(k); this.done.delete(k); return v; } };
    \\const plain = (_, v) => typeof v === "bigint" ? (v >= -9007199254740991n && v <= 9007199254740991n ? Number(v) : v.toString()) : v;
    \\const put = (k, r) => { let s; try { s = JSON.stringify(r, plain); } catch (e) { s = JSON.stringify({ ok: false, error: "What it gave can't be JSON: " + String(e) }); } h.done.set(k, s); };
    \\const k =
;
const keep_json_run = ";\n(async () => ";
const keep_json_end =
    \\)().then((v) => put(k, { ok: true, value: v === undefined ? null : v }), (e) => put(k, { ok: false, error: String(e), stack: e && e.stack ? String(e.stack) : "" }));
    \\})()
;

/// For `evaluate`: an expression gives its value, statements what they `return`. The caller frees it.
pub fn wrapForJson(gpa: std.mem.Allocator, code: []const u8, form: Form, key: u64) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    const w = &out.writer;
    try w.print("{s}{d}{s}", .{ keep_json, key, keep_json_run });
    switch (form) {
        .expression => try w.print("(\n{s}\n)", .{std.mem.trimEnd(u8, code, " \t\r\n;")}),
        .statements => {
            try w.writeAll("{\n");
            try writeHoisted(w, code);
            try w.writeAll("}");
        },
    }
    try w.writeAll(keep_json_end);
    return out.toOwnedSlice();
}

const keywords = [_][]const u8{ "let ", "const ", "var " };

/// `globalThis.` for a declaration at the start of a line, else the line itself.
fn hoisted(line: []const u8) []const u8 {
    return if (declarationEnd(line) > 0) "globalThis." else line;
}

/// Past its keyword, for a simple `let name = ...` at the start of a line. 0 if it isn't one.
fn declarationEnd(line: []const u8) usize {
    for (keywords) |k| {
        if (!std.mem.startsWith(u8, line, k)) continue;
        const rest = line[k.len..];
        var i: usize = 0;
        while (i < rest.len and isWordChar(rest[i])) i += 1;
        if (i == 0) return 0;
        const after = std.mem.trimStart(u8, rest[i..], " ");
        if (after.len == 0 or after[0] != '=' or (after.len > 1 and after[1] == '=')) return 0;
        return k.len;
    }
    return 0;
}

const testing = std.testing;

test "only code that awaits" {
    try testing.expect(awaits("await threads.nextDraw()"));
    try testing.expect(awaits("const x = (await f());"));
    try testing.expect(!awaits("awaited + my_await"));
    try testing.expect(!awaits("1 + 1"));
}

test "an expression, then statements with their names kept" {
    const expr = try wrap(testing.allocator, "await f();", .expression);
    defer testing.allocator.free(expr);
    try testing.expect(std.mem.startsWith(u8, expr, "(async () => (\nawait f()\n))().then("));

    const stmts = try wrap(testing.allocator, "const hp = await read();\n  let inner = 1;\nlog.info(hp)", .statements);
    defer testing.allocator.free(stmts);
    try testing.expect(std.mem.indexOf(u8, stmts, "\nglobalThis.hp = await read();\n") != null);
    // Only at the top, not inside a block
    try testing.expect(std.mem.indexOf(u8, stmts, "\n  let inner = 1;\n") != null);
}
