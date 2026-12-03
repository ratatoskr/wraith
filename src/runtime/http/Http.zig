//! An optional JSON API on 127.0.0.1, for tools and a small page, with code run in script sessions.
//! One request a connection, each on a thread of its own. No auth yet.

const Http = @This();

const std = @import("std");
const net = std.Io.net;

const core = @import("wraith_core");
const sync = @import("tuft_sys").sync;
const build_info = @import("build_info");

const Sessions = @import("../sessions/Sessions.zig");
const PluginLoader = @import("../PluginLoader.zig");
const GameInfo = @import("../GameInfo.zig");

const log = core.log.scoped(.wraith_runtime);

const index_html = @embedFile("index.html");

/// Most a request's body can be.
const max_body = 1024 * 1024;
/// Most connections at once; more are turned away.
const max_connections = 32;
/// Its sessions' ids, so they don't clash with the workbench's.
const first_session: u32 = 0x4854_0001;

pub var global: Http = .{};

lock: sync.Mutex = .{},
gpa: ?std.mem.Allocator = null,
io: ?std.Io = null,
sessions: ?*Sessions = null,
loader: ?*PluginLoader = null,
enabled: bool = false,
/// 0 picks a free one.
want_port: u16 = 0,
live: ?*Live = null,
/// Session names to their ids. Under `lock`.
names: std.StringHashMapUnmanaged(u32) = .empty,
next_session: u32 = first_session,

/// Once what it needs is up. Starts it if it's turned on.
pub fn setup(self: *Http, gpa: std.mem.Allocator, io: std.Io, sessions: ?*Sessions, loader: ?*PluginLoader) void {
    self.lock.lock();
    defer self.lock.unlock();
    self.gpa = gpa;
    self.io = io;
    self.sessions = sessions;
    self.loader = loader;
    self.apply();
}

/// Stops it and lets go of what it was given, before those go.
pub fn shutdown(self: *Http) void {
    self.lock.lock();
    defer self.lock.unlock();
    self.stopLive();
    if (self.gpa) |gpa| {
        var it = self.names.keyIterator();
        while (it.next()) |k| gpa.free(k.*);
        self.names.deinit(gpa);
    }
    self.names = .empty;
    self.next_session = first_session;
    self.gpa = null;
    self.io = null;
    self.sessions = null;
    self.loader = null;
}

pub fn setEnabled(self: *Http, on: bool) void {
    self.lock.lock();
    defer self.lock.unlock();
    self.enabled = on;
    self.apply();
}

pub fn setPort(self: *Http, port: u16) void {
    self.lock.lock();
    defer self.lock.unlock();
    if (port == self.want_port) return;
    self.want_port = port;
    self.stopLive();
    self.apply();
}

/// What it's listening on, or null while it's off.
pub fn listening(self: *Http) ?u16 {
    self.lock.lock();
    defer self.lock.unlock();
    return if (self.live) |l| l.port else null;
}

/// Under `lock`. Starts or stops it to match what's wanted.
fn apply(self: *Http) void {
    if (!self.enabled or self.gpa == null) return self.stopLive();
    if (self.live != null) return;
    self.live = Live.start(self, self.gpa.?, self.io.?, self.want_port) catch |err| {
        log.warn("Couldn't start the HTTP API on port {d}: {t}", .{ self.want_port, err });
        return;
    };
    log.info("HTTP API on http://127.0.0.1:{d}", .{self.live.?.port});
}

fn stopLive(self: *Http) void {
    const live = self.live orelse return;
    self.live = null;
    live.stop();
}

/// The session id for a name, made the first time it's asked for.
fn sessionFor(self: *Http, name: []const u8) !u32 {
    self.lock.lock();
    defer self.lock.unlock();
    const gpa = self.gpa orelse return error.Stopped;
    if (self.names.get(name)) |id| return id;
    const key = try gpa.dupe(u8, name);
    errdefer gpa.free(key);
    try self.names.put(gpa, key, self.next_session);
    self.next_session += 1;
    return self.next_session - 1;
}

/// A listening socket and the connections it's taken.
const Live = struct {
    http: *Http,
    gpa: std.mem.Allocator,
    io: std.Io,
    listener: net.Server,
    port: u16,
    stopping: std.atomic.Value(bool) = .init(false),
    thread: std.Thread = undefined,
    /// Connections still going, so stopping can cut them off. Under `lock`.
    lock: sync.Mutex = .{},
    open: std.ArrayList(*Connection) = .empty,

    fn start(http: *Http, gpa: std.mem.Allocator, io: std.Io, want: u16) !*Live {
        const at = try net.IpAddress.parseIp4("127.0.0.1", want);
        const self = try gpa.create(Live);
        errdefer gpa.destroy(self);
        self.* = .{ .http = http, .gpa = gpa, .io = io, .listener = try at.listen(io, .{}), .port = 0 };
        errdefer self.listener.deinit(io);
        self.port = self.listener.socket.address.getPort();
        self.thread = try std.Thread.spawn(.{}, acceptAll, .{self});
        return self;
    }

    /// Waits for every connection to end.
    fn stop(self: *Live) void {
        self.stopping.store(true, .release);
        // Wakes its accept
        const at = net.IpAddress.parseIp4("127.0.0.1", self.port) catch unreachable;
        if (at.connect(self.io, .{ .mode = .stream })) |s| s.close(self.io) else |_| {}
        self.thread.join();
        self.listener.deinit(self.io);
        while (true) {
            self.lock.lock();
            const left = self.open.items.len;
            for (self.open.items) |c| c.stream.shutdown(self.io, .both) catch {};
            self.lock.unlock();
            if (left == 0) break;
            self.io.sleep(.fromMilliseconds(5), .awake) catch {};
        }
        self.open.deinit(self.gpa);
        self.gpa.destroy(self);
    }

    fn acceptAll(self: *Live) void {
        while (true) {
            const stream = self.listener.accept(self.io) catch |err| {
                if (self.stopping.load(.acquire)) return;
                log.warn("HTTP API couldn't accept: {t}", .{err});
                self.io.sleep(.fromMilliseconds(100), .awake) catch {};
                continue;
            };
            if (self.stopping.load(.acquire)) return stream.close(self.io);
            self.serve(stream) catch stream.close(self.io);
        }
    }

    fn serve(self: *Live, stream: net.Stream) !void {
        const c = try self.gpa.create(Connection);
        errdefer self.gpa.destroy(c);
        c.* = .{ .live = self, .stream = stream };
        {
            self.lock.lock();
            defer self.lock.unlock();
            if (self.open.items.len >= max_connections) return error.TooMany;
            try self.open.append(self.gpa, c);
        }
        errdefer self.drop(c);
        const thread = try std.Thread.spawn(.{}, Connection.run, .{c});
        thread.detach();
    }

    fn drop(self: *Live, c: *Connection) void {
        self.lock.lock();
        defer self.lock.unlock();
        for (self.open.items, 0..) |o, i| if (o == c) {
            _ = self.open.swapRemove(i);
            break;
        };
    }
};

const Connection = struct {
    live: *Live,
    stream: net.Stream,

    fn run(self: *Connection) void {
        const live = self.live;
        const io = live.io;
        var in_buf: [8192]u8 = undefined;
        var out_buf: [8192]u8 = undefined;
        var in = self.stream.reader(io, &in_buf);
        var out = self.stream.writer(io, &out_buf);
        var server: std.http.Server = .init(&in.interface, &out.interface);
        if (server.receiveHead()) |head| {
            var req = head;
            answer(live, &req) catch |err| log.debug("HTTP API request failed: {t}", .{err});
        } else |_| {}
        self.stream.close(io);
        // Last, as stopping waits for it
        live.drop(self);
        live.gpa.destroy(self);
    }
};

const Request = std.http.Server.Request;

fn answer(live: *Live, req: *Request) !void {
    const target = req.head.target;
    const path = target[0 .. std.mem.indexOfScalar(u8, target, '?') orelse target.len];
    // Turns away pages on other sites that reach it by a name that leads here
    if (!fromHere(live, req)) return respondError(req, .forbidden, "Only 127.0.0.1 or localhost, from this page");

    const method = req.head.method;
    if (std.mem.eql(u8, path, "/")) {
        if (method != .GET) return respondError(req, .method_not_allowed, "Use GET");
        return req.respond(index_html, .{ .keep_alive = false, .extra_headers = &.{.{ .name = "content-type", .value = "text/html; charset=utf-8" }} });
    }
    if (std.mem.eql(u8, path, "/api/info")) {
        if (method != .GET) return respondError(req, .method_not_allowed, "Use GET");
        return info(live, req);
    }
    if (std.mem.eql(u8, path, "/api/run")) {
        if (method != .POST) return respondError(req, .method_not_allowed, "Use POST");
        return run(live, req);
    }
    return respondError(req, .not_found, "No such path");
}

/// Its Host is ours, and so is its Origin if it has one. Posts must be JSON, which pages elsewhere can't send unasked.
fn fromHere(live: *Live, req: *Request) bool {
    var host_ok = false;
    var it = req.iterateHeaders();
    while (it.next()) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "host")) host_ok = isUs(live.port, h.value, "");
        if (std.ascii.eqlIgnoreCase(h.name, "origin") and !isUs(live.port, h.value, "http://")) return false;
    }
    if (req.head.method == .POST) {
        const ct = req.head.content_type orelse return false;
        if (!std.ascii.startsWithIgnoreCase(ct, "application/json")) return false;
    }
    return host_ok;
}

fn isUs(our_port: u16, value: []const u8, scheme: []const u8) bool {
    if (!std.ascii.startsWithIgnoreCase(value, scheme)) return false;
    const rest = value[scheme.len..];
    const colon = std.mem.lastIndexOfScalar(u8, rest, ':') orelse return false;
    const name = rest[0..colon];
    if (!std.mem.eql(u8, name, "127.0.0.1") and !std.ascii.eqlIgnoreCase(name, "localhost")) return false;
    const p = std.fmt.parseInt(u16, rest[colon + 1 ..], 10) catch return false;
    return p == our_port;
}

fn info(live: *Live, req: *Request) !void {
    const Plugin = struct { name: []const u8, title: []const u8, version: []const u8, state: []const u8 };
    var plugins: std.ArrayList(PluginLoader.Info) = .empty;
    defer plugins.deinit(live.gpa);
    if (live.http.loader) |l| l.listInto(live.gpa, &plugins);
    const shown = try live.gpa.alloc(Plugin, plugins.items.len);
    defer live.gpa.free(shown);
    for (plugins.items, shown) |*p, *s| s.* = .{ .name = p.name.get(), .title = p.about.title.get(), .version = p.about.version.get(), .state = @tagName(p.state) };

    const game = &GameInfo.global;
    const body = try std.json.Stringify.valueAlloc(live.gpa, .{
        .wraith = build_info.version,
        .game = .{ .id = game.id(), .title = game.title(), .exe = game.name() },
        .pid = std.os.windows.GetCurrentProcessId(),
        .scripts = live.http.sessions != null,
        .plugins = shown,
    }, .{});
    defer live.gpa.free(body);
    return respondJson(req, .ok, body);
}

fn run(live: *Live, req: *Request) !void {
    const gpa = live.gpa;
    var buf: [4096]u8 = undefined;
    const reader = req.readerExpectContinue(&buf) catch return respondError(req, .bad_request, "Couldn't read the body");
    const body = reader.allocRemaining(gpa, .limited(max_body)) catch |err| switch (err) {
        error.StreamTooLong => return respondError(req, .payload_too_large, "The body's over 1 MiB"),
        else => return respondError(req, .bad_request, "Couldn't read the body"),
    };
    defer gpa.free(body);

    const Ask = struct { code: []const u8, session: []const u8 = "default", timeout_ms: u32 = 10_000 };
    const parsed = std.json.parseFromSlice(Ask, gpa, body, .{ .ignore_unknown_fields = true }) catch
        return respondError(req, .bad_request, "Expected JSON like {\"code\": \"1 + 1\"}");
    defer parsed.deinit();
    const ask = parsed.value;

    const sessions = live.http.sessions orelse return respondError(req, .service_unavailable, "Script sessions aren't running");
    const id = try live.http.sessionFor(ask.session);
    var name_buf: [80]u8 = undefined;
    const name = std.fmt.bufPrint(&name_buf, "HTTP: {s}", .{ask.session[0..@min(ask.session.len, 64)]}) catch "HTTP";
    const reply = try sessions.evaluate(id, name, ask.code);
    defer reply.release();

    const io = live.io;
    const until = std.Io.Clock.awake.now(io).addDuration(.fromMilliseconds(ask.timeout_ms));
    while (!reply.done()) {
        if (live.stopping.load(.acquire) or until.compare(.lte, std.Io.Clock.awake.now(io))) {
            reply.abandon();
            return respondError(req, .gateway_timeout, "It didn't finish in time; it's left to finish on its own");
        }
        io.sleep(.fromMilliseconds(2), .awake) catch {};
    }
    return respondJson(req, .ok, reply.json);
}

fn respondJson(req: *Request, status: std.http.Status, body: []const u8) !void {
    return req.respond(body, .{ .keep_alive = false, .status = status, .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }} });
}

fn respondError(req: *Request, status: std.http.Status, why: []const u8) !void {
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    std.json.Stringify.value(.{ .ok = false, .@"error" = why }, .{}, &w) catch {};
    return respondJson(req, status, w.buffered());
}

const tests = struct {
    const testing = std.testing;
    const Rig = @import("../sessions/testing.zig").Rig;

    /// Its body is the caller's to free.
    const Answer = struct { status: u16, body: []u8 };

    /// Sends one request.
    fn ask(io: std.Io, at_port: u16, head: []const u8, body: []const u8) !Answer {
        const at = try net.IpAddress.parseIp4("127.0.0.1", at_port);
        const stream = try at.connect(io, .{ .mode = .stream });
        defer stream.close(io);
        var out_buf: [1024]u8 = undefined;
        var out = stream.writer(io, &out_buf);
        try out.interface.print("{s}\r\nHost: 127.0.0.1:{d}\r\nContent-Length: {d}\r\n\r\n{s}", .{ head, at_port, body.len, body });
        try out.interface.flush();
        var in_buf: [1024]u8 = undefined;
        var in = stream.reader(io, &in_buf);
        const all = try in.interface.allocRemaining(testing.allocator, .limited(1 << 20));
        defer testing.allocator.free(all);
        const status = try std.fmt.parseInt(u16, all[9..12], 10);
        const split = std.mem.indexOf(u8, all, "\r\n\r\n") orelse return error.NoBody;
        return .{ .status = status, .body = try testing.allocator.dupe(u8, all[split + 4 ..]) };
    }

    /// Steps the rig's sessions till the request's answered.
    fn askStepping(rig: *Rig, at_port: u16, head: []const u8, body: []const u8) !Answer {
        const Asked = struct {
            fn go(p: u16, h: []const u8, b: []const u8, out: *anyerror!Answer, done: *std.atomic.Value(bool)) void {
                out.* = ask(testing.io, p, h, b);
                done.store(true, .release);
            }
        };
        var result: anyerror!Answer = error.NotAsked;
        var done: std.atomic.Value(bool) = .init(false);
        const t = try std.Thread.spawn(.{}, Asked.go, .{ at_port, head, body, &result, &done });
        while (!done.load(.acquire)) {
            rig.step();
            testing.io.sleep(.fromMilliseconds(1), .awake) catch {};
        }
        t.join();
        return result;
    }

    test "it runs code in a session and says what it gave" {
        var rig: Rig = undefined;
        try rig.init();
        defer rig.deinit();
        var http: Http = .{};
        http.setup(testing.allocator, testing.io, rig.sessions, null);
        defer http.shutdown();
        try testing.expectEqual(null, http.listening());
        http.setEnabled(true);
        const p = http.listening().?;

        const json = "POST /api/run HTTP/1.1\r\nContent-Type: application/json";
        const sum = try askStepping(&rig, p, json, "{\"code\": \"const hp = 40;\\nreturn hp + 2\"}");
        defer testing.allocator.free(sum.body);
        try testing.expectEqual(200, sum.status);
        try testing.expectEqualStrings("{\"ok\":true,\"value\":42}", sum.body);
        // The same session keeps what it made
        const again = try askStepping(&rig, p, json, "{\"code\": \"hp\"}");
        defer testing.allocator.free(again.body);
        try testing.expectEqualStrings("{\"ok\":true,\"value\":40}", again.body);
        // Too slow
        const slow = try askStepping(&rig, p, json, "{\"code\": \"await new Promise(() => {})\", \"timeout_ms\": 20}");
        defer testing.allocator.free(slow.body);
        try testing.expectEqual(504, slow.status);

        const bad = try ask(testing.io, p, json, "{\"nope\": 1}");
        defer testing.allocator.free(bad.body);
        try testing.expectEqual(400, bad.status);
        // Not JSON, as a page on another site could send it
        const plain = try ask(testing.io, p, "POST /api/run HTTP/1.1\r\nContent-Type: text/plain", "{\"code\": \"1\"}");
        defer testing.allocator.free(plain.body);
        try testing.expectEqual(403, plain.status);
        const elsewhere = try ask(testing.io, p, "GET /api/info HTTP/1.1\r\nOrigin: http://example.com", "");
        defer testing.allocator.free(elsewhere.body);
        try testing.expectEqual(403, elsewhere.status);

        const page = try ask(testing.io, p, "GET / HTTP/1.1", "");
        defer testing.allocator.free(page.body);
        try testing.expect(std.mem.startsWith(u8, page.body, "<!DOCTYPE html>"));
        const about = try ask(testing.io, p, "GET /api/info HTTP/1.1", "");
        defer testing.allocator.free(about.body);
        try testing.expect(std.mem.indexOf(u8, about.body, "\"scripts\":true") != null);
        const missing = try ask(testing.io, p, "GET /nowhere HTTP/1.1", "");
        defer testing.allocator.free(missing.body);
        try testing.expectEqual(404, missing.status);

        http.setEnabled(false);
        try testing.expectEqual(null, http.listening());
    }
};

test {
    _ = tests;
}
