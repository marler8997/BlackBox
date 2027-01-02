//! Screen capture, through Windows.Graphics.Capture.

const Size = struct { width: u32, height: u32 };

/// A monitor that's on: what listing them gives. The rest takes more calls, so it's asked for.
pub const Monitor = struct {
    handle: win32.HMONITOR,
    /// The "main display" of Windows' settings.
    main: bool,
    gpu: video.Gpu.Id,
    /// Like "\\.\DISPLAY1".
    gdi_name_buf: [32]u16,
    id_buf: [128]u16,

    /// Windows' id for it, which it keeps when it's unplugged and plugged back in.
    pub fn id(m: *const Monitor) []const u16 {
        return std.mem.sliceTo(&m.id_buf, 0);
    }

    fn gdiName(m: *const Monitor) []const u16 {
        return std.mem.sliceTo(&m.gdi_name_buf, 0);
    }

    pub const Iterator = struct {
        factory: *win32.IDXGIFactory1,
        adapter: ?*win32.IDXGIAdapter1 = null,
        adapter_index: u32 = 0,
        output_index: u32 = 0,

        const listing = "Listing the screens";

        pub fn init(p: *Problem) error{Failed}!Iterator {
            var factory: *win32.IDXGIFactory1 = undefined;
            try check(p, win32.CreateDXGIFactory1(win32.IID_IDXGIFactory1, @ptrCast(&factory)), listing);
            return .{ .factory = factory };
        }

        pub fn deinit(it: *Iterator) void {
            if (it.adapter) |a| _ = a.IUnknown.Release();
            _ = it.factory.IUnknown.Release();
            it.* = undefined;
        }

        pub fn next(it: *Iterator, p: *Problem) error{Failed}!?Monitor {
            while (true) {
                const adapter = it.adapter orelse {
                    var adapter: *win32.IDXGIAdapter1 = undefined;
                    const hr = it.factory.EnumAdapters1(it.adapter_index, &adapter);
                    if (hr == win32.DXGI_ERROR_NOT_FOUND) return null;
                    try check(p, hr, listing);
                    it.adapter = adapter;
                    it.adapter_index += 1;
                    it.output_index = 0;
                    continue;
                };
                var output: *win32.IDXGIOutput = undefined;
                const hr = adapter.IDXGIAdapter.EnumOutputs(it.output_index, &output);
                if (hr == win32.DXGI_ERROR_NOT_FOUND) {
                    _ = adapter.IUnknown.Release();
                    it.adapter = null;
                    continue;
                }
                try check(p, hr, listing);
                defer _ = output.IUnknown.Release();
                it.output_index += 1;
                var desc: win32.DXGI_OUTPUT_DESC = undefined;
                try check(p, output.GetDesc(&desc), listing);
                if (desc.AttachedToDesktop == 0) continue;
                var adapter_desc: win32.DXGI_ADAPTER_DESC = undefined;
                try check(p, adapter.IDXGIAdapter.GetDesc(&adapter_desc), listing);
                return .{
                    .handle = desc.Monitor.?,
                    // Windows places the others around it.
                    .main = desc.DesktopCoordinates.left == 0 and desc.DesktopCoordinates.top == 0,
                    .gpu = .{ .luid = adapter_desc.AdapterLuid, .vendor = adapter_desc.VendorId },
                    .gdi_name_buf = desc.DeviceName,
                    .id_buf = try readId(&desc.DeviceName, p),
                };
            }
        }

        /// The first monitor's that's on: an output has more when they're set to show the same.
        fn readId(gdi_name: *const [32]u16, p: *Problem) error{Failed}![128]u16 {
            var index: u32 = 0;
            while (true) : (index += 1) {
                var device: win32.DISPLAY_DEVICEW = undefined;
                device.cb = @sizeOf(win32.DISPLAY_DEVICEW);
                if (0 == win32.EnumDisplayDevicesW(@ptrCast(gdi_name), index, &device, win32.EDD_GET_DEVICE_INTERFACE_NAME)) {
                    // It doesn't say why: there are no more.
                    p.* = .{ .call = .{ .what = "Finding a screen's id", .hr = win32.DXGI_ERROR_NOT_FOUND } };
                    return error.Failed;
                }
                if (device.StateFlags & win32.DISPLAY_DEVICE_ACTIVE != 0) return device.DeviceID;
            }
        }
    };

    fn find(want: []const u16, p: *Problem) error{Failed}!Monitor {
        var it: Iterator = try .init(p);
        defer it.deinit();
        while (try it.next(p)) |m| if (std.mem.eql(u16, m.id(), want)) return m;
        p.* = .screen_gone;
        return error.Failed;
    }

    fn size(m: *const Monitor, p: *Problem) error{Failed}!Size {
        var mode: win32.DEVMODEW = undefined;
        mode.dmSize = @sizeOf(win32.DEVMODEW);
        mode.dmDriverExtra = 0;
        if (0 == win32.EnumDisplaySettingsW(@ptrCast(&m.gdi_name_buf), win32.ENUM_CURRENT_SETTINGS, &mode)) {
            p.* = .screen_gone;
            return error.Failed;
        }
        return .{ .width = mode.dmPelsWidth, .height = mode.dmPelsHeight };
    }

    pub const Details = struct {
        /// From the monitor itself, may be empty.
        name_buf: [64]u16,
        /// Hertz: the fastest it goes, if its rate is dynamic.
        refresh: win32.DISPLAYCONFIG_RATIONAL,

        pub fn name(d: *const Details) []const u16 {
            return std.mem.sliceTo(&d.name_buf, 0);
        }
    };

    /// Allocates: Windows only gives these for every monitor at once. Nothing stays allocated.
    pub fn details(m: *const Monitor, gpa: std.mem.Allocator, p: *Problem) error{Failed}!Details {
        const reading = "Reading a screen's details";
        var paths: []win32.DISPLAYCONFIG_PATH_INFO = &.{};
        defer gpa.free(paths);
        var modes: []win32.DISPLAYCONFIG_MODE_INFO = &.{};
        defer gpa.free(modes);
        var path_count: u32 = 0;
        var flags: win32.QUERY_DISPLAY_CONFIG_FLAGS = .{ .ONLY_ACTIVE_PATHS = 1, .VIRTUAL_REFRESH_RATE_AWARE = 1 };
        while (true) {
            var mode_count: u32 = 0;
            const sizes_err = win32.GetDisplayConfigBufferSizes(flags, &path_count, &mode_count);
            if (sizes_err == .ERROR_INVALID_PARAMETER and flags.VIRTUAL_REFRESH_RATE_AWARE == 1) {
                // Windows 10 doesn't know it, and has no dynamic refresh rates.
                flags.VIRTUAL_REFRESH_RATE_AWARE = 0;
                continue;
            }
            try checkWin32(p, sizes_err, reading);
            paths = gpa.realloc(paths, path_count) catch @panic("out of memory");
            modes = gpa.realloc(modes, mode_count) catch @panic("out of memory");
            switch (win32.QueryDisplayConfig(flags, &path_count, paths.ptr, &mode_count, modes.ptr, null)) {
                .ERROR_INSUFFICIENT_BUFFER => {}, // one was plugged in between the two calls
                else => |err| {
                    try checkWin32(p, err, reading);
                    break;
                },
            }
        }
        for (paths[0..path_count]) |path| {
            var target: win32.DISPLAYCONFIG_TARGET_DEVICE_NAME = undefined;
            target.header = .{ .type = .GET_TARGET_NAME, .size = @sizeOf(@TypeOf(target)), .adapterId = path.targetInfo.adapterId, .id = path.targetInfo.id };
            try checkWin32(p, @fromBackingInt(@as(u32, @bitCast(win32.DisplayConfigGetDeviceInfo(&target.header)))), reading);
            if (!std.mem.eql(u16, std.mem.sliceTo(&target.monitorDevicePath, 0), m.id())) continue;
            return .{
                .name_buf = target.monitorFriendlyDeviceName,
                .refresh = modes[path.targetInfo.Anonymous.modeInfoIdx].Anonymous.targetMode.targetVideoSignalInfo.vSyncFreq,
            };
        }
        p.* = .screen_gone;
        return error.Failed;
    }
};

test Monitor {
    var p: Problem = undefined;
    errdefer std.debug.print("{f}\n", .{p});
    var it: Monitor.Iterator = try .init(&p);
    defer it.deinit();
    var count: u32 = 0;
    var main_count: u32 = 0;
    while (try it.next(&p)) |m| {
        count += 1;
        if (m.main) main_count += 1;
        _ = try m.details(std.testing.allocator, &p);
        try std.testing.expectEqual(m.handle, (try Monitor.find(m.id(), &p)).handle);
    }
    // No desktop, as when run by a service.
    if (count == 0) return error.SkipZigTest;
    try std.testing.expectEqual(1, main_count);
}

/// Writes the monitors, and the GPU that drives each. For `blackbox screens`.
pub fn probe(gpa: std.mem.Allocator, w: *std.Io.Writer, p: *Problem) error{ WriteFailed, Failed }!void {
    var it: Monitor.Iterator = try .init(p);
    defer it.deinit();
    var count: u32 = 0;
    while (try it.next(p)) |m| : (count += 1) {
        const size = try m.size(p);
        const details = try m.details(gpa, p);
        try w.print("{f}: {f}, {d}x{d}", .{ std.unicode.fmtUtf16Le(m.gdiName()), std.unicode.fmtUtf16Le(details.name()), size.width, size.height });
        // Some virtual monitors don't say.
        if (details.refresh.Denominator != 0)
            try w.print(", {d:.2} Hz", .{@as(f64, @floatFromInt(details.refresh.Numerator)) / @as(f64, @floatFromInt(details.refresh.Denominator))});
        var gpu_buf: [video.max_adapter_name]u8 = undefined;
        try w.print("\n  {f}\n  on {s}\n", .{ std.unicode.fmtUtf16Le(m.id()), video.adapterName(.{ .luid = m.gpu.luid }, &gpu_buf) });
    }
    if (count == 0) try w.writeAll("no screens\n");
}

/// A window someone would pick to record.
pub const Window = struct {
    handle: win32.HWND,
    /// Cut to fit: it's to tell windows apart in a list.
    title_buf: [256]u16,
    title_len: usize,

    pub fn title(w: *const Window) []const u16 {
        return w.title_buf[0..w.title_len];
    }

    /// Calls `each` with the context and each window (only valid during the call), the front one
    /// first. Not an iterator: going from one window to the next can loop forever or reach a
    /// closed one, as other programs open and close theirs.
    pub fn forEach(comptime E: type, p: *Problem, context: anytype, comptime each: fn (@TypeOf(context), *const Window) E!void) (E || error{Failed})!void {
        const State = struct {
            p: *Problem,
            context: @TypeOf(context),
            result: (E || error{Failed})!void = {},

            fn onWindow(handle: win32.HWND, lparam: win32.LPARAM) callconv(.winapi) win32.BOOL {
                const state: *@This() = @ptrFromInt(@as(usize, @bitCast(lparam)));
                state.result = state.visit(handle);
                return if (state.result) |_| 1 else |_| 0;
            }

            fn visit(state: *@This(), handle: win32.HWND) (E || error{Failed})!void {
                const window = try read(handle, state.p) orelse return;
                try each(state.context, &window);
            }
        };
        var state: State = .{ .p = p, .context = context };
        const ok = win32.EnumWindows(State.onWindow, @bitCast(@intFromPtr(&state)));
        try state.result;
        if (0 == ok) try checkWin32(p, win32.GetLastError(), listing);
    }

    const listing = "Listing the windows";

    /// Null if it's not one to pick, or has closed.
    fn read(handle: win32.HWND, p: *Problem) error{Failed}!?Window {
        if (0 == win32.IsWindowVisible(handle) or handle == win32.GetShellWindow()) return null;
        const style: win32.WINDOW_EX_STYLE = @bitCast(win32.GetWindowLongW(handle, win32.GWL_EXSTYLE));
        // Its app wants it in the taskbar, whatever else it is.
        if (style.APPWINDOW == 0 and (style.TOOLWINDOW == 1 or win32.GetWindow(handle, win32.GW_OWNER) != null)) return null;
        var window: Window = .{ .handle = handle, .title_buf = undefined, .title_len = 0 };
        // Unlike GetWindowText, doesn't wait for a window that's hung.
        window.title_len = @intCast(win32.InternalGetWindowText(handle, @ptrCast(&window.title_buf), window.title_buf.len));
        if (window.title_len == 0) return null;
        // Visible, but not shown: on another virtual desktop, or a suspended app's.
        var cloaked: u32 = 0;
        {
            const hr = win32.DwmGetWindowAttribute(handle, win32.DWMWA_CLOAKED, &cloaked, @sizeOf(u32));
            if (hr == win32.E_HANDLE) return null;
            try check(p, hr, listing);
        }
        if (cloaked != 0) return null;
        var affinity: u32 = undefined;
        if (0 == win32.GetWindowDisplayAffinity(handle, &affinity)) switch (win32.GetLastError()) {
            .ERROR_INVALID_WINDOW_HANDLE => return null,
            else => |err| try checkWin32(p, err, listing),
        };
        // Excluded from capture.
        if (affinity != @backingInt(win32.WDA_NONE)) return null;
        return window;
    }
};

test Window {
    const Test = struct {
        title: [:0]const u16,
        ex_style: win32.WINDOW_EX_STYLE = .{},
        visible: bool = true,
        excluded: bool = false,
        listed: bool = false,

        const cases = [_]@This(){
            .{ .title = win32.L("Plain"), .listed = true },
            .{ .title = &@as([300:0]u16, @splat('x')), .listed = true },
            .{ .title = win32.L("") },
            .{ .title = win32.L("Hidden"), .visible = false },
            .{ .title = win32.L("Tool"), .ex_style = .{ .TOOLWINDOW = 1 } },
            .{ .title = win32.L("Excluded"), .excluded = true },
        };
    };
    const cases = Test.cases;
    var windows: [cases.len]win32.HWND = undefined;
    for (&windows, cases) |*window, case| {
        var ex_style = case.ex_style;
        // Never in front or in the taskbar, and off the screen.
        ex_style.NOACTIVATE = 1;
        window.* = win32.CreateWindowExW(ex_style, win32.L("Static"), case.title, .{ .POPUP = 1, .VISIBLE = @intFromBool(case.visible) }, -32000, -32000, 10, 10, null, null, null, null) orelse
            win32.panicWin32("CreateWindowEx(test)", win32.GetLastError());
        if (case.excluded and 0 == win32.SetWindowDisplayAffinity(window.*, win32.WDA_EXCLUDEFROMCAPTURE)) win32.panicWin32("SetWindowDisplayAffinity", win32.GetLastError());
    }
    defer for (windows) |window| if (0 == win32.DestroyWindow(window)) win32.panicWin32("DestroyWindow(test)", win32.GetLastError());

    const Seen = struct {
        windows: *const [Test.cases.len]win32.HWND,
        count: [Test.cases.len]u32 = @splat(0),

        fn each(seen: *@This(), w: *const Window) error{TestUnexpectedResult}!void {
            const i = std.mem.findScalar(win32.HWND, seen.windows, w.handle) orelse return;
            seen.count[i] += 1;
            const full = Test.cases[i].title;
            try std.testing.expect(std.mem.eql(u16, full[0..@min(full.len, w.title_buf.len - 1)], w.title()));
        }
    };
    var seen: Seen = .{ .windows = &windows };
    var p: Problem = undefined;
    errdefer std.debug.print("{f}\n", .{p});
    try Window.forEach(error{TestUnexpectedResult}, &p, &seen, Seen.each);
    for (cases, seen.count) |case, count| try std.testing.expectEqual(@intFromBool(case.listed), count);

    // `each` can stop it.
    const Stop = struct {
        fn each(calls: *u32, _: *const Window) error{Enough}!void {
            calls.* += 1;
            return error.Enough;
        }
    };
    var calls: u32 = 0;
    try std.testing.expectError(error.Enough, Window.forEach(error{Enough}, &p, &calls, Stop.each));
    try std.testing.expectEqual(1, calls);
}

/// Writes the windows that can be picked. For `blackbox windows`.
pub fn probeWindows(w: *std.Io.Writer, p: *Problem) error{ WriteFailed, Failed }!void {
    const Lines = struct {
        w: *std.Io.Writer,
        count: u32 = 0,

        fn each(lines: *@This(), window: *const Window) error{WriteFailed}!void {
            lines.count += 1;
            const note = if (win32.IsIconic(window.handle) != 0) " (minimized)" else "";
            try lines.w.print("{f}{s}\n", .{ std.unicode.fmtUtf16Le(window.title()), note });
        }
    };
    var lines: Lines = .{ .w = w };
    try Window.forEach(error{WriteFailed}, p, &lines, Lines.each);
    if (lines.count == 0) try w.writeAll("no windows\n");
}

fn checkWin32(p: *Problem, err: win32.WIN32_ERROR, what: []const u8) error{Failed}!void {
    if (err == .NO_ERROR) return;
    // HRESULT_FROM_WIN32
    return check(p, .fromInt(0x80070000 | @backingInt(err)), what);
}

/// Captures a monitor for `c`, on its thread. Returns when stopped (stop_event), or fails.
/// Pictures are only converted and encoded while there's a recorder, and the last is always kept:
/// a recording may start long after the screen last changed.
pub fn capture(c: *video.Capture, id: []const u16, p: *Problem) error{Failed}!void {
    const monitor: Monitor = try .find(id, p);
    const refresh = (try monitor.details(c.gpa, p)).refresh;
    var maybe_gpu: ?video.Gpu = null;
    defer if (maybe_gpu) |*g| g.deinit();
    var encoder: video.Encoder = try .create(c.gpa, monitor.gpu, &maybe_gpu, p);
    defer encoder.destroy();
    const gpu = if (maybe_gpu) |*g| g else {
        p.* = .no_gpu_encoder;
        return error.Failed;
    };
    const interval: FrameInterval = .of(refresh);
    var session: Session = try .start(c.gpa, gpu, monitor.handle, interval.least, p);
    defer session.deinit();

    const size: Size = .{ .width = std.mem.alignForward(u32, session.size.width, 2), .height = std.mem.alignForward(u32, session.size.height, 2) };
    const format: video.VideoFormat = .{
        .subtype = win32.MFVideoFormat_NV12,
        .width = size.width,
        .height = size.height,
        .fps_num = interval.fps_num,
        .fps_den = interval.fps_den,
    };
    encoder.start(format, p) catch {
        switch (p.*) {
            .call => |call| p.* = .{ .screen_encoder = .{ .width = size.width, .height = size.height, .call = call } },
            else => {},
        }
        return error.Failed;
    };
    c.novideo = try video.makeNoVideo(c.gpa, monitor.gpu, format, p);
    var frames: FrameMaker = try .init(gpu.device, size, p);
    defer frames.deinit();
    // A screen that changes little can have a frame a second: a keyframe (400 KB at 4K) at every
    // other one would be most of the file.
    var sink: video.RecorderSink = .{ .c = c, .keyframes = .{ .interval = 100_000_000 } };
    try captureFrames(c, encoder.liveStatus(format, true), &session, &encoder, &frames, &sink, interval, p);
}

fn captureFrames(
    c: *video.Capture,
    live: bb.SourceStatus.VideoLive,
    session: *Session,
    encoder: *video.Encoder,
    frames: *FrameMaker,
    sink: *video.RecorderSink,
    interval: FrameInterval,
    p: *Problem,
) error{Failed}!void {
    const started = record.qpc100ns();
    var picture: ?Session.Picture = null;
    defer if (picture) |pic| pic.release();
    var first_time: i64 = undefined;
    var pace: Pace = .{ .interval = interval };
    var recording = false;
    defer if (recording) keepDisplayOn(false);
    var ending = false;
    const handles = [_]?win32.HANDLE{ c.stop_event, c.wake_event, session.callback.event };
    while (true) {
        if (session.callback.closed.load(.acquire)) {
            p.* = .screen_gone;
            return error.Failed;
        }
        if (try session.newestPicture(p)) |new| {
            if (picture) |old| old.release() else {
                first_time = new.time;
                c.setState(.{ .live = live });
            }
            picture = new;
            pace.changed = true;
        }
        const recorder = sink.recorderState();
        if (recording != (recorder != .none)) {
            recording = !recording;
            keepDisplayOn(recording);
            // What it still holds is the last recording's.
            if (!recording) try encoder.drain(sink, p);
        }
        switch (recorder) {
            .waiting => |start| if (picture != null) pace.restart(@max(@as(i64, @intCast(start)), first_time)),
            .none, .recording => {},
        }
        var timeout: u32 = win32.INFINITE;
        if (picture) |*pic| {
            if (recording) {
                try sink.checkEncoder(p);
                const now: i64 = @intCast(record.qpc100ns());
                if (pace.due(now, pic.time) or (ending and pace.dueAtEnd(now))) try encodePicture(pic, frames, &pace, encoder, sink, p);
                timeout = pace.wait(@intCast(record.qpc100ns()));
            }
        } else {
            const waited_ms = (record.qpc100ns() - started) / 10_000;
            if (waited_ms >= first_picture_ms) {
                p.* = .{ .screen_no_picture = first_picture_ms / 1000 };
                return error.Failed;
            }
            timeout = @intCast(first_picture_ms - waited_ms);
        }
        if (ending) try sink.drainIfAsked(encoder, p);
        ending = false;
        switch (@backingInt(win32.WaitForMultipleObjects(handles.len, &handles, 0, timeout))) {
            0 => return, // stop_event
            1 => ending = c.drain_requested.load(.acquire), // wake_event
            2, @backingInt(win32.WAIT_TIMEOUT) => {},
            else => win32.panicWin32("WaitForMultipleObjects(screen)", win32.GetLastError()),
        }
    }
}

/// Windows gives a picture as soon as a capture starts, even of a screen that's still.
const first_picture_ms = 10_000;

fn encodePicture(picture: *const Session.Picture, frames: *FrameMaker, pace: *Pace, encoder: *video.Encoder, sink: *video.RecorderSink, p: *Problem) error{Failed}!void {
    const time = pace.frameTime(@intCast(record.qpc100ns()), picture.time);
    const taken = if (frames.make(picture)) |sample|
        try sink.encode(encoder, .{ .sample = sample, .time = time }, @intCast(encoder.frame_duration), p)
    else no_texture: {
        sink.dropped();
        break :no_texture false;
    };
    pace.encoded(time, taken);
}

/// While recording, the display doesn't turn off for want of input.
fn keepDisplayOn(on: bool) void {
    const state: win32.EXECUTION_STATE = .{ .DISPLAY_REQUIRED = @intFromBool(on), .CONTINUOUS = 1 };
    if (@as(u32, @bitCast(win32.SetThreadExecutionState(state))) == 0) win32.panicWin32("SetThreadExecutionState", win32.GetLastError());
}

/// How often a monitor's pictures are recorded: every refresh, or every second, third... on a
/// faster one, whichever is nearest 60 a second. A whole number of refreshes, so motion is even.
const FrameInterval = struct {
    fps_num: u32,
    fps_den: u32,
    /// Half a refresh less and more than it, as pictures don't come exactly on time. 100ns units.
    least: i64,
    most: i64,

    fn of(refresh: win32.DISPLAYCONFIG_RATIONAL) FrameInterval {
        // A monitor that doesn't say (some virtual ones).
        if (refresh.Numerator == 0 or refresh.Denominator == 0) return of(.{ .Numerator = 60, .Denominator = 1 });
        const num: u64 = refresh.Numerator;
        const den: u64 = refresh.Denominator;
        const refreshes = @max(1, (num + 30 * den) / (60 * den));
        return .{
            .fps_num = refresh.Numerator,
            .fps_den = @intCast(den * refreshes),
            .least = @intCast((2 * refreshes - 1) * den * 10_000_000 / (2 * num)),
            .most = @intCast((2 * refreshes + 1) * den * 10_000_000 / (2 * num)),
        };
    }
};

test FrameInterval {
    const Case = struct { refresh: [2]u32, fps: f64, least_ms: f64 };
    for ([_]Case{
        .{ .refresh = .{ 60, 1 }, .fps = 60, .least_ms = 8.33 },
        .{ .refresh = .{ 60_000, 1001 }, .fps = 59.94, .least_ms = 8.34 },
        .{ .refresh = .{ 30, 1 }, .fps = 30, .least_ms = 16.67 },
        .{ .refresh = .{ 75, 1 }, .fps = 75, .least_ms = 6.67 },
        .{ .refresh = .{ 120, 1 }, .fps = 60, .least_ms = 12.5 },
        .{ .refresh = .{ 144, 1 }, .fps = 72, .least_ms = 10.42 },
        .{ .refresh = .{ 165, 1 }, .fps = 55, .least_ms = 15.15 },
        .{ .refresh = .{ 0, 0 }, .fps = 60, .least_ms = 8.33 },
    }) |case| {
        const got: FrameInterval = .of(.{ .Numerator = case.refresh[0], .Denominator = case.refresh[1] });
        const fps = @as(f64, @floatFromInt(got.fps_num)) / @as(f64, @floatFromInt(got.fps_den));
        try std.testing.expectApproxEqAbs(case.fps, fps, 0.01);
        try std.testing.expectApproxEqAbs(case.least_ms, @as(f64, @floatFromInt(got.least)) / 10_000, 0.01);
    }
}

/// When to encode the screen's picture while recording, and as of when. Windows only gives one
/// when the screen changes, so the last is encoded again when it's been still for repeat_hns: a
/// file whose frame lasts longer may not show it, and the encoder holds on to frames until it
/// gets more. Times are QPC, 100ns units; a picture's can be a refresh or so ahead of now, as it's
/// when the screen shows it.
const Pace = struct {
    interval: FrameInterval,
    last: union(enum) {
        /// The last frame's time.
        frame: i64,
        /// None yet in this recording: the first's will be this.
        none: i64,
    } = .{ .none = 0 },
    /// The picture isn't the one last encoded, or the encoder didn't take it.
    changed: bool = false,

    const repeat_hns = 10_000_000;

    /// For a recording of the screen from `start` on. Its first frame is as of then, not now: the
    /// screen was there, and the file would show "NO VIDEO" up to it.
    fn restart(pace: *Pace, start: i64) void {
        pace.last = .{ .none = start };
    }

    fn due(pace: *const Pace, now: i64, picture_time: i64) bool {
        const last = switch (pace.last) {
            .frame => |time| time,
            .none => return true,
        };
        // One that came too soon is only encoded if the next, the one that's due, doesn't come.
        if (pace.changed) return picture_time - last >= pace.interval.least or now - last >= pace.interval.most;
        return now - last >= repeat_hns;
    }

    /// Whether a recording that ends now needs another frame, to show the screen to its end.
    fn dueAtEnd(pace: *const Pace, now: i64) bool {
        return switch (pace.last) {
            .frame => |last| pace.changed or last < now,
            .none => true,
        };
    }

    /// Always after the last frame's.
    fn frameTime(pace: *const Pace, now: i64, picture_time: i64) i64 {
        const last = switch (pace.last) {
            .frame => |time| time,
            .none => |start| return start,
        };
        return @max(last + 1, if (pace.changed) picture_time else now);
    }

    /// Not taken, a picture is tried again after the interval, whether or not it's new.
    fn encoded(pace: *Pace, time: i64, taken: bool) void {
        pace.last = .{ .frame = time };
        pace.changed = !taken;
    }

    /// Milliseconds until it's due, if no new picture comes.
    fn wait(pace: *const Pace, now: i64) u32 {
        const at = pace.last.frame + if (pace.changed) pace.interval.most else repeat_hns;
        return @intCast(@divTrunc(@max(0, at - now) + 9_999, 10_000));
    }
};

test Pace {
    const ms = 10_000;
    const interval: FrameInterval = .of(.{ .Numerator = 165, .Denominator = 1 });
    var pace: Pace = undefined;
    const start = 1000 * ms;
    var shown: i64 = undefined;
    // A 165 Hz monitor that changes at every refresh, its pictures on time or ahead: every third.
    for ([_]i64{ 0, 10 * ms }) |ahead| {
        pace = .{ .interval = interval };
        pace.restart(start);
        var times: [17]i64 = undefined;
        var count: usize = 0;
        for (0..50) |i| {
            const before = shown;
            shown = start + @divTrunc(@as(i64, @intCast(i)) * 10_000_000, 165);
            const now = shown - ahead;
            // Just before it comes, the last still waits for it.
            if (i > 0) try std.testing.expect(!pace.due(now - 1, before));
            pace.changed = true;
            if (!pace.due(now, shown)) continue;
            times[count] = pace.frameTime(now, shown);
            pace.encoded(times[count], true);
            count += 1;
        }
        try std.testing.expectEqual(17, count);
        for (times[0..16], times[1..17]) |from, to| try std.testing.expectApproxEqAbs(18.18, @as(f64, @floatFromInt(to - from)) / ms, 0.01);
    }

    // Still from then on: the last change, which came too soon, is encoded anyway.
    try std.testing.expect(pace.changed);
    const last = pace.last.frame;
    try std.testing.expect(!pace.due(last + 21 * ms, shown));
    try std.testing.expectEqual(1, pace.wait(last + 21 * ms));
    try std.testing.expect(pace.due(last + 22 * ms, shown));
    try std.testing.expectEqual(shown, pace.frameTime(last + 22 * ms, shown));
    pace.encoded(shown, true);

    // Then it's repeated, as of when it is.
    try std.testing.expect(!pace.due(shown + 999 * ms, shown));
    try std.testing.expectEqual(1, pace.wait(shown + 999 * ms));
    try std.testing.expect(pace.due(shown + 1000 * ms, shown));
    const repeated = pace.frameTime(shown + 1000 * ms, shown);
    try std.testing.expectEqual(shown + 1000 * ms, repeated);
    pace.encoded(repeated, true);

    // A change shown before that, but that came after, goes after it.
    pace.changed = true;
    try std.testing.expectEqual(repeated + 1, pace.frameTime(repeated + 1 * ms, repeated - 5 * ms));
    // The encoder didn't take it: again after the interval, not after a second.
    pace.encoded(repeated + 1, false);
    try std.testing.expect(pace.due(repeated + 22 * ms, repeated - 5 * ms));

    // Another recording, of a screen still since the last.
    pace.encoded(repeated + 2, true);
    pace.restart(repeated + 5000 * ms);
    try std.testing.expect(pace.due(repeated + 5001 * ms, shown));
    try std.testing.expectEqual(repeated + 5000 * ms, pace.frameTime(repeated + 5001 * ms, shown));
    // Not taken, its first frame is tried again after the interval too, and is still as of its start.
    const first = repeated + 5000 * ms;
    pace.encoded(first, false);
    try std.testing.expect(!pace.due(first + 21 * ms, shown));
    try std.testing.expectEqual(1, pace.wait(first + 21 * ms));
    try std.testing.expect(pace.due(first + 22 * ms, shown));
    try std.testing.expectEqual(first + 1, pace.frameTime(first + 22 * ms, shown));
    pace.encoded(first + 1, true);

    // It ends with a frame as of then, unless the last frame already goes past it.
    try std.testing.expect(pace.dueAtEnd(first + 1 * ms));
    pace.encoded(first + 20 * ms, true);
    try std.testing.expect(!pace.dueAtEnd(first + 10 * ms));
    pace.changed = true;
    try std.testing.expect(pace.dueAtEnd(first + 10 * ms));
}

const wgc = winrt.Windows.Graphics.Capture;
const d3d_interop = winrt.Windows.Graphics.DirectX.Direct3D11;

/// A monitor's capture by Windows.
const Session = struct {
    device: *win32.ID3D11Device,
    pool: *wgc.IDirect3D11CaptureFramePool,
    item: *wgc.IGraphicsCaptureItem,
    session: *wgc.IGraphicsCaptureSession,
    callback: *Callback,
    size: Size,
    /// Windows uses the same few textures again and again, so there's nothing to allocate for
    /// each picture. Replaced oldest first if it ever gives others.
    views: [texture_count]?View = @splat(null),
    oldest_view: usize = 0,

    const View = struct {
        texture: *win32.ID3D11Texture2D,
        view: *win32.ID3D11ShaderResourceView,

        fn release(v: View) void {
            _ = v.view.IUnknown.Release();
            _ = v.texture.IUnknown.Release();
        }
    };

    /// Textures for Windows to put pictures in: one we hold, one it's filling, and one more so it
    /// needn't wait for us to let go of ours.
    const texture_count = 3;

    fn start(gpa: std.mem.Allocator, gpu: *const video.Gpu, monitor: win32.HMONITOR, least_interval: i64, p: *Problem) error{Failed}!Session {
        const starting = "Starting the screen's capture";
        var interop: *win32.IGraphicsCaptureItemInterop = undefined;
        try activationFactory(wgc.GraphicsCaptureItem, win32.IID_IGraphicsCaptureItemInterop, @ptrCast(&interop), p);
        defer _ = interop.IUnknown.Release();
        var item: *wgc.IGraphicsCaptureItem = undefined;
        try check(p, interop.CreateForMonitor(monitor, wgc.IGraphicsCaptureItem.IID, @ptrCast(&item)), starting);
        errdefer _ = item.IUnknown.Release();
        var size: winrt.Windows.Graphics.SizeInt32 = undefined;
        try check(p, item.get_Size(&size), starting);

        var dxgi_device: *win32.IDXGIDevice = undefined;
        try check(p, gpu.device.IUnknown.QueryInterface(win32.IID_IDXGIDevice, @ptrCast(&dxgi_device)), starting);
        defer _ = dxgi_device.IUnknown.Release();
        var inspectable: *win32.IInspectable = undefined;
        try check(p, win32.CreateDirect3D11DeviceFromDXGIDevice(dxgi_device, &inspectable), starting);
        defer _ = inspectable.IUnknown.Release();
        var device: *d3d_interop.IDirect3DDevice = undefined;
        try check(p, inspectable.IUnknown.QueryInterface(d3d_interop.IDirect3DDevice.IID, @ptrCast(&device)), starting);
        defer _ = device.IUnknown.Release();

        var pools: *wgc.IDirect3D11CaptureFramePoolStatics2 = undefined;
        try activationFactory(wgc.Direct3D11CaptureFramePool, wgc.IDirect3D11CaptureFramePoolStatics2.IID, @ptrCast(&pools), p);
        defer _ = pools.IUnknown.Release();
        var pool: ?*wgc.IDirect3D11CaptureFramePool = null;
        try check(p, pools.CreateFreeThreaded(device, .B8G8R8A8UIntNormalized, texture_count, size, &pool), starting);
        errdefer closeAndRelease(&pool.?.IUnknown);
        var session: ?*wgc.IGraphicsCaptureSession = null;
        try check(p, pool.?.CreateCaptureSession(item, &session), starting);
        errdefer closeAndRelease(&session.?.IUnknown);

        // Windows 11 has these two. Without the first it draws a yellow border around the screen.
        if (try optional(wgc.IGraphicsCaptureSession3, &session.?.IUnknown, p)) |s| {
            defer _ = s.IUnknown.Release();
            try check(p, s.put_IsBorderRequired(false), "Turning off the capture's border");
        }
        if (try optional(wgc.IGraphicsCaptureSession5, &session.?.IUnknown, p)) |s| {
            defer _ = s.IUnknown.Release();
            try check(p, s.put_MinUpdateInterval(.{ .Duration = least_interval }), "Setting the capture's frame rate");
        }

        const callback = Callback.create(gpa);
        errdefer callback.release();
        // Its tokens are for removing it, but closing the capture does that.
        var token: winrt.Windows.Foundation.EventRegistrationToken = undefined;
        try check(p, item.add_Closed(&callback.on_closed, &token), starting);
        try check(p, pool.?.add_FrameArrived(&callback.on_frame, &token), starting);
        try check(p, session.?.StartCapture(), starting);
        return .{
            .device = gpu.device,
            .pool = pool.?,
            .item = item,
            .session = session.?,
            .callback = callback,
            .size = .{ .width = @intCast(size.Width), .height = @intCast(size.Height) },
        };
    }

    fn deinit(s: *Session) void {
        for (s.views) |view| if (view) |v| v.release();
        closeAndRelease(&s.session.IUnknown);
        closeAndRelease(&s.pool.IUnknown);
        _ = s.item.IUnknown.Release();
        s.callback.release();
        s.* = undefined;
    }

    /// What the screen shows. Release it when there's a newer one: until then, Windows doesn't
    /// draw on it.
    const Picture = struct {
        frame: *wgc.IDirect3D11CaptureFrame,
        /// The session's.
        view: *win32.ID3D11ShaderResourceView,
        size: Size,
        /// When the screen shows it: QPC, 100ns units.
        time: i64,

        fn release(pic: Picture) void {
            _ = pic.frame.IUnknown.Release();
        }
    };

    /// The newest picture since the last call, if there is one.
    fn newestPicture(s: *Session, p: *Problem) error{Failed}!?Picture {
        const reading = "Reading the screen's picture";
        var newest: ?*wgc.IDirect3D11CaptureFrame = null;
        errdefer if (newest) |f| {
            _ = f.IUnknown.Release();
        };
        while (true) {
            var next: ?*wgc.IDirect3D11CaptureFrame = null;
            try check(p, s.pool.TryGetNextFrame(&next), reading);
            if (next == null) break;
            if (newest) |f| _ = f.IUnknown.Release();
            newest = next;
        }
        const frame = newest orelse return null;
        var time: winrt.Windows.Foundation.TimeSpan = undefined;
        try check(p, frame.get_SystemRelativeTime(&time), reading);
        var size: winrt.Windows.Graphics.SizeInt32 = undefined;
        try check(p, frame.get_ContentSize(&size), reading);
        if (size.Width != s.size.width or size.Height != s.size.height) {
            p.* = .screen_resized;
            return error.Failed;
        }
        var surface: ?*d3d_interop.IDirect3DSurface = null;
        try check(p, frame.get_Surface(&surface), reading);
        defer _ = surface.?.IUnknown.Release();
        var access: *win32.IDirect3DDxgiInterfaceAccess = undefined;
        try check(p, surface.?.IUnknown.QueryInterface(win32.IID_IDirect3DDxgiInterfaceAccess, @ptrCast(&access)), reading);
        defer _ = access.IUnknown.Release();
        var texture: *win32.ID3D11Texture2D = undefined;
        try check(p, access.GetInterface(win32.IID_ID3D11Texture2D, @ptrCast(&texture)), reading);
        defer _ = texture.IUnknown.Release();
        return .{ .frame = frame, .view = try s.viewOf(texture, p), .size = s.size, .time = time.Duration };
    }

    fn viewOf(s: *Session, texture: *win32.ID3D11Texture2D, p: *Problem) error{Failed}!*win32.ID3D11ShaderResourceView {
        for (s.views) |view| if (view) |v| if (v.texture == texture) return v.view;
        var view: *win32.ID3D11ShaderResourceView = undefined;
        try check(p, s.device.CreateShaderResourceView(&texture.ID3D11Resource, null, &view), "Reading the screen's picture");
        _ = texture.IUnknown.AddRef();
        const slot = &s.views[s.oldest_view];
        if (slot.*) |old| old.release();
        slot.* = .{ .texture = texture, .view = view };
        s.oldest_view = (s.oldest_view + 1) % s.views.len;
        return view;
    }

    /// An interface older versions of Windows don't have.
    fn optional(comptime Interface: type, object: *const win32.IUnknown, p: *Problem) error{Failed}!?*Interface {
        var interface: *Interface = undefined;
        const hr = object.QueryInterface(Interface.IID, @ptrCast(&interface));
        if (hr == win32.E_NOINTERFACE) return null;
        try check(p, hr, "Setting up the screen's capture");
        return interface;
    }

    fn closeAndRelease(object: *const win32.IUnknown) void {
        defer _ = object.Release();
        var closable: *winrt.Windows.Foundation.IClosable = undefined;
        {
            const hr = object.QueryInterface(winrt.Windows.Foundation.IClosable.IID, @ptrCast(&closable));
            if (hr.failed) win32.panicHresult("QueryInterface(IClosable)", hr);
        }
        defer _ = closable.IUnknown.Release();
        const hr = closable.Close();
        if (hr.failed) win32.panicHresult("Closing a screen's capture", hr);
    }
};

fn activationFactory(comptime Class: type, iid: *const win32.Guid, out: **anyopaque, p: *Problem) error{Failed}!void {
    const loading = "Loading Windows' screen capture";
    const name = win32.L(Class.winrt_name);
    var header: win32.HSTRING_HEADER = undefined;
    var string: ?win32.HSTRING = null;
    try check(p, win32.WindowsCreateStringReference(name, name.len, &header, &string), loading);
    try check(p, win32.RoGetActivationFactory(string, iid, out), loading);
}

/// Windows calls it, on its own threads, when there's a new picture and when the monitor goes.
/// Reference counted, as it may still be calling when the capture has been closed.
const Callback = struct {
    on_frame: FrameHandler = .{ .vtable = &frame_vtable },
    on_closed: ClosedHandler = .{ .vtable = &closed_vtable },
    refs: std.atomic.Value(u32) = .init(1),
    gpa: std.mem.Allocator,
    /// Set for either (auto-reset).
    event: win32.HANDLE,
    closed: std.atomic.Value(bool) = .init(false),

    const TypedEventHandler = winrt.Windows.Foundation.TypedEventHandler;
    const FrameHandler = TypedEventHandler(wgc.Direct3D11CaptureFramePool, win32.IInspectable);
    const ClosedHandler = TypedEventHandler(wgc.GraphicsCaptureItem, win32.IInspectable);

    const frame_vtable: FrameHandler.VTable = .{ .base = Unknown("on_frame").vtable, .Invoke = frameArrived };
    const closed_vtable: ClosedHandler.VTable = .{ .base = Unknown("on_closed").vtable, .Invoke = itemClosed };

    fn create(gpa: std.mem.Allocator) *Callback {
        const cb = gpa.create(Callback) catch @panic("out of memory");
        cb.* = .{ .gpa = gpa, .event = video.createEvent(false) };
        return cb;
    }

    fn release(cb: *Callback) void {
        if (cb.refs.fetchSub(1, .acq_rel) != 1) return;
        win32.closeHandle(cb.event);
        cb.gpa.destroy(cb);
    }

    fn frameArrived(self: *const FrameHandler, _: winrt.runtime.Abi(wgc.Direct3D11CaptureFramePool), _: ?*win32.IInspectable) callconv(.winapi) win32.HRESULT {
        const cb: *Callback = @constCast(@fieldParentPtr("on_frame", self));
        if (0 == win32.SetEvent(cb.event)) win32.panicWin32("SetEvent(screen picture)", win32.GetLastError());
        return win32.S_OK;
    }

    fn itemClosed(self: *const ClosedHandler, _: winrt.runtime.Abi(wgc.GraphicsCaptureItem), _: ?*win32.IInspectable) callconv(.winapi) win32.HRESULT {
        const cb: *Callback = @constCast(@fieldParentPtr("on_closed", self));
        cb.closed.store(true, .release);
        if (0 == win32.SetEvent(cb.event)) win32.panicWin32("SetEvent(screen closed)", win32.GetLastError());
        return win32.S_OK;
    }

    /// IUnknown for the handler that's `field`.
    fn Unknown(comptime field: []const u8) type {
        return struct {
            const Handler = @FieldType(Callback, field);
            const vtable: win32.IUnknown.VTable = .{ .QueryInterface = queryInterface, .AddRef = addRef, .Release = releaseCom };

            fn of(self: *const win32.IUnknown) *Callback {
                const handler: *const Handler = @ptrCast(self);
                return @constCast(@as(*const Callback, @alignCast(@fieldParentPtr(field, handler))));
            }

            fn queryInterface(self: *const win32.IUnknown, riid: *const win32.Guid, out: **anyopaque) callconv(.winapi) win32.HRESULT {
                // Agile: any thread may call it, so Windows needn't marshal its calls.
                for ([_]*const win32.Guid{ win32.IID_IUnknown, win32.IID_IAgileObject, Handler.IID }) |iid| {
                    if (!std.mem.eql(u8, &riid.Bytes, &iid.Bytes)) continue;
                    _ = of(self).refs.fetchAdd(1, .monotonic);
                    out.* = @ptrCast(@constCast(self));
                    return win32.S_OK;
                }
                // COM's rule: no interface, null.
                @as(*?*anyopaque, @ptrCast(out)).* = null;
                return win32.E_NOINTERFACE;
            }

            fn addRef(self: *const win32.IUnknown) callconv(.winapi) u32 {
                return of(self).refs.fetchAdd(1, .monotonic) + 1;
            }

            fn releaseCom(self: *const win32.IUnknown) callconv(.winapi) u32 {
                const cb = of(self);
                const left = cb.refs.load(.monotonic) - 1;
                cb.release();
                return left;
            }
        };
    }
};

/// Makes the encoder's frames of pictures.
const FrameMaker = struct {
    converter: Converter,
    context: *win32.ID3D11DeviceContext,
    /// The encoder uses the context from its own threads: this keeps it out between our calls.
    lock: *win32.ID3D11Multithread,
    frames: [frame_count]Frame,

    /// Encoders hold up to 6 (Microsoft's DX12 one).
    const frame_count = 8;

    const Frame = struct {
        texture: Nv12Texture,
        sample: *win32.IMFSample,

        fn init(device: *win32.ID3D11Device, size: Size, p: *Problem) error{Failed}!Frame {
            const making = "Making a frame for the encoder";
            var texture: Nv12Texture = try .init(device, size, p);
            errdefer texture.deinit();
            var buffer: ?*win32.IMFMediaBuffer = null;
            try check(p, win32.MFCreateDXGISurfaceBuffer(win32.IID_ID3D11Texture2D, &texture.texture.IUnknown, 0, 0, &buffer), making);
            defer _ = buffer.?.IUnknown.Release();
            var len: u32 = 0;
            try check(p, buffer.?.GetMaxLength(&len), making);
            try check(p, buffer.?.SetCurrentLength(len), making);
            var sample: ?*win32.IMFSample = null;
            try check(p, win32.MFCreateSample(&sample), making);
            errdefer _ = sample.?.IUnknown.Release();
            try check(p, sample.?.AddBuffer(buffer), making);
            return .{ .texture = texture, .sample = sample.? };
        }

        fn deinit(f: *Frame) void {
            _ = f.sample.IUnknown.Release();
            f.texture.deinit();
        }

        /// The encoder keeps a reference for as long as it reads the frame.
        fn isFree(f: *const Frame) bool {
            _ = f.sample.IUnknown.AddRef();
            return f.sample.IUnknown.Release() == 1;
        }
    };

    fn init(device: *win32.ID3D11Device, size: Size, p: *Problem) error{Failed}!FrameMaker {
        var converter: Converter = try .init(device, p);
        errdefer converter.deinit();
        var immediate: ?*win32.ID3D11DeviceContext = null;
        device.GetImmediateContext(&immediate);
        const context = immediate.?;
        errdefer _ = context.IUnknown.Release();
        var lock: *win32.ID3D11Multithread = undefined;
        try check(p, context.IUnknown.QueryInterface(win32.IID_ID3D11Multithread, @ptrCast(&lock)), "Opening the GPU");
        errdefer _ = lock.IUnknown.Release();
        var frames: [frame_count]Frame = undefined;
        var made: usize = 0;
        errdefer for (frames[0..made]) |*f| f.deinit();
        while (made < frame_count) : (made += 1) frames[made] = try .init(device, size, p);
        return .{ .converter = converter, .context = context, .lock = lock, .frames = frames };
    }

    fn deinit(m: *FrameMaker) void {
        for (&m.frames) |*f| f.deinit();
        _ = m.lock.IUnknown.Release();
        _ = m.context.IUnknown.Release();
        m.converter.deinit();
        m.* = undefined;
    }

    /// Null if the encoder has them all.
    fn make(m: *FrameMaker, picture: *const Session.Picture) ?*win32.IMFSample {
        const frame = for (&m.frames) |*f| {
            if (f.isFree()) break f;
        } else return null;
        m.lock.Enter();
        defer m.lock.Leave();
        m.converter.convert(m.context, picture.view, picture.size, &frame.texture);
        // Starts the GPU on it now, not when something else fills its queue.
        m.context.Flush();
        return frame.sample;
    }
};

/// An NV12 picture on the GPU, for an encoder. Its size is even.
const Nv12Texture = struct {
    texture: *win32.ID3D11Texture2D,
    luma: *win32.ID3D11RenderTargetView,
    chroma: *win32.ID3D11RenderTargetView,
    size: Size,

    fn init(device: *win32.ID3D11Device, size: Size, p: *Problem) error{Failed}!Nv12Texture {
        std.debug.assert(size.width % 2 == 0 and size.height % 2 == 0);
        const desc: win32.D3D11_TEXTURE2D_DESC = .{
            .Width = size.width,
            .Height = size.height,
            .MipLevels = 1,
            .ArraySize = 1,
            .Format = .NV12,
            .SampleDesc = .{ .Count = 1, .Quality = 0 },
            .Usage = .DEFAULT,
            .BindFlags = .{ .RENDER_TARGET = 1 },
            .CPUAccessFlags = .{},
            .MiscFlags = .{},
        };
        var texture: *win32.ID3D11Texture2D = undefined;
        try check(p, device.CreateTexture2D(&desc, null, &texture), "Making a texture for the encoder");
        errdefer _ = texture.IUnknown.Release();
        const luma = try planeView(device, texture, .R8_UNORM, p);
        errdefer _ = luma.IUnknown.Release();
        const chroma = try planeView(device, texture, .R8G8_UNORM, p);
        return .{ .texture = texture, .luma = luma, .chroma = chroma, .size = size };
    }

    /// The format says which plane.
    fn planeView(device: *win32.ID3D11Device, texture: *win32.ID3D11Texture2D, format: win32.DXGI_FORMAT, p: *Problem) error{Failed}!*win32.ID3D11RenderTargetView {
        const desc: win32.D3D11_RENDER_TARGET_VIEW_DESC = .{
            .Format = format,
            .ViewDimension = .TEXTURE2D,
            .Anonymous = .{ .Texture2D = .{ .MipSlice = 0 } },
        };
        var view: *win32.ID3D11RenderTargetView = undefined;
        try check(p, device.CreateRenderTargetView(&texture.ID3D11Resource, &desc, &view), "Making a texture for the encoder");
        return view;
    }

    fn deinit(t: *Nv12Texture) void {
        _ = t.chroma.IUnknown.Release();
        _ = t.luma.IUnknown.Release();
        _ = t.texture.IUnknown.Release();
        t.* = undefined;
    }
};

/// Converts captured pictures (BGRA) to NV12 on the GPU, with nv12.hlsl.
const Converter = struct {
    vertex: *win32.ID3D11VertexShader,
    luma: *win32.ID3D11PixelShader,
    chroma: *win32.ID3D11PixelShader,
    constants: *win32.ID3D11Buffer,

    /// The shaders' cbuffer.
    const Constants = extern struct {
        picture_width: i32,
        picture_height: i32,
        /// A cbuffer's size is a multiple of 16 bytes.
        _: [2]u32 = .{ 0, 0 },
    };

    fn init(device: *win32.ID3D11Device, p: *Problem) error{Failed}!Converter {
        const loading = "Loading the color conversion shaders";
        const vertex_code = @embedFile("triangleVertex.cso");
        var vertex: *win32.ID3D11VertexShader = undefined;
        try check(p, device.CreateVertexShader(vertex_code, vertex_code.len, null, &vertex), loading);
        errdefer _ = vertex.IUnknown.Release();
        const luma_code = @embedFile("lumaPixel.cso");
        var luma: *win32.ID3D11PixelShader = undefined;
        try check(p, device.CreatePixelShader(luma_code, luma_code.len, null, &luma), loading);
        errdefer _ = luma.IUnknown.Release();
        const chroma_code = @embedFile("chromaPixel.cso");
        var chroma: *win32.ID3D11PixelShader = undefined;
        try check(p, device.CreatePixelShader(chroma_code, chroma_code.len, null, &chroma), loading);
        errdefer _ = chroma.IUnknown.Release();
        const desc: win32.D3D11_BUFFER_DESC = .{
            .ByteWidth = @sizeOf(Constants),
            .Usage = .DEFAULT,
            .BindFlags = .{ .CONSTANT_BUFFER = 1 },
            .CPUAccessFlags = .{},
            .MiscFlags = .{},
            .StructureByteStride = 0,
        };
        var constants: *win32.ID3D11Buffer = undefined;
        try check(p, device.CreateBuffer(&desc, null, &constants), loading);
        return .{ .vertex = vertex, .luma = luma, .chroma = chroma, .constants = constants };
    }

    fn deinit(c: *Converter) void {
        _ = c.constants.IUnknown.Release();
        _ = c.chroma.IUnknown.Release();
        _ = c.luma.IUnknown.Release();
        _ = c.vertex.IUnknown.Release();
        c.* = undefined;
    }

    /// The picture is `source`'s top left. What's left of `output` becomes black.
    fn convert(c: *const Converter, context: *win32.ID3D11DeviceContext, source: *win32.ID3D11ShaderResourceView, picture: Size, output: *const Nv12Texture) void {
        const constants: Constants = .{ .picture_width = @intCast(picture.width), .picture_height = @intCast(picture.height) };
        context.UpdateSubresource(&c.constants.ID3D11Resource, 0, null, &constants, 0, 0);
        var buffers = [_]?*win32.ID3D11Buffer{c.constants};
        var sources = [_]?*win32.ID3D11ShaderResourceView{source};
        context.IASetPrimitiveTopology(._PRIMITIVE_TOPOLOGY_TRIANGLELIST);
        context.VSSetShader(c.vertex, null, 0);
        context.PSSetConstantBuffers(0, buffers.len, &buffers);
        context.PSSetShaderResources(0, sources.len, &sources);
        drawPlane(context, c.luma, output.luma, output.size);
        drawPlane(context, c.chroma, output.chroma, .{ .width = output.size.width / 2, .height = output.size.height / 2 });
        // The encoder can't read the output while it's bound.
        context.OMSetRenderTargets(0, null, null);
        sources = @splat(null);
        context.PSSetShaderResources(0, sources.len, &sources);
    }

    fn drawPlane(context: *win32.ID3D11DeviceContext, shader: *win32.ID3D11PixelShader, plane: *win32.ID3D11RenderTargetView, size: Size) void {
        var planes = [_]?*win32.ID3D11RenderTargetView{plane};
        context.OMSetRenderTargets(planes.len, &planes, null);
        const viewports = [_]win32.D3D11_VIEWPORT{.{
            .TopLeftX = 0,
            .TopLeftY = 0,
            .Width = @floatFromInt(size.width),
            .Height = @floatFromInt(size.height),
            .MinDepth = 0,
            .MaxDepth = 1,
        }};
        context.RSSetViewports(viewports.len, &viewports);
        context.PSSetShader(shader, null, 0);
        context.Draw(3, 0);
    }
};

const TestPixel = extern struct { b: u8, g: u8, r: u8, a: u8 = 255 };

/// A converted picture, read back.
const TestNv12 = struct {
    size: Size,
    bytes: []u8,

    fn luma(t: TestNv12, x: usize, y: usize) u8 {
        return t.bytes[y * t.size.width + x];
    }

    /// Cb and Cr of a 2x2 block.
    fn chroma(t: TestNv12, x: usize, y: usize) [2]u8 {
        return t.bytes[t.size.width * (t.size.height + y) + x * 2 ..][0..2].*;
    }
};

const TestGpu = struct {
    device: *win32.ID3D11Device,
    context: *win32.ID3D11DeviceContext,
    converter: Converter,

    /// WARP, Windows' software GPU: every machine has it.
    fn init() TestGpu {
        var device: *win32.ID3D11Device = undefined;
        var context: *win32.ID3D11DeviceContext = undefined;
        const hr = win32.D3D11CreateDevice(null, .WARP, null, .{}, null, 0, win32.D3D11_SDK_VERSION, &device, null, &context);
        if (hr.failed) win32.panicHresult("D3D11CreateDevice", hr);
        var p: Problem = undefined;
        const converter = Converter.init(device, &p) catch std.debug.panic("{f}", .{p});
        return .{ .device = device, .context = context, .converter = converter };
    }

    fn deinit(g: *TestGpu) void {
        g.converter.deinit();
        _ = g.context.IUnknown.Release();
        _ = g.device.IUnknown.Release();
        g.* = undefined;
    }

    /// Free the result's bytes.
    fn convert(g: *TestGpu, pixels: []const TestPixel, source: Size, picture: Size, output: Size) error{OutOfMemory}!TestNv12 {
        std.debug.assert(pixels.len == source.width * source.height);
        var desc: win32.D3D11_TEXTURE2D_DESC = .{
            .Width = source.width,
            .Height = source.height,
            .MipLevels = 1,
            .ArraySize = 1,
            .Format = .B8G8R8A8_UNORM,
            .SampleDesc = .{ .Count = 1, .Quality = 0 },
            .Usage = .IMMUTABLE,
            .BindFlags = .{ .SHADER_RESOURCE = 1 },
            .CPUAccessFlags = .{},
            .MiscFlags = .{},
        };
        const data: win32.D3D11_SUBRESOURCE_DATA = .{ .pSysMem = pixels.ptr, .SysMemPitch = source.width * @sizeOf(TestPixel), .SysMemSlicePitch = 0 };
        var bgra: *win32.ID3D11Texture2D = undefined;
        {
            const hr = g.device.CreateTexture2D(&desc, &data, &bgra);
            if (hr.failed) win32.panicHresult("CreateTexture2D", hr);
        }
        defer _ = bgra.IUnknown.Release();
        var view: *win32.ID3D11ShaderResourceView = undefined;
        {
            const hr = g.device.CreateShaderResourceView(&bgra.ID3D11Resource, null, &view);
            if (hr.failed) win32.panicHresult("CreateShaderResourceView", hr);
        }
        defer _ = view.IUnknown.Release();

        var p: Problem = undefined;
        var nv12 = Nv12Texture.init(g.device, output, &p) catch std.debug.panic("{f}", .{p});
        defer nv12.deinit();
        g.converter.convert(g.context, view, picture, &nv12);

        desc.Width = output.width;
        desc.Height = output.height;
        desc.Format = .NV12;
        desc.Usage = .STAGING;
        desc.BindFlags = .{};
        desc.CPUAccessFlags = .{ .READ = 1 };
        var staging: *win32.ID3D11Texture2D = undefined;
        {
            const hr = g.device.CreateTexture2D(&desc, null, &staging);
            if (hr.failed) win32.panicHresult("CreateTexture2D", hr);
        }
        defer _ = staging.IUnknown.Release();
        g.context.CopyResource(&staging.ID3D11Resource, &nv12.texture.ID3D11Resource);
        var mapped: win32.D3D11_MAPPED_SUBRESOURCE = undefined;
        {
            const hr = g.context.Map(&staging.ID3D11Resource, 0, .READ, 0, &mapped);
            if (hr.failed) win32.panicHresult("Map", hr);
        }
        defer g.context.Unmap(&staging.ID3D11Resource, 0);

        const rows = output.height * 3 / 2;
        const bytes = try std.testing.allocator.alloc(u8, output.width * rows);
        for (0..rows) |y| @memcpy(
            bytes[y * output.width ..][0..output.width],
            @as([*]const u8, @ptrCast(mapped.pData.?))[y * mapped.RowPitch ..],
        );
        return .{ .size = output, .bytes = bytes };
    }
};

test "the conversion gives BT.709's values for known colors" {
    var gpu: TestGpu = .init();
    defer gpu.deinit();
    const Case = struct { color: TestPixel, luma: u8, chroma: [2]u8 };
    for ([_]Case{
        .{ .color = .{ .r = 0, .g = 0, .b = 0 }, .luma = 16, .chroma = .{ 128, 128 } },
        .{ .color = .{ .r = 255, .g = 255, .b = 255 }, .luma = 235, .chroma = .{ 128, 128 } },
        .{ .color = .{ .r = 255, .g = 0, .b = 0 }, .luma = 63, .chroma = .{ 102, 240 } },
        .{ .color = .{ .r = 0, .g = 255, .b = 0 }, .luma = 173, .chroma = .{ 42, 26 } },
        .{ .color = .{ .r = 0, .g = 0, .b = 255 }, .luma = 32, .chroma = .{ 240, 118 } },
    }) |case| {
        const size: Size = .{ .width = 4, .height = 4 };
        const pixels: [16]TestPixel = @splat(case.color);
        const got = try gpu.convert(&pixels, size, size, size);
        defer std.testing.allocator.free(got.bytes);
        for (got.bytes[0..16]) |l| try std.testing.expectEqual(case.luma, l);
        for (0..2) |y| for (0..2) |x| try std.testing.expectEqual(case.chroma, got.chroma(x, y));
    }
}

test "every converted pixel is what the CPU computes, at any size" {
    var gpu: TestGpu = .init();
    defer gpu.deinit();
    const Case = struct { source: Size, picture: Size, output: Size };
    for ([_]Case{
        .{ .source = .{ .width = 128, .height = 96 }, .picture = .{ .width = 128, .height = 96 }, .output = .{ .width = 128, .height = 96 } },
        // Odd, so the last column and row repeat.
        .{ .source = .{ .width = 101, .height = 67 }, .picture = .{ .width = 101, .height = 67 }, .output = .{ .width = 102, .height = 68 } },
        // A window smaller than its texture: old pixels around it.
        .{ .source = .{ .width = 128, .height = 96 }, .picture = .{ .width = 75, .height = 41 }, .output = .{ .width = 128, .height = 96 } },
        .{ .source = .{ .width = 1, .height = 1 }, .picture = .{ .width = 1, .height = 1 }, .output = .{ .width = 2, .height = 2 } },
    }) |case| for ([_]enum { any, saturated }{ .any, .saturated }) |colors| {
        const pixels = try std.testing.allocator.alloc(TestPixel, case.source.width * case.source.height);
        defer std.testing.allocator.free(pixels);
        var prng: std.Random.DefaultPrng = .init(1);
        prng.random().bytes(std.mem.sliceAsBytes(pixels));
        if (colors == .saturated) for (std.mem.sliceAsBytes(pixels)) |*b| {
            b.* = if (b.* < 128) 0 else 255;
        };

        const got = try gpu.convert(pixels, case.source, case.picture, case.output);
        defer std.testing.allocator.free(got.bytes);
        const from: TestPicture = .{ .pixels = pixels, .stride = case.source.width, .size = case.picture };
        for (0..case.output.height) |y| for (0..case.output.width) |x| {
            try expectSample("luma", x, y, from.luma(x, y), got.luma(x, y));
        };
        for (0..case.output.height / 2) |y| for (0..case.output.width / 2) |x| {
            const want = from.chroma(x, y);
            const cb, const cr = got.chroma(x, y);
            try expectSample("Cb", x, y, want[0], cb);
            try expectSample("Cr", x, y, want[1], cr);
        };
    };
}

fn expectSample(plane: []const u8, x: usize, y: usize, want: f64, got: u8) !void {
    // Direct3D lets a GPU's rounding be off by this much.
    if (@abs(want - @as(f64, @floatFromInt(got))) <= 0.6) return;
    std.debug.print("{s} at {d},{d} is {d}, should be {d:.2}\n", .{ plane, x, y, got, want });
    return error.WrongSample;
}

/// What nv12.hlsl should give, before rounding.
const TestPicture = struct {
    pixels: []const TestPixel,
    stride: usize,
    size: Size,

    fn rgb(t: TestPicture, x: isize, y: isize) @Vector(3, f64) {
        const block_edge_x = std.mem.alignForward(usize, t.size.width, 2);
        const block_edge_y = std.mem.alignForward(usize, t.size.height, 2);
        if (x >= block_edge_x or y >= block_edge_y) return @splat(0);
        const in_x: usize = @intCast(std.math.clamp(x, 0, t.size.width - 1));
        const in_y: usize = @intCast(std.math.clamp(y, 0, t.size.height - 1));
        const pixel = t.pixels[in_y * t.stride + in_x];
        return .{ @floatFromInt(pixel.r), @floatFromInt(pixel.g), @floatFromInt(pixel.b) };
    }

    fn lumaOf(c: @Vector(3, f64)) f64 {
        return 0.2126 * c[0] + 0.7152 * c[1] + 0.0722 * c[2];
    }

    fn luma(t: TestPicture, x: usize, y: usize) f64 {
        return 16 + lumaOf(t.rgb(@intCast(x), @intCast(y))) * 219 / 255;
    }

    fn chroma(t: TestPicture, block_x: usize, block_y: usize) [2]f64 {
        const x: isize = @intCast(block_x * 2);
        const y: isize = @intCast(block_y * 2);
        var c: @Vector(3, f64) = @splat(0);
        if (x < t.size.width and y < t.size.height) {
            for ([_]isize{ -1, 0, 1 }, [_]f64{ 0.25, 0.5, 0.25 }) |dx, weight| {
                for ([_]isize{ 0, 1 }) |dy| c += t.rgb(x + dx, y + dy) * @as(@Vector(3, f64), @splat(weight / 2));
            }
        }
        const l = lumaOf(c);
        return .{ 128 + (c[2] - l) / 1.8556 * 224 / 255, 128 + (c[0] - l) / 1.5748 * 224 / 255 };
    }
};

test "a screen is recorded, even a still one, and its capture stops at once" {
    const gpa = std.testing.allocator;
    var p: Problem = undefined;
    // None: no desktop to capture, as when run by a service.
    const monitor = (firstTestMonitor(&p) catch |err| {
        std.debug.print("{f}\n", .{p});
        return err;
    }) orelse return error.SkipZigTest;
    const hwnd = win32.CreateWindowExW(.{}, win32.L("Message"), null, .{}, 0, 0, 0, 0, win32.HWND_MESSAGE, null, null, null) orelse
        win32.panicWin32("CreateWindowEx(message-only)", win32.GetLastError());
    defer if (0 == win32.DestroyWindow(hwnd)) win32.panicWin32("DestroyWindow", win32.GetLastError());

    const c = video.Capture.create(gpa, 1, .{ .screen = gpa.dupeSentinel(u16, monitor.id(), 0) catch @panic("out of memory") }, hwnd);
    var destroyed = false;
    defer if (!destroyed) c.destroy(gpa);
    while (!c.isLive()) {
        if (c.hasExited()) {
            c.state_lock.lock();
            defer c.state_lock.unlock();
            std.debug.print("{s}\n", .{c.state.failed.message.slice()});
            // No GPU to encode with, as on a CI machine.
            if (c.state.failed.unavailable) return error.SkipZigTest;
            return error.TestUnexpectedResult;
        }
        win32.Sleep(5);
    }
    try std.testing.expectEqual(0, c.counts.encoded.load(.monotonic));

    var root_buf: record.PathBuf = undefined;
    const root = record.testTempDir(&root_buf);
    defer record.removeTestDir(root);
    record.global_gpa = gpa;
    const r = record.Recording.create(hwnd, root).ok;
    const track = r.addTrack(1, .{
        .media = .{ .video = c.trackVideo().? },
        .device_id = "screen",
        .device_name = "Screen",
        .novideo = c.noVideo(),
        .color = .bt709,
        .video_source = .screen,
    }).?;
    c.attachRecorder(track, r.start_qpc);
    win32.Sleep(1200);
    c.requestDrain();
    const deadline = video.Capture.drainDeadline();
    while (!c.drainDone()) {
        try std.testing.expect(record.qpc100ns() < deadline);
        win32.Sleep(1);
    }
    c.waitDrained(deadline);
    c.detachRecorder().?.close(.recording_end);
    try record.finishTestRecording(r, hwnd);
    // At its start, a second later and at its end.
    try std.testing.expect(c.counts.encoded.load(.monotonic) >= 3);

    const start = record.qpc100ns();
    destroyed = true;
    c.destroy(gpa);
    const ms = (record.qpc100ns() - start) / 10_000;
    errdefer std.debug.print("stopping took {d} ms\n", .{ms});
    try std.testing.expect(ms < 1000);
}

fn firstTestMonitor(p: *Problem) error{Failed}!?Monitor {
    var it: Monitor.Iterator = try .init(p);
    defer it.deinit();
    return it.next(p);
}

test "Windows says whether it can capture screens" {
    {
        const hr = win32.RoInitialize(.MULTITHREADED);
        if (hr.failed) win32.panicHresult("RoInitialize", hr);
    }
    defer win32.RoUninitialize();

    const class_name = win32.L(wgc.GraphicsCaptureSession.winrt_name);
    var header: win32.HSTRING_HEADER = undefined;
    var class: ?win32.HSTRING = null;
    {
        const hr = win32.WindowsCreateStringReference(class_name, class_name.len, &header, &class);
        if (hr.failed) win32.panicHresult("WindowsCreateStringReference", hr);
    }
    var statics: *wgc.IGraphicsCaptureSessionStatics = undefined;
    {
        const hr = win32.RoGetActivationFactory(class, wgc.IGraphicsCaptureSessionStatics.IID, @ptrCast(&statics));
        if (hr.failed) win32.panicHresult("RoGetActivationFactory", hr);
    }
    defer _ = statics.IUnknown.Release();
    var supported: bool = undefined;
    const hr = statics.IsSupported(&supported);
    if (hr.failed) win32.panicHresult("IGraphicsCaptureSessionStatics.IsSupported", hr);
}

const std = @import("std");
const win32 = @import("win32").everything;
const winrt = @import("winrt");
const video = @import("video.zig");
const Problem = video.Problem;
const check = video.check;
const bb = @import("bb.zig");
const record = @import("record.zig");
