//! Windows platform layer and entry point. App logic lives in bb.zig.

// ---------------------------------------------------------------------------
// Crash handling: every panic and unhandled exception writes a report with a wintrace stack trace to a new
// file in %LOCALAPPDATA%\BlackBox\crashes, then shows a message box saying where it is.
// There's no other logging. wintrace traces are module+offset, symbolize them with
// wintrace-symbolize and the matching PDB.
// ---------------------------------------------------------------------------

pub const std_options: std.Options = .{
    .io_vtable = .threaded,
    // std's segfault handler logs and aborts without a way for us to handle it. Disabling
    // it routes to our unhandled exception filter like every other exception.
    .enable_segfault_handler = false,
    .logFn = noLogging,
};

/// Black Box doesn't log: problems are shown to the user, or crash with a report. Any use of
/// std.log fails to compile, except DebugAllocator's reports of memory bugs, which go to the
/// crash report.
fn noLogging(
    comptime level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    if (comptime scope != .DebugAllocator)
        @compileError("Black Box doesn't log, but this logs: " ++ @tagName(level) ++ " (" ++ @tagName(scope) ++ "): " ++ format);
    prepareCrashReport();
    std.log.defaultLog(level, scope, format, args);
    // Leaks are reported one by one, then checkLeaks panics. Anything else is a bad free:
    // the program is already broken, so stop now rather than at exit.
    if (comptime !std.mem.startsWith(u8, format, "memory address 0x{x} leaked"))
        @panic("bad free, see the crash report for where");
}

pub const wintrace_options: wintrace.Options = .{ .mode = .symbolize };

const app_name = "BlackBox";

/// Creates the report file and points stderr (what wintrace and our panic handler write to)
/// at it. Once per crash: an exception raised after a panic (std.process.abort's breakpoint)
/// must not start another report.
fn prepareCrashReport() void {
    if (global.crash_report != null) return;
    const path = global.crash_path orelse {
        global.crash_report = .no_path;
        return;
    };
    const handle = win32.CreateFileW(path, win32.FILE_GENERIC_WRITE, .{ .READ = 1 }, null, win32.CREATE_NEW, win32.FILE_ATTRIBUTE_NORMAL, null);
    if (handle == win32.INVALID_HANDLE_VALUE) {
        global.crash_report = .{ .file_failed = win32.GetLastError() };
        return;
    }
    std.os.windows.peb().ProcessParameters.hStdError = handle;
    global.crash_report = .file;
}

pub const panic = std.debug.FullPanic(onPanic);
fn onPanic(msg: []const u8, ret_addr: ?usize) noreturn {
    if (global.panic_state == .none) {
        global.panic_state = .log;
        prepareCrashReport();
        // Before the message box, which may never be dismissed.
        writePanic(msg, ret_addr orelse @returnAddress()) catch switch (global.crash_report.?) {
            .file => global.crash_report = .{ .write_failed = win32.GetLastError() },
            // There's no file to write to, which the message box says.
            .no_path, .file_failed, .write_failed => {},
        };
    }
    if (global.panic_state == .log) {
        global.panic_state = .msgbox;
        crashMsgbox("{s}", .{msg});
    }
    // Not std.debug.defaultPanic, which would print the message and trace again.
    std.process.abort();
}

/// On WriteFailed, GetLastError says why.
fn writePanic(msg: []const u8, ret_addr: usize) error{WriteFailed}!void {
    var buf: [256]u8 = undefined;
    var report = reportWriter(&buf);
    const w = &report;
    try w.print("panic: {s}\n", .{msg});
    try wintrace.writeCurrentStackTrace(w, ret_addr);
    try w.flush();
}

/// The crash report (stderr, once prepareCrashReport points it at the file), written
/// directly: std.debug.lockStderr takes a lock this thread may hold already, in a panic.
fn reportWriter(buffer: []u8) std.Io.Writer {
    return .{ .vtable = &.{ .drain = drainReport }, .buffer = buffer };
}

fn drainReport(w: *std.Io.Writer, data: []const []const u8, splat: usize) error{WriteFailed}!usize {
    try writeReport(w.buffered());
    w.end = 0;
    var written: usize = 0;
    for (data[0 .. data.len - 1]) |bytes| {
        try writeReport(bytes);
        written += bytes.len;
    }
    const last = data[data.len - 1];
    for (0..splat) |_| try writeReport(last);
    return written + splat * last.len;
}

fn writeReport(bytes: []const u8) error{WriteFailed}!void {
    const handle = std.os.windows.peb().ProcessParameters.hStdError;
    var rest = bytes;
    while (rest.len > 0) {
        var written: u32 = 0;
        if (0 == win32.WriteFile(handle, rest.ptr, @intCast(@min(rest.len, std.math.maxInt(u32))), &written, null)) return error.WriteFailed;
        rest = rest[written..];
    }
}

fn unhandledExceptionFilter(info: *std.os.windows.EXCEPTION_POINTERS) callconv(.winapi) c_long {
    prepareCrashReport();
    const action = wintrace.unhandledExceptionFilter(info);
    // wintrace passes on breakpoints (std.process.abort after a panic) and exceptions raised
    // while it was already reporting one.
    const execute_handler = 1;
    if (action == execute_handler) crashMsgbox("unhandled exception 0x{X:0>8} at 0x{x}", .{
        info.ExceptionRecord.ExceptionCode,
        @intFromPtr(info.ExceptionRecord.ExceptionAddress),
    });
    return action;
}

/// Refuses to run emulated: the x86_64 build on an ARM64 PC (Windows on ARM runs x64 programs
/// emulated; an ARM64 build can't start on x64 at all). Emulation costs CPU, and a recorder
/// short of CPU loses audio. IsWow64Process2 gives the machine's own architecture even to an
/// emulated process.
fn exitIfEmulated() void {
    var process: win32.IMAGE_FILE_MACHINE = undefined;
    var native: win32.IMAGE_FILE_MACHINE = undefined;
    if (0 == win32.IsWow64Process2(win32.GetCurrentProcess(), &process, &native))
        win32.panicWin32("IsWow64Process2", win32.GetLastError());
    if (builtin.cpu.arch != .x86_64 or native != .ARM64) return;
    _ = win32.MessageBoxW(null, win32.L("Uh oh, you've installed Black Box for the wrong architecture!\nYou're on ARM64 but you're currently running x86_64. Re-install Black Box for ARM64."), win32.L("Black Box - Wrong Architecture"), .{ .ICONHAND = 1 });
    win32.ExitProcess(1);
}

/// Deinits the debug allocator, which reports leaks to stderr, so stderr goes to this run's
/// crash report file. It's deleted when nothing leaked; otherwise we panic, saying where the
/// leaks are.
/// Panics with `what` if the allocator leaked, after the leaks were written to the crash report.
fn checkLeaks(debug_allocator: anytype, comptime what: []const u8) void {
    prepareCrashReport();
    if (debug_allocator.deinit() == .ok) {
        if (global.crash_report.? == .file) {
            win32.closeHandle(std.os.windows.peb().ProcessParameters.hStdError);
            if (0 == win32.DeleteFileW(global.crash_path.?)) win32.panicWin32("DeleteFile(crash report)", win32.GetLastError());
        }
        global.crash_report = null;
        return;
    }
    @panic(what);
}

/// Creates the directory if it doesn't exist.
fn createDir(path: [:0]const u16) void {
    if (0 == win32.CreateDirectoryW(path, null)) switch (win32.GetLastError()) {
        .ERROR_ALREADY_EXISTS => {},
        else => |e| std.debug.panic("create '{f}' failed, error={f}", .{ std.unicode.fmtUtf16Le(path), e }),
    };
}

fn crashMsgbox(comptime fmt: []const u8, args: anytype) void {
    var buf: [2048]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, fmt ++ "\n\n{f}", args ++ .{std.fmt.Alt(void, formatReportNote){ .data = {} }}) catch blk: {
        buf[buf.len - 3 ..].* = "...".*;
        break :blk &buf;
    };
    // Wide, for paths with non-ASCII characters. Invalid UTF-8 (in a panic message) shows as '?'.
    var wide: [buf.len:0]u16 = undefined;
    const len = std.unicode.wtf8ToWtf16Le(&wide, text) catch blk: {
        for (text, 0..) |c, i| wide[i] = if (c < 0x80) c else '?';
        break :blk text.len;
    };
    wide[len] = 0;
    _ = win32.MessageBoxW(null, wide[0..len :0], win32.L("Black Box crash"), .{ .ICONHAND = 1 });
}

fn formatReportNote(_: void, w: *std.Io.Writer) std.Io.Writer.Error!void {
    switch (global.crash_report orelse .no_path) {
        .file => try w.print("Details were saved to {f}", .{std.unicode.fmtUtf16Le(global.crash_path.?)}),
        .no_path => try w.writeAll("Details couldn't be saved, this happened before the crash report file was named."),
        .file_failed => |e| try w.print("Details couldn't be saved to {f}: {f}", .{ std.unicode.fmtUtf16Le(global.crash_path.?), e }),
        .write_failed => |e| try w.print("Not all details could be saved to {f}: {f}", .{ std.unicode.fmtUtf16Le(global.crash_path.?), e }),
    }
    // Whichever thread crashed, the recordings are still there: only the window's thread frees
    // them, after it takes them out of these.
    const window = if (global.window) |*window| window else return;
    if (window.recording == null and window.finishing.items.len == 0) return;
    try w.writeAll("\n\nTo finish what was being recorded, close this and run:");
    for (window.finishing.items) |r| try writeRecoverCommand(w, r);
    if (window.recording) |r| try writeRecoverCommand(w, r);
}

fn writeRecoverCommand(w: *std.Io.Writer, r: *const record.Recording) std.Io.Writer.Error!void {
    try w.print("\nblackbox recover \"{f}\"", .{std.unicode.fmtUtf16Le(r.dir)});
}

// ---------------------------------------------------------------------------

/// Set up before the window is created and alive until after it's destroyed, so window
/// procedures can use them. What the window owns is in Window instead.
const global = struct {
    /// How far the panic handler got. A panic while logging or showing the message box re-enters
    /// the handler, which skips the step that panicked instead of recursing forever.
    var panic_state: enum { none, log, msgbox } = .none;
    var crash_path: ?[:0]const u16 = null;
    var crash_report: ?union(enum) {
        file,
        no_path,
        file_failed: win32.WIN32_ERROR,
        write_failed: win32.WIN32_ERROR,
    } = null;
    /// For allocations that come and go. See main.
    var gpa: std.mem.Allocator = undefined;
    var dwrite_factory: *win32.IDWriteFactory = undefined;
    /// Font family for bb.Icon glyphs, see findIconFont.
    var icon_family: [:0]const u16 = undefined;
    /// Where recordings go, a folder each: %LOCALAPPDATA%\BlackBox\rec. Allocated by main.
    var rec_dir: [:0]const u16 = undefined;
    /// Its strings are allocated by main.
    var disk: bb.Disk = .{};
    /// The main window's state, from its WM_CREATE to its WM_DESTROY.
    var window: ?Window = null;
};

/// What the main window owns: created in its WM_CREATE, destroyed in its WM_DESTROY, and
/// reached by the window procedures through global.window. Messages that arrive outside
/// that (some come before WM_CREATE) don't touch it.
const Window = struct {
    hwnd: win32.HWND,
    /// Popup that shows bb's menus, see menuWndProc. We own it, so Windows destroys it with
    /// us, just before our WM_DESTROY.
    menu_hwnd: win32.HWND,
    /// Popup beside the menu for what it has no room to say (bb.menuNote), see noteWndProc.
    /// Owned too.
    note_hwnd: win32.HWND,
    gpu: ?Gpu = null,
    main_target: ?Target = null,
    menu_target: ?Target = null,
    note_target: ?Target = null,
    has_drawn: bool = false,
    /// Since drawing last worked, see drawingFailed.
    drawing_failed: ?struct { which: Which, since_qpc: u64, problem: dialog.Problem, told: bool } = null,
    /// The one on top, if any are open.
    dialog_hwnd: ?win32.HWND = null,
    text_formats: ?TextFormats = null,
    tracking_mouse: bool = false,
    /// The menu menu_hwnd is showing, see syncMenu.
    menu_shown: ?bb.Menu = null,
    /// While a devices menu is open: its devices' live levels, see syncMenu.
    meters: ?*wasapi.DeviceMeters = null,
    /// A capture per bb source being captured, see syncCaptures. Their threads post to us.
    captures: std.ArrayList(Capture) = .empty,
    /// Webcams whose sources were removed, stopping without holding up the window: see
    /// Removing.
    removing: std.ArrayList(Removing) = .empty,
    frame_clock: FrameClock = undefined,
    /// While recording, see syncRecording.
    recording: ?*record.Recording = null,
    /// Stopped recordings whose files are still being finished.
    finishing: std.ArrayList(*record.Recording) = .empty,
    /// While quitting waits for them (bb.isClosing): how much they had left when first measured,
    /// and when, to tell how fast it's going (see measureFinishing).
    finishing_measured: ?struct { bytes: u64, qpc: u64 } = null,
    /// Whether the note popup is up: it comes and goes with the open menu, but also with bb's
    /// mode while the menu stays open (see syncMenu).
    note_shown: bool = false,
    /// bb's window settings as last applied, see syncWindow.
    collapsed: bool = false,
    collapsed_client_h: i32 = 0,
    always_on_top: bool = false,
    exclude_from_capture: bool = false,
    /// Client height to restore when expanding.
    expanded_client_h: i32 = 0,
    hinstance: win32.HINSTANCE,
    /// The window's icons at its monitor's DPI, see setIcons.
    icon_big: ?win32.HICON = null,
    icon_small: ?win32.HICON = null,

    fn create(hwnd: win32.HWND, hinstance: win32.HINSTANCE) void {
        global.window = .{ .hwnd = hwnd, .menu_hwnd = undefined, .note_hwnd = undefined, .hinstance = hinstance, .exclude_from_capture = bb.settings().exclude_from_capture };
        const w = &global.window.?;
        applyCaptureExclusion(hwnd);
        setIcons(w);

        // An owned popup, not a child window: a child is clipped to our window, and menus
        // must extend past it (it may be collapsed to just the controls). Owned, it stays
        // above us, and it never takes activation from us.
        w.menu_hwnd = win32.CreateWindowExW(
            .{ .NOREDIRECTIONBITMAP = 1, .TOOLWINDOW = 1, .NOACTIVATE = 1 },
            menu_class_name,
            null,
            win32.WS_POPUP,
            0,
            0,
            0,
            0,
            hwnd,
            null,
            hinstance,
            null,
        ) orelse win32.panicWin32("CreateWindowEx(menu)", win32.GetLastError());
        applyCaptureExclusion(w.menu_hwnd);
        // The same: shown with a menu that has a note.
        w.note_hwnd = win32.CreateWindowExW(
            .{ .NOREDIRECTIONBITMAP = 1, .TOOLWINDOW = 1, .NOACTIVATE = 1 },
            note_class_name,
            null,
            win32.WS_POPUP,
            0,
            0,
            0,
            0,
            hwnd,
            null,
            hinstance,
            null,
        ) orelse win32.panicWin32("CreateWindowEx(note)", win32.GetLastError());
        applyCaptureExclusion(w.note_hwnd);

        {
            var p: dialog.Problem = undefined;
            dialog.darkTitleBar(hwnd, &p) catch |err| switch (err) {
                error.Failed => std.debug.panic("{f}", .{p}),
            };
        }
        // Now, so the first frame has it, then on the timer.
        refreshDisk();
        if (0 == win32.SetTimer(hwnd, disk_timer_id, disk_refresh_ms, null)) win32.panicWin32("SetTimer", win32.GetLastError());
        w.frame_clock.start(hwnd);
    }

    /// In WM_DESTROY. The menu popup is already gone.
    fn destroy(w: *Window) void {
        // While the window still exists: their threads post to it.
        w.frame_clock.stop();
        stopMeters(w);
        // Closing while recording keeps what was recorded: the files are finished first.
        if (w.recording != null) stopRecording(w);
        while (w.finishing.pop()) |r| r.destroy(checkRecordingLeaks);
        w.finishing.deinit(global.gpa);
        for (w.captures.items) |c| c.destroy();
        w.captures.deinit(global.gpa);
        // Their tracks ended with the recording (stopRecording): now they just stop.
        for (w.removing.items) |rm| rm.capture.destroy(global.gpa);
        w.removing.deinit(global.gpa);
        if (w.icon_big) |i| destroyIcon(i);
        if (w.icon_small) |i| destroyIcon(i);
        if (w.text_formats) |*t| t.deinit();
        w.releaseGpu();
        global.window = null;
    }

    const Which = enum { main, menu, note };

    fn hwndOf(w: *const Window, which: Which) win32.HWND {
        return switch (which) {
            .main => w.hwnd,
            .menu => w.menu_hwnd,
            .note => w.note_hwnd,
        };
    }

    fn invalidateAll(w: *const Window) void {
        for ([_]win32.HWND{ w.hwnd, w.menu_hwnd, w.note_hwnd }) |hwnd| win32.invalidateHwnd(hwnd);
    }

    /// Every window's target belongs to the device.
    fn releaseGpu(w: *Window) void {
        for ([_]*?Target{ &w.main_target, &w.menu_target, &w.note_target }) |slot| if (slot.*) |*t| {
            t.deinit();
            slot.* = null;
        };
        if (w.gpu) |*g| {
            g.deinit();
            w.gpu = null;
        }
    }

    /// Created on first use, and again when the DPI changes.
    fn textFormats(w: *Window, dpi: u32) *const TextFormats {
        if (w.text_formats) |*cached| {
            if (cached.dpi == dpi) return cached;
            cached.deinit();
            w.text_formats = null;
        }
        w.text_formats = .init(dpi);
        return &w.text_formats.?;
    }

    /// Closes any menu and ends the message loop; main then destroys the window. While
    /// recording, or while a recording's files are still being finished, it waits: recording
    /// stops, the window says it's finishing (bb.closeWhenFinished), and the loop ends when the
    /// last files are done (record.finished_msg).
    fn quit(w: *Window) void {
        // So the menu popup, destroyed with us, has nothing left to do when it loses the
        // mouse capture.
        _ = bb.closeMenu();
        syncMenu(w);
        if (w.recording != null or w.finishing.items.len > 0) {
            bb.closeWhenFinished();
            syncRecording(w);
            win32.invalidateHwnd(w.hwnd);
            return;
        }
        win32.PostQuitMessage(0);
    }
};

const max_path = 1024;
const max_text = 512;

const window_class_name = win32.L("BlackBoxMainWindow");
const menu_class_name = win32.L("BlackBoxMenu");
const note_class_name = win32.L("BlackBoxNote");
const disk_timer_id = 1;
/// While webcams are being removed: see removingTick.
const removing_timer_id = 2;
const removing_check_ms = 20;
/// How often free disk space is checked.
const disk_refresh_ms = 1000;

/// Posted by the FrameClock thread on each vertical blank while bb is animating.
const frame_msg = win32.WM_APP + 2;
/// Drawing has failed for a while, see drawingFailed.
const drawing_failed_msg = win32.WM_APP + 5;

/// Paces animation to the display: while bb is animating, a thread waits for each vertical
/// blank of the monitor the window is on and posts frame_msg, whose handler paints right away.
/// A posted message, not drawing on that thread, so everything stays on the window's thread;
/// modal loops (moving, resizing) still dispatch posted messages.
const FrameClock = struct {
    hwnd: win32.HWND,
    thread: std.Thread,
    stop_event: win32.HANDLE,
    /// Set when animating turns on, so the thread starts waiting for frames.
    wake_event: win32.HANDLE,
    /// Set on the window's thread, see setAnimating.
    animating: std.atomic.Value(bool) = .init(false),
    /// A frame_msg is in the queue: at most one is, so a busy window skips frames instead
    /// of falling behind.
    pending: std.atomic.Value(bool) = .init(false),

    /// `c` must stay put until stop.
    fn start(c: *FrameClock, hwnd: win32.HWND) void {
        c.* = .{
            .hwnd = hwnd,
            .thread = undefined,
            .stop_event = win32.CreateEventW(null, 1, 0, null) orelse win32.panicWin32("CreateEvent", win32.GetLastError()),
            .wake_event = win32.CreateEventW(null, 0, 0, null) orelse win32.panicWin32("CreateEvent", win32.GetLastError()),
        };
        c.thread = std.Thread.spawn(.{}, run, .{c}) catch |e| std.debug.panic("spawning the frame clock thread failed: {t}", .{e});
    }

    fn stop(c: *FrameClock) void {
        if (0 == win32.SetEvent(c.stop_event)) win32.panicWin32("SetEvent", win32.GetLastError());
        c.thread.join();
        win32.closeHandle(c.wake_event);
        win32.closeHandle(c.stop_event);
    }

    /// On the window's thread.
    fn setAnimating(c: *FrameClock, on: bool) void {
        if (c.animating.swap(on, .acq_rel) == on) return;
        if (on and 0 == win32.SetEvent(c.wake_event)) win32.panicWin32("SetEvent", win32.GetLastError());
    }

    /// The window's frame_msg handler, before painting.
    fn onFrame(c: *FrameClock) void {
        c.pending.store(false, .release);
    }

    fn run(c: *FrameClock) void {
        var guarantee: u32 = wintrace.stack_guarantee;
        if (0 == wintrace.SetThreadStackGuarantee(&guarantee)) win32.panicWin32("SetThreadStackGuarantee", win32.GetLastError());
        var vblank: VBlank = .{};
        defer vblank.deinit();
        while (true) {
            if (!c.animating.load(.acquire)) {
                const handles = [_]?win32.HANDLE{ c.stop_event, c.wake_event };
                switch (@intFromEnum(win32.WaitForMultipleObjects(handles.len, &handles, 0, win32.INFINITE))) {
                    0 => return,
                    1 => continue,
                    else => win32.panicWin32("WaitForMultipleObjects", win32.GetLastError()),
                }
            }
            // Can't also wait on stop_event, so stopping takes up to a frame.
            var timeout: u32 = 0;
            vblank.wait(c.hwnd) catch |err| switch (err) {
                // Nothing's lost but smoothness: this frame waits about as long as one lasts,
                // and the next starts over.
                error.Failed => {
                    vblank.deinit();
                    vblank = .{};
                    timeout = 16;
                },
            };
            switch (@intFromEnum(win32.WaitForSingleObject(c.stop_event, timeout))) {
                0 => return,
                @intFromEnum(win32.WAIT_TIMEOUT) => {},
                else => win32.panicWin32("WaitForSingleObject", win32.GetLastError()),
            }
            if (!c.pending.swap(true, .acq_rel)) {
                if (0 == win32.PostMessageW(c.hwnd, frame_msg, 0, 0)) win32.panicWin32("PostMessage(frame)", win32.GetLastError());
            }
        }
    }
};

/// Waits for the vertical blank of the monitor a window is on, following it to other monitors.
/// Not the compositor clock (DCompositionWaitForCompositorClock): with several monitors it
/// ticks for each of them, waking us more often than ours refreshes.
const VBlank = struct {
    factory: ?*win32.IDXGIFactory1 = null,
    /// The monitor `output` shows.
    monitor: ?win32.HMONITOR = null,
    output: ?*win32.IDXGIOutput = null,

    fn deinit(v: *VBlank) void {
        if (v.output) |o| _ = o.IUnknown.Release();
        if (v.factory) |f| _ = f.IUnknown.Release();
    }

    fn wait(v: *VBlank, hwnd: win32.HWND) error{Failed}!void {
        const monitor = win32.MonitorFromWindow(hwnd, win32.MONITOR_DEFAULTTONEAREST) orelse return error.Failed;
        // Not current once monitors or adapters change.
        const current = if (v.factory) |f| f.IsCurrent() != 0 else false;
        if (!current or monitor != v.monitor) try v.findOutput(monitor);
        if (v.output) |output| {
            if (output.WaitForVBlank().failed) return error.Failed;
        } else {
            // While the display configuration changes, MonitorFromWindow can return a monitor
            // DXGI doesn't show yet, even from a new factory. Pace this frame by the compositor
            // and look again next frame.
            if (win32.DwmFlush().failed) return error.Failed;
        }
    }

    /// Any adapter's: a monitor can be on one we don't render with. Leaves `output` null if no
    /// output shows `monitor`, even after a new factory.
    fn findOutput(v: *VBlank, monitor: win32.HMONITOR) error{Failed}!void {
        if (v.output) |o| _ = o.IUnknown.Release();
        v.output = null;
        v.monitor = null;
        // A factory can still be current while its outputs predate a display change.
        if (v.factory) |f| {
            if (f.IsCurrent() != 0) if (try searchOutputs(f, monitor)) |output| {
                v.output = output;
                v.monitor = monitor;
                return;
            };
            _ = f.IUnknown.Release();
            v.factory = null;
        }
        var factory: *win32.IDXGIFactory1 = undefined;
        if (win32.CreateDXGIFactory1(win32.IID_IDXGIFactory1, @ptrCast(&factory)).failed) return error.Failed;
        v.factory = factory;
        v.output = try searchOutputs(factory, monitor) orelse return;
        v.monitor = monitor;
    }

    fn searchOutputs(factory: *win32.IDXGIFactory1, monitor: win32.HMONITOR) error{Failed}!?*win32.IDXGIOutput {
        var adapter_index: u32 = 0;
        while (true) : (adapter_index += 1) {
            var adapter: *win32.IDXGIAdapter1 = undefined;
            {
                const hr = factory.EnumAdapters1(adapter_index, &adapter);
                if (hr == win32.DXGI_ERROR_NOT_FOUND) break;
                if (hr.failed) return error.Failed;
            }
            defer _ = adapter.IUnknown.Release();
            var output_index: u32 = 0;
            while (true) : (output_index += 1) {
                var output: *win32.IDXGIOutput = undefined;
                {
                    const hr = adapter.IDXGIAdapter.EnumOutputs(output_index, &output);
                    if (hr == win32.DXGI_ERROR_NOT_FOUND) break;
                    if (hr.failed) return error.Failed;
                }
                errdefer _ = output.IUnknown.Release();
                var desc: win32.DXGI_OUTPUT_DESC = undefined;
                if (output.GetDesc(&desc).failed) return error.Failed;
                if (desc.Monitor == monitor) return output;
                _ = output.IUnknown.Release();
            }
        }
        return null;
    }
};

// Don't return errors from main: std's code that calls main would only log the trace,
// without the message box.
pub fn main() void {
    if (wintrace.SetUnhandledExceptionFilter(&unhandledExceptionFilter) != null)
        @panic("an unhandled exception filter was already installed");

    // The crash report's path, %LOCALAPPDATA%\BlackBox\crashes\<start time>_pid<pid>.txt, its
    // folders created now so a crash only has to create the file. The start time and pid make
    // it unique to this process: crashes never overwrite each other, even across instances.
    {
        var appdata: ?[*:0]u16 = null;
        {
            const hr = win32.SHGetKnownFolderPath(&win32.FOLDERID_LocalAppData, .DEFAULT, null, &appdata);
            if (hr.failed) win32.panicHresult("SHGetKnownFolderPath(LocalAppData)", hr);
        }
        defer win32.CoTaskMemFree(appdata);
        const appdata_dir = std.mem.span(appdata.?);

        var t: win32.SYSTEMTIME = undefined;
        win32.GetLocalTime(&t);
        var name_buf: [64]u8 = undefined;
        const name = std.fmt.bufPrint(&name_buf, "\\{d:0>4}-{d:0>2}-{d:0>2}_{d:0>2}-{d:0>2}-{d:0>2}_pid{d}.txt", .{
            t.wYear, t.wMonth, t.wDay, t.wHour, t.wMinute, t.wSecond, win32.GetCurrentProcessId(),
        }) catch unreachable;

        const app_dir = win32.L("\\" ++ app_name);
        const crashes_dir = win32.L("\\crashes");
        // Needed until the process ends, so it's never freed, and doesn't come from global.gpa
        // whose leak check runs before that.
        const path = std.heap.smp_allocator.allocSentinel(u16, appdata_dir.len + app_dir.len + crashes_dir.len + name.len, 0) catch
            @panic("out of memory for the crash report path");
        var len: usize = 0;
        // Each folder is created while the path ends there; the next part overwrites the end.
        for ([_][]const u16{ appdata_dir, app_dir, crashes_dir }, 0..) |part, i| {
            @memcpy(path[len..][0..part.len], part);
            len += part.len;
            if (i > 0) {
                path[len] = 0;
                createDir(path[0..len :0]);
            }
        }
        for (name, path[len..]) |c, *w| w.* = c;
        global.crash_path = path;
    }

    // Leaves room to report a stack overflow. Only for this thread, other threads that should
    // report an overflow need their own call.
    var guarantee: u32 = wintrace.stack_guarantee;
    if (0 == wintrace.SetThreadStackGuarantee(&guarantee)) win32.panicWin32("SetThreadStackGuarantee", win32.GetLastError());

    exitIfEmulated();

    // Debug builds check that everything was freed when main ends, and catch bad frees.
    // Shorter-lived operations can get their own to be checked when they end.
    var debug_allocator: std.heap.DebugAllocator(.{}) = .init;
    global.gpa = if (builtin.mode == .debug) debug_allocator.allocator() else std.heap.smp_allocator;
    record.global_gpa = global.gpa;
    defer if (builtin.mode == .debug) checkLeaks(&debug_allocator, "memory leaked");

    // For listing audio devices (wasapi.Device.Iterator). Capture threads initialize their own.
    {
        const hr = win32.CoInitializeEx(null, win32.COINIT_APARTMENTTHREADED);
        if (hr.failed) win32.panicHresult("CoInitializeEx", hr);
    }
    defer win32.CoUninitialize();

    // The recordings folder, and the disk facts' strings.
    {
        const gpa = global.gpa;
        const app_dir = knownFolderPath(gpa, &win32.FOLDERID_LocalAppData, &.{win32.L("\\" ++ app_name)});
        defer gpa.free(app_dir);
        createDir(app_dir);
        global.rec_dir = std.mem.concatWithSentinel(gpa, u16, &.{ app_dir, win32.L("\\rec") }, 0) catch @panic("out of memory");
        createDir(global.rec_dir);
        global.disk.out_dir = std.unicode.wtf16LeToWtf8Alloc(gpa, global.rec_dir) catch @panic("out of memory");

        var root_buf: [max_path]u16 = undefined;
        if (0 == win32.GetVolumePathNameW(global.rec_dir, @ptrCast(&root_buf), root_buf.len))
            win32.panicWin32("GetVolumePathName", win32.GetLastError());
        const root = std.mem.sliceTo(&root_buf, 0);

        var windir_buf: [max_path]u16 = undefined;
        const windir_len = win32.GetWindowsDirectoryW(@ptrCast(&windir_buf), windir_buf.len);
        if (windir_len == 0) win32.panicWin32("GetWindowsDirectory", win32.GetLastError());
        if (windir_len >= windir_buf.len) std.debug.panic("the Windows folder's path is too long, {d} characters", .{windir_len});
        windir_buf[windir_len] = 0;
        var sys_root_buf: [max_path]u16 = undefined;
        if (0 == win32.GetVolumePathNameW(windir_buf[0..windir_len :0], @ptrCast(&sys_root_buf), sys_root_buf.len))
            win32.panicWin32("GetVolumePathName(windir)", win32.GetLastError());
        global.disk.is_system = std.ascii.eqlIgnoreCase(
            std.mem.sliceAsBytes(std.mem.sliceTo(&sys_root_buf, 0)),
            std.mem.sliceAsBytes(root),
        );
    }
    defer {
        global.gpa.free(global.disk.out_dir);
        global.gpa.free(global.rec_dir);
    }
    refreshDisk();
    bb.init(global.gpa);
    defer bb.deinit();

    {
        const hr = win32.DWriteCreateFactory(.SHARED, win32.IID_IDWriteFactory, @ptrCast(&global.dwrite_factory));
        if (hr.failed) win32.panicHresult("DWriteCreateFactory", hr);
    }
    defer _ = global.dwrite_factory.IUnknown.Release();
    global.icon_family = findIconFont();

    const hinstance = win32.GetModuleHandleW(null);
    {
        const wc: win32.WNDCLASSEXW = .{
            .cbSize = @sizeOf(win32.WNDCLASSEXW),
            .style = .{ .VREDRAW = 1, .HREDRAW = 1 },
            .lpfnWndProc = wndProc,
            .cbClsExtra = 0,
            .cbWndExtra = 0,
            .hInstance = hinstance,
            // Set per window at its DPI instead, see setIcons.
            .hIcon = null,
            .hCursor = win32.LoadCursorW(null, win32.IDC_ARROW),
            .hbrBackground = null,
            .lpszMenuName = null,
            .lpszClassName = window_class_name,
            .hIconSm = null,
        };
        if (0 == win32.RegisterClassExW(&wc)) win32.panicWin32("RegisterClassEx", win32.GetLastError());
        var menu_wc = wc;
        menu_wc.lpfnWndProc = menuWndProc;
        menu_wc.lpszClassName = menu_class_name;
        if (0 == win32.RegisterClassExW(&menu_wc)) win32.panicWin32("RegisterClassEx(menu)", win32.GetLastError());
        var note_wc = wc;
        note_wc.lpfnWndProc = noteWndProc;
        note_wc.lpszClassName = note_class_name;
        if (0 == win32.RegisterClassExW(&note_wc)) win32.panicWin32("RegisterClassEx(note)", win32.GetLastError());
    }

    // No title bar (see WM_NCCALCSIZE/WM_NCHITTEST), but still a regular overlapped window, so
    // Windows keeps managing it: snapping, minimizing, the system menu. Maximizing makes no
    // sense for an overlay.
    const style: win32.WINDOW_STYLE = blk: {
        var s = win32.WS_OVERLAPPEDWINDOW;
        s.TABSTOP = 0; // WS_MAXIMIZEBOX
        break :blk s;
    };
    // No redirection bitmap: the client area is a DirectComposition visual backed by a
    // premultiplied-alpha surface, drawn with Direct2D/DirectWrite (see Gpu/Target). Every
    // pixel carries its own alpha, so bb.zig chooses the opacity of each item.
    const style_ex: win32.WINDOW_EX_STYLE = .{ .NOREDIRECTIONBITMAP = 1 };
    const hwnd = win32.CreateWindowExW(
        style_ex,
        window_class_name,
        win32.L("Black Box"),
        style,
        win32.CW_USEDEFAULT,
        win32.CW_USEDEFAULT,
        win32.CW_USEDEFAULT,
        win32.CW_USEDEFAULT,
        null,
        null,
        hinstance,
        null,
    ) orelse win32.panicWin32("CreateWindowEx", win32.GetLastError());
    // Only here: nothing else destroys it (see Window.quit), so it exists until the message
    // loop ends, and is gone (its WM_DESTROY done) before anything it uses is cleaned up.
    defer if (0 == win32.DestroyWindow(hwnd)) win32.panicWin32("DestroyWindow", win32.GetLastError());

    {
        // With no non-client area, the window size is the client size. FRAMECHANGED makes
        // Windows apply our WM_NCCALCSIZE, it was created with the default frame.
        const dpi = win32.dpiFromHwnd(hwnd);
        if (0 == win32.SetWindowPos(hwnd, null, 0, 0, scale(448, dpi), scale(496, dpi), .{ .NOMOVE = 1, .NOZORDER = 1, .NOACTIVATE = 1, .DRAWFRAME = 1 })) // DRAWFRAME == SWP_FRAMECHANGED
            win32.panicWin32("SetWindowPos", win32.GetLastError());
    }

    // SHOWDEFAULT: however our launcher asked (a shortcut set to minimized, or no activation).
    _ = win32.ShowWindow(hwnd, win32.SW_SHOWDEFAULT);

    // Be wary of changing this loop from the default. It isn't the only code that pumps this
    // thread's messages: modal loops (dialog.show, window drag/resize) take over dispatching, so
    // anything added here is skipped while one runs. Handle things in the window procedure.
    while (true) {
        var msg: win32.MSG = undefined;
        const result = win32.GetMessageW(&msg, null, 0, 0);
        if (result <= 0) {
            @branchHint(.unlikely);
            if (result < 0) win32.panicWin32("GetMessage", win32.GetLastError());
            break; // WM_QUIT, see Window.quit
        }
        _ = win32.TranslateMessage(&msg);
        _ = win32.DispatchMessageW(&msg);
    }
}

fn wndProc(hwnd: win32.HWND, msg: u32, wparam: win32.WPARAM, lparam: win32.LPARAM) callconv(.winapi) win32.LRESULT {
    // Messages that need no state; some arrive before WM_CREATE.
    switch (msg) {
        win32.WM_CREATE => {
            const cs: *const win32.CREATESTRUCTW = @ptrFromInt(@as(usize, @bitCast(lparam)));
            Window.create(hwnd, cs.hInstance.?);
            return 0;
        },
        win32.WM_NCCALCSIZE => {
            // The client area is the whole window: no title bar or visible frame. We can't
            // be maximized, which would need the client inset to stay on the monitor.
            if (wparam != 0) return 0;
            return win32.DefWindowProcW(hwnd, msg, wparam, lparam);
        },
        // The whole window is client area, edges included: all mouse input arrives as client
        // messages and we decide what's a resize edge or a drag (see WM_LBUTTONDOWN).
        win32.WM_NCHITTEST => return win32.HTCLIENT,
        else => {},
    }
    const w = if (global.window) |*w| w else return win32.DefWindowProcW(hwnd, msg, wparam, lparam);
    switch (msg) {
        win32.WM_DESTROY => {
            w.destroy();
            return 0;
        },
        win32.WM_TIMER => {
            switch (wparam) {
                disk_timer_id => {
                    refreshDisk();
                    if (bb.isClosing()) measureFinishing(w) else w.finishing_measured = null;
                    // A menu that closed won't be drawn again to find out, but the main window is.
                    if (w.drawing_failed) |*f| if (0 == win32.IsWindowVisible(w.hwndOf(f.which))) {
                        f.which = .main;
                    };
                    w.invalidateAll();
                },
                removing_timer_id => removingTick(w),
                else => unreachable,
            }
            return 0;
        },
        frame_msg => {
            w.frame_clock.onFrame();
            // Each try makes a new device, which takes about a tenth of a second: as often as the
            // levels move, there'd be no time left for input.
            if (w.drawing_failed != null) return 0;
            // Only when it would look different: the levels move a column at a time, about
            // ten times a second, not at the display's rate. Now, not whenever WM_PAINT's turn
            // comes (it's the lowest priority message).
            if (bb.frameChanged(recordingElapsedMs(w))) {
                win32.invalidateHwnd(hwnd);
                if (0 == win32.UpdateWindow(hwnd)) win32.panicWin32("UpdateWindow", win32.GetLastError());
            }
            if (bb.menuAnimating() and bb.menuChanged()) {
                win32.invalidateHwnd(w.menu_hwnd);
                if (0 == win32.UpdateWindow(w.menu_hwnd)) win32.panicWin32("UpdateWindow(menu)", win32.GetLastError());
            }
            return 0;
        },
        drawing_failed_msg => {
            const f = w.drawing_failed orelse return 0;
            _ = bb.closeMenu();
            var buf: [512]u8 = undefined;
            showError(w, "Couldn't draw the window", std.fmt.bufPrint(
                &buf,
                "{f}\r\n\r\nBlack Box keeps trying. If it's recording, it still is: closing it from the taskbar stops and finishes the recording.",
                .{f.problem},
            ) catch |err| switch (err) {
                error.NoSpaceLeft => dialog.ellipsize(&buf),
            }, "");
            return 0;
        },
        wasapi.status_msg => {
            const id: u32 = @intCast(wparam);
            // Gone if its source was removed after it posted.
            for (w.captures.items, 0..) |c, i| if (c.id() == id) {
                if (c == .video and c.video.screenResized()) {
                    restartCapture(w, i);
                    win32.invalidateHwnd(hwnd);
                    return 0;
                }
                const status = c.sourceStatus();
                bb.setSourceStatus(id, status);
                if (w.recording != null) switch (status) {
                    // Live after recording started (added during it, or slow to start).
                    .live => startTrack(w, c),
                    // Failed while recording: its track ends now, all it captured in its
                    // file, rather than staying open (a webcam's last fragment unwritten would
                    // keep the journal from being freed after it).
                    .failed => |message| stopTrack(c, .{ .failed = message }),
                    .starting => {},
                };
                win32.invalidateHwnd(hwnd);
            };
            return 0;
        },
        record.failed_msg => {
            // Alive: it posts finished_msg (after this) before it's destroyed.
            const r: *record.Recording = @ptrFromInt(@as(usize, @bitCast(lparam)));
            // One being finished has its problems shown together, once it is.
            if (r != w.recording) return 0;
            const f = r.failure(wparam);
            // As much as fits where it's shown.
            const message: bb.Message = .init("{f}", .{f});
            const shown = if (f.id != 0)
                if (r.sourceOf(f.id)) |source_id| bb.setSourceRecordError(source_id, message) else false
            else blk: {
                // If it stops, the recording can't go on.
                if (f.stops) bb.recordingFailed(message) else bb.setProblem(message);
                break :blk true;
            };
            if (shown) {
                r.setShown(wparam);
            } else if (RecordingProblems.take(r)) |problems| problems.showAndFree(w);
            syncWindow(w);
            return 0;
        },
        record.finished_msg => {
            const r: *record.Recording = @ptrFromInt(@as(usize, @bitCast(lparam)));
            for (w.finishing.items, 0..) |f, i| if (f == r) {
                _ = w.finishing.swapRemove(i);
                const problems: ?RecordingProblems = .take(r);
                // First, or its folder would stay locked: recovering it couldn't be tried while
                // the window's open.
                r.destroy(checkRecordingLeaks);
                if (problems) |some| {
                    some.showAndFree(w);
                } else if (bb.isClosing() and w.finishing.items.len == 0) {
                    // Quitting waited for this (see Window.quit).
                    win32.PostQuitMessage(0);
                }
                return 0;
            };
            unreachable;
        },
        win32.WM_MOUSEMOVE => {
            if (!w.tracking_mouse) {
                var tme: win32.TRACKMOUSEEVENT = .{
                    .cbSize = @sizeOf(win32.TRACKMOUSEEVENT),
                    .dwFlags = .{ .LEAVE = 1 },
                    .hwndTrack = hwnd,
                    .dwHoverTime = 0,
                };
                if (0 == win32.TrackMouseEvent(&tme)) win32.panicWin32("TrackMouseEvent", win32.GetLastError());
                w.tracking_mouse = true;
            }
            const pt = win32.pointFromLparam(lparam);
            if (bb.onMouseMove(pt.x, pt.y)) win32.invalidateHwnd(hwnd);
            return 0;
        },
        win32.WM_MOUSELEAVE => {
            w.tracking_mouse = false;
            if (bb.onMouseLeave()) win32.invalidateHwnd(hwnd);
            return 0;
        },
        win32.WM_LBUTTONDOWN => {
            const pt = win32.pointFromLparam(lparam);
            // Resize edges and empty space hand the press to Windows' own resize/move loop,
            // as if it were on a frame or title bar we don't draw.
            const system_hit: ?u32 = resizeEdge(w, pt) orelse if (bb.isDragArea(pt.x, pt.y)) win32.HTCAPTION else null;
            if (system_hit) |hit| {
                var screen_pt = pt;
                if (0 == win32.ClientToScreen(hwnd, &screen_pt)) win32.panicWin32("ClientToScreen", win32.GetLastError());
                // Return right away: the window may be gone once the loop ends.
                return win32.DefWindowProcW(hwnd, win32.WM_NCLBUTTONDOWN, hit, lparamFromPoint(screen_pt));
            }
            if (bb.onMouseDown(pt.x, pt.y)) syncWindow(w);
            return 0;
        },
        win32.WM_LBUTTONUP => {
            const pt = win32.pointFromLparam(lparam);
            if (bb.onMouseUp(pt.x, pt.y)) syncWindow(w);
            return 0;
        },
        win32.WM_KEYDOWN => {
            // We keep the keyboard while a menu is open, it never activates.
            switch (wparam) {
                @intFromEnum(win32.VK_ESCAPE) => if (bb.closeMenu()) syncWindow(w),
                @intFromEnum(win32.VK_SPACE), @intFromEnum(win32.VK_RETURN) => if (bb.onKeyActivate()) syncWindow(w),
                else => {},
            }
            return 0;
        },
        win32.WM_SETCURSOR => {
            if (win32.loword(lparam) != win32.HTCLIENT) return win32.DefWindowProcW(hwnd, msg, wparam, lparam);
            // Not GetCursorPos: it fails while the lock screen or an admin prompt is up.
            var pt = win32.pointFromLparam(win32.GetMessagePos());
            if (0 == win32.ScreenToClient(hwnd, &pt)) win32.panicWin32("ScreenToClient", win32.GetLastError());
            const cursor: [*:0]align(1) const u16 = if (resizeEdge(w, pt)) |edge| switch (edge) {
                win32.HTLEFT, win32.HTRIGHT => win32.IDC_SIZEWE,
                win32.HTTOP, win32.HTBOTTOM => win32.IDC_SIZENS,
                win32.HTTOPLEFT, win32.HTBOTTOMRIGHT => win32.IDC_SIZENWSE,
                win32.HTTOPRIGHT, win32.HTBOTTOMLEFT => win32.IDC_SIZENESW,
                else => unreachable,
            } else win32.IDC_ARROW;
            _ = win32.SetCursor(win32.LoadCursorW(null, cursor));
            return 1;
        },
        win32.WM_GETMINMAXINFO => {
            // Collapsed, the height is fixed to just the controls; the width stays resizable.
            if (w.collapsed) {
                const info: *win32.MINMAXINFO = @ptrFromInt(@as(usize, @bitCast(lparam)));
                const h = nonClientHeight(hwnd) + bb.collapsedHeight(win32.dpiFromHwnd(hwnd));
                info.ptMinTrackSize.y = h;
                info.ptMaxTrackSize.y = h;
            }
            return 0;
        },
        win32.WM_DPICHANGED => {
            const rect: *const win32.RECT = @ptrFromInt(@as(usize, @bitCast(lparam)));
            if (0 == win32.SetWindowPos(hwnd, null, rect.left, rect.top, rect.right - rect.left, rect.bottom - rect.top, .{ .NOZORDER = 1, .NOACTIVATE = 1 }))
                win32.panicWin32("SetWindowPos", win32.GetLastError());
            setIcons(w);
            win32.invalidateHwnd(hwnd);
            return 0;
        },
        win32.WM_PAINT => {
            paint(w, .main);
            return 0;
        },
        // Alt+F4, the taskbar's close. Not DefWindowProc, which would destroy the window:
        // main does that.
        win32.WM_CLOSE => {
            // As the menu's Quit, never its Force Quit: closing the window again while the files
            // finish keeps waiting for them.
            bb.requestQuit();
            syncWindow(w);
            return 0;
        },
        else => return win32.DefWindowProcW(hwnd, msg, wparam, lparam),
    }
}

/// The popup showing bb's open menu. Like a native menu (and Tuple's popups), it holds the
/// mouse capture while shown, so every click comes here, even outside it. Losing the capture,
/// to a click outside or anything else (Alt+Tab, another window taking it), is the one way it
/// closes without a choice, see WM_CAPTURECHANGED. It lives within the main window's
/// lifetime (it's created in its WM_CREATE and destroyed before its WM_DESTROY), so its
/// messages can use the main window's state, apart from those during its own creation.
fn menuWndProc(hwnd: win32.HWND, msg: u32, wparam: win32.WPARAM, lparam: win32.LPARAM) callconv(.winapi) win32.LRESULT {
    switch (msg) {
        win32.WM_MOUSEMOVE => {
            const pt = win32.pointFromLparam(lparam);
            if (bb.onMenuMouseMove(pt.x, pt.y)) win32.invalidateHwnd(hwnd);
            return 0;
        },
        win32.WM_LBUTTONDOWN => {
            const pt = win32.pointFromLparam(lparam);
            const size = win32.getClientSize(hwnd);
            if (pt.x < 0 or pt.y < 0 or pt.x >= size.cx or pt.y >= size.cy) {
                // Outside: just close the menu (the click isn't passed on).
                if (0 == win32.ReleaseCapture()) win32.panicWin32("ReleaseCapture", win32.GetLastError());
                return 0;
            }
            bb.onMenuMouseDown(pt.x, pt.y);
            return 0;
        },
        win32.WM_LBUTTONUP => {
            const pt = win32.pointFromLparam(lparam);
            if (bb.onMenuMouseUp(pt.x, pt.y)) syncWindow(&global.window.?);
            return 0;
        },
        win32.WM_CAPTURECHANGED => {
            const w = &global.window.?;
            if (w.menu_shown != null) {
                _ = bb.closeMenu();
                syncWindow(w);
            }
            return 0;
        },
        win32.WM_MOUSEACTIVATE => return win32.MA_NOACTIVATE,
        // Alt+F4 can't close it, it only hides when the menu closes.
        win32.WM_CLOSE => return 0,
        win32.WM_PAINT => {
            paint(&global.window.?, .menu);
            return 0;
        },
        else => return win32.DefWindowProcW(hwnd, msg, wparam, lparam),
    }
}

/// The note beside a menu (bb.menuNote): something to read, not click. The menu has the mouse
/// capture while it's open, so the note gets no clicks; it never takes activation. Lives as
/// the menu does.
fn noteWndProc(hwnd: win32.HWND, msg: u32, wparam: win32.WPARAM, lparam: win32.LPARAM) callconv(.winapi) win32.LRESULT {
    switch (msg) {
        win32.WM_MOUSEACTIVATE => return win32.MA_NOACTIVATE,
        win32.WM_CLOSE => return 0,
        win32.WM_PAINT => {
            paint(&global.window.?, .note);
            return 0;
        },
        else => return win32.DefWindowProcW(hwnd, msg, wparam, lparam),
    }
}

/// While quitting waits for the recording's files: how much finishing them has left, and from
/// how fast that went down since the first measure, about how long, for bb (once a second, on
/// the disk timer). Since the first, not the last: the compressor reads in bursts (a second of
/// video, then little), and one second's rate would swing the estimate with them.
fn measureFinishing(w: *Window) void {
    var bytes: u64 = 0;
    for (w.finishing.items) |r| bytes += r.bytesLeft();
    const now = record.qpc100ns();
    const first = w.finishing_measured orelse {
        w.finishing_measured = .{ .bytes = bytes, .qpc = now };
        bb.setFinishingLeft(.{ .bytes = bytes, .seconds = null });
        return win32.invalidateHwnd(w.note_hwnd);
    };
    const seconds: ?u64 = blk: {
        if (bytes >= first.bytes or now <= first.qpc) break :blk null;
        const done: f64 = @floatFromInt(first.bytes - bytes);
        const elapsed: f64 = @floatFromInt(now - first.qpc);
        break :blk @intFromFloat(@ceil(@as(f64, @floatFromInt(bytes)) * elapsed / done / 10_000_000));
    };
    bb.setFinishingLeft(.{ .bytes = bytes, .seconds = seconds });
    // Its note, if Force Quit's is showing.
    win32.invalidateHwnd(w.note_hwnd);
}

/// Starts or stops recording to match bb. A stopped recording's files are finished in the
/// background; it waits in Window.finishing until record.finished_msg.
fn syncRecording(w: *Window) void {
    if (bb.isRecording() and w.recording == null) {
        startRecording(w);
    } else if (!bb.isRecording() and w.recording != null) {
        stopRecording(w);
    }
}

fn startRecording(w: *Window) void {
    w.recording = switch (record.Recording.create(w.hwnd, global.rec_dir)) {
        .ok => |r| r,
        .failed => |m| return bb.recordingFailed(m),
    };
    // Those not live yet start when they are, see wasapi.status_msg.
    for (w.captures.items) |c| {
        if (c.isLive()) startTrack(w, c);
    }
}

/// A source's capture: audio (WASAPI), or video (a webcam or a screen). Both post
/// wasapi.status_msg and give a recorder what they capture.
const Capture = union(enum) {
    audio: *wasapi.Capture,
    video: *video.Capture,

    fn id(c: Capture) u32 {
        return switch (c) {
            inline else => |x| x.id,
        };
    }
    fn isLive(c: Capture) bool {
        return switch (c) {
            .audio => |a| a.status.load(.acquire) == .live,
            .video => |v| v.isLive(),
        };
    }
    fn sourceStatus(c: Capture) bb.SourceStatus {
        return switch (c) {
            inline else => |x| x.sourceStatus(),
        };
    }
    /// The window thread's to read, see attachRecorder.
    fn recorder(c: Capture) ?*record.AudioPoolSource {
        return switch (c) {
            .audio => |a| a.recorder,
            .video => |v| v.recorderSource(),
        };
    }
    fn detachRecorder(c: Capture) ?*record.AudioPoolSource {
        return switch (c) {
            inline else => |x| x.detachRecorder(),
        };
    }
    fn destroy(c: Capture) void {
        switch (c) {
            inline else => |x| x.destroy(global.gpa),
        }
    }
};

/// Records a live capture's source, once per recording.
fn startTrack(w: *Window, c: Capture) void {
    const r = w.recording.?;
    if (c.recorder() != null) return;
    const src = for (bb.sources()) |*src| {
        if (src.id == c.id()) break src;
    } else return; // removed
    const media: record.TrackInfo.Media = switch (c) {
        .audio => |a| .{ .audio = .{
            .input = a.input,
            .device_format = src.device.format,
            .raw = a.raw,
        } },
        // Failed since it was seen live: no track.
        .video => |v| .{ .video = v.trackVideo() orelse return },
    };
    const tw = r.addTrack(c.id(), .{
        .media = media,
        .device_id = src.device.id,
        .device_name = src.name(),
        .novideo = switch (c) {
            .audio => &.{},
            .video => |v| v.noVideo(),
        },
        .color = if (src.kind == .screen) .bt709 else .unknown,
        .video_source = if (src.kind == .screen) .screen else .webcam,
    }) orelse return;
    switch (c) {
        .audio => |a| a.attachRecorder(tw),
        .video => |v| v.attachRecorder(tw, r.start_qpc),
    }
}

/// Stops recording a capture's track (see requestStop and finishStop).
fn stopTrack(c: Capture, why: record.AudioPoolSource.CloseReason) void {
    requestStop(c);
    finishStop(c, video.Capture.drainDeadline(), why);
}

/// A webcam's encoder is drained into its track before it stops, so the frames it holds reach
/// the file: this asks for it. Stopping several, ask them all first, so they drain at once.
fn requestStop(c: Capture) void {
    switch (c) {
        .audio => {},
        .video => |v| v.requestDrain(),
    }
}

/// After requestStop: waits for a webcam's drain (until `deadline`, one for all the webcams
/// stopping), then the track ends, saying why (see record.AudioPoolSource.close).
fn finishStop(c: Capture, deadline: u64, why: record.AudioPoolSource.CloseReason) void {
    switch (c) {
        .audio => {},
        .video => |v| v.waitDrained(deadline),
    }
    if (c.detachRecorder()) |tw| tw.close(why);
}

/// A webcam whose source was removed. Its encoder drains into its track (requestStop), then
/// its track ends (finishStop) and its thread is asked to stop, then it's destroyed once the
/// thread has ended (closing the camera takes a few hundred milliseconds): each step when
/// it's ready, checked on a timer (removingTick), so the window isn't held up meanwhile.
const Removing = struct {
    capture: *video.Capture,
    /// For the drain, see Capture.waitDrained.
    deadline: u64,
    /// Its track ended and its thread asked to stop.
    stopping: bool = false,

    /// Its track ends now, the drain done or not (past `deadline`), and its thread stops.
    fn finish(rm: *Removing, deadline: u64) void {
        finishStop(.{ .video = rm.capture }, deadline, .removed);
        rm.capture.requestStop();
        rm.stopping = true;
    }
};

fn startRemoving(w: *Window, c: *video.Capture) void {
    requestStop(.{ .video = c });
    w.removing.append(global.gpa, .{ .capture = c, .deadline = video.Capture.drainDeadline() }) catch @panic("out of memory");
    if (0 == win32.SetTimer(w.hwnd, removing_timer_id, removing_check_ms, null)) win32.panicWin32("SetTimer(removing)", win32.GetLastError());
}

/// Replaces a capture whose screen changed its resolution. Recording, its track goes on in another
/// file, or in the one it had at this resolution (see record.Recording.addTrack).
fn restartCapture(w: *Window, index: usize) void {
    const c = w.captures.swapRemove(index);
    const status = c.sourceStatus();
    stopTrack(c, .{ .failed = status.failed });
    startRemoving(w, c.video);
    bb.setSourceStatus(c.id(), .starting);
    syncCaptures(w);
}

/// Moves each removed webcam on a step, if it's ready to (see Removing).
fn removingTick(w: *Window) void {
    const now = record.qpc100ns();
    var i: usize = 0;
    while (i < w.removing.items.len) {
        const rm = &w.removing.items[i];
        if (!rm.stopping and (rm.capture.drainDone() or now >= rm.deadline)) rm.finish(now);
        if (rm.stopping and rm.capture.hasExited()) {
            rm.capture.destroy(global.gpa);
            _ = w.removing.swapRemove(i);
        } else {
            i += 1;
        }
    }
    if (w.removing.items.len == 0 and 0 == win32.KillTimer(w.hwnd, removing_timer_id))
        win32.panicWin32("KillTimer(removing)", win32.GetLastError());
}

fn stopRecording(w: *Window) void {
    const r = w.recording.?;
    for (w.captures.items) |c| requestStop(c);
    const deadline = video.Capture.drainDeadline();
    // Still going: their tracks end with the recording.
    for (w.captures.items) |c| finishStop(c, deadline, .recording_end);
    // Removed webcams still draining into this recording's tracks: those end now too.
    for (w.removing.items) |*rm| if (!rm.stopping) rm.finish(@max(deadline, rm.deadline));
    r.stop();
    w.finishing.append(global.gpa, r) catch @panic("out of memory");
    w.recording = null;
}

fn checkRecordingLeaks(debug_allocator: *record.DebugAllocator) void {
    checkLeaks(debug_allocator, "the recording leaked memory");
}

/// Starts and stops captures to match bb's sources.
fn syncCaptures(w: *Window) void {
    // Stop captures whose source is gone.
    var i: usize = 0;
    while (i < w.captures.items.len) {
        const c = w.captures.items[i];
        const exists = for (bb.sources()) |s| {
            if (s.id == c.id()) break true;
        } else false;
        if (exists) {
            i += 1;
        } else {
            switch (c) {
                .audio => {
                    stopTrack(c, .removed);
                    c.destroy();
                },
                // Drains and stops without holding up the window.
                .video => |v| startRemoving(w, v),
            }
            _ = w.captures.swapRemove(i);
        }
    }
    // Start captures for new sources. A failed capture stays in the list (stopped), so it
    // isn't retried until its source is removed and added again.
    for (bb.sources()) |s| {
        const has_capture = for (w.captures.items) |c| {
            if (c.id() == s.id) break true;
        } else false;
        if (has_capture) continue;
        w.captures.ensureUnusedCapacity(global.gpa, 1) catch @panic("out of memory");
        switch (s.kind) {
            .microphone, .system_audio => {
                const endpoint: wasapi.Endpoint = if (s.kind == .microphone) .microphone else .output;
                const c = wasapi.Capture.create(global.gpa, s.id, endpoint, s.device.id, w.hwnd);
                w.captures.appendAssumeCapacity(.{ .audio = c });
                bb.setSourceMeter(s.id, &c.meter);
            },
            .webcam, .screen => {
                const device_id = std.unicode.wtf8ToWtf16LeAllocZ(global.gpa, s.device.id) catch |e| switch (e) {
                    error.OutOfMemory => @panic("out of memory"),
                    error.InvalidWtf8 => unreachable, // made from UTF-16 when it was listed
                };
                const c = video.Capture.create(global.gpa, s.id, if (s.kind == .webcam) .{ .webcam = device_id } else .{ .screen = device_id }, w.hwnd);
                w.captures.appendAssumeCapacity(.{ .video = c });
                // The capture outlives the source (it's removed after, see Removing).
                bb.setSourceVideoCounts(s.id, &c.counts);
            },
        }
    }
}

/// Gives the window the app's icon at the sizes Windows wants at its monitor's DPI: big for
/// the taskbar and Alt+Tab, small for the system menu. On creation, and when the DPI changes
/// (class icons can't follow: they'd be at the system DPI, scaled blurry elsewhere). Explorer
/// takes the icon from the exe itself, picking its own size.
fn setIcons(w: *Window) void {
    const dpi = win32.dpiFromHwnd(w.hwnd);
    const big = loadIcon(w.hinstance, win32.GetSystemMetricsForDpi(win32.SM_CXICON, dpi));
    const small = loadIcon(w.hinstance, win32.GetSystemMetricsForDpi(win32.SM_CXSMICON, dpi));
    _ = win32.SendMessageW(w.hwnd, win32.WM_SETICON, win32.ICON_BIG, @bitCast(@intFromPtr(big)));
    _ = win32.SendMessageW(w.hwnd, win32.WM_SETICON, win32.ICON_SMALL, @bitCast(@intFromPtr(small)));
    // The window holds the new ones now.
    if (w.icon_big) |i| destroyIcon(i);
    if (w.icon_small) |i| destroyIcon(i);
    w.icon_big = big;
    w.icon_small = small;
}

/// The app's icon (resource 1, src/win32.rc) at `size` pixels square, from the .ico's best
/// size for it. Ours: freed with destroyIcon.
fn loadIcon(hinstance: win32.HINSTANCE, size: i32) win32.HICON {
    const h = win32.LoadImageW(hinstance, @ptrFromInt(1), .ICON, size, size, .{}) orelse
        win32.panicWin32("LoadImage(icon)", win32.GetLastError());
    return @ptrCast(h);
}

fn destroyIcon(icon: win32.HICON) void {
    if (0 == win32.DestroyIcon(icon)) win32.panicWin32("DestroyIcon", win32.GetLastError());
}

/// Stops the open menu's device meters, if any: everything they held goes.
fn stopMeters(w: *Window) void {
    const m = w.meters orelse return;
    // bb lets go first (closeMenu already has, if the menu closed).
    bb.setDeviceLevels(null);
    m.stop();
    w.meters = null;
}

fn hideMenu(w: *Window) void {
    if (w.menu_shown == null) return;
    // Before releasing: WM_CAPTURECHANGED checks it.
    w.menu_shown = null;
    if (win32.GetCapture() == w.menu_hwnd) {
        if (0 == win32.ReleaseCapture()) win32.panicWin32("ReleaseCapture", win32.GetLastError());
    }
    _ = win32.ShowWindow(w.menu_hwnd, win32.SW_HIDE);
    _ = win32.ShowWindow(w.note_hwnd, win32.SW_HIDE);
    w.note_shown = false;
    // After hiding, so a slow device can't hold the menu on screen.
    stopMeters(w);
    w.frame_clock.setAnimating(bb.animating());
}

/// Shows, moves or hides the menu popup to match bb's open menu.
fn syncMenu(w: *Window) void {
    const menu = bb.openMenu() orelse return hideMenu(w);
    // A dialog is open: the menu would take the mouse from it.
    if (0 == win32.IsWindowEnabled(w.hwnd)) return;
    if (w.menu_shown) |shown| if (std.meta.eql(shown, menu)) {
        // The same menu, but bb's mode can change it while it's open (closing ends: Force Quit
        // is Quit again, its note goes).
        if ((bb.menuNote() != null) != w.note_shown) {
            syncNote(w);
            win32.invalidateHwnd(w.menu_hwnd);
        }
        return;
    };
    // A different menu: the last one's levels, if any, go.
    stopMeters(w);
    w.menu_shown = menu;
    // Live levels while choosing a device (see DeviceMeters for what metering a microphone
    // involves).
    if (menu == .devices) {
        const endpoint: ?wasapi.Endpoint = switch (menu.devices) {
            .microphone => .microphone,
            .system_audio => .output,
            // No levels to show.
            .webcam, .screen => null,
        };
        if (endpoint) |e| {
            const m = wasapi.DeviceMeters.start(global.gpa, e, bb.listedDevices());
            w.meters = m;
            bb.setDeviceLevels(m.levels);
        }
    }

    // Laid out at our window's DPI, see paint.
    const dpi = win32.dpiFromHwnd(w.hwnd);
    const r = bb.menuRect(dpi, TextMeasure{ .formats = w.textFormats(dpi) });
    var anchor: win32.POINT = .{ .x = r.left, .y = r.top };
    if (0 == win32.ClientToScreen(w.hwnd, &anchor)) win32.panicWin32("ClientToScreen", win32.GetLastError());
    const size: win32.SIZE = .{ .cx = r.right - r.left, .cy = r.bottom - r.top };
    // Moves it back onto the monitor's work area if it would hang off.
    var placed: win32.RECT = undefined;
    if (0 == win32.CalculatePopupWindowPosition(&anchor, &size, @bitCast(win32.TPM_WORKAREA), null, &placed))
        win32.panicWin32("CalculatePopupWindowPosition", win32.GetLastError());
    if (0 == win32.SetWindowPos(w.menu_hwnd, null, placed.left, placed.top, size.cx, size.cy, .{ .SHOWWINDOW = 1, .NOACTIVATE = 1 }))
        win32.panicWin32("SetWindowPos(menu)", win32.GetLastError());
    win32.invalidateHwnd(w.menu_hwnd);
    syncNote(w);
    // Frames for what it shows live (levels, a webcam's counts), see bb.menuAnimating.
    w.frame_clock.setAnimating(bb.animating());
    // Only if it doesn't have it already, from a menu it showed before this one (picking a
    // device after Add): setting it again, while we're in the background at least, loses it.
    if (win32.GetCapture() == w.menu_hwnd) return;
    _ = win32.SetCapture(w.menu_hwnd);
    const capture = win32.GetCapture();
    if (capture != w.menu_hwnd) std.debug.panic("the menu ({*}) didn't get the mouse capture for menu {t}, {?*} has it", .{ w.menu_hwnd, menu, capture });
}

/// Shows the note (bb.menuNote) below the menu, their right edges together, or hides it if
/// the menu has none.
fn syncNote(w: *Window) void {
    if (bb.menuNote() == null) {
        _ = win32.ShowWindow(w.note_hwnd, win32.SW_HIDE);
        w.note_shown = false;
        return;
    }
    var menu: win32.RECT = undefined;
    if (0 == win32.GetWindowRect(w.menu_hwnd, &menu)) win32.panicWin32("GetWindowRect(menu)", win32.GetLastError());
    // Laid out at our window's DPI, as the menu.
    const dpi = win32.dpiFromHwnd(w.hwnd);
    const note = bb.noteSize(dpi, TextMeasure{ .formats = w.textFormats(dpi) });
    const anchor: win32.POINT = .{ .x = menu.right - note.w, .y = menu.bottom + scale(4, dpi) };
    const size: win32.SIZE = .{ .cx = note.w, .cy = note.h };
    var placed: win32.RECT = undefined;
    if (0 == win32.CalculatePopupWindowPosition(&anchor, &size, @bitCast(win32.TPM_WORKAREA), null, &placed))
        win32.panicWin32("CalculatePopupWindowPosition(note)", win32.GetLastError());
    if (0 == win32.SetWindowPos(w.note_hwnd, null, placed.left, placed.top, note.w, note.h, .{ .SHOWWINDOW = 1, .NOACTIVATE = 1 }))
        win32.panicWin32("SetWindowPos(note)", win32.GetLastError());
    win32.invalidateHwnd(w.note_hwnd);
    w.note_shown = true;
}

/// Stands in for the frame we don't draw: the resize edge (an HT* value) under `pt`, if any.
fn resizeEdge(w: *const Window, pt: win32.POINT) ?u32 {
    const size = win32.getClientSize(w.hwnd);
    const border = scale(6, win32.dpiFromHwnd(w.hwnd));
    const left = pt.x < border;
    const right = pt.x >= size.cx - border;
    // Collapsed, the height is fixed.
    const top = !w.collapsed and pt.y < border;
    const bottom = !w.collapsed and pt.y >= size.cy - border;
    if (top and left) return win32.HTTOPLEFT;
    if (top and right) return win32.HTTOPRIGHT;
    if (bottom and left) return win32.HTBOTTOMLEFT;
    if (bottom and right) return win32.HTBOTTOMRIGHT;
    if (left) return win32.HTLEFT;
    if (right) return win32.HTRIGHT;
    if (top) return win32.HTTOP;
    if (bottom) return win32.HTBOTTOM;
    return null;
}

fn ask(w: *Window, c: bb.Confirm) bool {
    var buf: [512]u8 = undefined;
    const t = bb.confirmText(c, &buf);
    var title: [64]u16 = undefined;
    var message: [buf.len]u16 = undefined;
    var yes_label: [16]u16 = undefined;
    _ = bb.closeMenu();
    switch (showDialog(w, .{
        .title = wtf16(&title, t.title),
        .message = wtf16(&message, t.message),
        .buttons = &.{
            .{ .label = wtf16(&yes_label, t.yes_label), .style = .danger },
            .{ .label = win32.L("Cancel"), .style = .normal },
        },
    })) {
        .button => |i| return i == 0,
        .dismissed => return false,
        .close_when => unreachable,
        .failed => |p| {
            bb.setProblem(.init("{f}, so couldn't ask \"{s}\"", .{ p, t.title }));
            return false;
        },
    }
}

/// What the user hasn't been shown yet. Apart from the recording, which may be gone by the time
/// the window closes.
const RecordingProblems = struct {
    text: []u8,
    folder: []u8,

    /// Null if there's nothing.
    fn take(r: *record.Recording) ?RecordingProblems {
        var text: std.Io.Writer.Allocating = .init(global.gpa);
        r.writeUnshown(&text.writer) catch |err| switch (err) {
            error.WriteFailed => @panic("out of memory"),
        };
        if (text.written().len == 0) return null;
        return .{
            .text = text.toOwnedSlice() catch @panic("out of memory"),
            .folder = std.fmt.allocPrint(global.gpa, "The recording is in {f}", .{std.unicode.fmtUtf16Le(r.dir)}) catch @panic("out of memory"),
        };
    }

    fn showAndFree(problems: RecordingProblems, w: *Window) void {
        defer global.gpa.free(problems.text);
        defer global.gpa.free(problems.folder);
        bb.stopClosing();
        _ = bb.closeMenu();
        showError(w, "Problem with a recording", problems.text, problems.folder);
    }
};

/// `muted_message` stays in view when `message` is too long to.
fn showError(w: *Window, title: []const u8, message: []const u8, muted_message: []const u8) void {
    const peb = std.os.windows.peb();
    // On the heap: a recording can have any number of problems.
    var arena_instance: std.heap.ArenaAllocator = .init(global.gpa);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();
    const separator = if (muted_message.len == 0) "" else "\r\n\r\n";
    const details = std.fmt.allocPrint(arena, "Black Box ({t}), Windows {d}.{d}.{d}\r\n\r\n{s}\r\n{s}{s}{s}", .{
        builtin.cpu.arch, peb.OSMajorVersion, peb.OSMinorVersion, peb.OSBuildNumber,
        title,            message,            separator,          muted_message,
    }) catch @panic("out of memory");
    switch (showDialog(w, .{
        .title = wtf16Alloc(arena, title),
        .message = wtf16Alloc(arena, message),
        .muted_message = wtf16Alloc(arena, muted_message),
        .buttons = &.{
            .{ .label = win32.L("Copy details"), .style = .normal, .text_to_copy = wtf16Alloc(arena, details) },
            .{ .label = win32.L("Close"), .style = .primary },
        },
    })) {
        .button, .dismissed => {},
        .close_when => unreachable,
        .failed => |p| {
            bb.setProblem(.init("{s}: {s} ({f})", .{ title, std.mem.sliceTo(message, '\r'), p }));
            win32.invalidateHwnd(w.hwnd);
        },
    }
}

fn wtf16(buf: []u16, wtf8: []const u8) []const u16 {
    if (wtf8.len > buf.len) std.debug.panic("{d} bytes don't fit in {d}: {s}", .{ wtf8.len, buf.len, wtf8 });
    return buf[0 .. std.unicode.wtf8ToWtf16Le(buf, wtf8) catch |err| std.debug.panic("{t}: {s}", .{ err, wtf8 })];
}

fn wtf16Alloc(arena: std.mem.Allocator, wtf8: []const u8) []const u16 {
    return std.unicode.wtf8ToWtf16LeAlloc(arena, wtf8) catch |err| switch (err) {
        error.OutOfMemory => @panic("out of memory"),
        error.InvalidWtf8 => std.debug.panic("invalid WTF-8: {s}", .{wtf8}),
    };
}

/// Messages are still handled while it's open, so syncWindow can run again before it returns,
/// and another dialog can open over it.
fn showDialog(w: *Window, spec: dialog.Spec) dialog.Result {
    hideMenu(w);
    const under = w.dialog_hwnd;
    defer w.dialog_hwnd = under;
    return dialog.show(.{
        .window_title = win32.L("Black Box"),
        .owner = under orelse w.hwnd,
        .before_show = beforeShowDialog,
    }, spec);
}

fn beforeShowDialog(hwnd: win32.HWND) void {
    global.window.?.dialog_hwnd = hwnd;
    applyCaptureExclusion(hwnd);
}

/// For bb's devices menu. A device that can't be read goes in `problems`, and the others are
/// still listed.
fn listDevices(kind: bb.SourceKind, problems: *video.ProblemLog, p: *video.Problem) error{Failed}!void {
    switch (kind) {
        .microphone, .system_audio => {
            var it: wasapi.Device.Iterator = try .init(if (kind == .microphone) .microphone else .output, p);
            defer it.deinit();
            try addAudioDevices(&it, problems, p);
        },
        .webcam => {
            var it: webcam.Device.Iterator = try .init(p);
            defer it.deinit();
            addWebcams(&it, problems, p);
        },
        .screen => {
            var it: screen.Monitor.Iterator = try .init(p);
            defer it.deinit();
            try addScreens(&it, problems, p);
        },
    }
}

fn addAudioDevices(it: *wasapi.Device.Iterator, problems: *video.ProblemLog, p: *video.Problem) error{Failed}!void {
    while (try it.next(p)) |device| {
        var details = device.details(p) catch |err| switch (err) {
            error.Failed => {
                problems.add(p.*);
                continue;
            },
        };
        defer details.deinit();
        bb.addDevice(.{
            .name = allocUtf8(details.name()),
            .id = allocUtf8(details.id),
            .format = details.format,
            .form = details.form,
            .default = details.default,
        });
    }
}

fn addWebcams(it: *webcam.Device.Iterator, problems: *video.ProblemLog, p: *video.Problem) void {
    while (it.next()) |device| {
        var details = device.details(p) catch |err| switch (err) {
            error.Failed => {
                problems.add(p.*);
                continue;
            },
        };
        defer details.deinit();
        bb.addDevice(.{ .name = allocUtf8(details.name), .id = allocUtf8(details.id), .format = null });
    }
}

fn addScreens(it: *screen.Monitor.Iterator, problems: *video.ProblemLog, p: *video.Problem) error{Failed}!void {
    while (try it.next(p)) |monitor| {
        const details = monitor.details(global.gpa, p) catch |err| switch (err) {
            error.Failed => {
                problems.add(p.*);
                continue;
            },
        };
        // A laptop's own may have no name.
        const name = if (details.name().len > 0) details.name() else win32.L("Screen");
        bb.addDevice(.{ .name = allocUtf8(name), .id = allocUtf8(monitor.id()), .format = null, .default = monitor.main });
    }
}

fn allocUtf8(wide: []const u16) []const u8 {
    return std.unicode.wtf16LeToWtf8Alloc(global.gpa, wide) catch @panic("out of memory");
}

/// Applies bb's window state (quit, device lists, menu, captures, minimize, always on top,
/// capture exclusion, collapsed) when it's changed, and repaints. Call after any bb input that changed something.
fn syncWindow(w: *Window) void {
    if (bb.takeConfirm()) |c| if (ask(w, c)) bb.confirmed(c);
    if (bb.takeQuitRequest()) |q| switch (q) {
        .quit => return w.quit(),
        // Now, not waiting for the recording's files: they're left as a crash leaves them,
        // which is how they're written to be left at any moment (`blackbox recover`
        // finishes them). As a crash ends it, too: TerminateProcess, not ExitProcess
        // (std.process.exit), which runs DLLs' detach code after killing the other threads,
        // and that can wait forever on a lock one of them held (in Media Foundation, D3D).
        .force_quit => {
            _ = win32.TerminateProcess(win32.GetCurrentProcess(), 0);
            win32.panicWin32("TerminateProcess", win32.GetLastError());
        },
    };
    const hwnd = w.hwnd;
    win32.invalidateHwnd(hwnd);
    // Before syncMenu: the list is the menu.
    if (bb.takeDeviceListRequest()) |kind| {
        var buf: [2048]u8 = undefined;
        var problems: video.ProblemLog = .{ .fixed = .fixed(&buf) };
        const all_title, const some_title = switch (kind) {
            .microphone => .{ "Couldn't list microphones", "Couldn't list all microphones" },
            .system_audio => .{ "Couldn't list outputs", "Couldn't list all outputs" },
            .webcam => .{ "Couldn't list webcams", "Couldn't list all webcams" },
            .screen => .{ "Couldn't list screens", "Couldn't list all screens" },
        };
        var p: video.Problem = undefined;
        listDevices(kind, &problems, &p) catch |err| switch (err) {
            error.Failed => problems.add(p),
        };
        if (problems.fixed.end > 0) {
            const some = bb.listedDevices().len > 0;
            // Not a menu saying there are none.
            if (!some) _ = bb.closeMenu();
            showError(
                w,
                if (some) some_title else all_title,
                if (problems.cut_short) dialog.ellipsize(&buf) else problems.fixed.buffered(),
                "",
            );
        }
    }
    syncMenu(w);
    syncCaptures(w);
    syncRecording(w);
    if (bb.takeMinimize()) _ = win32.ShowWindow(hwnd, win32.SW_MINIMIZE);
    const always_on_top = bb.settings().always_on_top;
    if (always_on_top != w.always_on_top) {
        w.always_on_top = always_on_top;
        const after = if (always_on_top) win32.HWND_TOPMOST else win32.HWND_NOTOPMOST;
        if (0 == win32.SetWindowPos(hwnd, after, 0, 0, 0, 0, .{ .NOMOVE = 1, .NOSIZE = 1, .NOACTIVATE = 1 }))
            win32.panicWin32("SetWindowPos(topmost)", win32.GetLastError());
    }
    const exclude_from_capture = bb.settings().exclude_from_capture;
    if (exclude_from_capture != w.exclude_from_capture) {
        w.exclude_from_capture = exclude_from_capture;
        applyCaptureExclusion(hwnd);
        applyCaptureExclusion(w.menu_hwnd);
        applyCaptureExclusion(w.note_hwnd);
    }
    const collapsed = bb.settings().collapsed;
    // Collapsed, its warnings coming and going change its height.
    const collapsed_h = if (collapsed) bb.collapsedHeight(win32.dpiFromHwnd(hwnd)) else 0;
    if (collapsed != w.collapsed or collapsed_h != w.collapsed_client_h) {
        if (collapsed and !w.collapsed) w.expanded_client_h = win32.getClientSize(hwnd).cy;
        // Before resizing: WM_GETMINMAXINFO, sent during the resize, checks it.
        w.collapsed = collapsed;
        w.collapsed_client_h = collapsed_h;
        const new_client_h = if (collapsed) collapsed_h else w.expanded_client_h;
        var rect: win32.RECT = undefined;
        if (0 == win32.GetWindowRect(hwnd, &rect)) win32.panicWin32("GetWindowRect", win32.GetLastError());
        if (0 == win32.SetWindowPos(hwnd, null, 0, 0, rect.right - rect.left, nonClientHeight(hwnd) + new_client_h, .{ .NOMOVE = 1, .NOZORDER = 1, .NOACTIVATE = 1 }))
            win32.panicWin32("SetWindowPos(collapse)", win32.GetLastError());
    }
}

/// The inverse of win32.pointFromLparam.
fn lparamFromPoint(pt: win32.POINT) win32.LPARAM {
    const x: u16 = @bitCast(@as(i16, @intCast(pt.x)));
    const y: u16 = @bitCast(@as(i16, @intCast(pt.y)));
    return @bitCast(@as(usize, x) | (@as(usize, y) << 16));
}

fn nonClientHeight(hwnd: win32.HWND) i32 {
    var rect: win32.RECT = undefined;
    if (0 == win32.GetWindowRect(hwnd, &rect)) win32.panicWin32("GetWindowRect", win32.GetLastError());
    return (rect.bottom - rect.top) - win32.getClientSize(hwnd).cy;
}

/// Applies bb's exclude_from_capture setting to a window of ours. Call again when it changes.
fn applyCaptureExclusion(hwnd: win32.HWND) void {
    const affinity: win32.WINDOW_DISPLAY_AFFINITY = if (bb.settings().exclude_from_capture) .EXCLUDEFROMCAPTURE else .NONE;
    if (0 != win32.SetWindowDisplayAffinity(hwnd, affinity)) return bb.setCaptureExclusion(.ok);
    bb.setCaptureExclusion(switch (win32.GetLastError()) {
        // What Windows versions before 10 2004 return for EXCLUDEFROMCAPTURE.
        .ERROR_NOT_ENOUGH_MEMORY => .unsupported,
        else => |e| .{ .failed = @intFromEnum(e) },
    });
}

// ---------------------------------------------------------------------------
// Storage facts
// ---------------------------------------------------------------------------

/// A known folder's path with `suffixes` appended, allocated.
fn knownFolderPath(gpa: std.mem.Allocator, id: *const win32.Guid, suffixes: []const []const u16) [:0]u16 {
    var folder: ?[*:0]u16 = null;
    {
        const hr = win32.SHGetKnownFolderPath(id, .DEFAULT, null, &folder);
        if (hr.failed) win32.panicHresult("SHGetKnownFolderPath", hr);
    }
    defer win32.CoTaskMemFree(folder);
    var parts: [4][]const u16 = undefined;
    parts[0] = std.mem.span(folder.?);
    for (suffixes, parts[1..][0..suffixes.len]) |suffix, *part| part.* = suffix;
    return std.mem.concatWithSentinel(gpa, u16, parts[0 .. 1 + suffixes.len], 0) catch @panic("out of memory");
}

fn refreshDisk() void {
    var avail: win32.ULARGE_INTEGER = undefined;
    global.disk.free = if (0 == win32.GetDiskFreeSpaceExW(global.rec_dir, &avail, null, null))
        .{ .failed = @backingInt(win32.GetLastError()) }
    else
        .{ .bytes = avail.QuadPart };
    bb.setDisk(global.disk);
}

// ---------------------------------------------------------------------------
// Painting
// ---------------------------------------------------------------------------

fn recordingElapsedMs(w: *const Window) ?u64 {
    const r = w.recording orelse return null;
    return (record.qpc100ns() - r.start_qpc) / 10_000;
}

fn paint(w: *Window, comptime which: Window.Which) void {
    const hwnd = w.hwndOf(which);
    _, const ps = win32.beginPaint(hwnd);
    defer win32.endPaint(hwnd, &ps);
    // Debug info. A capture's recorder is the window thread's to read, see attachRecorder.
    for (w.captures.items) |c| bb.setSourceBuffer(c.id(), if (c.recorder()) |tw| tw.buffer() else null);

    var p: dialog.Problem = undefined;
    draw(w, which, hwnd, &p) catch |err| switch (err) {
        error.Failed => return drawingFailed(w, which, p),
    };
    w.has_drawn = true;
    if (w.drawing_failed) |f| if (f.which == which) {
        w.drawing_failed = null;
        // The others lost what they'd drawn too.
        w.invalidateAll();
    };
}

/// How long drawing can fail before the user is told: losing the GPU (a driver update or reset)
/// is usually over sooner.
const drawing_failed_ms = 5000;

/// Whatever failed, drawing starts over with a new device: right away, then once a second (the
/// disk timer).
fn drawingFailed(w: *Window, which: Window.Which, p: dialog.Problem) void {
    if (!w.has_drawn) std.debug.panic("couldn't draw the window: {f}", .{p});
    w.releaseGpu();
    const now = record.qpc100ns();
    if (w.drawing_failed) |*f| {
        f.problem = p;
        if (f.told or now - f.since_qpc < drawing_failed_ms * 10_000) return;
        f.told = true;
        // Not shown from here, which is in the middle of WM_PAINT.
        if (0 == win32.PostMessageW(w.hwnd, drawing_failed_msg, 0, 0)) win32.panicWin32("PostMessage(drawing failed)", win32.GetLastError());
    } else {
        w.drawing_failed = .{ .which = which, .since_qpc = now, .problem = p, .told = false };
        w.invalidateAll();
    }
}

fn draw(w: *Window, comptime which: Window.Which, hwnd: win32.HWND, p: *dialog.Problem) error{Failed}!void {
    const size = win32.getClientSize(hwnd);
    // The menu is laid out at our window's DPI (bb.menuRect), even if it hangs onto a
    // monitor with another.
    const dpi = win32.dpiFromHwnd(w.hwnd);

    const gpu: *Gpu = if (w.gpu) |*g| g else blk: {
        w.gpu = try .init(p);
        break :blk &w.gpu.?;
    };
    const target_slot = switch (which) {
        .main => &w.main_target,
        .menu => &w.menu_target,
        .note => &w.note_target,
    };
    const target: *Target = if (target_slot.*) |*t| t else blk: {
        target_slot.* = try .init(gpu, hwnd, p);
        break :blk &target_slot.*.?;
    };
    const text_formats = w.textFormats(dpi);

    const dc = try target.beginFrame(gpu, size, p);
    var problem: ?dialog.Problem = null;
    const painter: Painter = .{ .target = &dc.ID2D1RenderTarget, .brush = gpu.brush, .text_formats = text_formats, .problem = &problem };
    switch (which) {
        .main => {
            bb.setRecordingElapsed(recordingElapsedMs(w));
            bb.paint(&painter, size.cx, size.cy, dpi);
            // Anything that changes it (a source going live, collapsing) repaints.
            w.frame_clock.setAnimating(bb.animating());
        },
        .menu => bb.paintMenu(&painter, size.cx, dpi),
        .note => bb.paintNote(&painter, size.cx, size.cy, dpi),
    }
    const ended = target.endFrame(gpu, p);
    if (problem) |first| {
        p.* = first;
        return error.Failed;
    }
    return ended;
}

fn check(p: *dialog.Problem, hr: win32.HRESULT, function: []const u8) error{Failed}!void {
    if (!hr.failed) return;
    p.* = .{ .function = function, .code = .{ .hresult = hr } };
    return error.Failed;
}

/// Measures text for bb's layout, as Painter.text would draw it.
const TextMeasure = struct {
    formats: *const TextFormats,

    /// In pixels, rounded up.
    pub fn width(m: TextMeasure, utf8: []const u8, font: bb.Font) i32 {
        var buf: [max_text]u16 = undefined;
        const wide = toWide(utf8, &buf);
        var layout: *win32.IDWriteTextLayout = undefined;
        {
            const hr = global.dwrite_factory.CreateTextLayout(@ptrCast(wide.ptr), @intCast(wide.len), m.formats.formats.get(font), std.math.floatMax(f32), std.math.floatMax(f32), @ptrCast(&layout));
            if (hr.failed) win32.panicHresult("CreateTextLayout", hr);
        }
        defer _ = layout.IUnknown.Release();
        // The layout has the format's alignment, which Painter.text changes to whatever it
        // drew last. Centered or trailing in an unbounded width, the text sits near
        // floatMax, where its width is lost to rounding (it measured 0). Leading keeps it at
        // 0. Set on the layout only: the format is shared.
        {
            const hr = layout.IDWriteTextFormat.SetTextAlignment(.LEADING);
            if (hr.failed) win32.panicHresult("IDWriteTextLayout.SetTextAlignment", hr);
        }
        var metrics: win32.DWRITE_TEXT_METRICS = undefined;
        {
            const hr = layout.GetMetrics(&metrics);
            if (hr.failed) win32.panicHresult("IDWriteTextLayout.GetMetrics", hr);
        }
        return @intFromFloat(@ceil(metrics.widthIncludingTrailingWhitespace));
    }
};

const TextFormats = struct {
    dpi: u32,
    formats: std.EnumArray(bb.Font, *win32.IDWriteTextFormat),
    /// How far up to move badge text so its digits, not its line box, are centered, see
    /// digitCenterShift.
    badge_shift: f32,

    fn init(dpi: u32) TextFormats {
        var formats: std.EnumArray(bb.Font, *win32.IDWriteTextFormat) = undefined;
        for (std.enums.values(bb.Font)) |font| formats.set(font, createTextFormat(dpi, font));
        return .{ .dpi = dpi, .formats = formats, .badge_shift = digitCenterShift(formats.get(.badge)) };
    }
    fn deinit(t: *TextFormats) void {
        for (t.formats.values) |f| _ = f.IUnknown.Release();
        t.* = undefined;
    }
};

/// With paragraph alignment CENTER, DirectWrite centers the line box: ascent above the
/// baseline, descent below. Digits only rise to the cap height, so their middle is lower than
/// the line box's by (ascent - descent - cap height) / 2. This is that, in pixels.
fn digitCenterShift(format: *win32.IDWriteTextFormat) f32 {
    const m = fontMetrics(format);
    const ascent: f32 = @floatFromInt(m.ascent);
    const descent: f32 = @floatFromInt(m.descent);
    const cap: f32 = @floatFromInt(m.capHeight);
    return (ascent - descent - cap) / 2 * format.GetFontSize() / @as(f32, @floatFromInt(m.designUnitsPerEm));
}

/// The metrics of the font a text format uses: its family's best match for the format's
/// weight, stretch and style, as DirectWrite would pick.
fn fontMetrics(format: *win32.IDWriteTextFormat) win32.DWRITE_FONT_METRICS {
    var collection: *win32.IDWriteFontCollection = undefined;
    {
        const hr = format.GetFontCollection(&collection);
        if (hr.failed) win32.panicHresult("IDWriteTextFormat.GetFontCollection", hr);
    }
    defer _ = collection.IUnknown.Release();
    var name_buf: [128:0]u16 = undefined;
    const name_len = format.GetFontFamilyNameLength();
    if (name_len >= name_buf.len) std.debug.panic("font family name is {d} characters, longer than {d}", .{ name_len, name_buf.len - 1 });
    {
        const hr = format.GetFontFamilyName(&name_buf, name_buf.len);
        if (hr.failed) win32.panicHresult("IDWriteTextFormat.GetFontFamilyName", hr);
    }
    var index: u32 = undefined;
    var exists: win32.BOOL = undefined;
    {
        const hr = collection.FindFamilyName(&name_buf, &index, &exists);
        if (hr.failed) win32.panicHresult("IDWriteFontCollection.FindFamilyName", hr);
    }
    if (exists == 0) std.debug.panic("font family {f} not found", .{std.unicode.fmtUtf16Le(name_buf[0..name_len])});
    var family: *win32.IDWriteFontFamily = undefined;
    {
        const hr = collection.GetFontFamily(index, &family);
        if (hr.failed) win32.panicHresult("IDWriteFontCollection.GetFontFamily", hr);
    }
    defer _ = family.IUnknown.Release();
    var font: *win32.IDWriteFont = undefined;
    {
        const hr = family.GetFirstMatchingFont(format.GetFontWeight(), format.GetFontStretch(), format.GetFontStyle(), &font);
        if (hr.failed) win32.panicHresult("IDWriteFontFamily.GetFirstMatchingFont", hr);
    }
    defer _ = font.IUnknown.Release();
    var metrics: win32.DWRITE_FONT_METRICS = undefined;
    font.GetMetrics(&metrics);
    return metrics;
}

fn createTextFormat(dpi: u32, font: bb.Font) *win32.IDWriteTextFormat {
    var format: *win32.IDWriteTextFormat = undefined;
    {
        const size_px: f32 = @as(f32, @floatFromInt(font.px())) * @as(f32, @floatFromInt(dpi)) / 96.0;
        const hr = global.dwrite_factory.CreateTextFormat(
            switch (font) {
                .title, .normal, .small, .badge => win32.L("Segoe UI"),
                .icon, .icon_small => global.icon_family,
            },
            null,
            switch (font) {
                .title, .badge => win32.DWRITE_FONT_WEIGHT_BOLD,
                .normal, .small, .icon, .icon_small => win32.DWRITE_FONT_WEIGHT_NORMAL,
            },
            win32.DWRITE_FONT_STYLE_NORMAL,
            win32.DWRITE_FONT_STRETCH_NORMAL,
            size_px,
            win32.L(""),
            &format,
        );
        if (hr.failed) win32.panicHresult("CreateTextFormat", hr);
    }
    {
        const hr = format.SetParagraphAlignment(.CENTER);
        if (hr.failed) win32.panicHresult("SetParagraphAlignment", hr);
    }
    {
        const hr = format.SetWordWrapping(.NO_WRAP);
        if (hr.failed) win32.panicHresult("SetWordWrapping", hr);
    }
    {
        var ellipsis: *win32.IDWriteInlineObject = undefined;
        const create_hr = global.dwrite_factory.CreateEllipsisTrimmingSign(format, &ellipsis);
        if (create_hr.failed) win32.panicHresult("CreateEllipsisTrimmingSign", create_hr);
        defer _ = ellipsis.IUnknown.Release();
        const trimming: win32.DWRITE_TRIMMING = .{ .granularity = .CHARACTER, .delimiter = 0, .delimiterCount = 0 };
        const hr = format.SetTrimming(&trimming, ellipsis);
        if (hr.failed) win32.panicHresult("SetTrimming", hr);
    }
    return format;
}

/// What bb.paint draws with.
pub const Painter = struct {
    target: *const win32.ID2D1RenderTarget,
    brush: *win32.ID2D1SolidColorBrush,
    text_formats: *const TextFormats,
    /// The first thing that couldn't be drawn.
    problem: *?dialog.Problem,

    fn setColor(p: *const Painter, c: bb.Color) *win32.ID2D1Brush {
        const color = colorF(c);
        p.brush.SetColor(&color);
        return &p.brush.ID2D1Brush;
    }

    pub fn clear(p: *const Painter, c: bb.Color) void {
        p.target.Clear(&colorF(c));
    }

    pub fn fill(p: *const Painter, r: bb.Rect, c: bb.Color) void {
        p.target.FillRectangle(&rectF(r), p.setColor(c));
    }

    /// The ellipse inscribed in `r`.
    pub fn ellipse(p: *const Painter, r: bb.Rect, c: bb.Color) void {
        const f = rectF(r);
        const e: win32.D2D1_ELLIPSE = .{
            .point = .{ .x = (f.left + f.right) / 2, .y = (f.top + f.bottom) / 2 },
            .radiusX = (f.right - f.left) / 2,
            .radiusY = (f.bottom - f.top) / 2,
        };
        p.target.FillEllipse(&e, p.setColor(c));
    }

    /// Columns a pixel wide from `left`, column i filled from upper[i] down to lower[i], as one
    /// shape (a path along the tops, back along the bottoms) filled once with `gradient`.
    pub fn band(p: *const Painter, left: i32, upper: []const i32, lower: []const i32, gradient: bb.Gradient) void {
        var problem: dialog.Problem = undefined;
        p.fillBand(left, upper, lower, gradient, &problem) catch |err| switch (err) {
            error.Failed => if (p.problem.* == null) {
                p.problem.* = problem;
            },
        };
    }

    fn fillBand(p: *const Painter, left: i32, upper: []const i32, lower: []const i32, gradient: bb.Gradient, problem: *dialog.Problem) error{Failed}!void {
        std.debug.assert(upper.len == lower.len and upper.len <= bb.band_columns);
        if (upper.len == 0) return;
        var factory: *win32.ID2D1Factory = undefined;
        p.target.ID2D1Resource.GetFactory(&factory);
        defer _ = factory.IUnknown.Release();
        var geometry: *win32.ID2D1PathGeometry = undefined;
        try check(problem, factory.CreatePathGeometry(&geometry), "CreatePathGeometry");
        defer _ = geometry.IUnknown.Release();
        {
            var sink: *win32.ID2D1GeometrySink = undefined;
            try check(problem, geometry.Open(&sink), "ID2D1PathGeometry.Open");
            defer _ = sink.IUnknown.Release();
            const s = &sink.ID2D1SimplifiedGeometrySink;
            // Along the tops left to right, a step per column, then back along the bottoms.
            var points: [4 * bb.band_columns]win32.D2D_POINT_2F = undefined;
            var n: usize = 0;
            const x0: f32 = @floatFromInt(left);
            for (upper, 0..) |y, i| {
                const x = x0 + @as(f32, @floatFromInt(i));
                points[n] = .{ .x = x, .y = @floatFromInt(y) };
                points[n + 1] = .{ .x = x + 1, .y = @floatFromInt(y) };
                n += 2;
            }
            var i = lower.len;
            while (i > 0) {
                i -= 1;
                const x = x0 + @as(f32, @floatFromInt(i));
                points[n] = .{ .x = x + 1, .y = @floatFromInt(lower[i]) };
                points[n + 1] = .{ .x = x, .y = @floatFromInt(lower[i]) };
                n += 2;
            }
            s.BeginFigure(points[0], win32.D2D1_FIGURE_BEGIN_FILLED);
            s.AddLines(points[1..n].ptr, @intCast(n - 1));
            s.EndFigure(win32.D2D1_FIGURE_END_CLOSED);
            try check(problem, s.Close(), "ID2D1GeometrySink.Close");
        }
        // The zones as hard stops: each color from its stop to the next, then the next color.
        var stops: [2 * 8]win32.D2D1_GRADIENT_STOP = undefined;
        std.debug.assert(gradient.stops.len <= stops.len / 2);
        const span: f32 = @floatFromInt(gradient.bottom - gradient.top);
        var count: usize = 0;
        for (gradient.stops, 0..) |stop, z| {
            const from: f32 = @as(f32, @floatFromInt(gradient.bottom - stop.y)) / span;
            const to: f32 = if (z + 1 < gradient.stops.len) @as(f32, @floatFromInt(gradient.bottom - gradient.stops[z + 1].y)) / span else 1;
            stops[count] = .{ .position = from, .color = colorF(stop.color) };
            stops[count + 1] = .{ .position = to, .color = colorF(stop.color) };
            count += 2;
        }
        var collection: *win32.ID2D1GradientStopCollection = undefined;
        try check(problem, p.target.CreateGradientStopCollection(&stops, @intCast(count), win32.D2D1_GAMMA_2_2, win32.D2D1_EXTEND_MODE_CLAMP, &collection), "CreateGradientStopCollection");
        defer _ = collection.IUnknown.Release();
        var brush: *win32.ID2D1LinearGradientBrush = undefined;
        {
            const line: win32.D2D1_LINEAR_GRADIENT_BRUSH_PROPERTIES = .{
                .startPoint = .{ .x = 0, .y = @floatFromInt(gradient.bottom) },
                .endPoint = .{ .x = 0, .y = @floatFromInt(gradient.top) },
            };
            try check(problem, p.target.CreateLinearGradientBrush(&line, null, collection, &brush), "CreateLinearGradientBrush");
        }
        defer _ = brush.IUnknown.Release();
        p.target.FillGeometry(&geometry.ID2D1Geometry, &brush.ID2D1Brush, null);
    }

    /// A rect with fully rounded ends: a circle when square.
    pub fn pill(p: *const Painter, r: bb.Rect, c: bb.Color) void {
        const f = rectF(r);
        const radius = @min(f.right - f.left, f.bottom - f.top) / 2;
        const rr: win32.D2D1_ROUNDED_RECT = .{ .rect = f, .radiusX = radius, .radiusY = radius };
        p.target.FillRoundedRectangle(&rr, p.setColor(c));
    }

    pub fn text(p: *const Painter, utf8: []const u8, r: bb.Rect, font: bb.Font, c: bb.Color, alignment: bb.Align) void {
        var buf: [max_text]u16 = undefined;
        const wide = toWide(utf8, &buf);
        const format = p.text_formats.formats.get(font);
        {
            const hr = format.SetTextAlignment(switch (alignment) {
                .left => .LEADING,
                .center => .CENTER,
                .right => .TRAILING,
            });
            if (hr.failed) win32.panicHresult("SetTextAlignment", hr);
        }
        var f = rectF(r);
        if (font == .badge) {
            f.top -= p.text_formats.badge_shift;
            f.bottom -= p.text_formats.badge_shift;
        }
        p.target.DrawText(@ptrCast(wide.ptr), @intCast(wide.len), format, &f, p.setColor(c), .{ .CLIP = 1 }, .NATURAL);
    }

    /// How wide `utf8` draws in `font`, in pixels.
    pub fn textWidth(p: *const Painter, utf8: []const u8, font: bb.Font) i32 {
        return (TextMeasure{ .formats = p.text_formats }).width(utf8, font);
    }

    pub fn icon(p: *const Painter, which: bb.Icon, r: bb.Rect, font: bb.Font, c: bb.Color) void {
        const glyph = [1:0]u16{iconCodepoint(which)};
        const format = p.text_formats.formats.get(font);
        {
            const hr = format.SetTextAlignment(.CENTER);
            if (hr.failed) win32.panicHresult("SetTextAlignment", hr);
        }
        p.target.DrawText(&glyph, 1, format, &rectF(r), p.setColor(c), .{ .CLIP = 1 }, .NATURAL);
    }
};

/// Icons are glyphs from Windows' icon font: "Segoe Fluent Icons" on Windows 11, "Segoe MDL2
/// Assets" on Windows 10. Both use the same code points. DirectWrite silently substitutes a
/// missing font, which would draw boxes, so check it's really installed.
fn findIconFont() [:0]const u16 {
    var collection: *win32.IDWriteFontCollection = undefined;
    {
        const hr = global.dwrite_factory.GetSystemFontCollection(&collection, 0);
        if (hr.failed) win32.panicHresult("GetSystemFontCollection", hr);
    }
    defer _ = collection.IUnknown.Release();
    const candidates = [_][:0]const u16{ win32.L("Segoe Fluent Icons"), win32.L("Segoe MDL2 Assets") };
    for (candidates) |name| {
        var index: u32 = undefined;
        var exists: win32.BOOL = undefined;
        const hr = collection.FindFamilyName(name, &index, &exists);
        if (hr.failed) win32.panicHresult("FindFamilyName", hr);
        if (exists != 0) return name;
    }
    std.debug.panic("neither the 'Segoe Fluent Icons' nor the 'Segoe MDL2 Assets' font is installed", .{});
}

fn iconCodepoint(icon: bb.Icon) u16 {
    return switch (icon) {
        .screen => 0xE7F4, // TVMonitor
        .speaker => 0xE7F5, // Speakers
        .webcam => 0xE8B8, // Webcam
        .microphone => 0xE720, // Microphone
        .headphones => 0xE7F6, // Headphone
        .headset => 0xE95B, // Headset
        .handset => 0xE717, // Phone
        .display => 0xE7F4, // TVMonitor
        .pin => 0xE718, // Pin
        .pinned => 0xE842, // PinnedFill
        .collapse => 0xE70E, // ChevronUp
        .expand => 0xE70D, // ChevronDown
        .more => 0xE712, // More
        .minimize => 0xE921, // ChromeMinimize
        .check => 0xE73E, // CheckMark
    };
}

/// Truncates text too long for `buf`. Windows allows device names with broken characters (half a
/// surrogate pair), so this does too.
fn toWide(wtf8: []const u8, buf: []u16) []const u16 {
    var len: usize = 0;
    var it = (std.unicode.Wtf8View.init(wtf8) catch |e| std.debug.panic("invalid text '{s}': {t}", .{ wtf8, e })).iterator();
    while (it.nextCodepoint()) |cp| {
        if (len + 2 > buf.len) break;
        if (cp < 0x10000) {
            buf[len] = @intCast(cp);
            len += 1;
        } else {
            const v = cp - 0x10000;
            buf[len] = @intCast(0xD800 + (v >> 10));
            buf[len + 1] = @intCast(0xDC00 + (v & 0x3FF));
            len += 2;
        }
    }
    return buf[0..len];
}

fn colorF(c: bb.Color) win32.D2D_COLOR_F {
    return .{
        .r = @as(f32, @floatFromInt(c.r)) / 255.0,
        .g = @as(f32, @floatFromInt(c.g)) / 255.0,
        .b = @as(f32, @floatFromInt(c.b)) / 255.0,
        .a = @as(f32, @floatFromInt(c.a)) / 255.0,
    };
}

fn rectF(r: bb.Rect) win32.D2D_RECT_F {
    return .{
        .left = @floatFromInt(r.left),
        .top = @floatFromInt(r.top),
        .right = @floatFromInt(r.right),
        .bottom = @floatFromInt(r.bottom),
    };
}

/// The rendering devices, shared by all our windows. Each window draws into its own Target.
const Gpu = struct {
    d3d_device: *win32.ID3D11Device,
    d2d_device: *win32.ID2D1Device,
    res_dc: *win32.ID2D1DeviceContext,
    dcomp: *win32.IDCompositionDesktopDevice,
    brush: *win32.ID2D1SolidColorBrush,

    fn init(p: *dialog.Problem) error{Failed}!Gpu {
        var d3d_device: *win32.ID3D11Device = undefined;
        try check(p, win32.D3D11CreateDevice(
            null,
            win32.D3D_DRIVER_TYPE_HARDWARE,
            null,
            win32.D3D11_CREATE_DEVICE_BGRA_SUPPORT,
            null,
            0,
            win32.D3D11_SDK_VERSION,
            &d3d_device,
            null,
            null,
        ), "D3D11CreateDevice");
        defer _ = d3d_device.IUnknown.Release();
        return .fromDevice(d3d_device, p);
    }

    fn fromDevice(d3d_device: *win32.ID3D11Device, p: *dialog.Problem) error{Failed}!Gpu {
        var dxgi_device: *win32.IDXGIDevice = undefined;
        try check(p, d3d_device.IUnknown.QueryInterface(win32.IID_IDXGIDevice, @ptrCast(&dxgi_device)), "QueryInterface(IDXGIDevice)");
        defer _ = dxgi_device.IUnknown.Release();
        var d2d_device: *win32.ID2D1Device = undefined;
        try check(p, win32.D2D1CreateDevice(dxgi_device, null, @ptrCast(&d2d_device)), "D2D1CreateDevice");
        errdefer _ = d2d_device.IUnknown.Release();
        var res_dc: *win32.ID2D1DeviceContext = undefined;
        try check(p, d2d_device.CreateDeviceContext(win32.D2D1_DEVICE_CONTEXT_OPTIONS_NONE, &res_dc), "CreateDeviceContext");
        errdefer _ = res_dc.IUnknown.Release();
        var brush: *win32.ID2D1SolidColorBrush = undefined;
        const black: win32.D2D_COLOR_F = .{ .r = 0, .g = 0, .b = 0, .a = 1 };
        try check(p, res_dc.ID2D1RenderTarget.CreateSolidColorBrush(&black, null, &brush), "CreateSolidColorBrush");
        errdefer _ = brush.IUnknown.Release();
        var dcomp: *win32.IDCompositionDesktopDevice = undefined;
        try check(p, win32.DCompositionCreateDevice2(&d2d_device.IUnknown, win32.IID_IDCompositionDesktopDevice, @ptrCast(&dcomp)), "DCompositionCreateDevice2");
        _ = d3d_device.IUnknown.AddRef();
        return .{
            .d3d_device = d3d_device,
            .d2d_device = d2d_device,
            .res_dc = res_dc,
            .dcomp = dcomp,
            .brush = brush,
        };
    }

    fn deinit(gpu: *Gpu) void {
        _ = gpu.dcomp.IUnknown.Release();
        _ = gpu.brush.IUnknown.Release();
        _ = gpu.res_dc.IUnknown.Release();
        _ = gpu.d2d_device.IUnknown.Release();
        _ = gpu.d3d_device.IUnknown.Release();
        gpu.* = undefined;
    }
};

/// One window's DirectComposition visual and the surface we draw into.
const Target = struct {
    target: *win32.IDCompositionTarget,
    visual: *win32.IDCompositionVisual2,
    surface: ?*win32.IDCompositionSurface = null,
    surface_size: win32.D2D_SIZE_U = .{ .width = 0, .height = 0 },
    frame_dc: ?*win32.ID2D1DeviceContext = null,

    fn init(gpu: *Gpu, hwnd: win32.HWND, p: *dialog.Problem) error{Failed}!Target {
        var target: *win32.IDCompositionTarget = undefined;
        try check(p, gpu.dcomp.CreateTargetForHwnd(hwnd, 1, @ptrCast(&target)), "CreateTargetForHwnd");
        errdefer _ = target.IUnknown.Release();
        var visual: *win32.IDCompositionVisual2 = undefined;
        try check(p, gpu.dcomp.IDCompositionDevice2.CreateVisual(@ptrCast(&visual)), "CreateVisual");
        errdefer _ = visual.IUnknown.Release();
        try check(p, target.SetRoot(&visual.IDCompositionVisual), "SetRoot");
        return .{ .target = target, .visual = visual };
    }

    fn deinit(t: *Target) void {
        if (t.surface) |s| _ = s.IUnknown.Release();
        _ = t.visual.IUnknown.Release();
        _ = t.target.IUnknown.Release();
        t.* = undefined;
    }

    fn ensureSurface(t: *Target, gpu: *Gpu, size: win32.D2D_SIZE_U, p: *dialog.Problem) error{Failed}!void {
        if (t.surface != null and t.surface_size.width == size.width and t.surface_size.height == size.height) return;
        if (t.surface) |s| {
            _ = s.IUnknown.Release();
            t.surface = null;
        }
        var surface: *win32.IDCompositionSurface = undefined;
        try check(p, gpu.dcomp.IDCompositionDevice2.CreateSurface(
            size.width,
            size.height,
            win32.DXGI_FORMAT_B8G8R8A8_UNORM,
            win32.DXGI_ALPHA_MODE_PREMULTIPLIED,
            @ptrCast(&surface),
        ), "CreateSurface");
        errdefer _ = surface.IUnknown.Release();
        try check(p, t.visual.IDCompositionVisual.SetContent(&surface.IUnknown), "SetContent");
        t.surface = surface;
        t.surface_size = size;
    }

    fn beginFrame(t: *Target, gpu: *Gpu, client: win32.SIZE, p: *dialog.Problem) error{Failed}!*win32.ID2D1DeviceContext {
        try t.ensureSurface(gpu, .{ .width = @intCast(@max(client.cx, 1)), .height = @intCast(@max(client.cy, 1)) }, p);
        var dc: *win32.ID2D1DeviceContext = undefined;
        var offset: win32.POINT = undefined;
        try check(p, t.surface.?.BeginDraw(null, win32.IID_ID2D1DeviceContext, @ptrCast(&dc), &offset), "IDCompositionSurface.BeginDraw");
        // We lay out in pixels, scaling by DPI ourselves.
        dc.ID2D1RenderTarget.SetDpi(96, 96);
        // ClearType needs an opaque background; ours is translucent.
        dc.ID2D1RenderTarget.SetTextAntialiasMode(.GRAYSCALE);
        const translate: win32.D2D_MATRIX_3X2_F = .{ .Anonymous = .{ .Anonymous1 = .{
            .m11 = 1,
            .m12 = 0,
            .m21 = 0,
            .m22 = 1,
            .dx = @floatFromInt(offset.x),
            .dy = @floatFromInt(offset.y),
        } } };
        dc.ID2D1RenderTarget.SetTransform(&translate);
        t.frame_dc = dc;
        return dc;
    }

    fn endFrame(t: *Target, gpu: *Gpu, p: *dialog.Problem) error{Failed}!void {
        if (t.frame_dc) |dc| {
            _ = dc.IUnknown.Release();
            t.frame_dc = null;
        }
        try check(p, t.surface.?.EndDraw(), "IDCompositionSurface.EndDraw");
        try check(p, gpu.dcomp.IDCompositionDevice2.Commit(), "Commit");
    }
};

fn scale(v: i32, dpi: u32) i32 {
    return win32.scaleDpi(i32, v, dpi);
}

test toWide {
    var buf: [4]u16 = undefined;
    try std.testing.expectEqualSlices(u16, win32.L("a\u{1F3A4}"), toWide("a\u{1F3A4}", &buf));
    // Half a surrogate pair, as Windows allows in a device's name.
    try std.testing.expectEqualSlices(u16, &.{ 'M', 0xD83C, 'c' }, toWide("M\xED\xA0\xBCc", &buf));
    try std.testing.expectEqualSlices(u16, win32.L("abc"), toWide("abc\u{1F3A4}", &buf));
}

test "a crash says when its report couldn't be written, and how to finish the recordings" {
    global.crash_path = win32.L("C:\\crash.txt");
    const stderr = std.os.windows.peb().ProcessParameters.hStdError;
    // Open only for reading.
    const handle = win32.CreateFileW(win32.L("NUL"), win32.FILE_GENERIC_READ, .{ .READ = 1, .WRITE = 1 }, null, win32.OPEN_EXISTING, win32.FILE_ATTRIBUTE_NORMAL, null);
    if (handle == win32.INVALID_HANDLE_VALUE) win32.panicWin32("CreateFile(NUL)", win32.GetLastError());
    defer win32.closeHandle(handle);
    {
        std.os.windows.peb().ProcessParameters.hStdError = handle;
        defer std.os.windows.peb().ProcessParameters.hStdError = stderr;
        try std.testing.expectError(error.WriteFailed, writePanic("test", @returnAddress()));
        global.crash_report = .{ .write_failed = win32.GetLastError() };
    }
    defer {
        global.crash_path = null;
        global.crash_report = null;
        global.window = null;
    }
    try std.testing.expectEqual(win32.ERROR_ACCESS_DENIED, global.crash_report.?.write_failed);
    const note: std.fmt.Alt(void, formatReportNote) = .{ .data = {} };
    // Windows gives the error's text, in the user's language.
    const not_saved = "Not all details could be saved to C:\\crash.txt: {f}";
    var buf: [1024]u8 = undefined;
    try std.testing.expectFmt(try std.fmt.bufPrint(&buf, not_saved, .{win32.ERROR_ACCESS_DENIED}), "{f}", .{note});

    var recordings: [2]record.Recording = undefined;
    recordings[0].dir = win32.L("C:\\rec\\first one");
    recordings[1].dir = win32.L("C:\\rec\\second one");
    var finishing = [_]*record.Recording{&recordings[0]};
    global.window = @as(Window, undefined);
    global.window.?.finishing = .fromOwnedSlice(&finishing);
    global.window.?.recording = &recordings[1];
    try std.testing.expectFmt(try std.fmt.bufPrint(&buf, not_saved ++
        \\
        \\
        \\To finish what was being recorded, close this and run:
        \\blackbox recover "C:\rec\first one"
        \\blackbox recover "C:\rec\second one"
    , .{win32.ERROR_ACCESS_DENIED}), "{f}", .{note});
}

test "webcams that can't be read are reported, and the others are listed" {
    global.gpa = std.testing.allocator;
    bb.init(global.gpa);
    defer bb.deinit();
    var attrs: [3]*win32.IMFAttributes = undefined;
    for (&attrs) |*a| {
        const hr = win32.MFCreateAttributes(@ptrCast(a), 2);
        if (hr.failed) win32.panicHresult("MFCreateAttributes", hr);
    }
    defer for (attrs) |a| {
        _ = a.IUnknown.Release();
    };
    for ([_]struct { usize, *const win32.Guid, [:0]const u16 }{
        .{ 1, &win32.MF_DEVSOURCE_ATTRIBUTE_FRIENDLY_NAME, win32.L("Front Camera") },
        .{ 1, &win32.MF_DEVSOURCE_ATTRIBUTE_SOURCE_TYPE_VIDCAP_SYMBOLIC_LINK, win32.L("front") },
        .{ 2, &win32.MF_DEVSOURCE_ATTRIBUTE_FRIENDLY_NAME, win32.L("Broken Camera") },
    }) |set| {
        const hr = attrs[set[0]].SetString(set[1], set[2]);
        if (hr.failed) win32.panicHresult("IMFAttributes.SetString", hr);
    }

    var buf: [1024]u8 = undefined;
    var problems: video.ProblemLog = .{ .fixed = .fixed(&buf) };
    var p: video.Problem = undefined;
    // IMFActivate starts with IMFAttributes, the only part of it that's used.
    var it: webcam.Device.Iterator = .{ .devices = .{ .items = @ptrCast(&attrs) } };
    addWebcams(&it, &problems, &p);
    try std.testing.expectEqual(1, bb.listedDevices().len);
    try std.testing.expectEqualStrings("Front Camera", bb.listedDevices()[0].name);
    try std.testing.expectEqualStrings("front", bb.listedDevices()[0].id);
    try std.testing.expect(std.mem.startsWith(u8, problems.fixed.buffered(), "Reading a webcam's name failed, error 0xC00D36E6"));
    try std.testing.expect(std.mem.find(u8, problems.fixed.buffered(), "\r\n\r\nReading a webcam's id failed, error 0xC00D36E6") != null);
}

test "audio devices that can't be read are reported, and the others are listed" {
    // Two devices: the first is gone, the second has an id and no properties.
    const Fake = struct {
        const collection: win32.IMMDeviceCollection = .{ .vtable = &.{
            .base = unknown,
            .GetCount = undefined,
            .Item = item,
        } };
        const devices = [_]win32.IMMDevice{
            .{ .vtable = &.{ .base = unknown, .Activate = undefined, .OpenPropertyStore = undefined, .GetId = goneId, .GetState = undefined } },
            .{ .vtable = &.{ .base = unknown, .Activate = undefined, .OpenPropertyStore = openProps, .GetId = getId, .GetState = undefined } },
        };
        const props: win32.IPropertyStore = .{ .vtable = &.{
            .base = unknown,
            .GetCount = undefined,
            .GetAt = undefined,
            .GetValue = getValue,
            .SetValue = undefined,
            .Commit = undefined,
        } };
        const unknown: win32.IUnknown.VTable = .{ .QueryInterface = undefined, .AddRef = undefined, .Release = release };

        fn release(_: *const win32.IUnknown) callconv(.winapi) u32 {
            return 1;
        }
        fn item(_: *const win32.IMMDeviceCollection, i: u32, out: ?*?*win32.IMMDevice) callconv(.winapi) win32.HRESULT {
            out.?.* = @constCast(&devices[i]);
            return win32.S_OK;
        }
        fn goneId(_: *const win32.IMMDevice, _: ?*?[*:0]u16) callconv(.winapi) win32.HRESULT {
            return win32.AUDCLNT_E_DEVICE_INVALIDATED;
        }
        fn getId(_: *const win32.IMMDevice, out: ?*?[*:0]u16) callconv(.winapi) win32.HRESULT {
            const id = win32.L("mic");
            const copy: [*:0]u16 = @ptrCast(@alignCast(win32.CoTaskMemAlloc((id.len + 1) * 2).?));
            @memcpy(copy[0 .. id.len + 1], id[0 .. id.len + 1]);
            out.?.* = copy;
            return win32.S_OK;
        }
        fn openProps(_: *const win32.IMMDevice, _: win32.STGM, out: ?*?*win32.IPropertyStore) callconv(.winapi) win32.HRESULT {
            out.?.* = @constCast(&props);
            return win32.S_OK;
        }
        fn getValue(_: *const win32.IPropertyStore, _: ?*const win32.PROPERTYKEY, _: ?*win32.PROPVARIANT) callconv(.winapi) win32.HRESULT {
            return win32.S_OK;
        }
    };
    global.gpa = std.testing.allocator;
    bb.init(global.gpa);
    defer bb.deinit();
    var buf: [1024]u8 = undefined;
    var problems: video.ProblemLog = .{ .fixed = .fixed(&buf) };
    var p: video.Problem = undefined;
    var it: wasapi.Device.Iterator = .{ .collection = @constCast(&Fake.collection), .default_id = null, .count = Fake.devices.len };
    defer it.deinit();
    try addAudioDevices(&it, &problems, &p);
    try std.testing.expectEqual(1, bb.listedDevices().len);
    try std.testing.expectEqualStrings("Unknown", bb.listedDevices()[0].name);
    try std.testing.expectEqualStrings("mic", bb.listedDevices()[0].id);
    try std.testing.expectEqualStrings("Reading an audio device's id failed, error 0x88890004", problems.fixed.buffered());
}

test "drawing starts over when the GPU is lost" {
    var p: dialog.Problem = undefined;
    {
        var gpu = Gpu.init(&p) catch |err| switch (err) {
            // A machine without one.
            error.Failed => if (p.code.?.hresult == win32.DXGI_ERROR_UNSUPPORTED) return error.SkipZigTest else {
                std.debug.print("{f}\n", .{p});
                return error.TestUnexpectedResult;
            },
        };
        gpu.deinit();
    }

    // Unlike others, a D3D11 device made from a D3D12 one can be told to go away.
    var d3d12: *win32.ID3D12Device5 = undefined;
    try expectOk(win32.D3D12CreateDevice(null, .@"11_0", win32.IID_ID3D12Device5, @ptrCast(&d3d12)));
    defer _ = d3d12.IUnknown.Release();
    var d3d11: *win32.ID3D11Device = undefined;
    try expectOk(win32.D3D11On12CreateDevice(&d3d12.IUnknown, @bitCast(win32.D3D11_CREATE_DEVICE_BGRA_SUPPORT), null, 0, null, 0, 0, &d3d11, null, null));
    defer _ = d3d11.IUnknown.Release();

    try expectOk(win32.DWriteCreateFactory(.SHARED, win32.IID_IDWriteFactory, @ptrCast(&global.dwrite_factory)));
    defer _ = global.dwrite_factory.IUnknown.Release();
    global.icon_family = findIconFont();
    bb.init(std.testing.allocator);
    defer bb.deinit();

    // Never shown.
    var hwnds: [3]win32.HWND = undefined;
    for (&hwnds) |*hwnd| hwnd.* = win32.CreateWindowExW(.{ .NOREDIRECTIONBITMAP = 1 }, win32.L("Static"), null, win32.WS_POPUP, 0, 0, 448, 496, null, null, null, null) orelse
        win32.panicWin32("CreateWindowEx", win32.GetLastError());
    defer for (hwnds) |hwnd| if (0 == win32.DestroyWindow(hwnd)) win32.panicWin32("DestroyWindow", win32.GetLastError());
    global.window = .{ .hwnd = hwnds[0], .menu_hwnd = hwnds[1], .note_hwnd = hwnds[2], .hinstance = undefined };
    defer global.window = null;
    const w = &global.window.?;
    w.frame_clock = .{ .hwnd = w.hwnd, .thread = undefined, .stop_event = undefined, .wake_event = undefined };
    defer if (w.text_formats) |*t| t.deinit();
    defer w.releaseGpu();
    w.gpu = try .fromDevice(d3d11, &p);

    paint(w, .main);
    try std.testing.expect(w.has_drawn);
    try std.testing.expect(w.drawing_failed == null);

    d3d12.RemoveDevice();
    // Which call fails changes from one time to the next: Commit at first, BeginDraw later.
    for (0..8) |_| try std.testing.expectError(error.Failed, draw(w, .main, w.hwnd, &p));
    paint(w, .main);
    try std.testing.expect(w.drawing_failed.?.problem.code.?.hresult.failed);
    try std.testing.expect(w.gpu == null and w.main_target == null);

    // Told once it's failed for long enough, once.
    w.drawing_failed.?.since_qpc -= drawing_failed_ms * 10_000;
    for ([_]bool{ true, false }) |tells| {
        drawingFailed(w, .main, .{ .function = "D3D11CreateDevice", .code = .{ .hresult = win32.DXGI_ERROR_DEVICE_REMOVED } });
        var msg: win32.MSG = undefined;
        try std.testing.expectEqual(tells, win32.PeekMessageW(&msg, w.hwnd, drawing_failed_msg, drawing_failed_msg, win32.PM_REMOVE) != 0);
    }

    // Another window drawing doesn't mean this one can.
    paint(w, .note);
    try std.testing.expect(w.drawing_failed != null);
    paint(w, .main);
    try std.testing.expect(w.drawing_failed == null);
    try std.testing.expect(w.gpu != null and w.main_target != null);
}

fn expectOk(hr: win32.HRESULT) !void {
    if (!hr.failed) return;
    std.debug.print("failed, error 0x{X:0>8}\n", .{@as(u32, @bitCast(hr))});
    return error.TestUnexpectedResult;
}

test {
    _ = bb;
    _ = record;
    _ = screen;
    _ = @import("flac.zig");
    _ = @import("journal.zig");
    _ = @import("maxstring.zig");
    _ = @import("mp4.zig");
    _ = @import("novideo.zig");
    _ = video;
    _ = wasapi;
    _ = webcam;
}

const builtin = @import("builtin");
const std = @import("std");
const win32 = @import("win32").everything;
const wintrace = @import("wintrace");
const dialog = @import("dialog");
const bb = @import("bb.zig");
const video = @import("video.zig");
const screen = @import("screen.zig");
const wasapi = @import("wasapi.zig");
const webcam = @import("webcam.zig");
const record = @import("record.zig");
