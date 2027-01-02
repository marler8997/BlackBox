//! Webcams, part of the Windows platform layer: listing them and what they deliver, through
//! Media Foundation.
//!
//! A webcam's frames are too big to journal raw the way audio is (1080p at 30 fps in NV12 is
//! about 93 MB/s), so they're encoded to H.264 as they arrive (video.zig), by the GPU's encoder
//! when it has one, and the journal gets the encoded frames. `probe` shows what a machine has
//! for that.

/// Lists the webcams for the devices menu, with bb.addDevice. Their ids are their symbolic
/// links, for video.Capture.create.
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

/// A live webcam that sends nothing for this long has stopped. As long as an audio
/// capture waits for a packet; a camera slows to 15 fps in the dark, never this slow.
const stall_ms = 2000;
/// Its first frame can take longer: the camera starts on the first read, and exposure
/// settles, or effects (Windows Studio Effects) start, before it.
const first_frame_ms = 10_000;

/// The webcam's capture (see video.Capture), on its thread. Returns when stopped (stop_event),
/// or fails.
///
/// The camera's reader runs asynchronously: it hands each frame to a callback (on Media
/// Foundation's thread), which signals the capture thread. The capture thread waits for that,
/// for stop_event and for wake_event, with a timeout, as an audio capture waits for its
/// packets: so stopping doesn't wait for the camera, and a camera that stops sending fails
/// after a timeout, all on its own thread. (A synchronous read can't be woken: it waits for
/// the next frame whatever else happens, even the camera being shut down.)
pub fn capture(c: *video.Capture, symbolic_link: [:0]const u16, p: *video.Problem) error{Failed}!void {
    var gpu: ?video.Gpu = null;
    defer if (gpu) |*g| g.deinit();
    var encoder: video.Encoder = try .create(c.gpa, null, &gpu, p);
    defer encoder.destroy();
    const callback = ReaderCallback.create(c.gpa);
    defer callback.release();
    var camera: Camera = try .open(symbolic_link, if (gpu) |*g| g else null, callback, p);
    defer camera.close();
    try encoder.start(camera.format, p);
    c.novideo = try video.makeNoVideo(c.gpa, null, camera.format, p);

    var live = encoder.liveStatus(camera.format, gpu != null);
    {
        var w: std.Io.Writer = .fixed(&live.camera_format_buf);
        // The longest: a GUID's 32 hex digits.
        video.writeSubtype(&w, camera.native_subtype) catch unreachable;
        live.camera_format_len = @intCast(w.end);
        live.camera_converted = !std.mem.eql(u8, &camera.native_subtype.Bytes, &camera.format.subtype.Bytes);
    }
    try captureFrames(c, live, &camera, &encoder, p);
}

/// From the opened camera to the encoder: `live` from the first frame on. Returns when stopped
/// (stop_event), or fails.
fn captureFrames(c: *video.Capture, live: bb.SourceStatus.VideoLive, camera: *Camera, encoder: *video.Encoder, p: *video.Problem) error{Failed}!void {
    var sink: video.RecorderSink = .{ .c = c };
    var number: u64 = 0;
    // When the last frame came (or the camera was opened): a stall is counted from there,
    // whatever else wakes the thread meanwhile (drains, frameless stream ticks).
    var last_frame_qpc = record.qpc100ns();
    try camera.request(p);
    const handles = [_]?win32.HANDLE{ c.stop_event, c.wake_event, camera.callback.event };
    while (true) {
        const limit_hns = @as(u64, if (number == 0) first_frame_ms else stall_ms) * 10_000;
        const now = record.qpc100ns();
        const waited = now -| last_frame_qpc;
        if (waited >= limit_hns) {
            p.* = .{ .stalled = if (number == 0) .{ .what = .first_frame, .seconds = first_frame_ms / 1000 } else .{ .what = .frames, .seconds = stall_ms / 1000 } };
            return error.Failed;
        }
        try sink.checkEncoder(p);
        const timeout: u32 = @intCast((limit_hns - waited + 9_999) / 10_000);
        switch (@backingInt(win32.WaitForMultipleObjects(handles.len, &handles, 0, timeout))) {
            0 => return, // stop_event
            1 => { // wake_event
                try sink.drainIfAsked(encoder, p);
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
        // Cameras may give two frames almost at once: the encoder gets a frame's time to ask for
        // the second. One that needs longer can't keep up, and would fall ever further behind.
        _ = try sink.encode(encoder, frame, @intCast(encoder.frame_duration), p);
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
        cb.* = .{ .gpa = gpa, .event = video.createEvent(false), .flushed_event = video.createEvent(false) };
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
    try video.check(p, win32.MFCreateSourceReaderFromMediaSource(source, null, &reader), "Reading a webcam's formats");
    defer _ = reader.?.IUnknown.Release();
    var index: u32 = 0;
    while (true) : (index += 1) {
        var media_type: ?*win32.IMFMediaType = null;
        const hr = reader.?.GetNativeMediaType(video.video_stream, index, &media_type);
        if (hr == win32.MF_E_NO_MORE_TYPES) break;
        try video.check(p, hr, "Reading a webcam's formats");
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
    /// Gets the reader's frames (it reads asynchronously, see capture).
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

test "a webcam is live from its first frame, not before" {
    if (win32.MFStartup(win32.MF_VERSION, win32.MFSTARTUP_FULL).failed) return error.SkipZigTest;
    defer video.mfShutdown();
    const hwnd = win32.CreateWindowExW(.{}, win32.L("Message"), null, .{}, 0, 0, 0, 0, win32.HWND_MESSAGE, null, null, null) orelse
        win32.panicWin32("CreateWindowEx(message-only)", win32.GetLastError());
    defer if (0 == win32.DestroyWindow(hwnd)) win32.panicWin32("DestroyWindow", win32.GetLastError());
    var c: video.Capture = .{
        .id = 1,
        .source = undefined,
        .hwnd = hwnd,
        .thread = undefined,
        .gpa = std.testing.allocator,
        .stop_event = video.createEvent(true),
        .exited_event = video.createEvent(true),
        .wake_event = video.createEvent(false),
        .drained_event = video.createEvent(true),
    };
    defer for ([_]win32.HANDLE{ c.stop_event, c.wake_event, c.drained_event, c.exited_event }) |h| win32.closeHandle(h);
    const callback = ReaderCallback.create(std.testing.allocator);
    defer callback.release();

    // Gives two gaps, then a frame, then fails, noting whether the webcam was live at each read.
    const Reader = struct {
        iface: win32.IMFSourceReader = .{ .vtable = &vtable },
        c: *video.Capture,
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
    const link = try std.unicode.wtf8ToWtf16LeAllocZ(gpa, id);
    // Somewhere for its status messages.
    const hwnd = win32.CreateWindowExW(.{}, win32.L("Message"), null, .{}, 0, 0, 0, 0, win32.HWND_MESSAGE, null, null, null) orelse
        win32.panicWin32("CreateWindowEx(message-only)", win32.GetLastError());
    defer _ = win32.DestroyWindow(hwnd);

    const c = video.Capture.create(gpa, 1, .{ .webcam = link }, hwnd);
    var destroyed = false;
    defer if (!destroyed) c.destroy(gpa);
    // Opening a camera can take a few seconds, before the first frame's allowance.
    const deadline = record.qpc100ns() + 2 * first_frame_ms * 10_000;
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
