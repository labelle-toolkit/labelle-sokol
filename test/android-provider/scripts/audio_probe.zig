//! Open the real Android sink with silent PCM so acceptance can verify the
//! AAudio callback without making noise on the test device.
const audio = @import("backend_audio");

pub fn setup(_: anytype) void {
    var samples: [960]i16 = @splat(0);
    const sound = audio.uploadSound(.{
        .samples = &samples,
        .channels = 2,
        .sample_rate = 48000,
    }) catch return;
    audio.playSound(sound.slot_index);
}

const std = @import("std");
const window = @import("backend_window");
const android = @import("android");
extern "c" fn getenv(name: [*:0]const u8) ?[*:0]const u8;
var reported = false;

// Reports through `std.log`, which the generated Android root routes to logcat
// (tag `labelle`, labelle-assembler#767), so these lines double as a check that
// the routing works. The screenshot request needs nothing from this script:
// the generated callback loop polls it and captures through the backend.
const log = std.log.scoped(.provider_probe);

pub fn tick(_: anytype, _: f32) void {
    if (!reported and android.aaudio.framesMixed() > 0) {
        reported = true;
        log.info("android: AAudio started (shared callback frames > 0)", .{});
        log.info("sokol surface init: {d}x{d}", .{ window.width(), window.height() });
        for ([_][:0]const u8{ "LABELLE_SCENE", "LABELLE_SCREENSHOT_PATH", "LABELLE_SCREENSHOT_AFTER_SEC" }) |name| {
            if (getenv(name)) |value| {
                log.info("android: {s}={s} (observed environment)", .{ name, std.mem.span(value) });
            }
        }
    }
}
