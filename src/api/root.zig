//! What the runtime and plugins share: `wraith.sal` as Zig, the native plugin entry, and the plain
//! types the SDK and runtime both use.

const std = @import("std");

const core = @import("wraith_core");
const tuft_text = @import("tuft_text");
/// Salamander's runtime, for traits shared between plugins in any language.
pub const salamander = @import("salamander_runtime");

/// Wraith's API as Salamander traits, every file in `schemas` bundled.
pub const wraith_sal = @embedFile("wraith.sal");
/// Generated from `schemas` at build time, with real methods like `root.threads().toGame()`.
pub const wraith = @import("wraith_api_zig").Wraith;
/// Every type as it crosses, for passing tables around.
pub const wraith_raw = @import("wraith_api_zig").raw;
/// How every schema Wraith reads is parsed: `[Sig]` and co. need no `use`, and Wraith's types no `Wraith.`.
/// `[Instance("..")] struct Player` means `static Player* instance` with that sig.
pub const sal_options: @import("salamander_schema").Options = .{
    .namespaces = &.{.{ .name = "wraith", .groups = &.{&.{ "Sig", "Str" }}, .annotations = &.{ "Sig", "Str", "Module", "Section", "VirtualTable", "Instance", "Service", "Tweak", "Label", "Range", "ReadOnly", "Hidden", "Flatten", "Choices", "Managed", "Icall" } }},
    .uses = &.{"wraith"},
    .global_uses = &.{"Wraith"},
    .instances = &.{.{ .namespace = "wraith", .name = "Instance", .as = "Sig" }},
};

pub const CpuContext = @import("tuft_arch").CpuContext;
pub const script = @import("script.zig");
pub const tweak = @import("tweak.zig");

pub const Hook = opaque {};

pub const HookError = error{
    OutOfMemory,
    AlreadyHooked,
    FunctionTooSmall,
    TargetModified,
    InvalidHandle,
    HookFailed,
    /// Not what `expect` said was there.
    UnexpectedBytes,
    /// `expect` doesn't make sense.
    InvalidPattern,
    /// The size to replace ends inside an instruction.
    SplitsInstruction,
};

/// 0 is none.
pub const ToastId = u32;

pub const Keybind = opaque {};

pub const KeybindError = error{
    KeybindsUnavailable,
    OutOfMemory,
    AlreadyBound,
    InvalidChord,
    KeybindFailed,
};

/// A setting a plugin registers, which Wraith stores and lists in its Settings.
pub const Setting = opaque {};

pub const SettingError = error{
    SettingsUnavailable,
    OutOfMemory,
    InvalidDefinition,
    InvalidId,
    AlreadyAdded,
    /// Not the setting's kind, or not one of a choice's options.
    InvalidValue,
    SettingFailed,
};

// Subscribers get messages next frame, never inside the publish.

pub const MessageSubscription = opaque {};

pub const Message = struct {
    topic: []const u8,
    payload: []const u8,
    from: []const u8,
};

pub const MessageError = error{
    OutOfMemory,
    InvalidTopic,
    NoFrames,
    QueueFull,
    OwnerGone,
};

pub const max_topic_len = 128;

pub fn validTopic(topic: []const u8) bool {
    return topic.len != 0 and topic.len <= max_topic_len and std.mem.indexOfScalar(u8, topic, '*') == null;
}

pub fn validPattern(pattern: []const u8) bool {
    if (pattern.len == 0 or pattern.len > max_topic_len) return false;
    const star = std.mem.indexOfScalar(u8, pattern, '*') orelse return true;
    return star == pattern.len - 1;
}

pub fn topicMatches(pattern: []const u8, topic: []const u8) bool {
    if (std.mem.endsWith(u8, pattern, "*")) return std.mem.startsWith(u8, topic, pattern[0 .. pattern.len - 1]);
    return std.mem.eql(u8, pattern, topic);
}

test "topic patterns" {
    try std.testing.expect(topicMatches("kai.gold", "kai.gold"));
    try std.testing.expect(!topicMatches("kai.gold", "kai.golden"));
    try std.testing.expect(topicMatches("kai.*", "kai.gold"));
    try std.testing.expect(!topicMatches("kai.*", "kaiser"));
    try std.testing.expect(topicMatches("*", "anything"));
    try std.testing.expect(validPattern("kai.*") and validPattern("*") and validPattern("kai"));
    try std.testing.expect(!validPattern("") and !validPattern("*.gold") and !validPattern("a**"));
    try std.testing.expect(validTopic("kai.gold") and !validTopic("kai.*") and !validTopic(""));
}

pub const FrameSubscription = opaque {};

pub const FrameError = error{
    NoFrames,
    OutOfMemory,
    OwnerGone,
};

/// Why turning a tweak on failed, shown with it.
pub const TweakProblem = tuft_text.Message(200);

pub const TweakError = error{
    OutOfMemory,
    InvalidId,
    /// A field with no name, or a key that isn't one.
    InvalidDefinition,
    OwnerGone,
};

pub const TweakSwitchError = error{
    /// No tweak or group is saved by that name.
    NotFound,
    OutOfMemory,
};

/// Published on `script.topics.switched` whenever a tweak's box changes.
pub const TweakSwitched = struct {
    /// Its saved id, like `kai/Combat/Max bravery` or `plugin:speed`.
    name: []const u8,
    on: bool,
};

/// Source text scripts load by name with `require`, one for each language it has.
pub const LibraryError = error{
    OutOfMemory,
    /// Letters, digits, `_`, `-` and `.`, up to 64.
    InvalidName,
    /// There's no library by that name.
    NotFound,
    /// There is, but not for that language.
    NoSource,
    /// Someone else has one by that name and language, like the runtime's own.
    Taken,
    TooBig,
};

/// Valid library names, the same rule `@use` follows.
pub fn validLibraryName(name: []const u8) bool {
    if (name.len == 0 or name.len > 64) return false;
    for (name) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '_' and ch != '-' and ch != '.') return false;
    return true;
}

/// Lives in the owner's memory. Unlisted when the owner is released.
pub const Zone = core.timing.Zone;
pub const Heap = core.heap.Usage;

pub const Patch = opaque {};

pub const AsmError = error{
    OutOfMemory,
    InvalidAsm,
    TooLong,
};

/// Why assembling failed, for people.
pub const AsmProblem = extern struct {
    line: u32 = 0,
    text: tuft_text.Message(200) = .{},

    pub fn message(self: *const AsmProblem) []const u8 {
        return self.text.message();
    }

    pub fn set(self: *AsmProblem, line: u32, text: []const u8) void {
        self.text.set(text);
        self.line = line;
    }
};

/// Why `code_place` failed, for people.
pub const PlaceProblem = extern struct {
    /// Which code failed, if `failed`. Else there wasn't room for it all in one place.
    index: u32 = 0,
    failed: bool = false,
    /// Its asm or expect's problem.
    problem: AsmProblem = .{},
    /// Bytes it all needed in one place.
    bytes: usize = 0,
};

pub const PlaceError = PatchError || error{OutOfReach};

/// Why some location text didn't work, for people.
pub const LocationProblem = tuft_text.Message(256);

pub const PatchError = error{
    OutOfMemory,
    AlreadyHooked,
    Unreadable,
    UnexpectedBytes,
    InvalidPattern,
    TargetModified,
    TooLong,
    InvalidHandle,
    PatchFailed,
    InvalidAsm,
    /// The size ends inside an instruction.
    SplitsInstruction,
};

pub const InjectError = HookError || error{ InvalidAsm, TooLong };

pub const AllocError = error{
    OutOfMemory,
    OutOfReach,
};

pub const ProtectError = error{
    OutOfMemory,
    /// Not mapped, or Windows wouldn't change it.
    ProtectFailed,
};

pub const Watch = opaque {};

pub const WatchError = error{
    /// No debug registers here, like when the game's being debugged.
    WatchesUnavailable,
    OutOfMemory,
    /// All four debug registers are taken, by anyone.
    NoFreeSlot,
    /// The address has to be a multiple of the length.
    Misaligned,
    /// 1, 2, 4 or 8 on x64, and 1 for `execute`.
    InvalidLength,
    WatchFailed,
    OwnerGone,
};

pub const AddressError = error{
    NotFound,
    Unreadable,
    InvalidAddress,
};

pub const AddressAddError = error{
    OutOfMemory,
    InvalidId,
    AlreadyAdded,
    InvalidAddress,
};

/// An image the host can draw, made by `image_create` or `image_decode`. Gone with its owner.
pub const ImageHandle = opaque {};

pub const ImageError = error{
    OutOfMemory,
    /// Not an image file we can read, or pixels that don't match the size.
    InvalidImage,
    /// Wider or taller than 16384.
    TooBig,
    OwnerGone,
};

pub const SoundError = error{
    OutOfMemory,
    /// Not a WAV file.
    InvalidSound,
};

// Files. Paths use forward slashes, like `C:/Game/data.pak`, and either slash works going in.

pub const VfsWatch = opaque {};

pub const VfsError = error{
    OutOfMemory,
    /// The game's file I/O isn't being watched, like when `file_io` is off in the settings.
    Unavailable,
    /// Not a full path, or too long.
    InvalidPath,
    /// A folder where a file should be, or the other way around.
    WrongKind,
    NotFound,
    OwnerGone,
};

/// `C:/Game/*.pak` style matching, ignoring case and which slash.
pub fn vfsMatches(pattern: []const u8, path: []const u8) bool {
    var p: usize = 0;
    var s: usize = 0;
    var star: ?usize = null;
    var resume_at: usize = 0;
    while (s < path.len) {
        if (p < pattern.len and pattern[p] == '*') {
            star = p;
            p += 1;
            resume_at = s;
        } else if (p < pattern.len and (pattern[p] == '?' or sameChar(pattern[p], path[s]))) {
            p += 1;
            s += 1;
        } else if (star) |st| {
            p = st + 1;
            resume_at += 1;
            s = resume_at;
        } else return false;
    }
    while (p < pattern.len and pattern[p] == '*') p += 1;
    return p == pattern.len;
}

fn sameChar(a: u8, b: u8) bool {
    const slash_a = a == '/' or a == '\\';
    const slash_b = b == '/' or b == '\\';
    if (slash_a or slash_b) return slash_a and slash_b;
    return std.ascii.toLower(a) == std.ascii.toLower(b);
}

test "vfs patterns" {
    try std.testing.expect(vfsMatches("C:/Game/*.pak", "c:/game/data/a.PAK"));
    try std.testing.expect(vfsMatches("c:\\game\\a?.txt", "C:/Game/ab.txt"));
    try std.testing.expect(!vfsMatches("C:/Game/*.pak", "C:/Game/a.pak.bak"));
    try std.testing.expect(vfsMatches("*", "anything"));
    try std.testing.expect(vfsMatches("", ""));
    try std.testing.expect(!vfsMatches("C:/a", "C:/ab"));
}

/// What a native plugin's `start` gets with Salamander's host.
pub const NativeGuest = extern struct {
    wraith: salamander.AnyObject,
    owner: ?*salamander.Owner,
    render_queue: salamander.Queue,
    /// What the plugins it depends on offer.
    services: salamander.Slice(wraith_raw.Wraith_Plugin_Service),
};

/// A native plugin's `wraith_plugin` export. Only changes with `version`; the rest is `wraith.sal`.
pub const NativeEntry = extern struct {
    version: u32 = native_version,
    /// False if it didn't start. `stop` gets called either way.
    start: *const fn (host: salamander.Host, guest: NativeGuest) callconv(.c) bool,
    stop: *const fn () callconv(.c) void,
    /// What it offers for a [Service] trait, owned by it, or no table.
    service: *const fn (trait: salamander.String) callconv(.c) salamander.AnyObject,
};

pub const native_version: u32 = 2;

/// The kind that runs a plugin when its manifest doesn't say.
pub const default_provider = "native";

test "the maths types are tuft's, with its methods" {
    const a: wraith.Vec3 = .init(1, 0, 0);
    try std.testing.expect(a.cross(.unit_y).approxEql(.unit_z, 0));
    try std.testing.expectEqual(64, @sizeOf(wraith.Mat4));
    try std.testing.expect(wraith.Quat.identity.rotate(a).approxEql(a, 0));
}

test {
    std.testing.refAllDecls(@This());
}
