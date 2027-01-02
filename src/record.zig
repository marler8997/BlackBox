//! Recording, part of the Windows platform layer: a ring per source, the journal writer, and
//! the compressor that turns the journal into the final files. See journal.zig for the format.
//!
//!   capture thread ──records──▶ its ring ◀──┐
//!   capture thread ──records──▶ its ring ◀──┼── writer thread (every 50ms) ──▶ journal segments
//!                                           │                                  │
//!                                ring memory from one AudioPool                     ▼
//!       compressor thread (background priority, follows the journal) ──▶ FLAC per track
//!                                                                         (its details as tags)
//!
//! Each source writes its packets as records into its own ring and never waits or locks. The
//! writer copies each ring's new records into the journal straight from ring memory. When a
//! record doesn't fit, the source moves to a ring twice the size, linked after the old one;
//! the writer drains the old ring, then returns it to the pool. A source's ring settles at a
//! size the writer keeps up with, so memory stabilizes, and nothing is allocated per packet.
//!
//! What a source needs is allocated when it's added. While sources aren't being added or
//! removed, nothing in the recording allocates, except to grow a buffer that's too small.
//!
//! The writer only gets data out of memory: raw, flushed every second, so a crash or a power
//! cut loses little. Compressing is slower and can wait: the compressor reads the journal back
//! behind the writer at background priority and deletes each segment once done with it. If it
//! falls behind, the backlog is on disk, not in memory.
//!
//! The folder is recoverable whenever the power goes: the compressor only reads journal the
//! writer has flushed, its checkpoints (checkpoint.bin, replaced in one step) are on the disk
//! before the journal they cover may be overwritten or deleted, and at the end the files are
//! complete on the disk before the checkpoint and journal go. A recovery finishes the files
//! from the last checkpoint and the journal after it.
//!
//! events.log, beside the files, says what went wrong and when. Only the compressor writes it: what
//! other threads know reaches it through the journal (why a track ended) and Recording.failures.

/// Posted to the window when part of a recording fails, or has a problem. wparam is which
/// (see Recording.failure); lparam is the *Recording (there may be one being finished besides
/// the one recording).
pub const failed_msg = win32.WM_APP + 3;
/// Posted to the window when a stopped recording's files are complete. lparam is the
/// *Recording, to destroy.
pub const finished_msg = win32.WM_APP + 4;

/// The pool's limit: how far behind the writer can fall before recording fails.
const pool_max_bytes = 256 << 20;
/// How often the writer moves rings' records to the journal.
const write_interval_ms = 50;
/// A journal chunk holds at most this much of a ring.
const chunk_max_bytes = 1 << 20;
/// The journal is flushed to the disk this often, bounding what a power cut loses.
const flush_interval_hns = 1000 * 10_000;
/// A recording's first journal file's data area. Later ones double, see journal.zig. At
/// 48 kHz stereo float, about 3 minutes of audio.
const journal_initial_capacity = 64 << 20;
/// The compressor saves where it is this often, see checkpoint. The writer may only overwrite
/// journal data before the last checkpoint, so the journal must hold about this much.
const checkpoint_interval_hns = 2000 * 10_000;

/// The sources being recorded (audio, and encoded video), and their rings' memory: power-of-two size classes from
/// Windows' allocation granularity (usually 64 KB) up. Each ring is its own allocation, so each can go back to
/// Windows on its own: a ring returned to a class no source uses any more is released right
/// away, and otherwise at most one spare per class is kept for the next source that needs
/// that size. Only ring growth (rare) touches the pool, so a lock is enough.
const AudioPool = struct {
    /// The sources, for the writer. Added and closed from the window's thread. Pointers: the
    /// capture threads hold theirs while the list grows. A lock of its own: the writer holds
    /// it while writing, and ring growth (on capture threads) mustn't wait for the disk.
    sources_lock: Lock = .{},
    sources: std.ArrayList(*AudioPoolSource) = .empty,
    /// For classes and allocated.
    lock: Lock = .{},
    classes: [class_count]Class = @splat(.{}),
    /// Bytes allocated: in use and spare.
    allocated: u64 = 0,

    const class_count = 9;
    const spares_per_class = 1;
    var granularity: usize = 0;

    const Class = struct {
        /// Rings in use.
        in_use: u32 = 0,
        /// Spare allocations, linked through their first bytes.
        spare: ?*Spare = null,
        spare_count: u32 = 0,
    };
    const Spare = struct { next: ?*Spare };

    fn init() void {
        if (granularity != 0) return;
        var info: win32.SYSTEM_INFO = undefined;
        win32.GetSystemInfo(&info);
        granularity = info.dwAllocationGranularity;
        if (!std.math.isPowerOfTwo(granularity) or granularity < info.dwPageSize)
            std.debug.panic("unexpected allocation granularity {d} (page size {d})", .{ granularity, info.dwPageSize });
    }

    fn classSize(class: u8) usize {
        return granularity << @intCast(class);
    }

    const Error = error{
        AtLimit,
        /// Windows had no memory: `err` says why.
        Failed,
    };

    /// Memory of `class`'s size: a spare, or newly allocated.
    fn get(p: *AudioPool, class: u8, err: *win32.WIN32_ERROR) Error![*]align(std.heap.page_size_min) u8 {
        p.lock.lock();
        defer p.lock.unlock();
        const c = &p.classes[class];
        if (c.spare) |s| {
            c.spare = s.next;
            c.spare_count -= 1;
            c.in_use += 1;
            return @ptrCast(@alignCast(s));
        }
        const size = classSize(class);
        if (p.allocated + size > pool_max_bytes) return error.AtLimit;
        const mem = win32.VirtualAlloc(null, size, .{ .COMMIT = 1, .RESERVE = 1 }, .{ .PAGE_READWRITE = 1 }) orelse {
            err.* = win32.GetLastError();
            return error.Failed;
        };
        p.allocated += size;
        c.in_use += 1;
        return @ptrCast(@alignCast(mem));
    }

    fn put(p: *AudioPool, class: u8, mem: [*]align(std.heap.page_size_min) u8) void {
        p.lock.lock();
        defer p.lock.unlock();
        const c = &p.classes[class];
        c.in_use -= 1;
        if (c.in_use > 0 and c.spare_count < spares_per_class) {
            const s: *Spare = @ptrCast(mem);
            s.* = .{ .next = c.spare };
            c.spare = s;
            c.spare_count += 1;
            return;
        }
        release(p, class, mem);
    }

    fn release(p: *AudioPool, class: u8, mem: *anyopaque) void {
        if (0 == win32.VirtualFree(mem, 0, .RELEASE)) win32.panicWin32("VirtualFree(recording ring)", win32.GetLastError());
        p.allocated -= classSize(class);
    }

    /// Every source must be gone and every ring back.
    fn deinit(p: *AudioPool, gpa: std.mem.Allocator) void {
        std.debug.assert(p.sources.items.len == 0);
        p.sources.deinit(gpa);
        for (&p.classes, 0..) |*c, class| {
            if (c.in_use != 0) std.debug.panic("{d} recording rings of class {d} weren't returned", .{ c.in_use, class });
            while (c.spare) |s| {
                c.spare = s.next;
                release(p, @intCast(class), s);
            }
        }
        std.debug.assert(p.allocated == 0);
    }
};

/// A source's ring: this header at the start of a pool allocation, then the data. The source
/// writes records (journal.Record and its samples) and advances `written`; the writer copies
/// them to the journal and advances `read`. Records may wrap around the end.
const Ring = struct {
    class: u8,
    /// Set by the source when it moved to a bigger ring: once this one is drained, the writer
    /// returns it to the pool and carries on with `next`.
    next: std.atomic.Value(?*Ring) = .init(null),
    /// Bytes ever written and read. Their difference is what the ring holds.
    written: std.atomic.Value(u64) = .init(0),
    read: std.atomic.Value(u64) = .init(0),

    const header_size = 64;
    comptime {
        std.debug.assert(@sizeOf(Ring) <= header_size);
    }

    fn create(pool: *AudioPool, class: u8, err: *win32.WIN32_ERROR) AudioPool.Error!*Ring {
        const mem = try pool.get(class, err);
        const r: *Ring = @ptrCast(mem);
        r.* = .{ .class = class };
        return r;
    }

    fn destroy(r: *Ring, pool: *AudioPool) void {
        pool.put(r.class, @ptrCast(@alignCast(r)));
    }

    fn data(r: *Ring) [*]u8 {
        return @as([*]u8, @ptrCast(r)) + header_size;
    }

    fn capacity(r: *const Ring) usize {
        return AudioPool.classSize(r.class) - header_size;
    }

    /// The bytes at [offset, offset + len), in up to two pieces where they wrap.
    fn pieces(r: *Ring, offset: u64, len: usize) [2][]const u8 {
        const cap = r.capacity();
        const start: usize = @intCast(offset % cap);
        const first = @min(len, cap - start);
        return .{ r.data()[start..][0..first], r.data()[0 .. len - first] };
    }

    fn copyOut(r: *Ring, offset: u64, out: []u8) void {
        const p = r.pieces(offset, out.len);
        @memcpy(out[0..p[0].len], p[0]);
        @memcpy(out[p[0].len..], p[1]);
    }

    fn copyIn(r: *Ring, offset: u64, bytes: []const u8) void {
        const cap = r.capacity();
        const start: usize = @intCast(offset % cap);
        const first = @min(bytes.len, cap - start);
        @memcpy(r.data()[start..][0..first], bytes[0..first]);
        @memcpy(r.data()[0 .. bytes.len - first], bytes[first..]);
    }
};

/// Track details for the journal (journal.TrackStart, journal.VideoTrackStart).
pub const TrackInfo = struct {
    media: Media,
    /// Windows' id for the device: adding the same audio device again continues its file.
    device_id: []const u8,
    device_name: []const u8,
    /// Video: the picture its file shows while the webcam is gone (journal.VideoTrackStart).
    novideo: []const u8 = &.{},
    /// Video.
    color: mp4.Color = .unknown,
    /// Video.
    video_source: journal.VideoTrackStart.Source = .webcam,

    pub const Media = union(enum) {
        audio: Audio,
        video: Video,
    };

    pub const Audio = struct {
        input: Input,
        device_format: ?bb.AudioFormat,
        raw: bool,
    };

    /// Encoded video: H.264 frames, see AudioPoolSource.pushVideo. As the window shows it.
    pub const Video = bb.SourceStatus.VideoLive;
};

/// The samples a capture pushes, in Windows' format.
pub const Input = struct {
    sample: wasapi.SampleType,
    channels: u8,
    rate: u32,
    /// Bytes per frame.
    block_align: u16,
};

/// What's wrong with a recording, as data. format renders it, at whatever length the place
/// showing it allows: the window cuts it to fit its top bar, a file's ERROR tag or a console
/// takes it whole.
pub const Problem = union(enum) {
    // The recording stops:
    /// Its threads couldn't be set up.
    thread_setup: struct { function: []const u8, err: u32 },
    /// Windows had no memory for a ring.
    ring_alloc: u32,
    /// The writer fell behind past what a ring, or the pool, can hold.
    disk_too_slow,
    disk_full,
    /// Writing, or flushing, the journal failed (a Windows error).
    journal_write: u32,
    journal_flush: u32,
    /// Making the next journal file failed.
    next_journal: u32,
    // The recording carries on:
    /// Saving progress (checkpoint.bin) failed: the journal grows until it works.
    checkpoint_save: u32,
    /// Nothing more goes in events.log.
    events_log: u32,
    /// A file that's done with couldn't be deleted (a recovery can tidy it up).
    delete_file: struct { file: DoneFile, err: u32 },
    /// A track's file couldn't be finished, so the journal was kept (see Compressor.retryable).
    kept_journal,
    // A track:
    track_file: FileProblem,
    /// A video track's frames couldn't be stored, from `frame` on (if it was a frame).
    video_mux: struct { err: FileProblem.MuxError, frame: ?u64 },
    // The journal or checkpoint isn't as the compressor wrote it.
    corrupt: Corruption,

    pub const DoneFile = union(enum) { checkpoint, checkpoint_tmp, journal: u32, journal_list, video: u32 };

    pub fn format(p: Problem, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (p) {
            .thread_setup => |t| try w.print("Recording stopped: {s} failed, error {d}", .{ t.function, t.err }),
            .ring_alloc => |err| try w.print("Recording stopped: getting memory for it failed, error {d}", .{err}),
            .disk_too_slow => try w.writeAll("Recording stopped: the disk couldn't keep up"),
            .disk_full => try w.writeAll("Recording stopped: the disk is full"),
            .journal_write => |err| try w.print("Recording stopped: writing the journal failed, error {d}", .{err}),
            .journal_flush => |err| try w.print("Recording stopped: flushing the journal failed, error {d}", .{err}),
            .next_journal => |err| try w.print("Recording stopped: creating the next journal file failed, error {d}", .{err}),
            .checkpoint_save => |err| try w.print("Saving the recording's progress failed, error {d}", .{err}),
            .events_log => |err| try w.print("Writing events.log failed, error {d}", .{err}),
            .delete_file => |d| switch (d.file) {
                .checkpoint => try w.print("Deleting checkpoint.bin failed, error {d}", .{d.err}),
                .checkpoint_tmp => try w.print("Deleting checkpoint.tmp failed, error {d}", .{d.err}),
                .journal => |i| try w.print("Deleting journal file {d} failed, error {d}", .{ i, d.err }),
                .journal_list => try w.print("Listing the journal files failed, error {d}", .{d.err}),
                .video => |id| try w.print("Deleting track {d}'s empty video file failed, error {d}", .{ id, d.err }),
            },
            .kept_journal => try w.writeAll("Part of the recording couldn't be finished. \"blackbox recover\" with its folder tries again"),
            .track_file => |f| try f.format(w),
            .video_mux => |v| {
                try w.writeAll(FileProblem.muxText(v.err));
                if (v.frame) |n| try w.print(" (frame {d})", .{n});
            },
            .corrupt => |c| try w.print("Recording stopped: {f}", .{c}),
        }
    }
};

/// A repeat of `a`, which shares its slot in Recording.failures.
fn sameKind(a: Problem, b: Problem) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .thread_setup => |t| std.mem.eql(u8, t.function, b.thread_setup.function),
        .track_file => |f| f.action == b.track_file.action,
        .delete_file => |d| switch (d.file) {
            .journal => b.delete_file.file == .journal,
            else => std.meta.eql(d.file, b.delete_file.file),
        },
        else => true,
    };
}

/// At least as many as sameKind tells apart, for a track or for the recording. (A video file that
/// can't be deleted is the recording's, but takes its track's room.)
const problem_kinds = std.enums.values(std.meta.Tag(Problem)).len + std.enums.values(std.meta.Tag(Problem.DoneFile)).len + std.enums.values(FileProblem.Action).len;

/// A track's file couldn't be made, written, finished or recovered. Small and plain: it's
/// kept with the track in checkpoint.bin.
pub const FileProblem = struct {
    action: Action,
    /// The Windows error.
    err: u32,

    /// mux: the encoder's frames couldn't be put in the MP4; `err` is a MuxError.
    pub const Action = enum(u8) { create = 1, write, finish, recover, mux };

    /// Whether finishing the file again from the journal could work. Not when it's the frames
    /// that are the trouble, or the file isn't there or isn't the one the checkpoint knew.
    fn retryable(f: FileProblem) bool {
        return f.action != .mux and f.err != @backingInt(win32.ERROR_FILE_NOT_FOUND) and f.err != @backingInt(win32.ERROR_INVALID_DATA);
    }

    pub const MuxError = enum(u32) { bad_stream = 1, bad_sps, out_of_order, no_keyframe, bad_timing, _ };

    fn muxText(e: MuxError) []const u8 {
        return switch (e) {
            .bad_stream => "The video encoder's output isn't H.264 the recording can store",
            .bad_sps => "The video encoder's parameter set (SPS) can't be read",
            .out_of_order => "The video encoder gave a frame decoded no later than the one before it",
            .no_keyframe => "The video had no keyframe, so its file was removed",
            .bad_timing => "The video encoder gave a frame shown minutes from when it's decoded",
            _ => "The video couldn't be stored",
        };
    }

    pub fn format(f: FileProblem, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (f.action == .mux) return w.writeAll(muxText(@enumFromInt(f.err)));
        if (f.err == @backingInt(win32.ERROR_DISK_FULL) or f.err == @backingInt(win32.ERROR_HANDLE_DISK_FULL))
            return w.writeAll("Writing the recording file failed: the disk is full");
        try w.print("{s} the recording file failed, error {d}", .{ switch (f.action) {
            .create => "Creating",
            .write => "Writing",
            .finish => "Finishing",
            .recover => "Recovering",
            .mux => unreachable,
        }, f.err });
    }
};

/// How the journal or checkpoint isn't as the compressor wrote it (see Corrupt): damage, or
/// files that aren't a recording's.
pub const Corruption = union(enum) {
    checkpoint_open: u32,
    checkpoint_read: u32,
    checkpoint_short,
    checkpoint_crc,
    checkpoint_version: struct { magic: u32, version: u32 },
    checkpoint_failure: struct { track: u32 },
    checkpoint_staged: struct { track: u32, staged: u32 },
    checkpoint_timing: struct { track: u32 },
    journal_open: struct { file: u32, err: u32 },
    journal_header: struct { file: u32 },
    journal_version: struct { file: u32, version: u32 },
    journal_damaged: struct { file: u32, at: u64, chunk: u64, expected: u64 },
    journal_crc: struct { file: u32, chunk: u64 },
    journal_read: struct { file: u32, err: u32 },
    journal_short: struct { file: u32, at: u64 },
    packet_missing: struct { track: u32, frame: u64, chunk: u64 },
    packet_mismatch: struct { track: u32, chunk: u64, record: u32 },
    audio_after_end: struct { track: u32 },
    unknown_chunk: struct { kind: u8 },
    unknown_track: struct { track: u32 },
    record_cut,
    record_size: struct { track: u32, bytes: u32, frames: u32 },
    track_start_size: struct { track: u32, bytes: u32 },
    track_format: struct { track: u32, sample: u8, channels: u8, rate: u32, block_align: u16 },
    track_names: struct { track: u32 },
    track_path: struct { track: u32 },
    track_reuse: struct { track: u32 },
    video_track_format: struct { track: u32 },
    video_after_end: struct { track: u32 },
    checkpoint_video: struct { track: u32 },
    video_frame_number: struct { track: u32, number: u64, expected: u64 },
    video_refused: struct { track: u32, refused: u64, before: u64 },
    video_replay: struct { track: u32, frames: u32, expected: u32 },
    checkpoint_track: struct { track: u32 },

    pub fn format(c: Corruption, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (c) {
            .checkpoint_open => |err| try w.print("opening checkpoint.bin failed, error {d}", .{err}),
            .checkpoint_read => |err| try w.print("reading checkpoint.bin failed, error {d}", .{err}),
            .checkpoint_short => try w.writeAll("checkpoint.bin is cut short"),
            .checkpoint_crc => try w.writeAll("checkpoint.bin is damaged (its checksum doesn't match)"),
            .checkpoint_version => |v| try w.print("checkpoint.bin isn't a version {d} checkpoint (magic 0x{X}, version {d})", .{ checkpoint_version, v.magic, v.version }),
            .checkpoint_failure => |t| try w.print("checkpoint.bin: track {d}'s failure isn't one", .{t.track}),
            .checkpoint_staged => |t| try w.print("checkpoint.bin: track {d} has {d} staged samples, more than a block", .{ t.track, t.staged }),
            .checkpoint_timing => |t| try w.print("checkpoint.bin: track {d}'s timing state doesn't fit it", .{t.track}),
            .journal_open => |j| try w.print("opening journal file {d} failed, error {d}", .{ j.file, j.err }),
            .journal_header => |j| try w.print("journal file {d} has a bad header", .{j.file}),
            .journal_version => |j| try w.print("journal file {d} is version {d}, this Black Box only reads version {d}: use the one that recorded it", .{ j.file, j.version, journal.file_version }),
            .journal_damaged => |j| try w.print("journal file {d} is damaged at {d}: chunk {d} where {d} should be", .{ j.file, j.at, j.chunk, j.expected }),
            .journal_crc => |j| try w.print("journal file {d}: chunk {d} fails its CRC", .{ j.file, j.chunk }),
            .journal_read => |j| try w.print("reading journal file {d} failed, error {d}", .{ j.file, j.err }),
            .journal_short => |j| try w.print("journal file {d} ends at {d}, inside a chunk", .{ j.file, j.at }),
            .packet_missing => |p| try w.print("track {d}'s packet at frame {d} (journal chunk {d}) isn't in the journal", .{ p.track, p.frame, p.chunk }),
            .packet_mismatch => |p| try w.print("track {d}: journal chunk {d} record {d} isn't the packet the checkpoint says", .{ p.track, p.chunk, p.record }),
            .audio_after_end => |t| try w.print("journal: audio for track {d} after it ended", .{t.track}),
            .unknown_chunk => |k| try w.print("journal: unknown chunk kind {d}", .{k.kind}),
            .unknown_track => |t| try w.print("journal: a chunk for track {d}, which never started", .{t.track}),
            .record_cut => try w.writeAll("journal: an audio record runs past its chunk"),
            .record_size => |r| try w.print("journal: track {d} has a record of {d} bytes for {d} frames", .{ r.track, r.bytes, r.frames }),
            .track_start_size => |t| try w.print("journal: track {d}'s start is {d} bytes", .{ t.track, t.bytes }),
            .track_format => |t| try w.print("track {d} has sample type {d}, {d} channels at {d} Hz, {d} bytes a frame", .{ t.track, t.sample, t.channels, t.rate, t.block_align }),
            .track_names => |t| try w.print("track {d}'s device or file name isn't one", .{t.track}),
            .track_path => |t| try w.print("track {d}'s file would have a longer path than Windows allows, move the folder to a shorter one", .{t.track}),
            .track_reuse => |t| try w.print("journal: track {d} carries on a file that isn't an ended track of its format", .{t.track}),
            .video_track_format => |t| try w.print("journal: video track {d}'s start isn't one", .{t.track}),
            .video_after_end => |t| try w.print("journal: video for track {d} after it ended", .{t.track}),
            .checkpoint_video => |t| try w.print("checkpoint.bin: video track {d}'s state doesn't fit it", .{t.track}),
            .checkpoint_track => |t| try w.print("checkpoint.bin: track {d}'s state doesn't fit it", .{t.track}),
            .video_replay => |v| try w.print("journal: video track {d}'s fragment was made again from {d} frames, not {d}", .{ v.track, v.frames, v.expected }),
            .video_frame_number => |v| try w.print("journal: video track {d}'s frame {d} came after frame {d}", .{ v.track, v.number, v.expected - 1 }),
            .video_refused => |v| try w.print("journal: video track {d} says {d} frames were refused, after saying {d}", .{ v.track, v.refused, v.before }),
        }
    }
};

/// With a limit, so a test can have any allocation fail.
pub const DebugAllocator = std.heap.DebugAllocator(.{ .enable_memory_limit = true });

pub const Recording = struct {
    /// Everything the recording allocates. Its own allocator in debug builds, so a leak
    /// shows when the recording is destroyed instead of when the program exits.
    debug_allocator: DebugAllocator = .init,
    /// Where failed_msg and finished_msg go. Null in tests, which drive a recording directly.
    hwnd: ?win32.HWND,
    /// The recording's folder: its journal segments while recording (each deleted once
    /// compressed), and the final files.
    dir: [:0]const u16,
    /// When it started: local time (in the folder names and the files' tags) and QPC in 100ns
    /// units, WASAPI's timestamps' unit.
    started: win32.SYSTEMTIME,
    start_qpc: u64,
    pool: AudioPool = .{},
    stop_event: win32.HANDLE,
    stopping: std.atomic.Value(bool) = .init(false),
    /// Not while recovering: there's no writer.
    writer_thread: ?std.Thread = null,
    compressor_event: win32.HANDLE,
    compressor_thread: std.Thread = undefined,
    /// The writer's progress, for the compressor: the journal file it's writing (high 24 bits)
    /// and the bytes ever written to its data area (low 40), always at a chunk boundary. Only
    /// what's flushed to the disk (see flushSegment): the compressor's checkpoints must never
    /// be ahead of the journal on the disk, or a power cut would leave a checkpoint whose
    /// packets recovery can't find.
    progress: std.atomic.Value(u64) = .init(0),
    /// The compressor's last checkpoint, for the writer: the journal file and the bytes of its
    /// data area before it. The writer may overwrite those: recovery doesn't need them.
    compressor_progress: std.atomic.Value(u64) = .init(0),
    /// Finishing the files of a recording a crash interrupted: there's no writer, and the
    /// journal ends at its first chunk that doesn't check out.
    recovering: bool = false,
    /// Held while the recording is being written or finished, so a recovery (in another Black
    /// Box, or after a crash) only takes recordings nobody is working on. Deleted on close.
    lock_file: win32.HANDLE,
    /// The writer is done, recording_end written or not (it isn't after a write failed).
    writer_exited: std.atomic.Value(bool) = .init(false),
    /// Journal bytes written (by the writer) and read (by the compressor), all its files: what's
    /// left to finish is their difference, see bytesLeft.
    journal_written: std.atomic.Value(u64) = .init(0),
    journal_read: std.atomic.Value(u64) = .init(0),

    // The window's thread only.
    /// Tracks added, for unique file names and adding each source once.
    added: std.ArrayList(Added) = .empty,
    /// Not the source's id: a source has another track each time its capture starts.
    next_track_id: u32 = 1,

    // The writer only.
    /// The journal file being written.
    segment: win32.HANDLE,
    segment_index: u32 = 0,
    /// Its data area's size.
    segment_capacity: u64 = journal_initial_capacity,
    /// Bytes ever written to its data area: the next chunk goes there, modulo the capacity.
    segment_written: u64 = 0,
    /// The next chunk's journal_seq.
    journal_seq: u64 = 0,
    last_flush_qpc: u64 = 0,
    /// The journal on the disk, as progress encodes it: what a power cut leaves.
    flushed: u64 = 0,
    write_failed: bool = false,

    failures_lock: Lock = .{},
    /// One for each kind of problem the recording and each track has had. Room for all of them is
    /// reserved when the track is added (reserveFailures): reporting one never allocates.
    failures: std.ArrayList(Failure) = .empty,

    /// A failure (fail) or a problem (warn), see failure.
    pub const Failure = struct {
        /// The track (see sourceOf), or 0 for the recording as a whole.
        id: u32,
        problem: Problem,
        /// The track, or (id 0) the recording, stopped. Otherwise it's carrying on.
        stops: bool,
        /// How often it happened: `problem` is the last.
        count: u64 = 0,
        /// Not in events.log yet. Times are from the recording's start.
        unlogged: resample.Faults = .{},
        /// The user has seen it. The window's thread's.
        shown: bool = false,

        pub fn format(f: Failure, w: *std.Io.Writer) std.Io.Writer.Error!void {
            try w.print("{f}", .{f.problem});
            if (f.count > 1) try w.print(" ({d} times)", .{f.count});
        }
    };

    /// A track added to the recording: its file, and what it was recorded from.
    const Added = struct {
        /// The source recording to the file now, or last, and its track.
        source_id: u32,
        id: u32,
        file_name: []const u8,
        device_id: []const u8,
        /// What has to be the same for the file to carry on.
        format: Format,
        /// Its source is gone: the same device added again carries on in this file.
        closed: bool = false,

        /// Audio: its samples' format. Video: its picture's size, which is all an MP4's
        /// description has that can't change partway (an encoder starting again has its own
        /// SPS and PPS, which go in the stream: see mp4's avc3).
        const Format = union(enum) {
            audio: Input,
            video: struct { width: u32, height: u32 },
        };
    };

    fn allocator(r: *Recording) std.mem.Allocator {
        return if (builtin.mode == .debug) r.debug_allocator.allocator() else global_gpa;
    }

    /// Creates the recording's folder in `rec_dir` and starts its threads. Returns why it
    /// couldn't, for the user.
    pub fn create(hwnd: win32.HWND, rec_dir: []const u16) union(enum) { ok: *Recording, failed: bb.Message } {
        AudioPool.init();
        const stop_event = win32.CreateEventW(null, 1, 0, null) orelse
            return .{ .failed = .init("Couldn't create the recording's stop event, error {d}", .{@backingInt(win32.GetLastError())}) };
        const compressor_event = win32.CreateEventW(null, 0, 0, null) orelse {
            const err = win32.GetLastError();
            win32.closeHandle(stop_event);
            return .{ .failed = .init("Couldn't create the recording's compressor event, error {d}", .{@backingInt(err)}) };
        };
        const r = global_gpa.create(Recording) catch @panic("out of memory");
        r.* = .{
            // Set once there's a recording for the window to get messages about.
            .hwnd = null,
            .dir = undefined,
            .started = undefined,
            .start_qpc = qpc100ns(),
            .stop_event = stop_event,
            .compressor_event = compressor_event,
            .segment = undefined,
            .lock_file = undefined,
        };
        win32.GetLocalTime(&r.started);
        r.reserveFailures();
        const failed = r.start(hwnd, rec_dir) orelse return .{ .ok = r };
        win32.closeHandle(r.stop_event);
        win32.closeHandle(r.compressor_event);
        r.failures.deinit(r.allocator());
        if (builtin.mode == .debug and r.debug_allocator.deinit() == .leak) std.debug.panic("a recording that didn't start leaked memory", .{});
        global_gpa.destroy(r);
        return .{ .failed = failed };
    }

    /// Null once it's recording. Otherwise why it isn't, with its folder removed again.
    fn start(r: *Recording, hwnd: win32.HWND, rec_dir: []const u16) ?bb.Message {
        if (rec_dir.len + 1 + max_dir_name > max_dir)
            return .init("Couldn't start recording: the recordings folder's path is too long, {d} characters", .{rec_dir.len});
        var err: win32.WIN32_ERROR = undefined;
        r.dir = createDir(r.allocator(), rec_dir, r.started, &err) catch
            return .init("Couldn't create a folder for the recording, error {d}", .{@backingInt(err)});
        var message: bb.Message = blk: {
            r.lock_file = lockRecording(r.dir, &err) catch
                break :blk .init("Couldn't lock the recording's folder, error {d}", .{@backingInt(err)});
            const failed = r.startThreads(hwnd) orelse return null;
            // Deletes it.
            win32.closeHandle(r.lock_file);
            break :blk failed;
        };
        defer r.allocator().free(r.dir);
        const remove_err: ?win32.WIN32_ERROR = if (0 == win32.RemoveDirectoryW(r.dir)) win32.GetLastError() else null;
        for (r.failures.items) |f| message = .init("{s}. {f}", .{ message.slice(), f });
        if (remove_err) |e| message = .init("{s}. Removing its folder failed, error {d}", .{ message.slice(), @backingInt(e) });
        return message;
    }

    /// Null once they're running. Otherwise why they aren't, with the journal deleted again.
    fn startThreads(r: *Recording, hwnd: win32.HWND) ?bb.Message {
        var err: win32.WIN32_ERROR = undefined;
        r.segment = r.openSegment(0, journal_initial_capacity, 0, &err) catch
            return .init("Couldn't create the recording's journal, error {d}", .{@backingInt(err)});
        r.writer_thread = std.Thread.spawn(.{}, writerMain, .{r}) catch |e| {
            win32.closeHandle(r.segment);
            r.deleteJournalFile(0);
            return .init("Couldn't start the recording's writer thread: {t}", .{e});
        };
        r.compressor_thread = std.Thread.spawn(.{}, compressorMain, .{r}) catch |e| {
            r.stop();
            // It closes the journal.
            r.writer_thread.?.join();
            r.deleteJournalFile(0);
            return .init("Couldn't start the recording's compressor thread: {t}", .{e});
        };
        // Only now, or a message could outlive a recording that didn't start.
        r.failures_lock.lock();
        defer r.failures_lock.unlock();
        r.hwnd = hwnd;
        for (0..r.failures.items.len) |i| r.postFailure(hwnd, i);
        return null;
    }

    /// Journal bytes the compressor has yet to read: how much finishing the files has left
    /// (once the writer's done). From any thread.
    pub fn bytesLeft(r: *Recording) u64 {
        return r.journal_written.load(.monotonic) -| r.journal_read.load(.monotonic);
    }

    /// From the window's thread: a writer for a source's track, or null if the source was
    /// already added to this recording (each is recorded once), or its ring couldn't be had.
    pub fn addTrack(r: *Recording, source_id: u32, info: TrackInfo) ?*AudioPoolSource {
        for (r.added.items) |a| if (a.source_id == source_id and !a.closed) return null;
        const id = r.next_track_id;
        r.next_track_id += 1;
        r.reserveFailures();
        const gpa = r.allocator();
        const format: Added.Format = switch (info.media) {
            .audio => |a| .{ .audio = a.input },
            .video => |v| .{ .video = .{ .width = v.format.width, .height = v.format.height } },
        };
        // The same device with the same format, added again: the compressor carries its file
        // on, with silence (audio) or no frames (video) for the time it was gone.
        const file_name = for (r.added.items) |*a| {
            if (a.closed and std.mem.eql(u8, a.device_id, info.device_id) and std.meta.eql(a.format, format)) {
                a.source_id = source_id;
                a.id = id;
                a.closed = false;
                break a.file_name;
            }
        } else blk: {
            const name = r.uniqueFileName(info.device_name, switch (info.media) {
                .audio => ".flac",
                .video => ".mp4",
            });
            r.added.append(gpa, .{
                .source_id = source_id,
                .id = id,
                .file_name = name,
                .device_id = gpa.dupe(u8, info.device_id) catch @panic("out of memory"),
                .format = format,
            }) catch @panic("out of memory");
            break :blk name;
        };
        var err: win32.WIN32_ERROR = undefined;
        const ring = Ring.create(&r.pool, 0, &err) catch |e| {
            // Not started after all: the entry is free for the source to try again later, or
            // for the device's next track.
            for (r.added.items) |*a| if (a.id == id) {
                a.closed = true;
            };
            r.fail(id, ringProblem(e, err));
            return null;
        };
        const tw = gpa.create(AudioPoolSource) catch @panic("out of memory");
        tw.* = .{
            .recording = r,
            .id = id,
            .info = info,
            .device_name = gpa.dupe(u8, info.device_name) catch @panic("out of memory"),
            .file_name = file_name,
            .ring = ring,
            .writer_ring = ring,
            .ring_capacity = .init(ring.capacity()),
        };
        tw.info.device_name = tw.device_name;
        // The capture's, which may go before the writer writes it.
        tw.info.novideo = gpa.dupe(u8, info.novideo) catch @panic("out of memory");
        // The window's; only needed above.
        tw.info.device_id = "";
        r.pool.sources_lock.lock();
        defer r.pool.sources_lock.unlock();
        r.pool.sources.append(gpa, tw) catch @panic("out of memory");
        return tw;
    }

    /// From the window's thread, after every track was closed: the writer finishes the
    /// journal and exits. The compressor carries on until the files are complete, then posts
    /// finished_msg.
    pub fn stop(r: *Recording) void {
        r.stopping.store(true, .release);
        if (0 == win32.SetEvent(r.stop_event)) win32.panicWin32("SetEvent", win32.GetLastError());
    }

    /// From the window's thread, after finished_msg (or to wait for it). `checkLeaks` checks
    /// the recording's allocator in debug builds.
    pub fn destroy(r: *Recording, comptime checkLeaks: fn (*DebugAllocator) void) void {
        // The compressor joins the writer before it finishes.
        r.compressor_thread.join();
        win32.closeHandle(r.lock_file);
        win32.closeHandle(r.stop_event);
        win32.closeHandle(r.compressor_event);
        const gpa = r.allocator();
        r.pool.deinit(gpa);
        for (r.added.items) |a| {
            gpa.free(a.file_name);
            gpa.free(a.device_id);
        }
        r.added.deinit(gpa);
        r.failures.deinit(gpa);
        gpa.free(r.dir);
        if (builtin.mode == .debug) checkLeaks(&r.debug_allocator);
        global_gpa.destroy(r);
    }

    /// From the window's thread: the failures the user hasn't seen, a line each, which count as
    /// seen from now on.
    pub fn writeUnshown(r: *Recording, w: *std.Io.Writer) error{WriteFailed}!void {
        r.failures_lock.lock();
        defer r.failures_lock.unlock();
        var first = true;
        for (r.failures.items) |*f| {
            if (f.shown) continue;
            f.shown = true;
            if (!first) try w.writeAll("\r\n");
            first = false;
            for (r.added.items) |a| if (a.id == f.id) try w.print("{s}: ", .{a.file_name});
            try w.print("{f}", .{f});
        }
    }

    /// From the window's thread: which source a track records, or last did. Null if its file has
    /// another track now.
    pub fn sourceOf(r: *const Recording, track_id: u32) ?u32 {
        return for (r.added.items) |a| {
            if (a.id == track_id) break a.source_id;
        } else null;
    }

    pub fn setShown(r: *Recording, index: usize) void {
        r.failures_lock.lock();
        defer r.failures_lock.unlock();
        r.failures.items[index].shown = true;
    }

    /// The one a failed_msg is about, for the window's thread.
    pub fn failure(r: *Recording, index: usize) Failure {
        r.failures_lock.lock();
        defer r.failures_lock.unlock();
        return r.failures.items[index];
    }

    /// Something stopped: the track (or with id 0, the recording).
    fn fail(r: *Recording, id: u32, problem: Problem) void {
        r.report(.{ .id = id, .problem = problem, .stops = true });
    }

    /// A problem with the recording that stops nothing.
    fn warn(r: *Recording, problem: Problem) void {
        r.report(.{ .id = 0, .problem = problem, .stops = false });
    }

    /// Room for another track's, or the recording's.
    fn reserveFailures(r: *Recording) void {
        r.failures_lock.lock();
        defer r.failures_lock.unlock();
        r.failures.ensureTotalCapacityPrecise(r.allocator(), r.failures.capacity + problem_kinds) catch @panic("out of memory");
    }

    fn report(r: *Recording, f: Failure) void {
        r.failures_lock.lock();
        defer r.failures_lock.unlock();
        const index = for (r.failures.items, 0..) |*old, i| {
            if (old.id == f.id and sameKind(old.problem, f.problem)) break i;
        } else blk: {
            // Its tracks come from the journal, not addTrack.
            if (r.recovering) r.failures.ensureUnusedCapacity(r.allocator(), 1) catch @panic("out of memory");
            r.failures.appendAssumeCapacity(f);
            break :blk r.failures.items.len - 1;
        };
        const reported = &r.failures.items[index];
        reported.problem = f.problem;
        reported.count += 1;
        reported.unlogged.add(qpc100ns() -| r.start_qpc, 1);
        reported.shown = false;
        if (r.hwnd) |hwnd| r.postFailure(hwnd, index);
    }

    fn postFailure(r: *Recording, hwnd: win32.HWND, index: usize) void {
        // Which recording: there may be one being finished besides the one being recorded.
        if (0 == win32.PostMessageW(hwnd, failed_msg, index, @bitCast(@intFromPtr(r))))
            win32.panicWin32("PostMessage(recording failed)", win32.GetLastError());
    }

    /// The source's name made safe for a file name, with `ext` (".flac", ".mp4"), unique in
    /// the recording. Allocated.
    fn uniqueFileName(r: *Recording, name: []const u8, ext: []const u8) []const u8 {
        var safe_buf: [128]u8 = undefined;
        const suffix_max = " (4294967295).flac".len;
        const cut = bb.truncateUtf8(name, @min(safe_buf.len, max_path - r.dir.len - 1 - suffix_max));
        for (safe_buf[0..cut.len], cut) |*o, ch| o.* = switch (ch) {
            0...31, '<', '>', ':', '"', '/', '\\', '|', '?', '*' => '_',
            else => ch,
        };
        // Windows drops trailing dots and spaces from file names.
        const base = std.mem.trimEnd(u8, safe_buf[0..cut.len], ". ");
        var n: u32 = 1;
        while (true) : (n += 1) {
            var candidate_buf: [safe_buf.len + suffix_max]u8 = undefined;
            const candidate = if (n == 1)
                std.fmt.bufPrint(&candidate_buf, "{s}{s}", .{ base, ext }) catch unreachable
            else
                std.fmt.bufPrint(&candidate_buf, "{s} ({d}){s}", .{ base, n, ext }) catch unreachable;
            const taken = for (r.added.items) |a| {
                if (std.ascii.eqlIgnoreCase(a.file_name, candidate)) break true;
            } else false;
            if (!taken) return r.allocator().dupe(u8, candidate) catch @panic("out of memory");
        }
    }

    fn segmentPath(r: *Recording, buf: *PathBuf, index: u32) [:0]const u16 {
        var name_buf: [32]u8 = undefined;
        return joinPath(buf, r.dir, std.fmt.bufPrint(&name_buf, "journal-{d:0>6}.bbj", .{index}) catch unreachable);
    }

    /// Creates journal file `index` with its header, its data area allocated up front: the
    /// file doesn't grow (or fragment) as it's written.
    fn openSegment(r: *Recording, index: u32, capacity: u64, first_seq: u64, err: *win32.WIN32_ERROR) error{Failed}!win32.HANDLE {
        var path_buf: PathBuf = undefined;
        const path = r.segmentPath(&path_buf, index);
        // Shared for the compressor to read and delete.
        const h = win32.CreateFileW(path, .{ .FILE_WRITE_DATA = 1 }, .{ .READ = 1, .WRITE = 1, .DELETE = 1 }, null, .CREATE_NEW, .{ .FILE_ATTRIBUTE_NORMAL = 1 }, null);
        if (h == win32.INVALID_HANDLE_VALUE) {
            err.* = win32.GetLastError();
            return error.Failed;
        }
        errdefer {
            win32.closeHandle(h);
            r.deleteJournalFile(index);
        }
        const header: journal.FileHeader = .{
            .index = index,
            .capacity = capacity,
            .first_seq = first_seq,
            .start_qpc = r.start_qpc,
            .started = timeWords(r.started),
        };
        if (!writeAt(h, 0, std.mem.asBytes(&header)) or
            0 == win32.SetFilePointerEx(h, .{ .QuadPart = @intCast(journal.FileHeader.data_start + capacity) }, null, win32.FILE_BEGIN) or
            0 == win32.SetEndOfFile(h))
        {
            err.* = win32.GetLastError();
            return error.Failed;
        }
        return h;
    }

    /// Deletes journal file `index`, if it's there. One that can't be is reported: a recovery
    /// can tidy it up later.
    fn deleteJournalFile(r: *Recording, index: u32) void {
        var path_buf: PathBuf = undefined;
        if (0 == win32.DeleteFileW(r.segmentPath(&path_buf, index))) switch (win32.GetLastError()) {
            .ERROR_FILE_NOT_FOUND => {},
            else => |err| r.warn(.{ .delete_file = .{ .file = .{ .journal = index }, .err = @backingInt(err) } }),
        };
    }
};

/// A source being recorded, one of AudioPool.sources: audio, or encoded video. The capture thread pushes packets (push) or frames (pushVideo) into its ring;
/// the writer takes them from the ring it's reading (writer_ring, which trails `ring` while an
/// outgrown ring is drained). Closed from the window's thread, then finished and freed by the
/// writer.
pub const AudioPoolSource = struct {
    recording: *Recording,
    id: u32,
    info: TrackInfo,
    device_name: []const u8,
    file_name: []const u8,
    /// The ring the source writes to. The capture thread only.
    ring: *Ring,
    /// `ring`'s capacity, for the window's thread (debug info).
    ring_capacity: std.atomic.Value(usize),
    failed: bool = false,
    /// The ring the writer reads from. The writer only.
    writer_ring: *Ring,
    /// Set when the capture no longer pushes: the writer drains the ring, ends the track and
    /// frees it.
    closed: std.atomic.Value(bool) = .init(false),
    /// Set before `closed` (see close).
    close_reason: CloseReason = undefined,
    // The writer only.
    started: bool = false,
    seq: u32 = 0,

    /// From the capture thread: a packet of `frames` frames, `bytes` in Input's format, or null
    /// for silence. `device_position`, `qpc` and `flags` (silent aside) are from GetBuffer.
    pub fn push(tw: *AudioPoolSource, bytes: ?[]const u8, frames: u32, device_position: u64, qpc: u64, flags: journal.RecordFlags) void {
        std.debug.assert(tw.info.media == .audio);
        tw.pushRecord(.{
            .frames = frames,
            .flags = .{ .silent = bytes == null, .timestamp_error = flags.timestamp_error, .discontinuity = flags.discontinuity },
            .len = if (bytes) |b| @intCast(b.len) else 0,
            .first_frame = device_position,
            .capture_qpc = qpc,
        }, if (bytes) |b| &.{b} else &.{});
    }

    /// From the capture thread: an encoded frame (H.264, Annex B: `parameter_sets`, if any,
    /// then `bytes`), the `number`th the encoder gave since the capture started, shown at
    /// `qpc` and decoded at `frame.decode_qpc` (100ns units).
    pub fn pushVideo(tw: *AudioPoolSource, parameter_sets: []const u8, bytes: []const u8, number: u64, qpc: u64, frame: journal.VideoFrame, keyframe: bool) void {
        std.debug.assert(tw.info.media == .video);
        tw.pushRecord(.{
            .frames = 1,
            .flags = .{ .keyframe = keyframe },
            .len = @intCast(@sizeOf(journal.VideoFrame) + parameter_sets.len + bytes.len),
            .first_frame = number,
            .capture_qpc = qpc,
        }, &.{ std.mem.asBytes(&frame), parameter_sets, bytes });
    }

    /// `record`, then `parts` one after another (record.len bytes of them).
    fn pushRecord(tw: *AudioPoolSource, record: journal.Record, parts: []const []const u8) void {
        if (tw.failed) return;
        const len = record.len;
        const need = @sizeOf(journal.Record) + len;
        var ring = tw.ring;
        var written = ring.written.raw;
        if (ring.capacity() - (written - ring.read.load(.acquire)) < need) {
            // The writer is behind: a ring twice the size (or more, until the record fits),
            // linked after this one for the writer to carry on with.
            var class = ring.class + 1;
            while (class < AudioPool.class_count and AudioPool.classSize(class) - Ring.header_size < need) class += 1;
            var err: win32.WIN32_ERROR = undefined;
            const bigger = if (class < AudioPool.class_count) Ring.create(&tw.recording.pool, class, &err) else error.AtLimit;
            ring = bigger catch |e| {
                tw.failed = true;
                tw.recording.fail(tw.id, ringProblem(e, err));
                return;
            };
            tw.ring.next.store(ring, .release);
            tw.ring = ring;
            tw.ring_capacity.store(ring.capacity(), .monotonic);
            written = 0;
        }
        ring.copyIn(written, std.mem.asBytes(&record));
        var at = written + @sizeOf(journal.Record);
        for (parts) |part| {
            ring.copyIn(at, part);
            at += part.len;
        }
        std.debug.assert(at == written + need);
        ring.written.store(written + need, .release);
    }

    /// From the window's thread (debug info): the ring's size and the audio it holds.
    pub fn buffer(tw: *AudioPoolSource) bb.Buffer {
        const capacity = tw.ring_capacity.load(.monotonic);
        const per_second: u64 = switch (tw.info.media) {
            .audio => |a| @as(u64, a.input.rate) * a.input.block_align,
            // At the encoder's target rate.
            .video => |v| @max(1, v.bitrate / 8),
        };
        // The allocation's size; the audio it holds is less its header.
        return .{ .bytes = capacity + Ring.header_size, .ms = @intCast(capacity * 1000 / per_second) };
    }

    /// From the window's thread, after the capture stopped pushing, saying why: its source is
    /// gone (removed, or failed), or the recording is ending. The writer ends the track and
    /// frees the writer: don't use it after this.
    pub fn close(tw: *AudioPoolSource, why: CloseReason) void {
        for (tw.recording.added.items) |*a| if (a.id == tw.id) {
            a.closed = true;
        };
        tw.close_reason = why;
        tw.closed.store(true, .release);
    }

    pub const CloseReason = union(enum) { removed, failed: bb.Message, recording_end };
};

fn ringProblem(e: AudioPool.Error, err: win32.WIN32_ERROR) Problem {
    return switch (e) {
        error.AtLimit => .disk_too_slow,
        error.Failed => .{ .ring_alloc = @backingInt(err) },
    };
}

/// The calling thread's priority, and room to report a stack overflow. If either fails the
/// window stops the recording, and what's recorded until then is still finished.
fn setUpThread(r: *Recording, priority: win32.THREAD_PRIORITY) void {
    var guarantee: u32 = wintrace.stack_guarantee;
    if (0 == wintrace.SetThreadStackGuarantee(&guarantee))
        r.fail(0, .{ .thread_setup = .{ .function = "SetThreadStackGuarantee", .err = @backingInt(win32.GetLastError()) } });
    if (0 == win32.SetThreadPriority(win32.GetCurrentThread(), priority))
        r.fail(0, .{ .thread_setup = .{ .function = "SetThreadPriority", .err = @backingInt(win32.GetLastError()) } });
}

// ---------------------------------------------------------------------------
// Writer
// ---------------------------------------------------------------------------

fn writerMain(r: *Recording) void {
    // Above whatever else is busy (a game's threads): if this falls behind, the capture rings
    // fill and audio is lost. It mostly waits on the disk, so it costs little. Still below
    // the capture threads (MMCSS), which must never wait for it.
    setUpThread(r, win32.THREAD_PRIORITY_HIGHEST);
    r.last_flush_qpc = qpc100ns();
    const gpa = r.allocator();
    // The sources, copied out of the pool's list each pass: the disk work is done without its
    // lock, so the window adding a track never waits on the disk (a write, or a new journal
    // file being made). Only this thread removes and frees sources, so the copies stay good.
    var sources: std.ArrayList(*AudioPoolSource) = .empty;
    defer sources.deinit(gpa);
    while (true) {
        // Read before draining: stop comes after every track was closed, so once it's seen,
        // this pass finishes every track.
        const stopping = r.stopping.load(.acquire);
        var wrote = false;
        {
            r.pool.sources_lock.lock();
            defer r.pool.sources_lock.unlock();
            sources.clearRetainingCapacity();
            sources.appendSlice(gpa, r.pool.sources.items) catch @panic("out of memory");
        }
        for (sources.items) |tw| {
            // Read before draining: once closed, nothing more comes.
            const closed = tw.closed.load(.acquire);
            if (!tw.started) {
                writeTrackStart(r, tw);
                tw.started = true;
                wrote = true;
            }
            wrote = drain(r, tw) or wrote;
            if (closed) {
                const why = switch (tw.close_reason) {
                    .removed => "Removed",
                    .failed => |*message| message.slice(),
                    .recording_end => "",
                };
                writeChunk(r, .{ .len = @intCast(why.len), .track = tw.id, .seq = tw.seq, .kind = .track_end, .flags = .{ .recording_end = tw.close_reason == .recording_end }, .capture_qpc = qpc100ns() }, &.{why});
                {
                    r.pool.sources_lock.lock();
                    defer r.pool.sources_lock.unlock();
                    const i = std.mem.indexOfScalar(*AudioPoolSource, r.pool.sources.items, tw).?;
                    _ = r.pool.sources.orderedRemove(i);
                }
                tw.writer_ring.destroy(&r.pool);
                gpa.free(tw.device_name);
                gpa.free(tw.info.novideo);
                gpa.destroy(tw);
                wrote = true;
            }
        }
        if (stopping) {
            if (std.debug.runtime_safety) {
                r.pool.sources_lock.lock();
                defer r.pool.sources_lock.unlock();
                std.debug.assert(r.pool.sources.items.len == 0);
            }
            writeChunk(r, .{ .len = 0, .track = 0, .seq = 0, .kind = .recording_end, .capture_qpc = qpc100ns() }, &.{});
            wrote = true;
        }
        if (wrote) {
            if (0 == win32.SetEvent(r.compressor_event)) win32.panicWin32("SetEvent", win32.GetLastError());
        }
        const now = qpc100ns();
        if (stopping or now -| r.last_flush_qpc >= flush_interval_hns) {
            r.last_flush_qpc = now;
            flushSegment(r);
        }
        if (stopping) break;
        switch (@backingInt(win32.WaitForSingleObject(r.stop_event, write_interval_ms))) {
            0, @backingInt(win32.WAIT_TIMEOUT) => {},
            else => win32.panicWin32("WaitForSingleObject", win32.GetLastError()),
        }
    }
    win32.closeHandle(r.segment);
    r.writer_exited.store(true, .release);
    if (0 == win32.SetEvent(r.compressor_event)) win32.panicWin32("SetEvent", win32.GetLastError());
}

fn writeTrackStart(r: *Recording, tw: *AudioPoolSource) void {
    const info = &tw.info;
    const name = bb.truncateUtf8(info.device_name, max_device_name);
    switch (info.media) {
        .audio => |a| {
            const df = a.device_format;
            const start: journal.TrackStart = .{
                .sample = switch (a.input.sample) {
                    .f32 => .f32,
                    .i16 => .i16,
                    .i24 => .i24,
                    .i32 => .i32,
                },
                .channels = a.input.channels,
                .block_align = a.input.block_align,
                .rate = a.input.rate,
                .device_format_known = @intFromBool(df != null),
                .device_sample = if (df) |d| @backingInt(d.sample) else 0,
                .device_bits = if (df) |d| d.bits else 0,
                .device_rate = if (df) |d| d.rate else 0,
                .device_channels = if (df) |d| d.channels else 0,
                .raw = @intFromBool(a.raw),
                .device_name_len = @intCast(name.len),
                .file_name_len = @intCast(tw.file_name.len),
            };
            writeStartChunk(r, tw, .track_start, &.{ std.mem.asBytes(&start), name, tw.file_name });
        },
        .video => |*v| {
            const encoder_name = v.encoder();
            const start: journal.VideoTrackStart = .{
                .codec = .h264,
                .hardware = @intFromBool(v.path != .software),
                .color = info.color,
                .source = info.video_source,
                .width = v.format.width,
                .height = v.format.height,
                .fps_num = v.format.fps_num,
                .fps_den = v.format.fps_den,
                .bitrate = v.bitrate,
                .device_name_len = @intCast(name.len),
                .file_name_len = @intCast(tw.file_name.len),
                .encoder_name_len = @intCast(encoder_name.len),
                .novideo_len = @intCast(info.novideo.len),
            };
            writeStartChunk(r, tw, .video_track_start, &.{ std.mem.asBytes(&start), name, tw.file_name, encoder_name, info.novideo });
        },
    }
}

fn writeStartChunk(r: *Recording, tw: *AudioPoolSource, kind: journal.Kind, payload: []const []const u8) void {
    var len: u32 = 0;
    for (payload) |p| len += @intCast(p.len);
    writeChunk(r, .{ .len = len, .track = tw.id, .seq = tw.seq, .kind = kind, .capture_qpc = qpc100ns() }, payload);
    tw.seq += 1;
}

/// Writes the track's new records to the journal, in chunks of whole records, and moves past
/// outgrown rings. Returns whether it wrote anything.
fn drain(r: *Recording, tw: *AudioPoolSource) bool {
    var wrote = false;
    while (true) {
        const ring = tw.writer_ring;
        // `next` before `written`: if the source moved on, everything it wrote here is seen.
        const next = ring.next.load(.acquire);
        const written = ring.written.load(.acquire);
        var read = ring.read.raw;
        while (read < written) {
            // As many whole records as fit in a chunk (at least one).
            var end = read;
            var frames: u64 = 0;
            var first: journal.Record = undefined;
            while (end < written) {
                var record: journal.Record = undefined;
                ring.copyOut(end, std.mem.asBytes(&record));
                const len = @sizeOf(journal.Record) + record.len;
                if (end > read and end - read + len > chunk_max_bytes) break;
                if (end == read) first = record;
                frames += record.frames;
                end += len;
            }
            const p = ring.pieces(read, @intCast(end - read));
            writeChunk(r, .{
                .len = @intCast(end - read),
                .track = tw.id,
                .seq = tw.seq,
                .kind = switch (tw.info.media) {
                    .audio => .audio,
                    .video => .video,
                },
                .frames = @intCast(frames),
                .first_frame = first.first_frame,
                .capture_qpc = first.capture_qpc,
            }, &p);
            tw.seq += 1;
            read = end;
            ring.read.store(read, .release);
            wrote = true;
        }
        const outgrown = next orelse return wrote;
        ring.destroy(&r.pool);
        tw.writer_ring = outgrown;
    }
}

/// Writes a chunk (`header` and its payload pieces) to the journal: wrapping around the data
/// area, or continuing in a new file twice the size when it would overwrite what the
/// compressor hasn't read.
fn writeChunk(r: *Recording, header: journal.Header, payload: []const []const u8) void {
    if (r.write_failed) return;
    const size = header.size();
    while (true) {
        // The chunk doesn't straddle the end: padding takes the rest first if it doesn't fit.
        const at = r.segment_written % r.segment_capacity;
        const pad = if (at + size > r.segment_capacity) r.segment_capacity - at else 0;
        // And room is kept after it to end the file with, should the next chunk not fit.
        if (pad + size + @sizeOf(journal.Header) <= freeSpace(r)) {
            if (pad > 0) writeRaw(r, .{ .len = @intCast(pad - @sizeOf(journal.Header)), .track = 0, .seq = 0, .kind = .padding }, &.{});
            break;
        }
        if (!nextSegment(r, size)) return;
    }
    writeRaw(r, header, payload);
}

/// The data area the compressor is done with, so free to write.
fn freeSpace(r: *Recording) u64 {
    const compressor = r.compressor_progress.load(.acquire);
    // Still on an older file, it hasn't read this one at all.
    const read = if (compressor >> 40 == r.segment_index) compressor & ((1 << 40) - 1) else 0;
    return r.segment_capacity - (r.segment_written - read);
}

/// Ends the journal file and continues in a new one at least twice the size. Returns false if
/// that failed (reported).
fn nextSegment(r: *Recording, need: u64) bool {
    var capacity = r.segment_capacity * 2;
    while (capacity < need + 2 * @sizeOf(journal.Header)) capacity *= 2;
    var err: win32.WIN32_ERROR = undefined;
    // Made before this file's segment_end, which sends the compressor to it.
    const next = r.openSegment(r.segment_index + 1, capacity, r.journal_seq + 1, &err) catch {
        // What's written still goes in the files.
        flushSegment(r);
        r.write_failed = true;
        r.fail(0, switch (err) {
            .ERROR_DISK_FULL, .ERROR_HANDLE_DISK_FULL => .disk_full,
            else => .{ .next_journal = @backingInt(err) },
        });
        return false;
    };
    writeRaw(r, .{ .len = 0, .track = 0, .seq = 0, .kind = .segment_end }, &.{});
    flushSegment(r);
    if (r.write_failed) {
        win32.closeHandle(next);
        r.deleteJournalFile(r.segment_index + 1);
        return false;
    }
    win32.closeHandle(r.segment);
    r.segment = next;
    r.segment_index += 1;
    r.segment_capacity = capacity;
    r.segment_written = 0;
    // The file has its segment_end before progress shows the next file: the compressor reads
    // up to it, then moves on.
    r.progress.store(@as(u64, r.segment_index) << 40, .release);
    return true;
}

/// Writes a chunk at the write position, which the caller made room for.
fn writeRaw(r: *Recording, header: journal.Header, payload: []const []const u8) void {
    if (r.write_failed) return;
    defer if (!r.write_failed) {
        _ = r.journal_written.fetchAdd(header.size(), .monotonic);
    };
    var h = header;
    h.journal_seq = r.journal_seq;
    h.write_qpc = qpc100ns();
    h.crc = h.computeCrc(payload);
    var offset = journal.FileHeader.data_start + r.segment_written % r.segment_capacity;
    var ok = writeAt(r.segment, offset, std.mem.asBytes(&h));
    offset += @sizeOf(journal.Header);
    for (payload) |piece| {
        ok = ok and writeAt(r.segment, offset, piece);
        offset += piece.len;
    }
    if (!ok) {
        r.write_failed = true;
        switch (win32.GetLastError()) {
            .ERROR_DISK_FULL, .ERROR_HANDLE_DISK_FULL => r.fail(0, .disk_full),
            else => |err| r.fail(0, .{ .journal_write = @backingInt(err) }),
        }
        return;
    }
    r.journal_seq += 1;
    r.segment_written += h.size();
}

/// Writes all of `bytes` at `offset`. Returns false on failure, GetLastError says why.
fn writeAt(file: win32.HANDLE, offset: u64, bytes: []const u8) bool {
    var done: usize = 0;
    while (done < bytes.len) {
        var ov: win32.OVERLAPPED = std.mem.zeroes(win32.OVERLAPPED);
        const at = offset + done;
        ov.Anonymous.Anonymous.Offset = @truncate(at);
        ov.Anonymous.Anonymous.OffsetHigh = @truncate(at >> 32);
        var n: u32 = undefined;
        if (0 == win32.WriteFile(file, bytes[done..].ptr, @intCast(bytes.len - done), &n, &ov)) return false;
        done += n;
    }
    return true;
}

/// A std.Io.Writer that writes to a file handle at its file pointer, through the caller's
/// buffer: to batch the checkpoint's many small pieces into few writes. When a write fails, `err` says why (GetLastError).
///
/// Windows has no writev for ordinary files (WriteFileGather needs unbuffered, overlapped
/// handles and whole aligned pages), so the buffer is what keeps kernel calls few: drain
/// writes out the buffer and puts what it was given back in it, writing directly only what's
/// bigger than the whole buffer. Sized past the output, everything goes in one WriteFile.
const HandleWriter = struct {
    handle: win32.HANDLE,
    err: ?win32.WIN32_ERROR = null,
    /// Of everything written, if asked for (the checkpoint's: see initCrc).
    crc: ?std.hash.Crc32 = null,
    interface: std.Io.Writer,

    fn init(handle: win32.HANDLE, buffer: []u8) HandleWriter {
        return .{ .handle = handle, .interface = .{ .vtable = &.{ .drain = drainBuffer }, .buffer = buffer } };
    }

    /// One that keeps a CRC-32 of all it writes.
    fn initCrc(handle: win32.HANDLE, buffer: []u8) HandleWriter {
        var hw: HandleWriter = .init(handle, buffer);
        hw.crc = .init();
        return hw;
    }

    fn drainBuffer(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const hw: *HandleWriter = @alignCast(@fieldParentPtr("interface", w));
        var n: usize = 0;
        for (data[0 .. data.len - 1]) |d| {
            try hw.put(d);
            n += d.len;
        }
        const last = data[data.len - 1];
        for (0..splat) |_| {
            try hw.put(last);
            n += last.len;
        }
        // flush (data is one empty slice): out with what's buffered.
        if (n == 0) {
            try hw.writeAll(w.buffered());
            w.end = 0;
        }
        return n;
    }

    /// Into the buffer, writing it out first if it won't fit; straight to the file if it's
    /// bigger than the whole buffer.
    fn put(hw: *HandleWriter, bytes: []const u8) std.Io.Writer.Error!void {
        const w = &hw.interface;
        if (bytes.len > w.buffer.len - w.end) {
            try hw.writeAll(w.buffered());
            w.end = 0;
        }
        if (bytes.len > w.buffer.len) return hw.writeAll(bytes);
        @memcpy(w.buffer[w.end..][0..bytes.len], bytes);
        w.end += bytes.len;
    }

    fn writeAll(hw: *HandleWriter, bytes: []const u8) std.Io.Writer.Error!void {
        var done: usize = 0;
        while (done < bytes.len) {
            var n: u32 = undefined;
            const len: u32 = @intCast(@min(bytes.len - done, std.math.maxInt(u32)));
            if (0 == win32.WriteFile(hw.handle, bytes[done..].ptr, len, &n, null)) {
                hw.err = win32.GetLastError();
                return error.WriteFailed;
            }
            if (hw.crc) |*crc| crc.update(bytes[done..][0..n]);
            done += n;
        }
    }
};

/// Flushes the journal file to the disk, then lets the compressor have what was written:
/// only now can its checkpoints depend on it (see Recording.progress).
fn flushSegment(r: *Recording) void {
    if (r.write_failed) return;
    if (0 == win32.FlushFileBuffers(r.segment)) {
        r.write_failed = true;
        r.fail(0, .{ .journal_flush = @backingInt(win32.GetLastError()) });
        return;
    }
    r.flushed = @as(u64, r.segment_index) << 40 | r.segment_written;
    r.progress.store(r.flushed, .release);
}

// ---------------------------------------------------------------------------
// Compressor
// ---------------------------------------------------------------------------

/// One track's final file, being written by the compressor.
const OutTrack = struct {
    id: u32,
    start: journal.TrackStart,
    device_name: []const u8,
    file_name: []const u8,
    file: ?win32.HANDLE,
    encoder: *flac.Encoder,
    /// One block of 24-bit samples being collected for the encoder.
    samples: []i32,
    staged: usize = 0,
    out: []u8,
    out_len: usize = 0,
    /// Bytes written to the file so far.
    file_len: u64 = 0,
    /// Puts the device's audio on the recording's timeline, correcting its clock's drift.
    aligner: resample.Aligner,
    /// When its first frame with a good timestamp was captured (0: none yet).
    first_frame_qpc: u64 = 0,
    /// Output samples past full scale, clamped (the resampling filter can overshoot a
    /// little on audio already at full scale).
    clipped_samples: u64 = 0,
    /// Float samples that weren't numbers (NaN, infinite): silenced.
    invalid_samples: u64 = 0,
    /// When its last packet with a good time was captured: 100ns units from the recording's start.
    received_time: u64 = 0,
    /// Faults in what the device gave that aren't in events.log yet (see logFaults).
    received_faults: ReceivedFaults = .{},
    failure: ?FileProblem = null,
    /// Its source is gone (for now: it may be added again, see startTrack). The file stays
    /// open until the recording ends, then is padded with silence to its end.
    ended: bool = false,

    /// Where its file is up to: 100ns units from the recording's start.
    fn writtenTime(t: *const OutTrack) u64 {
        return t.frameTime(t.aligner.written);
    }

    fn frameTime(t: *const OutTrack, frame: u64) u64 {
        return @intCast(@as(u128, frame) * 10_000_000 / t.start.rate);
    }

    fn inTime(t: *const OutTrack, corrections: resample.Faults) resample.Faults {
        return .{ .count = corrections.count, .first = t.frameTime(corrections.first), .last = t.frameTime(corrections.last) };
    }

    /// When is in 100ns units from the recording's start.
    const ReceivedFaults = struct {
        restarts: resample.Faults = .{},
        discontinuities: resample.Faults = .{},
        timestamp_errors: resample.Faults = .{},
        invalid_samples: resample.Faults = .{},
    };
};

/// Where the aligner's output goes: 24-bit samples into the track's encoder.
const TrackSink = struct {
    c: *Compressor,
    t: *OutTrack,

    pub fn write(s: TrackSink, frames: []const f32) void {
        const t = s.t;
        const block_samples = flac.block_size * @as(usize, t.start.channels);
        var rest = frames;
        while (rest.len > 0) {
            const n = @min(rest.len, block_samples - t.staged);
            for (t.samples[t.staged..][0..n], rest[0..n]) |*o, v| {
                const x = @round(v * 8388608.0);
                const clamped = std.math.clamp(x, -8388608.0, 8388607.0);
                if (clamped != x) t.clipped_samples += 1;
                o.* = @intFromFloat(clamped);
            }
            t.staged += n;
            rest = rest[n..];
            if (t.staged == block_samples) encodeStaged(s.c, t);
        }
    }
};

const write_buffer_len = 1 << 20;

/// A video track's final file (fragmented MP4), being written by the compressor. Frames go
/// straight to its muxer: there's no aligner, each frame keeps its capture time. Fragments
/// start at keyframes, whenever checkpoints come, so the same journal always makes the same
/// file: a checkpoint saves the muxer as it was when the pending fragment started, and where in
/// the journal that fragment's first frame is; recovery adds its frames again from there (as
/// the aligners' queued packets are read again, see refillChunk).
const VideoOut = struct {
    id: u32,
    start: journal.VideoTrackStart,
    device_name: []const u8,
    file_name: []const u8,
    encoder_name: []const u8,
    /// What its file shows while its webcam is gone (journal.VideoTrackStart): the muxer's.
    novideo: []const u8,
    phase: Phase = .unopened,
    /// Buffers writes to the file: its handle is the file's while it's open. Its buffer is
    /// allocated with the track. All of it is on the disk after a checkpoint's flush.
    writer: HandleWriter,
    muxer: Muxer,
    counts: Counts = .{},
    /// Dropped frames that aren't in events.log yet.
    drops: resample.Faults = .{},
    /// Recovering: the checkpoint's pending fragment, its frames to be added again from the
    /// journal before where the checkpoint was (see refillVideo): from frame `number`,
    /// `frames` of them.
    replay: ?struct { number: u64, frames: u32 } = null,
    /// Recovering: it was paused when checkpointed, so it's reopened paused.
    restore_paused: bool = false,

    const Muxer = mp4.Muxer(FrameStart);

    /// A frame's place in the journal, and the track's counts before it: the pending
    /// fragment's first frame's is where a checkpoint has recovery make it again from.
    const FrameStart = struct { place: JournalPlace, number: u64, counts: Counts };

    const Phase = union(enum) {
        /// Not open yet: being created, or recovering, restored from the checkpoint until
        /// loadCheckpoint (once it's verified) reopens it.
        unopened,
        /// Being written: writer.handle is its file.
        open,
        /// Its webcam is gone for now: its frames so far are in its file (Muxer.pause), which
        /// stays open for the same webcam added again (startVideo), finished at the
        /// recording's end.
        paused,
        /// Finished and closed, at the recording's end.
        ended,
        /// Stopped, the recording carrying on: closed as far as it got.
        failed: FileProblem,
    };

    const Counts = struct {
        /// Frames the encoder refused (it was busy), and frames shown before the recording
        /// started (not kept).
        dropped_frames: u64 = 0,
        early_frames: u64 = 0,
        /// The lowest frame number the next may have, null before the first.
        next_number: ?u64 = null,
        /// The last frame's VideoFrame.refused, null before the first.
        refused: ?u64 = null,
    };

    /// Its file, while it's open.
    fn file(t: *const VideoOut) ?win32.HANDLE {
        return switch (t.phase) {
            .open, .paused => t.writer.handle,
            .unopened, .ended, .failed => null,
        };
    }

    /// When the webcam's picture in the file ends, and what to log if nothing follows it for long.
    fn shownTo(t: *const VideoOut) struct { []const u8, ?u64 } {
        return switch (t.muxer.state) {
            .waiting => .{ "No video", 0 },
            .started => |s| if (s.rebase) .{ "No video", s.gap } else .{ "No new frame", s.last_time + t.muxer.nominal_duration },
        };
    }

    fn minMissing(t: *const VideoOut) u64 {
        return switch (t.start.source) {
            .webcam => min_missing,
            .screen => 10_000_000 + min_missing,
            _ => unreachable, // see checkVideoTrackStart
        };
    }
};

const video_write_buffer_len = 64 * 1024;
/// 18 hours of keyframes, one every 2 seconds, before any are left out (see mp4.SeekPoints).
const seek_points_len = 32 * 1024;

const Compressor = struct {
    recording: *Recording,
    /// The journal file being read.
    segment_index: u32 = 0,
    segment: win32.HANDLE = undefined,
    /// Its data area's size.
    capacity: u64 = 0,
    /// Bytes ever read from its data area.
    offset: u64 = 0,
    /// The next chunk's journal_seq.
    next_seq: u64 = 0,
    /// Its segment_end was read: the journal continues in the next file.
    segment_ended: bool = false,
    segment_open: bool = false,
    last_checkpoint_qpc: u64 = 0,
    /// When the recording ended, from recording_end: every track is padded to it.
    end_qpc: ?u64 = null,
    /// The last checkpoint failed (reported once, see checkpoint).
    checkpoint_failing: bool = false,
    /// A track's file failed in a way another try could get past, and the last checkpoint
    /// doesn't have it as failed: a recovery would finish it from there, so the checkpoint and
    /// journal are kept.
    retryable: bool = false,
    /// What's wrong with the journal or checkpoint, once something is (see Corrupt).
    problem: ?Corruption = null,
    /// The latest write_qpc of the chunks read: when the writer last wrote.
    last_write_qpc: u64 = 0,
    /// A chunk read back, grown to the biggest one seen.
    chunk: []align(16) u8,
    kernel: *const resample.Kernel,
    tracks: std.ArrayList(OutTrack) = .empty,
    video_tracks: std.ArrayList(VideoOut) = .empty,
    /// Tests: a checkpoint after every this many chunks too (0: none), so checkpoints come at
    /// other times than they did in a recording recovered (which mustn't change its files).
    test_checkpoint_chunks: u32 = 0,
    /// Tests: called after each checkpoint saved (to take the folder as a crash then would
    /// leave it, see crashAndRecover).
    test_after_checkpoint: ?*const fn (*Compressor) void = null,
    done: bool = false,
    /// The oldest journal file still kept: recovery may need it (see checkpoint).
    oldest_segment: u32 = 0,
    /// Recovering: chunks before this were processed before the crash (the checkpoint has
    /// their effect). They're read again only for the samples of the packets the tracks'
    /// aligners still had queued (see refillRecord).
    processed_seq: u64 = 0,
    /// events.log. Null if it couldn't be opened or written (reported).
    events_file: ?win32.HANDLE = null,
    /// Written since its last flush to the disk.
    events_unflushed: bool = false,

    fn allocator(c: *Compressor) std.mem.Allocator {
        return c.recording.allocator();
    }

    /// Says what's wrong (the first thing found), for Corrupt.
    fn corrupt(c: *Compressor, what: Corruption) error{Corrupt} {
        c.note(what);
        return error.Corrupt;
    }

    fn note(c: *Compressor, what: Corruption) void {
        if (c.problem == null) c.problem = what;
    }

};

fn compressorMain(r: *Recording) void {
    // Lower CPU, disk and memory priority: it must never compete with capturing or writing.
    setUpThread(r, win32.THREAD_MODE_BACKGROUND_BEGIN);

    const gpa = r.allocator();
    // 66 KB: on this thread's stack (std.Thread's default, 16 MB).
    var kernel: resample.Kernel = undefined;
    kernel.init();
    var c: Compressor = .{
        .recording = r,
        .chunk = gpa.alignedAlloc(u8, .@"16", @sizeOf(journal.Header)) catch @panic("out of memory"),
        .kernel = &kernel,
    };
    defer gpa.free(c.chunk);
    follow(&c) catch |e| switch (e) {
        error.Corrupt => {
            r.fail(0, .{ .corrupt = c.problem.? });
            abandon(&c);
        },
    };
}

/// Follows the journal as the writer writes it, then finishes the files.
fn follow(c: *Compressor) Corrupt!void {
    const r = c.recording;
    if (try startCompressor(c)) while (true) {
        const progress = r.progress.load(.acquire);
        const step = try advance(c, progress);
        if (step == .ended) break;
        const now = qpc100ns();
        if (now -| c.last_checkpoint_qpc >= checkpoint_interval_hns) {
            c.last_checkpoint_qpc = now;
            checkpoint(c);
        }
        if (step == .progressed) continue;
        logFailures(c);
        // The writer exited without recording_end (it failed): everything it wrote is read.
        if (r.writer_exited.load(.acquire) and r.progress.load(.acquire) == progress) break;
        switch (@backingInt(win32.WaitForSingleObject(r.compressor_event, 100))) {
            0, @backingInt(win32.WAIT_TIMEOUT) => {},
            else => win32.panicWin32("WaitForSingleObject", win32.GetLastError()),
        }
    };
    try finish(c);
}

/// Where the compressor starts: recovering, from the last checkpoint, or the journal's start
/// if there's none. Returns whether there's a journal file to read.
fn startCompressor(c: *Compressor) Corrupt!bool {
    openEvents(c);
    const resume_offset = if (c.recording.recovering) try loadCheckpoint(c) else 0;
    c.oldest_segment = c.segment_index;
    const reading = try openSegmentForReading(c, c.segment_index, resume_offset != 0);
    c.offset = resume_offset;
    c.last_checkpoint_qpc = qpc100ns();
    return reading;
}

const Step = enum {
    progressed,
    /// Everything written so far is processed.
    idle,
    /// The journal is done: recording_end, or recovering, its end.
    ended,
};

/// Processes the journal as far as the writer has written (`progress`, see
/// Recording.progress), moving on to the next journal file at a segment_end.
fn advance(c: *Compressor, progress: u64) Corrupt!Step {
    const r = c.recording;
    // The file the writer is in: up to what it has written. An earlier one: up to its
    // segment_end, all written. Recovering: until the first chunk that doesn't check out.
    const end: u64 = if (!r.recovering and progress >> 40 == c.segment_index) progress & ((1 << 40) - 1) else std.math.maxInt(u64);
    const progressed = try readChunks(c, end);
    if (c.done) return .ended;
    if (c.segment_ended) {
        // Past this file. A checkpoint at the next file's start: it goes once recovery can't
        // need it, when no aligner still has packets from it queued (see checkpoint).
        win32.closeHandle(c.segment);
        c.segment_open = false;
        c.segment_index += 1;
        c.offset = 0;
        checkpoint(c);
        return if (try openSegmentForReading(c, c.segment_index, false)) .progressed else .ended;
    }
    return if (progressed) .progressed else .idle;
}

/// The recording ended (or, recovering, its journal did): completes the files, then removes
/// what recovery would have needed, unless it still does. See completeFiles and removeJournal
/// for why in that order.
fn finish(c: *Compressor) Corrupt!void {
    const r = c.recording;
    try completeFiles(c);
    if (!c.retryable) {
        removeJournal(r);
    } else if (!r.recovering) r.warn(.kept_journal);
    closeEvents(c);
    freeTracks(c);
    postFinished(r);
}

/// The files, finished and on the disk. Nothing is removed yet: until it all is, a power cut
/// leaves the checkpoint and journal to finish them again from.
fn completeFiles(c: *Compressor) Corrupt!void {
    const r = c.recording;
    if (r.writer_thread) |t| t.join();
    closeJournal(c);
    // Recovering: the packets the checkpoint had queued must all have been read again.
    for (c.tracks.items) |*t| if (t.aligner.missing()) |p|
        return c.corrupt(.{ .packet_missing = .{ .track = t.id, .frame = p.first_frame, .chunk = p.source.seq } });
    try checkReplayed(c);
    // Recovering (or after the writer failed) there's no recording_end: the end is when the
    // journal's last chunk was written (its audio was captured before).
    const end_qpc = c.end_qpc orelse c.last_write_qpc;
    for (c.tracks.items) |*t| finalizeTrack(c, t, end_qpc);
    for (c.video_tracks.items) |*t| finalizeVideo(c, t, end_qpc);
    if (c.end_qpc != null) {
        logEvent(c, end_qpc, null, "Recording stopped", .{});
    } else if (r.recovering) logEvent(c, end_qpc, null, "The recording was cut off here", .{});
}

/// With the files complete: the checkpoint goes first, then the journal. Interrupted between
/// them, the journal alone is left, from which recovery can't touch the finished files: its
/// start is gone (deleted, or overwritten as the journal wrapped, which starts at its start),
/// so recovery finds no track; or it's whole, and recovery makes the same files again. The
/// other way round would leave a checkpoint without its journal, and recovery would cut the
/// finished files back to it.
fn removeJournal(r: *Recording) void {
    deleteIfExists(r, "checkpoint.bin", .checkpoint);
    deleteIfExists(r, "checkpoint.tmp", .checkpoint_tmp);
    deleteJournalFiles(r);
}

/// The compressor can't go on (Compressor.problem says why): it stops where it is and removes
/// nothing, so the checkpoint and the journal are left as they were for a recovery to finish
/// the files from. The files are left as far as they got.
fn abandon(c: *Compressor) void {
    const r = c.recording;
    flushEvents(c);
    // Live, the writer stops when the window stops the recording (it got the failure).
    if (r.writer_thread) |t| t.join();
    closeJournal(c);
    for (c.tracks.items) |*t| if (t.file) |f| {
        win32.closeHandle(f);
        t.file = null;
    };
    // As far as they got (freed next).
    for (c.video_tracks.items) |*t| if (t.file()) |f| win32.closeHandle(f);
    closeEvents(c);
    freeTracks(c);
    postFinished(r);
}

/// Added to, never rewritten: a recovery adds what it finds after what's there from before the
/// crash.
fn openEvents(c: *Compressor) void {
    const r = c.recording;
    var path_buf: PathBuf = undefined;
    const path = joinPath(&path_buf, r.dir, "events.log");
    const file = win32.CreateFileW(path, win32.FILE_APPEND_DATA, .{ .READ = 1 }, null, .OPEN_ALWAYS, .{ .FILE_ATTRIBUTE_NORMAL = 1 }, null);
    if (file == win32.INVALID_HANDLE_VALUE) return r.warn(.{ .events_log = @backingInt(win32.GetLastError()) });
    c.events_file = file;
}

/// A line in events.log about `file_name`, or (null) the recording.
fn logEvent(c: *Compressor, qpc: u64, file_name: ?[]const u8, comptime fmt: []const u8, args: anytype) void {
    var buf: [512]u8 = undefined;
    var hw: HandleWriter = .init(c.events_file orelse return, &buf);
    writeEvent(&hw.interface, (qpc -| c.recording.start_qpc) / 10_000, file_name, fmt, args) catch return eventsFailed(c, hw.err.?);
    c.events_unflushed = true;
}

fn writeEvent(w: *std.Io.Writer, ms: u64, file_name: ?[]const u8, comptime fmt: []const u8, args: anytype) error{WriteFailed}!void {
    try w.print("{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}  ", .{ ms / 3_600_000, ms / 60_000 % 60, ms / 1000 % 60, ms % 1000 });
    if (file_name) |name| try w.print("{s}: ", .{name});
    try w.print(fmt ++ "\n", args);
    try w.flush();
}

/// More than starting a source takes, or a slow webcam (5 fps) between frames.
const min_missing = 250 * 10_000;

/// `what` was missing from a file from `from` to `to` (100ns units from the recording's start),
/// if that's long enough to matter (`min`).
fn logMissing(c: *Compressor, file_name: []const u8, what: []const u8, from: u64, to: u64, min: u64) void {
    if (to < from + min) return;
    logEvent(c, c.recording.start_qpc + to, file_name, "{s} for the last {d:.2} s", .{ what, @as(f64, @floatFromInt(to - from)) / 10_000_000 });
}

/// Logs the failures reported since the last time.
fn logFailures(c: *Compressor) void {
    const r = c.recording;
    var i: usize = 0;
    while (true) : (i += 1) {
        var f = blk: {
            r.failures_lock.lock();
            defer r.failures_lock.unlock();
            if (i == r.failures.items.len) return;
            const reported = &r.failures.items[i];
            defer reported.unlogged = .{};
            break :blk reported.*;
        };
        if (f.unlogged.count == 0) continue;
        if (r.recovering) {
            f.unlogged.first = c.last_write_qpc -| r.start_qpc;
            f.unlogged.last = f.unlogged.first;
        }
        const name = if (f.id == 0) null else fileName(c, f.id);
        if (f.id == 0 or name != null) {
            logFault(c, name, f.unlogged, "{f}", .{f.problem});
        } else logFault(c, null, f.unlogged, "Track {d}: {f}", .{ f.id, f.problem });
    }
}

/// Null if the compressor hasn't got to the track's start.
fn fileName(c: *Compressor, id: u32) ?[]const u8 {
    for (c.tracks.items) |*t| if (t.id == id) return t.file_name;
    return if (findVideo(c, id)) |t| t.file_name else null;
}

fn flushEvents(c: *Compressor) void {
    logFailures(c);
    if (!c.events_unflushed) return;
    c.events_unflushed = false;
    if (0 == win32.FlushFileBuffers(c.events_file.?)) eventsFailed(c, win32.GetLastError());
}

fn eventsFailed(c: *Compressor, err: win32.WIN32_ERROR) void {
    win32.closeHandle(c.events_file.?);
    c.events_file = null;
    c.events_unflushed = false;
    c.recording.warn(.{ .events_log = @backingInt(err) });
}

fn closeEvents(c: *Compressor) void {
    flushEvents(c);
    if (c.events_file) |f| win32.closeHandle(f);
    c.events_file = null;
}

/// Logs the track's faults since the last time, a line for each kind however many there were: a
/// bad device could have one in every packet.
fn logFaults(c: *Compressor, t: *OutTrack) void {
    const received = &t.received_faults;
    logFault(c, t.file_name, received.restarts, "The device started over", .{});
    logFault(c, t.file_name, received.discontinuities, "Windows said audio was lost", .{});
    logFault(c, t.file_name, received.timestamp_errors, "Windows said a packet's time was wrong", .{});
    logFault(c, t.file_name, received.invalid_samples, "A sample wasn't a number, silenced", .{});
    received.* = .{};
    const corrections = &t.aligner.corrections;
    const frames_per_ms = @as(f64, @floatFromInt(t.start.rate)) / 1000;
    const missing: f64 = @floatFromInt(corrections.missing_frames);
    const cut: f64 = @floatFromInt(corrections.cut_frames);
    logFault(c, t.file_name, t.inTime(corrections.missing), "{d:.1} ms of audio missing, filled with silence", .{missing / frames_per_ms});
    logFault(c, t.file_name, t.inTime(corrections.cut), "{d:.1} ms of audio cut, the device gave more than the time that passed", .{cut / frames_per_ms});
    logFault(c, t.file_name, t.inTime(corrections.outliers), "A packet's time was wrong, ignored", .{});
    logFault(c, t.file_name, t.inTime(corrections.resyncs), "Correcting the device's clock skipped", .{});
    corrections.* = .{};
}

fn logDroppedFrames(c: *Compressor, t: *VideoOut) void {
    logFault(c, t.file_name, t.drops, "A frame was dropped, the encoder was busy", .{});
    t.drops = .{};
}

fn logFault(c: *Compressor, file_name: ?[]const u8, faults: resample.Faults, comptime fmt: []const u8, args: anytype) void {
    const first = c.recording.start_qpc + faults.first;
    const seconds = @as(f64, @floatFromInt(faults.last -| faults.first)) / 10_000_000;
    if (faults.count == 0) return;
    if (faults.count == 1) return logEvent(c, first, file_name, fmt, args);
    if (seconds == 0) return logEvent(c, first, file_name, fmt ++ " ({d} times)", args ++ .{faults.count});
    logEvent(c, first, file_name, fmt ++ " ({d} times in {d:.2} s)", args ++ .{ faults.count, seconds });
}

fn closeJournal(c: *Compressor) void {
    if (!c.segment_open) return;
    win32.closeHandle(c.segment);
    c.segment_open = false;
}

fn freeTracks(c: *Compressor) void {
    const gpa = c.allocator();
    for (c.tracks.items) |*t| freeTrack(gpa, t);
    c.tracks.deinit(gpa);
    for (c.video_tracks.items) |*t| freeVideo(gpa, t);
    c.video_tracks.deinit(gpa);
}

fn freeVideo(gpa: std.mem.Allocator, t: *VideoOut) void {
    gpa.free(t.device_name);
    gpa.free(t.file_name);
    gpa.free(t.encoder_name);
    gpa.free(t.novideo);
    gpa.free(t.writer.interface.buffer);
    gpa.free(t.muxer.seek_points.buf);
    t.muxer.deinit(gpa);
}

fn freeTrack(gpa: std.mem.Allocator, t: *OutTrack) void {
    gpa.free(t.device_name);
    gpa.free(t.file_name);
    gpa.destroy(t.encoder);
    gpa.free(t.samples);
    gpa.free(t.out);
    t.aligner.buffers.deinit(gpa);
}

fn postFinished(r: *Recording) void {
    if (r.hwnd) |hwnd| if (0 == win32.PostMessageW(hwnd, finished_msg, 0, @bitCast(@intFromPtr(r))))
        win32.panicWin32("PostMessage(recording finished)", win32.GetLastError());
}

/// Deletes every journal file in the folder: those recovery read, and any after (the writer
/// may have started one a crash left empty). One that can't be is reported: a recovery can
/// tidy it up later.
fn deleteJournalFiles(r: *Recording) void {
    var pattern_buf: PathBuf = undefined;
    const pattern = joinPath(&pattern_buf, r.dir, "journal-*.bbj");
    var found: win32.WIN32_FIND_DATAW = undefined;
    const find = win32.FindFirstFileW(pattern, &found);
    if (find == -1) switch (win32.GetLastError()) {
        .ERROR_FILE_NOT_FOUND => return,
        else => |e| return r.warn(.{ .delete_file = .{ .file = .journal_list, .err = @backingInt(e) } }),
    };
    defer findClose(find);
    while (true) {
        var name_utf8: [3 * max_path]u8 = undefined;
        const n = std.unicode.wtf16LeToWtf8(&name_utf8, std.mem.sliceTo(&found.cFileName, 0));
        var path_buf: PathBuf = undefined;
        if (0 == win32.DeleteFileW(joinPath(&path_buf, r.dir, name_utf8[0..n]))) {
            // journal-NNNNNN.bbj
            const index = std.fmt.parseInt(u32, name_utf8["journal-".len..@min(n, "journal-".len + 6)], 10) catch 0;
            r.warn(.{ .delete_file = .{ .file = .{ .journal = index }, .err = @backingInt(win32.GetLastError()) } });
        }
        if (0 == win32.FindNextFileW(find, &found)) switch (win32.GetLastError()) {
            .ERROR_NO_MORE_FILES => return,
            else => |e| return r.warn(.{ .delete_file = .{ .file = .journal_list, .err = @backingInt(e) } }),
        };
    }
}

fn findClose(find: win32.FindFileHandle) void {
    if (0 == win32.FindClose(find)) win32.panicWin32("FindClose", win32.GetLastError());
}

fn deleteIfExists(r: *Recording, name: []const u8, file: Problem.DoneFile) void {
    var path_buf: PathBuf = undefined;
    const path = joinPath(&path_buf, r.dir, name);
    if (0 == win32.DeleteFileW(path) and win32.GetLastError() != .ERROR_FILE_NOT_FOUND)
        r.warn(.{ .delete_file = .{ .file = file, .err = @backingInt(win32.GetLastError()) } });
}

/// How a recovery went.
pub const Recovery = union(enum) {
    /// The files are finished, and the checkpoint and journal removed.
    finished,
    /// A file couldn't be finished (it's in `failures`), but could be another time: the
    /// checkpoint and journal are kept for it.
    incomplete,
    /// No such folder.
    not_found,
    /// Nothing to finish: no checkpoint or journal in the folder.
    nothing_to_recover,
    /// Someone's working on it: it's being recorded, or recovered elsewhere.
    busy,
    /// The folder's path leaves no room for the files' names (see max_dir).
    path_too_long,
    /// The folder couldn't be used.
    failed: struct { action: []const u8, err: u32 },
    /// The checkpoint or journal is damaged: nothing was removed.
    corrupt: Corruption,
};

/// Finishes the files of a recording a crash or a power cut interrupted, from its checkpoint
/// and journal: what the compressor would have done, on this thread. Problems with the
/// tracks' files (they couldn't be written) are added to `failures`.
pub fn recover(dir: [:0]const u16, failures: *std.ArrayList(Recording.Failure), gpa: std.mem.Allocator) Recovery {
    return recoverWith(dir, failures, gpa, null);
}

/// recover, with tests' Compressor.test_after_checkpoint.
fn recoverWith(given_dir: [:0]const u16, failures: *std.ArrayList(Recording.Failure), gpa: std.mem.Allocator, after_checkpoint: ?*const fn (*Compressor) void) Recovery {
    // Windows' limit is on the full path.
    var dir_buf: PathBuf = undefined;
    const dir_len = win32.GetFullPathNameW(given_dir, dir_buf.len + 1, &dir_buf, null);
    if (dir_len == 0) return .{ .failed = .{ .action = "getting the full path of", .err = @backingInt(win32.GetLastError()) } };
    if (dir_len > max_dir) return .path_too_long;
    const dir = dir_buf[0..dir_len :0];
    const attributes = win32.GetFileAttributesW(dir);
    if (attributes == win32.INVALID_FILE_ATTRIBUTES) return switch (win32.GetLastError()) {
        .ERROR_FILE_NOT_FOUND, .ERROR_PATH_NOT_FOUND => .not_found,
        else => |e| .{ .failed = .{ .action = "opening", .err = @backingInt(e) } },
    };
    if (attributes & @as(u32, @bitCast(win32.FILE_ATTRIBUTE_DIRECTORY)) == 0) return .not_found;
    var err: win32.WIN32_ERROR = undefined;
    const has_journal = unfinished(dir, &err) catch return .{ .failed = .{ .action = "searching", .err = @backingInt(err) } };
    if (!has_journal) return .nothing_to_recover;
    const lock = lockRecording(dir, &err) catch return switch (err) {
        .ERROR_SHARING_VIOLATION => .busy,
        else => .{ .failed = .{ .action = "locking", .err = @backingInt(err) } },
    };
    const r = global_gpa.create(Recording) catch @panic("out of memory");
    r.* = .{
        .hwnd = null,
        .dir = undefined,
        // From the checkpoint or the journal.
        .started = std.mem.zeroes(win32.SYSTEMTIME),
        .start_qpc = 0,
        .stop_event = undefined,
        .compressor_event = undefined,
        .segment = undefined,
        .lock_file = lock,
        .recovering = true,
    };
    r.dir = r.allocator().dupeSentinel(u16, dir, 0) catch @panic("out of memory");
    const kernel = global_gpa.create(resample.Kernel) catch @panic("out of memory");
    defer global_gpa.destroy(kernel);
    kernel.init();
    var c: Compressor = .{
        .recording = r,
        .chunk = r.allocator().alignedAlloc(u8, .@"16", @sizeOf(journal.Header)) catch @panic("out of memory"),
        .kernel = kernel,
        .test_after_checkpoint = after_checkpoint,
    };
    const result: Recovery = if (recoverJournal(&c)) (if (c.retryable) .incomplete else .finished) else |e| switch (e) {
        error.Corrupt => blk: {
            logEvent(&c, c.last_write_qpc, null, "Recovering failed: {f}", .{c.problem.?});
            abandon(&c);
            break :blk .{ .corrupt = c.problem.? };
        },
    };
    r.allocator().free(c.chunk);
    failures.appendSlice(gpa, r.failures.items) catch @panic("out of memory");
    r.failures.deinit(r.allocator());
    r.allocator().free(r.dir);
    if (builtin.mode == .debug and r.debug_allocator.deinit() == .leak) std.debug.panic("recovering a recording leaked memory", .{});
    win32.closeHandle(r.lock_file);
    global_gpa.destroy(r);
    return result;
}

fn recoverJournal(c: *Compressor) Corrupt!void {
    if (try startCompressor(c)) while (try advance(c, 0) != .ended) {};
    try finish(c);
}

/// Whether a recording folder still has a checkpoint or journal: it wasn't finished.
fn unfinished(dir: []const u16, err: *win32.WIN32_ERROR) error{Failed}!bool {
    for ([_][]const u8{ "journal-*.bbj", "checkpoint.bin" }) |name| {
        var pattern_buf: PathBuf = undefined;
        var found: win32.WIN32_FIND_DATAW = undefined;
        const find = win32.FindFirstFileW(joinPath(&pattern_buf, dir, name), &found);
        if (find != -1) {
            findClose(find);
            return true;
        }
        err.* = win32.GetLastError();
        if (err.* != .ERROR_FILE_NOT_FOUND) return error.Failed;
    }
    return false;
}

/// What's on the disk isn't what the compressor expects: a journal or checkpoint damaged, or
/// not one it wrote. Compressor.problem says what. Never a panic: what's on the disk isn't the
/// program's own state, and the journal still holds the audio for a recovery.
const Corrupt = error{Corrupt};

/// checkpoint.bin: (then a CRC-32 of all of it, see checkpoint) where recovery picks the journal up again and everything it needs to carry
/// on from there: each track's state and its file's length, all flushed to the disk. The writer
/// may overwrite the journal before it, recovery won't need that.
///
/// The tracks' aligners hold back their last packets (look-ahead, up to about a second of
/// audio); their samples aren't saved here but read again from the journal. So recovery starts
/// at the oldest packet any aligner still has queued (segment_index, offset, next_seq), and
/// the chunks before processed_seq are only read for those samples (see refillChunk).
const CheckpointHeader = extern struct {
    magic: u32 = checkpoint_magic,
    version: u32 = checkpoint_version,
    segment_index: u32,
    track_count: u32,
    video_track_count: u32,
    reserved: u32 = 0,
    /// Bytes ever read from the journal file's data area, at the first chunk recovery reads.
    offset: u64,
    next_seq: u64,
    /// The first chunk whose effect isn't in the checkpoint.
    processed_seq: u64,
    /// The last chunk's write_qpc: the recording's end, if recovery finds no later chunk.
    last_write_qpc: u64,
    start_qpc: u64,
    started: [8]u16,
};
const checkpoint_magic: u32 = std.mem.readInt(u32, "BBCP", .little);
const checkpoint_version = 10;

/// A track in the checkpoint, followed by its device name and file name, its
/// `staged` samples (a block not yet encoded), then the aligner's (Aligner.savedSamples,
/// savedEntries).
const TrackCheckpoint = extern struct {
    id: u32,
    /// 0 or 1 (a byte, not a bool, so damage is a value to check, not undefined).
    ended: u8,
    reserved0: u8 = 0,
    /// Its failure (FileProblem): the action, 0 for none, and the error.
    failure_action: u8,
    start: journal.TrackStart,
    staged: u32,
    failure_err: u32,
    file_len: u64,
    frame_number: u64,
    total_frames: u64,
    min_frame_len: u32,
    max_frame_len: u32,
    first_frame_qpc: u64,
    clipped_samples: u64,
    invalid_samples: u64,
    aligner: resample.Aligner.State,
};

/// A video track in the checkpoint (after the audio tracks), followed by its device name, file
/// name, encoder name and "NO VIDEO" picture, then its first SPS and PPS. Its muxer and counts as the pending
/// fragment started, if there is one: `replay_frames` frames from frame `replay_number`, added
/// again from the journal (see VideoOut).
const VideoTrackCheckpoint = extern struct {
    id: u32,
    /// 0: being written, 1: ended (finished), 2: paused (see VideoOut.Phase). Bytes, not
    /// enums or bools, so damage is a value to check, not undefined.
    ended: u8,
    /// Flags: 0 or 1.
    init_written: u8,
    rebase: u8,
    /// Its failure (FileProblem): the action, 0 for none, and the error.
    failure_action: u8,
    start: journal.VideoTrackStart,
    failure_err: u32,
    sequence: u32,
    sps_len: u16,
    pps_len: u16,
    muxer_dropped: u32,
    replay_frames: u32,
    reserved1: u32 = 0,
    replay_number: u64,
    file_len: u64,
    dropped_frames: u64,
    early_frames: u64,
    /// The next frame number expected; maxInt before the first.
    next_number: u64,
    first_time: u64,
    last_time: u64,
    last_decode: u64,
    decode_shift: i64,
    /// The last frame's VideoFrame.refused; maxInt before the first.
    refused: u64,
    /// mp4.Started.gap (maxInt for none) and gap_end.
    gap: u64,
    gap_end: u64,
};

/// Where in the journal a chunk is: its file, bytes ever read from that file's data area
/// before it, and its journal_seq.
const JournalPlace = struct {
    segment_index: u32,
    offset: u64,
    seq: u64,

    /// Packed into a packet's source (Packet.Source.position), and the writer's
    /// compressor_progress.
    fn position(p: JournalPlace) u64 {
        return @as(u64, p.segment_index) << 40 | p.offset;
    }
};

/// Saves where the compressor is: the tracks' files flushed to the disk, then checkpoint.bin
/// replaced in one step (written beside it, then renamed over it), so a crash at any point
/// leaves a complete checkpoint. Then the writer may overwrite the journal up to where recovery
/// would start, and journal files before that go.
fn checkpoint(c: *Compressor) void {
    const r = c.recording;
    // Recovering, still re-reading what the last checkpoint had pending (before
    // processed_seq): none until past it. That checkpoint stays the one to recover from: its
    // pending video fragments are owed (VideoOut.replay), which a checkpoint here would have
    // to carry, for nothing (recovery removes it all when done).
    if (c.processed_seq != 0) return;
    // Before what they came from may go.
    for (c.tracks.items) |*t| logFaults(c, t);
    for (c.video_tracks.items) |*t| logDroppedFrames(c, t);
    flushEvents(c);
    for (c.tracks.items) |*t| {
        flushTrack(c, t);
        if (t.file) |f| if (0 == win32.FlushFileBuffers(f))
            trackFailed(c, t, .write, win32.GetLastError());
    }
    for (c.video_tracks.items) |*t| {
        const f = t.file() orelse continue;
        // The pending fragment stays: recovery makes it again (see VideoOut).
        t.writer.interface.flush() catch {
            videoFailed(c, t, .write, @backingInt(t.writer.err.?), null);
            continue;
        };
        if (0 == win32.FlushFileBuffers(f))
            videoFailed(c, t, .write, @backingInt(win32.GetLastError()), null);
    }
    // Recovering, the checkpoint a failed file could be finished from stays too.
    if (c.recording.recovering and c.retryable) return;
    var replay: JournalPlace = .{ .segment_index = c.segment_index, .offset = c.offset, .seq = c.next_seq };
    for (c.tracks.items) |*t| if (t.aligner.head()) |p| if (p.source.seq < replay.seq) {
        replay = .{ .segment_index = @intCast(p.source.position >> 40), .offset = p.source.position & ((1 << 40) - 1), .seq = p.source.seq };
    };
    for (c.video_tracks.items) |*t| if (t.muxer.pending) |p| {
        if (p.tag.place.seq < replay.seq) replay = p.tag.place;
    };

    if (saveCheckpoint(c, replay)) |err| {
        // The recording carries on: the writer keeps the journal until a checkpoint works (it
        // grows instead). Said once, not every try.
        if (!c.checkpoint_failing) r.warn(.{ .checkpoint_save = @backingInt(err) });
        c.checkpoint_failing = true;
        return;
    }
    if (c.test_after_checkpoint) |f| f(c);
    c.retryable = false;
    c.checkpoint_failing = false;
    r.compressor_progress.store(replay.position(), .release);
    while (c.oldest_segment < replay.segment_index) : (c.oldest_segment += 1) {
        r.deleteJournalFile(c.oldest_segment);
    }
}

/// Returns the Windows error, if it couldn't.
fn saveCheckpoint(c: *Compressor, replay: JournalPlace) ?win32.WIN32_ERROR {
    var tmp_buf: PathBuf = undefined;
    const tmp = joinPath(&tmp_buf, c.recording.dir, "checkpoint.tmp");
    {
        const file = win32.CreateFileW(tmp, .{ .FILE_WRITE_DATA = 1 }, .{}, null, .CREATE_ALWAYS, .{ .FILE_ATTRIBUTE_NORMAL = 1 }, null);
        if (file == win32.INVALID_HANDLE_VALUE) return win32.GetLastError();
        defer win32.closeHandle(file);
        var buf: [64 * 1024]u8 = undefined;
        var hw: HandleWriter = .initCrc(file, &buf);
        // Then its checksum (CRC-32 of all of it), last, so a checkpoint that's damaged in any
        // way shows before anything in it is used.
        writeCheckpoint(c, &hw.interface, replay) catch return hw.err.?;
        var sum: [4]u8 = undefined;
        std.mem.writeInt(u32, &sum, hw.crc.?.final(), .little);
        hw.writeAll(&sum) catch return hw.err.?;
        if (0 == win32.FlushFileBuffers(file)) return win32.GetLastError();
    }
    var final_buf: PathBuf = undefined;
    const final = joinPath(&final_buf, c.recording.dir, "checkpoint.bin");
    if (0 == win32.MoveFileExW(tmp, final, .{ .REPLACE_EXISTING = 1, .WRITE_THROUGH = 1 })) return win32.GetLastError();
    return null;
}

fn writeCheckpoint(c: *Compressor, w: *std.Io.Writer, replay: JournalPlace) error{WriteFailed}!void {
    const r = c.recording;
    const header: CheckpointHeader = .{
        .segment_index = replay.segment_index,
        .track_count = @intCast(c.tracks.items.len),
        .video_track_count = @intCast(c.video_tracks.items.len),
        .offset = replay.offset,
        .next_seq = replay.seq,
        .processed_seq = @max(c.next_seq, c.processed_seq),
        .last_write_qpc = c.last_write_qpc,
        .start_qpc = r.start_qpc,
        .started = timeWords(r.started),
    };
    try w.writeAll(std.mem.asBytes(&header));
    for (c.tracks.items) |*t| {
        const tc: TrackCheckpoint = .{
            .id = t.id,
            .ended = @intFromBool(t.ended),
            .failure_action = if (t.failure) |f| @intFromEnum(f.action) else 0,
            .failure_err = if (t.failure) |f| f.err else 0,
            .start = t.start,
            .staged = @intCast(t.staged),
            .file_len = t.file_len,
            .frame_number = t.encoder.frame_number,
            .total_frames = t.encoder.info.total_frames,
            .min_frame_len = t.encoder.info.min_frame_len,
            .max_frame_len = t.encoder.info.max_frame_len,
            .first_frame_qpc = t.first_frame_qpc,
            .clipped_samples = t.clipped_samples,
            .invalid_samples = t.invalid_samples,
            .aligner = t.aligner.save(),
        };
        try w.writeAll(std.mem.asBytes(&tc));
        try w.writeAll(t.device_name);
        try w.writeAll(t.file_name);
        try w.writeAll(std.mem.sliceAsBytes(t.samples[0..t.staged]));
        for (t.aligner.savedSamples()) |s| try w.writeAll(std.mem.sliceAsBytes(s));
        for (t.aligner.savedEntries()) |e| try w.writeAll(std.mem.sliceAsBytes(e));
    }
    for (c.video_tracks.items) |*t| {
        // Never mid-replay: see checkpoint.
        std.debug.assert(t.replay == null);
        // As the pending fragment started, if there is one: recovery adds its frames again.
        const cp = t.muxer.checkpoint();
        const counts = if (cp.replay) |rp| rp.tag.counts else t.counts;
        const failure: ?FileProblem = switch (t.phase) {
            .failed => |f| f,
            else => null,
        };
        var vc: VideoTrackCheckpoint = .{
            .id = t.id,
            .ended = switch (t.phase) {
                .ended => 1,
                .paused => 2,
                .unopened, .open, .failed => 0,
            },
            .init_written = 0,
            .rebase = 0,
            .failure_action = if (failure) |f| @intFromEnum(f.action) else 0,
            .failure_err = if (failure) |f| f.err else 0,
            .start = t.start,
            .sequence = 1,
            .sps_len = 0,
            .pps_len = 0,
            .muxer_dropped = 0,
            .replay_frames = if (cp.replay) |rp| rp.frames else 0,
            .replay_number = if (cp.replay) |rp| rp.tag.number else 0,
            .file_len = 0,
            .dropped_frames = counts.dropped_frames,
            .early_frames = counts.early_frames,
            .next_number = counts.next_number orelse std.math.maxInt(u64),
            .first_time = 0,
            .last_time = 0,
            .last_decode = 0,
            .decode_shift = 0,
            .refused = counts.refused orelse std.math.maxInt(u64),
            .gap = std.math.maxInt(u64),
            .gap_end = 0,
        };
        var sets: mp4.ParameterSets = .{};
        switch (cp.state) {
            .waiting => |waiting| vc.muxer_dropped = waiting.dropped,
            .started => |st| {
                vc.init_written = 1;
                vc.sequence = st.sequence;
                vc.sps_len = st.sets.sps_len;
                vc.pps_len = st.sets.pps_len;
                vc.muxer_dropped = st.dropped;
                vc.file_len = st.len;
                vc.first_time = st.first_time;
                vc.last_time = st.last_time;
                vc.last_decode = st.last_decode;
                vc.decode_shift = st.decode_shift;
                vc.rebase = @intFromBool(st.rebase);
                vc.gap = st.gap orelse std.math.maxInt(u64);
                vc.gap_end = st.gap_end;
                sets = st.sets;
            },
        }
        try w.writeAll(std.mem.asBytes(&vc));
        try w.writeAll(t.device_name);
        try w.writeAll(t.file_name);
        try w.writeAll(t.encoder_name);
        try w.writeAll(t.novideo);
        try w.writeAll(sets.sps());
        try w.writeAll(sets.pps());
    }
    try w.flush();
}

/// checkpoint.bin, read piece by piece straight into where each piece goes, checksummed on
/// the way (see verify). A read that comes up short says why in the compressor's problem.
const CheckpointFile = struct {
    handle: win32.HANDLE,
    c: *Compressor,
    crc: std.hash.Crc32 = .init(),

    /// Also Aligner.restore's source.
    pub fn read(f: *CheckpointFile, dest: []u8) error{Invalid}!void {
        try f.readRaw(dest);
        f.crc.update(dest);
    }

    fn readRaw(f: *CheckpointFile, dest: []u8) error{Invalid}!void {
        var done: usize = 0;
        while (done < dest.len) {
            var n: u32 = undefined;
            if (0 == win32.ReadFile(f.handle, dest[done..].ptr, @intCast(dest.len - done), &n, null)) {
                f.c.note(.{ .checkpoint_read = @backingInt(win32.GetLastError()) });
                return error.Invalid;
            }
            if (n == 0) {
                f.c.note(.checkpoint_short);
                return error.Invalid;
            }
            done += n;
        }
    }

    fn need(f: *CheckpointFile, dest: []u8) Corrupt!void {
        f.read(dest) catch return error.Corrupt;
    }

    fn value(f: *CheckpointFile, comptime T: type) Corrupt!T {
        var v: T = undefined;
        try f.need(std.mem.asBytes(&v));
        return v;
    }

    /// Everything read is what was written: the checksum after it matches.
    fn verify(f: *CheckpointFile) Corrupt!void {
        var sum: [4]u8 = undefined;
        f.readRaw(&sum) catch return error.Corrupt;
        if (std.mem.readInt(u32, &sum, .little) != f.crc.final()) return f.c.corrupt(.checkpoint_crc);
    }
};

/// Recovering: restores the compressor and its tracks from checkpoint.bin, if there is one.
/// Returns the offset to carry on from in journal file c.segment_index (0 without one).
fn loadCheckpoint(c: *Compressor) Corrupt!u64 {
    const r = c.recording;
    const gpa = c.allocator();
    var path_buf: PathBuf = undefined;
    const path = joinPath(&path_buf, r.dir, "checkpoint.bin");
    const handle = win32.CreateFileW(path, .{ .FILE_READ_DATA = 1 }, .{ .READ = 1 }, null, .OPEN_EXISTING, .{ .FILE_ATTRIBUTE_NORMAL = 1 }, null);
    if (handle == win32.INVALID_HANDLE_VALUE) {
        if (win32.GetLastError() == .ERROR_FILE_NOT_FOUND) {
            logRecovering(c);
            return 0;
        }
        return c.corrupt(.{ .checkpoint_open = @backingInt(win32.GetLastError()) });
    }
    defer win32.closeHandle(handle);
    var file: CheckpointFile = .{ .handle = handle, .c = c };

    const header = try file.value(CheckpointHeader);
    if (header.magic != checkpoint_magic or header.version != checkpoint_version)
        return c.corrupt(.{ .checkpoint_version = .{ .magic = header.magic, .version = header.version } });
    c.segment_index = header.segment_index;
    c.next_seq = header.next_seq;
    c.processed_seq = header.processed_seq;
    c.last_write_qpc = header.last_write_qpc;
    r.start_qpc = header.start_qpc;
    r.started = wordsTime(header.started);
    for (0..header.track_count) |_| {
        const tc = try file.value(TrackCheckpoint);
        const start = tc.start;
        try checkTrackStart(c, tc.id, start);
        if (tc.ended > 1 or tc.file_len > max_file_len) return c.corrupt(.{ .checkpoint_track = .{ .track = tc.id } });
        const failure: ?FileProblem = if (tc.failure_action == 0) null else .{
            .action = std.enums.fromInt(FileProblem.Action, tc.failure_action) orelse return c.corrupt(.{ .checkpoint_failure = .{ .track = tc.id } }),
            .err = tc.failure_err,
        };
        const device_name = gpa.alloc(u8, start.device_name_len) catch @panic("out of memory");
        errdefer gpa.free(device_name);
        try file.need(device_name);
        const file_name = gpa.alloc(u8, start.file_name_len) catch @panic("out of memory");
        errdefer gpa.free(file_name);
        try file.need(file_name);
        try checkFileName(c, tc.id, file_name);
        const format: flac.Format = .{ .sample_rate = start.rate, .channels = start.channels, .bits = 24 };
        const block_samples = @as(usize, flac.block_size) * start.channels;
        if (tc.staged > block_samples) return c.corrupt(.{ .checkpoint_staged = .{ .track = tc.id, .staged = tc.staged } });
        const s = tc.aligner;
        if (s.channels != start.channels or s.rate != start.rate)
            return c.corrupt(.{ .checkpoint_timing = .{ .track = tc.id } });
        const encoder = gpa.create(flac.Encoder) catch @panic("out of memory");
        errdefer gpa.destroy(encoder);
        const samples = gpa.alloc(i32, block_samples) catch @panic("out of memory");
        errdefer gpa.free(samples);
        const out = gpa.alloc(u8, write_buffer_len + flac.Encoder.maxFrameLen(format)) catch @panic("out of memory");
        errdefer gpa.free(out);
        try file.need(std.mem.sliceAsBytes(samples[0..tc.staged]));
        const buffers = resample.Aligner.Buffers.init(gpa, start.channels, start.rate) catch @panic("out of memory");
        errdefer buffers.deinit(gpa);
        const aligner = resample.Aligner.restore(s, buffers, &file) catch
            return c.corrupt(.{ .checkpoint_timing = .{ .track = tc.id } });
        var t: OutTrack = .{
            .id = tc.id,
            .start = start,
            .device_name = device_name,
            .file_name = file_name,
            .file = null,
            .encoder = encoder,
            .samples = samples,
            .out = out,
            .staged = tc.staged,
            .file_len = tc.file_len,
            .aligner = aligner,
            .first_frame_qpc = tc.first_frame_qpc,
            .clipped_samples = tc.clipped_samples,
            .invalid_samples = tc.invalid_samples,
            .failure = failure,
            .ended = tc.ended != 0,
        };
        t.encoder.* = .init(format);
        t.encoder.frame_number = tc.frame_number;
        t.encoder.info = .{ .min_frame_len = @intCast(tc.min_frame_len), .max_frame_len = @intCast(tc.max_frame_len), .total_frames = @intCast(tc.total_frames) };
        c.tracks.append(gpa, t) catch @panic("out of memory");
    }
    for (0..header.video_track_count) |_| {
        const vc = try file.value(VideoTrackCheckpoint);
        try checkVideoTrackStart(c, vc.id, vc.start);
        const failure: ?FileProblem = if (vc.failure_action == 0) null else .{
            .action = std.enums.fromInt(FileProblem.Action, vc.failure_action) orelse return c.corrupt(.{ .checkpoint_failure = .{ .track = vc.id } }),
            .err = vc.failure_err,
        };
        // What the muxer can have been: parameter sets exactly when the init segment is
        // written, and before it nothing written or timed; a fragment to make again only for
        // a track still being written, of at most a fragment's frames, from a frame it hasn't
        // passed.
        const init_written = vc.init_written == 1;
        const live = vc.ended == 0 and failure == null;
        const consistent = vc.ended <= 2 and vc.init_written <= 1 and vc.rebase <= 1 and
            (init_written or (vc.rebase == 0 and vc.gap == std.math.maxInt(u64) and vc.gap_end == 0)) and
            vc.sps_len <= mp4.max_parameter_set and vc.pps_len <= mp4.max_parameter_set and vc.sequence != 0 and
            init_written == (vc.sps_len != 0 and vc.pps_len != 0) and vc.file_len <= max_file_len and
            (init_written or (vc.file_len == 0 and vc.sequence == 1 and vc.first_time == 0 and vc.last_time == 0 and vc.last_decode == 0 and vc.decode_shift == 0)) and
            vc.first_time <= vc.last_time and
            vc.replay_frames <= mp4.fragment_max_frames and (vc.replay_frames == 0 or live) and
            (vc.replay_frames == 0 or vc.next_number == std.math.maxInt(u64) or vc.replay_number >= vc.next_number);
        if (!consistent) return c.corrupt(.{ .checkpoint_video = .{ .track = vc.id } });
        var t = newVideo(c, vc.id, vc.start);
        errdefer freeVideo(gpa, &t);
        try file.need(@constCast(t.device_name));
        try file.need(@constCast(t.file_name));
        try file.need(@constCast(t.encoder_name));
        try file.need(@constCast(t.novideo));
        try checkFileName(c, vc.id, t.file_name);
        var sets: mp4.ParameterSets = .{};
        try file.need(sets.sps_buf[0..vc.sps_len]);
        try file.need(sets.pps_buf[0..vc.pps_len]);
        sets.sps_len = vc.sps_len;
        sets.pps_len = vc.pps_len;
        t.muxer.restore(if (init_written) .{ .started = .{
            .sets = sets,
            .dropped = vc.muxer_dropped,
            .len = vc.file_len,
            .sequence = vc.sequence,
            .first_time = vc.first_time,
            .last_time = vc.last_time,
            .last_decode = vc.last_decode,
            .decode_shift = vc.decode_shift,
            .rebase = vc.rebase == 1,
            .gap = if (vc.gap == std.math.maxInt(u64)) null else vc.gap,
            .gap_end = vc.gap_end,
        } } else .{ .waiting = .{ .dropped = vc.muxer_dropped } });
        t.counts = .{
            .dropped_frames = vc.dropped_frames,
            .early_frames = vc.early_frames,
            .next_number = if (vc.next_number == std.math.maxInt(u64)) null else vc.next_number,
            .refused = if (vc.refused == std.math.maxInt(u64)) null else vc.refused,
        };
        if (vc.replay_frames != 0) t.replay = .{ .number = vc.replay_number, .frames = vc.replay_frames };
        // Open (reopened below, paused again if it was) unless it ended or failed.
        t.phase = if (failure) |f| .{ .failed = f } else if (vc.ended == 1) .ended else .unopened;
        t.restore_paused = vc.ended == 2;
        c.video_tracks.append(gpa, t) catch @panic("out of memory");
    }
    // Only now is anything restored known to be what was saved: only now are the files
    // touched. Each carries on from its checkpointed length, what was written after it redone.
    try file.verify();
    logRecovering(c);
    for (c.tracks.items) |*t| if (t.failure == null) {
        if (reopenAt(c, t.file_name, t.file_len, false)) |h| {
            t.file = h;
        } else |err| trackFailed(c, t, .recover, reopenError(err));
    };
    for (c.video_tracks.items) |*t| {
        // An ended track's file is complete (finalizeVideo), a failed one as far as it got.
        if (t.phase != .unopened) continue;
        const len = t.muxer.len();
        // With nothing of it checkpointed, its file may be gone (an empty file is removed,
        // see removeEmptyVideo): made again.
        const h = reopenAt(c, t.file_name, len, len == 0) catch |err| {
            videoFailed(c, t, .recover, @backingInt(reopenError(err)), null);
            continue;
        };
        t.phase = if (t.restore_paused) .paused else .open;
        t.writer.handle = h;
        // The file as far as it got: what the checkpoint says, with its seek points.
        mp4.scan(&t.muxer, FileSource{ .handle = h }, len) catch |err| {
            videoFailed(c, t, .recover, switch (err) {
                error.ReadFailed => @backingInt(win32.GetLastError()),
                error.BadFragment => @backingInt(win32.ERROR_INVALID_DATA),
            }, null);
            continue;
        };
        // Reading at offsets moved the file pointer: back to the end, where writing carries on.
        if (0 == win32.SetFilePointerEx(h, .{ .QuadPart = @intCast(len) }, null, win32.FILE_BEGIN))
            videoFailed(c, t, .recover, @backingInt(win32.GetLastError()), null);
    }
    return header.offset;
}

fn logRecovering(c: *Compressor) void {
    logEvent(c, c.last_write_qpc, null, "Recovering: Black Box stopped before the files were finished. Some of what's above may be logged again", .{});
}

/// The longest file length a checkpoint takes: what a file position holds.
const max_file_len = std.math.maxInt(i64);

/// A track's file, read for mp4.scan.
const FileSource = struct {
    handle: win32.HANDLE,
    pub const Error = error{ReadFailed};

    fn readOk(s: FileSource, buf: []u8, offset: u64) bool {
        s.read(buf, offset) catch return false;
        return true;
    }

    pub fn read(s: FileSource, buf: []u8, offset: u64) Error!void {
        var done: usize = 0;
        while (done < buf.len) {
            var ov: win32.OVERLAPPED = std.mem.zeroes(win32.OVERLAPPED);
            const at = offset + done;
            ov.Anonymous.Anonymous.Offset = @truncate(at);
            ov.Anonymous.Anonymous.OffsetHigh = @truncate(at >> 32);
            var n: u32 = undefined;
            if (0 == win32.ReadFile(s.handle, buf[done..].ptr, @intCast(buf.len - done), &n, &ov)) return error.ReadFailed;
            if (n == 0) {
                win32.SetLastError(win32.ERROR_HANDLE_EOF);
                return error.ReadFailed;
            }
            done += n;
        }
    }
};

/// Opens journal file `index` and checks its header follows on from the last file (or, when
/// resuming partway through it, that it starts at or before the next chunk). Recovering,
/// returns false if it's missing or doesn't follow: the journal ended before it.
fn openSegmentForReading(c: *Compressor, index: u32, resuming: bool) Corrupt!bool {
    var path_buf: PathBuf = undefined;
    const path = c.recording.segmentPath(&path_buf, index);
    const h = win32.CreateFileW(path, .{ .FILE_READ_DATA = 1 }, .{ .READ = 1, .WRITE = 1, .DELETE = 1 }, null, .OPEN_EXISTING, .{ .FILE_ATTRIBUTE_NORMAL = 1 }, null);
    if (h == win32.INVALID_HANDLE_VALUE) {
        if (c.recording.recovering and win32.GetLastError() == .ERROR_FILE_NOT_FOUND) return false;
        return c.corrupt(.{ .journal_open = .{ .file = index, .err = @backingInt(win32.GetLastError()) } });
    }
    c.segment = h;
    c.segment_open = true;
    var header: journal.FileHeader = undefined;
    const read = try readAt(c, std.mem.asBytes(&header), 0);
    // Before the other fields: another version may have them elsewhere.
    if (read and header.magic == journal.file_magic and header.version != journal.file_version)
        return c.corrupt(.{ .journal_version = .{ .file = index, .version = header.version } });
    const follows = if (resuming) header.first_seq <= c.next_seq else header.first_seq == c.next_seq;
    const ok = read and header.magic == journal.file_magic and header.index == index and
        follows and header.capacity != 0 and header.capacity % journal.chunk_align == 0;
    if (!ok) {
        if (c.recording.recovering) {
            closeJournal(c);
            return false;
        }
        return c.corrupt(.{ .journal_header = .{ .file = index } });
    }
    if (c.recording.recovering and c.recording.start_qpc == 0) {
        c.recording.start_qpc = header.start_qpc;
        c.recording.started = wordsTime(header.started);
    }
    c.capacity = header.capacity;
    c.offset = 0;
    c.segment_ended = false;
    return true;
}

/// Processes whole chunks up to `end` (bytes ever written to the data area), or the file's
/// segment_end. Returns whether any were.
fn readChunks(c: *Compressor, end: u64) Corrupt!bool {
    const header_len = @sizeOf(journal.Header);
    var any = false;
    while (!c.done and !c.segment_ended and c.offset < end) {
        const at = journal.FileHeader.data_start + c.offset % c.capacity;
        const header_read = try readAt(c, c.chunk[0..header_len], at);
        const h: journal.Header = std.mem.bytesToValue(journal.Header, c.chunk[0..header_len]);
        if (!header_read or h.magic != journal.magic or h.journal_seq != c.next_seq or h.size() > c.capacity - c.offset % c.capacity) {
            // Recovering, that's where the writer stopped (what follows is the last lap's).
            if (c.recording.recovering) {
                c.done = true;
                break;
            }
            return c.corrupt(.{ .journal_damaged = .{ .file = c.segment_index, .at = c.offset, .chunk = h.journal_seq, .expected = c.next_seq } });
        }
        // Padding's bytes aren't part of the journal.
        const payload_len: usize = if (h.kind == .padding) 0 else h.len;
        if (header_len + payload_len > c.chunk.len) {
            const gpa = c.allocator();
            const len = @max(header_len + payload_len, c.chunk.len * 2);
            gpa.free(c.chunk);
            c.chunk = gpa.alignedAlloc(u8, .@"16", len) catch @panic("out of memory");
        }
        const payload = c.chunk[header_len..][0..payload_len];
        if (!try readAt(c, payload, at + header_len) or h.computeCrc(&.{payload}) != h.crc) {
            if (c.recording.recovering) {
                c.done = true;
                break;
            }
            return c.corrupt(.{ .journal_crc = .{ .file = c.segment_index, .chunk = h.journal_seq } });
        }
        c.next_seq += 1;
        switch (h.kind) {
            .padding => {},
            .segment_end => c.segment_ended = true,
            else => try processChunk(c, h, payload, .{ .segment_index = c.segment_index, .offset = c.offset, .seq = h.journal_seq }),
        }
        c.offset += h.size();
        _ = c.recording.journal_read.fetchAdd(h.size(), .monotonic);
        if (simulate_slow_compressor and !builtin.is_test) win32.Sleep(200);
        any = true;
        if (c.test_checkpoint_chunks != 0 and c.next_seq % c.test_checkpoint_chunks == 0) checkpoint(c);
    }
    return any;
}

/// Reads all of `buf` at `offset`. Returns false if the file ends first, which only happens
/// when recovering (the writer extends nothing; its files are allocated up front).
fn readAt(c: *Compressor, buf: []u8, offset: u64) Corrupt!bool {
    var ov: win32.OVERLAPPED = std.mem.zeroes(win32.OVERLAPPED);
    ov.Anonymous.Anonymous.Offset = @truncate(offset);
    ov.Anonymous.Anonymous.OffsetHigh = @truncate(offset >> 32);
    var n: u32 = undefined;
    if (0 == win32.ReadFile(c.segment, buf.ptr, @intCast(buf.len), &n, &ov)) switch (win32.GetLastError()) {
        .ERROR_HANDLE_EOF => n = 0,
        else => |err| return c.corrupt(.{ .journal_read = .{ .file = c.segment_index, .err = @backingInt(err) } }),
    };
    if (n == buf.len) return true;
    if (c.recording.recovering) return false;
    return c.corrupt(.{ .journal_short = .{ .file = c.segment_index, .at = offset } });
}

fn processChunk(c: *Compressor, h: journal.Header, payload: []const u8, place: JournalPlace) Corrupt!void {
    c.last_write_qpc = @max(c.last_write_qpc, h.write_qpc);
    // Recovering, before where the checkpoint was: read again only for the samples of the
    // packets the aligners still had queued.
    if (h.journal_seq < c.processed_seq) {
        switch (h.kind) {
            .audio => try refillChunk(c, h, payload),
            .video => try refillVideo(c, h, payload, place),
            else => {},
        }
        return;
    }
    if (c.processed_seq != 0) {
        for (c.tracks.items) |*t| if (t.aligner.missing()) |p|
            return c.corrupt(.{ .packet_missing = .{ .track = t.id, .frame = p.first_frame, .chunk = p.source.seq } });
        try checkReplayed(c);
        c.processed_seq = 0;
    }
    switch (h.kind) {
        .track_start => try startTrack(c, h, payload),
        .audio => {
            const t = try findTrack(c, h.track);
            if (t.ended) return c.corrupt(.{ .audio_after_end = .{ .track = h.track } });
            var records: RecordIterator = .{ .c = c, .payload = payload };
            var index: u32 = 0;
            while (try records.next()) |rec| : (index += 1) {
                try pushRecord(c, t, rec, .{ .position = place.position(), .seq = h.journal_seq, .index = index });
            }
        },
        .track_end => {
            const video = findVideo(c, h.track);
            if (payload.len > 0) logEvent(c, h.capture_qpc, fileName(c, h.track), "{s}", .{payload});
            if (video) |t| {
                switch (t.phase) {
                    .paused, .ended => return c.corrupt(.{ .video_after_end = .{ .track = h.track } }),
                    .failed => {},
                    // Ended with the recording, its webcam still going: the recording's end
                    // (next) finishes its file, with nothing after its last frame.
                    .unopened, .open => if (!h.flags.recording_end) {
                        // Its frames so far out to its file, so the journal can go; the file
                        // waits for the webcam to come back (startVideo), or the end.
                        t.muxer.pause(&t.writer.interface) catch
                            return videoFailed(c, t, .write, @backingInt(t.writer.err.?), null);
                        t.phase = .paused;
                    },
                }
                return;
            }
            const t = try findTrack(c, h.track);
            t.ended = true;
            // Everything it gave out to the file; its return (or the end) fills the time after.
            t.aligner.endSegment(c.kernel, TrackSink{ .c = c, .t = t });
        },
        .video_track_start => try startVideo(c, h, payload),
        .video => {
            const t = findVideo(c, h.track) orelse return c.corrupt(.{ .unknown_track = .{ .track = h.track } });
            if (t.phase == .ended or t.phase == .paused) return c.corrupt(.{ .video_after_end = .{ .track = h.track } });
            var records: RecordIterator = .{ .c = c, .payload = payload };
            while (try records.next()) |rec| try pushFrame(c, t, rec, place);
        },
        .recording_end => {
            c.end_qpc = h.capture_qpc;
            c.done = true;
        },
        .padding, .segment_end => unreachable, // readChunks
        _ => return c.corrupt(.{ .unknown_chunk = .{ .kind = @backingInt(h.kind) } }),
    }
}

/// An audio chunk's records, each with its samples (null when silent).
const RecordIterator = struct {
    c: *Compressor,
    payload: []const u8,
    offset: usize = 0,

    const Item = struct { record: journal.Record, samples: ?[]const u8 };

    fn next(it: *RecordIterator) Corrupt!?Item {
        if (it.offset == it.payload.len) return null;
        if (it.payload.len - it.offset < @sizeOf(journal.Record)) return it.c.corrupt(.record_cut);
        const record = std.mem.bytesToValue(journal.Record, it.payload[it.offset..][0..@sizeOf(journal.Record)]);
        it.offset += @sizeOf(journal.Record);
        if (it.payload.len - it.offset < record.len) return it.c.corrupt(.record_cut);
        const samples = it.payload[it.offset..][0..record.len];
        it.offset += record.len;
        return .{ .record = record, .samples = if (record.flags.silent) null else samples };
    }
};

/// One packet of the device's audio, to its aligner: in pieces if it's bigger than the
/// aligner takes, each timed from the packet's capture time at the nominal rate.
fn pushRecord(c: *Compressor, t: *OutTrack, rec: RecordIterator.Item, source: resample.Packet.Source) Corrupt!void {
    const h = rec.record;
    const rate = t.start.rate;
    const block_align: usize = t.start.block_align;
    try checkRecordSamples(c, t, rec);
    const sink: TrackSink = .{ .c = c, .t = t };
    const written_time = t.writtenTime();
    if (!h.flags.timestamp_error) t.received_time = h.capture_qpc -| c.recording.start_qpc;
    if (t.aligner.idle()) logMissing(c, t.file_name, "No audio", written_time, t.received_time, min_missing);
    const restarts = t.aligner.stats.restarts;
    const invalid_samples = t.invalid_samples;
    const max = resample.Aligner.maxPacketFrames(rate);
    var offset: u32 = 0;
    while (offset < h.frames) {
        const n = @min(max, h.frames - offset);
        const slots = t.aligner.reserve(c.kernel, n, sink);
        if (rec.samples) |bytes| t.invalid_samples += toFloats(t, n, bytes[offset * block_align ..][0 .. n * block_align], slots);
        var piece_source = source;
        piece_source.offset = offset;
        t.aligner.push(c.kernel, .{
            .first_frame = h.first_frame + offset,
            .capture_qpc = h.capture_qpc + @as(u64, offset) * 10_000_000 / rate,
            .source = piece_source,
            .frames = n,
            .silent = rec.samples == null,
            .timestamp_error = h.flags.timestamp_error,
            .discontinuity = h.flags.discontinuity and offset == 0,
        }, sink);
        offset += n;
    }
    const at = @max(t.received_time, written_time);
    t.received_faults.restarts.add(at, t.aligner.stats.restarts - restarts);
    t.received_faults.invalid_samples.add(at, t.invalid_samples - invalid_samples);
    if (h.flags.discontinuity) t.received_faults.discontinuities.add(at, 1);
    if (h.flags.timestamp_error) t.received_faults.timestamp_errors.add(at, 1);
    if (!h.flags.timestamp_error and t.first_frame_qpc == 0) t.first_frame_qpc = h.capture_qpc;
}

/// A record's samples are as many as its frames, in its track's format.
fn checkRecordSamples(c: *Compressor, t: *const OutTrack, rec: RecordIterator.Item) Corrupt!void {
    const bytes = rec.samples orelse return;
    if (bytes.len != @as(usize, rec.record.frames) * t.start.block_align)
        return c.corrupt(.{ .record_size = .{ .track = t.id, .bytes = @intCast(bytes.len), .frames = rec.record.frames } });
}

/// Recovering: the samples of the queued packets in a chunk from before the checkpoint.
fn refillChunk(c: *Compressor, h: journal.Header, payload: []const u8) Corrupt!void {
    // Its track may have been added again since (a new id), having queued nothing from here.
    const t = for (c.tracks.items) |*t| {
        if (t.id == h.track) break t;
    } else return;
    var records: RecordIterator = .{ .c = c, .payload = payload };
    var index: u32 = 0;
    const block_align: usize = t.start.block_align;
    while (try records.next()) |rec| : (index += 1) {
        // The record's pieces (see pushRecord) still queued.
        while (t.aligner.missing()) |p| {
            if (p.source.seq != h.journal_seq or p.source.index != index) break;
            const r = rec.record;
            if (@as(u64, p.source.offset) + p.frames > r.frames or p.first_frame != r.first_frame + p.source.offset)
                return c.corrupt(.{ .packet_mismatch = .{ .track = t.id, .chunk = h.journal_seq, .record = index } });
            try checkRecordSamples(c, t, rec);
            const slots = t.aligner.missingSlots();
            // Its invalid samples were counted before the crash.
            if (rec.samples) |bytes|
                _ = toFloats(t, p.frames, bytes[p.source.offset * block_align ..][0 .. p.frames * block_align], slots)
            else for (slots) |s| @memset(s, 0);
            t.aligner.refilled();
        }
        if (t.aligner.missing() == null) return;
    }
}

fn findTrack(c: *Compressor, id: u32) Corrupt!*OutTrack {
    for (c.tracks.items) |*t| if (t.id == id) return t;
    return c.corrupt(.{ .unknown_track = .{ .track = id } });
}

/// A track's format and names are ones the compressor takes (it wrote them, so anything else
/// is damage).
fn checkTrackStart(c: *Compressor, id: u32, start: journal.TrackStart) Corrupt!void {
    const size: u32 = switch (start.sample) {
        .f32, .i32 => 4,
        .i24 => 3,
        .i16 => 2,
        _ => return c.corrupt(trackFormat(id, start)),
    };
    if (start.channels == 0 or start.channels > flac.max_channels or start.rate == 0 or start.rate > flac.max_sample_rate or start.block_align != size * start.channels)
        return c.corrupt(trackFormat(id, start));
    if (start.device_name_len > max_device_name or start.file_name_len == 0 or start.file_name_len > max_file_name)
        return c.corrupt(.{ .track_names = .{ .track = id } });
}

fn trackFormat(id: u32, start: journal.TrackStart) Corruption {
    return .{ .track_format = .{ .track = id, .sample = @backingInt(start.sample), .channels = start.channels, .rate = start.rate, .block_align = start.block_align } };
}

/// A track's file name is one uniqueFileName could have made: a name, not a path. And it fits
/// the folder, which may have been moved to a longer path since.
fn checkFileName(c: *Compressor, id: u32, name: []const u8) Corrupt!void {
    const ok = std.unicode.wtf8ValidateSlice(name) and std.mem.indexOfAny(u8, name, "\\/:") == null and
        !std.mem.eql(u8, name, ".") and !std.mem.eql(u8, name, "..");
    if (!ok) return c.corrupt(.{ .track_names = .{ .track = id } });
    if (c.recording.dir.len + 1 + name.len > max_path) return c.corrupt(.{ .track_path = .{ .track = id } });
}

/// The longest names a track start has: see writeTrackStart and uniqueFileName.
const max_device_name = 1024;
const max_file_name = 128 + 32;

fn startTrack(c: *Compressor, h: journal.Header, payload: []const u8) Corrupt!void {
    const gpa = c.allocator();
    if (payload.len < @sizeOf(journal.TrackStart)) return c.corrupt(.{ .track_start_size = .{ .track = h.track, .bytes = @intCast(payload.len) } });
    const start = std.mem.bytesToValue(journal.TrackStart, payload[0..@sizeOf(journal.TrackStart)]);
    try checkTrackStart(c, h.track, start);
    const strings = payload[@sizeOf(journal.TrackStart)..];
    if (strings.len != @as(usize, start.device_name_len) + start.file_name_len) return c.corrupt(.{ .track_start_size = .{ .track = h.track, .bytes = @intCast(payload.len) } });
    const file_name = strings[start.device_name_len..];
    try checkFileName(c, h.track, file_name);
    // The same device added again: its file carries on, with silence for the time it was gone
    // (the window's thread only gives the same name to the same device and format). Its
    // aligner places it by its capture times again.
    for (c.tracks.items) |*old| if (std.mem.eql(u8, old.file_name, file_name)) {
        if (!old.ended or old.start.rate != start.rate or old.start.channels != start.channels or old.start.sample != start.sample)
            return c.corrupt(.{ .track_reuse = .{ .track = h.track } });
        old.id = h.track;
        old.start = start;
        old.ended = false;
        return;
    };
    const format: flac.Format = .{ .sample_rate = start.rate, .channels = start.channels, .bits = 24 };
    var t: OutTrack = .{
        .id = h.track,
        .start = start,
        .device_name = gpa.dupe(u8, strings[0..start.device_name_len]) catch @panic("out of memory"),
        .file_name = gpa.dupe(u8, file_name) catch @panic("out of memory"),
        .file = null,
        .encoder = gpa.create(flac.Encoder) catch @panic("out of memory"),
        .samples = gpa.alloc(i32, @as(usize, flac.block_size) * start.channels) catch @panic("out of memory"),
        .out = gpa.alloc(u8, write_buffer_len + flac.Encoder.maxFrameLen(format)) catch @panic("out of memory"),
        .aligner = .init(start.channels, start.rate, resample.Aligner.Buffers.init(gpa, start.channels, start.rate) catch @panic("out of memory"), c.recording.start_qpc),
    };
    t.encoder.* = .init(format);
    // The header first, with nothing known yet, so the file decodes even if it's never
    // finished; finalizeTrack rewrites it.
    flac.writeHeader(t.out[0..flac.header_len], format, .{}, &.{});
    t.out_len = flac.header_len;
    var path_buf: PathBuf = undefined;
    const path = joinPath(&path_buf, c.recording.dir, t.file_name);
    // Recovering, a partial file from before the crash is redone: nothing of it was
    // checkpointed, or this chunk would be before the checkpoint.
    const disposition: win32.FILE_CREATION_DISPOSITION = if (c.recording.recovering) .CREATE_ALWAYS else .CREATE_NEW;
    const file = win32.CreateFileW(path, .{ .FILE_WRITE_DATA = 1 }, .{ .READ = 1 }, null, disposition, .{ .FILE_ATTRIBUTE_NORMAL = 1 }, null);
    if (file == win32.INVALID_HANDLE_VALUE) {
        const err = win32.GetLastError();
        c.tracks.append(gpa, t) catch @panic("out of memory");
        return trackFailed(c, &c.tracks.items[c.tracks.items.len - 1], .create, err);
    }
    t.file = file;
    c.tracks.append(gpa, t) catch @panic("out of memory");
}

fn findVideo(c: *Compressor, id: u32) ?*VideoOut {
    for (c.video_tracks.items) |*t| if (t.id == id) return t;
    return null;
}

/// A video track's start is one the compressor takes (it wrote it).
fn checkVideoTrackStart(c: *Compressor, id: u32, start: journal.VideoTrackStart) Corrupt!void {
    if (start.codec != .h264 or start.width == 0 or start.height == 0 or start.width > 1 << 14 or start.height > 1 << 14 or
        start.fps_num == 0 or start.fps_den == 0 or std.enums.tagName(mp4.Color, start.color) == null or
        std.enums.tagName(journal.VideoTrackStart.Source, start.source) == null)
        return c.corrupt(.{ .video_track_format = .{ .track = id } });
    if (start.device_name_len > max_device_name or start.file_name_len == 0 or start.file_name_len > max_file_name or
        start.encoder_name_len > max_encoder_name or start.novideo_len > max_novideo)
        return c.corrupt(.{ .track_names = .{ .track = id } });
}

/// Left in the codebase to test the quit codepath when the compressor isn't finished flushing:
/// true, it pauses 200 ms after each journal chunk, falling behind while recording, so finishing
/// takes long enough to see the closing state, Force Quit and its countdown. Not in the tests,
/// which replay thousands of chunks.
const simulate_slow_compressor = false;

/// The longest encoder name a video track start has: TrackInfo.Video's.
const max_encoder_name = @typeInfo(@FieldType(TrackInfo.Video, "encoder_buf")).array.len;

/// The biggest "NO VIDEO" run a video track start has (see journal.VideoTrackStart): an
/// encoder's keyframe of one flat picture is a few KB, its repeats a few bytes each. It bounds
/// what a damaged start or checkpoint makes the compressor allocate. A webcam whose encoder
/// makes a bigger one fails (see video.makeNoVideo).
pub const max_novideo = 1 << 20;

/// A video track with its names and "NO VIDEO" picture allocated (unfilled) and nothing
/// written yet.
fn newVideo(c: *Compressor, id: u32, start: journal.VideoTrackStart) VideoOut {
    const gpa = c.allocator();
    const novideo = gpa.alloc(u8, start.novideo_len) catch @panic("out of memory");
    return .{
        .id = id,
        .start = start,
        .device_name = gpa.alloc(u8, start.device_name_len) catch @panic("out of memory"),
        .file_name = gpa.alloc(u8, start.file_name_len) catch @panic("out of memory"),
        .encoder_name = gpa.alloc(u8, start.encoder_name_len) catch @panic("out of memory"),
        .novideo = novideo,
        // Its handle is set when the file's open (VideoOut.Phase.open).
        .writer = .init(undefined, gpa.alloc(u8, video_write_buffer_len) catch @panic("out of memory")),
        .muxer = .{
            .width = start.width,
            .height = start.height,
            .color = start.color,
            .nominal_duration = @intCast(@min(std.math.maxInt(u32), @as(u64, mp4.timescale) * start.fps_den / start.fps_num)),
            .novideo = novideo,
            .seek_points = .{ .buf = gpa.alloc(mp4.SeekPoint, seek_points_len) catch @panic("out of memory") },
        },
    };
}

fn startVideo(c: *Compressor, h: journal.Header, payload: []const u8) Corrupt!void {
    const gpa = c.allocator();
    const size = @sizeOf(journal.VideoTrackStart);
    if (payload.len < size) return c.corrupt(.{ .track_start_size = .{ .track = h.track, .bytes = @intCast(payload.len) } });
    const start = std.mem.bytesToValue(journal.VideoTrackStart, payload[0..size]);
    try checkVideoTrackStart(c, h.track, start);
    const strings = payload[size..];
    if (strings.len != @as(usize, start.device_name_len) + start.file_name_len + start.encoder_name_len + start.novideo_len)
        return c.corrupt(.{ .track_start_size = .{ .track = h.track, .bytes = @intCast(payload.len) } });
    const file_name = strings[start.device_name_len..][0..start.file_name_len];
    try checkFileName(c, h.track, file_name);
    if (findVideo(c, h.track) != null) return c.corrupt(.{ .track_reuse = .{ .track = h.track } });
    // The same webcam added again: its file carries on after the gap (the window's thread
    // only gives the same name to the same device at the same size). The file keeps what it
    // started with (its names and details, for its tags); this capture's frames are numbered
    // from 0 again, and its refusals counted from 0.
    for (c.video_tracks.items) |*old| if (std.mem.eql(u8, old.file_name, file_name)) {
        const resumable = switch (old.phase) {
            .paused, .failed => true,
            .unopened, .open, .ended => false,
        };
        if (!resumable or old.start.width != start.width or old.start.height != start.height)
            return c.corrupt(.{ .track_reuse = .{ .track = h.track } });
        old.id = h.track;
        old.counts.next_number = null;
        old.counts.refused = null;
        // A track that failed stays failed: its file was closed as far as it got.
        if (old.phase == .paused) old.phase = .open;
        return;
    };
    var t = newVideo(c, h.track, start);
    @memcpy(@constCast(t.device_name), strings[0..start.device_name_len]);
    @memcpy(@constCast(t.file_name), file_name);
    const encoder_at = start.device_name_len + start.file_name_len;
    @memcpy(@constCast(t.encoder_name), strings[encoder_at..][0..start.encoder_name_len]);
    @memcpy(@constCast(t.novideo), strings[encoder_at + start.encoder_name_len ..]);
    var path_buf: PathBuf = undefined;
    const path = joinPath(&path_buf, c.recording.dir, t.file_name);
    // Recovering, a partial file from before the crash is redone: nothing of it was
    // checkpointed, or this chunk would be before the checkpoint.
    const disposition: win32.FILE_CREATION_DISPOSITION = if (c.recording.recovering) .CREATE_ALWAYS else .CREATE_NEW;
    const file = win32.CreateFileW(path, .{ .FILE_WRITE_DATA = 1 }, .{ .READ = 1 }, null, disposition, .{ .FILE_ATTRIBUTE_NORMAL = 1 }, null);
    if (file == win32.INVALID_HANDLE_VALUE) {
        const err = win32.GetLastError();
        c.video_tracks.append(gpa, t) catch @panic("out of memory");
        return videoFailed(c, &c.video_tracks.items[c.video_tracks.items.len - 1], .create, @backingInt(err), null);
    }
    t.phase = .open;
    t.writer.handle = file;
    c.video_tracks.append(gpa, t) catch @panic("out of memory");
}

/// Recovering: opens a track's file to carry on writing at `len` (what the checkpoint says it
/// had). What's after stays until it's written over, and the file is cut to its end when it's
/// finished: should recovery fail before then, the file keeps all it had. Fails if it's
/// shorter than `len`: it isn't the file the checkpoint knew. With `create`, a missing file
/// is made (for a file the checkpoint has nothing of).
fn reopenAt(c: *Compressor, name: []const u8, len: u64, create: bool) error{ Windows, TooShort }!win32.HANDLE {
    var path_buf: PathBuf = undefined;
    const path = joinPath(&path_buf, c.recording.dir, name);
    const disposition: win32.FILE_CREATION_DISPOSITION = if (create) .OPEN_ALWAYS else .OPEN_EXISTING;
    const h = win32.CreateFileW(path, .{ .FILE_READ_DATA = 1, .FILE_WRITE_DATA = 1 }, .{ .READ = 1 }, null, disposition, .{ .FILE_ATTRIBUTE_NORMAL = 1 }, null);
    if (h == win32.INVALID_HANDLE_VALUE) return error.Windows;
    errdefer win32.closeHandle(h);
    var size: win32.LARGE_INTEGER = undefined;
    if (0 == win32.GetFileSizeEx(h, &size)) return error.Windows;
    if (@as(u64, @intCast(size.QuadPart)) < len) return error.TooShort;
    if (0 == win32.SetFilePointerEx(h, .{ .QuadPart = @intCast(len) }, null, win32.FILE_BEGIN)) return error.Windows;
    return h;
}

/// The Windows error for a failed reopenAt (TooShort is ERROR_INVALID_DATA).
fn reopenError(err: error{ Windows, TooShort }) win32.WIN32_ERROR {
    return switch (err) {
        error.Windows => win32.GetLastError(),
        error.TooShort => win32.ERROR_INVALID_DATA,
    };
}

/// A frame to its track's MP4, in the order the encoder gave it, shown at its capture time on
/// the recording's timeline. `place` is its chunk's, for the checkpoint (see VideoOut).
fn pushFrame(c: *Compressor, t: *VideoOut, rec: RecordIterator.Item, place: JournalPlace) Corrupt!void {
    const h = rec.record;
    if (h.frames != 1 or rec.samples == null or rec.samples.?.len < @sizeOf(journal.VideoFrame))
        return c.corrupt(.{ .record_size = .{ .track = t.id, .bytes = h.len, .frames = h.frames } });
    const frame = std.mem.bytesToValue(journal.VideoFrame, rec.samples.?[0..@sizeOf(journal.VideoFrame)]);
    const h264 = rec.samples.?[@sizeOf(journal.VideoFrame)..];
    const before = t.counts;
    if (t.counts.next_number) |n| if (h.first_frame < n)
        return c.corrupt(.{ .video_frame_number = .{ .track = t.id, .number = h.first_frame, .expected = n } });
    if (t.counts.refused) |r| {
        if (frame.refused < r) return c.corrupt(.{ .video_refused = .{ .track = t.id, .refused = frame.refused, .before = r } });
        t.counts.dropped_frames += frame.refused - r;
        t.drops.add(h.capture_qpc -| c.recording.start_qpc, frame.refused - r);
    }
    t.counts.next_number = h.first_frame + 1;
    t.counts.refused = frame.refused;
    if (t.phase == .failed) return;
    const start_qpc = c.recording.start_qpc;
    if (h.capture_qpc < start_qpc) {
        t.counts.early_frames += 1;
        return;
    }
    const tag: VideoOut.FrameStart = .{ .place = place, .number = h.first_frame, .counts = before };
    const decode_time = @as(i64, @bitCast(frame.decode_qpc)) - @as(i64, @intCast(start_qpc));
    const time = h.capture_qpc - start_qpc;
    const what, const shown_to = t.shownTo();
    t.muxer.add(c.allocator(), &t.writer.interface, h264, time, decode_time, h.flags.keyframe, tag) catch |err| switch (err) {
        error.WriteFailed => return videoFailed(c, t, .write, @backingInt(t.writer.err.?), h.first_frame),
        error.BadStream => return videoFailed(c, t, .mux, @intFromEnum(FileProblem.MuxError.bad_stream), h.first_frame),
        error.BadSps => return videoFailed(c, t, .mux, @intFromEnum(FileProblem.MuxError.bad_sps), h.first_frame),
        error.OutOfOrder => return videoFailed(c, t, .mux, @intFromEnum(FileProblem.MuxError.out_of_order), h.first_frame),
        error.BadTiming => return videoFailed(c, t, .mux, @intFromEnum(FileProblem.MuxError.bad_timing), h.first_frame),
    };
    // Otherwise it's still waiting for a keyframe.
    if (t.muxer.state == .started and !t.muxer.state.started.rebase) {
        if (shown_to) |from| logMissing(c, t.file_name, what, from, time, t.minMissing());
    }
}

/// Recovering: a video chunk from before where the checkpoint was, for the frames of the
/// fragment its track was making then (VideoOut.replay), added again.
fn refillVideo(c: *Compressor, h: journal.Header, payload: []const u8, place: JournalPlace) Corrupt!void {
    const t = findVideo(c, h.track) orelse return;
    const replay = t.replay orelse return;
    var records: RecordIterator = .{ .c = c, .payload = payload };
    while (try records.next()) |rec| {
        if (rec.record.first_frame >= replay.number) try pushFrame(c, t, rec, place);
    }
}

/// Recovering, past where the checkpoint was: each video track's fragment was made again,
/// all of its frames (the journal had them all).
fn checkReplayed(c: *Compressor) Corrupt!void {
    for (c.video_tracks.items) |*t| if (t.replay) |replay| {
        t.replay = null;
        // A track that failed again on the way (as it had before the crash) has none pending.
        if (t.phase != .failed and t.muxer.pendingFrames() != replay.frames)
            return c.corrupt(.{ .video_replay = .{ .track = t.id, .frames = t.muxer.pendingFrames(), .expected = replay.frames } });
    };
}

/// At the recording's end (`end_qpc`): finished (see finishVideoFile), and closed; one whose
/// webcam is gone shows "NO VIDEO" to the end, as an audio track's silence lasts to it. A
/// track that never had a keyframe has nothing to play: its empty file goes, and that's
/// reported.
fn finalizeVideo(c: *Compressor, t: *VideoOut, end_qpc: u64) void {
    logDroppedFrames(c, t);
    const file = t.file() orelse return;
    if (t.muxer.state == .waiting) return videoFailed(c, t, .mux, @intFromEnum(FileProblem.MuxError.no_keyframe), null);
    const end = end_qpc -| c.recording.start_qpc;
    const what, const shown_to = t.shownTo();
    if (shown_to) |from| logMissing(c, t.file_name, what, from, end, t.minMissing());
    if (finishVideoFile(c, t, file, end)) |err| return videoFailed(c, t, .finish, @backingInt(err), null);
    win32.closeHandle(file);
    t.phase = .ended;
}

/// A video track's file with nothing in it (no keyframe came, or it failed before one): it
/// goes, its failure says why. One that can't be deleted is reported too.
fn removeEmptyVideo(c: *Compressor, t: *const VideoOut) void {
    var path_buf: PathBuf = undefined;
    if (0 == win32.DeleteFileW(joinPath(&path_buf, c.recording.dir, t.file_name)) and win32.GetLastError() != .ERROR_FILE_NOT_FOUND)
        c.recording.warn(.{ .delete_file = .{ .file = .{ .video = t.id }, .err = @backingInt(win32.GetLastError()) } });
}

/// The last fragment (and "NO VIDEO" to `end`, timescale units, if it's paused: see
/// mp4.Muxer.finish) and the seek index written, the file cut there (recovery may have left
/// more after, see reopenAt), the durations and tags written over the init segment, and all
/// of it on the disk. Returns the Windows error, if one stopped it.
fn finishVideoFile(c: *Compressor, t: *VideoOut, file: win32.HANDLE, end: ?u64) ?win32.WIN32_ERROR {
    t.muxer.finish(c.allocator(), &t.writer.interface, end) catch |err| return switch (err) {
        error.WriteFailed => t.writer.err.?,
        // Its "NO VIDEO" picture isn't H.264 the file can take (the encoder's, checked when
        // it was made: a damaged journal or checkpoint).
        error.BadStream, error.BadSps => win32.ERROR_INVALID_DATA,
    };
    t.writer.interface.flush() catch return t.writer.err.?;
    if (0 == win32.SetEndOfFile(file)) return win32.GetLastError();
    var tags_buf: [mp4.tags_area]u8 = undefined;
    var tags: [max_video_tags]mp4.Tag = undefined;
    const p = t.muxer.patches(videoTags(c, t, &tags_buf, &tags));
    if (!writeAt(file, p.mvhd_duration.offset, &p.mvhd_duration.bytes) or
        !writeAt(file, p.tkhd_duration.offset, &p.tkhd_duration.bytes) or
        !writeAt(file, p.mehd_duration.offset, &p.mehd_duration.bytes) or
        !writeAt(file, p.tags.offset, &p.tags.bytes))
        return win32.GetLastError();
    if (0 == win32.FlushFileBuffers(file)) return win32.GetLastError();
    return null;
}

const max_video_tags = 16;

/// A video track's details, for its file's tags (see trackTags for the FLAC files'): what's
/// known about it beyond the video. Values are bounded (the device name to 1024 bytes, see
/// writeTrackStart), so they fit mp4.tags_area.
fn videoTags(c: *Compressor, t: *const VideoOut, buf: *[mp4.tags_area]u8, tags: *[max_video_tags]mp4.Tag) []const mp4.Tag {
    const r = c.recording;
    const m = &t.muxer;
    var w: std.Io.Writer = .fixed(buf);
    var n: usize = 0;
    const Add = struct {
        fn add(wr: *std.Io.Writer, out: *[max_video_tags]mp4.Tag, i: *usize, name: []const u8, comptime fmt: []const u8, args: anytype) void {
            const at = wr.end;
            wr.print(fmt, args) catch std.debug.panic("MP4 tag values don't fit in {d} bytes", .{mp4.tags_area});
            out[i.*] = .{ .name = name, .value = wr.buffered()[at..] };
            i.* += 1;
        }
    };
    const st = r.started;
    Add.add(&w, tags, &n, mp4.tag_title, "{s}", .{t.device_name});
    Add.add(&w, tags, &n, mp4.tag_date, "{d}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}", .{ st.wYear, st.wMonth, st.wDay, st.wHour, st.wMinute, st.wSecond });
    Add.add(&w, tags, &n, mp4.tag_tool, "{s}", .{t.encoder_name});
    // QPC, 100ns units: the recording's start, where the file's time 0 is, so tracks line up.
    Add.add(&w, tags, &n, "RECORDING_START_QPC", "{d}", .{r.start_qpc});
    // Finished: started (it had a keyframe).
    const started = m.state.started;
    Add.add(&w, tags, &n, "FIRST_CAPTURE_QPC", "{d}", .{r.start_qpc + started.first_time});
    Add.add(&w, tags, &n, "CAPTURED_AS", "{d}x{d} at {d}/{d} fps", .{ t.start.width, t.start.height, t.start.fps_num, t.start.fps_den });
    Add.add(&w, tags, &n, "ENCODER_HARDWARE", "{d}", .{t.start.hardware});
    Add.add(&w, tags, &n, "TARGET_BITRATE", "{d}", .{t.start.bitrate});
    // Frames lost: the encoder dropped (or couldn't take) them; captured before the recording
    // started; or before the first keyframe, which nothing before can be decoded without.
    Add.add(&w, tags, &n, "DROPPED_FRAMES", "{d}", .{t.counts.dropped_frames});
    Add.add(&w, tags, &n, "EARLY_FRAMES", "{d}", .{t.counts.early_frames});
    Add.add(&w, tags, &n, "FRAMES_BEFORE_KEYFRAME", "{d}", .{started.dropped});
    // Finished after a crash, from the journal.
    Add.add(&w, tags, &n, "RECOVERED", "{d}", .{@intFromBool(r.recovering)});
    return tags[0..n];
}

/// The track stops being written (the recording carries on), reported (with the frame it
/// stopped at, if one did). Its file is closed as far as it got: finished, if its frames were
/// the trouble (they're good up to there, and the file can still be written), or else at
/// least on the disk.
fn videoFailed(c: *Compressor, t: *VideoOut, action: FileProblem.Action, err: u32, frame: ?u64) void {
    if (t.phase == .failed) return;
    const file = t.file();
    const problem: FileProblem = .{ .action = action, .err = err };
    t.phase = .{ .failed = problem };
    if (problem.retryable()) c.retryable = true;
    c.recording.fail(t.id, if (action == .mux) .{ .video_mux = .{ .err = @enumFromInt(err), .frame = frame } } else .{ .track_file = problem });
    logFailures(c);
    if (file) |f| {
        // As far as it got is good: finished, as at its end, when the frames were the trouble.
        // If finishing (or the flush) fails too, the file is as far as it got, and that's
        // reported as well: it has no seek index, or not all of it is on the disk.
        const finish_err: ?win32.WIN32_ERROR = if (action == .mux and t.muxer.state == .started)
            finishVideoFile(c, t, f, null)
        else if (0 == win32.FlushFileBuffers(f)) win32.GetLastError() else null;
        if (finish_err) |e| {
            c.recording.report(.{ .id = t.id, .problem = .{ .track_file = .{ .action = .finish, .err = @backingInt(e) } }, .stops = false });
            logFailures(c);
        }
        win32.closeHandle(f);
        // Nothing written (it failed before its first keyframe): no empty file left.
        if (t.muxer.state == .waiting) removeEmptyVideo(c, t);
    }
    t.muxer.discardPending();
}

fn trackFailed(c: *Compressor, t: *OutTrack, action: FileProblem.Action, err: win32.WIN32_ERROR) void {
    if (t.failure != null) return;
    t.failure = .{ .action = action, .err = @backingInt(err) };
    if (t.failure.?.retryable()) c.retryable = true;
    c.recording.fail(t.id, .{ .track_file = t.failure.? });
    logFailures(c);
}

fn encodeStaged(c: *Compressor, t: *OutTrack) void {
    if (t.staged == 0) return;
    t.out_len += t.encoder.encode(t.samples[0..t.staged], t.out[t.out_len..]);
    t.staged = 0;
    if (t.out_len >= write_buffer_len) flushTrack(c, t);
}

fn flushTrack(c: *Compressor, t: *OutTrack) void {
    const file = t.file orelse {
        t.out_len = 0;
        return;
    };
    var done: usize = 0;
    while (done < t.out_len) {
        var n: u32 = undefined;
        if (0 == win32.WriteFile(file, t.out[done..].ptr, @intCast(t.out_len - done), &n, null)) {
            trackFailed(c, t, .write, win32.GetLastError());
            win32.closeHandle(file);
            t.file = null;
            break;
        }
        done += n;
        t.file_len += n;
    }
    t.out_len = 0;
}

/// At the recording's end: everything the aligner holds out, silence to `end_qpc` so every
/// track ends with the recording, then the rest written, the header completed (lengths,
/// tags), and all of it on the disk.
fn finalizeTrack(c: *Compressor, t: *OutTrack, end_qpc: u64) void {
    if (t.aligner.idle()) logMissing(c, t.file_name, "No audio", t.writtenTime(), end_qpc -| c.recording.start_qpc, min_missing);
    t.aligner.finish(c.kernel, end_qpc, TrackSink{ .c = c, .t = t });
    logFaults(c, t);
    encodeStaged(c, t);
    flushTrack(c, t);
    const file = t.file orelse return;
    // Recovery may have left more after (see reopenAt).
    if (0 == win32.SetEndOfFile(file)) {
        trackFailed(c, t, .finish, win32.GetLastError());
        win32.closeHandle(file);
        t.file = null;
        return;
    }
    var header: [flac.header_len]u8 = undefined;
    const tags = trackTags(c, t);
    flac.writeHeader(&header, t.encoder.format, t.encoder.info, &tags);
    if (!writeAt(file, 0, &header) or 0 == win32.FlushFileBuffers(file))
        trackFailed(c, t, .finish, win32.GetLastError());
    win32.closeHandle(file);
    t.file = null;
}

/// A record's samples (`frames` of them, as captured) into the aligner's float slots. Returns
/// how many floats weren't numbers (silenced).
fn toFloats(t: *const OutTrack, frames: u32, bytes: []const u8, slots: [2][]f32) u64 {
    if (bytes.len != @as(usize, frames) * t.start.block_align) std.debug.panic("journal: audio record has {d} bytes for {d} frames", .{ bytes.len, frames });
    var invalid: u64 = 0;
    switch (t.start.sample) {
        inline .f32, .i16, .i24, .i32 => |st| {
            const size = switch (st) {
                .f32, .i32 => 4,
                .i16 => 2,
                .i24 => 3,
                else => comptime unreachable,
            };
            var i: usize = 0;
            for (slots) |slot| for (slot) |*o| {
                const b = bytes[i * size ..][0..size];
                i += 1;
                o.* = switch (st) {
                    .f32 => blk: {
                        const v: f32 = @bitCast(std.mem.readInt(u32, b, .little));
                        if (!std.math.isFinite(v)) {
                            invalid += 1;
                            break :blk 0;
                        }
                        break :blk v;
                    },
                    .i16 => @as(f32, @floatFromInt(std.mem.readInt(i16, b, .little))) / 32768.0,
                    .i24 => @as(f32, @floatFromInt(std.mem.readInt(i24, b, .little))) / 8388608.0,
                    .i32 => @floatCast(@as(f64, @floatFromInt(std.mem.readInt(i32, b, .little))) / 2147483648.0),
                    else => comptime unreachable,
                };
            };
        },
        _ => unreachable, // checkTrackFormat
    }
    return invalid;
}

/// A track's details, for its file's header: what's known about it beyond the audio (the
/// header has the format and length). Standard tags where there's one (TITLE, DATE), plain
/// names otherwise. Values are bounded (the device name to 1024 bytes, see writeTrackStart),
/// so they fit flac.tags_area.
fn trackTags(c: *Compressor, t: *const OutTrack) flac.Tags {
    const r = c.recording;
    const start = t.start;
    var tags: flac.Tags = .{};
    tags.add("TITLE", "{s}", .{t.device_name});
    const st = r.started;
    tags.add("DATE", "{d}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}", .{ st.wYear, st.wMonth, st.wDay, st.wHour, st.wMinute, st.wSecond });
    // QPC, 100ns units: where every track's first sample is on the system clock, so tracks
    // line up (they all start there).
    tags.add("RECORDING_START_QPC", "{d}", .{r.start_qpc});
    if (start.device_format_known != 0) {
        const df: bb.AudioFormat = .{ .sample = @fromBackingInt(@intCast(start.device_sample)), .bits = start.device_bits, .rate = start.device_rate, .channels = start.device_channels };
        tags.add("DEVICE_FORMAT", "{s}", .{df.text().slice()});
    }
    const captured: bb.AudioFormat = .{
        .sample = if (start.sample == .f32) .float else .integer,
        .bits = switch (start.sample) {
            .i16 => 16,
            .i24 => 24,
            else => 32,
        },
        .rate = start.rate,
        .channels = start.channels,
    };
    tags.add("CAPTURED_AS", "{s}", .{captured.text().slice()});
    // Windows' audio effects bypassed.
    tags.add("RAW", "{d}", .{start.raw});
    if (t.first_frame_qpc != 0) tags.add("FIRST_CAPTURE_QPC", "{d}", .{t.first_frame_qpc});
    // Finished after a crash, from the journal.
    tags.add("RECOVERED", "{d}", .{@intFromBool(r.recovering)});
    // How its device's timing was corrected (see resample.Aligner).
    const stats = &t.aligner.stats;
    tags.add("GAPS", "{d}", .{stats.gaps});
    tags.add("GAP_FRAMES", "{d}", .{stats.gap_frames});
    tags.add("STALLS", "{d}", .{stats.stalls});
    tags.add("STALL_FRAMES", "{d}", .{stats.stall_frames});
    tags.add("DROPS", "{d}", .{stats.drops});
    tags.add("DROP_FRAMES", "{d}", .{stats.drop_frames});
    tags.add("RESTARTS", "{d}", .{stats.restarts});
    tags.add("TIMESTAMP_ERRORS", "{d}", .{stats.timestamp_errors});
    tags.add("DISCONTINUITIES", "{d}", .{stats.discontinuities});
    tags.add("OUTLIERS", "{d}", .{stats.outliers});
    tags.add("RESYNCS", "{d}", .{stats.resyncs});
    tags.add("CLIPPED_SAMPLES", "{d}", .{t.clipped_samples});
    tags.add("INVALID_SAMPLES", "{d}", .{t.invalid_samples});
    if (stats.drift.rate()) |hz| {
        const nominal: f64 = @floatFromInt(start.rate);
        tags.add("MEASURED_RATE_HZ", "{d:.3}", .{hz});
        tags.add("DRIFT_PPM", "{d:.2}", .{(hz / nominal - 1) * 1_000_000});
        if (stats.drift.window_rate_min <= stats.drift.window_rate_max) {
            tags.add("DRIFT_PPM_MIN", "{d:.2}", .{(stats.drift.window_rate_min / nominal - 1) * 1_000_000});
            tags.add("DRIFT_PPM_MAX", "{d:.2}", .{(stats.drift.window_rate_max / nominal - 1) * 1_000_000});
        }
        tags.add("DRIFT_CORRECTED_MS", "{d:.3}", .{(hz / nominal - 1) * stats.drift.span * 1000});
    }
    if (t.failure) |f| tags.add("ERROR", "{f}", .{f});
    return tags;
}

// ---------------------------------------------------------------------------

/// `rec_dir\2026-11-16 15-42-07`, or with " (2)" and so on if that's taken.
fn createDir(gpa: std.mem.Allocator, rec_dir: []const u16, t: win32.SYSTEMTIME, err: *win32.WIN32_ERROR) error{Failed}![:0]const u16 {
    var n: u32 = 1;
    while (true) : (n += 1) {
        var name_buf: [max_dir_name]u8 = undefined;
        const name = if (n == 1)
            std.fmt.bufPrint(&name_buf, "{d}-{d:0>2}-{d:0>2} {d:0>2}-{d:0>2}-{d:0>2}", .{ t.wYear, t.wMonth, t.wDay, t.wHour, t.wMinute, t.wSecond }) catch unreachable
        else
            std.fmt.bufPrint(&name_buf, "{d}-{d:0>2}-{d:0>2} {d:0>2}-{d:0>2}-{d:0>2} ({d})", .{ t.wYear, t.wMonth, t.wDay, t.wHour, t.wMinute, t.wSecond, n }) catch unreachable;
        var dir_buf: PathBuf = undefined;
        const dir = joinPath(&dir_buf, rec_dir, name);
        // The recording keeps it.
        if (try createNewDir(dir, err)) {
            const kept = gpa.allocSentinel(u16, dir.len, 0) catch @panic("out of memory");
            @memcpy(kept, dir);
            return kept;
        }
    }
}

const max_dir_name = "65535-12-31 23-59-59 (4294967295)".len;

/// Opens the recording folder's lock file, held while someone works on the recording (see
/// Recording.lock_file). ERROR_SHARING_VIOLATION: someone already is.
fn lockRecording(dir: []const u16, err: *win32.WIN32_ERROR) error{Failed}!win32.HANDLE {
    var path_buf: PathBuf = undefined;
    const path = joinPath(&path_buf, dir, "recording.lock");
    const h = win32.CreateFileW(path, .{ .DELETE = 1, .FILE_WRITE_DATA = 1 }, .{}, null, .OPEN_ALWAYS, .{ .FILE_ATTRIBUTE_NORMAL = 1, .FILE_FLAG_DELETE_ON_CLOSE = 1 }, null);
    if (h == win32.INVALID_HANDLE_VALUE) {
        err.* = win32.GetLastError();
        return error.Failed;
    }
    return h;
}

/// Whether it was created: false if it already exists.
fn createNewDir(path: [:0]const u16, err: *win32.WIN32_ERROR) error{Failed}!bool {
    if (0 != win32.CreateDirectoryW(path, null)) return true;
    err.* = win32.GetLastError();
    return if (err.* == .ERROR_ALREADY_EXISTS) false else error.Failed;
}

/// A path built on the stack (see joinPath).
pub const PathBuf = [max_path:0]u16;
/// MAX_PATH, less the terminator it counts.
const max_path = 259;
/// A recording's folder's: leaves room for its files' names (see uniqueFileName).
pub const max_dir = max_path - 1 - 64;

/// `dir\name` in `buf`. Paths past MAX_PATH aren't supported (they'd need the \\?\ form).
fn joinPath(buf: *PathBuf, dir: []const u16, name: []const u8) [:0]const u16 {
    if (dir.len + 1 + name.len > buf.len) std.debug.panic("path too long: {f}\\{s}", .{ std.unicode.fmtUtf16Le(dir), name });
    @memcpy(buf[0..dir.len], dir);
    buf[dir.len] = '\\';
    // WTF-16 is never longer than the WTF-8 it came from.
    const n = std.unicode.wtf8ToWtf16Le(buf[dir.len + 1 ..], name) catch std.debug.panic("invalid UTF-8 in file name '{s}'", .{name});
    buf[dir.len + 1 + n] = 0;
    return buf[0 .. dir.len + 1 + n :0];
}

/// A SYSTEMTIME as the journal stores it (journal.FileHeader.started).
fn timeWords(t: win32.SYSTEMTIME) [8]u16 {
    return .{ t.wYear, t.wMonth, t.wDayOfWeek, t.wDay, t.wHour, t.wMinute, t.wSecond, t.wMilliseconds };
}

fn wordsTime(w: [8]u16) win32.SYSTEMTIME {
    return .{ .wYear = w[0], .wMonth = w[1], .wDayOfWeek = w[2], .wDay = w[3], .wHour = w[4], .wMinute = w[5], .wSecond = w[6], .wMilliseconds = w[7] };
}

/// QueryPerformanceCounter in 100ns units, the unit WASAPI's timestamps use.
pub fn qpc100ns() u64 {
    var count: win32.LARGE_INTEGER = undefined;
    if (0 == win32.QueryPerformanceCounter(&count)) win32.panicWin32("QueryPerformanceCounter", win32.GetLastError());
    return @intCast(@as(u128, @intCast(count.QuadPart)) * 10_000_000 / qpcFrequency());
}

/// Fixed at boot: read once (by whichever thread first needs it; they'd all read the same).
var qpc_frequency: std.atomic.Value(u64) = .init(0);

fn qpcFrequency() u64 {
    const known = qpc_frequency.load(.monotonic);
    if (known != 0) return known;
    var freq: win32.LARGE_INTEGER = undefined;
    if (0 == win32.QueryPerformanceFrequency(&freq)) win32.panicWin32("QueryPerformanceFrequency", win32.GetLastError());
    qpc_frequency.store(@intCast(freq.QuadPart), .monotonic);
    return @intCast(freq.QuadPart);
}

/// A Win32 slim reader/writer lock, used exclusively. Zero-initialized, no cleanup.
pub const Lock = struct {
    srw: win32.RTL_SRWLOCK = .{ .Ptr = null },

    pub fn lock(l: *Lock) void {
        win32.AcquireSRWLockExclusive(&l.srw);
    }
    pub fn unlock(l: *Lock) void {
        win32.ReleaseSRWLockExclusive(&l.srw);
    }
};

/// The allocator for the Recording itself, and for everything in release builds. Set once at
/// startup, before any recording.
pub var global_gpa: std.mem.Allocator = undefined;

const builtin = @import("builtin");
const std = @import("std");
const win32 = @import("win32").everything;
const wintrace = @import("wintrace");
const bb = @import("bb.zig");
const flac = @import("flac.zig");
const journal = @import("journal.zig");
const mp4 = @import("mp4.zig");
const resample = @import("resample.zig");
const wasapi = @import("wasapi.zig");

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

// Crash recovery: a recording interrupted at any point and recovered gives exactly the files
// the same recording would have given uninterrupted. The pipeline is deterministic, so
// "exactly" is byte for byte.
//
// A simulated session (tracks with drift, jitter, lost packets, a device restart, silence,
// wrong timestamps, a track that goes and comes back, and a webcam's video with dropped frames
// that goes and comes back to a new file) is written to a journal by the real
// writer code and compressed by the real compressor, interleaved on one thread as the two
// threads would interleave live, with checkpoints along the way. At the crash point the
// recording's folder is copied as a crash would leave it: what's on disk, nothing the
// compressor still held in memory. The original then carries on as if the writer had stopped
// there (the journal ends at the same chunk, no recording_end) and finishes; the copy is
// recovered. Both have read the same journal, so their files must be identical.

const test_rate = 16000;
/// 10 ms, a tick of the simulation: each track captures one packet a tick.
const test_packet = 160;
const test_ticks = 800;
/// Small, so the journal wraps and moves on to new files (twice the size) many times.
const test_journal_capacity = 64 << 10;
/// Smaller than chunk_max_bytes, so a writer pass splits a track's records into chunks.
const test_chunk_bytes = 3000;
/// The writer writes every this many ticks, the compressor reads every this many, and
/// checkpoints every this many.
const writer_every = 5;
const compressor_every = 7;
const checkpoint_every = 50;
/// The journal is flushed every this many ticks (the compressor only sees what's flushed).
/// Not a multiple of checkpoint_every, so checkpoints come between flushes.
const flush_every = 30;

const SimTrack = struct {
    name: []const u8,
    file_name: []const u8,
    input: Input,
    ppm: f64,
    /// When the device is there, in ticks: [from, to). Each span is a track_start (the same
    /// file carried on) to a track_end.
    spans: []const [2]u32,
    /// Packets lost (the position skips) from this tick, for this many.
    lost_at: ?u32 = null,
    lost_count: u32 = 5,
    /// The device restarts (its position goes back to 0) at this tick.
    restart_at: ?u32 = null,
    /// Digital silence (no samples) over these ticks.
    silent: ?[2]u32 = null,
    /// Every this many packets has a timestamp Windows says is wrong.
    timestamp_error_every: ?u32 = null,
    tone_hz: f64,

    id: u32 = 0,
    seq: u32 = 0,
    position: u64 = 0,
    /// The device's own time, seconds.
    t: f64 = 0,
    packets: u32 = 0,
    lost_since: bool = false,
    pending: std.ArrayList(u8) = .empty,

    fn active(st: *const SimTrack, tick: u32) bool {
        for (st.spans) |s| if (tick >= s[0] and tick < s[1]) return true;
        return false;
    }
};

const sim_tracks = [_]SimTrack{
    .{
        .name = "Mic A",
        .file_name = "Mic A.flac",
        .input = .{ .sample = .f32, .channels = 2, .rate = test_rate, .block_align = 8 },
        .ppm = 42,
        .spans = &.{.{ 0, test_ticks }},
        .tone_hz = 440,
    },
    .{
        .name = "Mic B",
        .file_name = "Mic B.flac",
        .input = .{ .sample = .i16, .channels = 1, .rate = test_rate, .block_align = 2 },
        .ppm = -30,
        .spans = &.{.{ 0, test_ticks }},
        .lost_at = 300,
        .restart_at = 500,
        .silent = .{ 600, 650 },
        .tone_hz = 330,
    },
    .{
        .name = "Output",
        .file_name = "Output.flac",
        .input = .{ .sample = .f32, .channels = 1, .rate = test_rate, .block_align = 4 },
        .ppm = 10,
        .spans = &.{ .{ 100, 350 }, .{ 550, test_ticks } },
        .timestamp_error_every = 37,
        .tone_hz = 550,
    },
};

/// A webcam: a frame every video_every ticks (about 33 fps), as an encoder with B-frames would
/// give them (see shownAs), a keyframe every keyframe_every frames. Each span is a new file.
const SimVideo = struct {
    spans: []const [2]u32 = &.{ .{ 50, 400 }, .{ 450, 600 }, .{ 605, 640 }, .{ 650, 720 }, .{ 730, 780 } },
    /// The last span is the first's webcam added again: its file carries on after the gap
    /// (paused from tick 400 to 730, "NO VIDEO" shown), and it's gone again before the
    /// recording ends ("NO VIDEO" to the end). The others fail (see below), each in a file of
    /// its own.
    file_names: []const []const u8 = &.{ "Cam.mp4", "Cam (2).mp4", "Cam (3).mp4", "Cam (4).mp4", "Cam.mp4" },
    /// This span's encoder gives an SPS that can't be read: its track fails at its first
    /// frame, and the recording (and its recovery) carries on.
    bad_sps_span: usize = 1,
    /// This span's encoder gives a frame decoded no later than the one before, at this tick:
    /// its track fails there, its file finished as far as it got.
    out_of_order_span: usize = 3,
    out_of_order_at: u32 = 690,
    /// This span's encoder never gives a keyframe: no video, its file removed (at the
    /// recording's end: until then the webcam could come back). Checkpoints come while it's
    /// open (650) and paused (700).
    no_keyframe_span: usize = 2,
    /// The last frame's decode time, for out_of_order_at.
    last_decode: u64 = 0,
    /// The encoder refuses frames (it's busy) from this tick, for this many.
    dropped_at: u32 = 250,
    dropped_count: u32 = 3,

    id: u32 = 0,
    seq: u32 = 0,
    /// Frames the encoder gave, and refused, since the capture started.
    number: u64 = 0,
    refused: u64 = 0,
    span: usize = 0,
    pending: std.ArrayList(u8) = .empty,

    const video_every = 3;
    /// Three seconds of frames: longer than the aligners hold back (so it's the video's
    /// pending fragment that sets how far back recovery starts), as real encoders' often are.
    const keyframe_every = 100;
    const sim_sps = [_]u8{ 0x67, 0x64, 0x00, 0x28, 0xac, 0xb4, 0x03, 0xc0, 0x11, 0x3f, 0x2e, 0x02, 0x20, 0x00, 0x00, 0x03, 0x00, 0x20, 0x00, 0x00, 0x07, 0x81, 0xb4, 0x28, 0x4d, 0x40 };
    const sim_pps = [_]u8{ 0x68, 0xee, 0x06, 0xf2, 0xc0 };
    /// Its encoder's "NO VIDEO" run: a keyframe (its SPS and PPS, and a slice), then a frame
    /// half a second later. The keyframe is smaller than any of the webcam's (see
    /// expectCamCarriedOn).
    const novideo_key = [_]u8{ 0, 0, 0, 1 } ++ sim_sps ++ [_]u8{ 0, 0, 0, 1 } ++ sim_pps ++ [_]u8{ 0, 0, 0, 1, 0x65, 0x88, 0x84, 0x21, 0xa0 };
    const novideo_next = [_]u8{ 0, 0, 0, 1, 0x41, 0x9a, 0x21 };
    const novideo = std.mem.toBytes(mp4.NoVideoRun{ .interval = 5_000_000, .frames = 2 }) ++
        std.mem.toBytes(mp4.NoVideoFrame{ .len = novideo_key.len, .keyframe = 1, .shown = 0, .decode = 0 }) ++ novideo_key ++
        std.mem.toBytes(mp4.NoVideoFrame{ .len = novideo_next.len, .keyframe = 0, .shown = 5_000_000, .decode = 5_000_000 }) ++ novideo_next;

    fn active(v: *const SimVideo, tick: u32) bool {
        for (v.spans) |sp| if (tick >= sp[0] and tick < sp[1]) return true;
        return false;
    }

    /// How many frames after (or before) the `number`th frame given it's shown: in each
    /// keyframe's run, frames 2, 1, 4, 3, ... (a frame is decoded before the B-frame shown
    /// ahead of it), the run's last as it is.
    fn shownAs(number: u64) i64 {
        const k = number % keyframe_every;
        if (k == 0 or k == keyframe_every - 1) return 0;
        return if (k % 2 == 1) 1 else -1;
    }
};

/// The session's writer side: the tracks, captured and written to the journal by the real
/// writer functions.
const Sim = struct {
    gpa: std.mem.Allocator,
    tracks: [sim_tracks.len]SimTrack = sim_tracks,
    video: SimVideo = .{},
    /// When the session started: its captures are timed from here. In the recent past, as
    /// a live session's are by the time the writer writes them (see crashAndRecover).
    start_qpc: u64,
    next_id: u32 = 1,
    rng: std.Random.DefaultPrng = .init(7),

    fn deinit(s: *Sim) void {
        for (&s.tracks) |*st| st.pending.deinit(s.gpa);
        s.video.pending.deinit(s.gpa);
    }

    /// Captures a tick's packets, and writes what the writer would write then.
    fn tick(s: *Sim, r: *Recording, tick_n: u32) !void {
        for (&s.tracks) |*st| {
            for (st.spans) |span| if (tick_n == span[0]) {
                // Added (again): a new id, the same file, its position from 0.
                st.id = s.next_id;
                s.next_id += 1;
                st.seq = 0;
                st.position = 0;
                st.t = @as(f64, @floatFromInt(tick_n)) / 100;
                var tw: AudioPoolSource = .{
                    .recording = r,
                    .id = st.id,
                    .info = .{ .media = .{ .audio = .{ .input = st.input, .device_format = null, .raw = false } }, .device_id = "", .device_name = st.name },
                    .device_name = st.name,
                    .file_name = st.file_name,
                    .ring = undefined,
                    .ring_capacity = .init(0),
                    .writer_ring = undefined,
                };
                writeTrackStart(r, &tw);
                st.seq = tw.seq;
            };
            if (st.active(tick_n)) try s.capture(st, tick_n);
            for (st.spans) |span| if (tick_n + 1 == span[1]) {
                // Gone: what it gave, then its end.
                writeAudio(r, st);
                writeChunk(r, .{ .len = "Removed".len, .track = st.id, .seq = st.seq, .kind = .track_end, .capture_qpc = s.start_qpc + (@as(u64, tick_n) + 1) * 100_000 }, &.{"Removed"});
                st.seq += 1;
            };
        }
        try s.tickVideo(r, tick_n);
        if (tick_n % writer_every == 0) {
            for (&s.tracks) |*st| writeAudio(r, st);
            writeRecords(r, s.video.id, &s.video.seq, &s.video.pending, .video);
        }
    }

    fn tickVideo(s: *Sim, r: *Recording, tick_n: u32) !void {
        const v = &s.video;
        for (v.spans, 0..) |span, i| if (tick_n == span[0]) {
            // Added (again): a new id and a new file, its frames numbered from 0.
            v.id = s.next_id;
            s.next_id += 1;
            v.seq = 0;
            v.number = 0;
            v.refused = 0;
            v.last_decode = 0;
            v.span = i;
            var info: TrackInfo = .{ .media = .{ .video = .{ .format = .{ .width = 1920, .height = 1080, .fps_num = 30, .fps_den = 1 }, .bitrate = 6_000_000, .path = .gpu } }, .device_id = "", .device_name = "Cam", .novideo = &SimVideo.novideo, .color = .bt709 };
            const encoder_name = "Test Encoder";
            @memcpy(info.media.video.encoder_buf[0..encoder_name.len], encoder_name);
            info.media.video.encoder_len = encoder_name.len;
            var tw: AudioPoolSource = .{
                .recording = r,
                .id = v.id,
                .info = info,
                .device_name = "Cam",
                .file_name = v.file_names[i],
                .ring = undefined,
                .ring_capacity = .init(0),
                .writer_ring = undefined,
            };
            writeTrackStart(r, &tw);
            v.seq = tw.seq;
        };
        if (v.active(tick_n) and tick_n % SimVideo.video_every == 0) {
            const gpa = s.gpa;
            const dropped = tick_n >= v.dropped_at and tick_n < v.dropped_at + v.dropped_count * SimVideo.video_every;
            if (dropped) {
                v.refused += 1;
            } else {
                defer v.number += 1;
                const keyframe = v.number % SimVideo.keyframe_every == 0 and v.span != v.no_keyframe_span;
                const record_at = v.pending.items.len;
                try v.pending.appendNTimes(gpa, 0, @sizeOf(journal.Record));
                const frame_at = v.pending.items.len;
                const prefix_at = v.pending.items.len;
                try v.pending.appendNTimes(gpa, 0, @sizeOf(journal.VideoFrame));
                try v.pending.appendSlice(gpa, &.{ 0, 0, 0, 1, 0x09, 0x10 });
                if (keyframe) {
                    try v.pending.appendSlice(gpa, &.{ 0, 0, 0, 1 });
                    try v.pending.appendSlice(gpa, if (v.span == v.bad_sps_span) SimVideo.sim_sps[0..4] else &SimVideo.sim_sps);
                    try v.pending.appendSlice(gpa, &[_]u8{ 0, 0, 0, 1 } ++ SimVideo.sim_pps);
                }
                try v.pending.appendSlice(gpa, &.{ 0, 0, 1, if (keyframe) 0x65 else 0x41 });
                // A slice of some size, with no zero bytes (so no start codes in it).
                const n = 50 + s.rng.random().uintLessThan(u32, if (keyframe) 2000 else 400);
                for (0..n) |_| try v.pending.append(gpa, 1 + s.rng.random().uintLessThan(u8, 255));
                // When it's shown (its capture time, with a little jitter), and when it's
                // decoded: steadily, a frame behind (the B-frames' delay).
                const jitter: i64 = s.rng.random().intRangeAtMost(i64, -20_000, 20_000);
                const tick_qpc: i64 = @intCast(s.start_qpc + @as(u64, tick_n) * 100_000);
                const qpc: u64 = @intCast(tick_qpc + SimVideo.shownAs(v.number) * SimVideo.video_every * 100_000 + jitter);
                const decode: u64 = if (v.span == v.out_of_order_span and tick_n == v.out_of_order_at)
                    v.last_decode
                else
                    @intCast(tick_qpc - SimVideo.video_every * 100_000);
                v.last_decode = decode;
                const frame: journal.VideoFrame = .{ .decode_qpc = decode, .refused = v.refused };
                @memcpy(v.pending.items[prefix_at..][0..@sizeOf(journal.VideoFrame)], std.mem.asBytes(&frame));
                const record: journal.Record = .{
                    .frames = 1,
                    .flags = .{ .keyframe = keyframe },
                    .len = @intCast(v.pending.items.len - frame_at),
                    .first_frame = v.number,
                    .capture_qpc = qpc,
                };
                @memcpy(v.pending.items[record_at..][0..@sizeOf(journal.Record)], std.mem.asBytes(&record));
            }
        }
        for (v.spans) |span| if (tick_n + 1 == span[1]) {
            // Gone: what it gave, then its end.
            writeRecords(r, v.id, &v.seq, &v.pending, .video);
            writeChunk(r, .{ .len = "Removed".len, .track = v.id, .seq = v.seq, .kind = .track_end, .capture_qpc = s.start_qpc + (@as(u64, tick_n) + 1) * 100_000 }, &.{"Removed"});
            v.seq += 1;
        };
    }

    fn capture(s: *Sim, st: *SimTrack, tick_n: u32) !void {
        const gpa = s.gpa;
        if (st.restart_at == tick_n) st.position = 0;
        const lost = if (st.lost_at) |at| tick_n >= at and tick_n < at + st.lost_count else false;
        const silent = if (st.silent) |sp| tick_n >= sp[0] and tick_n < sp[1] else false;
        const jitter: f64 = (s.rng.random().float(f64) - 0.5) * 0.0006;
        // Jitter can put the very first packets a little before the start.
        const qpc: u64 = @intCast(@as(i64, @intCast(s.start_qpc)) + @as(i64, @intFromFloat((st.t + jitter) * 10_000_000)));
        const record_at = st.pending.items.len;
        if (!lost) try st.pending.appendNTimes(gpa, 0, @sizeOf(journal.Record));
        var len: u32 = 0;
        for (0..test_packet) |_| {
            const v: f32 = @floatCast(0.3 * @sin(2 * std.math.pi * st.tone_hz * st.t) + 0.01 * (s.rng.random().float(f64) - 0.5));
            st.t += 1 / (@as(f64, test_rate) * (1 + st.ppm * 1e-6));
            if (lost or silent) continue;
            for (0..st.input.channels) |_| switch (st.input.sample) {
                .f32 => {
                    var b: [4]u8 = undefined;
                    std.mem.writeInt(u32, &b, @bitCast(v), .little);
                    try st.pending.appendSlice(gpa, &b);
                    len += 4;
                },
                .i16 => {
                    var b: [2]u8 = undefined;
                    std.mem.writeInt(i16, &b, @intFromFloat(v * 32767), .little);
                    try st.pending.appendSlice(gpa, &b);
                    len += 2;
                },
                .i24, .i32 => unreachable, // not simulated
            };
        }
        st.packets += 1;
        defer st.position += test_packet;
        if (lost) {
            st.lost_since = true;
            return;
        }
        const record: journal.Record = .{
            .frames = test_packet,
            .flags = .{
                .silent = silent,
                .timestamp_error = if (st.timestamp_error_every) |e| st.packets % e == 0 else false,
                .discontinuity = st.lost_since,
            },
            .len = len,
            .first_frame = st.position,
            .capture_qpc = qpc,
        };
        st.lost_since = false;
        @memcpy(st.pending.items[record_at..][0..@sizeOf(journal.Record)], std.mem.asBytes(&record));
    }
};

/// The track's captured records into the journal, as drain does: chunks of whole records.
fn writeAudio(r: *Recording, st: *SimTrack) void {
    writeRecords(r, st.id, &st.seq, &st.pending, .audio);
}

fn writeRecords(r: *Recording, id: u32, seq: *u32, pending: *std.ArrayList(u8), kind: journal.Kind) void {
    var at: usize = 0;
    const bytes = pending.items;
    while (at < bytes.len) {
        var end = at;
        var frames: u32 = 0;
        var first: journal.Record = undefined;
        while (end < bytes.len) {
            const record = std.mem.bytesToValue(journal.Record, bytes[end..][0..@sizeOf(journal.Record)]);
            const len = @sizeOf(journal.Record) + record.len;
            if (end > at and end - at + len > test_chunk_bytes) break;
            if (end == at) first = record;
            frames += record.frames;
            end += len;
        }
        writeChunk(r, .{
            .len = @intCast(end - at),
            .track = id,
            .seq = seq.*,
            .kind = kind,
            .frames = frames,
            .first_frame = first.first_frame,
            .capture_qpc = first.capture_qpc,
        }, &.{bytes[at..end]});
        seq.* += 1;
        at = end;
    }
    pending.clearRetainingCapacity();
}

/// What a crash point can look at.
const CrashView = struct {
    tick: u32,
    writer_segment: u32,
    compressor_segment: u32,
    oldest_segment: u32,
};

const CrashPoint = struct {
    name: []const u8,
    mode: Mode = .kill,
    /// When to crash (not for .finishing).
    when: *const fn (CrashView) bool = never,

    const Mode = enum {
        /// The process dies: what it wrote is on the disk (the system has it), what it held in
        /// memory is gone.
        kill,
        /// The power goes: what the journal had since its last flush is gone too.
        power_cut,
        /// The recording ended normally, and the process dies as it finishes: after the files
        /// are complete, before the checkpoint and journal are removed.
        finishing,
    };

    fn never(_: CrashView) bool {
        return false;
    }
};

const crash_points = [_]CrashPoint{
    .{ .name = "before the first checkpoint", .when = struct {
        fn f(v: CrashView) bool {
            return v.tick == 30;
        }
    }.f },
    .{ .name = "just after a checkpoint", .when = struct {
        fn f(v: CrashView) bool {
            return v.tick == 200;
        }
    }.f },
    .{ .name = "between checkpoints", .when = struct {
        fn f(v: CrashView) bool {
            return v.tick == 333;
        }
    }.f },
    .{ .name = "the writer in a journal file the compressor hasn't reached", .when = struct {
        fn f(v: CrashView) bool {
            return v.writer_segment > v.compressor_segment;
        }
    }.f },
    .{ .name = "recovery starting in an older journal file", .when = struct {
        fn f(v: CrashView) bool {
            return v.oldest_segment < v.compressor_segment;
        }
    }.f },
    .{ .name = "just after a device restart", .when = struct {
        fn f(v: CrashView) bool {
            return v.tick == 505;
        }
    }.f },
    .{ .name = "a webcam gone, before it's back", .when = struct {
        fn f(v: CrashView) bool {
            return v.tick == 420;
        }
    }.f },
    // See SimVideo.no_keyframe_span.
    .{ .name = "after a webcam's empty file was removed, before the next checkpoint", .when = struct {
        fn f(v: CrashView) bool {
            return v.tick == 680;
        }
    }.f },
    .{ .name = "after a webcam failed partway, its file finished", .when = struct {
        fn f(v: CrashView) bool {
            return v.tick == 700;
        }
    }.f },
    .{ .name = "after a webcam failed, its recording carrying on", .when = struct {
        fn f(v: CrashView) bool {
            return v.tick == 610;
        }
    }.f },
    .{ .name = "a webcam's frames dropped", .when = struct {
        fn f(v: CrashView) bool {
            return v.tick == 253;
        }
    }.f },
    .{ .name = "a track gone and back", .when = struct {
        fn f(v: CrashView) bool {
            return v.tick == 560;
        }
    }.f },
    .{ .name = "near the end", .when = struct {
        fn f(v: CrashView) bool {
            return v.tick == test_ticks - 10;
        }
    }.f },
    // A checkpoint (tick 200) after the last flush (tick 180): it must not cover journal
    // that a power cut loses.
    .{ .name = "power cut after a checkpoint, before the next flush", .mode = .power_cut, .when = struct {
        fn f(v: CrashView) bool {
            return v.tick == 205;
        }
    }.f },
    .{ .name = "power cut between checkpoints", .mode = .power_cut, .when = struct {
        fn f(v: CrashView) bool {
            return v.tick == 345;
        }
    }.f },
    .{ .name = "power cut with the writer in a journal file the compressor hasn't reached", .mode = .power_cut, .when = struct {
        fn f(v: CrashView) bool {
            return v.writer_segment > v.compressor_segment;
        }
    }.f },
    .{ .name = "while finishing", .mode = .finishing },
};

test "a recovered recording's files are the uninterrupted recording's" {
    global_gpa = std.testing.allocator;
    const gpa = std.testing.allocator;
    const kernel = try gpa.create(resample.Kernel);
    defer gpa.destroy(kernel);
    kernel.init();

    var root_buf: PathBuf = undefined;
    const root = testTempDir(&root_buf);
    defer removeTestDir(root);
    for (crash_points, 0..) |cp, i| {
        errdefer std.debug.print("crash point: {s}\n", .{cp.name});
        try crashAndRecover(gpa, kernel, root, i, cp);
    }
}

fn crashAndRecover(gpa: std.mem.Allocator, kernel: *const resample.Kernel, root: []const u16, index: usize, cp: CrashPoint) !void {
    var name_buf: [16]u8 = undefined;
    var a_buf: PathBuf = undefined;
    const a_dir = joinPath(&a_buf, root, std.fmt.bufPrint(&name_buf, "live{d}", .{index}) catch unreachable);
    var b_buf: PathBuf = undefined;
    const b_dir = joinPath(&b_buf, root, std.fmt.bufPrint(&name_buf, "crashed{d}", .{index}) catch unreachable);
    makeTestDir(a_dir);
    makeTestDir(b_dir);

    // Live: written and compressed together, up to the crash.
    const r = testRecording(a_dir, false);
    // The journal's write times are the real clock's, and a recording without recording_end
    // ends at its last one: so the session is timed as if it had just happened, its last
    // packet a little before the first write.
    const start_qpc = qpc100ns() - (test_ticks / 100 + 1) * 10_000_000;
    r.start_qpc = start_qpc;
    r.segment_capacity = test_journal_capacity;
    var err: win32.WIN32_ERROR = undefined;
    r.segment = r.openSegment(0, test_journal_capacity, 0, &err) catch win32.panicWin32("openSegment", err);
    var c: Compressor = .{ .recording = r, .chunk = try r.allocator().alignedAlloc(u8, .@"16", @sizeOf(journal.Header)), .kernel = kernel };
    try std.testing.expect(try startCompressor(&c));
    var sim: Sim = .{ .gpa = gpa, .start_qpc = start_qpc };
    defer sim.deinit();
    // The last tick simulated: the crash's, or the recording's last.
    var last_tick: u32 = 0;
    const crashed = for (0..test_ticks) |t| {
        const tick: u32 = @intCast(t);
        last_tick = tick;
        try sim.tick(r, tick);
        if (tick % flush_every == 0) flushSegment(r);
        if (tick % compressor_every == 0) {
            _ = try advance(&c, r.progress.load(.acquire));
            logFailures(&c);
        }
        if (tick > 0 and tick % checkpoint_every == 0) checkpoint(&c);
        if (cp.when(.{ .tick = tick, .writer_segment = r.segment_index, .compressor_segment = c.segment_index, .oldest_segment = c.oldest_segment })) {
            copyTestDir(a_dir, b_dir);
            break true;
        }
    } else false;

    switch (cp.mode) {
        .kill, .power_cut => {
            try std.testing.expect(crashed);
            // What a crash may leave past each file's checkpointed length (writes the compressor
            // had made since): recovery writes over it, and cuts the file at its end.
            appendStaleBytes(b_dir);
            if (cp.mode == .power_cut) {
                // What the journal had since its last flush never reached the disk.
                loseUnflushed(r, b_dir);
            } else {
                // Killed, the process's writes were all with the system: the live side gets
                // them all too.
                flushSegment(r);
            }
            // Live carries on as if the writer had stopped there (the journal ends where the
            // crash left it): the compressor reads the rest and finishes. With checkpoints
            // every few chunks, which recovery doesn't make: when they come mustn't change the
            // files.
            win32.closeHandle(r.segment);
            c.test_checkpoint_chunks = 7;
            while (try advance(&c, r.progress.load(.acquire)) == .progressed) {}
            try finish(&c);
        },
        .finishing => {
            try std.testing.expect(!crashed);
            writeChunk(r, .{ .len = 0, .track = 0, .seq = 0, .kind = .recording_end }, &.{});
            flushSegment(r);
            win32.closeHandle(r.segment);
            while (try advance(&c, r.progress.load(.acquire)) != .ended) {}
            try completeFiles(&c);
            copyTestDir(a_dir, b_dir);
            removeJournal(r);
            closeEvents(&c);
            freeTracks(&c);
            try expectSimEvents(gpa, a_dir);
        },
    }
    r.allocator().free(c.chunk);
    try destroyTestRecording(r);

    // Crashed: recovered, as `blackbox recover` does. And crashed again during that
    // recovery, just after its first checkpoint (the folder taken as it was then): recovered
    // again, from that.
    var c_buf: PathBuf = undefined;
    const c_dir = joinPath(&c_buf, root, std.fmt.bufPrint(&name_buf, "again{d}", .{index}) catch unreachable);
    makeTestDir(c_dir);
    test_crash_copy = .{ .from = b_dir, .to = c_dir };
    defer test_crash_copy = null;
    try expectRecovered(gpa, b_dir, testCopyAtFirstCheckpoint);
    try expectSameFiles(gpa, a_dir, .live, b_dir);
    try expectSameTrackEvents(gpa, a_dir, b_dir);
    try expectCamCarriedOn(gpa, a_dir, last_tick);
    if (test_crash_copy.?.copied) {
        try expectRecovered(gpa, c_dir, null);
        try expectSameFiles(gpa, a_dir, .live, c_dir);
        try expectSameTrackEvents(gpa, a_dir, c_dir);
    }
}

fn readTestEvents(gpa: std.mem.Allocator, dir: [:0]const u16) []u8 {
    var path_buf: PathBuf = undefined;
    return readTestFile(gpa, joinPath(&path_buf, dir, "events.log"));
}

/// The whole session's events.log.
fn expectSimEvents(gpa: std.mem.Allocator, dir: [:0]const u16) !void {
    const log = readTestEvents(gpa, dir);
    defer gpa.free(log);
    errdefer std.debug.print("{s}", .{log});
    // What failed has the real time, which the session's isn't.
    const expected = [_][]const u8{
        "00:00:00.508  Cam.mp4: No video for the last 0.51 s",
        "00:00:00.999  Output.flac: No audio for the last 1.00 s",
        "00:00:01.350  Output.flac: Windows said a packet's time was wrong (2 times in 0.37 s)",
        "00:00:02.090  Output.flac: Windows said a packet's time was wrong",
        "00:00:02.460  Output.flac: Windows said a packet's time was wrong",
        "00:00:02.639  Cam.mp4: A frame was dropped, the encoder was busy (3 times)",
        "00:00:03.049  Mic B.flac: Windows said audio was lost",
        "00:00:02.829  Output.flac: Windows said a packet's time was wrong (2 times in 0.37 s)",
        "00:00:03.500  Output.flac: Removed",
        "00:00:02.995  Mic B.flac: 50.0 ms of audio missing, filled with silence",
        "00:00:04.000  Cam.mp4: Removed",
        "  Cam (2).mp4: The video encoder's parameter set (SPS) can't be read (frame 0)",
        "00:00:04.999  Mic B.flac: The device started over",
        "00:00:05.500  Output.flac: No audio for the last 2.00 s",
        "00:00:05.570  Output.flac: Windows said a packet's time was wrong",
        "00:00:06.000  Cam (2).mp4: Removed",
        "00:00:05.939  Output.flac: Windows said a packet's time was wrong",
        "00:00:06.400  Cam (3).mp4: Removed",
        "00:00:06.508  Cam (4).mp4: No video for the last 6.51 s",
        "  Cam (4).mp4: The video encoder gave a frame decoded no later than the one before it (frame 13)",
        "00:00:06.310  Output.flac: Windows said a packet's time was wrong (2 times in 0.37 s)",
        "00:00:07.200  Cam (4).mp4: Removed",
        "00:00:07.049  Output.flac: Windows said a packet's time was wrong",
        "00:00:07.318  Cam.mp4: No video for the last 3.27 s",
        "00:00:07.800  Cam.mp4: Removed",
        "00:00:08.000  Mic A.flac: Removed",
        "00:00:08.000  Mic B.flac: Removed",
        "00:00:08.000  Output.flac: Removed",
        "00:00:07.419  Output.flac: Windows said a packet's time was wrong (2 times in 0.37 s)",
        "  Cam (3).mp4: The video had no keyframe, so its file was removed",
        "  Recording stopped",
    };
    var lines = std.mem.splitScalar(u8, log, '\n');
    for (expected) |e| {
        errdefer std.debug.print("expected: {s}\n", .{e});
        try std.testing.expect(std.mem.endsWith(u8, lines.next().?, e));
    }
    try std.testing.expectEqualStrings("", lines.rest());
}

/// A recovery logs the same stretches with no audio or video, and the same tracks' ends, whether
/// before or after the crash.
fn expectSameTrackEvents(gpa: std.mem.Allocator, live_dir: [:0]const u16, recovered_dir: [:0]const u16) !void {
    const live = readTestEvents(gpa, live_dir);
    defer gpa.free(live);
    const recovered = readTestEvents(gpa, recovered_dir);
    defer gpa.free(recovered);
    errdefer std.debug.print("live:\n{s}\nrecovered:\n{s}", .{ live, recovered });
    try std.testing.expect(std.mem.indexOf(u8, recovered, "Recovering: ") != null);
    for ([_][]const u8{ live, recovered }, [_][]const u8{ recovered, live }) |from, in| {
        var lines = std.mem.splitScalar(u8, from, '\n');
        while (lines.next()) |line| {
            if (std.mem.indexOf(u8, line, ": No ") == null and !std.mem.endsWith(u8, line, ": Removed")) continue;
            errdefer std.debug.print("only in one: {s}\n", .{line});
            try std.testing.expect(std.mem.indexOf(u8, in, line) != null);
        }
    }
}

fn expectRecovered(gpa: std.mem.Allocator, dir: [:0]const u16, after_checkpoint: ?*const fn (*Compressor) void) !void {
    var failures: std.ArrayList(Recording.Failure) = .empty;
    defer failures.deinit(gpa);
    const recovery = recoverWith(dir, &failures, gpa, after_checkpoint);
    errdefer for (failures.items) |f| std.debug.print("recovery failure (track {d}): {f}\n", .{ f.id, f.problem });
    try expectOnlySimFailures(failures.items);
    if (recovery != .finished) std.debug.print("recovery: {any}\n", .{recovery});
    try std.testing.expect(recovery == .finished);
}

/// The folder a recovery is in, and where to copy it at its first checkpoint (as a crash just
/// after would leave it).
var test_crash_copy: ?struct { from: [:0]const u16, to: [:0]const u16, copied: bool = false } = null;

fn testCopyAtFirstCheckpoint(_: *Compressor) void {
    const t = &test_crash_copy.?;
    if (t.copied) return;
    copyTestDir(t.from, t.to);
    t.copied = true;
}

/// Junk past the end of every output file in `dir`.
fn appendStaleBytes(dir: [:0]const u16) void {
    eachTestFile(dir, dir, struct {
        fn f(d: [:0]const u16, name: []const u16) void {
            const media = std.mem.endsWith(u16, name, std.unicode.utf8ToUtf16LeStringLiteral(".mp4")) or
                std.mem.endsWith(u16, name, std.unicode.utf8ToUtf16LeStringLiteral(".flac"));
            if (!media) return;
            var buf: PathBuf = undefined;
            @memcpy(buf[0..d.len], d);
            buf[d.len] = '\\';
            @memcpy(buf[d.len + 1 ..][0..name.len], name);
            const len = d.len + 1 + name.len;
            buf[len] = 0;
            const h = win32.CreateFileW(buf[0..len :0], .{ .FILE_READ_DATA = 1, .FILE_APPEND_DATA = 1 }, .{}, null, .OPEN_EXISTING, .{ .FILE_ATTRIBUTE_NORMAL = 1 }, null);
            if (h == win32.INVALID_HANDLE_VALUE) win32.panicWin32("CreateFile(stale bytes)", win32.GetLastError());
            defer win32.closeHandle(h);
            // A finished MP4 (its webcam gone before the crash) ends with its index's mfro:
            // written whole and closed, nothing follows it.
            var size: win32.LARGE_INTEGER = undefined;
            if (0 == win32.GetFileSizeEx(h, &size)) win32.panicWin32("GetFileSizeEx(stale bytes)", win32.GetLastError());
            if (size.QuadPart >= 16) {
                var tail: [16]u8 = undefined;
                if (!(FileSource{ .handle = h }).readOk(&tail, @intCast(size.QuadPart - 16))) win32.panicWin32("ReadFile(stale bytes)", win32.GetLastError());
                if (std.mem.eql(u8, tail[4..8], "mfro")) return;
            }
            // More than recovery will write after the checkpoint, so some is left to cut.
            const junk: [256 * 1024]u8 = @splat(0xA5);
            var n: u32 = undefined;
            if (0 == win32.WriteFile(h, &junk, junk.len, &n, null)) win32.panicWin32("WriteFile(stale bytes)", win32.GetLastError());
        }
    }.f);
}

/// In the crashed copy, the journal written since the last flush is gone, as after a power
/// cut: zeros where it was (on the disk, a sector is old or new, and either way it doesn't
/// carry on the chunk sequence).
fn loseUnflushed(r: *Recording, b_dir: [:0]const u16) void {
    const flushed_segment: u32 = @intCast(r.flushed >> 40);
    const zeros: [4096]u8 = @splat(0);
    // Journal files made since the last flush (nextSegment flushes the last file, then
    // starts the next): none of it reached the disk, its header included.
    var index = flushed_segment + 1;
    while (index <= r.segment_index) : (index += 1) {
        const h = openJournalCopy(b_dir, index);
        defer win32.closeHandle(h);
        if (!writeAt(h, 0, &zeros)) win32.panicWin32("WriteFile(journal copy)", win32.GetLastError());
    }
    // The flushed file, past what was flushed, when it's the one the writer was in.
    if (flushed_segment != r.segment_index) return;
    const h = openJournalCopy(b_dir, r.segment_index);
    defer win32.closeHandle(h);
    var at = r.flushed & ((1 << 40) - 1);
    while (at < r.segment_written) {
        const in_area = at % r.segment_capacity;
        const n = @min(r.segment_written - at, r.segment_capacity - in_area, zeros.len);
        if (!writeAt(h, journal.FileHeader.data_start + in_area, zeros[0..@intCast(n)])) win32.panicWin32("WriteFile(journal copy)", win32.GetLastError());
        at += n;
    }
}

fn openJournalCopy(dir: [:0]const u16, index: u32) win32.HANDLE {
    var name_buf: [32]u8 = undefined;
    var path_buf: PathBuf = undefined;
    const path = joinPath(&path_buf, dir, std.fmt.bufPrint(&name_buf, "journal-{d:0>6}.bbj", .{index}) catch unreachable);
    const h = win32.CreateFileW(path, .{ .FILE_WRITE_DATA = 1 }, .{}, null, .OPEN_EXISTING, .{ .FILE_ATTRIBUTE_NORMAL = 1 }, null);
    if (h == win32.INVALID_HANDLE_VALUE) win32.panicWin32("CreateFile(journal copy)", win32.GetLastError());
    return h;
}

/// A recording for a test to drive: no window, no threads, no lock.
fn testRecording(dir: [:0]const u16, recovering: bool) *Recording {
    const r = std.testing.allocator.create(Recording) catch @panic("out of memory");
    r.* = .{
        .hwnd = null,
        .dir = undefined,
        .started = std.mem.zeroes(win32.SYSTEMTIME),
        .start_qpc = 0,
        .stop_event = undefined,
        .compressor_event = undefined,
        .segment = undefined,
        .lock_file = undefined,
        .recovering = recovering,
    };
    r.dir = r.allocator().dupeSentinel(u16, dir, 0) catch @panic("out of memory");
    // The tests' tracks aren't added with addTrack.
    for (0..16) |_| r.reserveFailures();
    return r;
}

/// The only failures the session has: its webcams that fail (SimVideo's bad_sps_span,
/// out_of_order_span, no_keyframe_span), each once, if the journal got that far; a recovery
/// reports one again only if it came after the checkpoint.
fn expectOnlySimFailures(failures: []const Recording.Failure) !void {
    var seen: [8]bool = @splat(false);
    for (failures) |f| {
        try std.testing.expect(f.stops);
        try std.testing.expectEqual(1, f.count);
        if (f.problem != .video_mux) return error.TestUnexpectedResult;
        const err = f.problem.video_mux.err;
        try std.testing.expect(err == .bad_sps or err == .out_of_order or err == .no_keyframe);
        try std.testing.expect(!seen[@intFromEnum(err)]);
        seen[@intFromEnum(err)] = true;
    }
}

fn destroyTestRecording(r: *Recording) !void {
    errdefer for (r.failures.items) |f| std.debug.print("recording failure (track {d}): {f}\n", .{ f.id, f.problem });
    try expectOnlySimFailures(r.failures.items);
    try freeTestRecording(r);
}

fn freeTestRecording(r: *Recording) !void {
    const gpa = r.allocator();
    r.failures.deinit(gpa);
    gpa.free(r.dir);
    if (builtin.mode == .debug) try std.testing.expect(r.debug_allocator.deinit() == .ok);
    std.testing.allocator.destroy(r);
}

/// The simulated webcam added again (SimVideo's last span) carried on in its first span's
/// file: Cam.mp4 has its frames from before the gap and, if the recording got far enough (to
/// `last_tick`, past a flush of each), after it; in the gap, from its start, only "NO VIDEO"
/// (fragments of one keyframe); and, the webcam gone before the recording's end, "NO VIDEO"
/// last.
fn expectCamCarriedOn(gpa: std.mem.Allocator, dir: [:0]const u16, last_tick: u32) !void {
    const v: SimVideo = .{};
    // Its frames reach the compressor at the journal's flushes.
    const reached = struct {
        fn f(span_tick: u32, tick: u32) bool {
            return tick >= span_tick + 2 * flush_every;
        }
    }.f;
    if (!reached(v.spans[0][0], last_tick)) return;
    var path: PathBuf = undefined;
    const bytes = readTestFile(gpa, joinPath(&path, dir, "Cam.mp4"));
    defer gpa.free(bytes);
    try std.testing.expect(std.mem.find(u8, bytes, "colrnclx") != null);
    const gap_start: u64 = @as(u64, v.spans[0][1]) * 100_000;
    const gap_end: u64 = @as(u64, v.spans[4][0] - SimVideo.video_every) * 100_000;
    var before = false;
    var after = false;
    var gap_filled = false;
    var last_filler = false;
    var at: usize = 0;
    while (at + 8 <= bytes.len) {
        const size = std.mem.readInt(u32, bytes[at..][0..4], .big);
        if (size < 8 or size > bytes.len - at) return error.TestUnexpectedResult;
        if (std.mem.eql(u8, bytes[at + 4 ..][0..4], "moof")) {
            const body = bytes[at + 8 .. at + size];
            const info = try mp4.parseMoof(body);
            // trun's sample count and its first sample's size: after mfhd (16 bytes), traf's
            // header (8), tfhd (16), tfdt (20), and trun's header, version and flags (12); then
            // the data offset and the first sample's duration. "NO VIDEO": a run of the
            // stand-in's, starting at its keyframe (its 4-byte start codes become lengths).
            const frames = std.mem.readInt(u32, body[72..76], .big);
            const first_size = std.mem.readInt(u32, body[84..88], .big);
            const filler = frames <= 2 and info.keyframe and first_size == SimVideo.novideo_key.len;
            errdefer std.debug.print("a fragment shown at {d}, {d} frames (gap {d} to {d})\n", .{ info.time, frames, gap_start, gap_end });
            if (info.time < gap_start) {
                before = true;
            } else if (info.time < gap_end) {
                if (!filler) return error.TestUnexpectedResult;
                // Its first picture from the end of the last frame (a frame's time after it).
                if (info.time <= gap_start + 2 * SimVideo.video_every * 100_000) gap_filled = true;
            } else if (!filler) after = true;
            last_filler = filler;
        }
        at += size;
    }
    try std.testing.expect(before);
    if (reached(v.spans[1][0], last_tick)) try std.testing.expect(gap_filled);
    if (reached(v.spans[4][0], last_tick)) try std.testing.expect(after);
    if (reached(v.spans[4][1], last_tick)) try std.testing.expect(last_filler);
}
/// Both folders hold the same FLAC and MP4 files, byte for byte (aside from the crashed one's
/// FLAC RECOVERED tags), and nothing else but events.log: no journal or checkpoint left.
fn expectSameFiles(gpa: std.mem.Allocator, a_dir: [:0]const u16, a_kind: enum { live, recovered }, b_dir: [:0]const u16) !void {
    const a_tag: u8 = switch (a_kind) {
        .live => '0',
        .recovered => '1',
    };
    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |n| gpa.free(n);
        names.deinit(gpa);
    }
    try listTestDir(gpa, a_dir, &names);
    var b_names: std.ArrayList([]u8) = .empty;
    defer {
        for (b_names.items) |n| gpa.free(n);
        b_names.deinit(gpa);
    }
    try listTestDir(gpa, b_dir, &b_names);
    try std.testing.expectEqual(names.items.len, b_names.items.len);
    try std.testing.expect(names.items.len > 0);
    for (names.items) |name| {
        errdefer std.debug.print("file: {s}\n", .{name});
        // How they were made, which isn't the same (see expectSameTrackEvents).
        if (std.mem.eql(u8, name, "events.log")) continue;
        const is_mp4 = std.mem.endsWith(u8, name, ".mp4");
        try std.testing.expect(is_mp4 or std.mem.endsWith(u8, name, ".flac"));
        var pa: PathBuf = undefined;
        var pb: PathBuf = undefined;
        const a = readTestFile(gpa, joinPath(&pa, a_dir, name));
        defer gpa.free(a);
        const b = readTestFile(gpa, joinPath(&pb, b_dir, name));
        defer gpa.free(b);
        if (is_mp4) {
            errdefer std.debug.print("{d} bytes live, {d} recovered\n", .{ a.len, b.len });
            // Webcams that failed before a keyframe leave no file (so it's in neither).
            try std.testing.expect(a.len > 0);
            {
                // Fragments were written, and the tags: the same either way but RECOVERED,
                // which is 1 unless the webcam's file was finished before the checkpoint
                // (recovery doesn't touch a finished file).
                try std.testing.expect(a.len > 4096);
                try std.testing.expectEqual(a_tag, try testMp4Tag(a, "RECOVERED"));
                const at = testMp4TagAt(b, "RECOVERED") orelse return error.TestNotRecovered;
                try std.testing.expect(b[at] == '0' or b[at] == '1');
                b[at] = a_tag;
            }
            try std.testing.expect(std.mem.eql(u8, a, b));
            continue;
        }
        // The same length either way, so nothing after it moves.
        try std.testing.expect(std.mem.indexOf(u8, a, &("RECOVERED=".* ++ .{a_tag})) != null);
        const at = std.mem.indexOf(u8, b, "RECOVERED=1") orelse return error.TestNotRecovered;
        b[at + "RECOVERED=".len] = a_tag;
        errdefer std.debug.print("{d} bytes live, {d} recovered\n", .{ a.len, b.len });
        try std.testing.expect(std.mem.eql(u8, a, b));
    }
}

/// Where a freeform MP4 tag's value starts in `file` (mp4.writeTags: its name, then its data
/// box's header, type and locale), if it's there.
fn testMp4TagAt(file: []const u8, name: []const u8) ?usize {
    const at = std.mem.indexOf(u8, file, name) orelse return null;
    return at + name.len + 8 + 8;
}

fn testMp4Tag(file: []const u8, name: []const u8) !u8 {
    return file[testMp4TagAt(file, name) orelse return error.TestNoTag];
}

test "a video fragment made again from fewer frames than its checkpoint had is corrupt" {
    const gpa = std.testing.allocator;
    var c: Compressor = .{ .recording = undefined, .chunk = &.{}, .kernel = undefined };
    defer c.video_tracks.deinit(gpa);
    const start: journal.VideoTrackStart = .{ .codec = .h264, .hardware = 1, .color = .unknown, .source = .webcam, .width = 640, .height = 480, .fps_num = 30, .fps_den = 1, .bitrate = 1, .device_name_len = 0, .file_name_len = 1, .encoder_name_len = 0, .novideo_len = 0 };
    for (0..2) |_| try c.video_tracks.append(gpa, .{
        .id = 1,
        .start = start,
        .device_name = "",
        .file_name = "x",
        .encoder_name = "",
        .novideo = "",
        .writer = undefined,
        .muxer = .{ .width = 640, .height = 480, .nominal_duration = 1, .seek_points = .{ .buf = &.{} } },
        .phase = .open,
        // Owed 3 frames, made again from 2.
        .replay = .{ .number = 10, .frames = 3 },
    });
    for (c.video_tracks.items) |*t| t.muxer.pending = .{ .time = 0, .frames = 2, .start = .{ .waiting = .{} }, .tag = undefined };
    // The first failed (as before the crash): it owes nothing.
    c.video_tracks.items[0].phase = .{ .failed = .{ .action = .mux, .err = 1 } };
    try std.testing.expectError(error.Corrupt, checkReplayed(&c));
    try std.testing.expectEqual(Corruption{ .video_replay = .{ .track = 1, .frames = 2, .expected = 3 } }, c.problem.?);
    // Checked once: replay is done with.
    for (c.video_tracks.items) |t| try std.testing.expectEqual(null, t.replay);
}

test "a damaged checkpoint is reported, not crashed on, and nothing is removed" {
    global_gpa = std.testing.allocator;
    const gpa = std.testing.allocator;
    var root_buf: PathBuf = undefined;
    const root = testTempDir(&root_buf);
    defer removeTestDir(root);
    var dir_buf: PathBuf = undefined;
    const dir = joinPath(&dir_buf, root, "damaged");
    makeTestDir(dir);
    for ([_][]const u8{ "checkpoint.bin", "journal-000000.bbj" }) |name| {
        var path_buf: PathBuf = undefined;
        const h = win32.CreateFileW(joinPath(&path_buf, dir, name), .{ .FILE_WRITE_DATA = 1 }, .{}, null, .CREATE_NEW, .{ .FILE_ATTRIBUTE_NORMAL = 1 }, null);
        if (h == win32.INVALID_HANDLE_VALUE) win32.panicWin32("CreateFile(test)", win32.GetLastError());
        defer win32.closeHandle(h);
        const junk: [100]u8 = @splat(0xAB);
        try std.testing.expect(writeAt(h, 0, &junk));
    }
    var failures: std.ArrayList(Recording.Failure) = .empty;
    defer failures.deinit(gpa);
    const recovery = recover(dir, &failures, gpa);
    try std.testing.expect(recovery == .corrupt);
    try std.testing.expect(recovery.corrupt == .checkpoint_version);
    try std.testing.expect(hasTestJournal(dir));
}

test "another version's journal isn't recovered, and isn't removed" {
    global_gpa = std.testing.allocator;
    const gpa = std.testing.allocator;
    var root_buf: PathBuf = undefined;
    const root = testTempDir(&root_buf);
    defer removeTestDir(root);
    for ([_]u32{ journal.file_version + 1, journal.file_version }) |version| {
        var name_buf: [16]u8 = undefined;
        var dir_buf: PathBuf = undefined;
        const dir = joinPath(&dir_buf, root, std.fmt.bufPrint(&name_buf, "version{d}", .{version}) catch unreachable);
        makeTestDir(dir);
        {
            var path_buf: PathBuf = undefined;
            const h = win32.CreateFileW(joinPath(&path_buf, dir, "journal-000000.bbj"), .{ .FILE_WRITE_DATA = 1 }, .{}, null, .CREATE_NEW, .{ .FILE_ATTRIBUTE_NORMAL = 1 }, null);
            if (h == win32.INVALID_HANDLE_VALUE) win32.panicWin32("CreateFile(test)", win32.GetLastError());
            defer win32.closeHandle(h);
            const header: journal.FileHeader = .{ .version = version, .index = 0, .capacity = test_journal_capacity, .first_seq = 0, .start_qpc = 1, .started = @splat(0) };
            try std.testing.expect(writeAt(h, 0, std.mem.asBytes(&header)));
        }
        var failures: std.ArrayList(Recording.Failure) = .empty;
        defer failures.deinit(gpa);
        const recovery = recover(dir, &failures, gpa);
        if (version == journal.file_version) {
            try std.testing.expectEqual(Recovery.finished, recovery);
            try std.testing.expect(!hasTestJournal(dir));
        } else {
            try std.testing.expectEqual(Recovery{ .corrupt = .{ .journal_version = .{ .file = 0, .version = version } } }, recovery);
            try std.testing.expect(hasTestJournal(dir));
        }
    }
}

test "a file that can't be finished keeps the journal, and a recovery finishes it" {
    global_gpa = std.testing.allocator;
    const gpa = std.testing.allocator;
    const kernel = try gpa.create(resample.Kernel);
    defer gpa.destroy(kernel);
    kernel.init();
    var root_buf: PathBuf = undefined;
    const root = testTempDir(&root_buf);
    defer removeTestDir(root);
    var dir_buf: PathBuf = undefined;
    const dir = joinPath(&dir_buf, root, "failed");
    makeTestDir(dir);
    var crashed_buf: PathBuf = undefined;
    const crashed_dir = joinPath(&crashed_buf, root, "crashed");
    makeTestDir(crashed_dir);

    const r = testRecording(dir, false);
    r.start_qpc = qpc100ns() - (test_ticks / 100 + 1) * 10_000_000;
    r.segment_capacity = test_journal_capacity;
    var err: win32.WIN32_ERROR = undefined;
    r.segment = r.openSegment(0, test_journal_capacity, 0, &err) catch win32.panicWin32("openSegment", err);
    var c: Compressor = .{ .recording = r, .chunk = try r.allocator().alignedAlloc(u8, .@"16", @sizeOf(journal.Header)), .kernel = kernel };
    try std.testing.expect(try startCompressor(&c));
    var sim: Sim = .{ .gpa = gpa, .start_qpc = r.start_qpc };
    defer sim.deinit();
    for (0..200) |t| {
        const tick: u32 = @intCast(t);
        try sim.tick(r, tick);
        if (tick % flush_every == 0) flushSegment(r);
        if (tick % compressor_every == 0) _ = try advance(&c, r.progress.load(.acquire));
        if (tick > 0 and tick % checkpoint_every == 0) checkpoint(&c);
    }
    writeChunk(r, .{ .len = 0, .track = 0, .seq = 0, .kind = .recording_end }, &.{});
    flushSegment(r);
    win32.closeHandle(r.segment);
    while (try advance(&c, r.progress.load(.acquire)) != .ended) {}
    // What its files should be: a crash's here are recovered complete (see crash_points).
    copyTestDir(dir, crashed_dir);

    // Another program has the start of a file locked, so its header can't be written.
    const locked = blk: {
        var path_buf: PathBuf = undefined;
        const h = win32.CreateFileW(joinPath(&path_buf, dir, "Mic A.flac"), .{ .FILE_READ_DATA = 1 }, .{ .READ = 1, .WRITE = 1, .DELETE = 1 }, null, .OPEN_EXISTING, .{ .FILE_ATTRIBUTE_NORMAL = 1 }, null);
        if (h == win32.INVALID_HANDLE_VALUE) win32.panicWin32("CreateFile(to lock)", win32.GetLastError());
        if (0 == win32.LockFile(h, 0, 0, flac.header_len, 0)) win32.panicWin32("LockFile", win32.GetLastError());
        break :blk h;
    };
    try finish(&c);
    try std.testing.expectEqual(2, r.failures.items.len);
    const finish_failed: Problem = .{ .track_file = .{ .action = .finish, .err = @backingInt(win32.ERROR_LOCK_VIOLATION) } };
    try std.testing.expectEqual(finish_failed, r.failures.items[0].problem);
    try std.testing.expectEqual(Problem.kept_journal, r.failures.items[1].problem);
    try std.testing.expect(hasTestJournal(dir));
    r.allocator().free(c.chunk);
    try freeTestRecording(r);

    // A recovery that can't finish it either keeps the journal again.
    var failures: std.ArrayList(Recording.Failure) = .empty;
    defer failures.deinit(gpa);
    try std.testing.expectEqual(Recovery.incomplete, recover(dir, &failures, gpa));
    try std.testing.expectEqual(1, failures.items.len);
    try std.testing.expectEqual(finish_failed, failures.items[0].problem);
    try std.testing.expect(hasTestJournal(dir));

    win32.closeHandle(locked);
    try expectRecovered(gpa, dir, null);
    try std.testing.expect(!hasTestJournal(dir));
    try expectRecovered(gpa, crashed_dir, null);
    try expectSameFiles(gpa, crashed_dir, .recovered, dir);
}

test "what went wrong with a recording is told together, but not what was already shown" {
    const r = testRecording(win32.L("unused"), false);
    const gpa = r.allocator();
    for ([_][]const u8{ "Mic.flac", "Cam.mp4" }, 1..) |name, id| r.added.append(gpa, .{
        .source_id = @intCast(id),
        .id = @intCast(id),
        .file_name = name,
        .device_id = "",
        .format = .{ .video = .{ .width = 0, .height = 0 } },
    }) catch @panic("out of memory");
    r.fail(0, .disk_full);
    r.fail(1, .{ .track_file = .{ .action = .finish, .err = 5 } });
    r.fail(2, .{ .track_file = .{ .action = .write, .err = 112 } });
    r.warn(.kept_journal);
    r.setShown(0);

    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try r.writeUnshown(&w);
    try std.testing.expectEqualStrings("Mic.flac: Finishing the recording file failed, error 5\r\n" ++
        "Cam.mp4: Writing the recording file failed: the disk is full\r\n" ++
        "Part of the recording couldn't be finished. \"blackbox recover\" with its folder tries again", w.buffered());
    w.end = 0;
    try r.writeUnshown(&w);
    try std.testing.expectEqualStrings("", w.buffered());

    r.added.deinit(gpa);
    try freeTestRecording(r);
}

test "without room for the next journal file, what's recorded is still finished" {
    global_gpa = std.testing.allocator;
    const gpa = std.testing.allocator;
    const kernel = try gpa.create(resample.Kernel);
    defer gpa.destroy(kernel);
    kernel.init();
    var root_buf: PathBuf = undefined;
    const root = testTempDir(&root_buf);
    defer removeTestDir(root);
    var dir_buf: PathBuf = undefined;
    const dir = joinPath(&dir_buf, root, "full");
    makeTestDir(dir);

    const r = testRecording(dir, false);
    r.start_qpc = qpc100ns() - (test_ticks / 100 + 1) * 10_000_000;
    r.segment_capacity = test_journal_capacity;
    var err: win32.WIN32_ERROR = undefined;
    r.segment = r.openSegment(0, test_journal_capacity, 0, &err) catch win32.panicWin32("openSegment", err);
    var c: Compressor = .{ .recording = r, .chunk = try r.allocator().alignedAlloc(u8, .@"16", @sizeOf(journal.Header)), .kernel = kernel };
    try std.testing.expect(try startCompressor(&c));
    var sim: Sim = .{ .gpa = gpa, .start_qpc = r.start_qpc };
    defer sim.deinit();
    for (0..40) |t| try sim.tick(r, @intCast(t));
    try std.testing.expect(r.segment_written > r.progress.load(.acquire));

    // It can't be made: there's one already.
    makeTestFile(dir, "journal-000001.bbj", win32.FILE_ATTRIBUTE_NORMAL);
    try std.testing.expect(!nextSegment(r, 0));
    try std.testing.expectEqual(1, r.failures.items.len);
    try std.testing.expectEqual(Problem{ .next_journal = @backingInt(win32.ERROR_FILE_EXISTS) }, r.failures.items[0].problem);
    try std.testing.expectEqual(r.segment_written, r.progress.load(.acquire));
    win32.closeHandle(r.segment);
    while (try advance(&c, r.progress.load(.acquire)) != .idle) {}
    try std.testing.expectEqual(r.segment_written, c.offset);
    try finish(&c);
    try std.testing.expectEqual(1, r.failures.items.len);
    try std.testing.expect(!hasTestJournal(dir));
    r.allocator().free(c.chunk);
    try freeTestRecording(r);
}

test "without events.log the recording carries on, and says so once" {
    global_gpa = std.testing.allocator;
    var root_buf: PathBuf = undefined;
    const root = testTempDir(&root_buf);
    defer removeTestDir(root);
    // Read-only, so it can't be opened.
    makeTestFile(root, "events.log", win32.FILE_ATTRIBUTE_READONLY);
    var path_buf: PathBuf = undefined;
    defer if (0 == win32.SetFileAttributesW(joinPath(&path_buf, root, "events.log"), win32.FILE_ATTRIBUTE_NORMAL)) win32.panicWin32("SetFileAttributes", win32.GetLastError());

    const r = testRecording(root, false);
    var c: Compressor = .{ .recording = r, .chunk = &.{}, .kernel = undefined };
    openEvents(&c);
    logEvent(&c, 0, null, "Lost", .{});
    flushEvents(&c);
    closeEvents(&c);
    try std.testing.expectEqual(1, r.failures.items.len);
    try std.testing.expectEqual(Problem{ .events_log = @backingInt(win32.ERROR_ACCESS_DENIED) }, r.failures.items[0].problem);
    try std.testing.expect(!r.failures.items[0].stops);
    try freeTestRecording(r);
}

test "a failure that repeats is counted, and reporting one never allocates" {
    global_gpa = std.testing.allocator;
    var root_buf: PathBuf = undefined;
    const root = testTempDir(&root_buf);
    defer removeTestDir(root);
    const r = testRecording(root, false);
    r.failures.clearAndFree(r.allocator());
    r.reserveFailures();
    r.reserveFailures();
    const reserved = r.failures.capacity;
    var c: Compressor = .{ .recording = r, .chunk = &.{}, .kernel = undefined };
    openEvents(&c);

    for (1..1001) |i| r.warn(.{ .delete_file = .{ .file = .{ .journal = @intCast(i) }, .err = 5 } });
    try std.testing.expectEqual(1, r.failures.items.len);
    // Every kind there is, for the recording and a track.
    for ([_]u32{ 0, 1 }) |id| {
        for ([_]Problem{
            .{ .thread_setup = .{ .function = "SetThreadStackGuarantee", .err = 5 } },
            .{ .thread_setup = .{ .function = "SetThreadPriority", .err = 5 } },
            .{ .ring_alloc = 5 },
            .disk_too_slow,
            .disk_full,
            .{ .journal_write = 5 },
            .{ .journal_flush = 5 },
            .{ .next_journal = 5 },
            .{ .checkpoint_save = 5 },
            .{ .events_log = 5 },
            .kept_journal,
            .{ .video_mux = .{ .err = .bad_sps, .frame = null } },
            .{ .corrupt = .{ .checkpoint_open = 5 } },
        }) |problem| r.fail(id, problem);
        for (std.enums.values(FileProblem.Action)) |action| r.fail(id, .{ .track_file = .{ .action = action, .err = 5 } });
        for ([_]Problem.DoneFile{ .checkpoint, .checkpoint_tmp, .{ .journal = 7 }, .journal_list, .{ .video = 1 } }) |file|
            r.fail(id, .{ .delete_file = .{ .file = file, .err = 5 } });
    }
    try std.testing.expect(r.failures.items.len <= 2 * problem_kinds);
    try std.testing.expectEqual(reserved, r.failures.capacity);
    try std.testing.expectFmt("Deleting journal file 7 failed, error 5 (1001 times)", "{f}", .{r.failure(0)});

    logFailures(&c);
    closeEvents(&c);
    const log = readTestEvents(std.testing.allocator, root);
    defer std.testing.allocator.free(log);
    var lines = std.mem.splitScalar(u8, log, '\n');
    try std.testing.expect(std.mem.indexOf(u8, lines.next().?, "Deleting journal file 7 failed, error 5 (1001 times") != null);
    try freeTestRecording(r);
}

test "a recording allocates nothing while its devices stay the same" {
    // Only debug builds allocate from debug_allocator, which has the limit.
    if (builtin.mode != .debug) return error.SkipZigTest;
    global_gpa = std.testing.allocator;
    const gpa = std.testing.allocator;
    const kernel = try gpa.create(resample.Kernel);
    defer gpa.destroy(kernel);
    kernel.init();
    var root_buf: PathBuf = undefined;
    const root = testTempDir(&root_buf);
    defer removeTestDir(root);

    const r = testRecording(root, false);
    const ticks = 4000;
    r.start_qpc = qpc100ns() - (ticks / 100 + 1) * 10_000_000;
    r.segment_capacity = test_journal_capacity;
    var err: win32.WIN32_ERROR = undefined;
    r.segment = r.openSegment(0, test_journal_capacity, 0, &err) catch win32.panicWin32("openSegment", err);
    var c: Compressor = .{ .recording = r, .chunk = try r.allocator().alignedAlloc(u8, .@"16", @sizeOf(journal.Header)), .kernel = kernel };
    try std.testing.expect(try startCompressor(&c));
    var sim: Sim = .{ .gpa = gpa, .start_qpc = r.start_qpc };
    defer sim.deinit();
    const always: []const [2]u32 = &.{.{ 0, ticks + 1 }};
    for (&sim.tracks) |*st| st.spans = always;
    sim.video.spans = always;
    for (0..ticks) |t| {
        const tick: u32 = @intCast(t);
        // Its buffers have grown by now: any allocation from here on panics.
        if (tick == 1000) r.debug_allocator.requested_memory_limit = 0;
        try sim.tick(r, tick);
        if (tick % flush_every == 0) flushSegment(r);
        if (tick % compressor_every == 0) {
            _ = try advance(&c, r.progress.load(.acquire));
            logFailures(&c);
        }
        if (tick > 0 and tick % checkpoint_every == 0) checkpoint(&c);
    }
    r.debug_allocator.requested_memory_limit = std.math.maxInt(usize);
    writeChunk(r, .{ .len = 0, .track = 0, .seq = 0, .kind = .recording_end }, &.{});
    flushSegment(r);
    win32.closeHandle(r.segment);
    while (try advance(&c, r.progress.load(.acquire)) != .ended) {}
    try finish(&c);
    r.allocator().free(c.chunk);
    try std.testing.expectEqual(0, r.failures.items.len);
    try freeTestRecording(r);
}

test "an event is logged with its time, and a failure once" {
    global_gpa = std.testing.allocator;
    var root_buf: PathBuf = undefined;
    const root = testTempDir(&root_buf);
    defer removeTestDir(root);
    const r = testRecording(root, false);
    r.start_qpc = 5;
    var c: Compressor = .{ .recording = r, .chunk = &.{}, .kernel = undefined };
    openEvents(&c);
    logEvent(&c, r.start_qpc + (((27 * 60 + 3) * 60 + 4) * 1000 + 56) * 10_000, null, "Late", .{});
    r.warn(.{ .checkpoint_save = 5 });
    r.fail(7, .{ .track_file = .{ .action = .write, .err = 6 } });
    logFailures(&c);
    logFailures(&c);
    closeEvents(&c);
    const log = readTestEvents(std.testing.allocator, root);
    defer std.testing.allocator.free(log);
    var lines = std.mem.splitScalar(u8, log, '\n');
    try std.testing.expectEqualStrings("27:03:04.056  Late", lines.next().?);
    try std.testing.expect(std.mem.endsWith(u8, lines.next().?, "  Saving the recording's progress failed, error 5"));
    try std.testing.expect(std.mem.endsWith(u8, lines.next().?, "  Track 7: Writing the recording file failed, error 6"));
    try std.testing.expectEqualStrings("", lines.rest());
    try freeTestRecording(r);
}

test "a file that can't be created is named, and each kind of fault has its own time" {
    global_gpa = std.testing.allocator;
    var root_buf: PathBuf = undefined;
    const root = testTempDir(&root_buf);
    defer removeTestDir(root);
    const r = testRecording(root, false);
    var c: Compressor = .{ .recording = r, .chunk = &.{}, .kernel = undefined };
    openEvents(&c);
    // Its file is there already.
    const name = "events.log";
    const start: journal.TrackStart = .{
        .sample = .i16,
        .channels = 1,
        .block_align = 2,
        .rate = 48000,
        .device_format_known = 0,
        .device_sample = 0,
        .device_bits = 0,
        .device_rate = 0,
        .device_channels = 0,
        .raw = 0,
        .device_name_len = 0,
        .file_name_len = name.len,
    };
    try startTrack(&c, .{ .len = 0, .track = 1, .seq = 0, .kind = .track_start }, std.mem.asBytes(&start) ++ name);
    const t = &c.tracks.items[0];
    t.received_faults.timestamp_errors.add(10_000_000, 1);
    t.received_faults.discontinuities.add(25_000_000, 1);
    t.received_faults.discontinuities.add(30_000_000, 2);
    logFaults(&c, t);
    logFaults(&c, t);
    closeEvents(&c);
    freeTracks(&c);
    const log = readTestEvents(std.testing.allocator, root);
    defer std.testing.allocator.free(log);
    var lines = std.mem.splitScalar(u8, log, '\n');
    try std.testing.expect(std.mem.endsWith(u8, lines.next().?, "  events.log: Creating the recording file failed, error 80"));
    try std.testing.expectEqualStrings("00:00:02.500  events.log: Windows said audio was lost (3 times in 0.50 s)", lines.next().?);
    try std.testing.expectEqualStrings("00:00:01.000  events.log: Windows said a packet's time was wrong", lines.next().?);
    try std.testing.expectEqualStrings("", lines.rest());
    try freeTestRecording(r);
}

test "a checkpoint that has a failure ends its retries, so a recovery doesn't save one" {
    global_gpa = std.testing.allocator;
    var root_buf: PathBuf = undefined;
    const root = testTempDir(&root_buf);
    defer removeTestDir(root);
    const r = testRecording(root, false);
    var c: Compressor = .{ .recording = r, .chunk = &.{}, .kernel = undefined, .retryable = true };
    r.recovering = true;
    checkpoint(&c);
    try std.testing.expect(c.retryable);
    try std.testing.expect(!hasTestJournal(root));
    r.recovering = false;
    checkpoint(&c);
    try std.testing.expect(!c.retryable);
    try std.testing.expect(hasTestJournal(root));
    try destroyTestRecording(r);
}

test "what a recovery that can't start says" {
    global_gpa = std.testing.allocator;
    const gpa = std.testing.allocator;
    var root_buf: PathBuf = undefined;
    const root = testTempDir(&root_buf);
    defer removeTestDir(root);
    var failures: std.ArrayList(Recording.Failure) = .empty;
    defer failures.deinit(gpa);

    // Relative, so it's only too long as a full path.
    const long: [max_dir:0]u16 = @splat('a');
    try std.testing.expectEqual(Recovery.path_too_long, recover(&long, &failures, gpa));
    var dir_buf: PathBuf = undefined;
    const dir = joinPath(&dir_buf, root, "recording");
    try std.testing.expectEqual(Recovery.not_found, recover(dir, &failures, gpa));
    makeTestDir(dir);
    try std.testing.expectEqual(Recovery.nothing_to_recover, recover(dir, &failures, gpa));

    makeTestFile(dir, "journal-000000.bbj", win32.FILE_ATTRIBUTE_NORMAL);
    {
        var err: win32.WIN32_ERROR = undefined;
        const lock = lockRecording(dir, &err) catch win32.panicWin32("lockRecording", err);
        defer win32.closeHandle(lock);
        try std.testing.expectEqual(Recovery.busy, recover(dir, &failures, gpa));
    }
    makeTestFile(dir, "recording.lock", win32.FILE_ATTRIBUTE_READONLY);
    const recovery = recover(dir, &failures, gpa);
    var path_buf: PathBuf = undefined;
    if (0 == win32.SetFileAttributesW(joinPath(&path_buf, dir, "recording.lock"), win32.FILE_ATTRIBUTE_NORMAL)) win32.panicWin32("SetFileAttributes", win32.GetLastError());
    try std.testing.expectEqualStrings("locking", recovery.failed.action);
    try std.testing.expectEqual(@backingInt(win32.ERROR_ACCESS_DENIED), recovery.failed.err);
    try std.testing.expectEqual(0, failures.items.len);
}

fn makeTestFile(dir: []const u16, name: []const u8, attributes: win32.FILE_FLAGS_AND_ATTRIBUTES) void {
    var path_buf: PathBuf = undefined;
    const h = win32.CreateFileW(joinPath(&path_buf, dir, name), .{ .FILE_WRITE_DATA = 1 }, .{}, null, .CREATE_NEW, attributes, null);
    if (h == win32.INVALID_HANDLE_VALUE) win32.panicWin32("CreateFile(test)", win32.GetLastError());
    win32.closeHandle(h);
}

test "a recording starts and stops, or says why it couldn't start" {
    global_gpa = std.testing.allocator;
    var root_buf: PathBuf = undefined;
    const root = testTempDir(&root_buf);
    defer removeTestDir(root);
    // Only takes messages: it's never on screen.
    const hwnd = win32.CreateWindowExW(.{}, win32.L("Static"), null, .{}, 0, 0, 0, 0, win32.HWND_MESSAGE, null, null, null) orelse
        win32.panicWin32("CreateWindowEx(test)", win32.GetLastError());
    defer if (0 == win32.DestroyWindow(hwnd)) win32.panicWin32("DestroyWindow(test)", win32.GetLastError());

    const long: [max_dir]u16 = @splat('a');
    try std.testing.expectEqualStrings("Couldn't start recording: the recordings folder's path is too long, 194 characters", Recording.create(hwnd, &long).failed.slice());
    var missing_buf: PathBuf = undefined;
    try std.testing.expectEqualStrings("Couldn't create a folder for the recording, error 3", Recording.create(hwnd, joinPath(&missing_buf, root, "missing")).failed.slice());

    const r = Recording.create(hwnd, root).ok;
    var dir_buf: PathBuf = undefined;
    @memcpy(dir_buf[0..r.dir.len], r.dir);
    dir_buf[r.dir.len] = 0;
    const dir = dir_buf[0..r.dir.len :0];
    try std.testing.expect(hasTestJournal(dir));
    const info: TrackInfo = .{
        .media = .{ .audio = .{ .input = .{ .sample = .i16, .channels = 1, .rate = 48000, .block_align = 2 }, .device_format = null, .raw = false } },
        .device_id = "mic",
        .device_name = "Mic",
    };
    r.addTrack(1, info).?.close(.{ .failed = .init("The microphone was disconnected", .{}) });
    r.addTrack(2, info).?.close(.removed);
    r.addTrack(3, info).?.close(.recording_end);
    try finishTestRecording(r, hwnd);
    const log = readTestEvents(std.testing.allocator, dir);
    defer std.testing.allocator.free(log);
    var lines = std.mem.splitScalar(u8, log, '\n');
    for ([_][]const u8{ "  Mic.flac: The microphone was disconnected", "  Mic.flac: Removed", "  Recording stopped" }) |event|
        try std.testing.expect(std.mem.endsWith(u8, lines.next().?, event));
    try std.testing.expectEqualStrings("", lines.rest());
    for ([_][]const u8{ "events.log", "Mic.flac" }) |name| {
        var path_buf: PathBuf = undefined;
        if (0 == win32.DeleteFileW(joinPath(&path_buf, dir, name))) win32.panicWin32("DeleteFile(test)", win32.GetLastError());
    }
    // Its journal and lock are gone.
    if (0 == win32.RemoveDirectoryW(dir)) win32.panicWin32("RemoveDirectory(test)", win32.GetLastError());
}

test "a source that changes its format goes on in another file, and back in its first" {
    global_gpa = std.testing.allocator;
    var root_buf: PathBuf = undefined;
    const root = testTempDir(&root_buf);
    defer removeTestDir(root);
    const hwnd = win32.CreateWindowExW(.{}, win32.L("Static"), null, .{}, 0, 0, 0, 0, win32.HWND_MESSAGE, null, null, null) orelse
        win32.panicWin32("CreateWindowEx(test)", win32.GetLastError());
    defer if (0 == win32.DestroyWindow(hwnd)) win32.panicWin32("DestroyWindow(test)", win32.GetLastError());

    const r = Recording.create(hwnd, root).ok;
    const source_id = 7;
    for ([_]struct { u32, []const u8 }{ .{ 48000, "Mic.flac" }, .{ 44100, "Mic (2).flac" }, .{ 48000, "Mic.flac" } }) |case| {
        const rate, const file_name = case;
        const track = r.addTrack(source_id, .{
            .media = .{ .audio = .{ .input = .{ .sample = .i16, .channels = 1, .rate = rate, .block_align = 2 }, .device_format = null, .raw = false } },
            .device_id = "mic",
            .device_name = "Mic",
        }).?;
        try std.testing.expectEqualStrings(file_name, track.file_name);
        try std.testing.expectEqual(source_id, r.sourceOf(track.id));
        track.push(null, 480, 0, qpc100ns(), .{});
        track.close(.removed);
    }
    try finishTestRecording(r, hwnd);
}

/// Stops it once its tracks are closed, and waits for its files.
pub fn finishTestRecording(r: *Recording, hwnd: win32.HWND) !void {
    r.stop();
    var msg: win32.MSG = undefined;
    while (true) switch (win32.GetMessageW(&msg, hwnd, failed_msg, finished_msg)) {
        -1 => win32.panicWin32("GetMessage", win32.GetLastError()),
        else => {
            if (msg.message == finished_msg) break;
            std.debug.print("{f}\n", .{r.failure(msg.wParam).problem});
            return error.TestRecordingFailed;
        },
    };
    try std.testing.expectEqual(@intFromPtr(r), @as(usize, @bitCast(msg.lParam)));
    r.destroy(struct {
        fn check(debug_allocator: *DebugAllocator) void {
            if (debug_allocator.deinit() == .leak) std.debug.panic("the recording leaked memory", .{});
        }
    }.check);
}

test "a track with more channels than FLAC stores is reported as damage" {
    var c: Compressor = .{ .recording = undefined, .chunk = &.{}, .kernel = undefined };
    var start = std.mem.zeroes(journal.TrackStart);
    start.sample = .i16;
    start.channels = flac.max_channels;
    start.block_align = 2 * flac.max_channels;
    start.rate = 48000;
    start.file_name_len = 1;
    try checkTrackStart(&c, 1, start);
    start.channels += 1;
    start.block_align += 2;
    try std.testing.expectError(error.Corrupt, checkTrackStart(&c, 1, start));
    try std.testing.expect(c.problem.? == .track_format);
}

var test_dirs: u32 = 0;

pub fn testTempDir(buf: *PathBuf) [:0]const u16 {
    var tmp: [max_path]u16 = undefined;
    const n = win32.GetTempPathW(tmp.len, @ptrCast(&tmp));
    if (n == 0 or n >= tmp.len) win32.panicWin32("GetTempPath", win32.GetLastError());
    var name_buf: [64]u8 = undefined;
    // GetTempPath ends with a backslash.
    test_dirs += 1;
    const dir = joinPath(buf, tmp[0 .. n - 1], std.fmt.bufPrint(&name_buf, "BlackBoxTest-{d}-{d}", .{ win32.GetCurrentProcessId(), test_dirs }) catch unreachable);
    makeTestDir(dir);
    return dir;
}

fn makeTestDir(dir: [:0]const u16) void {
    if (0 == win32.CreateDirectoryW(dir, null)) win32.panicWin32("CreateDirectory(test)", win32.GetLastError());
}

fn hasTestJournal(dir: []const u16) bool {
    var err: win32.WIN32_ERROR = undefined;
    return unfinished(dir, &err) catch win32.panicWin32("unfinished", err);
}

/// Calls `f(ctx, name)` for each file (not folder) in `dir`.
fn eachTestFile(dir: []const u16, ctx: anytype, comptime f: fn (@TypeOf(ctx), []const u16) void) void {
    var pattern_buf: PathBuf = undefined;
    const pattern = joinPath(&pattern_buf, dir, "*");
    var data: win32.WIN32_FIND_DATAW = undefined;
    const find = win32.FindFirstFileW(pattern, &data);
    // FindFileHandle: INVALID_HANDLE_VALUE as an integer.
    if (find == -1) win32.panicWin32("FindFirstFile", win32.GetLastError());
    defer findClose(find);
    while (true) {
        if (data.dwFileAttributes & @as(u32, @bitCast(win32.FILE_ATTRIBUTE_DIRECTORY)) == 0)
            f(ctx, std.mem.sliceTo(&data.cFileName, 0));
        if (0 == win32.FindNextFileW(find, &data)) {
            if (win32.GetLastError() == .ERROR_NO_MORE_FILES) break;
            win32.panicWin32("FindNextFile", win32.GetLastError());
        }
    }
}

fn listTestDir(gpa: std.mem.Allocator, dir: []const u16, names: *std.ArrayList([]u8)) !void {
    const Ctx = struct {
        gpa: std.mem.Allocator,
        names: *std.ArrayList([]u8),
        fn add(ctx: @This(), name: []const u16) void {
            const utf8 = std.unicode.wtf16LeToWtf8Alloc(ctx.gpa, name) catch @panic("out of memory");
            ctx.names.append(ctx.gpa, utf8) catch @panic("out of memory");
        }
    };
    eachTestFile(dir, Ctx{ .gpa = gpa, .names = names }, Ctx.add);
}

/// Copies every file, as a crash leaves them: whatever's on the disk, files still open
/// included (opened sharing everything, as the recording's own handles allow).
fn copyTestDir(from: []const u16, to: []const u16) void {
    const Ctx = struct {
        from: []const u16,
        to: []const u16,
        fn copy(ctx: @This(), name: []const u16) void {
            var name_utf8: [3 * max_path]u8 = undefined;
            const n = std.unicode.wtf16LeToWtf8(&name_utf8, name);
            // Held open (unshared) by whoever is working on the recording, and gone after a
            // crash (deleted on close).
            if (std.mem.eql(u8, name_utf8[0..n], "recording.lock")) return;
            var src_buf: PathBuf = undefined;
            var dst_buf: PathBuf = undefined;
            const src = win32.CreateFileW(joinPath(&src_buf, ctx.from, name_utf8[0..n]), .{ .FILE_READ_DATA = 1 }, .{ .READ = 1, .WRITE = 1, .DELETE = 1 }, null, .OPEN_EXISTING, .{ .FILE_ATTRIBUTE_NORMAL = 1 }, null);
            if (src == win32.INVALID_HANDLE_VALUE) win32.panicWin32("CreateFile(copy from)", win32.GetLastError());
            defer win32.closeHandle(src);
            const dst = win32.CreateFileW(joinPath(&dst_buf, ctx.to, name_utf8[0..n]), .{ .FILE_WRITE_DATA = 1 }, .{}, null, .CREATE_NEW, .{ .FILE_ATTRIBUTE_NORMAL = 1 }, null);
            if (dst == win32.INVALID_HANDLE_VALUE) win32.panicWin32("CreateFile(copy to)", win32.GetLastError());
            defer win32.closeHandle(dst);
            var buf: [64 * 1024]u8 = undefined;
            while (true) {
                var got: u32 = undefined;
                if (0 == win32.ReadFile(src, &buf, buf.len, &got, null)) win32.panicWin32("ReadFile(copy)", win32.GetLastError());
                if (got == 0) break;
                var put: u32 = undefined;
                if (0 == win32.WriteFile(dst, &buf, got, &put, null) or put != got) win32.panicWin32("WriteFile(copy)", win32.GetLastError());
            }
        }
    };
    eachTestFile(from, Ctx{ .from = from, .to = to }, Ctx.copy);
}

/// Deletes the test folder and everything in it (folders one level down, files in those).
pub fn removeTestDir(dir: [:0]const u16) void {
    const Ctx = struct {
        dir: []const u16,
        fn delete(ctx: @This(), name: []const u16) void {
            var name_utf8: [3 * max_path]u8 = undefined;
            const n = std.unicode.wtf16LeToWtf8(&name_utf8, name);
            var path_buf: PathBuf = undefined;
            if (0 == win32.DeleteFileW(joinPath(&path_buf, ctx.dir, name_utf8[0..n]))) win32.panicWin32("DeleteFile(test)", win32.GetLastError());
        }
    };
    var pattern_buf: PathBuf = undefined;
    const pattern = joinPath(&pattern_buf, dir, "*");
    var data: win32.WIN32_FIND_DATAW = undefined;
    const find = win32.FindFirstFileW(pattern, &data);
    // FindFileHandle: INVALID_HANDLE_VALUE as an integer.
    if (find == -1) win32.panicWin32("FindFirstFile", win32.GetLastError());
    while (true) {
        const name = std.mem.sliceTo(&data.cFileName, 0);
        const is_dir = data.dwFileAttributes & @as(u32, @bitCast(win32.FILE_ATTRIBUTE_DIRECTORY)) != 0;
        const dot = std.mem.eql(u16, name, win32.L(".")) or std.mem.eql(u16, name, win32.L(".."));
        if (is_dir and !dot) {
            var name_utf8: [3 * max_path]u8 = undefined;
            const n = std.unicode.wtf16LeToWtf8(&name_utf8, name);
            var sub_buf: PathBuf = undefined;
            const sub = joinPath(&sub_buf, dir, name_utf8[0..n]);
            eachTestFile(sub, Ctx{ .dir = sub }, Ctx.delete);
            if (0 == win32.RemoveDirectoryW(sub)) win32.panicWin32("RemoveDirectory(test)", win32.GetLastError());
        }
        if (0 == win32.FindNextFileW(find, &data)) {
            if (win32.GetLastError() == .ERROR_NO_MORE_FILES) break;
            win32.panicWin32("FindNextFile", win32.GetLastError());
        }
    }
    findClose(find);
    eachTestFile(dir, Ctx{ .dir = dir }, Ctx.delete);
    if (0 == win32.RemoveDirectoryW(dir)) win32.panicWin32("RemoveDirectory(test)", win32.GetLastError());
}

fn readTestFile(gpa: std.mem.Allocator, path: [:0]const u16) []u8 {
    const h = win32.CreateFileW(path, .{ .FILE_READ_DATA = 1 }, .{ .READ = 1 }, null, .OPEN_EXISTING, .{ .FILE_ATTRIBUTE_NORMAL = 1 }, null);
    if (h == win32.INVALID_HANDLE_VALUE) win32.panicWin32("CreateFile(read test file)", win32.GetLastError());
    defer win32.closeHandle(h);
    var size: win32.LARGE_INTEGER = undefined;
    if (0 == win32.GetFileSizeEx(h, &size)) win32.panicWin32("GetFileSizeEx", win32.GetLastError());
    const bytes = gpa.alloc(u8, @intCast(size.QuadPart)) catch @panic("out of memory");
    var got: u32 = undefined;
    if (0 == win32.ReadFile(h, bytes.ptr, @intCast(bytes.len), &got, null) or got != bytes.len) win32.panicWin32("ReadFile(test file)", win32.GetLastError());
    return bytes;
}
