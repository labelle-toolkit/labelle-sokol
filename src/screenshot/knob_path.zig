//! Where an Android `LABELLE_SCREENSHOT_PATH` capture lands
//! (labelle-assembler#767).
//!
//! `labelle run --platform=android --screenshot=shot` hands the raw value to
//! the app as a launch-intent extra. The process's working directory is `/`,
//! so a RELATIVE name must be resolved against the activity's own internal
//! data dir (`/data/data/<package>/files`): the one place a NativeActivity can
//! always write, and the place `run-as <package> cat` reads back. An ABSOLUTE
//! path is taken verbatim; the caller chose exactly where it goes.
//!
//! Same policy as the bgfx Android template (labelle-assembler#737), including
//! the confinement check, so both backends treat the knob the same way. Pure
//! std, so the tests run on the host (`zig build test`).
const std = @import("std");

/// Does a RELATIVE knob path escape the directory it is resolved against?
///
/// Without this check `../shared_prefs/state` resolves to a real, writable
/// file OUTSIDE the capture area and the screenshot clobbers it. The knob is
/// a verification aid; it must not be a way to overwrite an arbitrary
/// app-private file.
///
/// Reported as escaping:
///   * empty, or absolute (`/...`): an absolute path is handled by the caller;
///   * any path whose `..` components walk at or above the base dir;
///   * a path that resolves to the base dir itself (`.`, `a/..`): it names a
///     directory, not a capture file.
///
/// `.` and empty components (`a//b`) are ignored, as the kernel ignores them.
pub fn relativeKnobPathEscapes(rel: []const u8) bool {
    if (rel.len == 0 or rel[0] == '/') return true;
    var depth: usize = 0;
    var parts = std.mem.splitScalar(u8, rel, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            if (depth == 0) return true;
            depth -= 1;
            continue;
        }
        depth += 1;
    }
    // depth 0 means the path resolved back to the base directory itself.
    return depth == 0;
}

/// Why `resolve` refused a knob value. Each one degrades to "no screenshot",
/// never to a crash or to a write somewhere else.
pub const Error = error{
    /// The value was empty.
    Empty,
    /// A relative value walks out of (or back onto) the base dir.
    Escapes,
    /// A relative value, but there is no base dir to resolve it against.
    NoBaseDir,
    /// The resolved path does not fit `buf` (with its NUL).
    TooLong,
};

/// Resolve `raw` into a NUL-terminated path inside `buf`.
///
/// Absolute → verbatim. Relative → `<base_dir>/<raw>`, after the confinement
/// check above.
pub fn resolve(buf: []u8, base_dir: ?[]const u8, raw: []const u8) Error![:0]const u8 {
    if (raw.len == 0) return error.Empty;
    if (raw[0] == '/') return terminate(buf, std.fmt.bufPrint(buf[0..buf.len -| 1], "{s}", .{raw}));
    if (relativeKnobPathEscapes(raw)) return error.Escapes;
    const dir = base_dir orelse return error.NoBaseDir;
    if (dir.len == 0) return error.NoBaseDir;
    // A trailing `/` on the base dir would otherwise produce `files//shot`.
    const trimmed = std.mem.trimEnd(u8, dir, "/");
    return terminate(buf, std.fmt.bufPrint(buf[0..buf.len -| 1], "{s}/{s}", .{ trimmed, raw }));
}

/// `std.fmt.bufPrint` into all but the last byte, then NUL-terminate. Spelled
/// out (rather than a sentinel print) because the helper's name differs
/// between the Zig versions this backend builds with.
fn terminate(buf: []u8, printed: std.fmt.BufPrintError![]u8) Error![:0]const u8 {
    const s = printed catch return error.TooLong;
    if (buf.len == 0) return error.TooLong;
    buf[s.len] = 0;
    return buf[0..s.len :0];
}

const testing = std.testing;

test "relativeKnobPathEscapes confines a relative screenshot knob to its base dir" {
    try testing.expect(relativeKnobPathEscapes("../shared_prefs/state"));
    try testing.expect(relativeKnobPathEscapes(".."));
    try testing.expect(relativeKnobPathEscapes("a/../../b"));
    try testing.expect(relativeKnobPathEscapes("./.././x"));
    try testing.expect(relativeKnobPathEscapes("/data/local/tmp/shot.bmp"));
    try testing.expect(relativeKnobPathEscapes(""));
    try testing.expect(relativeKnobPathEscapes("."));
    try testing.expect(relativeKnobPathEscapes("a/.."));
    try testing.expect(!relativeKnobPathEscapes("shot"));
    try testing.expect(!relativeKnobPathEscapes("sub/dir/shot.bmp"));
    try testing.expect(!relativeKnobPathEscapes("./shot.bmp"));
    try testing.expect(!relativeKnobPathEscapes("a//b"));
    try testing.expect(!relativeKnobPathEscapes("a/../b"));
    try testing.expect(!relativeKnobPathEscapes("..shot"));
}

test "resolve: absolute paths are taken verbatim" {
    var buf: [128]u8 = undefined;
    const got = try resolve(&buf, "/data/data/x/files", "/data/data/x/files/provider-capture.bmp");
    try testing.expectEqualStrings("/data/data/x/files/provider-capture.bmp", got);
    // No base dir is needed for an absolute path.
    try testing.expectEqualStrings("/sdcard/shot.png", try resolve(&buf, null, "/sdcard/shot.png"));
}

test "resolve: relative names land in the base dir" {
    var buf: [128]u8 = undefined;
    try testing.expectEqualStrings("/data/data/x/files/shot", try resolve(&buf, "/data/data/x/files", "shot"));
    try testing.expectEqualStrings("/data/data/x/files/sub/shot.bmp", try resolve(&buf, "/data/data/x/files/", "sub/shot.bmp"));
    const z = try resolve(&buf, "/d", "s");
    try testing.expectEqual(@as(u8, 0), z.ptr[z.len]);
}

test "resolve: refusals degrade to no screenshot" {
    var buf: [16]u8 = undefined;
    try testing.expectError(error.Empty, resolve(&buf, "/d", ""));
    try testing.expectError(error.Escapes, resolve(&buf, "/d", "../shared_prefs/state"));
    try testing.expectError(error.NoBaseDir, resolve(&buf, null, "shot"));
    try testing.expectError(error.NoBaseDir, resolve(&buf, "", "shot"));
    try testing.expectError(error.TooLong, resolve(&buf, "/data/data/x/files", "shot"));
    try testing.expectError(error.TooLong, resolve(&buf, null, "/0123456789abcdef"));
    // Exactly fits: 15 bytes + NUL.
    try testing.expectEqualStrings("/0123456789abcd", try resolve(&buf, null, "/0123456789abcd"));
}
