//! Video encoding, shared by the video sources (webcams, screens): H.264 by Media Foundation, on
//! the GPU when there's an encoder there, and the NO VIDEO picture a file shows without video.

/// A keyframe every 2 seconds: where a file can be cut, seeked to and recovered from.
const keyframe_hns = 20_000_000;

/// Keyframes by time, not frames: the encoder makes one every keyframe_hns of frames at the
/// camera's announced rate, so a camera that slows (a BRIO announcing 60 fps gives ~33 in low
/// light) would make them rarer, 3.6 s apart. This asks for one when none has come out for
/// keyframe_hns of capture time, and not again until that long after asking (an encoder
/// that looks ahead gives it some frames later).
pub const KeyframeClock = struct {
    interval: i64 = keyframe_hns,
    /// When the last keyframe out, and the last asked for, were captured (100ns units).
    last_out: ?i64 = null,
    last_asked: ?i64 = null,

    /// Whether to ask for a keyframe at a frame captured at `time`: if so, it's taken as asked.
    pub fn due(k: *KeyframeClock, time: i64) bool {
        const out = k.last_out orelse return false;
        if (time - out < k.interval) return false;
        if (k.last_asked) |asked| if (time - asked < k.interval) return false;
        k.last_asked = time;
        return true;
    }

    /// A keyframe came out, captured at `time`.
    pub fn keyframeOut(k: *KeyframeClock, time: i64) void {
        k.last_out = time;
    }
};

test KeyframeClock {
    var k: KeyframeClock = .{};
    // Before any keyframe came out: the encoder makes the first.
    try std.testing.expect(!k.due(0));
    k.keyframeOut(0);
    // A camera at half its rate: frames every 1/15 s where 1/30 was announced.
    var keyframes: u32 = 0;
    var t: i64 = 0;
    while (t < 10 * 10_000_000) : (t += 666_666) {
        if (k.due(t)) {
            keyframes += 1;
            // Out a few frames later, as from an encoder that looks ahead.
            k.keyframeOut(t + 3 * 666_666);
        }
    }
    // One every 2 seconds or so (each counted from the last out), not one a frame.
    try std.testing.expect(keyframes >= 4 and keyframes <= 5);
}

/// In UTF-8: up to 3 bytes for each UTF-16 unit.
pub const max_adapter_name = 3 * @typeInfo(@FieldType(win32.DXGI_ADAPTER_DESC, "Description")).array.len;

/// The name of the GPU `want` picks (see Gpu.init: the first adapter, the default, if none),
/// into `buf`. It's only shown: if it can't be read, it's "unknown" and why.
pub fn adapterName(want: ?Gpu.Adapter, buf: *[max_adapter_name]u8) []const u8 {
    var p: Problem = undefined;
    return readAdapterName(want, buf, &p) catch |err| switch (err) {
        error.Failed => std.fmt.bufPrint(buf, "unknown ({f})", .{p}) catch unreachable,
    };
}

fn readAdapterName(want: ?Gpu.Adapter, buf: *[max_adapter_name]u8, p: *Problem) error{Failed}![]const u8 {
    var factory: *win32.IDXGIFactory1 = undefined;
    try check(p, win32.CreateDXGIFactory1(win32.IID_IDXGIFactory1, @ptrCast(&factory)), "Listing the GPUs");
    defer _ = factory.IUnknown.Release();
    var i: u32 = 0;
    while (true) : (i += 1) {
        var a: *win32.IDXGIAdapter1 = undefined;
        const hr = factory.EnumAdapters1(i, &a);
        if (hr == win32.DXGI_ERROR_NOT_FOUND) return "unknown";
        try check(p, hr, "Listing the GPUs");
        defer _ = a.IUnknown.Release();
        var desc: win32.DXGI_ADAPTER_DESC = undefined;
        try check(p, a.IDXGIAdapter.GetDesc(&desc), "Listing the GPUs");
        const match = if (want) |w| switch (w) {
            .luid => |l| sameLuid(desc.AdapterLuid, l),
            .vendor => |v| desc.VendorId == v,
        } else true;
        if (match) return buf[0..std.unicode.wtf16LeToWtf8(buf, std.mem.sliceTo(&desc.Description, 0))];
    }
}

fn sameLuid(a: win32.LUID, b: win32.LUID) bool {
    return a.LowPart == b.LowPart and a.HighPart == b.HighPart;
}

/// How long makeNoVideo waits for an async encoder to take a frame.
const novideo_wait_ms = 2000;

/// For waits shorter than other timeouts can be (a scheduler tick, 16 ms).
const HighResTimer = struct {
    handle: win32.HANDLE,

    fn init() HighResTimer {
        return .{ .handle = win32.CreateWaitableTimerExW(null, null, win32.CREATE_WAITABLE_TIMER_HIGH_RESOLUTION, @bitCast(win32.TIMER_ALL_ACCESS)) orelse
            win32.panicWin32("CreateWaitableTimerEx", win32.GetLastError()) };
    }
    fn deinit(t: HighResTimer) void {
        win32.closeHandle(t.handle);
    }
    /// Signals its handle `hns` (100ns units) from now.
    fn set(t: HighResTimer, hns: u64) void {
        // Negative: relative.
        const due: win32.LARGE_INTEGER = .{ .QuadPart = -@as(i64, @intCast(hns)) };
        if (0 == win32.SetWaitableTimer(t.handle, &due, 0, null, null, 0)) win32.panicWin32("SetWaitableTimer", win32.GetLastError());
    }
};

/// What a webcam's file shows while there's no video from it (novideo.zig's picture), as a run
/// of frames the webcam's encoder makes for `format` (see mp4.NoVideoRun): another of the same
/// encoder, set up the same way, so the frames have the same parameters as the webcam's and
/// whatever decodes those decodes them (a GPU's decoder takes no stream another encoder
/// made: it gives black). The picture at the webcam's frame rate (see noVideoTiming), the first
/// a keyframe: the muxer repeats the run to fill a gap, so it plays as ordinary video. Made
/// once, when the webcam starts. Allocated.
pub fn makeNoVideo(gpa: std.mem.Allocator, on: ?Gpu.Id, format: VideoFormat, p: *Problem) error{Failed}![]u8 {
    var gpu: ?Gpu = null;
    defer if (gpu) |*g| g.deinit();
    var e: Encoder = try .create(gpa, on, &gpu, p);
    defer e.destroy();
    try e.start(format, p);
    const buffer = try nv12Buffer(format, p);
    defer _ = buffer.IUnknown.Release();
    {
        var data: ?*u8 = null;
        try check(p, buffer.Lock(&data, null, null), "Drawing the NO VIDEO picture");
        novideo.nv12(@as([*]u8, @ptrCast(data.?))[0..novideo.nv12Len(format.width, format.height)], format.width, format.height);
        try check(p, buffer.Unlock(), "Drawing the NO VIDEO picture");
    }
    const Sink = struct {
        gpa: std.mem.Allocator,
        bytes: std.ArrayList(u8) = .empty,
        frames: [mp4.fragment_max_frames]struct { start: usize, end: usize, time: i64, decode_time: i64, keyframe: bool } = undefined,
        count: usize = 0,
        pub fn encoded(s: *@This(), out: Encoded, q: *Problem) error{Failed}!void {
            if (s.count == s.frames.len) {
                q.* = .{ .encoder_misbehaved = "it gave more frames than it took for its NO VIDEO picture" };
                return error.Failed;
            }
            const start = s.bytes.items.len;
            s.bytes.appendSlice(s.gpa, out.parameter_sets) catch @panic("out of memory");
            s.bytes.appendSlice(s.gpa, out.bytes) catch @panic("out of memory");
            s.frames[s.count] = .{ .start = start, .end = s.bytes.items.len, .time = out.time, .decode_time = out.decode_time, .keyframe = out.keyframe };
            s.count += 1;
        }
    };
    const timing = noVideoTiming(format);
    var sink: Sink = .{ .gpa = gpa };
    defer sink.bytes.deinit(gpa);
    try e.forceKeyframe(p);
    for (0..timing.frames) |i| {
        // Each its own sample (an async encoder holds them, each with its time), the same
        // picture.
        var sample: ?*win32.IMFSample = null;
        try check(p, win32.MFCreateSample(&sample), "Creating a frame");
        defer _ = sample.?.IUnknown.Release();
        try check(p, sample.?.AddBuffer(buffer), "Creating a frame");
        const time: i64 = @intCast(i * timing.interval);
        // An encoder that never asks for the frame fails the webcam, not hangs it.
        if (!try e.encode(.{ .sample = sample.?, .time = time }, novideo_wait_ms * 10_000, &sink, p)) {
            p.* = .{ .encoder_misbehaved = "it took no frame to make its NO VIDEO picture" };
            return error.Failed;
        }
    }
    try e.drain(&sink, p);
    if (e.isDraining() or sink.count != timing.frames or !sink.frames[0].keyframe) {
        p.* = .{ .encoder_misbehaved = "it didn't make its NO VIDEO picture, a keyframe and then frames" };
        return error.Failed;
    }
    // The run: its frames' times from its first's.
    var blob: std.ArrayList(u8) = .empty;
    errdefer blob.deinit(gpa);
    blob.appendSlice(gpa, std.mem.asBytes(&mp4.NoVideoRun{ .interval = timing.interval, .frames = timing.frames })) catch @panic("out of memory");
    const first = sink.frames[0];
    for (sink.frames[0..sink.count]) |fr| {
        const shown = fr.time - first.time;
        const decode = fr.decode_time - first.decode_time;
        if (shown < 0 or decode < 0 or shown > std.math.maxInt(u32) or decode > std.math.maxInt(u32)) {
            p.* = .{ .encoder_misbehaved = "its NO VIDEO frames' times aren't a run's" };
            return error.Failed;
        }
        const header: mp4.NoVideoFrame = .{ .len = @intCast(fr.end - fr.start), .keyframe = @intFromBool(fr.keyframe), .shown = @intCast(shown), .decode = @intCast(decode) };
        blob.appendSlice(gpa, std.mem.asBytes(&header)) catch @panic("out of memory");
        blob.appendSlice(gpa, sink.bytes.items[fr.start..fr.end]) catch @panic("out of memory");
    }
    // As the muxer will take it.
    _ = mp4.NoVideoRun.parse(blob.items) catch {
        p.* = .{ .encoder_misbehaved = "its NO VIDEO frames aren't a run (see mp4.NoVideoRun)" };
        return error.Failed;
    };
    if (blob.items.len > record.max_novideo) {
        p.* = .{ .encoder_misbehaved = "its NO VIDEO frames are more than a recording takes" };
        return error.Failed;
    }
    return blob.toOwnedSlice(gpa) catch @panic("out of memory");
}

/// makeNoVideo's run: novideo_run_hns long, a frame at the webcam's rate (as many frames as
/// its own frames, so a decoder's latency, counted in frames, is as short for it: Windows'
/// decoder holds dozens before giving the first, seconds of frames twice a second). The
/// first frame is a keyframe of about 1 KB (640x480 on NVIDIA's encoder; 1.4 KB at 1080p),
/// the others about 30 bytes (the picture doesn't change), and the MP4 has 16 more for each:
/// about 7 MB an hour of gap at 640x480 and 30 fps, roughly 12 at 1080p and 60 (a webcam's
/// own video is GBs an hour), a keyframe to seek to every 2 seconds.
const novideo_run_hns = 20_000_000;

/// The run's frames for `format`: its frame duration, and how many fit novideo_run_hns (at
/// most a fragment's).
fn noVideoTiming(format: VideoFormat) struct { interval: u32, frames: u32 } {
    const interval: u32 = @intCast(@max(1, @as(u64, 10_000_000) * format.fps_den / format.fps_num));
    return .{ .interval = interval, .frames = @intCast(@min(mp4.fragment_max_frames, @max(1, novideo_run_hns / interval))) };
}

/// An NV12 frame's buffer, of `f`'s size, in system memory, its contents undefined.
fn nv12Buffer(f: VideoFormat, p: *Problem) error{Failed}!*win32.IMFMediaBuffer {
    var buffer: ?*win32.IMFMediaBuffer = null;
    const len: u32 = @intCast(novideo.nv12Len(f.width, f.height));
    try check(p, win32.MFCreateMemoryBuffer(len, &buffer), "Creating a frame");
    errdefer _ = buffer.?.IUnknown.Release();
    try check(p, buffer.?.SetCurrentLength(len), "Creating a frame");
    return buffer.?;
}

/// A hardware encoder's vendor id ("VEN_8086"), as DXGI numbers adapters' vendors.
fn parseVendor(s: []const u8) ?u32 {
    if (!std.mem.startsWith(u8, s, "VEN_")) return null;
    return std.fmt.parseInt(u32, s["VEN_".len..], 16) catch null;
}

test parseVendor {
    try std.testing.expectEqual(0x8086, parseVendor("VEN_8086"));
    try std.testing.expectEqual(0x10DE, parseVendor("VEN_10DE"));
    try std.testing.expectEqual(null, parseVendor("8086"));
    try std.testing.expectEqual(null, parseVendor("VEN_XYZ"));
}

/// Whether an encoded frame (Annex B) has an SPS. One that isn't Annex B hasn't: the muxer
/// says what's wrong with it.
fn hasSps(bytes: []const u8) bool {
    var it = mp4.NalIterator.init(bytes) catch return false;
    while (it.next()) |nal| if (nal.len > 0 and mp4.nalType(nal) == mp4.NalType.sps) return true;
    return false;
}

test hasSps {
    try std.testing.expect(hasSps(&.{ 0, 0, 0, 1, 0x09, 0x10, 0, 0, 0, 1, 0x67, 0x64, 0, 0, 1, 0x68, 0xee, 0, 0, 1, 0x65, 0x88 }));
    // An IDR slice alone: its parameter sets went before (or only in the output type).
    try std.testing.expect(!hasSps(&.{ 0, 0, 0, 1, 0x09, 0x10, 0, 0, 1, 0x65, 0x88 }));
    try std.testing.expect(!hasSps(&.{ 0x65, 0x88 }));
}

/// A video media type's essentials.
pub const VideoFormat = struct {
    subtype: win32.Guid,
    width: u32,
    height: u32,
    /// Frames per second, as a fraction.
    fps_num: u32,
    fps_den: u32,

    /// A size or rate the type doesn't say is 0.
    pub fn of(attrs: *win32.IMFAttributes, p: *Problem) error{Failed}!VideoFormat {
        var subtype: win32.Guid = undefined;
        try check(p, attrs.GetGUID(&win32.MF_MT_SUBTYPE, &subtype), "Reading a webcam format's type");
        const size = try attrU64(attrs, &win32.MF_MT_FRAME_SIZE, p, "Reading a webcam format's size");
        const rate = try attrU64(attrs, &win32.MF_MT_FRAME_RATE, p, "Reading a webcam format's frame rate");
        return .{
            .subtype = subtype,
            .width = @intCast(size >> 32),
            .height = @truncate(size),
            .fps_num = @intCast(rate >> 32),
            .fps_den = @truncate(rate),
        };
    }

    pub fn atLeastFps(f: VideoFormat, fps: u32) bool {
        return f.fps_num >= @as(u64, fps) * f.fps_den;
    }

    /// A keyframe every keyframe_hns of frames, at the camera's announced rate (the encoder
    /// counts frames). A camera slower than it says (in low light) makes them rarer: see
    /// KeyframeClock.
    pub fn keyframeInterval(f: VideoFormat) u32 {
        return @intCast(@max(1, @min(std.math.maxInt(u32), @as(u64, f.fps_num) * (keyframe_hns / 10_000_000) / f.fps_den)));
    }

    /// Bits per second: 0.1 bits per pixel, about 6 Mbps for 1080p at 30 fps, plenty for a
    /// webcam's mostly still picture.
    pub fn bitrate(f: VideoFormat) u32 {
        return @intCast(@as(u64, f.width) * f.height * f.fps_num / f.fps_den / 10);
    }

    /// An uncompressed video type: this format's subtype, size and rate.
    pub fn mediaType(f: VideoFormat, p: *Problem) error{Failed}!*win32.IMFMediaType {
        var t: ?*win32.IMFMediaType = null;
        try check(p, win32.MFCreateMediaType(&t), "Creating a media type");
        errdefer _ = t.?.IUnknown.Release();
        const a = &t.?.IMFAttributes;
        try check(p, a.SetGUID(&win32.MF_MT_MAJOR_TYPE, &win32.MFMediaType_Video), "Setting a media type");
        try check(p, a.SetGUID(&win32.MF_MT_SUBTYPE, &f.subtype), "Setting a media type");
        try f.setCommon(a, p);
        return t.?;
    }

    /// The H.264 type the encoder makes from frames of this format.
    fn h264Type(f: VideoFormat, p: *Problem) error{Failed}!*win32.IMFMediaType {
        var t: ?*win32.IMFMediaType = null;
        try check(p, win32.MFCreateMediaType(&t), "Creating a media type");
        errdefer _ = t.?.IUnknown.Release();
        const a = &t.?.IMFAttributes;
        try check(p, a.SetGUID(&win32.MF_MT_MAJOR_TYPE, &win32.MFMediaType_Video), "Setting a media type");
        try check(p, a.SetGUID(&win32.MF_MT_SUBTYPE, &win32.MFVideoFormat_H264), "Setting a media type");
        try check(p, a.SetUINT32(&win32.MF_MT_AVG_BITRATE, f.bitrate()), "Setting a media type");
        try check(p, a.SetUINT32(&win32.MF_MT_MPEG2_PROFILE, @intCast(@intFromEnum(win32.eAVEncH264VProfile.High))), "Setting a media type");
        try f.setCommon(a, p);
        return t.?;
    }

    fn setCommon(f: VideoFormat, a: *win32.IMFAttributes, p: *Problem) error{Failed}!void {
        try check(p, a.SetUINT64(&win32.MF_MT_FRAME_SIZE, @as(u64, f.width) << 32 | f.height), "Setting a media type");
        try check(p, a.SetUINT64(&win32.MF_MT_FRAME_RATE, @as(u64, f.fps_num) << 32 | f.fps_den), "Setting a media type");
        try check(p, a.SetUINT64(&win32.MF_MT_PIXEL_ASPECT_RATIO, 1 << 32 | 1), "Setting a media type");
        try check(p, a.SetUINT32(&win32.MF_MT_INTERLACE_MODE, @intCast(@intFromEnum(win32.MFVideoInterlaceMode.Progressive))), "Setting a media type");
    }

    pub fn format(f: VideoFormat, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try writeSubtype(w, f.subtype);
        try w.print(" {d}x{d} ", .{ f.width, f.height });
        if (f.fps_den != 0 and f.fps_num % f.fps_den == 0)
            try w.print("{d} fps", .{f.fps_num / f.fps_den})
        else if (f.fps_den != 0)
            try w.print("{d}.{d:0>2} fps ({d}/{d})", .{ f.fps_num / f.fps_den, f.fps_num % f.fps_den * 100 / f.fps_den, f.fps_num, f.fps_den })
        else
            try w.print("?/0 fps", .{});
    }
};

test VideoFormat {
    const nv12 = win32.MFVideoFormat_NV12;
    const f720_30: VideoFormat = .{ .subtype = nv12, .width = 1280, .height = 720, .fps_num = 30, .fps_den = 1 };
    // 30000/1001 is at least 15.
    try std.testing.expect((VideoFormat{ .subtype = nv12, .width = 2, .height = 2, .fps_num = 30000, .fps_den = 1001 }).atLeastFps(15));
    try std.testing.expectEqual(60, f720_30.keyframeInterval());
    try std.testing.expectEqual(1, (VideoFormat{ .subtype = nv12, .width = 2, .height = 2, .fps_num = 1, .fps_den = 3 }).keyframeInterval());
}

/// Video subtypes are a FOURCC in Media Foundation's base GUID (except a few, like RGB32's
/// D3DFORMAT code): the FOURCC if it's printable, otherwise the whole GUID.
pub fn writeSubtype(w: *std.Io.Writer, subtype: win32.Guid) std.Io.Writer.Error!void {
    var base = win32.MFVideoFormat_H264;
    base.Ints.a = subtype.Ints.a;
    if (std.mem.eql(u8, &base.Bytes, &subtype.Bytes)) {
        const fourcc: [4]u8 = @bitCast(std.mem.nativeToLittle(u32, subtype.Ints.a));
        const printable = for (fourcc) |ch| {
            if (!std.ascii.isPrint(ch)) break false;
        } else true;
        if (printable) return w.writeAll(&fourcc);
        return w.print("format {d}", .{subtype.Ints.a});
    }
    try w.print("{x}", .{subtype.Bytes});
}

/// What failed, for the user: a video source's capture, or its encoder.
pub const Problem = union(enum) {
    /// A Media Foundation (or Windows) call failed: the step, and its HRESULT.
    call: Call,
    /// A call on the webcam failed: its errors say more, as the webcam's (see webcam.checkCamera).
    camera_call: Call,
    /// The capture thread couldn't get capture priority (MMCSS): the Windows error.
    mmcss: u32,
    /// No H.264 encoder (MFTEnumEx listed none).
    no_encoder,
    /// The best encoder isn't a GPU's, which screens need.
    no_gpu_encoder,
    /// The monitor isn't there, or not any more.
    screen_gone,
    /// Its encoder can't take the new size: another capture of it can (see Capture.screenResized).
    screen_resized,
    /// The encoder didn't start for a screen this size (most take up to 4096x4096).
    screen_encoder: struct { width: u32, height: u32, call: Call },
    /// Windows gave no picture of the screen for this many seconds after the capture started.
    screen_no_picture: u32,
    /// The webcam has no format the encoders take, up to this size.
    no_format: struct { width: u32, height: u32 },
    /// The device runs at another format than the one chosen and set.
    device_format: struct { want: VideoFormat, got: VideoFormat },
    /// The reader's stream had an error (no HRESULT comes with it): the webcam going away.
    reader_error,
    /// The camera ended its stream.
    ended,
    /// The camera changed its format partway: the encoder is set up for the old one.
    format_changed,
    /// Nothing came for this many seconds: the source's first frame, or one after the last;
    /// or the encoder took frames and gave none back.
    stalled: struct { what: enum { first_frame, frames, encoder }, seconds: u32 },
    /// The encoder broke its protocol: how.
    encoder_misbehaved: []const u8,
    /// An async encoder didn't finish draining in this many milliseconds.
    drain_stuck: u32,

    pub const Call = struct { what: []const u8, hr: win32.HRESULT };

    pub fn format(p: Problem, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (p) {
            .call => |c| try w.print("{s} failed, error 0x{X:0>8}", .{ c.what, @as(u32, @bitCast(c.hr)) }),
            .camera_call => |c| switch (c.hr) {
                win32.E_ACCESSDENIED => try w.writeAll("Windows is blocking camera access, see Settings > Privacy > Camera"),
                win32.MF_E_VIDEO_RECORDING_DEVICE_INVALIDATED => try w.writeAll("The webcam was disconnected"),
                mf_e_video_recording_device_locked => try w.writeAll("Another app is using the webcam"),
                win32.MF_E_HW_MFT_FAILED_START_STREAMING => try w.writeAll("The webcam couldn't start, it may be in use by another app"),
                else => try w.print("{s} failed, error 0x{X:0>8}", .{ c.what, @as(u32, @bitCast(c.hr)) }),
            },
            .mmcss => |err| try w.print("Couldn't give the capture thread capture priority (MMCSS error {d})", .{err}),
            .no_encoder => try w.writeAll("No H.264 encoder found"),
            .no_gpu_encoder => try w.writeAll("Recording a screen needs a GPU with an H.264 encoder, and there's none"),
            .screen_gone => try w.writeAll("The screen was disconnected"),
            .screen_resized => try w.writeAll("The screen changed its resolution"),
            .screen_encoder => |s| try w.print("The GPU's H.264 encoder can't record a {d}x{d} screen: {s} failed, error 0x{X:0>8}", .{ s.width, s.height, s.call.what, @as(u32, @bitCast(s.call.hr)) }),
            .screen_no_picture => |seconds| try w.print("Windows gave no picture of the screen for {d} seconds", .{seconds}),
            .no_format => |s| try w.print("The webcam has no format up to {d}x{d} to record", .{ s.width, s.height }),
            .device_format => |d| try w.print("The webcam runs at {f}, not {f} as set", .{ d.got, d.want }),
            .reader_error => try w.writeAll("The webcam stopped (unplugged, or taken by another app)"),
            .ended => try w.writeAll("The webcam ended its video"),
            .format_changed => try w.writeAll("The webcam changed its format partway; remove it and add it again"),
            .stalled => |s| switch (s.what) {
                .first_frame => try w.print("The webcam started but sent no video (nothing for {d} seconds)", .{s.seconds}),
                .frames => try w.print("The webcam stopped sending video (nothing for {d} seconds)", .{s.seconds}),
                .encoder => try w.print("The video encoder stopped (it took frames and gave nothing back for {d} seconds)", .{s.seconds}),
            },
            .encoder_misbehaved => |how| try w.print("The video encoder misbehaved: {s}", .{how}),
            .drain_stuck => |ms| try w.print("The video encoder didn't finish draining in {d} ms", .{ms}),
        }
    }

    pub fn hresult(p: Problem) ?win32.HRESULT {
        return switch (p) {
            .call, .camera_call => |c| c.hr,
            .screen_encoder => |s| s.call.hr,
            else => null,
        };
    }

    /// The camera was busy (another app has it) or blocked (privacy settings), or this computer
    /// has no encoder for it: not this program's trouble.
    pub fn unavailable(p: Problem) bool {
        return switch (p) {
            .camera_call => |c| switch (c.hr) {
                win32.E_ACCESSDENIED, mf_e_video_recording_device_locked, win32.MF_E_HW_MFT_FAILED_START_STREAMING => true,
                else => false,
            },
            .no_encoder, .no_gpu_encoder => true,
            else => false,
        };
    }
};

/// Problems as the error window shows them, each with what Windows says about it.
pub const ProblemLog = struct {
    fixed: std.Io.Writer,
    /// The buffer is full: not everything fit.
    cut_short: bool = false,

    pub fn add(l: *ProblemLog, p: Problem) void {
        if (l.cut_short) return;
        write(&l.fixed, p) catch |err| switch (err) {
            error.WriteFailed => l.cut_short = true,
        };
    }

    fn write(w: *std.Io.Writer, p: Problem) error{WriteFailed}!void {
        if (w.end != 0) try w.writeAll("\r\n\r\n");
        try w.print("{f}", .{p});
        const hr = p.hresult() orelse return;
        var wide: [512:0]u16 = undefined;
        const n = win32.FormatMessageW(.{ .FROM_SYSTEM = 1, .IGNORE_INSERTS = 1 }, null, @bitCast(hr), 0, &wide, wide.len, null);
        if (n == 0) switch (win32.GetLastError()) {
            .ERROR_MR_MID_NOT_FOUND => return,
            else => |e| return w.print("\r\nWindows couldn't say what it means, error {d}", .{@backingInt(e)}),
        };
        const said = std.mem.trimEnd(u16, wide[0..n], win32.L("\r\n "));
        try w.print("\r\n{f}", .{std.unicode.fmtUtf16Le(said)});
    }
};

test ProblemLog {
    var buf: [1024]u8 = undefined;
    const known: Problem = .{ .call = .{ .what = "Looking for webcams", .hr = win32.E_ACCESSDENIED } };
    // WASAPI's: Windows has no text for them.
    const unknown: Problem = .{ .call = .{ .what = "Reading a webcam's name", .hr = win32.AUDCLNT_E_DEVICE_INVALIDATED } };
    {
        var l: ProblemLog = .{ .fixed = .fixed(&buf) };
        l.add(unknown);
        try std.testing.expectEqualStrings("Reading a webcam's name failed, error 0x88890004", l.fixed.buffered());
    }
    {
        // What Windows says is in the user's language.
        var l: ProblemLog = .{ .fixed = .fixed(&buf) };
        l.add(known);
        l.add(unknown);
        const text = l.fixed.buffered();
        const first = "Looking for webcams failed, error 0x80070005\r\n";
        try std.testing.expect(std.mem.startsWith(u8, text, first));
        try std.testing.expect(text[first.len] != '\r');
        try std.testing.expect(!l.cut_short);
        try std.testing.expect(std.mem.endsWith(u8, text, "\r\n\r\nReading a webcam's name failed, error 0x88890004"));
    }
    {
        var l: ProblemLog = .{ .fixed = .fixed(&buf) };
        for (0..100) |_| l.add(known);
        try std.testing.expect(l.cut_short);
        try std.testing.expectEqual(buf.len, l.fixed.end);
    }
}

test "only a webcam's own errors say it's in use or blocked" {
    const Case = struct { hr: win32.HRESULT, webcam: []const u8, encoder: []const u8 };
    for ([_]Case{
        .{ .hr = win32.E_ACCESSDENIED, .webcam = "Windows is blocking camera access, see Settings > Privacy > Camera", .encoder = "The step failed, error 0x80070005" },
        .{ .hr = mf_e_video_recording_device_locked, .webcam = "Another app is using the webcam", .encoder = "The step failed, error 0xC00D3EA3" },
        .{ .hr = win32.MF_E_HW_MFT_FAILED_START_STREAMING, .webcam = "The webcam couldn't start, it may be in use by another app", .encoder = "The step failed, error 0xC00D3704" },
    }) |case| {
        const camera: Problem = .{ .camera_call = .{ .what = "The step", .hr = case.hr } };
        try std.testing.expectFmt(case.webcam, "{f}", .{camera});
        try std.testing.expect(camera.unavailable());
        var encoder: Problem = undefined;
        try std.testing.expectError(error.Failed, check(&encoder, case.hr, "The step"));
        try std.testing.expectFmt(case.encoder, "{f}", .{encoder});
        try std.testing.expect(!encoder.unavailable());
    }
    const unplugged: Problem = .{ .camera_call = .{ .what = "Reading from the webcam", .hr = win32.MF_E_VIDEO_RECORDING_DEVICE_INVALIDATED } };
    try std.testing.expectFmt("The webcam was disconnected", "{f}", .{unplugged});
    // Any other error from the webcam: the step and the code.
    const other: Problem = .{ .camera_call = .{ .what = "Opening the webcam", .hr = win32.E_FAIL } };
    try std.testing.expectFmt("Opening the webcam failed, error 0x80004005", "{f}", .{other});
    try std.testing.expect(!other.unavailable());
}

/// MF_E_VIDEO_RECORDING_DEVICE_LOCKED: another app holds the camera.
const mf_e_video_recording_device_locked: win32.HRESULT = @bitCast(@as(u32, 0xC00D3EA3));

/// Fails with the step (`what`) and its error, if it failed.
pub fn check(p: *Problem, hr: win32.HRESULT, what: []const u8) error{Failed}!void {
    if (!hr.failed) return;
    p.* = .{ .call = .{ .what = what, .hr = hr } };
    return error.Failed;
}

pub const video_stream: u32 = @bitCast(@backingInt(win32.MF_SOURCE_READER_FIRST_VIDEO_STREAM));

pub const Frame = struct {
    sample: *win32.IMFSample,
    /// When it was captured: the reader's timestamp, which is QPC in 100ns units (the
    /// recording's clock, and WASAPI's).
    time: i64,
};

/// An H.264 frame from the encoder: the caller copies `bytes` (Annex B) before the next call.
pub const Encoded = struct {
    bytes: []const u8,
    /// When it's shown (the input frame's time), 100ns units.
    time: i64,
    /// When it's decoded, 100ns units: the encoder's decode timestamp, or `time` when it gives
    /// none (it doesn't reorder frames).
    decode_time: i64,
    keyframe: bool,
    /// For a keyframe without its SPS and PPS (an encoder that sends them only at its start,
    /// or only in its output type): those, from its output type, to go before it. So every
    /// keyframe decodes on its own: a recording's first is mid-stream (forced when it starts).
    parameter_sets: []const u8 = &.{},
};

/// An H.264 encoder (Media Foundation transform) for one camera format: the best one
/// MFTEnumEx lists, hardware ones first. Hardware encoders are asynchronous (they ask for
/// input and announce output with events), software ones synchronous; both are driven from
/// the capture thread.
pub const Encoder = struct {
    transform: *win32.IMFTransform,
    mode: union(enum) {
        sync,
        async: Async,
    },
    /// The output sample we give the encoder each time, if it doesn't allocate its own
    /// (hardware ones do): its size. Null until started (readOutputInfo), and for those.
    own_output: ?struct { sample: *win32.IMFSample, size: u32 } = null,
    /// What made it: shut down with it (ShutdownObject), as Media Foundation asks of a
    /// hardware encoder's.
    activate: *win32.IMFActivate,
    /// Its settings: rate, keyframes.
    codec: *win32.ICodecAPI,
    /// A frame's nominal duration, 100ns units, for frames that come without one.
    frame_duration: i64 = 0,
    name_buf: [128]u8 = undefined,
    name_len: usize = 0,
    hardware: bool,
    /// The GPU it runs on, if it's a hardware one: see encoderAdapter.
    adapter: ?Gpu.Adapter = null,
    /// How much later than its frames' times the encoder says they're shown: Windows' software
    /// encoder, making B-frames, says a frame later (its reorder delay), and still after a
    /// drain (it carries on the same stream); others nothing. Taken off the times it gives, so
    /// each frame is placed at the time it was captured. Measured on its first frame, a
    /// keyframe decoded and shown first: the time it went in (first_input) against the time
    /// the encoder gives it. Null until then.
    shift: ?i64 = null,
    first_input: ?i64 = null,
    /// Its output type's sequence header (SPS and PPS, Annex B), for keyframes without them
    /// (see Encoded.parameter_sets): the most the muxer takes of each, with start codes.
    sequence_header_buf: [2 * (4 + mp4.max_parameter_set)]u8 = undefined,

    const Async = struct {
        events: *win32.IMFMediaEventGenerator,
        /// Where its callbacks run, if it lets us choose. NVIDIA's encoder shuts down without
        /// waiting for its last callback, which crashes if the encoder is released first: see
        /// waitForWork.
        work_queue: ?u32,
        /// For waiting for the next event (waitForEvent).
        request: *EventRequest,
        timer: HighResTimer,
        /// Inputs it asked for and hasn't had.
        need_input: u32 = 0,
        /// Draining since (QPC, 100ns units), until METransformDrainComplete.
        draining_since: ?u64 = null,

        fn nextEvent(a: *Async, p: *Problem) error{Failed}!?*win32.IMFMediaEvent {
            const reading = "Reading the encoder's events";
            var event: ?*win32.IMFMediaEvent = null;
            // The encoder gives no events another way while one is asked for.
            if (a.request.pending) {
                switch (win32.WaitForSingleObject(a.request.ready, 0)) {
                    win32.WAIT_OBJECT_0 => {},
                    win32.WAIT_TIMEOUT => return null,
                    else => win32.panicWin32("WaitForSingleObject(encoder event)", win32.GetLastError()),
                }
                a.request.pending = false;
                event = a.request.event;
                a.request.event = null;
                try check(p, a.request.hr, reading);
                return event;
            }
            const hr = a.events.GetEvent(win32.MF_EVENT_FLAG_NO_WAIT, &event);
            if (hr == win32.MF_E_NO_EVENTS_AVAILABLE) return null;
            try check(p, hr, reading);
            return event;
        }

        /// Until there's an event for nextEvent, or `deadline` (QPC, 100ns units).
        fn waitForEvent(a: *Async, deadline: u64, p: *Problem) error{Failed}!void {
            if (!a.request.pending) {
                if (0 == win32.ResetEvent(a.request.ready)) win32.panicWin32("ResetEvent", win32.GetLastError());
                try check(p, a.events.BeginGetEvent(&a.request.iface, null), "Waiting for the encoder");
                a.request.pending = true;
            }
            a.timer.set(deadline -| record.qpc100ns());
            const handles = [_]?win32.HANDLE{ a.request.ready, a.timer.handle };
            switch (@backingInt(win32.WaitForMultipleObjects(handles.len, &handles, 0, win32.INFINITE))) {
                0, 1 => {},
                else => win32.panicWin32("WaitForMultipleObjects(encoder event)", win32.GetLastError()),
            }
        }
    };

    /// The adapter a hardware encoder is on, when there may be more than one: the one it says
    /// (MFT_ENUM_ADAPTER_LUID, set only when encoders are listed per adapter, so not by
    /// MFTEnumEx), else its vendor's first. Intel's encoder refuses a device on another
    /// vendor's GPU (E_INVALIDARG), so on a machine with an NVIDIA GPU too, the default
    /// adapter won't do. Microsoft's DX12 encoder says Microsoft's vendor (VEN_1414), which
    /// is the software adapter's (Basic Render Driver): it runs on the default adapter.
    fn encoderAdapter(attrs: *win32.IMFAttributes, p: *Problem) error{Failed}!?Gpu.Adapter {
        var l: win32.LUID = undefined;
        var size: u32 = 0;
        if (!attrs.GetBlob(&win32.MFT_ENUM_ADAPTER_LUID, @ptrCast(&l), @sizeOf(win32.LUID), &size).failed and size == @sizeOf(win32.LUID))
            return .{ .luid = l };
        if (!hasAttr(attrs, &win32.MFT_ENUM_HARDWARE_VENDOR_ID_Attribute)) return null;
        var buf: [64]u8 = undefined;
        const vendor = parseVendor(try attrString(attrs, &win32.MFT_ENUM_HARDWARE_VENDOR_ID_Attribute, &buf, p, "Reading the encoder's vendor")) orelse return null;
        return if (vendor == microsoft_vendor) null else .{ .vendor = vendor };
    }

    const microsoft_vendor = 0x1414;

    /// The best encoder, not yet started (see start): on the GPU `on`, if given and it has one. If
    /// it takes D3D11 textures (hardware ones do), `gpu` is a device on its adapter, given to
    /// it: frames go to it without leaving the GPU.
    pub fn create(gpa: std.mem.Allocator, on: ?Gpu.Id, gpu: *?Gpu, p: *Problem) error{Failed}!Encoder {
        const id = on orelse return createAt(gpa, 0, gpu, p);
        var encoders: Activates = try .enumH264Encoders(p);
        defer encoders.deinit();
        for (encoders.items) |activate| {
            const adapter = try encoderAdapter(&activate.IMFAttributes, p) orelse continue;
            const match = switch (adapter) {
                .luid => |l| sameLuid(l, id.luid),
                .vendor => |v| v == id.vendor,
            };
            if (match) return createFrom(gpa, activate, .{ .luid = id.luid }, gpu, p);
        }
        return createAt(gpa, 0, gpu, p);
    }

    /// The `index`th encoder MFTEnumEx lists (best first). Only the best is used for
    /// recording (create); the tests try the others too.
    fn createAt(gpa: std.mem.Allocator, index: usize, gpu: *?Gpu, p: *Problem) error{Failed}!Encoder {
        var encoders: Activates = try .enumH264Encoders(p);
        defer encoders.deinit();
        if (encoders.items.len <= index) {
            p.* = .no_encoder;
            return error.Failed;
        }
        const activate = encoders.items[index];
        return createFrom(gpa, activate, try encoderAdapter(&activate.IMFAttributes, p), gpu, p);
    }

    fn createFrom(gpa: std.mem.Allocator, activate: *win32.IMFActivate, adapter: ?Gpu.Adapter, gpu: *?Gpu, p: *Problem) error{Failed}!Encoder {
        const activate_attrs = &activate.IMFAttributes;
        var e: Encoder = .{ .transform = undefined, .mode = .sync, .activate = activate, .codec = undefined, .hardware = hasAttr(activate_attrs, &win32.MFT_ENUM_HARDWARE_VENDOR_ID_Attribute) };
        e.name_len = (try attrString(activate_attrs, &win32.MFT_FRIENDLY_NAME_Attribute, &e.name_buf, p, "Reading the encoder's name")).len;
        e.adapter = adapter;
        try check(p, activate.ActivateObject(win32.IID_IMFTransform, @ptrCast(&e.transform)), "Starting the H.264 encoder");
        errdefer _ = e.transform.IUnknown.Release();
        errdefer _ = activate.ShutdownObject();
        // Ours too: the caller releases its own reference.
        _ = activate.IUnknown.AddRef();
        errdefer _ = activate.IUnknown.Release();
        try check(p, e.transform.IUnknown.QueryInterface(win32.IID_ICodecAPI, @ptrCast(&e.codec)), "Configuring the encoder");
        errdefer _ = e.codec.IUnknown.Release();

        var attrs: ?*win32.IMFAttributes = null;
        try check(p, e.transform.GetAttributes(&attrs), "Reading the encoder's attributes");
        defer _ = attrs.?.IUnknown.Release();
        var is_async: u32 = 0;
        _ = attrs.?.GetUINT32(&win32.MF_TRANSFORM_ASYNC, &is_async);
        if (is_async != 0) {
            try check(p, attrs.?.SetUINT32(&win32.MF_TRANSFORM_ASYNC_UNLOCK, 1), "Unlocking the encoder");
            var events: *win32.IMFMediaEventGenerator = undefined;
            try check(p, e.transform.IUnknown.QueryInterface(win32.IID_IMFMediaEventGenerator, @ptrCast(&events)), "Getting the encoder's events");
            errdefer _ = events.IUnknown.Release();
            e.mode = .{ .async = .{
                .events = events,
                .work_queue = try setWorkQueue(e.transform, p),
                .request = .create(gpa, events),
                .timer = .init(),
            } };
        }
        errdefer switch (e.mode) {
            .sync => {},
            .async => |a| {
                a.request.release();
                a.timer.deinit();
                if (a.work_queue) |q| unlockWorkQueue(q);
                _ = a.events.IUnknown.Release();
            },
        };
        var d3d11_aware: u32 = 0;
        _ = attrs.?.GetUINT32(&win32.MF_SA_D3D11_AWARE, &d3d11_aware);
        if (d3d11_aware != 0) {
            gpu.* = try .init(adapter, p);
            errdefer {
                gpu.*.?.deinit();
                gpu.* = null;
            }
            try check(p, e.transform.ProcessMessage(win32.MFT_MESSAGE_SET_D3D_MANAGER, @intFromPtr(gpu.*.?.manager)), "Giving the encoder the GPU");
        }
        return e;
    }

    /// Has the encoder run its callbacks on a queue of its own, one at a time; null if it
    /// doesn't take one.
    fn setWorkQueue(transform: *win32.IMFTransform, p: *Problem) error{Failed}!?u32 {
        const setting = "Giving the encoder a work queue";
        var client: *win32.IMFRealTimeClientEx = undefined;
        const hr = transform.IUnknown.QueryInterface(win32.IID_IMFRealTimeClientEx, @ptrCast(&client));
        if (hr == win32.E_NOINTERFACE) return null;
        try check(p, hr, setting);
        defer _ = client.IUnknown.Release();
        var queue: u32 = undefined;
        try check(p, win32.MFAllocateSerialWorkQueue(win32.MFASYNC_CALLBACK_QUEUE_MULTITHREADED, &queue), setting);
        errdefer unlockWorkQueue(queue);
        const set_hr = client.SetWorkQueueEx(queue, 0);
        if (set_hr == win32.E_NOTIMPL) {
            unlockWorkQueue(queue);
            return null;
        }
        try check(p, set_hr, setting);
        return queue;
    }

    /// Sets the encoder up for frames of `format`, and starts it.
    pub fn start(e: *Encoder, format: VideoFormat, p: *Problem) error{Failed}!void {
        e.frame_duration = @intCast(@as(u64, 10_000_000) * format.fps_den / format.fps_num);
        // Settings before the types: some encoders fix them once the types are set.
        try e.configure(format, p);

        const output = try format.h264Type(p);
        defer _ = output.IUnknown.Release();
        try check(p, e.transform.SetOutputType(0, output, 0), "Setting the encoder's output");
        const input = try format.mediaType(p);
        defer _ = input.IUnknown.Release();
        try check(p, e.transform.SetInputType(0, input, 0), "Setting the encoder's input");

        try e.readOutputInfo(p);
        try check(p, e.transform.ProcessMessage(win32.MFT_MESSAGE_NOTIFY_BEGIN_STREAMING, 0), "Starting the encoder");
        try check(p, e.transform.ProcessMessage(win32.MFT_MESSAGE_NOTIFY_START_OF_STREAM, 0), "Starting the encoder");
    }

    pub fn name(e: *const Encoder) []const u8 {
        return e.name_buf[0..e.name_len];
    }

    /// Whether the encoder gives its own output samples, and if not, one of the size it
    /// wants: after the types are set, and again when it changes its output type.
    fn readOutputInfo(e: *Encoder, p: *Problem) error{Failed}!void {
        var info: win32.MFT_OUTPUT_STREAM_INFO = undefined;
        try check(p, e.transform.GetOutputStreamInfo(0, &info), "Reading the encoder's output");
        if (info.dwFlags & @as(u32, @bitCast(@backingInt(win32.MFT_OUTPUT_STREAM_PROVIDES_SAMPLES))) != 0) {
            e.releaseOwnOutput();
            return;
        }
        if (info.cbSize == 0) {
            p.* = .{ .encoder_misbehaved = "it gave no size for its output" };
            return error.Failed;
        }
        if (e.own_output) |o| if (info.cbSize <= o.size) return;
        var sample: ?*win32.IMFSample = null;
        try check(p, win32.MFCreateSample(&sample), "Creating a sample");
        errdefer _ = sample.?.IUnknown.Release();
        var buffer: ?*win32.IMFMediaBuffer = null;
        try check(p, win32.MFCreateMemoryBuffer(info.cbSize, &buffer), "Creating a buffer");
        defer _ = buffer.?.IUnknown.Release();
        try check(p, sample.?.AddBuffer(buffer), "Creating a sample");
        e.releaseOwnOutput();
        e.own_output = .{ .sample = sample.?, .size = info.cbSize };
    }

    fn releaseOwnOutput(e: *Encoder) void {
        if (e.own_output) |o| _ = o.sample.IUnknown.Release();
        e.own_output = null;
    }

    /// Rate and keyframes. Otherwise the encoder's own defaults, for the best video for the
    /// bits: not its low latency mode (nothing here needs frames sooner), and B-frames if it
    /// makes them (frames come out in any order, each with its decode time, see Encoded). A
    /// keyframe every two seconds: where the files can be cut and recovered from.
    fn configure(e: *Encoder, format: VideoFormat, p: *Problem) error{Failed}!void {
        const codec = e.codec;
        try setCodecValue(codec, win32.CLSID_CODECAPI_AVEncMPVGOPSize, .u32, format.keyframeInterval(), p, "Setting the encoder's keyframe interval");
        try setCodecValue(codec, win32.CLSID_CODECAPI_AVEncCommonRateControlMode, .u32, @intCast(@intFromEnum(win32.eAVEncCommonRateControlMode.PeakConstrainedVBR)), p, "Setting the encoder's rate control");
        try setCodecValue(codec, win32.CLSID_CODECAPI_AVEncCommonMeanBitRate, .u32, format.bitrate(), p, "Setting the encoder's bitrate");
        // The peak for peak-constrained rate control: twice the mean, for a keyframe or a
        // burst of motion.
        try setCodecValue(codec, win32.CLSID_CODECAPI_AVEncCommonMaxBitRate, .u32, @intCast(@min(std.math.maxInt(u32), @as(u64, format.bitrate()) * 2)), p, "Setting the encoder's peak bitrate");
        // Asked for when a recording starts (forceKeyframe): checked now, so an encoder that
        // can't fails when the webcam is added, not when recording starts.
        try check(p, codec.IsSupported(win32.CLSID_CODECAPI_AVEncVideoForceKeyFrame), "Checking the encoder makes keyframes on request");
    }

    /// The next frame encoded is a keyframe.
    pub fn forceKeyframe(e: *Encoder, p: *Problem) error{Failed}!void {
        try setCodecValue(e.codec, win32.CLSID_CODECAPI_AVEncVideoForceKeyFrame, .u32, 1, p, "Asking the encoder for a keyframe");
    }

    /// For bb: what it encodes, and how. `on_gpu`: the frames come as textures.
    pub fn liveStatus(e: *const Encoder, format: VideoFormat, on_gpu: bool) bb.SourceStatus.VideoLive {
        var live: bb.SourceStatus.VideoLive = .{
            .format = .{ .width = format.width, .height = format.height, .fps_num = format.fps_num, .fps_den = format.fps_den },
            .bitrate = format.bitrate(),
            .path = if (on_gpu) .gpu else if (e.hardware) .hardware else .software,
        };
        const encoder_name = bb.truncateUtf8(e.name(), live.encoder_buf.len);
        @memcpy(live.encoder_buf[0..encoder_name.len], encoder_name);
        live.encoder_len = @intCast(encoder_name.len);
        if (e.hardware) {
            var buf: [max_adapter_name]u8 = undefined;
            const gpu_name = bb.truncateUtf8(adapterName(e.adapter, &buf), live.gpu_buf.len);
            @memcpy(live.gpu_buf[0..gpu_name.len], gpu_name);
            live.gpu_len = @intCast(gpu_name.len);
        }
        return live;
    }

    pub fn isDraining(e: *const Encoder) bool {
        return switch (e.mode) {
            .sync => false,
            .async => |a| a.draining_since != null,
        };
    }

    /// Everything the encoder holds, out to `sink`; then it takes frames again. An async
    /// encoder is waited for at most drain_wait_ms: if it's slower, it stays draining (see
    /// isDraining), refusing frames (encode returns false: gaps) until it's done
    /// (pumpEvents), or fails if that takes over drain_stuck_ms. Asked again while it's still
    /// draining, it's waited for again (the frames it holds are still to come).
    pub fn drain(e: *Encoder, sink: anytype, p: *Problem) error{Failed}!void {
        switch (e.mode) {
            .sync => {
                try check(p, e.transform.ProcessMessage(win32.MFT_MESSAGE_COMMAND_DRAIN, 0), "Draining the encoder");
                while (try e.takeOutput(sink, p) != .none) {}
            },
            .async => |*a| {
                const since = record.qpc100ns();
                if (a.draining_since == null) {
                    try check(p, e.transform.ProcessMessage(win32.MFT_MESSAGE_COMMAND_DRAIN, 0), "Draining the encoder");
                    a.draining_since = since;
                }
                const deadline = since + drain_wait_ms * 10_000;
                while (true) {
                    try e.pumpEvents(sink, p);
                    if (a.draining_since == null or record.qpc100ns() >= deadline) break;
                    try a.waitForEvent(deadline, p);
                }
            },
        }
    }

    const drain_wait_ms = 300;
    /// An async encoder still draining this long after it was asked has stopped answering.
    const drain_stuck_ms = 2000;

    pub fn destroy(e: *Encoder) void {
        _ = e.transform.ProcessMessage(win32.MFT_MESSAGE_NOTIFY_END_STREAMING, 0);
        // Async encoders hold a reference to themselves until shut down: their activate does
        // it, whether or not the encoder itself has IMFShutdown.
        _ = e.activate.ShutdownObject();
        switch (e.mode) {
            .sync => {},
            .async => |a| if (a.work_queue) |q| {
                waitForWork(q);
                unlockWorkQueue(q);
            },
        }
        _ = e.codec.IUnknown.Release();
        e.releaseOwnOutput();
        switch (e.mode) {
            .sync => {},
            .async => |a| {
                a.request.release();
                a.timer.deinit();
                _ = a.events.IUnknown.Release();
            },
        }
        _ = e.transform.IUnknown.Release();
        _ = e.activate.IUnknown.Release();
        e.* = undefined;
    }

    /// Encodes a frame, calling `sink.encoded(Encoded)` for each frame that comes out (now or
    /// for earlier frames). An async encoder takes a frame once it asks for one, usually a
    /// couple of milliseconds after the last: it's waited for at most `wait` (100ns units).
    /// Returns false if it didn't ask by then, or is draining: the frame is dropped, the caller
    /// counts it.
    pub fn encode(e: *Encoder, frame: Frame, wait: u64, sink: anytype, p: *Problem) error{Failed}!bool {
        switch (e.mode) {
            .sync => {},
            .async => |*a| {
                const deadline = record.qpc100ns() + wait;
                while (true) {
                    try e.pumpEvents(sink, p);
                    if (a.draining_since) |since| {
                        if (record.qpc100ns() - since >= drain_stuck_ms * 10_000) {
                            p.* = .{ .drain_stuck = drain_stuck_ms };
                            return error.Failed;
                        }
                        return false;
                    }
                    if (a.need_input > 0) break;
                    if (record.qpc100ns() >= deadline) return false;
                    try a.waitForEvent(deadline, p);
                }
                a.need_input -= 1;
            },
        }
        try check(p, frame.sample.SetSampleTime(frame.time), "Timing a frame");
        // Encoders may want a duration (the software one does after a drain): the camera's
        // frames have one, otherwise the nominal one.
        var duration: i64 = 0;
        if (frame.sample.GetSampleDuration(&duration).failed or duration <= 0)
            try check(p, frame.sample.SetSampleDuration(e.frame_duration), "Timing a frame");
        try check(p, e.transform.ProcessInput(0, frame.sample, 0), "Encoding a frame");
        if (e.shift == null and e.first_input == null) e.first_input = frame.time;
        switch (e.mode) {
            .sync => while (try e.takeOutput(sink, p) != .none) {},
            .async => try e.pumpEvents(sink, p),
        }
        return true;
    }

    /// Handles an async encoder's events so far, without waiting.
    fn pumpEvents(e: *Encoder, sink: anytype, p: *Problem) error{Failed}!void {
        const a = &e.mode.async;
        while (true) {
            const event = try a.nextEvent(p) orelse return;
            defer _ = event.IUnknown.Release();
            var status: win32.HRESULT = undefined;
            try check(p, event.GetStatus(&status), "Reading the encoder's events");
            try check(p, status, "Encoding");
            var kind: u32 = 0;
            try check(p, event.GetType(&kind), "Reading the encoder's events");
            switch (kind) {
                @backingInt(win32.METransformNeedInput) => a.need_input += 1,
                @backingInt(win32.METransformHaveOutput) => {
                    // One output per event. A stream change answers it too: the encoder sends
                    // another when the frame is ready in the new type.
                    if (try e.takeOutput(sink, p) == .none) {
                        p.* = .{ .encoder_misbehaved = "it said it had output, then had none" };
                        return error.Failed;
                    }
                },
                @backingInt(win32.METransformDrainComplete) => {
                    a.draining_since = null;
                    // Input it asked for before (or while draining) isn't wanted any more: it
                    // asks again after, and input without asking is refused
                    // (MF_E_NOTACCEPTING).
                    a.need_input = 0;
                    // Drained, an async encoder waits for a new stream before it asks for input
                    // again (the Qualcomm one does; found by the encoder test).
                    try check(p, e.transform.ProcessMessage(win32.MFT_MESSAGE_NOTIFY_START_OF_STREAM, 0), "Restarting the encoder after draining");
                },
                else => {},
            }
        }
    }

    /// The SPS and PPS its output type has (MF_MT_MPEG_SEQUENCE_HEADER), or none: then a
    /// keyframe without them fails at the muxer (BadStream), saying the video can't be stored.
    fn sequenceHeader(e: *Encoder, p: *Problem) error{Failed}![]const u8 {
        var t: ?*win32.IMFMediaType = null;
        try check(p, e.transform.GetOutputCurrentType(0, &t), "Reading the encoder's output type");
        defer _ = t.?.IUnknown.Release();
        var size: u32 = 0;
        {
            const hr = t.?.IMFAttributes.GetBlobSize(&win32.MF_MT_MPEG_SEQUENCE_HEADER, &size);
            if (hr == win32.MF_E_ATTRIBUTENOTFOUND) return &.{};
            try check(p, hr, "Reading the encoder's sequence header");
        }
        if (size > e.sequence_header_buf.len) {
            p.* = .{ .encoder_misbehaved = "its sequence header (SPS and PPS) is longer than the recording takes" };
            return error.Failed;
        }
        // (zigwin32 declares the buffer [*:0]u8; a blob has no terminator.)
        try check(p, t.?.IMFAttributes.GetBlob(&win32.MF_MT_MPEG_SEQUENCE_HEADER, @ptrCast(&e.sequence_header_buf), e.sequence_header_buf.len, &size), "Reading the encoder's sequence header");
        return e.sequence_header_buf[0..size];
    }

    const Output = enum {
        /// A frame went to the sink.
        taken,
        /// None ready.
        none,
        /// The encoder changed its output type: the frame comes next time.
        changed,
    };

    /// Takes one encoded frame to `sink`, if there is one.
    fn takeOutput(e: *Encoder, sink: anytype, p: *Problem) error{Failed}!Output {
        const own: ?*win32.IMFSample = if (e.own_output) |o| o.sample else null;
        var out = [1]win32.MFT_OUTPUT_DATA_BUFFER{.{ .dwStreamID = 0, .pSample = own, .dwStatus = 0, .pEvents = null }};
        if (own) |s| {
            var buffer: ?*win32.IMFMediaBuffer = null;
            try check(p, s.GetBufferByIndex(0, &buffer), "Reading an encoded frame");
            defer _ = buffer.?.IUnknown.Release();
            try check(p, buffer.?.SetCurrentLength(0), "Reading an encoded frame");
        }
        var status: u32 = 0;
        const hr = e.transform.ProcessOutput(0, 1, &out, &status);
        if (out[0].pEvents) |ev| _ = ev.IUnknown.Release();
        switch (hr) {
            win32.MF_E_TRANSFORM_NEED_MORE_INPUT => return .none,
            win32.MF_E_TRANSFORM_STREAM_CHANGE => {
                // The encoder changed its output type (some do once, at the start): take the
                // new one as it is. A sync encoder is asked again (by the caller's loop); an
                // async one sends another METransformHaveOutput.
                var t: ?*win32.IMFMediaType = null;
                try check(p, e.transform.GetOutputAvailableType(0, 0, &t), "Renegotiating the encoder's output");
                defer _ = t.?.IUnknown.Release();
                try check(p, e.transform.SetOutputType(0, t, 0), "Renegotiating the encoder's output");
                try e.readOutputInfo(p);
                return .changed;
            },
            else => try check(p, hr, "Taking an encoded frame"),
        }
        const sample = out[0].pSample orelse {
            p.* = .{ .encoder_misbehaved = "it gave no sample for its output" };
            return error.Failed;
        };
        // Its own, given to us: ours to release.
        defer if (own == null) {
            _ = sample.IUnknown.Release();
        };
        var time: i64 = 0;
        try check(p, sample.GetSampleTime(&time), "Timing an encoded frame");
        var clean: u32 = 0;
        _ = sample.IMFAttributes.GetUINT32(&win32.MFSampleExtension_CleanPoint, &clean);
        // Encoders that reorder frames say when each is decoded (Windows' software one does,
        // and NVIDIA's even though it doesn't reorder). One that says nothing decodes frames
        // when they're shown.
        var decode_time: u64 = undefined;
        {
            const got = sample.IMFAttributes.GetUINT64(&win32.MFSampleExtension_DecodeTimestamp, &decode_time);
            if (got == win32.MF_E_ATTRIBUTENOTFOUND) {
                decode_time = @bitCast(time);
            } else try check(p, got, "Reading an encoded frame's decode time");
        }
        const shift = e.shift orelse blk: {
            const first = e.first_input orelse {
                p.* = .{ .encoder_misbehaved = "it gave a frame before taking one" };
                return error.Failed;
            };
            e.shift = time - first;
            break :blk e.shift.?;
        };
        time -= shift;
        decode_time = @bitCast(@as(i64, @bitCast(decode_time)) - shift);
        var buffer: ?*win32.IMFMediaBuffer = null;
        try check(p, sample.ConvertToContiguousBuffer(&buffer), "Reading an encoded frame");
        defer _ = buffer.?.IUnknown.Release();
        var data: ?*u8 = null;
        var len: u32 = 0;
        try check(p, buffer.?.Lock(&data, null, &len), "Reading an encoded frame");
        defer _ = buffer.?.Unlock();
        const bytes = @as([*]const u8, @ptrCast(data.?))[0..len];
        const parameter_sets = if (clean != 0 and !hasSps(bytes)) try e.sequenceHeader(p) else &.{};
        try sink.encoded(.{ .bytes = bytes, .time = time, .decode_time = @bitCast(decode_time), .keyframe = clean != 0, .parameter_sets = parameter_sets }, p);
        return .taken;
    }
};

/// A D3D11 device and its Media Foundation manager, shared by a webcam's reader and encoder so
/// frames go from one to the other as textures, never copied through system memory.
pub const Gpu = struct {
    device: *win32.ID3D11Device,
    manager: *win32.IMFDXGIDeviceManager,

    /// Which adapter: the encoder's, by its LUID or else its vendor's first.
    pub const Adapter = union(enum) { luid: win32.LUID, vendor: u32 };

    pub const Id = struct { luid: win32.LUID, vendor: u32 };

    /// On `want` (the encoder's adapter), or the default one.
    fn init(want_adapter: ?Adapter, p: *Problem) error{Failed}!Gpu {
        var adapter: ?*win32.IDXGIAdapter1 = null;
        defer if (adapter) |a| {
            _ = a.IUnknown.Release();
        };
        if (want_adapter) |want| {
            var factory: *win32.IDXGIFactory1 = undefined;
            try check(p, win32.CreateDXGIFactory1(win32.IID_IDXGIFactory1, @ptrCast(&factory)), "Listing the GPUs");
            defer _ = factory.IUnknown.Release();
            var i: u32 = 0;
            while (true) : (i += 1) {
                var a: *win32.IDXGIAdapter1 = undefined;
                const hr = factory.EnumAdapters1(i, &a);
                if (hr == win32.DXGI_ERROR_NOT_FOUND) {
                    p.* = .{ .call = .{ .what = "Finding the encoder's GPU", .hr = hr } };
                    return error.Failed;
                }
                try check(p, hr, "Listing the GPUs");
                var desc: win32.DXGI_ADAPTER_DESC = undefined;
                const desc_hr = a.IDXGIAdapter.GetDesc(&desc);
                const match = !desc_hr.failed and switch (want) {
                    .luid => |l| sameLuid(desc.AdapterLuid, l),
                    .vendor => |v| desc.VendorId == v,
                };
                if (match) {
                    adapter = a;
                    break;
                }
                _ = a.IUnknown.Release();
                try check(p, desc_hr, "Listing the GPUs");
            }
        }
        var device: *win32.ID3D11Device = undefined;
        try check(p, win32.D3D11CreateDevice(
            if (adapter) |a| &a.IDXGIAdapter else null,
            // With an adapter given, the driver type must be UNKNOWN.
            if (adapter != null) .UNKNOWN else .HARDWARE,
            null,
            win32.D3D11_CREATE_DEVICE_VIDEO_SUPPORT,
            null,
            0,
            win32.D3D11_SDK_VERSION,
            &device,
            null,
            null,
        ), "Opening the GPU");
        errdefer _ = device.IUnknown.Release();
        // Media Foundation uses the device from its own threads.
        var mt: *win32.ID3D10Multithread = undefined;
        try check(p, device.IUnknown.QueryInterface(win32.IID_ID3D10Multithread, @ptrCast(&mt)), "Opening the GPU");
        _ = mt.SetMultithreadProtected(1);
        _ = mt.IUnknown.Release();
        var token: u32 = 0;
        var manager: ?*win32.IMFDXGIDeviceManager = null;
        try check(p, win32.MFCreateDXGIDeviceManager(&token, &manager), "Sharing the GPU");
        errdefer _ = manager.?.IUnknown.Release();
        try check(p, manager.?.ResetDevice(&device.IUnknown, token), "Sharing the GPU");
        return .{ .device = device, .manager = manager.? };
    }

    pub fn deinit(g: *Gpu) void {
        _ = g.manager.IUnknown.Release();
        _ = g.device.IUnknown.Release();
        g.* = undefined;
    }
};

/// A video source being captured and encoded, for a bb source: on its own thread, from the
/// source to the encoder (frames staying on the GPU when the encoder takes them), and the
/// encoded frames to a recorder while recording. Posts wasapi.status_msg like an audio capture.
pub const Capture = struct {
    /// Which bb source this is for.
    id: u32,
    source: Source,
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
    /// (requestDrain); the capture thread drains it and sets drained_event.
    drain_requested: std.atomic.Value(bool) = .init(false),
    /// Set when the window has done something the capture thread acts on: attached a recorder,
    /// or requested a drain.
    wake_event: win32.HANDLE,
    drained_event: win32.HANDLE,
    /// Frames encoded and dropped so far (to the recorder or not), for the window (see
    /// bb.setSourceVideoCounts) and to see frames flowing.
    counts: bb.VideoCounts = .{},
    /// What its recordings' files show while there's no video from it (see makeNoVideo):
    /// made by the capture thread before it goes live, read by the window's thread after.
    novideo: []u8 = &.{},

    pub const Source = union(enum) {
        /// Its symbolic link, from webcam.Device.details. Owned by the capture.
        webcam: [:0]const u16,
        /// Its id, from screen.Monitor. Owned by the capture.
        screen: [:0]const u16,
    };

    pub const State = union(enum) {
        starting,
        /// What it captures and how it's encoded.
        live: bb.SourceStatus.VideoLive,
        failed: struct {
            message: bb.Message,
            /// See Problem.unavailable.
            unavailable: bool,
            screen_resized: bool,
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

    /// An encoder that takes frames and gives none back for this long has stopped. Encoders
    /// hold frames to look ahead (Windows' software one 18 frames: 3.6 seconds at 5 fps).
    const encoder_stall_ms = 10_000;

    /// Allocates a capture and starts its thread. Stop it with `destroy`.
    pub fn create(gpa: std.mem.Allocator, id: u32, source: Source, hwnd: win32.HWND) *Capture {
        const c = gpa.create(Capture) catch @panic("out of memory");
        c.* = .{
            .id = id,
            .source = source,
            .hwnd = hwnd,
            .thread = undefined,
            .gpa = gpa,
            .stop_event = createEvent(true),
            .exited_event = createEvent(true),
            .wake_event = createEvent(false),
            .drained_event = createEvent(true),
        };
        c.thread = std.Thread.spawn(.{}, run, .{c}) catch |e| std.debug.panic("spawning the video capture thread failed: {t}", .{e});
        return c;
    }

    /// Asks the thread to stop, without waiting: see hasExited, then destroy.
    pub fn requestStop(c: *Capture) void {
        if (0 == win32.SetEvent(c.stop_event)) win32.panicWin32("SetEvent(video stop)", win32.GetLastError());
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
    /// encoder (bounded, see Encoder.drain) and Media Foundation; closing a camera is
    /// what takes longest (a few hundred milliseconds on the dev machine's).
    pub fn destroy(c: *Capture, gpa: std.mem.Allocator) void {
        c.requestStop();
        c.thread.join();
        win32.closeHandle(c.stop_event);
        win32.closeHandle(c.exited_event);
        win32.closeHandle(c.wake_event);
        win32.closeHandle(c.drained_event);
        gpa.free(c.novideo);
        switch (c.source) {
            inline else => |id| gpa.free(id),
        }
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

    /// Whether it failed only because its screen changed its resolution.
    pub fn screenResized(c: *Capture) bool {
        c.state_lock.lock();
        defer c.state_lock.unlock();
        return c.state == .failed and c.state.failed.screen_resized;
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
        if (0 == win32.SetEvent(c.wake_event)) win32.panicWin32("SetEvent(video wake)", win32.GetLastError());
    }

    /// The window's thread's look at the recorder (it sets and takes it).
    pub fn recorderSource(c: *Capture) ?*record.AudioPoolSource {
        c.recorder_lock.lock();
        defer c.recorder_lock.unlock();
        return if (c.recorder) |a| a.source else null;
    }

    /// From the window's thread, before detachRecorder: asks the capture thread to drain the
    /// encoder into the recorder, so the frames it still holds (up to its lookahead) reach the
    /// file. waitDrained waits for that. Stopping several captures, ask them all first,
    /// then wait for each: they drain at once.
    pub fn requestDrain(c: *Capture) void {
        if (c.recorderSource() == null or !c.isLive()) return;
        if (0 == win32.ResetEvent(c.drained_event)) win32.panicWin32("ResetEvent(video drained)", win32.GetLastError());
        c.drain_requested.store(true, .release);
        if (0 == win32.SetEvent(c.wake_event)) win32.panicWin32("SetEvent(video wake)", win32.GetLastError());
    }

    /// Waits for a drain requestDrain asked for: until it's done, the thread exits (it
    /// failed), or `deadline` (QPC, 100ns units; one deadline for all the captures stopping,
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
            else => win32.panicWin32("WaitForMultipleObjects(video drained)", win32.GetLastError()),
        }
    }

    /// The deadline for captures asked to drain now (waitDrained).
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

    pub fn setState(c: *Capture, state: State) void {
        {
            c.state_lock.lock();
            defer c.state_lock.unlock();
            c.state = state;
        }
        if (0 == win32.PostMessageW(c.hwnd, wasapi.status_msg, c.id, 0)) win32.panicWin32("PostMessage(capture status)", win32.GetLastError());
    }

    fn fail(c: *Capture, p: Problem) void {
        c.setState(.{ .failed = .{ .message = .init("{f}", .{p}), .unavailable = p.unavailable(), .screen_resized = p == .screen_resized } });
    }
};

/// Whether an event is set, without waiting. An auto-reset one is reset by it.
fn signaled(event: win32.HANDLE) bool {
    return switch (@backingInt(win32.WaitForSingleObject(event, 0))) {
        @backingInt(win32.WAIT_OBJECT_0) => true,
        @backingInt(win32.WAIT_TIMEOUT) => false,
        else => win32.panicWin32("WaitForSingleObject(video event)", win32.GetLastError()),
    };
}

/// Asks an async encoder for its next event, to be woken by it. One at a time. Counted, and so
/// on the heap: a request can't be cancelled, so the encoder may let go of it after we do.
const EventRequest = struct {
    iface: win32.IMFAsyncCallback = .{ .vtable = &vtable },
    refs: std.atomic.Value(u32) = .init(1),
    gpa: std.mem.Allocator,
    events: *win32.IMFMediaEventGenerator,
    /// Asked for, and not taken yet. Only for whoever asks.
    pending: bool = false,
    /// Set (manual-reset) once `hr` and `event` are.
    ready: win32.HANDLE,
    hr: win32.HRESULT = undefined,
    event: ?*win32.IMFMediaEvent = null,

    const vtable: win32.IMFAsyncCallback.VTable = .{
        .base = .{ .QueryInterface = queryAsyncCallback, .AddRef = addRef, .Release = releaseCom },
        .GetParameters = getParameters,
        .Invoke = invoke,
    };

    fn create(gpa: std.mem.Allocator, events: *win32.IMFMediaEventGenerator) *EventRequest {
        const r = gpa.create(EventRequest) catch @panic("out of memory");
        _ = events.IUnknown.AddRef();
        r.* = .{ .gpa = gpa, .events = events, .ready = createEvent(true) };
        return r;
    }

    fn release(r: *EventRequest) void {
        if (r.refs.fetchSub(1, .acq_rel) != 1) return;
        if (r.event) |event| _ = event.IUnknown.Release();
        _ = r.events.IUnknown.Release();
        win32.closeHandle(r.ready);
        r.gpa.destroy(r);
    }

    fn of(self: anytype) *EventRequest {
        return @constCast(@as(*const EventRequest, @alignCast(@fieldParentPtr("iface", @as(*const win32.IMFAsyncCallback, @ptrCast(self))))));
    }

    fn addRef(self: *const win32.IUnknown) callconv(.winapi) u32 {
        return of(self).refs.fetchAdd(1, .monotonic) + 1;
    }

    fn releaseCom(self: *const win32.IUnknown) callconv(.winapi) u32 {
        const r = of(self);
        const left = r.refs.load(.monotonic) - 1;
        r.release();
        return left;
    }

    fn getParameters(_: *const win32.IMFAsyncCallback, flags: ?*u32, queue: ?*u32) callconv(.winapi) win32.HRESULT {
        flags.?.* = 0;
        // Not the default, where others' callbacks could hold this one up.
        queue.?.* = win32.MFASYNC_CALLBACK_QUEUE_MULTITHREADED;
        return win32.S_OK;
    }

    fn invoke(self: *const win32.IMFAsyncCallback, result: ?*win32.IMFAsyncResult) callconv(.winapi) win32.HRESULT {
        const r = of(self);
        r.hr = r.events.EndGetEvent(result, &r.event);
        if (0 == win32.SetEvent(r.ready)) win32.panicWin32("SetEvent(encoder event)", win32.GetLastError());
        return win32.S_OK;
    }
};

fn queryAsyncCallback(self: *const win32.IUnknown, riid: *const win32.Guid, out: **anyopaque) callconv(.winapi) win32.HRESULT {
    if (std.mem.eql(u8, &riid.Bytes, &win32.IID_IUnknown.Bytes) or std.mem.eql(u8, &riid.Bytes, &win32.IID_IMFAsyncCallback.Bytes)) {
        _ = self.AddRef();
        out.* = @ptrCast(@constCast(self));
        return win32.S_OK;
    }
    // COM's rule: no interface, null.
    @as(*?*anyopaque, @ptrCast(out)).* = null;
    return win32.E_NOINTERFACE;
}

/// Waits until everything already in a serial work queue has run.
fn waitForWork(queue: u32) void {
    var last: LastWork = .{ .released = createEvent(true) };
    defer win32.closeHandle(last.released);
    const hr = win32.MFPutWorkItem2(queue, 0, &last.iface, null);
    if (hr.failed) win32.panicHresult("MFPutWorkItem2", hr);
    _ = LastWork.release(&last.iface.IUnknown);
    const result = win32.WaitForSingleObject(last.released, win32.INFINITE);
    if (result != win32.WAIT_OBJECT_0) std.debug.panic("waiting for a work queue: {d}, error {d}", .{ @backingInt(result), @backingInt(win32.GetLastError()) });
}

/// A work item that does nothing. The queue releases it once it has run.
const LastWork = struct {
    iface: win32.IMFAsyncCallback = .{ .vtable = &vtable },
    refs: std.atomic.Value(u32) = .init(1),
    released: win32.HANDLE,

    const vtable: win32.IMFAsyncCallback.VTable = .{
        .base = .{ .QueryInterface = queryAsyncCallback, .AddRef = addRef, .Release = release },
        .GetParameters = getParameters,
        .Invoke = invoke,
    };

    fn of(self: *const win32.IUnknown) *LastWork {
        return @constCast(@as(*const LastWork, @alignCast(@fieldParentPtr("iface", @as(*const win32.IMFAsyncCallback, @ptrCast(self))))));
    }

    fn addRef(self: *const win32.IUnknown) callconv(.winapi) u32 {
        return of(self).refs.fetchAdd(1, .monotonic) + 1;
    }

    fn release(self: *const win32.IUnknown) callconv(.winapi) u32 {
        const last = of(self);
        // Read first: without the last reference, it may be gone.
        const released = last.released;
        const left = last.refs.fetchSub(1, .acq_rel) - 1;
        if (left == 0 and win32.SetEvent(released) == 0) std.debug.panic("SetEvent: error {d}", .{@backingInt(win32.GetLastError())});
        return left;
    }

    fn getParameters(_: *const win32.IMFAsyncCallback, _: ?*u32, _: ?*u32) callconv(.winapi) win32.HRESULT {
        // Media Foundation's defaults.
        return win32.E_NOTIMPL;
    }

    fn invoke(_: *const win32.IMFAsyncCallback, _: ?*win32.IMFAsyncResult) callconv(.winapi) win32.HRESULT {
        return win32.S_OK;
    }
};

fn unlockWorkQueue(queue: u32) void {
    const hr = win32.MFUnlockWorkQueue(queue);
    if (hr.failed) win32.panicHresult("MFUnlockWorkQueue", hr);
}

/// A Win32 event, manual-reset or auto-reset, not set.
pub fn createEvent(manual_reset: bool) win32.HANDLE {
    return win32.CreateEventW(null, @intFromBool(manual_reset), 0, null) orelse win32.panicWin32("CreateEvent", win32.GetLastError());
}

fn run(c: *Capture) void {
    // However the thread ends: waitDrained stops waiting.
    defer if (0 == win32.SetEvent(c.exited_event)) win32.panicWin32("SetEvent(video exited)", win32.GetLastError());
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
    var p: Problem = undefined;
    mfStartup(&p) catch |err| switch (err) {
        error.Failed => return c.fail(p),
    };
    defer mfShutdown();
    const result = switch (c.source) {
        .webcam => |link| webcam.capture(c, link, &p),
        .screen => |id| screen.capture(c, id, &p),
    };
    result catch |e| switch (e) {
        error.Failed => c.fail(p),
    };
}

/// Encoded frames to the recorder, if one is attached, each as the encoder gave it: its times
/// and bytes, in the order it gave them.
pub const RecorderSink = struct {
    c: *Capture,
    /// Frames the encoder gave since the capture started: the next one's number.
    next: u64 = 0,
    /// Frames the encoder refused (it was busy) since the capture started.
    refused: u64 = 0,
    /// When the encoder took the first frame it hasn't given anything back since, if it's
    /// holding any: see Capture.encoder_stall_ms.
    waiting_since: ?u64 = null,
    keyframes: KeyframeClock = .{},

    /// Encodes a frame, waiting at most `wait` (100ns units) for the encoder to take it. One it
    /// doesn't take is dropped, and counted in the journal. Returns whether it took it.
    pub fn encode(s: *RecorderSink, encoder: *Encoder, frame: Frame, wait: u64, p: *Problem) error{Failed}!bool {
        const now = record.qpc100ns();
        // A recorder's first frame (captured once its recording started) is a keyframe.
        const first = blk: {
            s.c.recorder_lock.lock();
            defer s.c.recorder_lock.unlock();
            const a = if (s.c.recorder) |*a| a else break :blk false;
            if (a.first != .waiting or frame.time < a.start) break :blk false;
            a.first = .{ .from = frame.time };
            break :blk true;
        };
        if (s.keyframes.due(frame.time) or first) try encoder.forceKeyframe(p);
        if (try encoder.encode(frame, wait, s, p)) {
            if (s.waiting_since == null) s.waiting_since = now;
            return true;
        }
        s.dropped();
        return false;
    }

    /// `waiting`: it has had no frame yet, its recording started at `waiting` (QPC, 100ns units).
    pub fn recorderState(s: *RecorderSink) union(enum) { none, waiting: u64, recording } {
        s.c.recorder_lock.lock();
        defer s.c.recorder_lock.unlock();
        const a = s.c.recorder orelse return .none;
        return if (a.first == .waiting) .{ .waiting = a.start } else .recording;
    }

    /// Counts a frame the encoder didn't get.
    pub fn dropped(s: *RecorderSink) void {
        s.refused += 1;
        _ = s.c.counts.dropped.fetchAdd(1, .monotonic);
    }

    /// Fails if the encoder has stopped giving frames back.
    pub fn checkEncoder(s: *const RecorderSink, p: *Problem) error{Failed}!void {
        const since = s.waiting_since orelse return;
        if (record.qpc100ns() -| since < Capture.encoder_stall_ms * 10_000) return;
        p.* = .{ .stalled = .{ .what = .encoder, .seconds = Capture.encoder_stall_ms / 1000 } };
        return error.Failed;
    }

    /// Everything the encoder holds, out to the recorder, if the window asked
    /// (Capture.requestDrain). Call when wake_event is set.
    pub fn drainIfAsked(s: *RecorderSink, encoder: *Encoder, p: *Problem) error{Failed}!void {
        if (!s.c.drain_requested.load(.acquire)) return;
        try encoder.drain(s, p);
        if (0 == win32.SetEvent(s.c.drained_event)) win32.panicWin32("SetEvent(video drained)", win32.GetLastError());
    }

    pub fn encoded(s: *RecorderSink, e: Encoded, p: *Problem) error{Failed}!void {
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
        // The frames' times are QPC, 100ns units: the recording's clock.
        a.source.pushVideo(e.parameter_sets, e.bytes, number, @intCast(e.time), .{ .decode_qpc = @bitCast(e.decode_time), .refused = s.refused }, e.keyframe);
    }
};

const CodecValue = enum { u32, bool };

fn setCodecValue(codec: *win32.ICodecAPI, api: *const win32.Guid, kind: CodecValue, value: u32, p: *Problem, what: []const u8) error{Failed}!void {
    var v: win32.VARIANT = std.mem.zeroes(win32.VARIANT);
    switch (kind) {
        .u32 => {
            v.Anonymous.Anonymous.vt = win32.VT_UI4;
            v.Anonymous.Anonymous.Anonymous.ulVal = value;
        },
        .bool => {
            v.Anonymous.Anonymous.vt = win32.VT_BOOL;
            v.Anonymous.Anonymous.Anonymous.boolVal = if (value != 0) -1 else 0;
        },
    }
    try check(p, codec.SetValue(api, &v), what);
}

/// An array of IMFActivate that Media Foundation allocated: released and freed together.
pub const Activates = struct {
    items: []*win32.IMFActivate,

    /// Hardware encoders first: MFT_ENUM_FLAG_SORTANDFILTER puts them ahead of software ones.
    pub fn enumH264Encoders(p: *Problem) error{Failed}!Activates {
        const output: win32.MFT_REGISTER_TYPE_INFO = .{ .guidMajorType = win32.MFMediaType_Video, .guidSubtype = win32.MFVideoFormat_H264 };
        var array: ?[*]*win32.IMFActivate = null;
        var count: u32 = 0;
        try check(p, win32.MFTEnumEx(
            win32.MFT_CATEGORY_VIDEO_ENCODER,
            .{ .SYNCMFT = 1, .ASYNCMFT = 1, .HARDWARE = 1, .LOCALMFT = 1, .SORTANDFILTER = 1 },
            null,
            &output,
            @ptrCast(&array),
            &count,
        ), "Listing the H.264 encoders");
        return .{ .items = if (array) |a| a[0..count] else &.{} };
    }

    pub fn deinit(a: *Activates) void {
        for (a.items) |activate| _ = activate.IUnknown.Release();
        win32.CoTaskMemFree(if (a.items.len == 0) null else @ptrCast(a.items.ptr));
        a.* = undefined;
    }
};

pub fn mfStartup(p: *Problem) error{Failed}!void {
    try check(p, win32.MFStartup(win32.MF_VERSION, win32.MFSTARTUP_FULL), "Starting Media Foundation");
}

pub fn mfShutdown() void {
    const hr = win32.MFShutdown();
    if (hr.failed) win32.panicHresult("MFShutdown", hr);
}

pub fn hasAttr(attrs: *win32.IMFAttributes, key: *const win32.Guid) bool {
    var len: u32 = 0;
    return !attrs.GetStringLength(key, &len).failed;
}

/// 0 if it isn't set.
fn attrU64(attrs: *win32.IMFAttributes, key: *const win32.Guid, p: *Problem, what: []const u8) error{Failed}!u64 {
    var value: u64 = 0;
    const hr = attrs.GetUINT64(key, &value);
    if (hr == win32.MF_E_ATTRIBUTENOTFOUND) return 0;
    try check(p, hr, what);
    return value;
}

/// A string attribute as UTF-8 in `buf`, cut to fit, or "unknown" if it isn't set.
pub fn attrString(attrs: *win32.IMFAttributes, key: *const win32.Guid, buf: []u8, p: *Problem, what: []const u8) error{Failed}![]const u8 {
    var wide: ?[*:0]u16 = null;
    var len: u32 = 0;
    const hr = attrs.GetAllocatedString(key, &wide, &len);
    if (hr == win32.MF_E_ATTRIBUTENOTFOUND) return std.fmt.bufPrint(buf, "unknown", .{}) catch unreachable;
    try check(p, hr, what);
    defer win32.CoTaskMemFree(wide);
    var out: usize = 0;
    var it = std.unicode.Wtf16LeIterator.init(wide.?[0..len]);
    while (it.nextCodepoint()) |cp| {
        var enc: [4]u8 = undefined;
        const n = std.unicode.wtf8Encode(cp, &enc) catch unreachable;
        if (out + n > buf.len) break;
        @memcpy(buf[out..][0..n], enc[0..n]);
        out += n;
    }
    return buf[0..out];
}

/// What an encoder took and gave back, for the encoder test.
const TestEncoderSink = struct {
    /// The times of the frames it took.
    taken: [64]i64 = undefined,
    taken_count: usize = 0,
    /// What it gave, in the order it gave them.
    shown: [64]i64 = undefined,
    decoded: [64]i64 = undefined,
    keyframes: [64]bool = undefined,
    count: usize = 0,

    pub fn encoded(s: *TestEncoderSink, e: Encoded, p: *Problem) error{Failed}!void {
        _ = p;
        if (e.bytes.len == 0) return error.Failed;
        s.shown[s.count] = e.time;
        s.decoded[s.count] = e.decode_time;
        s.keyframes[s.count] = e.keyframe;
        s.count += 1;
    }
};

/// An NV12 frame of `f`'s size in system memory, a pattern that moves with `n`, at `time`.
fn testNv12Frame(f: VideoFormat, n: u64, time: i64) !*win32.IMFSample {
    const len = f.width * f.height * 3 / 2;
    var buffer: ?*win32.IMFMediaBuffer = null;
    if (win32.MFCreateMemoryBuffer(len, &buffer).failed) return error.TestUnexpectedResult;
    defer _ = buffer.?.IUnknown.Release();
    var data: ?*u8 = null;
    if (buffer.?.Lock(&data, null, null).failed) return error.TestUnexpectedResult;
    const bytes = @as([*]u8, @ptrCast(data.?))[0..len];
    for (bytes, 0..) |*b, i| b.* = @truncate(i / 7 + n * 5);
    _ = buffer.?.Unlock();
    _ = buffer.?.SetCurrentLength(len);
    var sample: ?*win32.IMFSample = null;
    if (win32.MFCreateSample(&sample).failed) return error.TestUnexpectedResult;
    errdefer _ = sample.?.IUnknown.Release();
    if (sample.?.AddBuffer(buffer).failed) return error.TestUnexpectedResult;
    _ = sample.?.SetSampleTime(time);
    return sample.?;
}

/// Feeds `count` frames from number `first` (one every 1/30 s), forcing a keyframe at
/// `keyframe_at`; returns how many the encoder took.
fn testEncodeFrames(e: *Encoder, sink: *TestEncoderSink, f: VideoFormat, first: u64, count: u64, keyframe_at: ?u64, p: *Problem) !u64 {
    var taken: u64 = 0;
    for (first..first + count) |n| {
        const time: i64 = @intCast(1_000_000 + n * 333_333);
        const sample = try testNv12Frame(f, n, time);
        defer _ = sample.IUnknown.Release();
        if (keyframe_at == n) try e.forceKeyframe(p);
        if (try e.encode(.{ .sample = sample, .time = time }, 0, sink, p)) {
            taken += 1;
            sink.taken[sink.taken_count] = time;
            sink.taken_count += 1;
        }
        // As a camera paces frames: async encoders work while we wait.
        win32.Sleep(5);
    }
    return taken;
}

test "the encoders give back every frame they take, at its time, make keyframes on request, and give everything back when drained" {
    {
        const hr = win32.CoInitializeEx(null, win32.COINIT_MULTITHREADED);
        if (hr.failed) return error.SkipZigTest;
    }
    defer win32.CoUninitialize();
    // Windows without Media Foundation (Server without its feature): nothing to test.
    if (win32.MFStartup(win32.MF_VERSION, win32.MFSTARTUP_FULL).failed) return error.SkipZigTest;
    defer mfShutdown();
    var p: Problem = undefined;
    errdefer std.debug.print("problem: {f}\n", .{p});
    var encoders: Activates = try .enumH264Encoders(&p);
    const count = encoders.items.len;
    encoders.deinit();
    if (count == 0) return error.SkipZigTest;
    const f: VideoFormat = .{ .subtype = win32.MFVideoFormat_NV12, .width = 640, .height = 480, .fps_num = 30, .fps_den = 1 };
    // Every one listed: the best (the GPU's, where there is one) records, but a machine's
    // others are what another machine's best may be. The last is Windows' software one, which
    // makes B-frames: its frames come out in another order than they go in.
    for (0..count) |index| {
        errdefer std.debug.print("encoder {d} of {d}\n", .{ index, count });
        var gpu: ?Gpu = null;
        defer if (gpu) |*g| g.deinit();
        var e: Encoder = try .createAt(std.testing.allocator, index, &gpu, &p);
        defer e.destroy();
        try e.start(f, &p);
        var sink: TestEncoderSink = .{};
        errdefer for (sink.shown[0..sink.count], sink.decoded[0..sink.count], sink.keyframes[0..sink.count]) |t, d, k|
            std.debug.print("  shown {d} decoded {d}{s}\n", .{ t, d, if (k) " keyframe" else "" });
        const taken = try testEncodeFrames(&e, &sink, f, 0, 30, 17, &p);
        try e.drain(&sink, &p);
        try std.testing.expect(!e.isDraining());
        try std.testing.expect(taken >= 10);
        try testEncodedAll(&sink);
        // The first frame and the forced one are keyframes, no others (the keyframe interval
        // is 60 frames). The forced one is the first taken from 17 on (a busy encoder may
        // refuse 17 itself: the next it takes is made one).
        const forced = for (sink.taken[0..sink.taken_count]) |t| {
            if (t >= 1_000_000 + 17 * 333_333) break t;
        } else return error.TestUnexpectedResult;
        for (sink.shown[0..sink.count], sink.keyframes[0..sink.count], 0..) |t, k, i|
            try std.testing.expectEqual(i == 0 or t == forced, k);
        // It takes frames after a drain, and gives them all back again.
        const more = try testEncodeFrames(&e, &sink, f, 30, 10, null, &p);
        try e.drain(&sink, &p);
        try std.testing.expect(!e.isDraining());
        try std.testing.expect(more >= 3);
        try testEncodedAll(&sink);
        // Frames that come at once are all taken, if it's waited for.
        var burst: [5]*win32.IMFSample = undefined;
        for (&burst, 40..) |*sample, n| sample.* = try testNv12Frame(f, n, 0);
        defer for (burst) |sample| {
            _ = sample.IUnknown.Release();
        };
        for (burst, 40..) |sample, n| {
            const time: i64 = @intCast(1_000_000 + n * 333_333);
            try std.testing.expect(try e.encode(.{ .sample = sample, .time = time }, novideo_wait_ms * 10_000, &sink, &p));
            sink.taken[sink.taken_count] = time;
            sink.taken_count += 1;
        }
        try e.drain(&sink, &p);
        try std.testing.expect(!e.isDraining());
        try testEncodedAll(&sink);
    }
}

/// Takes a while, and says when it's done.
const TestSlowWork = struct {
    iface: win32.IMFAsyncCallback = .{ .vtable = &.{
        .base = .{ .QueryInterface = queryAsyncCallback, .AddRef = addRef, .Release = addRef },
        .GetParameters = getParameters,
        .Invoke = invoke,
    } },
    done: std.atomic.Value(bool) = .init(false),

    fn addRef(_: *const win32.IUnknown) callconv(.winapi) u32 {
        return 1;
    }
    fn getParameters(_: *const win32.IMFAsyncCallback, _: ?*u32, _: ?*u32) callconv(.winapi) win32.HRESULT {
        return win32.E_NOTIMPL;
    }
    fn invoke(self: *const win32.IMFAsyncCallback, _: ?*win32.IMFAsyncResult) callconv(.winapi) win32.HRESULT {
        win32.Sleep(20);
        const work: *TestSlowWork = @alignCast(@constCast(@fieldParentPtr("iface", self)));
        work.done.store(true, .release);
        return win32.S_OK;
    }
};

var test_slow_work: TestSlowWork = .{};

test "an encoder can be destroyed while it's encoding" {
    {
        const hr = win32.CoInitializeEx(null, win32.COINIT_MULTITHREADED);
        if (hr.failed) return error.SkipZigTest;
    }
    defer win32.CoUninitialize();
    if (win32.MFStartup(win32.MF_VERSION, win32.MFSTARTUP_FULL).failed) return error.SkipZigTest;
    defer mfShutdown();
    var p: Problem = undefined;
    errdefer std.debug.print("problem: {f}\n", .{p});
    var gpu: ?Gpu = null;
    defer if (gpu) |*g| g.deinit();
    var e = Encoder.create(std.testing.allocator, null, &gpu, &p) catch |err| return if (p == .no_encoder) error.SkipZigTest else err;
    const queue = queue: {
        errdefer e.destroy();
        const f: VideoFormat = .{ .subtype = win32.MFVideoFormat_NV12, .width = 640, .height = 480, .fps_num = 30, .fps_den = 1 };
        try e.start(f, &p);
        const sample = try testNv12Frame(f, 0, 0);
        defer _ = sample.IUnknown.Release();
        var sink: TestEncoderSink = .{};
        for (0..3) |n| try std.testing.expect(try e.encode(.{ .sample = sample, .time = @intCast(n * 333_333) }, novideo_wait_ms * 10_000, &sink, &p));
        switch (e.mode) {
            .sync => break :queue null,
            .async => |*a| {
                // Its next event asked for and not waited for: it lets go of the request.
                try a.waitForEvent(0, &p);
                const queue = a.work_queue orelse break :queue null;
                try check(&p, win32.MFPutWorkItem2(queue, 0, &test_slow_work.iface, null), "Queueing work");
                break :queue queue;
            },
        }
    };
    e.destroy();
    // It waited for all of its callbacks: NVIDIA's crashed when released before its last one ran.
    if (queue != null) try std.testing.expect(test_slow_work.done.load(.acquire));
}

var test_seek_points: [64]mp4.SeekPoint = undefined;

/// Muxes what an encoder gives into an MP4, for the playback test.
const TestMuxSink = struct {
    gpa: std.mem.Allocator,
    muxer: mp4.Muxer(u64) = .{ .width = 640, .height = 480, .nominal_duration = 333_333, .seek_points = .{ .buf = &test_seek_points } },
    file: std.Io.Writer.Allocating,
    frame: std.ArrayList(u8) = .empty,
    /// The frames it gave, and whether any came out shown before one given ahead of it.
    count: u64 = 0,
    reordered: bool = false,
    last_shown: i64 = std.math.minInt(i64),
    mux_error: ?anyerror = null,

    pub fn encoded(s: *TestMuxSink, e: Encoded, p: *Problem) error{Failed}!void {
        if (e.time < s.last_shown) s.reordered = true;
        s.last_shown = @max(s.last_shown, e.time);
        // As the recorder journals it: its parameter sets first, if it needed them.
        s.frame.clearRetainingCapacity();
        s.frame.appendSlice(s.gpa, e.parameter_sets) catch @panic("out of memory");
        s.frame.appendSlice(s.gpa, e.bytes) catch @panic("out of memory");
        s.muxer.add(s.gpa, &s.file.writer, s.frame.items, @intCast(e.time), e.decode_time, e.keyframe, s.count) catch |err| {
            s.mux_error = err;
            p.* = .{ .encoder_misbehaved = "its frame couldn't be muxed" };
            return error.Failed;
        };
        s.count += 1;
    }
};

test "a webcam's MP4 with B-frames plays back: every frame decodes, shown when it was captured" {
    {
        const hr = win32.CoInitializeEx(null, win32.COINIT_MULTITHREADED);
        if (hr.failed) return error.SkipZigTest;
    }
    defer win32.CoUninitialize();
    if (win32.MFStartup(win32.MF_VERSION, win32.MFSTARTUP_FULL).failed) return error.SkipZigTest;
    defer mfShutdown();
    var p: Problem = undefined;
    errdefer std.debug.print("problem: {f}\n", .{p});
    var encoders: Activates = try .enumH264Encoders(&p);
    const count = encoders.items.len;
    encoders.deinit();
    if (count == 0) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const f: VideoFormat = .{ .subtype = win32.MFVideoFormat_NV12, .width = 640, .height = 480, .fps_num = 30, .fps_den = 1 };

    // Windows' software encoder (listed last), which makes B-frames.
    var gpu: ?Gpu = null;
    defer if (gpu) |*g| g.deinit();
    var e: Encoder = try .createAt(gpa, count - 1, &gpu, &p);
    defer e.destroy();
    try e.start(f, &p);
    var sink: TestMuxSink = .{ .gpa = gpa, .file = .init(gpa) };
    defer {
        sink.muxer.deinit(gpa);
        sink.file.deinit();
        sink.frame.deinit(gpa);
    }
    errdefer if (sink.mux_error) |err| std.debug.print("mux error: {t}\n", .{err});
    const frames = 90;
    var taken: [frames]i64 = undefined;
    var taken_count: usize = 0;
    for (0..frames) |n| {
        const time: i64 = @intCast(1_000_000 + n * 333_333);
        const sample = try testNv12Frame(f, n, time);
        defer _ = sample.IUnknown.Release();
        if (try e.encode(.{ .sample = sample, .time = time }, 0, &sink, &p)) {
            taken[taken_count] = time;
            taken_count += 1;
        }
        win32.Sleep(2);
    }
    try e.drain(&sink, &p);
    try std.testing.expectEqual(taken_count, sink.count);
    // It's the B-frames' case this tests.
    try std.testing.expect(sink.reordered);
    try sink.muxer.finish(gpa, &sink.file.writer, null);
    const bytes = sink.file.written();
    const patches = sink.muxer.patches(&.{});
    @memcpy(bytes[patches.mvhd_duration.offset..][0..4], &patches.mvhd_duration.bytes);
    @memcpy(bytes[patches.tkhd_duration.offset..][0..4], &patches.tkhd_duration.bytes);
    @memcpy(bytes[patches.mehd_duration.offset..][0..8], &patches.mehd_duration.bytes);
    @memcpy(bytes[patches.tags.offset..][0..mp4.tags_area], &patches.tags.bytes);

    // Into a file, read back by Media Foundation's MP4 reader and H.264 decoder.
    var path_buf: [win32.MAX_PATH]u16 = undefined;
    const path = testTempFile(&path_buf, "BlackBoxTest-bframes.mp4");
    {
        const file = win32.CreateFileW(path, .{ .FILE_WRITE_DATA = 1 }, .{}, null, .CREATE_ALWAYS, .{ .FILE_ATTRIBUTE_NORMAL = 1 }, null);
        if (file == win32.INVALID_HANDLE_VALUE) win32.panicWin32("CreateFile(test mp4)", win32.GetLastError());
        defer win32.closeHandle(file);
        var written: u32 = 0;
        if (0 == win32.WriteFile(file, bytes.ptr, @intCast(bytes.len), &written, null) or written != bytes.len)
            win32.panicWin32("WriteFile(test mp4)", win32.GetLastError());
    }
    defer _ = win32.DeleteFileW(path);
    var reader: ?*win32.IMFSourceReader = null;
    try check(&p, win32.MFCreateSourceReaderFromURL(path, null, &reader), "Opening the test MP4");
    defer _ = reader.?.IUnknown.Release();
    // Decoded: the reader puts the H.264 decoder in.
    {
        var t: ?*win32.IMFMediaType = null;
        try check(&p, win32.MFCreateMediaType(&t), "Creating a media type");
        defer _ = t.?.IUnknown.Release();
        try check(&p, t.?.IMFAttributes.SetGUID(&win32.MF_MT_MAJOR_TYPE, &win32.MFMediaType_Video), "Setting a media type");
        try check(&p, t.?.IMFAttributes.SetGUID(&win32.MF_MT_SUBTYPE, &win32.MFVideoFormat_NV12), "Setting a media type");
        try check(&p, reader.?.SetCurrentMediaType(video_stream, null, t), "Asking for decoded frames");
    }
    var shown: [frames]i64 = undefined;
    var decoded: usize = 0;
    while (true) {
        var flags: u32 = 0;
        var time: i64 = 0;
        var sample: ?*win32.IMFSample = null;
        try check(&p, reader.?.ReadSample(video_stream, 0, null, &flags, &time, &sample), "Reading the test MP4");
        if (sample) |s| {
            defer _ = s.IUnknown.Release();
            try std.testing.expect(decoded < frames);
            shown[decoded] = time;
            decoded += 1;
        }
        if (flags & @as(u32, @bitCast(@backingInt(win32.MF_SOURCE_READERF_ENDOFSTREAM))) != 0) break;
    }
    // Every frame, each at the time it was captured.
    errdefer std.debug.print("decoded {d} of {d} frames, shown at: {any}\n", .{ decoded, taken_count, shown[0..decoded] });
    try std.testing.expectEqualSlices(i64, taken[0..taken_count], shown[0..decoded]);
}

test "a webcam's file shows NO VIDEO, its encoder's, before its first frame, in a gap and to the end, in software and GPU decoders" {
    {
        const hr = win32.CoInitializeEx(null, win32.COINIT_MULTITHREADED);
        if (hr.failed) return error.SkipZigTest;
    }
    defer win32.CoUninitialize();
    if (win32.MFStartup(win32.MF_VERSION, win32.MFSTARTUP_FULL).failed) return error.SkipZigTest;
    defer mfShutdown();
    var p: Problem = undefined;
    errdefer std.debug.print("problem: {f}\n", .{p});
    var encoders: Activates = try .enumH264Encoders(&p);
    const count = encoders.items.len;
    encoders.deinit();
    if (count == 0) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const f: VideoFormat = .{ .subtype = win32.MFVideoFormat_NV12, .width = 640, .height = 480, .fps_num = 30, .fps_den = 1 };

    // The best encoder, as a webcam records with, and its NO VIDEO.
    var gpu: ?Gpu = null;
    defer if (gpu) |*g| g.deinit();
    var e: Encoder = try .create(gpa, null, &gpu, &p);
    defer e.destroy();
    try e.start(f, &p);
    const nov = try makeNoVideo(gpa, null, f, &p);
    defer gpa.free(nov);
    var sink: TestMuxSink = .{ .gpa = gpa, .file = .init(gpa) };
    defer {
        sink.muxer.deinit(gpa);
        sink.file.deinit();
        sink.frame.deinit(gpa);
    }
    errdefer if (sink.mux_error) |err| std.debug.print("mux error: {t}\n", .{err});
    sink.muxer.novideo = nov;
    // Frames from 1 s (NO VIDEO before), a gap of 3 s, frames again, and NO VIDEO to 7 s.
    const frame_time = 333_333;
    for ([2]u64{ 10_000_000, 40_000_000 }, 0..) |from, pass| {
        if (pass == 1) {
            try sink.muxer.pause(&sink.file.writer);
            try e.forceKeyframe(&p);
        }
        for (0..30) |n| {
            const time: i64 = @intCast(from + n * frame_time);
            const sample = try testNv12Frame(f, n, time);
            defer _ = sample.IUnknown.Release();
            // An async encoder may be busy: the frame's dropped, as a webcam's is.
            _ = try e.encode(.{ .sample = sample, .time = time }, 0, &sink, &p);
            win32.Sleep(5);
        }
        try e.drain(&sink, &p);
    }
    try sink.muxer.pause(&sink.file.writer);
    try sink.muxer.finish(gpa, &sink.file.writer, 70_000_000);
    const bytes = sink.file.written();
    const patches = sink.muxer.patches(&.{});
    @memcpy(bytes[patches.mehd_duration.offset..][0..8], &patches.mehd_duration.bytes);

    var path_buf: [win32.MAX_PATH]u16 = undefined;
    const path = testTempFile(&path_buf, "BlackBoxTest-novideo.mp4");
    {
        const h = win32.CreateFileW(path, .{ .FILE_WRITE_DATA = 1 }, .{}, null, .CREATE_ALWAYS, .{ .FILE_ATTRIBUTE_NORMAL = 1 }, null);
        if (h == win32.INVALID_HANDLE_VALUE) win32.panicWin32("CreateFile(test mp4)", win32.GetLastError());
        defer win32.closeHandle(h);
        var written: u32 = 0;
        if (0 == win32.WriteFile(h, bytes.ptr, @intCast(bytes.len), &written, null) or written != bytes.len)
            win32.panicWin32("WriteFile(test mp4)", win32.GetLastError());
    }
    defer _ = win32.DeleteFileW(path);

    // A sample of the letters (the first, at the N's top left) and of the ground.
    const ink_at: [2]u32 = blk: {
        for (0..f.height) |y| for (0..f.width) |x| {
            if (novideo.luma(f.width, f.height, @intCast(x), @intCast(y)) == novideo.ink) break :blk .{ @intCast(x + 2), @intCast(y + 2) };
        };
        unreachable;
    };
    for ([_]bool{ false, true }) |on_gpu| {
        errdefer std.debug.print("decoded on the {s}\n", .{if (on_gpu) "GPU" else "CPU"});
        var decode_gpu: ?Gpu = null;
        defer if (decode_gpu) |*g| g.deinit();
        var attrs: ?*win32.IMFAttributes = null;
        try check(&p, win32.MFCreateAttributes(&attrs, 2), "Creating attributes");
        defer _ = attrs.?.IUnknown.Release();
        if (on_gpu) {
            // As a player does: decoded by the GPU.
            decode_gpu = try .init(null, &p);
            try check(&p, attrs.?.SetUnknown(&win32.MF_SOURCE_READER_D3D_MANAGER, &decode_gpu.?.manager.IUnknown), "Setting the GPU");
            try check(&p, attrs.?.SetUINT32(&win32.MF_SOURCE_READER_ENABLE_ADVANCED_VIDEO_PROCESSING, 1), "Setting the GPU");
        }
        var reader: ?*win32.IMFSourceReader = null;
        try check(&p, win32.MFCreateSourceReaderFromURL(path, attrs, &reader), "Opening the test MP4");
        defer _ = reader.?.IUnknown.Release();
        {
            var t: ?*win32.IMFMediaType = null;
            try check(&p, win32.MFCreateMediaType(&t), "Creating a media type");
            defer _ = t.?.IUnknown.Release();
            try check(&p, t.?.IMFAttributes.SetGUID(&win32.MF_MT_MAJOR_TYPE, &win32.MFMediaType_Video), "Setting a media type");
            try check(&p, t.?.IMFAttributes.SetGUID(&win32.MF_MT_SUBTYPE, &win32.MFVideoFormat_NV12), "Setting a media type");
            try check(&p, reader.?.SetCurrentMediaType(video_stream, null, t), "Asking for decoded frames");
        }
        // How many of NO VIDEO's frames each stretch without video has: before the first
        // frame (to 1 s), the gap (2 s to 4 s), after the last (5 s to 7 s). NO VIDEO is at
        // the webcam's frame rate.
        var novideo_in = [3]u32{ 0, 0, 0 };
        var last_novideo = false;
        while (true) {
            var flags: u32 = 0;
            var time: i64 = 0;
            var sample: ?*win32.IMFSample = null;
            try check(&p, reader.?.ReadSample(video_stream, 0, null, &flags, &time, &sample), "Reading the test MP4");
            if (sample) |s| {
                defer _ = s.IUnknown.Release();
                var buffer: ?*win32.IMFMediaBuffer = null;
                try check(&p, s.ConvertToContiguousBuffer(&buffer), "Reading a decoded frame");
                defer _ = buffer.?.IUnknown.Release();
                var data: ?*u8 = null;
                var len: u32 = 0;
                try check(&p, buffer.?.Lock(&data, null, &len), "Reading a decoded frame");
                defer _ = buffer.?.Unlock();
                const y_plane = @as([*]const u8, @ptrCast(data.?))[0..len];
                // Encoded, not exact: near what was drawn, across the picture (an 8x8 grid,
                // and the letters' first sample).
                var is_novideo = @abs(@as(i32, y_plane[ink_at[1] * f.width + ink_at[0]]) - novideo.ink) <= 24;
                for (0..8) |gy| for (0..8) |gx| {
                    const x: u32 = @intCast(gx * f.width / 8 + f.width / 16);
                    const y: u32 = @intCast(gy * f.height / 8 + f.height / 16);
                    if (@abs(@as(i32, y_plane[y * f.width + x]) - novideo.luma(f.width, f.height, x, y)) > 24) is_novideo = false;
                };
                errdefer std.debug.print("a frame at {d} ms {s} NO VIDEO\n", .{ @divTrunc(time, 10_000), if (is_novideo) "is" else "isn't" });
                // The webcam's frames (1 s to 1.97 s, 4 s to 4.97 s) are its; between, NO VIDEO.
                const stretch: ?usize = if (time < 10_000_000) 0 else if (time >= 20_000_000 and time < 40_000_000) 1 else if (time >= 50_000_000) 2 else null;
                if (stretch) |i| {
                    try std.testing.expect(is_novideo);
                    novideo_in[i] += 1;
                } else if (time < 19_700_000 or (time >= 40_000_000 and time < 49_700_000)) try std.testing.expect(!is_novideo);
                last_novideo = is_novideo;
            }
            if (flags & @as(u32, @bitCast(@backingInt(win32.MF_SOURCE_READERF_ENDOFSTREAM))) != 0) break;
        }
        errdefer std.debug.print("NO VIDEO frames in each stretch: {any}\n", .{novideo_in});
        // A frame each frame time (to one more: a frame time doesn't divide a second).
        const per_second = 10_000_000 / noVideoTiming(f).interval;
        for (novideo_in, [3]u32{ 1, 2, 2 }) |n, seconds| try std.testing.expect(n >= seconds * per_second and n <= seconds * per_second + 1);
        try std.testing.expect(last_novideo);
    }
}

/// A file named `name` in the temp folder.
fn testTempFile(buf: *[win32.MAX_PATH]u16, name: []const u8) [:0]const u16 {
    const n = win32.GetTempPathW(buf.len, @ptrCast(buf));
    if (n == 0 or n + name.len >= buf.len) win32.panicWin32("GetTempPath", win32.GetLastError());
    for (name, 0..) |c, i| buf[n + i] = c;
    buf[n + name.len] = 0;
    return buf[0 .. n + name.len :0];
}

/// Every frame the encoder took came back once, at the time it went in (in whatever order),
/// each decoded no later than it's shown, decode times in the order it gave them.
fn testEncodedAll(s: *TestEncoderSink) !void {
    try std.testing.expectEqual(s.taken_count, s.count);
    var shown: [64]i64 = undefined;
    @memcpy(shown[0..s.count], s.shown[0..s.count]);
    std.mem.sort(i64, shown[0..s.count], {}, std.sort.asc(i64));
    try std.testing.expectEqualSlices(i64, s.taken[0..s.taken_count], shown[0..s.count]);
    for (s.decoded[0..s.count], s.shown[0..s.count], 0..) |d, t, i| {
        try std.testing.expect(d <= t);
        if (i > 0) try std.testing.expect(d > s.decoded[i - 1]);
    }
}

test "waiting for a capture's drain ends when its thread has exited" {
    var c: Capture = .{
        .id = 1,
        .source = undefined,
        .hwnd = undefined,
        .thread = undefined,
        .gpa = std.testing.allocator,
        .stop_event = createEvent(true),
        .exited_event = createEvent(true),
        .wake_event = createEvent(false),
        .drained_event = createEvent(true),
    };
    defer for ([_]win32.HANDLE{ c.stop_event, c.wake_event, c.drained_event, c.exited_event }) |h| win32.closeHandle(h);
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

const std = @import("std");
const win32 = @import("win32").everything;
const mp4 = @import("mp4.zig");
const novideo = @import("novideo.zig");
const record = @import("record.zig");
const bb = @import("bb.zig");
const wasapi = @import("wasapi.zig");
const webcam = @import("webcam.zig");
const screen = @import("screen.zig");
const wintrace = @import("wintrace");
