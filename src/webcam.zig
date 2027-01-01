//! Webcams, part of the Windows platform layer: listing them and what they deliver, through
//! Media Foundation.
//!
//! A webcam's frames are too big to journal raw the way audio is (1080p at 30 fps in NV12 is
//! about 93 MB/s), so they're encoded to H.264 as they arrive (video.zig), by the GPU's encoder
//! when it has one, and the journal gets the encoded frames. `probe` shows what a machine has
//! for that.

/// Lists the webcams for the devices menu, with bb.addDevice. Their ids are their symbolic
/// links, for Capture.create.
pub fn listDevices(gpa: std.mem.Allocator, problems: *video.ProblemLog) void {
    var p: video.Problem = undefined;
    video.mfStartup(&p) catch |err| switch (err) {
        error.Failed => return problems.add(p),
    };
    defer video.mfShutdown();
    var devices: video.Activates = enumDevices(&p) catch |err| switch (err) {
        error.Failed => return problems.add(p),
    };
    defer devices.deinit();
    addDevices(gpa, devices.items, problems);
}

fn addDevices(gpa: std.mem.Allocator, activates: []const *win32.IMFActivate, problems: *video.ProblemLog) void {
    for (activates) |activate| {
        var p: video.Problem = undefined;
        const device = readDevice(gpa, &activate.IMFAttributes, &p) catch |err| switch (err) {
            error.Failed => {
                problems.add(p);
                continue;
            },
        };
        bb.addDevice(device);
    }
}

test "webcams that can't be read are reported, and the others are listed" {
    const gpa = std.testing.allocator;
    bb.init(gpa);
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
    // IMFActivate starts with IMFAttributes, the only part of it that's used.
    addDevices(gpa, @ptrCast(&attrs), &problems);
    try std.testing.expectEqual(1, bb.listedDevices().len);
    try std.testing.expectEqualStrings("Front Camera", bb.listedDevices()[0].name);
    try std.testing.expectEqualStrings("front", bb.listedDevices()[0].id);
    try std.testing.expect(std.mem.startsWith(u8, problems.fixed.buffered(), "Reading a webcam's name failed, error 0xC00D36E6"));
    try std.testing.expect(std.mem.find(u8, problems.fixed.buffered(), "\r\n\r\nReading a webcam's id failed, error 0xC00D36E6") != null);
}

/// The caller owns its strings.
fn readDevice(gpa: std.mem.Allocator, attrs: *win32.IMFAttributes, p: *video.Problem) error{Failed}!bb.Device {
    const name = try allocAttrString(gpa, attrs, &win32.MF_DEVSOURCE_ATTRIBUTE_FRIENDLY_NAME, p, "Reading a webcam's name");
    errdefer gpa.free(name);
    const id = try allocAttrString(gpa, attrs, &win32.MF_DEVSOURCE_ATTRIBUTE_SOURCE_TYPE_VIDCAP_SYMBOLIC_LINK, p, "Reading a webcam's id");
    return .{ .name = name, .id = id, .format = null };
}

/// The webcams, as Media Foundation lists them.
fn enumDevices(p: *video.Problem) error{Failed}!video.Activates {
    const what = "Looking for webcams";
    var attrs: ?*win32.IMFAttributes = null;
    try video.check(p, win32.MFCreateAttributes(&attrs, 1), what);
    defer _ = attrs.?.IUnknown.Release();
    try video.check(p, attrs.?.SetGUID(&win32.MF_DEVSOURCE_ATTRIBUTE_SOURCE_TYPE, &win32.MF_DEVSOURCE_ATTRIBUTE_SOURCE_TYPE_VIDCAP_GUID), what);
    var array: ?[*]*win32.IMFActivate = null;
    var count: u32 = 0;
    try video.check(p, win32.MFEnumDeviceSources(attrs, @ptrCast(&array), &count), what);
    return .{ .items = if (array) |a| a[0..count] else &.{} };
}

fn allocAttrString(gpa: std.mem.Allocator, attrs: *win32.IMFAttributes, key: *const win32.Guid, p: *video.Problem, what: []const u8) error{Failed}![]const u8 {
    var wide: ?[*:0]u16 = null;
    var len: u32 = 0;
    try video.check(p, attrs.GetAllocatedString(key, &wide, &len), what);
    defer win32.CoTaskMemFree(wide);
    return std.unicode.wtf16LeToWtf8Alloc(gpa, wide.?[0..len]) catch @panic("out of memory");
}

/// A webcam being captured and encoded, for a bb source: on its own thread, from the camera
/// to the encoder (frames staying on the GPU when the encoder takes them), and the encoded
/// frames to a recorder while recording. Posts wasapi.status_msg like an audio capture.
///
/// The camera's reader runs asynchronously: it hands each frame to a callback (on Media
/// Foundation's thread), which signals the capture thread. The capture thread waits for that,
/// for stop_event and for drain_event, with a timeout, as an audio capture waits for its
/// packets: so stopping doesn't wait for the camera, and a camera that stops sending fails
/// after a timeout, all on its own thread. (A synchronous read can't be woken: it waits for
/// the next frame whatever else happens, even the camera being shut down.)
pub const Capture = struct {
    /// Which bb source this is for.
    id: u32,
    /// The webcam to open, from listDevices.
    symbolic_link: [:0]const u16,
    hwnd: win32.HWND,
    thread: std.Thread,
    gpa: std.mem.Allocator,
    /// Written by the thread, which then posts status_msg; read by the window's thread.
    state_lock: record.Lock = .{},
    state: State = .starting,
    /// Set by destroy: the thread stops, now.
    stop_event: win32.HANDLE,
    /// Set when the thread is done (failed or stopped), for waitDrained.
    exited_event: win32.HANDLE,
    /// The recorder this capture's frames go to while recording. Set and taken on the
    /// window's thread (attachRecorder, detachRecorder), used by the capture thread, under the
    /// lock.
    recorder_lock: record.Lock = .{},
    recorder: ?Attached = null,
    /// The window asked for the encoder to be drained into the recorder before detaching it
    /// (requestDrain, which sets drain_event); the capture thread drains it and sets
    /// drained_event.
    drain_requested: std.atomic.Value(bool) = .init(false),
    drain_event: win32.HANDLE,
    drained_event: win32.HANDLE,
    /// Frames encoded and dropped so far (to the recorder or not), for the window (see
    /// bb.setSourceVideoCounts) and to see frames flowing.
    counts: bb.VideoCounts = .{},
    /// What its recordings' files show while there's no video from it (see video.makeNoVideo):
    /// made by the capture thread before it goes live, read by the window's thread after.
    novideo: []u8 = &.{},

    pub const State = union(enum) {
        starting,
        /// What it captures and how it's encoded.
        live: bb.SourceStatus.VideoLive,
        failed: struct {
            message: bb.Message,
            /// The camera was busy (another app has it) or blocked (privacy settings): not
            /// this program's trouble.
            unavailable: bool,
        },
    };

    const Attached = struct {
        source: *record.AudioPoolSource,
        /// When its recording started, QPC in 100ns units: frames captured before aren't its.
        start: u64,
        first: union(enum) {
            /// No frame of its yet: the first captured from `start` on is made a keyframe, so
            /// its file starts with one instead of waiting up to two seconds for the next.
            waiting,
            /// That frame's time: what the encoder gives back from before it (held while the
            /// recorder was attached) isn't the recorder's.
            from: i64,
        } = .waiting,
    };

    /// A live webcam that sends nothing for this long has stopped. As long as an audio
    /// capture waits for a packet; a camera slows to 15 fps in the dark, never this slow.
    const stall_ms = 2000;
    /// Its first frame can take longer: the camera starts on the first read, and exposure
    /// settles, or effects (Windows Studio Effects) start, before it.
    const first_frame_ms = 10_000;
    /// An encoder that takes frames and gives none back for this long has stopped. Encoders
    /// hold frames to look ahead (Windows' software one 18 frames: 3.6 seconds at 5 fps).
    const encoder_stall_ms = 10_000;

    /// Allocates a capture and starts its thread. Stop it with `destroy`.
    pub fn create(gpa: std.mem.Allocator, id: u32, device_id: []const u8, hwnd: win32.HWND) *Capture {
        const c = gpa.create(Capture) catch @panic("out of memory");
        c.* = .{
            .id = id,
            .symbolic_link = std.unicode.wtf8ToWtf16LeAllocZ(gpa, device_id) catch |e| switch (e) {
                error.OutOfMemory => @panic("out of memory"),
                error.InvalidWtf8 => unreachable, // listDevices made it from UTF-16
            },
            .hwnd = hwnd,
            .thread = undefined,
            .gpa = gpa,
            .stop_event = createEvent(true),
            .exited_event = createEvent(true),
            .drain_event = createEvent(false),
            .drained_event = createEvent(false),
        };
        c.thread = std.Thread.spawn(.{}, run, .{c}) catch |e| std.debug.panic("spawning the webcam thread failed: {t}", .{e});
        return c;
    }

    /// Asks the thread to stop, without waiting: see hasExited, then destroy.
    pub fn requestStop(c: *Capture) void {
        if (0 == win32.SetEvent(c.stop_event)) win32.panicWin32("SetEvent(webcam stop)", win32.GetLastError());
    }

    /// Whether the thread has ended: destroy won't wait.
    pub fn hasExited(c: *Capture) bool {
        return signaled(c.exited_event);
    }

    /// Whether a drain requestDrain asked for is done (or the thread has ended), without
    /// waiting: see waitDrained.
    pub fn drainDone(c: *Capture) bool {
        return !c.drain_requested.load(.acquire) or signaled(c.drained_event) or signaled(c.exited_event);
    }

    /// Stops the thread and frees the capture. The thread waits only on its events, the
    /// encoder (bounded, see video.Encoder.drain) and Media Foundation; closing the camera is
    /// what takes longest (a few hundred milliseconds on the dev machine's).
    pub fn destroy(c: *Capture, gpa: std.mem.Allocator) void {
        c.requestStop();
        c.thread.join();
        win32.closeHandle(c.stop_event);
        win32.closeHandle(c.exited_event);
        win32.closeHandle(c.drain_event);
        win32.closeHandle(c.drained_event);
        gpa.free(c.novideo);
        gpa.free(c.symbolic_link);
        gpa.destroy(c);
    }

    /// The status for bb. Call on the window's thread, after status_msg.
    pub fn sourceStatus(c: *Capture) bb.SourceStatus {
        c.state_lock.lock();
        defer c.state_lock.unlock();
        return switch (c.state) {
            .starting => .starting,
            .live => |l| .{ .live = .{ .video = l } },
            .failed => |f| .{ .failed = f.message },
        };
    }

    pub fn isLive(c: *Capture) bool {
        c.state_lock.lock();
        defer c.state_lock.unlock();
        return c.state == .live;
    }

    /// What its files show while there's no video from it. Once it's been live (made before,
    /// and not changed after, even if it fails).
    pub fn noVideo(c: *Capture) []const u8 {
        return c.novideo;
    }

    /// The track details for the recorder, if it's live: it can fail any time before.
    pub fn trackVideo(c: *Capture) ?record.TrackInfo.Video {
        c.state_lock.lock();
        defer c.state_lock.unlock();
        return switch (c.state) {
            .live => |l| l,
            .starting, .failed => null,
        };
    }

    /// From the window's thread, once live: frames captured from `recording_start` (QPC,
    /// 100ns units) on go to `r`, the first a keyframe.
    pub fn attachRecorder(c: *Capture, r: *record.AudioPoolSource, recording_start: u64) void {
        c.recorder_lock.lock();
        defer c.recorder_lock.unlock();
        std.debug.assert(c.recorder == null);
        c.recorder = .{ .source = r, .start = recording_start };
    }

    /// The window's thread's look at the recorder (it sets and takes it).
    pub fn recorderSource(c: *Capture) ?*record.AudioPoolSource {
        c.recorder_lock.lock();
        defer c.recorder_lock.unlock();
        return if (c.recorder) |a| a.source else null;
    }

    /// From the window's thread, before detachRecorder: asks the capture thread to drain the
    /// encoder into the recorder, so the frames it still holds (up to its lookahead) reach the
    /// file. waitDrained waits for that. Stopping several webcams, ask them all first, then
    /// wait for each: they drain at once.
    pub fn requestDrain(c: *Capture) void {
        if (c.recorderSource() == null or !c.isLive()) return;
        if (0 == win32.ResetEvent(c.drained_event)) win32.panicWin32("ResetEvent(webcam drained)", win32.GetLastError());
        c.drain_requested.store(true, .release);
        if (0 == win32.SetEvent(c.drain_event)) win32.panicWin32("SetEvent(webcam drain)", win32.GetLastError());
    }

    /// Waits for a drain requestDrain asked for: until it's done, the thread exits (it
    /// failed), or `deadline` (QPC, 100ns units; one deadline for all the webcams stopping,
    /// see drainDeadline). Past it, what the encoder holds is lost, but recording stops on
    /// time.
    pub fn waitDrained(c: *Capture, deadline: u64) void {
        if (!c.drain_requested.load(.acquire)) return;
        defer c.drain_requested.store(false, .release);
        const now = record.qpc100ns();
        const ms: u32 = if (now >= deadline) 0 else @intCast((deadline - now) / 10_000);
        const handles = [_]?win32.HANDLE{ c.drained_event, c.exited_event };
        switch (@backingInt(win32.WaitForMultipleObjects(handles.len, &handles, 0, ms))) {
            0, 1, @backingInt(win32.WAIT_TIMEOUT) => {},
            else => win32.panicWin32("WaitForMultipleObjects(webcam drained)", win32.GetLastError()),
        }
    }

    /// The deadline for webcams asked to drain now (waitDrained).
    pub fn drainDeadline() u64 {
        return record.qpc100ns() + drain_wait_ms * 10_000;
    }

    const drain_wait_ms = 500;

    /// From the window's thread. After this the capture thread doesn't touch the recorder.
    pub fn detachRecorder(c: *Capture) ?*record.AudioPoolSource {
        c.recorder_lock.lock();
        defer c.recorder_lock.unlock();
        defer c.recorder = null;
        return if (c.recorder) |a| a.source else null;
    }

    fn setState(c: *Capture, state: State) void {
        {
            c.state_lock.lock();
            defer c.state_lock.unlock();
            c.state = state;
        }
        if (0 == win32.PostMessageW(c.hwnd, wasapi.status_msg, c.id, 0)) win32.panicWin32("PostMessage(capture status)", win32.GetLastError());
    }

    fn fail(c: *Capture, p: video.Problem) void {
        c.setState(.{ .failed = .{ .message = .init("{f}", .{p}), .unavailable = p.unavailable() } });
    }
};

/// Whether an event is set, without waiting. An auto-reset one is reset by it.
fn signaled(event: win32.HANDLE) bool {
    return switch (@backingInt(win32.WaitForSingleObject(event, 0))) {
        @backingInt(win32.WAIT_OBJECT_0) => true,
        @backingInt(win32.WAIT_TIMEOUT) => false,
        else => win32.panicWin32("WaitForSingleObject(webcam event)", win32.GetLastError()),
    };
}

/// A Win32 event, manual-reset or auto-reset, not set.
fn createEvent(manual_reset: bool) win32.HANDLE {
    return win32.CreateEventW(null, @intFromBool(manual_reset), 0, null) orelse win32.panicWin32("CreateEvent", win32.GetLastError());
}

fn run(c: *Capture) void {
    // However the thread ends: waitDrained stops waiting.
    defer if (0 == win32.SetEvent(c.exited_event)) win32.panicWin32("SetEvent(webcam exited)", win32.GetLastError());
    // Like main, leaves room to report a stack overflow on this thread.
    var guarantee: u32 = wintrace.stack_guarantee;
    if (0 == wintrace.SetThreadStackGuarantee(&guarantee)) win32.panicWin32("SetThreadStackGuarantee", win32.GetLastError());
    {
        const hr = win32.CoInitializeEx(null, win32.COINIT_MULTITHREADED);
        if (hr.failed) win32.panicHresult("CoInitializeEx", hr);
    }
    defer win32.CoUninitialize();
    // Scheduled ahead of ordinary threads (MMCSS "Capture"), so a busy machine doesn't make it
    // miss frames.
    var task_index: u32 = 0;
    const mmcss = win32.AvSetMmThreadCharacteristicsW(win32.L("Capture"), &task_index) orelse
        return c.fail(.{ .mmcss = @intFromEnum(win32.GetLastError()) });
    defer if (0 == win32.AvRevertMmThreadCharacteristics(mmcss)) win32.panicWin32("AvRevertMmThreadCharacteristics", win32.GetLastError());
    var p: video.Problem = undefined;
    video.mfStartup(&p) catch |err| switch (err) {
        error.Failed => return c.fail(p),
    };
    defer video.mfShutdown();
    capture(c, &p) catch |e| switch (e) {
        error.Failed => c.fail(p),
    };
}

/// Returns when stopped (stop_event), or fails.
fn capture(c: *Capture, p: *video.Problem) error{Failed}!void {
    var gpu: ?video.Gpu = null;
    defer if (gpu) |*g| g.deinit();
    var encoder: video.Encoder = try .create(&gpu, p);
    defer encoder.destroy();
    const callback = ReaderCallback.create(c.gpa);
    defer callback.release();
    var camera: Camera = try .open(c.symbolic_link, if (gpu) |*g| g else null, callback, p);
    defer camera.close();
    try encoder.start(camera.format, p);
    c.novideo = try video.makeNoVideo(c.gpa, camera.format, p);

    const f = camera.format;
    var live: bb.SourceStatus.VideoLive = .{
        .format = .{ .width = f.width, .height = f.height, .fps_num = f.fps_num, .fps_den = f.fps_den },
        .bitrate = f.bitrate(),
        .path = if (gpu != null) .gpu else if (encoder.hardware) .hardware else .software,
    };
    const name = bb.truncateUtf8(encoder.name(), live.encoder_buf.len);
    @memcpy(live.encoder_buf[0..name.len], name);
    live.encoder_len = @intCast(name.len);
    if (encoder.hardware) {
        var gpu_name: [video.max_adapter_name]u8 = undefined;
        const g = bb.truncateUtf8(video.adapterName(encoder.adapter, &gpu_name), live.gpu_buf.len);
        @memcpy(live.gpu_buf[0..g.len], g);
        live.gpu_len = @intCast(g.len);
    }
    {
        var w: std.Io.Writer = .fixed(&live.camera_format_buf);
        // The longest: a GUID's 32 hex digits.
        video.writeSubtype(&w, camera.native_subtype) catch unreachable;
        live.camera_format_len = @intCast(w.end);
        live.camera_converted = !std.mem.eql(u8, &camera.native_subtype.Bytes, &f.subtype.Bytes);
    }
    try captureFrames(c, live, &camera, &encoder, p);
}

/// From the opened camera to the encoder: `live` from the first frame on. Returns when stopped
/// (stop_event), or fails.
fn captureFrames(c: *Capture, live: bb.SourceStatus.VideoLive, camera: *Camera, encoder: *video.Encoder, p: *video.Problem) error{Failed}!void {
    var sink: RecorderSink = .{ .c = c };
    var number: u64 = 0;
    // When the last frame came (or the camera was opened): a stall is counted from there,
    // whatever else wakes the thread meanwhile (drains, frameless stream ticks).
    var last_frame_qpc = record.qpc100ns();
    try camera.request(p);
    const handles = [_]?win32.HANDLE{ c.stop_event, c.drain_event, camera.callback.event };
    while (true) {
        const limit_hns = @as(u64, if (number == 0) Capture.first_frame_ms else Capture.stall_ms) * 10_000;
        const now = record.qpc100ns();
        const waited = now -| last_frame_qpc;
        if (waited >= limit_hns) {
            p.* = .{ .stalled = if (number == 0) .{ .what = .first_frame, .seconds = Capture.first_frame_ms / 1000 } else .{ .what = .frames, .seconds = Capture.stall_ms / 1000 } };
            return error.Failed;
        }
        if (sink.waiting_since) |since| if (now -| since >= Capture.encoder_stall_ms * 10_000) {
            p.* = .{ .stalled = .{ .what = .encoder, .seconds = Capture.encoder_stall_ms / 1000 } };
            return error.Failed;
        };
        const timeout: u32 = @intCast((limit_hns - waited + 9_999) / 10_000);
        switch (@backingInt(win32.WaitForMultipleObjects(handles.len, &handles, 0, timeout))) {
            0 => return, // stop_event
            1 => {
                // drain_event: the encoder's frames out to the recorder, before it's detached.
                if (!c.drain_requested.load(.acquire)) continue;
                try encoder.drain(&sink, p);
                if (0 == win32.SetEvent(c.drained_event)) win32.panicWin32("SetEvent(webcam drained)", win32.GetLastError());
                continue;
            },
            2 => {}, // a frame, or the reader's error
            @backingInt(win32.WAIT_TIMEOUT) => continue, // checked above
            else => win32.panicWin32("WaitForMultipleObjects(webcam)", win32.GetLastError()),
        }
        const frame = (try camera.take(p)) orelse continue;
        defer _ = frame.sample.IUnknown.Release();
        last_frame_qpc = record.qpc100ns();
        // Not before: a recording started then would have no video until this frame.
        if (number == 0) c.setState(.{ .live = live });
        // The next frame is read while this one is encoded.
        try camera.request(p);
        defer number += 1;
        // A recorder's first frame (captured once its recording started) is a keyframe.
        const keyframe = blk: {
            c.recorder_lock.lock();
            defer c.recorder_lock.unlock();
            const a = if (c.recorder) |*a| a else break :blk false;
            if (a.first != .waiting or frame.time < a.start) break :blk false;
            a.first = .{ .from = frame.time };
            break :blk true;
        };
        // A recorder's first, or one by time (see video.KeyframeClock).
        if (sink.keyframes.due(frame.time) or keyframe) try encoder.forceKeyframe(p);
        // Cameras may give two frames almost at once: the encoder gets a frame's time to ask for
        // the second. One that needs longer can't keep up, and would fall ever further behind.
        if (try encoder.encode(frame, @intCast(encoder.frame_duration), &sink, p)) {
            if (sink.waiting_since == null) sink.waiting_since = last_frame_qpc;
        } else {
            // Not taken (the encoder was busy): a dropped frame, counted in the journal.
            sink.refused += 1;
            _ = c.counts.dropped.fetchAdd(1, .monotonic);
        }
    }
}

/// The source reader's callback, in its asynchronous mode (MF_SOURCE_READER_ASYNC_CALLBACK):
/// it hands over the frame (or error) each read ends with, and signals `event`; the capture
/// thread takes it (Camera.take). Reference counted, as COM objects are: the reader holds it
/// too, and may call it until it's released, so it owns everything it touches.
const ReaderCallback = struct {
    iface: win32.IMFSourceReaderCallback = .{ .vtable = &vtable },
    refs: std.atomic.Value(u32) = .init(1),
    gpa: std.mem.Allocator,
    /// Set when a read ends (auto-reset), and when a flush does.
    event: win32.HANDLE,
    flushed_event: win32.HANDLE,
    lock: record.Lock = .{},
    /// The last read's result, until taken.
    result: ?Result = null,

    const Result = struct {
        hr: win32.HRESULT,
        flags: u32,
        time: i64,
        /// Ours (AddRef'd), handed to whoever takes it.
        sample: ?*win32.IMFSample,
    };

    const vtable: win32.IMFSourceReaderCallback.VTable = .{
        .base = .{ .QueryInterface = queryInterface, .AddRef = addRef, .Release = releaseCom },
        .OnReadSample = onReadSample,
        .OnFlush = onFlush,
        .OnEvent = onEvent,
    };

    fn create(gpa: std.mem.Allocator) *ReaderCallback {
        const cb = gpa.create(ReaderCallback) catch @panic("out of memory");
        cb.* = .{ .gpa = gpa, .event = createEvent(false), .flushed_event = createEvent(false) };
        return cb;
    }

    fn release(cb: *ReaderCallback) void {
        if (cb.refs.fetchSub(1, .acq_rel) != 1) return;
        if (cb.result) |r| if (r.sample) |s| {
            _ = s.IUnknown.Release();
        };
        win32.closeHandle(cb.event);
        win32.closeHandle(cb.flushed_event);
        cb.gpa.destroy(cb);
    }

    /// The last read's result, if it's come.
    fn take(cb: *ReaderCallback) ?Result {
        cb.lock.lock();
        defer cb.lock.unlock();
        defer cb.result = null;
        return cb.result;
    }

    fn of(self: anytype) *ReaderCallback {
        return @constCast(@as(*const ReaderCallback, @alignCast(@fieldParentPtr("iface", @as(*const win32.IMFSourceReaderCallback, @ptrCast(self))))));
    }

    fn queryInterface(self: *const win32.IUnknown, riid: *const win32.Guid, out: **anyopaque) callconv(.winapi) win32.HRESULT {
        if (std.mem.eql(u8, &riid.Bytes, &win32.IID_IUnknown.Bytes) or std.mem.eql(u8, &riid.Bytes, &win32.IID_IMFSourceReaderCallback.Bytes)) {
            const cb = of(self);
            _ = cb.refs.fetchAdd(1, .monotonic);
            out.* = &cb.iface;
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

    fn onReadSample(self: *const win32.IMFSourceReaderCallback, hr: win32.HRESULT, stream: u32, flags: u32, time: i64, sample: ?*win32.IMFSample) callconv(.winapi) win32.HRESULT {
        _ = stream;
        const cb = of(self);
        if (sample) |s| _ = s.IUnknown.AddRef();
        {
            cb.lock.lock();
            defer cb.lock.unlock();
            // One read at a time (Camera.request), each taken before the next is asked for.
            std.debug.assert(cb.result == null);
            cb.result = .{ .hr = hr, .flags = flags, .time = time, .sample = sample };
        }
        if (0 == win32.SetEvent(cb.event)) win32.panicWin32("SetEvent(webcam frame)", win32.GetLastError());
        return win32.S_OK;
    }

    fn onFlush(self: *const win32.IMFSourceReaderCallback, stream: u32) callconv(.winapi) win32.HRESULT {
        _ = stream;
        if (0 == win32.SetEvent(of(self).flushed_event)) win32.panicWin32("SetEvent(webcam flushed)", win32.GetLastError());
        return win32.S_OK;
    }

    fn onEvent(_: *const win32.IMFSourceReaderCallback, _: u32, _: ?*win32.IMFMediaEvent) callconv(.winapi) win32.HRESULT {
        return win32.S_OK;
    }
};

/// Encoded frames to the recorder, if one is attached, each as the encoder gave it: its times
/// and bytes, in the order it gave them.
const RecorderSink = struct {
    c: *Capture,
    /// Frames the encoder gave since the capture started: the next one's number.
    next: u64 = 0,
    /// Frames the encoder refused (it was busy) since the capture started.
    refused: u64 = 0,
    /// When the encoder took the first frame it hasn't given anything back since, if it's
    /// holding any: see Capture.encoder_stall_ms.
    waiting_since: ?u64 = null,
    keyframes: video.KeyframeClock = .{},

    pub fn encoded(s: *RecorderSink, e: video.Encoded, p: *video.Problem) error{Failed}!void {
        _ = p;
        const number = s.next;
        s.next += 1;
        s.waiting_since = null;
        if (e.keyframe) s.keyframes.keyframeOut(e.time);
        _ = s.c.counts.encoded.fetchAdd(1, .monotonic);
        s.c.recorder_lock.lock();
        defer s.c.recorder_lock.unlock();
        const a = s.c.recorder orelse return;
        // Shown before its first keyframe (held while it was attached): not its.
        switch (a.first) {
            .waiting => return,
            .from => |from| if (e.time < from) return,
        }
        // The reader's times are QPC, 100ns units: the recording's clock.
        a.source.pushVideo(e.parameter_sets, e.bytes, number, @intCast(e.time), .{ .decode_qpc = @bitCast(e.decode_time), .refused = s.refused }, e.keyframe);
    }
};

/// Writes what Media Foundation offers for recording webcams: each video capture device and
/// the formats it delivers natively, then the H.264 encoders. For `blackbox webcams`. COM must
/// be initialized on the thread (multithreaded).
pub fn probe(w: *std.Io.Writer, p: *video.Problem) error{ WriteFailed, Failed }!void {
    try video.mfStartup(p);
    defer video.mfShutdown();

    var devices: video.Activates = try enumDevices(p);
    defer devices.deinit();
    try w.print("{d} webcam{s}\n", .{ devices.items.len, if (devices.items.len == 1) "" else "s" });
    for (devices.items, 0..) |activate, i| {
        var name_buf: [256]u8 = undefined;
        try w.print("  {d}: {s}\n", .{ i, try video.attrString(&activate.IMFAttributes, &win32.MF_DEVSOURCE_ATTRIBUTE_FRIENDLY_NAME, &name_buf, p, "Reading a webcam's name") });
        var link_buf: [512]u8 = undefined;
        try w.print("     {s}\n", .{try video.attrString(&activate.IMFAttributes, &win32.MF_DEVSOURCE_ATTRIBUTE_SOURCE_TYPE_VIDCAP_SYMBOLIC_LINK, &link_buf, p, "Reading a webcam's id")});
        try writeNativeTypes(w, activate, p);
    }

    var encoders: video.Activates = try .enumH264Encoders(p);
    defer encoders.deinit();
    try w.print("{d} H.264 encoder{s}, best first\n", .{ encoders.items.len, if (encoders.items.len == 1) "" else "s" });
    for (encoders.items, 0..) |activate, i| {
        const attrs = &activate.IMFAttributes;
        var name_buf: [256]u8 = undefined;
        const name = try video.attrString(attrs, &win32.MFT_FRIENDLY_NAME_Attribute, &name_buf, p, "Reading an encoder's name");
        var vendor_buf: [64]u8 = undefined;
        // Only hardware encoders have a vendor id.
        const vendor: ?[]const u8 = if (video.hasAttr(attrs, &win32.MFT_ENUM_HARDWARE_VENDOR_ID_Attribute))
            try video.attrString(attrs, &win32.MFT_ENUM_HARDWARE_VENDOR_ID_Attribute, &vendor_buf, p, "Reading an encoder's vendor")
        else
            null;
        var is_async: u32 = 0;
        _ = attrs.GetUINT32(&win32.MF_TRANSFORM_ASYNC, &is_async);
        if (vendor) |v|
            try w.print("  {d}: {s} (hardware, vendor {s}{s})\n", .{ i, name, v, if (is_async != 0) ", async" else "" })
        else
            try w.print("  {d}: {s} (software{s})\n", .{ i, name, if (is_async != 0) ", async" else "" });
    }
}

/// The formats a webcam delivers without converting, as its source reader lists them.
fn writeNativeTypes(w: *std.Io.Writer, activate: *win32.IMFActivate, p: *video.Problem) error{ WriteFailed, Failed }!void {
    var source: *win32.IMFMediaSource = undefined;
    {
        const hr = activate.ActivateObject(win32.IID_IMFMediaSource, @ptrCast(&source));
        if (hr.failed) {
            // In use by an app that holds it exclusively, or blocked by privacy settings: worth
            // seeing, not fatal to listing the rest.
            try w.print("     can't open it, hresult={f}\n", .{hr});
            return;
        }
    }
    defer {
        _ = source.Shutdown();
        _ = activate.ShutdownObject();
        _ = source.IUnknown.Release();
    }
    var reader: ?*win32.IMFSourceReader = null;
    {
        const hr = win32.MFCreateSourceReaderFromMediaSource(source, null, &reader);
        if (hr.failed) win32.panicHresult("MFCreateSourceReaderFromMediaSource", hr);
    }
    defer _ = reader.?.IUnknown.Release();
    var index: u32 = 0;
    while (true) : (index += 1) {
        var media_type: ?*win32.IMFMediaType = null;
        const hr = reader.?.GetNativeMediaType(video.video_stream, index, &media_type);
        if (hr == win32.MF_E_NO_MORE_TYPES) break;
        if (hr.failed) win32.panicHresult("IMFSourceReader.GetNativeMediaType", hr);
        defer _ = media_type.?.IUnknown.Release();
        const format: video.VideoFormat = try .of(&media_type.?.IMFAttributes, p);
        try w.print("     {f}\n", .{format});
    }
    if (index == 0) try w.writeAll("     no video formats\n");
}

/// The size webcams are recorded at, at most: bigger costs disk and encoder time for little.
const max_width = 1920;
const max_height = 1080;

/// A webcam opened to deliver NV12 frames (what the encoders take), from its best native
/// format: the largest up to max_width x max_height, then the fastest. The source reader
/// converts formats that aren't NV12 (YUY2, MJPEG) on the way.
pub const Camera = struct {
    /// For picking a camera's format: one at least min_fps first (a big picture at a few
    /// frames a second is worse than a smaller smooth one), then more pixels, then more frames
    /// per second, then the cheapest to get to NV12 (NV12 itself, then YUY2, then the rest,
    /// MJPEG among them, which needs decoding).
    fn better(a: video.VideoFormat, b: video.VideoFormat) bool {
        const smooth_a = a.atLeastFps(min_fps);
        const smooth_b = b.atLeastFps(min_fps);
        if (smooth_a != smooth_b) return smooth_a;
        const area_a = @as(u64, a.width) * a.height;
        const area_b = @as(u64, b.width) * b.height;
        if (area_a != area_b) return area_a > area_b;
        const rate_a = @as(u64, a.fps_num) * b.fps_den;
        const rate_b = @as(u64, b.fps_num) * a.fps_den;
        if (rate_a != rate_b) return rate_a > rate_b;
        return conversionCost(a) < conversionCost(b);
    }

    const min_fps = 15;

    fn conversionCost(f: video.VideoFormat) u8 {
        if (std.mem.eql(u8, &f.subtype.Bytes, &win32.MFVideoFormat_NV12.Bytes)) return 0;
        if (std.mem.eql(u8, &f.subtype.Bytes, &win32.MFVideoFormat_YUY2.Bytes)) return 1;
        return 2;
    }

    /// A format the encoders can take: a size and a rate (0 is neither).
    fn usable(f: video.VideoFormat) bool {
        return f.width != 0 and f.height != 0 and f.width <= max_width and f.height <= max_height and
            f.fps_num != 0 and f.fps_den != 0;
    }

    source: *win32.IMFMediaSource,
    reader: *win32.IMFSourceReader,
    /// The frames the reader gives: NV12.
    format: video.VideoFormat,
    /// What the camera sends, converted to `format` by the reader if it isn't that.
    native_subtype: win32.Guid,
    /// Gets the reader's frames (it reads asynchronously, see Capture).
    callback: *ReaderCallback,
    /// A read is under way: its result comes to the callback.
    reading: bool = false,

    /// With `gpu`, frames stay on it (D3D11 textures) and the reader converts formats there;
    /// without, frames come in system memory.
    pub fn open(symbolic_link: [:0]const u16, gpu: ?*const video.Gpu, callback: *ReaderCallback, p: *video.Problem) error{Failed}!Camera {
        var attrs: ?*win32.IMFAttributes = null;
        try checkCamera(p, win32.MFCreateAttributes(&attrs, 2), "Creating attributes");
        defer _ = attrs.?.IUnknown.Release();
        try checkCamera(p, attrs.?.SetGUID(&win32.MF_DEVSOURCE_ATTRIBUTE_SOURCE_TYPE, &win32.MF_DEVSOURCE_ATTRIBUTE_SOURCE_TYPE_VIDCAP_GUID), "Setting the source type");
        try checkCamera(p, attrs.?.SetString(&win32.MF_DEVSOURCE_ATTRIBUTE_SOURCE_TYPE_VIDCAP_SYMBOLIC_LINK, symbolic_link), "Setting the webcam");
        var source: ?*win32.IMFMediaSource = null;
        try checkCamera(p, win32.MFCreateDeviceSource(attrs, &source), "Opening the webcam");
        errdefer {
            _ = source.?.Shutdown();
            _ = source.?.IUnknown.Release();
        }

        var reader_attrs: ?*win32.IMFAttributes = null;
        try checkCamera(p, win32.MFCreateAttributes(&reader_attrs, 3), "Creating attributes");
        defer _ = reader_attrs.?.IUnknown.Release();
        try checkCamera(p, reader_attrs.?.SetUnknown(&win32.MF_SOURCE_READER_ASYNC_CALLBACK, &callback.iface.IUnknown), "Setting the webcam's reader to read asynchronously");
        if (gpu) |g| {
            try checkCamera(p, reader_attrs.?.SetUnknown(&win32.MF_SOURCE_READER_D3D_MANAGER, &g.manager.IUnknown), "Giving the webcam's reader the GPU");
            try checkCamera(p, reader_attrs.?.SetUINT32(&win32.MF_SOURCE_READER_ENABLE_ADVANCED_VIDEO_PROCESSING, 1), "Enabling format conversion");
        } else {
            try checkCamera(p, reader_attrs.?.SetUINT32(&win32.MF_SOURCE_READER_ENABLE_VIDEO_PROCESSING, 1), "Enabling format conversion");
        }
        var reader: ?*win32.IMFSourceReader = null;
        try checkCamera(p, win32.MFCreateSourceReaderFromMediaSource(source, reader_attrs, &reader), "Creating the webcam's reader");
        errdefer _ = reader.?.IUnknown.Release();

        var best: ?video.VideoFormat = null;
        var best_index: u32 = 0;
        var index: u32 = 0;
        while (true) : (index += 1) {
            var media_type: ?*win32.IMFMediaType = null;
            const hr = reader.?.GetNativeMediaType(video.video_stream, index, &media_type);
            if (hr == win32.MF_E_NO_MORE_TYPES) break;
            try checkCamera(p, hr, "Listing the webcam's formats");
            defer _ = media_type.?.IUnknown.Release();
            const f: video.VideoFormat = try .of(&media_type.?.IMFAttributes, p);
            if (!usable(f)) continue;
            if (best == null or better(f, best.?)) {
                best = f;
                best_index = index;
            }
        }
        const native = best orelse {
            p.* = .{ .no_format = .{ .width = max_width, .height = max_height } };
            return error.Failed;
        };
        // The device's format first, as chosen: otherwise the reader picks one it can convert
        // from, maybe smaller or slower, and scales or repeats frames to what was asked.
        {
            var media_type: ?*win32.IMFMediaType = null;
            try checkCamera(p, reader.?.GetNativeMediaType(video.video_stream, best_index, &media_type), "Choosing the webcam's format");
            defer _ = media_type.?.IUnknown.Release();
            try checkCamera(p, reader.?.SetCurrentMediaType(video.video_stream, null, media_type), "Choosing the webcam's format");
        }
        // Then NV12 out of the reader, converted from it if it isn't already.
        var format = native;
        format.subtype = win32.MFVideoFormat_NV12;
        if (conversionCost(native) != 0) {
            const media_type = try format.mediaType(p);
            defer _ = media_type.IUnknown.Release();
            try checkCamera(p, reader.?.SetCurrentMediaType(video.video_stream, null, media_type), "Choosing the webcam's output format");
        }
        try checkDeviceFormat(source.?, native, p);
        return .{ .source = source.?, .reader = reader.?, .format = format, .native_subtype = native.subtype, .callback = callback };
    }

    /// The device runs at `want`: fails if the reader chose another native format.
    fn checkDeviceFormat(source: *win32.IMFMediaSource, want: video.VideoFormat, p: *video.Problem) error{Failed}!void {
        var pd: ?*win32.IMFPresentationDescriptor = null;
        try checkCamera(p, source.CreatePresentationDescriptor(&pd), "Checking the webcam's format");
        defer _ = pd.?.IUnknown.Release();
        var selected: win32.BOOL = 0;
        var sd: ?*win32.IMFStreamDescriptor = null;
        try checkCamera(p, pd.?.GetStreamDescriptorByIndex(0, &selected, &sd), "Checking the webcam's format");
        defer _ = sd.?.IUnknown.Release();
        var handler: ?*win32.IMFMediaTypeHandler = null;
        try checkCamera(p, sd.?.GetMediaTypeHandler(&handler), "Checking the webcam's format");
        defer _ = handler.?.IUnknown.Release();
        var current: ?*win32.IMFMediaType = null;
        try checkCamera(p, handler.?.GetCurrentMediaType(&current), "Checking the webcam's format");
        defer _ = current.?.IUnknown.Release();
        const got: video.VideoFormat = try .of(&current.?.IMFAttributes, p);
        if (got.width != want.width or got.height != want.height or
            @as(u64, got.fps_num) * want.fps_den != @as(u64, want.fps_num) * got.fps_den or
            !std.mem.eql(u8, &got.subtype.Bytes, &want.subtype.Bytes))
        {
            p.* = .{ .device_format = .{ .want = want, .got = got } };
            return error.Failed;
        }
    }

    /// A read under way is flushed (its result, if any, comes to the callback, which keeps it)
    /// before the reader goes: waits at most flush_wait_ms for that.
    pub fn close(c: *Camera) void {
        if (c.reading) {
            if (!c.reader.Flush(all_streams).failed)
                _ = win32.WaitForSingleObject(c.callback.flushed_event, flush_wait_ms);
        }
        _ = c.reader.IUnknown.Release();
        _ = c.source.Shutdown();
        _ = c.source.IUnknown.Release();
        c.* = undefined;
    }

    const flush_wait_ms = 1000;
    const all_streams: u32 = @bitCast(@backingInt(win32.MF_SOURCE_READER_ALL_STREAMS));

    /// Asks the reader for the next frame: it comes to the callback (take).
    pub fn request(c: *Camera, p: *video.Problem) error{Failed}!void {
        std.debug.assert(!c.reading);
        try checkCamera(p, c.reader.ReadSample(video.video_stream, 0, null, null, null, null), "Reading from the webcam");
        c.reading = true;
    }

    /// The read's result, once the callback signalled it: a frame (the caller releases it),
    /// or null if it had none (a gap in the stream: read again). Fails if the read did, the
    /// stream ended, or the camera changed its format.
    pub fn take(c: *Camera, p: *video.Problem) error{Failed}!?video.Frame {
        const r = c.callback.take() orelse return null;
        c.reading = false;
        errdefer if (r.sample) |s| {
            _ = s.IUnknown.Release();
        };
        try checkCamera(p, r.hr, "Reading from the webcam");
        const flag = struct {
            fn has(flags: u32, f: win32.MF_SOURCE_READER_FLAG) bool {
                return flags & @as(u32, @bitCast(@backingInt(f))) != 0;
            }
        }.has;
        if (flag(r.flags, win32.MF_SOURCE_READERF_ERROR)) {
            p.* = .reader_error;
            return error.Failed;
        }
        if (flag(r.flags, win32.MF_SOURCE_READERF_ENDOFSTREAM)) {
            p.* = .ended;
            return error.Failed;
        }
        if (flag(r.flags, win32.MF_SOURCE_READERF_CURRENTMEDIATYPECHANGED) or flag(r.flags, win32.MF_SOURCE_READERF_NATIVEMEDIATYPECHANGED)) {
            p.* = .format_changed;
            return error.Failed;
        }
        // A gap in the stream (a stream tick) has no sample.
        const s = r.sample orelse {
            try c.request(p);
            return null;
        };
        return .{ .sample = s, .time = r.time };
    }
};

/// video.check, for calls on the webcam: their failures say what they mean for it (in use by
/// another app, blocked by privacy settings).
fn checkCamera(p: *video.Problem, hr: win32.HRESULT, what: []const u8) error{Failed}!void {
    if (!hr.failed) return;
    p.* = .{ .camera_call = .{ .what = what, .hr = hr } };
    return error.Failed;
}

test "the reader's callback hands over each read's result, and is freed with its last reference" {
    const cb = ReaderCallback.create(std.testing.allocator);
    // The reader takes a reference, as it would.
    var unknown: *anyopaque = undefined;
    try std.testing.expectEqual(win32.S_OK, cb.iface.IUnknown.QueryInterface(win32.IID_IMFSourceReaderCallback, &unknown));
    try std.testing.expectEqual(@as(*anyopaque, @ptrCast(&cb.iface)), unknown);
    try std.testing.expectEqual(win32.E_NOINTERFACE, cb.iface.IUnknown.QueryInterface(win32.IID_IMFSample, &unknown));
    try std.testing.expectEqual(null, cb.take());
    // A read ends (a gap: no sample): the event is set, and the result is there once.
    try std.testing.expectEqual(win32.S_OK, cb.iface.OnReadSample(.fromInt(0), 0, 256, 12345, null));
    try std.testing.expectEqual(0, @backingInt(win32.WaitForSingleObject(cb.event, 0)));
    const r = cb.take().?;
    try std.testing.expectEqual(256, r.flags);
    try std.testing.expectEqual(12345, r.time);
    try std.testing.expectEqual(null, cb.take());
    try std.testing.expectEqual(win32.S_OK, cb.iface.OnFlush(0));
    try std.testing.expectEqual(0, @backingInt(win32.WaitForSingleObject(cb.flushed_event, 0)));
    // With a frame: the callback keeps a reference until it's taken, and one left untaken
    // goes with the callback.
    if (!win32.MFStartup(win32.MF_VERSION, win32.MFSTARTUP_FULL).failed) {
        defer video.mfShutdown();
        var sample: ?*win32.IMFSample = null;
        try std.testing.expect(!win32.MFCreateSample(&sample).failed);
        const refs = struct {
            fn of(x: *win32.IMFSample) u32 {
                _ = x.IUnknown.AddRef();
                return x.IUnknown.Release();
            }
        }.of;
        try std.testing.expectEqual(1, refs(sample.?));
        _ = cb.iface.OnReadSample(.fromInt(0), 0, 0, 1, sample);
        try std.testing.expectEqual(2, refs(sample.?));
        const taken = cb.take().?;
        try std.testing.expectEqual(sample.?, taken.sample.?);
        _ = taken.sample.?.IUnknown.Release();
        try std.testing.expectEqual(1, refs(sample.?));
        // Left untaken when the callback goes.
        _ = cb.iface.OnReadSample(.fromInt(0), 0, 0, 2, sample);
        try std.testing.expectEqual(2, refs(sample.?));
        cb.release();
        try std.testing.expectEqual(0, cb.iface.IUnknown.Release());
        try std.testing.expectEqual(1, refs(sample.?));
        _ = sample.?.IUnknown.Release();
        return;
    }
    // Ours goes first, then the reader's: freed then (the testing allocator says if not).
    cb.release();
    try std.testing.expectEqual(0, cb.iface.IUnknown.Release());
}

test "waiting for a webcam's drain ends when its thread has exited" {
    var c: Capture = .{
        .id = 1,
        .symbolic_link = undefined,
        .hwnd = undefined,
        .thread = undefined,
        .gpa = std.testing.allocator,
        .stop_event = createEvent(true),
        .exited_event = createEvent(true),
        .drain_event = createEvent(false),
        .drained_event = createEvent(false),
    };
    defer for ([_]win32.HANDLE{ c.stop_event, c.drain_event, c.drained_event, c.exited_event }) |h| win32.closeHandle(h);
    // Not live, or no recorder: nothing to drain, nothing to wait for.
    c.requestDrain();
    try std.testing.expect(!c.drain_requested.load(.acquire));
    // Asked while live, the thread then failing: the wait ends at once, not at its deadline.
    var recorder: record.AudioPoolSource = undefined;
    c.recorder = .{ .source = &recorder, .start = 0 };
    c.state = .{ .live = undefined };
    c.requestDrain();
    try std.testing.expect(c.drain_requested.load(.acquire));
    _ = win32.SetEvent(c.exited_event);
    const start = record.qpc100ns();
    c.waitDrained(Capture.drainDeadline());
    try std.testing.expect(record.qpc100ns() - start < Capture.drain_wait_ms * 10_000 / 2);
    try std.testing.expect(!c.drain_requested.load(.acquire));
}

test "a webcam is live from its first frame, not before" {
    if (win32.MFStartup(win32.MF_VERSION, win32.MFSTARTUP_FULL).failed) return error.SkipZigTest;
    defer video.mfShutdown();
    const hwnd = win32.CreateWindowExW(.{}, win32.L("Message"), null, .{}, 0, 0, 0, 0, win32.HWND_MESSAGE, null, null, null) orelse
        win32.panicWin32("CreateWindowEx(message-only)", win32.GetLastError());
    defer if (0 == win32.DestroyWindow(hwnd)) win32.panicWin32("DestroyWindow", win32.GetLastError());
    var c: Capture = .{
        .id = 1,
        .symbolic_link = undefined,
        .hwnd = hwnd,
        .thread = undefined,
        .gpa = std.testing.allocator,
        .stop_event = createEvent(true),
        .exited_event = createEvent(true),
        .drain_event = createEvent(false),
        .drained_event = createEvent(false),
    };
    defer for ([_]win32.HANDLE{ c.stop_event, c.drain_event, c.drained_event, c.exited_event }) |h| win32.closeHandle(h);
    const callback = ReaderCallback.create(std.testing.allocator);
    defer callback.release();

    // Gives two gaps, then a frame, then fails, noting whether the webcam was live at each read.
    const Reader = struct {
        iface: win32.IMFSourceReader = .{ .vtable = &vtable },
        c: *Capture,
        callback: *ReaderCallback,
        reads: u32 = 0,
        live: [4]bool = undefined,

        const vtable: win32.IMFSourceReader.VTable = blk: {
            var v: win32.IMFSourceReader.VTable = undefined;
            v.ReadSample = readSample;
            break :blk v;
        };

        fn readSample(iface: *const win32.IMFSourceReader, _: u32, _: u32, _: ?*u32, _: ?*u32, _: ?*i64, _: ?*?*win32.IMFSample) callconv(.winapi) win32.HRESULT {
            const reader: *@This() = @constCast(@alignCast(@fieldParentPtr("iface", iface)));
            reader.live[reader.reads] = reader.c.isLive();
            reader.reads += 1;
            var sample: ?*win32.IMFSample = null;
            switch (reader.reads) {
                1, 2 => {},
                3 => {
                    const hr = win32.MFCreateSample(&sample);
                    if (hr.failed) win32.panicHresult("MFCreateSample", hr);
                },
                else => return win32.E_FAIL,
            }
            defer if (sample) |s| {
                _ = s.IUnknown.Release();
            };
            return reader.callback.iface.OnReadSample(win32.S_OK, 0, 0, 0, sample);
        }
    };
    var reader: Reader = .{ .c = &c, .callback = callback };
    var camera: Camera = .{ .source = undefined, .reader = &reader.iface, .format = undefined, .native_subtype = undefined, .callback = callback };
    var p: video.Problem = undefined;
    // The read that fails comes before the frame is encoded.
    try std.testing.expectError(error.Failed, captureFrames(&c, undefined, &camera, undefined, &p));
    try std.testing.expectEqual(win32.E_FAIL, p.camera_call.hr);
    try std.testing.expectEqual([4]bool{ false, false, false, true }, reader.live);
}

test "a webcam's capture starts, and stops at once" {
    {
        const hr = win32.CoInitializeEx(null, win32.COINIT_MULTITHREADED);
        if (hr.failed) return error.SkipZigTest;
    }
    defer win32.CoUninitialize();
    if (win32.MFStartup(win32.MF_VERSION, win32.MFSTARTUP_FULL).failed) return error.SkipZigTest;
    defer video.mfShutdown();
    // The first webcam, if there is one.
    var p: video.Problem = undefined;
    var devices: video.Activates = try enumDevices(&p);
    defer devices.deinit();
    if (devices.items.len == 0) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const id = try allocAttrString(gpa, &devices.items[0].IMFAttributes, &win32.MF_DEVSOURCE_ATTRIBUTE_SOURCE_TYPE_VIDCAP_SYMBOLIC_LINK, &p, "Reading a webcam's id");
    defer gpa.free(id);
    // Somewhere for its status messages.
    const hwnd = win32.CreateWindowExW(.{}, win32.L("Message"), null, .{}, 0, 0, 0, 0, win32.HWND_MESSAGE, null, null, null) orelse
        win32.panicWin32("CreateWindowEx(message-only)", win32.GetLastError());
    defer _ = win32.DestroyWindow(hwnd);

    const c = Capture.create(gpa, 1, id, hwnd);
    var destroyed = false;
    defer if (!destroyed) c.destroy(gpa);
    // Opening a camera can take a few seconds, before the first frame's allowance.
    const deadline = record.qpc100ns() + 2 * Capture.first_frame_ms * 10_000;
    while (true) {
        const state = blk: {
            c.state_lock.lock();
            defer c.state_lock.unlock();
            break :blk c.state;
        };
        switch (state) {
            .starting => {
                try std.testing.expect(record.qpc100ns() < deadline);
                win32.Sleep(10);
            },
            .live => |l| {
                try std.testing.expect(l.format.width > 0 and l.encoder_len > 0);
                break;
            },
            .failed => |f| {
                std.debug.print("webcam failed to start: {s}\n", .{f.message.slice()});
                // Another app holding it, or camera access blocked: nothing to test here.
                // Anything else is a failure.
                if (f.unavailable) return error.SkipZigTest;
                return error.TestUnexpectedResult;
            },
        }
    }
    // Frames come, through the encoder.
    while (c.counts.encoded.load(.monotonic) < 5) {
        try std.testing.expect(c.isLive());
        try std.testing.expect(record.qpc100ns() < deadline);
        win32.Sleep(10);
    }
    // Stopping doesn't wait for the camera: it used to wait forever (a read that couldn't be
    // woken), which hung quitting. Closing the camera takes a few hundred milliseconds.
    const start = record.qpc100ns();
    destroyed = true;
    c.destroy(gpa);
    const ms = (record.qpc100ns() - start) / 10_000;
    errdefer std.debug.print("stopping took {d} ms\n", .{ms});
    try std.testing.expect(ms < 1000);
}

test "format choice: smooth first, then bigger, faster, and cheaper to convert" {
    const nv12 = win32.MFVideoFormat_NV12;
    var mjpg = win32.MFVideoFormat_NV12;
    mjpg.Ints.a = std.mem.readInt(u32, "MJPG", .little);
    const f1080_5: video.VideoFormat = .{ .subtype = nv12, .width = 1920, .height = 1080, .fps_num = 5, .fps_den = 1 };
    const f720_30: video.VideoFormat = .{ .subtype = nv12, .width = 1280, .height = 720, .fps_num = 30, .fps_den = 1 };
    const f720_15: video.VideoFormat = .{ .subtype = nv12, .width = 1280, .height = 720, .fps_num = 15, .fps_den = 1 };
    const f720_30_mjpg: video.VideoFormat = .{ .subtype = mjpg, .width = 1280, .height = 720, .fps_num = 30, .fps_den = 1 };
    try std.testing.expect(Camera.better(f720_30, f1080_5));
    try std.testing.expect(!Camera.better(f1080_5, f720_30));
    try std.testing.expect(Camera.better(f720_30, f720_15));
    try std.testing.expect(Camera.better(f720_30, f720_30_mjpg));
    try std.testing.expect(!Camera.better(f720_30_mjpg, f720_30));
    // No rate, or too big, isn't usable.
    try std.testing.expect(!Camera.usable(video.VideoFormat{ .subtype = nv12, .width = 640, .height = 480, .fps_num = 0, .fps_den = 1 }));
    try std.testing.expect(!Camera.usable(video.VideoFormat{ .subtype = nv12, .width = 3840, .height = 2160, .fps_num = 30, .fps_den = 1 }));
    try std.testing.expect(Camera.usable(f720_30));
}

test "a format that doesn't say its frame rate isn't used" {
    var attrs: ?*win32.IMFAttributes = null;
    try std.testing.expect(!win32.MFCreateAttributes(&attrs, 2).failed);
    defer _ = attrs.?.IUnknown.Release();
    var p: video.Problem = undefined;
    try std.testing.expectError(error.Failed, video.VideoFormat.of(attrs.?, &p));
    try std.testing.expectFmt("Reading a webcam format's type failed, error 0xC00D36E6", "{f}", .{p});
    try std.testing.expect(!attrs.?.SetGUID(&win32.MF_MT_SUBTYPE, &win32.MFVideoFormat_NV12).failed);
    try std.testing.expect(!attrs.?.SetUINT64(&win32.MF_MT_FRAME_SIZE, 1280 << 32 | 720).failed);
    const f: video.VideoFormat = try .of(attrs.?, &p);
    try std.testing.expectEqual(1280, f.width);
    try std.testing.expectEqual(720, f.height);
    try std.testing.expect(!Camera.usable(f));
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("unknown", try video.attrString(attrs.?, &win32.MFT_FRIENDLY_NAME_Attribute, &buf, &p, ""));
}

const std = @import("std");
const video = @import("video.zig");
const win32 = @import("win32").everything;
const wintrace = @import("wintrace");
const bb = @import("bb.zig");
const record = @import("record.zig");
const wasapi = @import("wasapi.zig");
