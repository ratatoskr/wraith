//! The `managed` area: the game's Mono, IL2CPP or CoreCLR, through `Managed`'s attached thread.
//! Lookups settle promises from a job; the rest put results in the caller's scratch, since it waits.

const std = @import("std");
const Jobs = @import("../Jobs.zig");
const core = @import("wraith_core");

const api = @import("wraith_api");
const mem = @import("tuft_mem");

const ManagedRuntime = @import("../Managed.zig");
const Owner = @import("tuft_event").Owner;
const RwLock = @import("tuft_sys").sync.RwLock;
const OnGone = @import("Owned.zig").OnGone;
const scratch = @import("scratch.zig");
const values = @import("managed_values.zig");
const wraith = @import("wraith.zig");
const threads = @import("threads.zig");
const Loaded = @import("../PluginLoader.zig").Loaded;

const sal = api.salamander;
const W = api.wraith;
const Runtime = ManagedRuntime.Runtime;
const Class = ManagedRuntime.Class;
const Image = ManagedRuntime.Image;
const Object = ManagedRuntime.Object;
const E = W.ManagedError;
const Allocator = std.mem.Allocator;

pub const Managed = W.Managed;

fn global() *ManagedRuntime {
    return &ManagedRuntime.global;
}

/// Handles from `hold`, and whose they are, so they're released when their plugin goes.
var held_lock: RwLock = .{};
var held: std.AutoHashMapUnmanaged(u32, *Owner) = .empty;
var held_cleanup: OnGone(.closing, heldGone) = .{};

fn heldGone(owner: *Owner) void {
    held_lock.lock();
    defer held_lock.unlock();
    const g = global();
    var it = held.iterator();
    while (it.next()) |kv| if (kv.value_ptr.* == owner) {
        if (g.running()) g.call(Runtime.freeHandle, .{kv.key_ptr.*}) catch {};
        held.removeByPtr(kv.key_ptr);
    };
}

/// Runs `func` where the runtime can take it, which fails the same way as it not running.
fn run(comptime func: anytype, args: anytype) @typeInfo(@TypeOf(func)).@"fn".return_type.? {
    return global().call(func, args) catch error.NotRunning;
}

pub const Impl = struct {
    pub fn runtimeKind(_: *Loaded) W.Managed.Kind {
        const k = global().kind() orelse return .none;
        return switch (k) {
            .mono => .mono,
            .il2cpp => .il2cpp,
            .coreclr => .coreclr,
        };
    }

    pub fn running(loaded: *Loaded) RunningPromise {
        const pair = RunningPromise.make() catch return .{};
        if (global().running()) {
            pair.resolver.settle({});
            return pair.promise;
        }
        const t = wraith.tablesOf(loaded) orelse {
            pair.resolver.drop();
            return pair.promise;
        };
        const job = gpa.create(RunningWait) catch {
            pair.resolver.fail(error.Failed);
            return pair.promise;
        };
        job.* = .{ .owner = t.owner, .resolver = .of(pair.resolver, loaded) };
        Jobs.global.run(.{ .name = "wait for C#", .group = loaded.name }, RunningWait.run, .{job}) catch {
            gpa.destroy(job);
            pair.resolver.fail(error.Failed);
            return pair.promise;
        };
        return pair.promise;
    }

    pub fn images(loaded: *Loaded) sal.Plain(Managed, "images") {
        return later("images", loaded, listImages, .{});
    }

    pub fn classes(loaded: *Loaded, image: []const u8) sal.Plain(Managed, "classes") {
        return later("classes", loaded, listClasses, .{image});
    }

    pub fn find(loaded: *Loaded, class_name: []const u8) sal.Plain(Managed, "find") {
        return later("find", loaded, classInfo, .{class_name});
    }

    pub fn fields(loaded: *Loaded, class_name: []const u8) sal.Plain(Managed, "fields") {
        return later("fields", loaded, listFields, .{class_name});
    }

    pub fn methods(loaded: *Loaded, class_name: []const u8) sal.Plain(Managed, "methods") {
        return later("methods", loaded, listMethods, .{class_name});
    }

    pub fn fieldOffset(loaded: *Loaded, class_name: []const u8, field: []const u8) sal.Plain(Managed, "fieldOffset") {
        return later("fieldOffset", loaded, offsetOf, .{ class_name, field });
    }

    pub fn staticAddress(loaded: *Loaded, class_name: []const u8, field: []const u8) sal.Plain(Managed, "staticAddress") {
        return later("staticAddress", loaded, staticOf, .{ class_name, field });
    }

    pub fn findMethod(loaded: *Loaded, class_name: []const u8, name: []const u8, params: i32) sal.Plain(Managed, "findMethod") {
        return later("findMethod", loaded, codeOf, .{ class_name, name, params });
    }

    pub fn icall(loaded: *Loaded, class_name: []const u8, method_name: []const u8) sal.Plain(Managed, "icall") {
        return later("icall", loaded, icallOf, .{ class_name, method_name });
    }

    pub fn typeObject(loaded: *Loaded, class_name: []const u8) sal.Plain(Managed, "typeObject") {
        return later("typeObject", loaded, typeObjectOf, .{class_name});
    }

    pub fn typeHandle(loaded: *Loaded, class_name: []const u8) sal.Plain(Managed, "typeHandle") {
        return later("typeHandle", loaded, typeHandleOf, .{class_name});
    }

    pub fn callNative(loaded: *Loaded, function: usize) sal.Plain(Managed, "callNative") {
        return later("callNative", loaded, callOn, .{function});
    }

    pub fn invoke(_: *Loaded, class_name: []const u8, method_name: []const u8, target: usize, args: []const W.Managed.Value) sal.Plain(Managed, "invoke") {
        return switch (try run(invokeOn, .{ scratch.begin(), class_name, method_name, target, args })) {
            .value => |v| v,
            .threw => |why| sal.host().explain(error.Threw, "{s}", .{why}),
        };
    }

    pub fn hold(loaded: *Loaded, object: usize) sal.Plain(Managed, "hold") {
        if (object == 0) return error.NotFound;
        const g = global();
        if (!g.running()) return error.NotRunning;
        const lease = held_cleanup.lease(&loaded.owner) orelse return error.Failed;
        defer lease.end();
        // Pinned under CoreCLR, so `heldAt` stays put. Mono's and IL2CPP's don't move, and pinning there is
        // slow enough to stall a frame of holds
        const pinned = g.rt == .coreclr;
        return keep(loaded, g.call(Runtime.newHandle, .{ @as(*ManagedRuntime.Object, @ptrFromInt(object)), pinned }) catch 0);
    }

    pub fn holdGameHandle(loaded: *Loaded, gc: usize) sal.Plain(Managed, "holdGameHandle") {
        if (gc == 0) return error.NotFound;
        const g = global();
        if (!g.running()) return error.NotRunning;
        const lease = held_cleanup.lease(&loaded.owner) orelse return error.Failed;
        defer lease.end();
        const handle = g.call(Runtime.pinGameHandle, .{gc}) catch 0;
        if (handle == 0) return error.NotFound;
        return keep(loaded, handle);
    }

    fn keep(loaded: *Loaded, handle: u32) sal.Plain(Managed, "hold") {
        const g = global();
        if (handle == 0) return error.Failed;
        held_lock.lock();
        defer held_lock.unlock();
        held.put(gpa, handle, &loaded.owner) catch {
            g.call(Runtime.freeHandle, .{handle}) catch {};
            return error.Failed;
        };
        return handle;
    }

    pub fn release(loaded: *Loaded, handle: u32) void {
        held_lock.lock();
        defer held_lock.unlock();
        const owner = held.get(handle) orelse return;
        // Only its own
        if (owner != &loaded.owner) return;
        _ = held.remove(handle);
        global().call(Runtime.freeHandle, .{handle}) catch {};
    }

    pub fn heldAt(loaded: *Loaded, handle: u32) sal.Plain(Managed, "heldAt") {
        const g = global();
        if (!g.running()) return error.NotRunning;
        held_lock.lock();
        defer held_lock.unlock();
        // Only its own
        const owner = held.get(handle) orelse return error.NotFound;
        if (owner != &loaded.owner) return error.NotFound;
        const at = g.call(Runtime.handleTarget, .{handle}) catch null;
        return @intFromPtr(at orelse return error.NotFound);
    }

    pub fn gameHandleTarget(_: *Loaded, handle: usize) sal.Plain(Managed, "gameHandleTarget") {
        if (handle == 0) return error.NotFound;
        const g = global();
        if (!g.running()) return error.NotRunning;
        const at = g.call(Runtime.gameHandleTarget, .{handle}) catch null;
        return @intFromPtr(at orelse return error.NotFound);
    }

    pub fn freeGameHandle(_: *Loaded, handle: usize) void {
        if (handle == 0) return;
        const g = global();
        if (!g.running()) return;
        g.call(Runtime.freeGameHandle, .{handle}) catch {};
    }

    pub fn typeNameOf(_: *Loaded, type_handle: usize) sal.Plain(Managed, "typeNameOf") {
        return run(typeNameAt, .{ scratch.begin(), type_handle });
    }

    pub fn classOf(_: *Loaded, object: usize) sal.Plain(Managed, "classOf") {
        return run(classNameOf, .{ scratch.begin(), object });
    }

    pub fn readString(_: *Loaded, address: usize) sal.Plain(Managed, "readString") {
        return run(stringAt, .{ scratch.begin(), address });
    }

    pub fn getField(_: *Loaded, object: usize, field: []const u8) sal.Plain(Managed, "getField") {
        return run(fieldOf, .{ scratch.begin(), object, field });
    }

    pub fn setField(_: *Loaded, object: usize, field: []const u8, value: W.Managed.Value) sal.Plain(Managed, "setField") {
        return run(setFieldOn, .{ scratch.begin(), object, field, value });
    }
};
/// An `async` lookup on the attached thread. `func` takes an allocator after the runtime if it gives text.
fn later(comptime name: []const u8, loaded: *Loaded, comptime func: anytype, args: anytype) sal.Plain(Managed, name) {
    const pair = sal.Plain(Managed, name).make() catch return .{};
    if (!global().running()) {
        pair.resolver.fail(error.NotRunning);
        return pair.promise;
    }
    Lookup(name, func, @TypeOf(args)).start(loaded, pair.resolver, args);
    return pair.promise;
}

fn Lookup(comptime name: []const u8, comptime func: anytype, comptime Args: type) type {
    const R = wraith.ResolverOf(sal.Plain(Managed, name));
    const params = @typeInfo(@TypeOf(func)).@"fn".param_types;
    const with_allocator = params.len > 1 and params[1].? == Allocator;
    return struct {
        const Self = @This();

        owner: *sal.Owner,
        resolver: threads.Back(R),
        args: Args,
        arena: std.heap.ArenaAllocator,

        fn start(loaded: *Loaded, resolver: R, args: Args) void {
            const t = wraith.tablesOf(loaded) orelse return resolver.drop();
            const job = gpa.create(Self) catch return resolver.fail(error.Failed);
            job.* = .{ .owner = t.owner, .resolver = .of(resolver, loaded), .args = args, .arena = .init(gpa) };
            inline for (args, 0..) |v, i| if (@TypeOf(v) == []const u8) {
                job.args[i] = job.arena.allocator().dupe(u8, v) catch return job.end(error.Failed);
            };
            Jobs.global.run(.{ .name = "C# lookup", .group = loaded.name }, go, .{job}) catch job.end(error.Failed);
        }

        fn end(job: *Self, err: anyerror) void {
            job.resolver.fail(err);
            job.deinit();
        }

        fn deinit(job: *Self) void {
            job.arena.deinit();
            gpa.destroy(job);
        }

        fn go(job: *Self) void {
            defer job.deinit();
            const got = if (with_allocator) global().call(func, .{job.arena.allocator()} ++ job.args) else global().call(func, job.args);
            if (!job.owner.enter()) return job.resolver.drop();
            defer job.owner.leave();
            const v = (got catch error.NotRunning) catch |err| return job.resolver.fail(err);
            job.resolver.settleCopy(v);
        }
    };
}

// On the attached thread from here down

const RunningPromise = sal.Plain(Managed, "running");

/// Waits off the caller's thread till the runtime's running. Gives up if the plugin goes or it can't be used.
const RunningWait = struct {
    owner: *sal.Owner,
    resolver: threads.Back(wraith.ResolverOf(RunningPromise)),

    fn run(job: *RunningWait) void {
        defer gpa.destroy(job);
        while (true) {
            if (!job.owner.enter()) return job.resolver.drop();
            const state = global().state.load(.acquire);
            switch (state) {
                .running => {
                    defer job.owner.leave();
                    return job.resolver.settle({});
                },
                .failed, .off => {
                    defer job.owner.leave();
                    return job.resolver.fail(error.NotRunning);
                },
                .waiting => job.owner.leave(),
            }
            @import("tuft_sys").thread.sleepMs(50);
        }
    }
};

const gpa = core.heap.main;

fn listImages(rt: *const Runtime, a: Allocator) E![]const []const u8 {
    const list = rt.assemblies(gpa) catch return error.Failed;
    defer gpa.free(list);
    var out: std.ArrayList([]const u8) = .empty;
    for (list) |asm_entry| {
        const image = rt.assemblyImage(asm_entry) orelse continue;
        out.append(a, a.dupe(u8, rt.imageName(image)) catch return error.Failed) catch return error.Failed;
    }
    return out.items;
}

fn imageCalled(rt: *const Runtime, name: []const u8) ?*Image {
    return rt.findImage(gpa, name) catch null;
}

fn listClasses(rt: *const Runtime, a: Allocator, image_name: []const u8) E![]const []const u8 {
    const image = imageCalled(rt, image_name) orelse return error.NotFound;
    const n = rt.classCount(image);
    const out = a.alloc([]const u8, n) catch return error.Failed;
    var count: usize = 0;
    for (0..n) |i| {
        const c = rt.classAt(image, i) orelse continue;
        out[count] = ManagedRuntime.fullName(rt, a, c) catch return error.Failed;
        count += 1;
    }
    return out[0..count];
}

/// A field of `c`'s or one it inherits, like `VolumeParameter<T>.m_Value` on a `ClampedFloatParameter`.
/// Its own first, so one that hides a parent's wins.
fn fieldIn(rt: *const Runtime, c: *Class, name: []const u8) ?*ManagedRuntime.Field {
    var at: ?*Class = c;
    var depth: usize = 0;
    while (at) |class| : (at = rt.classParent(class)) {
        depth += 1;
        if (depth > 64) return null;
        if (ManagedRuntime.findField(rt, class, name)) |f| return f;
    }
    return null;
}

fn classCalled(rt: *const Runtime, name: []const u8) E!*Class {
    return ManagedRuntime.findClass(rt, name) orelse error.NotFound;
}

fn classInfo(rt: *const Runtime, a: Allocator, name: []const u8) E!W.Managed.Class {
    const c = try classCalled(rt, name);
    return .{
        .full_name = ManagedRuntime.fullName(rt, a, c) catch return error.Failed,
        .name = rt.className(c),
        .image = if (rt.classImage(c)) |i| rt.imageName(i) else "",
        .parent = if (rt.classParent(c)) |p| ManagedRuntime.fullName(rt, a, p) catch return error.Failed else "",
        .size = @intCast(@max(0, rt.instanceSize(c))),
        .value_type = rt.isValueType(c),
    };
}

fn typeName(rt: *const Runtime, a: Allocator, t: ?*ManagedRuntime.Type) E![]const u8 {
    return rt.typeName(a, t orelse return "") catch error.Failed;
}

fn listFields(rt: *const Runtime, a: Allocator, name: []const u8) E![]const W.Managed.Field {
    const c = try classCalled(rt, name);
    var out: std.ArrayList(W.Managed.Field) = .empty;
    var it = rt.fields(c);
    while (it.next()) |f| {
        out.append(a, .{
            .name = rt.fieldName(f),
            .type = try typeName(rt, a, rt.fieldType(f)),
            .offset = rt.fieldOffset(f),
            .is_static = rt.isStatic(f),
            .literal = rt.isLiteral(f),
        }) catch return error.Failed;
    }
    return out.items;
}

fn listMethods(rt: *const Runtime, a: Allocator, name: []const u8) E![]const W.Managed.Method {
    const c = try classCalled(rt, name);
    var out: std.ArrayList(W.Managed.Method) = .empty;
    var it = rt.methods(c);
    while (it.next()) |m| {
        const params = a.alloc([]const u8, rt.paramCount(m)) catch return error.Failed;
        for (params, 0..) |*p, i| p.* = try typeName(rt, a, rt.paramType(m, @intCast(i)));
        out.append(a, .{
            .name = rt.methodName(m),
            .return_type = try typeName(rt, a, rt.returnType(m)),
            .params = params,
            .is_static = rt.isStaticMethod(m),
        }) catch return error.Failed;
    }
    return out.items;
}

fn offsetOf(rt: *const Runtime, class_name: []const u8, field: []const u8) E!usize {
    const f = fieldIn(rt, try classCalled(rt, class_name), field) orelse return error.NotFound;
    return rt.fieldOffset(f);
}

/// `staticAddress`'s, which can be `Unsupported`
const StaticResult = (E || sal.Failure)!usize;

fn staticOf(rt: *const Runtime, class_name: []const u8, field: []const u8) StaticResult {
    const f = fieldIn(rt, try classCalled(rt, class_name), field) orelse return error.NotFound;
    return rt.staticAddress(f) catch |err| switch (err) {
        error.NotStatic => error.NotFound,
        error.ThreadStatic, error.Unsupported => error.Unsupported,
    };
}

fn codeOf(rt: *const Runtime, class_name: []const u8, name: []const u8, params: i32) E!usize {
    const c = try classCalled(rt, class_name);
    const m = ManagedRuntime.findMethod(rt, c, name, if (params < 0) null else @intCast(params)) orelse return error.NotFound;
    return rt.methodPointer(m) orelse error.NotFound;
}

fn icallOf(rt: *const Runtime, class_name: []const u8, method_name: []const u8) E!usize {
    return (rt.icall(gpa, class_name, method_name) catch return error.Failed) orelse error.NotFound;
}

/// What a schema's `[Managed]` static or `[Icall]` is. Methods go through `managed_calls`.
pub const Member = enum { static, icall };

/// Where a schema's `[Managed]` static or `[Icall]` is, through the attached thread.
pub fn memberAddress(class_name: []const u8, name: []const u8, member: Member) StaticResult {
    return switch (member) {
        .static => run(staticOf, .{ class_name, name }),
        .icall => run(icallOf, .{ class_name, name }),
    };
}

fn typeHandleOf(rt: *const Runtime, class_name: []const u8) E!usize {
    const c = try classCalled(rt, class_name);
    return @intFromPtr(rt.classType(c) orelse return error.NotFound);
}

fn typeObjectOf(rt: *const Runtime, class_name: []const u8) E!usize {
    const c = try classCalled(rt, class_name);
    const object = rt.typeObject(rt.classType(c) orelse return error.NotFound) orelse return error.NotFound;
    return @intFromPtr(object);
}

fn callOn(_: *const Runtime, function: usize) E!usize {
    if (function == 0) return error.NotFound;
    const f: *const fn () callconv(.c) usize = @ptrFromInt(function);
    return f();
}

const Value = values.Value;
const Outcome = values.Outcome;

fn invokeOn(rt: *const Runtime, a: Allocator, class_name: []const u8, method_name: []const u8, target: usize, args: []const Value) E!Outcome {
    if (args.len > values.max_args) return error.Failed;
    var kinds: [values.max_args]W.Managed.ValueKind = undefined;
    for (args, kinds[0..args.len]) |arg, *k| k.* = arg.kind;
    // Looking it up walks every assembly, and callers ask for the same few over and over
    var key_buf: [512]u8 = undefined;
    const key = pickKey(&key_buf, class_name, method_name, kinds[0..args.len]);
    const g = global();
    const seen = rt.changes();
    const pick = (if (key) |k| g.cachedPick(k) else null) orelse blk: {
        const class = try classCalled(rt, class_name);
        const p: ManagedRuntime.Pick = .{ .class = class, .method = values.pickMethod(rt, class, method_name, kinds[0..args.len]) orelse return error.NotFound };
        if (key) |k| g.rememberPick(k, p, seen);
        break :blk p;
    };
    const c = pick.class;
    const m = pick.method;
    // A constructor with no object makes one, and gives it back
    if (target == 0 and std.mem.eql(u8, method_name, ".ctor")) return values.construct(rt, a, c, m, args);
    return values.call(rt, a, m, target, args);
}

/// The class, method and argument kinds, NUL between names, or null if it doesn't fit.
fn pickKey(buf: []u8, class_name: []const u8, method_name: []const u8, kinds: []const W.Managed.ValueKind) ?[]const u8 {
    var w: std.Io.Writer = .fixed(buf);
    w.print("{s}\x00{s}\x00", .{ class_name, method_name }) catch return null;
    for (kinds) |k| w.writeByte(@intCast(@backingInt(k))) catch return null;
    return w.buffered();
}

/// What the runtime's class struct reads at most, comfortably, before we trust it.
const class_bytes = 0x200;

/// The class of the object at `address`, if it really is one, since the runtime crashes on garbage.
fn objectClass(rt: *const Runtime, address: usize) E!*Class {
    const word = @sizeOf(usize);
    if (address == 0 or !mem.isReadable(address, 2 * word)) return error.Unreadable;
    const header = mem.Memory.local.load(usize, address) catch return error.Unreadable;
    // IL2CPP's and CoreCLR's header is the class. Mono's is a vtable, whose first word is the class
    const class_at = switch (rt.*) {
        .il2cpp, .coreclr => header,
        .mono => if (header != 0 and mem.isReadable(header, word)) mem.Memory.local.load(usize, header) catch return error.Unreadable else return error.Unreadable,
    };
    if (class_at == 0 or !mem.isReadable(class_at, class_bytes)) return error.Unreadable;
    // CoreCLR's runtime takes a MethodTable as it is, and garbage kills the game
    if (rt.* == .coreclr) {
        const object = ManagedRuntime.findClass(rt, "System.Object") orelse return error.Failed;
        if (!likeMethodTable(class_at, @intFromPtr(object))) return error.Unreadable;
    }
    const image = rt.classImage(@ptrFromInt(class_at)) orelse return error.Unreadable;
    // On the stack, since every field read and call checks this
    var buf: [2048]usize = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(std.mem.sliceAsBytes(&buf));
    const list = rt.assemblies(fba.allocator()) catch rt.assemblies(gpa) catch return error.Failed;
    defer if (!fba.ownsSlice(std.mem.sliceAsBytes(list))) gpa.free(list);
    for (list) |asm_entry| {
        if (rt.assemblyImage(asm_entry) == image) return rt.objectClass(@ptrFromInt(address)) orelse error.Unreadable;
    }
    return error.Unreadable;
}

/// Whether `at` looks like a CoreCLR MethodTable: size at +4, parent at +16, parents ending at
/// `object`. The size alone let garbage through.
fn likeMethodTable(at: usize, object: usize) bool {
    const word = @sizeOf(usize);
    var mt = at;
    for (0..64) |_| {
        if (mt == object) return true;
        if (!mem.isReadable(mt, 16 + word)) return false;
        const size = mem.Memory.local.load(u32, mt + 4) catch return false;
        if (size < 2 * word or size > 1 << 24) return false;
        mt = mem.Memory.local.load(usize, mt + 16) catch return false;
        if (mt == 0) return false;
    }
    return false;
}

test "a MethodTable's parents have to end at System.Object's own" {
    const word = @sizeOf(usize);
    // Like the real ones, a size at +4 and a parent at +16
    const Mt = extern struct { flags: u32 = 0, size: u32, pad: [8]u8 = @splat(0), parent: usize, rest: [8]usize = @splat(0) };
    const object: Mt = .{ .size = 3 * word, .parent = 0 };
    const player: Mt = .{ .size = 8 * word, .parent = @intFromPtr(&object) };
    try std.testing.expect(likeMethodTable(@intFromPtr(&player), @intFromPtr(&object)));
    // Shaped right, with an object-sized root, but not the runtime's
    // Vars, so they're apart from the consts above, which can share one address
    var lookalike: Mt = .{ .size = 3 * word, .parent = 0 };
    var fake: Mt = .{ .size = 8 * word, .parent = @intFromPtr(&lookalike) };
    try std.testing.expect(!likeMethodTable(@intFromPtr(&fake), @intFromPtr(&object)));
}

fn typeNameAt(rt: *const Runtime, a: Allocator, type_handle: usize) E![]const u8 {
    if (type_handle == 0 or !mem.isReadable(type_handle, @sizeOf(usize))) return error.Unreadable;
    const c = rt.typeClass(@ptrFromInt(type_handle)) orelse return error.NotFound;
    return ManagedRuntime.fullName(rt, a, c) catch error.Failed;
}

fn classNameOf(rt: *const Runtime, a: Allocator, object: usize) E![]const u8 {
    return ManagedRuntime.fullName(rt, a, try objectClass(rt, object)) catch error.Failed;
}

/// An instance field by name, looking in parents too.
fn instanceField(rt: *const Runtime, object: usize, name: []const u8) E!*ManagedRuntime.Field {
    const f = fieldIn(rt, try objectClass(rt, object), name) orelse return error.NotFound;
    if (rt.isStatic(f) or rt.isLiteral(f)) return error.NotFound;
    return f;
}

fn fieldOf(rt: *const Runtime, a: Allocator, object: usize, name: []const u8) E!Value {
    const f = try instanceField(rt, object, name);
    const t = rt.fieldType(f) orelse return error.Failed;
    var kind = rt.typeKind(t);
    if (kind == .valuetype) {
        const c = rt.typeClass(t) orelse return error.Failed;
        if (!rt.isEnum(c)) return .{ .kind = .object, .object = object + rt.fieldOffset(f) };
        kind = rt.typeKind(rt.enumBase(c) orelse return error.Failed);
    }
    var slot: u64 align(8) = 0;
    rt.fieldValue(@ptrFromInt(object), f, &slot);
    const at: [*]const u8 = @ptrCast(&slot);
    if (values.primitive(kind, at)) |v| return v;
    const pointer: usize = @truncate(slot);
    if (kind == .string) {
        if (pointer == 0) return .{ .kind = .text, .text = "" };
        return .{ .kind = .text, .text = rt.readString(a, @ptrFromInt(pointer)) catch return error.Failed };
    }
    return .{ .kind = .object, .object = pointer };
}

fn setFieldOn(rt: *const Runtime, a: Allocator, object: usize, name: []const u8, value: Value) E!void {
    const f = try instanceField(rt, object, name);
    var slot: u64 = undefined;
    const p = try values.argument(rt, a, rt.fieldType(f) orelse return error.Failed, value, &slot);
    rt.setFieldValue(@ptrFromInt(object), f, p);
}

fn stringAt(rt: *const Runtime, a: Allocator, address: usize) E![]const u8 {
    const c = try objectClass(rt, address);
    if (!std.mem.eql(u8, rt.className(c), "String") or !std.mem.eql(u8, rt.classNamespace(c), "System")) return error.Unreadable;
    return rt.readString(a, @ptrFromInt(address)) catch error.Failed;
}

/// The lookups, waited for, as plain values in `a`.
const Waited = struct {
    m: Managed,
    a: Allocator,

    fn get(w: Waited, comptime T: type, promise: anytype) !T {
        return sal.fromWire(T, w.a, try promise.wait());
    }

    fn images(w: Waited) ![]const []const u8 {
        return w.get([]const []const u8, w.m.images());
    }

    fn classes(w: Waited, image: []const u8) ![]const []const u8 {
        return w.get([]const []const u8, w.m.classes(image));
    }

    fn find(w: Waited, class: []const u8) !W.Managed.Class {
        return w.get(W.Managed.Class, w.m.find(class));
    }

    fn fields(w: Waited, class: []const u8) ![]const W.Managed.Field {
        return w.get([]const W.Managed.Field, w.m.fields(class));
    }

    fn methods(w: Waited, class: []const u8) ![]const W.Managed.Method {
        return w.get([]const W.Managed.Method, w.m.methods(class));
    }

    fn fieldOffset(w: Waited, class: []const u8, field: []const u8) !usize {
        return w.m.fieldOffset(class, field).wait();
    }

    fn staticAddress(w: Waited, class: []const u8, field: []const u8) !usize {
        return w.m.staticAddress(class, field).wait();
    }

    fn findMethod(w: Waited, class: []const u8, name: []const u8, params: i32) !usize {
        return w.m.findMethod(class, name, params).wait();
    }

    fn icall(w: Waited, class: []const u8, name: []const u8) !usize {
        return w.m.icall(class, name).wait();
    }

    fn typeObject(w: Waited, class: []const u8) !usize {
        return w.m.typeObject(class).wait();
    }

    fn typeHandle(w: Waited, class: []const u8) !usize {
        return w.m.typeHandle(class).wait();
    }

    fn callNative(w: Waited, function: usize) !usize {
        return w.m.callNative(function).wait();
    }
};

test "nothing's running outside a game" {
    const testing = std.testing;
    var loaded: Loaded = undefined;
    try testing.expectEqual(.none, Impl.runtimeKind(&loaded));
    try testing.expectError(error.NotRunning, Impl.images(&loaded).wait());
    try testing.expectError(error.NotRunning, Impl.findMethod(&loaded, "Game.Player", "Update", -1).wait());
    try testing.expectError(error.NotRunning, Impl.getField(&loaded, 0x1000, "health"));
    try testing.expectError(error.NotRunning, Impl.setField(&loaded, 0x1000, "health", .{ .kind = .integer, .integer = 1 }));
}

// Off unless `WRAITH_MANAGED_GAME` names a Unity game's folder. See testing/managed_game.zig.
test "a real game's C#, through the API" {
    const testing = std.testing;
    const sdk = @import("wraith_sdk");
    const Names = @import("../Names.zig");
    const addresses = @import("addresses.zig");

    const k = try @import("../testing/managed_game.zig").start();
    defer global().stop();
    const il2cpp = k == .il2cpp;

    Names.global = .init(testing.allocator);
    defer Names.global.deinit();
    var loaded: Loaded = undefined;
    loaded.initForTest(testing.allocator, "kai");
    sdk.Owner.attach(loaded.root());
    defer sdk.Owner.detach();
    defer {
        loaded.deinitForTest();
        wraith.forget(&loaded);
    }
    const m = sdk.wraith.root().?.managed();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const lk: Waited = .{ .m = m, .a = arena.allocator() };

    try testing.expectEqual(if (il2cpp) W.Managed.Kind.il2cpp else .mono, m.runtimeKind());
    const images_list = try lk.images();
    try testing.expect(for (images_list) |i| {
        if (std.mem.startsWith(u8, i, "mscorlib")) break true;
    } else false);
    try testing.expect((try lk.classes("mscorlib.dll")).len > 100);

    const string = try lk.find("System.String");
    try testing.expectEqualStrings("System.String", string.full_name);
    try testing.expectEqualStrings("System.Object", string.parent);
    try testing.expect(!string.value_type);
    const nested = try lk.find("System.Environment/SpecialFolder");
    try testing.expectEqualStrings("System.Environment/SpecialFolder", nested.full_name);
    try testing.expect(nested.value_type);
    try testing.expectError(error.NotFound, lk.find("No.Such.Class"));

    // A field's found through a class that inherits it, like a volume parameter's `m_Value`
    const inherited = for (try lk.fields("System.Exception")) |f| {
        if (!f.is_static) break f;
    } else return error.NoExceptionField;
    try testing.expectEqual(try lk.fieldOffset("System.Exception", inherited.name), try lk.fieldOffset("System.ArgumentNullException", inherited.name));

    const empty = for (try lk.fields("System.String")) |f| {
        if (std.mem.eql(u8, f.name, "Empty")) break f;
    } else return error.NoEmpty;
    try testing.expect(empty.is_static);
    try testing.expectEqualStrings("System.String", empty.type);
    const concat = for (try lk.methods("System.String")) |one| {
        if (std.mem.eql(u8, one.name, "Concat") and one.params.len == 2 and std.mem.eql(u8, one.params[0], "System.String")) break one;
    } else return error.NoConcat;
    try testing.expect(concat.is_static);
    try testing.expectEqualStrings("System.String", concat.return_type);

    // `Class:Method` in address text finds the same code
    const code = try lk.findMethod("System.String", "Concat", -1);
    try testing.expect(code != 0);
    var problem: api.LocationProblem = .{};
    try testing.expectEqual(code, try addresses.resolve(&loaded, "System.String:Concat", &.{}, &problem));
    try testing.expectEqual(code + 4, try addresses.resolve(&loaded, "System.String:Concat+4", &.{}, &problem));
    try testing.expectError(error.NotFound, lk.findMethod("System.String", "NoSuchMethod", -1));
    try m.running().wait();

    // Schemas name C# members. Methods are called through Wraith, which converts strings
    const srt = @import("salamander_runtime");
    const schemas = try @import("schemas.zig").fromFiles(&.{.{ .name = "kai/cs.sal", .text =
        \\[Managed("System.String")]
        \\struct CsString {
        \\    [Managed] static usize Empty;
        \\    [Managed("Concat")] static string concat(string a, string b);
        \\}
        \\[Managed("System.String:Concat")] string concatOf(string a, string b);
        \\[Managed("UnityEngine.Transform")]
        \\struct UnityTransform {
        \\    [Icall("get_position_Injected")] void position(inout Vec3 at);
        \\}
    }});
    defer schemas.destroy();
    schemas.setHome("kai");
    try testing.expectEqual(try lk.staticAddress("System.String", "Empty"), try schemas.address("CsString.Empty"));
    const Concat = *const fn (srt.String, srt.String) callconv(.c) srt.String;
    const concat_of: Concat = @ptrFromInt(try schemas.address("CsString.concat"));
    try testing.expectEqualStrings("Velvet Crowe", concat_of(.init("Velvet "), .init("Crowe")).get());
    const top: Concat = @ptrFromInt(try schemas.address("concatOf"));
    try testing.expectEqualStrings("ab", top(.init("a"), .init("b")).get());
    // An engine call, registered the way Unity does as it starts
    const Fake = struct {
        fn position(_: ?*anyopaque, out: *[3]f32) callconv(.c) void {
            out.* = .{ 1, 2, 3 };
        }
    };
    const sys = @import("tuft_sys");
    const runtime_dll = for (@import("tuft_managed").il2cpp_modules ++ @import("tuft_managed").mono_modules) |name| {
        if (sys.module.findBase(name)) |base| break base;
    } else return error.NoRuntime;
    const add_name = if (il2cpp) "il2cpp_add_internal_call" else "mono_add_internal_call";
    const add: *const fn ([*:0]const u8, *const anyopaque) callconv(.c) void = @ptrFromInt(sys.module.findExport(runtime_dll, add_name).?);
    add("UnityEngine.Transform::get_position_Injected", &Fake.position);
    try testing.expectEqual(@intFromPtr(&Fake.position), try schemas.address("UnityTransform.position"));
    try testing.expectEqual(@intFromPtr(&Fake.position), try lk.icall("UnityEngine.Transform", "get_position_Injected"));
    try testing.expect(std.mem.endsWith(u8, try m.classOf(try lk.typeObject("System.String")), "Type"));
    try testing.expectError(error.NotFound, lk.icall("System.String", "Concat"));

    const at = try lk.staticAddress("System.String", "Empty");
    const object = try mem.Memory.local.load(usize, at);
    try testing.expectEqualStrings("System.String", try m.classOf(object));
    try testing.expectEqualStrings("", try m.readString(object));
    const instance_field = for (try lk.fields("System.String")) |f| {
        if (!f.is_static) break f.name;
    } else return error.NoInstanceField;
    try testing.expectError(error.NotFound, lk.staticAddress("System.String", instance_field));
    const made = try global().call(struct {
        fn f(rt: *const Runtime) usize {
            return @intFromPtr(rt.newString("Velvet ✦") orelse return 0);
        }
    }.f, .{});
    try testing.expectEqualStrings("System.String", try m.classOf(made));
    try testing.expectEqualStrings("Velvet ✦", try m.readString(made));

    // Fields of a live object, read and set by name
    const version = try m.invoke("System.Version", "Parse", 0, &.{.{ .kind = .text, .text = "1.2.3.4" }});
    try testing.expectEqual(1, (try m.getField(version.object, "_Major")).integer);
    try m.setField(version.object, "_Major", .{ .kind = .integer, .integer = 7 });
    try testing.expectEqual(7, (try m.invoke("System.Version", "get_Major", version.object, &.{})).integer);
    try testing.expectError(error.NotFound, m.getField(version.object, "nope"));

    // Held past where it came from, and let go, which is fine twice
    const handle = try m.hold(made);
    try testing.expect(handle != 0);
    try testing.expectEqualStrings("Velvet ✦", try m.readString(made));
    m.release(handle);
    m.release(handle);
    try testing.expectError(error.NotFound, m.hold(0));

    // Calling C#, picking the overload that fits
    const parsed = try m.invoke("System.Int32", "Parse", 0, &.{.{ .kind = .text, .text = "42" }});
    try testing.expectEqual(.integer, parsed.kind);
    try testing.expectEqual(42, parsed.integer);
    const joined = try m.invoke("System.String", "Concat", 0, &.{ .{ .kind = .text, .text = "Velvet " }, .{ .kind = .text, .text = "Crowe" } });
    try testing.expectEqualStrings("Velvet Crowe", joined.text);
    try testing.expect((try m.invoke("System.String", "IsNullOrEmpty", 0, &.{.{ .kind = .text, .text = "" }})).flag);
    try testing.expectEqual(3.0, (try m.invoke("System.Math", "Sqrt", 0, &.{.{ .kind = .integer, .integer = 9 }})).number);
    // An instance method, on the string from before
    try testing.expectEqual(8, (try m.invoke("System.String", "get_Length", made, &.{})).integer);
    try testing.expect(try lk.typeHandle("System.String") != 0);
    try testing.expectEqualStrings("System.String", try m.typeNameOf(try lk.typeHandle("System.String")));
    try testing.expectError(error.NotFound, lk.typeHandle("Nope.Nothing"));
    try testing.expectError(error.NotFound, m.gameHandleTarget(0));
    // An abstract method reaches the object's override
    const string_type = try lk.typeObject("System.String");
    try testing.expectEqualStrings("System.String", (try m.invoke("System.Type", "get_FullName", string_type, &.{})).text);
    try testing.expectError(error.Threw, m.invoke("System.Int32", "Parse", 0, &.{.{ .kind = .text, .text = "nope" }}));
    try testing.expectError(error.NotFound, m.invoke("System.Int32", "Parse", 0, &.{}));
    // From a thread the runtime doesn't know, it runs on Wraith's own
    const Elsewhere = struct {
        fn parse(area: W.Managed, out: *i64) void {
            out.* = (area.invoke("System.Int32", "Parse", 0, &.{.{ .kind = .text, .text = "7" }}) catch return).integer;
        }
    };
    var elsewhere: i64 = 0;
    const thread = try std.Thread.spawn(.{}, Elsewhere.parse, .{ m, &elsewhere });
    thread.join();
    try testing.expectEqual(7, elsewhere);
    const OnWorker = struct {
        fn threadId() callconv(.c) usize {
            return std.Thread.getCurrentId();
        }
        // From a thread the runtime doesn't know, as this one's attached
        fn ask(area: W.Managed, out: *usize) void {
            out.* = area.callNative(@intFromPtr(&threadId)).wait() catch 0;
        }
    };
    var ran_on: usize = 0;
    const asker = try std.Thread.spawn(.{}, OnWorker.ask, .{ m, &ran_on });
    asker.join();
    try testing.expectEqual(@as(usize, global().thread_id.load(.acquire)), ran_on);
    try testing.expectError(error.NotFound, lk.callNative(0));

    // Garbage isn't an object, and doesn't crash
    var not_object: [4]usize = @splat(0);
    not_object[0] = @intFromPtr(&not_object);
    try testing.expectError(error.Unreadable, m.classOf(@intFromPtr(&not_object)));
    try testing.expectError(error.Unreadable, m.classOf(0x10));
    try testing.expectError(error.Unreadable, m.readString(code));
}

// Starts a CoreCLR here, like a .NET game would, then joins it like the game's. Skipped without .NET 10.
test "CoreCLR's C#, through the API" {
    const testing = std.testing;
    const sdk = @import("wraith_sdk");
    const Names = @import("../Names.zig");
    const addresses = @import("addresses.zig");
    const tuft_managed = @import("tuft_managed");
    const sys = @import("tuft_sys");

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(dir);
    _ = tuft_managed.CoreClr.open(std.heap.smp_allocator, testing.io, .{ .dir = dir, .start = true }) catch |err| switch (err) {
        error.NoDotnet => return error.SkipZigTest,
        else => return err,
    };
    global().useCoreClr(testing.io, dir);
    global().startOn(.coreclr, sys.module.findBase(tuft_managed.coreclr_modules[0]) orelse return error.NoCoreClr);
    defer global().stop();
    var waited: u32 = 0;
    while (!global().running() and waited < 10_000) : (waited += 10) sys.thread.sleepMs(10);

    Names.global = .init(testing.allocator);
    defer Names.global.deinit();
    var loaded: Loaded = undefined;
    loaded.initForTest(testing.allocator, "ffxiv");
    sdk.Owner.attach(loaded.root());
    defer sdk.Owner.detach();
    defer {
        loaded.deinitForTest();
        wraith.forget(&loaded);
    }
    const m = sdk.wraith.root().?.managed();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const lk: Waited = .{ .m = m, .a = arena.allocator() };
    try m.running().wait();

    try testing.expectEqual(W.Managed.Kind.coreclr, m.runtimeKind());
    try testing.expect(for (try lk.images()) |i| {
        if (std.mem.eql(u8, i, "System.Private.CoreLib.dll")) break true;
    } else false);
    try testing.expect((try lk.classes("System.Private.CoreLib.dll")).len > 1000);

    const string = try lk.find("System.String");
    try testing.expectEqualStrings("System.Object", string.parent);
    try testing.expect(!string.value_type);
    try testing.expect((try lk.find("System.Environment/SpecialFolder")).value_type);
    try testing.expectError(error.NotFound, lk.find("No.Such.Class"));
    const concat = for (try lk.methods("System.String")) |one| {
        if (std.mem.eql(u8, one.name, "Concat") and one.params.len == 2 and std.mem.eql(u8, one.params[0], "System.String")) break one;
    } else return error.NoConcat;
    try testing.expect(concat.is_static);
    try testing.expectEqualStrings("System.String", concat.return_type);

    // `Class:Method` in address text finds the same code
    const code = try lk.findMethod("System.String", "IsNullOrEmpty", 1);
    var problem: api.LocationProblem = .{};
    try testing.expectEqual(code, try addresses.resolve(&loaded, "System.String:IsNullOrEmpty", &.{}, &problem));

    // Statics, strings and System.Type
    const object = try mem.Memory.local.load(usize, try lk.staticAddress("System.String", "Empty"));
    try testing.expectEqualStrings("System.String", try m.classOf(object));
    try testing.expectEqualStrings("", try m.readString(object));
    try testing.expect(std.mem.endsWith(u8, try m.classOf(try lk.typeObject("System.String")), "Type"));
    const made = try global().call(struct {
        fn f(rt: *const Runtime) usize {
            return @intFromPtr(rt.newString("Velvet ✦") orelse return 0);
        }
    }.f, .{});

    // Held, and found again where the garbage collector's put it
    const handle = try m.hold(made);
    const now = try m.heldAt(handle);
    try testing.expectEqualStrings("System.String", try m.classOf(now));
    try testing.expectEqualStrings("Velvet ✦", try m.readString(now));
    try testing.expectEqual(8, (try m.invoke("System.String", "get_Length", now, &.{})).integer);
    try testing.expectEqualStrings("System.String", (try m.invoke("System.Type", "get_FullName", try lk.typeObject("System.String"), &.{})).text);
    m.release(handle);
    try testing.expectError(error.NotFound, m.heldAt(handle));

    // Fields of a live object, read and set by name
    const version = try m.invoke("System.Version", "Parse", 0, &.{.{ .kind = .text, .text = "1.2.3.4" }});
    try testing.expectEqual(1, (try m.getField(version.object, "_Major")).integer);
    try m.setField(version.object, "_Major", .{ .kind = .integer, .integer = 7 });
    try testing.expectEqual(7, (try m.invoke("System.Version", "get_Major", version.object, &.{})).integer);

    // A constructor with no object makes one, all in one go here, as the collector moves things
    const built = try m.invoke("System.Version", ".ctor", 0, &.{.{ .kind = .text, .text = "5.6" }});
    try testing.expectEqual(W.Managed.ValueKind.object, built.kind);
    try testing.expectEqualStrings("System.Version", try m.classOf(built.object));
    try testing.expectEqual(5, (try m.invoke("System.Version", "get_Major", built.object, &.{})).integer);
    try testing.expectError(error.Threw, m.invoke("System.Version", ".ctor", 0, &.{.{ .kind = .text, .text = "nope" }}));
    // And made without constructing, zeroed
    const blank = try global().call(struct {
        fn f(rt: *const Runtime) usize {
            const c = ManagedRuntime.findClass(rt, "System.Version") orelse return 0;
            return @intFromPtr(rt.newObject(c) orelse return 0);
        }
    }.f, .{});
    try testing.expect(blank != 0);
    try testing.expectEqualStrings("System.Version", try m.classOf(blank));

    // Calling C#, picking the overload that fits
    try testing.expectEqual(42, (try m.invoke("System.Int32", "Parse", 0, &.{.{ .kind = .text, .text = "42" }})).integer);
    const joined = try m.invoke("System.String", "Concat", 0, &.{ .{ .kind = .text, .text = "Velvet " }, .{ .kind = .text, .text = "Crowe" } });
    try testing.expectEqualStrings("Velvet Crowe", joined.text);
    try testing.expect((try m.invoke("System.String", "IsNullOrEmpty", 0, &.{.{ .kind = .text, .text = "" }})).flag);
    try testing.expectEqual(3.0, (try m.invoke("System.Math", "Sqrt", 0, &.{.{ .kind = .integer, .integer = 9 }})).number);
    try testing.expectError(error.Threw, m.invoke("System.Int32", "Parse", 0, &.{.{ .kind = .text, .text = "nope" }}));

    // Schemas' [Managed] methods, with strings and objects converted and overloads told apart
    const srt = @import("salamander_runtime");
    const schemas = try @import("schemas.zig").fromFiles(&.{.{ .name = "ffxiv/cs.sal", .text =
        \\[Managed("System.String")]
        \\struct CsString {
        \\    [Managed("Concat")] static string concat(string a, string b);
        \\    [Managed("Concat")] static string concat3(string a, string b, string c);
        \\    [Managed("get_Length")] i32 length();
        \\}
        \\[Managed("System.Int32:Parse")] i32 parse(string s);
        \\[Managed("System.Math:Max")] i64 maxLong(i64 a, i64 b);
        \\[Managed("System.Math:Max")] f64 maxDouble(f64 a, f64 b);
        \\[Managed("System.Math:Max")] usize maxWord(usize a, usize b);
    }});
    defer schemas.destroy();
    schemas.setHome("ffxiv");
    const Concat = *const fn (srt.String, srt.String) callconv(.c) srt.String;
    const concat_of: Concat = @ptrFromInt(try schemas.address("CsString.concat"));
    try testing.expectEqualStrings("Velvet Crowe", concat_of(.init("Velvet "), .init("Crowe")).get());
    const concat3: *const fn (srt.String, srt.String, srt.String) callconv(.c) srt.String = @ptrFromInt(try schemas.address("CsString.concat3"));
    try testing.expectEqualStrings("abc", concat3(.init("a"), .init("b"), .init("c")).get());
    const kept = try m.hold(made);
    defer m.release(kept);
    // A struct's method takes `this` in ecx on x86, as schemas say by default
    const length: *const fn (usize) callconv(srt.callingConvention(.thiscall)) i32 = @ptrFromInt(try schemas.address("CsString.length"));
    try testing.expectEqual(8, length(try m.heldAt(kept)));
    const parse: *const fn (srt.String) callconv(.c) i32 = @ptrFromInt(try schemas.address("parse"));
    try testing.expectEqual(42, parse(.init("42")));
    // What throws gives zero, and says so in the log
    {
        const saved = @import("wraith_core").log.mute(&.{.runtime});
        defer @import("wraith_core").log.setFilter(saved);
        try testing.expectEqual(0, parse(.init("nope")));
    }
    const max_long: *const fn (i64, i64) callconv(.c) i64 = @ptrFromInt(try schemas.address("maxLong"));
    try testing.expectEqual(1 << 40, max_long(1 << 40, -3));
    const max_double: *const fn (f64, f64) callconv(.c) f64 = @ptrFromInt(try schemas.address("maxDouble"));
    try testing.expectEqual(2.5, max_double(2.5, -1));
    // nint and nuint both take an address, so it can't say which
    try testing.expectError(error.NotFound, schemas.address("maxWord"));
    // The same one, declared again, is the same function
    try testing.expectEqual(@intFromPtr(concat_of), try schemas.address("CsString.concat"));

    // From a fiber, calls go through Wraith's thread, since CoreCLR ends the thread once the fiber's deleted
    const InFiber = struct {
        fiber: sys.fiber.Fiber = undefined,
        parse: *const fn (srt.String) callconv(.c) i32,
        got: i32 = 0,

        fn run(f: *sys.fiber.Fiber) void {
            const self: *@This() = @alignCast(@fieldParentPtr("fiber", f));
            self.got = self.parse(.init("7"));
        }
    };
    var in_fiber: InFiber = .{ .parse = parse };
    try in_fiber.fiber.init(InFiber.run, .{});
    in_fiber.fiber.resumeHere();
    in_fiber.fiber.deinit();
    try testing.expectEqual(7, in_fiber.got);
    try testing.expectEqual(9, parse(.init("9")));

    // Garbage isn't an object, and doesn't crash
    var not_object: [4]usize = @splat(0);
    not_object[0] = @intFromPtr(&not_object);
    try testing.expectError(error.Unreadable, m.classOf(@intFromPtr(&not_object)));
    // Nor one whose class points nowhere, which CoreCLR itself would follow and crash on
    const nowhere: [0x80]usize = @splat(std.math.maxInt(usize) - 0xfff);
    const fake: [2]usize = .{ @intFromPtr(&nowhere), 0 };
    try testing.expectError(error.Unreadable, m.classOf(@intFromPtr(&fake)));
    // Nor one shaped like a MethodTable whose root is object-sized but isn't System.Object's
    var lookalike: [8]usize = @splat(0);
    std.mem.writeInt(u32, std.mem.asBytes(&lookalike)[4..8], 3 * @sizeOf(usize), .little);
    const posing: [2]usize = .{ @intFromPtr(&lookalike), 0 };
    try testing.expectError(error.Unreadable, m.classOf(@intFromPtr(&posing)));
    try testing.expectError(error.Unreadable, m.readString(code));
}
