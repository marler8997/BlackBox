//! Drawn with GDI, so it can also say that the GPU failed.

pub const App = struct {
    window_title: [:0]const u16,
    /// Takes no input while the dialog is open.
    owner: ?win32.HWND = null,
    before_show: ?*const fn (win32.HWND) void = null,
};

pub const Button = struct {
    label: []const u16,
    style: enum { primary, normal, danger },
    text_to_copy: ?[]const u16 = null,
};

pub const Spec = struct {
    title: []const u16,
    message: []const u16 = &.{},
    muted_message: []const u16 = &.{},
    buttons: []const Button,
    close_when: ?*const fn () bool = null,
};

pub const Result = union(enum) {
    button: usize,
    dismissed,
    close_when,
    failed: Problem,
};

/// Runs its own message loop until the dialog closes.
pub fn show(app: App, spec: Spec) Result {
    if (spec.buttons.len > max_buttons) std.debug.panic("a dialog has {} buttons, at most {} fit", .{ spec.buttons.len, max_buttons });
    var d: Dialog = .{ .spec = spec };
    var problem: Problem = undefined;
    return d.run(app, &problem) catch |err| switch (err) {
        error.Failed => .{ .failed = problem },
    };
}

pub const Problem = struct {
    function: []const u8,
    code: ?Code,

    pub const Code = union(enum) {
        win32: win32.WIN32_ERROR,
        hresult: win32.HRESULT,

        pub fn format(c: Code, w: *std.Io.Writer) std.Io.Writer.Error!void {
            switch (c) {
                .win32 => |e| try w.print("error {d}", .{@backingInt(e)}),
                .hresult => |hr| try w.print("error 0x{X:0>8}", .{@as(u32, @bitCast(hr))}),
            }
        }
    };

    pub fn format(p: Problem, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{s} failed", .{p.function});
        if (p.code) |code| try w.print(", {f}", .{code});
    }

    fn lastError(p: *Problem, function: []const u8) error{Failed} {
        p.* = .{ .function = function, .code = .{ .win32 = win32.GetLastError() } };
        return error.Failed;
    }

    /// For the GDI functions that don't set the last error: it would be an older one.
    fn noCode(p: *Problem, function: []const u8) error{Failed} {
        p.* = .{ .function = function, .code = null };
        return error.Failed;
    }
};

test Problem {
    var p: Problem = undefined;
    win32.SetLastError(.ERROR_NOT_ENOUGH_MEMORY);
    try std.testing.expectEqual(error.Failed, p.lastError("CreateWindowEx"));
    try std.testing.expectFmt("CreateWindowEx failed, error 8", "{f}", .{p});
    try std.testing.expectEqual(error.Failed, p.noCode("SelectObject"));
    try std.testing.expectFmt("SelectObject failed", "{f}", .{p});
    p.code = .{ .hresult = win32.E_ACCESSDENIED };
    try std.testing.expectFmt("SelectObject failed, error 0x80070005", "{f}", .{p});
}

/// Before Windows 10 2004 there's no such setting, and the title bar stays light.
pub fn darkTitleBar(hwnd: win32.HWND, p: *Problem) error{Failed}!void {
    const dark: win32.BOOL = 1;
    const hr = win32.DwmSetWindowAttribute(hwnd, win32.DWMWA_USE_IMMERSIVE_DARK_MODE, &dark, @sizeOf(win32.BOOL));
    if (hr.failed and hr != win32.E_INVALIDARG) {
        p.* = .{ .function = "DwmSetWindowAttribute(dark mode)", .code = .{ .hresult = hr } };
        return error.Failed;
    }
}

test show {
    const t = struct {
        var owner: win32.HWND = undefined;
        var hwnd: win32.HWND = undefined;
        var owner_was_enabled: bool = undefined;
        var opened_another = false;
        const restored: win32.RECT = .{ .left = 100, .top = 100, .right = 1000, .bottom = 800 };

        fn opened(h: win32.HWND) void {
            hwnd = h;
        }

        fn pressKeys(h: win32.HWND) void {
            const unnamed_key = 0xe8;
            post(h, win32.WM_KEYDOWN, unnamed_key);
            post(h, win32.WM_KEYDOWN, @backingInt(win32.VK_RETURN));
            post(h, win32.WM_KEYDOWN, @backingInt(win32.VK_ESCAPE));
        }

        fn holdEnter(h: win32.HWND) void {
            const was_down = 1 << 30;
            if (0 == win32.PostMessageW(h, win32.WM_KEYDOWN, @backingInt(win32.VK_RETURN), was_down)) win32.panicWin32("PostMessage", win32.GetLastError());
            post(h, win32.WM_KEYDOWN, @backingInt(win32.VK_ESCAPE));
        }

        fn close(h: win32.HWND) void {
            post(h, win32.WM_CLOSE, 0);
        }

        fn openAnother() bool {
            // The timer goes on while the other is open.
            if (opened_another) return false;
            opened_another = true;
            const under = hwnd;
            var over: Spec = .{ .title = win32.L("Another"), .buttons = &.{} };
            over.close_when = expectUnderDisabled;
            std.debug.assert(show(.{ .window_title = win32.L("Black Box test"), .owner = under }, over) == .close_when);
            std.debug.assert(win32.IsWindowEnabled(under) != 0);
            std.debug.assert(win32.IsWindowEnabled(owner) == 0);
            return true;
        }

        fn expectUnderDisabled() bool {
            std.debug.assert(win32.IsWindowEnabled(hwnd) == 0);
            return true;
        }

        fn expectOverRestored() bool {
            var r: win32.RECT = undefined;
            if (0 == win32.GetWindowRect(hwnd, &r)) win32.panicWin32("GetWindowRect", win32.GetLastError());
            std.debug.assert(@abs(r.left + r.right - (restored.left + restored.right)) <= 2);
            std.debug.assert(@abs(r.top + r.bottom - (restored.top + restored.bottom)) <= 2);
            return true;
        }

        fn expectFits() bool {
            const l = &dialogFromHwnd(hwnd).layout;
            var p: Problem = undefined;
            const work = workArea(hwnd, &p) catch std.debug.panic("{f}", .{p});
            var r: win32.RECT = undefined;
            if (0 == win32.GetWindowRect(hwnd, &r)) win32.panicWin32("GetWindowRect", win32.GetLastError());
            std.debug.assert(r.top >= work.top and r.bottom <= work.bottom);
            std.debug.assert(l.message.top < l.message.bottom);
            std.debug.assert(l.message.bottom < l.muted_message.top);
            std.debug.assert(l.muted_message.bottom < l.buttons_top);
            std.debug.assert(l.button(1, 0).bottom < l.client.cy);
            return true;
        }

        fn post(h: win32.HWND, msg: u32, wparam: win32.WPARAM) void {
            if (0 == win32.PostMessageW(h, msg, wparam, 0)) win32.panicWin32("PostMessage", win32.GetLastError());
        }

        fn quit(_: win32.HWND) void {
            win32.PostQuitMessage(7);
        }

        fn clickSecond() bool {
            const d = dialogFromHwnd(hwnd);
            owner_was_enabled = win32.IsWindowEnabled(owner) != 0;
            const first = d.layout.button(2, 0);
            const second = d.layout.button(2, 1);
            mouse(win32.WM_LBUTTONDOWN, first);
            mouse(win32.WM_LBUTTONUP, second);
            std.debug.assert(d.result == null);
            mouse(win32.WM_LBUTTONDOWN, second);
            mouse(win32.WM_LBUTTONUP, second);
            _ = win32.SendMessageW(hwnd, win32.WM_CLOSE, 0, 0);
            return true;
        }

        fn mouse(msg: u32, r: win32.RECT) void {
            const x: usize = @intCast(@divTrunc(r.left + r.right, 2));
            const y: usize = @intCast(@divTrunc(r.top + r.bottom, 2));
            _ = win32.SendMessageW(hwnd, msg, 0, @bitCast(y << 16 | x));
        }

        fn failToPaint() bool {
            const d = dialogFromHwnd(hwnd);
            const font = d.fonts.title;
            defer d.fonts.title = font;
            // Not a font.
            d.fonts.title = @ptrFromInt(1);
            win32.invalidateHwnd(hwnd);
            if (0 == win32.UpdateWindow(hwnd)) win32.panicWin32("UpdateWindow", win32.GetLastError());
            return false;
        }

        fn refuseWindows(code: i32, wparam: win32.WPARAM, lparam: win32.LPARAM) callconv(.winapi) win32.LRESULT {
            if (code == win32.HCBT_CREATEWND) return 1;
            return win32.CallNextHookEx(null, code, wparam, lparam);
        }

        fn yes() bool {
            return true;
        }
    };
    // Its own desktop: on the user's, the windows would take the focus.
    const users_desktop = win32.GetThreadDesktop(win32.GetCurrentThreadId()) orelse win32.panicWin32("GetThreadDesktop", win32.GetLastError());
    // The flag isn't needed, but zigwin32 has no value for none.
    const desktop = win32.CreateDesktopW(win32.L("BlackBoxTest"), null, null, win32.DF_ALLOWOTHERACCOUNTHOOK, win32.GENERIC_ALL, null) orelse
        win32.panicWin32("CreateDesktop", win32.GetLastError());
    defer if (0 == win32.CloseDesktop(desktop)) win32.panicWin32("CloseDesktop", win32.GetLastError());
    if (0 == win32.SetThreadDesktop(desktop)) win32.panicWin32("SetThreadDesktop", win32.GetLastError());
    defer if (0 == win32.SetThreadDesktop(users_desktop)) win32.panicWin32("SetThreadDesktop(the user's)", win32.GetLastError());

    t.owner = win32.CreateWindowExW(.{}, win32.L("Static"), null, win32.WS_POPUP, 0, 0, 400, 400, null, null, null, null) orelse
        win32.panicWin32("CreateWindowEx(owner)", win32.GetLastError());
    defer if (0 == win32.DestroyWindow(t.owner)) win32.panicWin32("DestroyWindow(owner)", win32.GetLastError());

    const title = win32.L("Black Box test");
    const buttons: []const Button = &.{ .{ .label = win32.L("Primary"), .style = .primary }, .{ .label = win32.L("Other"), .style = .normal } };
    const spec: Spec = .{ .title = win32.L("Testing the dialog"), .message = win32.L("It closes by itself."), .muted_message = win32.L("Nothing to do."), .buttons = buttons };
    var timed = spec;

    timed.close_when = t.clickSecond;
    try std.testing.expectEqual(Result{ .button = 1 }, show(.{ .window_title = title, .owner = t.owner, .before_show = t.opened }, timed));
    try std.testing.expect(!t.owner_was_enabled);
    try std.testing.expect(win32.IsWindowEnabled(t.owner) != 0);

    try std.testing.expectEqual(Result{ .button = 0 }, show(.{ .window_title = title, .owner = t.owner, .before_show = t.pressKeys }, spec));
    var no_primary = spec;
    no_primary.buttons = buttons[1..];
    try std.testing.expectEqual(Result.dismissed, show(.{ .window_title = title, .owner = t.owner, .before_show = t.pressKeys }, no_primary));

    try std.testing.expectEqual(Result.dismissed, show(.{ .window_title = title, .owner = t.owner, .before_show = t.holdEnter }, spec));

    timed.close_when = t.openAnother;
    try std.testing.expectEqual(Result.close_when, show(.{ .window_title = title, .owner = t.owner, .before_show = t.opened }, timed));
    try std.testing.expect(win32.IsWindowEnabled(t.owner) != 0);

    const minimized = win32.CreateWindowExW(.{}, win32.L("Static"), null, win32.WS_OVERLAPPEDWINDOW, t.restored.left, t.restored.top, t.restored.right - t.restored.left, t.restored.bottom - t.restored.top, null, null, null, null) orelse
        win32.panicWin32("CreateWindowEx", win32.GetLastError());
    defer if (0 == win32.DestroyWindow(minimized)) win32.panicWin32("DestroyWindow", win32.GetLastError());
    _ = win32.ShowWindow(minimized, win32.SW_SHOWMINNOACTIVE);
    timed.close_when = t.expectOverRestored;
    try std.testing.expectEqual(Result.close_when, show(.{ .window_title = title, .owner = minimized, .before_show = t.opened }, timed));

    const line = win32.L("A line.\r\n");
    var tall: [300 * line.len]u16 = undefined;
    for (0..300) |i| @memcpy(tall[i * line.len ..][0..line.len], line);
    timed.message = &tall;
    timed.close_when = t.expectFits;
    try std.testing.expectEqual(Result.close_when, show(.{ .window_title = title, .owner = t.owner, .before_show = t.opened }, timed));
    timed.message = spec.message;

    _ = win32.EnableWindow(t.owner, 0);
    try std.testing.expectEqual(Result.dismissed, show(.{ .window_title = title, .owner = t.owner, .before_show = t.close }, spec));
    try std.testing.expect(win32.IsWindowEnabled(t.owner) == 0);
    _ = win32.EnableWindow(t.owner, 1);

    try std.testing.expectEqual(Result.dismissed, show(.{ .window_title = title, .owner = t.owner, .before_show = t.quit }, spec));
    var msg: win32.MSG = undefined;
    try std.testing.expectEqual(0, win32.GetMessageW(&msg, null, 0, 0));
    try std.testing.expectEqual(7, msg.wParam);

    timed.close_when = t.yes;
    try std.testing.expectEqual(Result.close_when, show(.{ .window_title = title }, timed));

    timed.close_when = t.failToPaint;
    try std.testing.expectEqualStrings("SelectObject", show(.{ .window_title = title, .owner = t.owner, .before_show = t.opened }, timed).failed.function);
    try std.testing.expect(win32.IsWindowEnabled(t.owner) != 0);

    const hook = win32.SetWindowsHookExW(win32.WH_CBT, t.refuseWindows, null, win32.GetCurrentThreadId()) orelse
        win32.panicWin32("SetWindowsHookEx", win32.GetLastError());
    defer if (0 == win32.UnhookWindowsHookEx(hook)) win32.panicWin32("UnhookWindowsHookEx", win32.GetLastError());
    try std.testing.expectEqualStrings("CreateWindowEx", show(.{ .window_title = title, .owner = t.owner }, spec).failed.function);
    try std.testing.expect(win32.IsWindowEnabled(t.owner) != 0);
}

const class_name = win32.L("BlackBoxDialog");
const style: win32.WINDOW_STYLE = .{ .DLGFRAME = 1, .BORDER = 1, .SYSMENU = 1 };

/// Those of src/bb.zig, made opaque: GDI doesn't blend.
const color = struct {
    const window: win32.COLORREF = .rgb(24, 24, 28);
    const text: win32.COLORREF = .rgb(235, 235, 240);
    const dim: win32.COLORREF = .rgb(175, 175, 185);
    const button: win32.COLORREF = .rgb(68, 68, 80);
    const button_hot: win32.COLORREF = .rgb(95, 95, 110);
    const accent: win32.COLORREF = .rgb(160, 88, 45);
    const accent_hot: win32.COLORREF = .rgb(188, 106, 58);
    const danger: win32.COLORREF = .rgb(160, 40, 40);
    const danger_hot: win32.COLORREF = .rgb(190, 50, 50);
};

const Dialog = struct {
    spec: Spec,
    result: ?Result = null,
    copied: union(enum) { no, yes, failed: Problem } = .no,
    hovered_button: ?usize = null,
    pressed_button: ?usize = null,
    tracking_mouse: bool = false,
    dpi: u32 = 0,
    fonts: Fonts = .{},
    layout: Layout = undefined,

    fn run(d: *Dialog, app: App, p: *Problem) error{Failed}!Result {
        const hinstance = win32.GetModuleHandleW(null);
        const wc: win32.WNDCLASSEXW = .{
            .cbSize = @sizeOf(win32.WNDCLASSEXW),
            .style = .{},
            .lpfnWndProc = wndProc,
            .cbClsExtra = 0,
            .cbWndExtra = @sizeOf(usize),
            .hInstance = hinstance,
            .hIcon = win32.LoadIconW(hinstance, @ptrFromInt(1)) orelse return p.lastError("LoadIcon"),
            .hCursor = win32.LoadCursorW(null, win32.IDC_ARROW) orelse return p.lastError("LoadCursor"),
            .hbrBackground = null,
            .lpszMenuName = null,
            .lpszClassName = class_name,
            .hIconSm = null,
        };
        if (0 == win32.RegisterClassExW(&wc)) switch (win32.GetLastError()) {
            .ERROR_CLASS_ALREADY_EXISTS => {},
            else => return p.lastError("RegisterClassEx"),
        };

        // Made on the monitor it's shown on, so it has that one's DPI from the start.
        const owner_work: ?win32.RECT = if (app.owner) |owner| try workArea(owner, p) else null;
        defer d.fonts.deinit();
        const hwnd = win32.CreateWindowExW(
            .{},
            class_name,
            app.window_title,
            style,
            if (owner_work) |r| r.left else win32.CW_USEDEFAULT,
            if (owner_work) |r| r.top else win32.CW_USEDEFAULT,
            0,
            0,
            app.owner,
            null,
            hinstance,
            d,
        ) orelse return p.lastError("CreateWindowEx");
        defer if (0 == win32.DestroyWindow(hwnd)) win32.panicWin32("DestroyWindow", win32.GetLastError());
        if (app.before_show) |before_show| before_show(hwnd);
        try darkTitleBar(hwnd, p);
        try d.setDpi(hwnd, win32.dpiFromHwnd(hwnd), p);
        const work = owner_work orelse try workArea(hwnd, p);
        var over = work;
        if (app.owner) |owner| {
            if (win32.IsIconic(owner) != 0) {
                // Where it goes when it's restored.
                var placement: win32.WINDOWPLACEMENT = undefined;
                placement.length = @sizeOf(win32.WINDOWPLACEMENT);
                if (0 == win32.GetWindowPlacement(owner, &placement)) return p.lastError("GetWindowPlacement");
                over = placement.rcNormalPosition;
            } else if (0 == win32.GetWindowRect(owner, &over)) return p.lastError("GetWindowRect");
        }
        try d.sizeAndCenter(hwnd, work, over, p);
        if (d.spec.close_when != null) {
            if (0 == win32.SetTimer(hwnd, 1, 250, null)) return p.lastError("SetTimer");
        }
        const disabled_owner = if (app.owner) |owner| win32.EnableWindow(owner, 0) == 0 else false;
        // Before destroying the dialog, so Windows activates the owner next, not another program.
        defer if (disabled_owner) {
            _ = win32.EnableWindow(app.owner.?, 1);
        };
        _ = win32.ShowWindow(hwnd, win32.SW_SHOWNORMAL);

        while (d.result == null) {
            var msg: win32.MSG = undefined;
            switch (win32.GetMessageW(&msg, null, 0, 0)) {
                -1 => win32.panicWin32("GetMessage", win32.GetLastError()),
                0 => {
                    // Again, for the caller's own loop.
                    win32.PostQuitMessage(@intCast(msg.wParam));
                    return .dismissed;
                },
                else => {},
            }
            _ = win32.TranslateMessage(&msg);
            _ = win32.DispatchMessageW(&msg);
        }
        return d.result.?;
    }

    fn end(d: *Dialog, hwnd: win32.HWND, result: Result) void {
        if (d.result != null) return;
        d.result = result;
        // GetMessage doesn't return for messages other threads send: this wakes it.
        if (0 == win32.PostMessageW(hwnd, win32.WM_NULL, 0, 0)) win32.panicWin32("PostMessage(WM_NULL)", win32.GetLastError());
    }

    fn setDpi(d: *Dialog, hwnd: win32.HWND, dpi: u32, p: *Problem) error{Failed}!void {
        if (d.dpi == dpi) return;
        var fonts: Fonts = .{};
        errdefer fonts.deinit();
        fonts.title = try Fonts.font(dpi, 20, .SEMIBOLD, p);
        fonts.body = try Fonts.font(dpi, 15, .NORMAL, p);
        const hdc = win32.GetDC(hwnd) orelse return p.lastError("GetDC");
        defer if (0 == win32.ReleaseDC(hwnd, hdc)) win32.panicWin32("ReleaseDC", win32.GetLastError());
        const work = try workArea(hwnd, p);
        const frame = try frameSize(.{ .cx = 0, .cy = 0 }, dpi, p);
        d.layout = try .init(d.spec, dpi, work.bottom - work.top - frame.cy, hdc, fonts.body.?, p);
        d.fonts.deinit();
        d.fonts = fonts;
        d.dpi = dpi;
    }

    fn frameSize(client: win32.SIZE, dpi: u32, p: *Problem) error{Failed}!win32.SIZE {
        var frame: win32.RECT = .{ .left = 0, .top = 0, .right = client.cx, .bottom = client.cy };
        if (0 == win32.AdjustWindowRectExForDpi(
            &frame,
            style,
            0,
            .{},
            dpi,
        )) return p.lastError("AdjustWindowRectExForDpi");
        return .{ .cx = frame.right - frame.left, .cy = frame.bottom - frame.top };
    }

    fn sizeAndCenter(d: *const Dialog, hwnd: win32.HWND, work: win32.RECT, over: win32.RECT, p: *Problem) error{Failed}!void {
        const frame = try frameSize(d.layout.client, d.dpi, p);
        const x = over.left + @divTrunc(over.right - over.left - frame.cx, 2);
        const y = over.top + @divTrunc(over.bottom - over.top - frame.cy, 2);
        if (0 == win32.SetWindowPos(
            hwnd,
            null,
            @max(work.left, @min(x, work.right - frame.cx)),
            @max(work.top, @min(y, work.bottom - frame.cy)),
            frame.cx,
            frame.cy,
            .{ .NOZORDER = 1, .NOACTIVATE = 1 },
        )) return p.lastError("SetWindowPos");
    }

    fn buttonAt(d: *const Dialog, lparam: win32.LPARAM) ?usize {
        const x = win32.xFromLparam(lparam);
        const y = win32.yFromLparam(lparam);
        for (0..d.spec.buttons.len) |i| {
            const r = d.layout.button(d.spec.buttons.len, i);
            if (x >= r.left and x < r.right and y >= r.top and y < r.bottom) return i;
        }
        return null;
    }

    fn setHover(d: *Dialog, hwnd: win32.HWND, hover: ?usize, p: *Problem) error{Failed}!void {
        if (d.hovered_button == hover) return;
        d.hovered_button = hover;
        try invalidate(hwnd, p);
    }

    fn invalidate(hwnd: win32.HWND, p: *Problem) error{Failed}!void {
        if (0 == win32.InvalidateRect(hwnd, null, 0)) return p.lastError("InvalidateRect");
    }

    fn click(d: *Dialog, hwnd: win32.HWND, i: usize, p: *Problem) error{Failed}!void {
        const text = d.spec.buttons[i].text_to_copy orelse {
            return d.end(hwnd, .{ .button = i });
        };
        var problem: Problem = undefined;
        d.copied = if (copyText(hwnd, text, &problem)) |_| .yes else |err| switch (err) {
            error.Failed => .{ .failed = problem },
        };
        try invalidate(hwnd, p);
    }

    fn paint(d: *const Dialog, hwnd: win32.HWND, p: *Problem) error{Failed}!void {
        var ps: win32.PAINTSTRUCT = undefined;
        const hdc = win32.BeginPaint(hwnd, &ps) orelse return p.lastError("BeginPaint");
        defer win32.endPaint(hwnd, &ps);
        const l = &d.layout;
        try fill(hdc, .{ .left = 0, .top = 0, .right = l.client.cx, .bottom = l.client.cy }, color.window, p);
        if (0 == win32.SetBkMode(hdc, .TRANSPARENT)) return p.lastError("SetBkMode");

        const icon = win32.LoadImageW(win32.GetModuleHandleW(null), @ptrFromInt(1), .ICON, l.icon, l.icon, win32.LR_SHARED) orelse
            return p.lastError("LoadImage(icon)");
        if (0 == win32.DrawIconEx(hdc, l.margin, l.margin, @ptrCast(icon), l.icon, l.icon, 0, null, win32.DI_NORMAL)) return p.lastError("DrawIconEx");

        const old_font = win32.SelectObject(hdc, d.fonts.title.?) orelse return p.noCode("SelectObject");
        defer _ = win32.SelectObject(hdc, old_font) orelse win32.panicWin32("SelectObject", win32.GetLastError());
        var title = l.title;
        try drawText(hdc, d.spec.title, &title, color.text, .{ .SINGLELINE = 1, .VCENTER = 1, .END_ELLIPSIS = 1 }, p);

        _ = win32.SelectObject(hdc, d.fonts.body.?) orelse return p.noCode("SelectObject");
        var message = l.message;
        try drawText(hdc, d.spec.message, &message, color.text, .{ .WORDBREAK = 1, .EDITCONTROL = 1, .END_ELLIPSIS = 1 }, p);
        var muted_message = l.muted_message;
        try drawText(hdc, d.spec.muted_message, &muted_message, color.dim, wrap, p);
        for (d.spec.buttons, 0..) |button, i| {
            const hot = d.hovered_button == i;
            const back = switch (button.style) {
                .primary => if (hot) color.accent_hot else color.accent,
                .normal => if (hot) color.button_hot else color.button,
                .danger => if (hot) color.danger_hot else color.danger,
            };
            var r = l.button(d.spec.buttons.len, i);
            try fill(hdc, r, back, p);
            var failed_buf: [32]u8 = undefined;
            var failed_wide: [failed_buf.len]u16 = undefined;
            const label = if (button.text_to_copy == null) button.label else switch (d.copied) {
                .no => button.label,
                .yes => win32.L("Copied"),
                .failed => |problem| blk: {
                    const failed = std.fmt.bufPrint(&failed_buf, "Failed, {f}", .{problem.code.?}) catch unreachable;
                    break :blk failed_wide[0 .. std.unicode.utf8ToUtf16Le(&failed_wide, failed) catch unreachable];
                },
            };
            try drawText(hdc, label, &r, color.text, .{ .SINGLELINE = 1, .VCENTER = 1, .CENTER = 1 }, p);
        }
    }
};

fn workArea(hwnd: win32.HWND, p: *Problem) error{Failed}!win32.RECT {
    var info: win32.MONITORINFO = undefined;
    info.cbSize = @sizeOf(win32.MONITORINFO);
    if (0 == win32.GetMonitorInfoW(win32.MonitorFromWindow(hwnd, win32.MONITOR_DEFAULTTONEAREST), &info)) return p.lastError("GetMonitorInfo");
    return info.rcWork;
}

const Fonts = struct {
    title: ?win32.HFONT = null,
    body: ?win32.HFONT = null,

    fn deinit(f: *Fonts) void {
        if (f.title) |h| win32.deleteObject(h);
        if (f.body) |h| win32.deleteObject(h);
        f.* = .{};
    }

    fn font(dpi: u32, px: i32, weight: win32.FONT_WEIGHT, p: *Problem) error{Failed}!win32.HFONT {
        return win32.CreateFontW(
            -scale(px, dpi),
            0,
            0,
            0,
            @intCast(@backingInt(weight)),
            0,
            0,
            0,
            @backingInt(win32.DEFAULT_CHARSET),
            @backingInt(win32.OUT_DEFAULT_PRECIS),
            @as(u8, @bitCast(win32.CLIP_DEFAULT_PRECIS)),
            @backingInt(win32.CLEARTYPE_QUALITY),
            @backingInt(win32.FF_DONTCARE),
            win32.L("Segoe UI"),
        ) orelse p.noCode("CreateFont");
    }
};

const wrap: win32.DRAW_TEXT_FORMAT = .{ .WORDBREAK = 1, .EDITCONTROL = 1 };

const Layout = struct {
    client: win32.SIZE,
    margin: i32,
    icon: i32,
    title: win32.RECT,
    message: win32.RECT,
    muted_message: win32.RECT,
    buttons_top: i32,
    button_width: i32,
    button_height: i32,
    gap: i32,

    fn init(spec: Spec, dpi: u32, max_client_height: i32, hdc: win32.HDC, body: win32.HFONT, p: *Problem) error{Failed}!Layout {
        const width = scale(480, dpi);
        const margin = scale(20, dpi);
        const gap = scale(10, dpi);
        const icon = scale(32, dpi);
        var l: Layout = .{
            .client = undefined,
            .margin = margin,
            .icon = icon,
            .title = .{ .left = margin + icon + gap, .top = margin, .right = width - margin, .bottom = margin + icon },
            .message = undefined,
            .muted_message = undefined,
            .buttons_top = undefined,
            .button_width = scale(130, dpi),
            .button_height = scale(30, dpi),
            .gap = gap,
        };
        const old_font = win32.SelectObject(hdc, body) orelse return p.noCode("SelectObject");
        defer _ = win32.SelectObject(hdc, old_font) orelse win32.panicWin32("SelectObject", win32.GetLastError());
        var y = margin + icon + gap;
        for ([_][]const u16{ spec.message, spec.muted_message }, [_]*win32.RECT{ &l.message, &l.muted_message }) |text, r| {
            r.* = .{ .left = margin, .top = y, .right = width - margin, .bottom = y };
            if (text.len == 0) continue;
            try drawText(hdc, text, r, color.text, .{ .CALCRECT = 1, .WORDBREAK = 1, .EDITCONTROL = 1 }, p);
            y = r.bottom + scale(4, dpi);
        }
        const too_tall = y + gap * 2 + l.button_height + margin - max_client_height;
        if (too_tall > 0) {
            const cut = @min(too_tall, l.message.bottom - l.message.top);
            l.message.bottom -= cut;
            l.muted_message.top -= cut;
            l.muted_message.bottom -= cut;
            y -= cut;
        }
        l.buttons_top = y + gap * 2;
        l.client = .{ .cx = width, .cy = l.buttons_top + l.button_height + margin };
        return l;
    }

    fn button(l: *const Layout, count: usize, i: usize) win32.RECT {
        const n: i32 = @intCast(count);
        const k: i32 = @intCast(i);
        const x = l.client.cx - l.margin - (n - k) * l.button_width - (n - 1 - k) * l.gap;
        return .{ .left = x, .top = l.buttons_top, .right = x + l.button_width, .bottom = l.buttons_top + l.button_height };
    }
};

fn scale(px: i32, dpi: u32) i32 {
    return @divTrunc(px * @as(i32, @intCast(dpi)) + 48, 96);
}

fn fill(hdc: win32.HDC, r: win32.RECT, c: win32.COLORREF, p: *Problem) error{Failed}!void {
    const brush = win32.CreateSolidBrush(c) orelse return p.noCode("CreateSolidBrush");
    defer win32.deleteObject(brush);
    if (0 == win32.FillRect(hdc, &r, brush)) return p.lastError("FillRect");
}

/// As many as fit side by side.
const max_buttons = 3;

/// Replaces the end of a full buffer with "...", for text that didn't fit.
pub fn ellipsize(buf: []u8) []u8 {
    const dots = "...";
    var end = buf.len - dots.len;
    // Back to the start of the character it cuts through.
    while (buf[end] & 0xC0 == 0x80) end -= 1;
    @memcpy(buf[end..][0..dots.len], dots);
    return buf[0 .. end + dots.len];
}

test ellipsize {
    var buf: [8]u8 = undefined;
    for ([_][2][]const u8{
        .{ "123456789", "12345..." },
        .{ "1234\u{e9}789", "1234..." },
        .{ "123\u{65e5}789", "123..." },
        .{ "12\u{65e5}6789", "12\u{65e5}..." },
    }) |case| {
        try std.testing.expectError(error.NoSpaceLeft, std.fmt.bufPrint(&buf, "{s}", .{case[0]}));
        try std.testing.expectEqualStrings(case[1], ellipsize(&buf));
    }
}

fn drawText(hdc: win32.HDC, text: []const u16, r: *win32.RECT, c: win32.COLORREF, format: win32.DRAW_TEXT_FORMAT, p: *Problem) error{Failed}!void {
    if (text.len == 0) return;
    if (win32.COLORREF.invalid == win32.SetTextColor(hdc, c)) return p.lastError("SetTextColor");
    var f = format;
    f.NOPREFIX = 1;
    if (0 == win32.DrawTextW(hdc, @ptrCast(text.ptr), @intCast(text.len), r, f)) return p.noCode("DrawText");
}

fn copyText(hwnd: win32.HWND, text: []const u16, p: *Problem) error{Failed}!void {
    const mem = win32.GlobalAlloc(win32.GMEM_MOVEABLE, (text.len + 1) * 2);
    if (mem == 0) return p.lastError("GlobalAlloc");
    errdefer if (0 != win32.GlobalFree(mem)) win32.panicWin32("GlobalFree", win32.GetLastError());
    try setClipboard(hwnd, text, mem, p);
}

/// On success the clipboard owns `mem`.
fn setClipboard(hwnd: win32.HWND, text: []const u16, mem: isize, p: *Problem) error{Failed}!void {
    {
        const wide: [*]u16 = @ptrCast(@alignCast(win32.GlobalLock(mem) orelse return p.lastError("GlobalLock")));
        @memcpy(wide[0..text.len], text);
        wide[text.len] = 0;
        // Zero also when it's now unlocked, which isn't an error.
        if (0 == win32.GlobalUnlock(mem)) switch (win32.GetLastError()) {
            .NO_ERROR => {},
            else => return p.lastError("GlobalUnlock"),
        };
    }
    if (0 == win32.OpenClipboard(hwnd)) return p.lastError("OpenClipboard");
    defer if (0 == win32.CloseClipboard()) win32.panicWin32("CloseClipboard", win32.GetLastError());
    if (0 == win32.EmptyClipboard()) return p.lastError("EmptyClipboard");
    if (null == win32.SetClipboardData(@backingInt(win32.CF_UNICODETEXT), @ptrFromInt(@as(usize, @bitCast(mem))))) return p.lastError("SetClipboardData");
}

fn dialogFromHwnd(hwnd: win32.HWND) *Dialog {
    const addr = win32.getWindowLongPtrW(hwnd, 0);
    std.debug.assert(addr != 0);
    return @ptrFromInt(addr);
}

fn wndProc(hwnd: win32.HWND, msg: u32, wparam: win32.WPARAM, lparam: win32.LPARAM) callconv(.winapi) win32.LRESULT {
    var problem: Problem = undefined;
    return onMessage(hwnd, msg, wparam, lparam, &problem) catch |err| switch (err) {
        error.Failed => {
            dialogFromHwnd(hwnd).end(hwnd, .{ .failed = problem });
            return 0;
        },
    };
}

fn onMessage(hwnd: win32.HWND, msg: u32, wparam: win32.WPARAM, lparam: win32.LPARAM, p: *Problem) error{Failed}!win32.LRESULT {
    switch (msg) {
        win32.WM_CREATE => {
            const create: *const win32.CREATESTRUCTW = @ptrFromInt(@as(usize, @bitCast(lparam)));
            const previous = win32.setWindowLongPtrW(hwnd, 0, @intFromPtr(create.lpCreateParams));
            std.debug.assert(previous == 0);
            std.debug.assert(@intFromPtr(create.lpCreateParams) == @intFromPtr(dialogFromHwnd(hwnd)));
            return 0;
        },
        win32.WM_CLOSE => {
            dialogFromHwnd(hwnd).end(hwnd, .dismissed);
            return 0;
        },
        win32.WM_PAINT => {
            try dialogFromHwnd(hwnd).paint(hwnd, p);
            return 0;
        },
        // Already erased, as far as Windows knows: WM_PAINT fills the whole window.
        win32.WM_ERASEBKGND => return 1,
        win32.WM_MOUSEMOVE => {
            const d = dialogFromHwnd(hwnd);
            if (!d.tracking_mouse) {
                var track: win32.TRACKMOUSEEVENT = .{ .cbSize = @sizeOf(win32.TRACKMOUSEEVENT), .dwFlags = .{ .LEAVE = 1 }, .hwndTrack = hwnd, .dwHoverTime = 0 };
                if (0 == win32.TrackMouseEvent(&track)) return p.lastError("TrackMouseEvent");
                d.tracking_mouse = true;
            }
            try d.setHover(hwnd, d.buttonAt(lparam), p);
            return 0;
        },
        win32.WM_MOUSELEAVE => {
            const d = dialogFromHwnd(hwnd);
            d.tracking_mouse = false;
            d.pressed_button = null;
            try d.setHover(hwnd, null, p);
            return 0;
        },
        win32.WM_LBUTTONDOWN => {
            const d = dialogFromHwnd(hwnd);
            d.pressed_button = d.buttonAt(lparam);
            return 0;
        },
        win32.WM_LBUTTONUP => {
            const d = dialogFromHwnd(hwnd);
            if (d.buttonAt(lparam)) |i| if (d.pressed_button == i) {
                try d.click(hwnd, i, p);
            };
            d.pressed_button = null;
            return 0;
        },
        win32.WM_KEYDOWN => {
            const d = dialogFromHwnd(hwnd);
            // Held since before the dialog opened, it isn't an answer to it.
            const was_down = @as(usize, @bitCast(lparam)) & 1 << 30 != 0;
            if (was_down) return 0;
            // Not converted to VIRTUAL_KEY, it doesn't name every code.
            switch (wparam) {
                @backingInt(win32.VK_ESCAPE) => d.end(hwnd, .dismissed),
                @backingInt(win32.VK_RETURN) => for (d.spec.buttons, 0..) |button, i| if (button.style == .primary) {
                    try d.click(hwnd, i, p);
                    break;
                },
                else => {},
            }
            return 0;
        },
        win32.WM_TIMER => {
            const d = dialogFromHwnd(hwnd);
            if (d.spec.close_when.?()) d.end(hwnd, .close_when);
            return 0;
        },
        win32.WM_GETDPISCALEDSIZE => {
            const d = dialogFromHwnd(hwnd);
            try d.setDpi(hwnd, @intCast(wparam), p);
            const size: *win32.SIZE = @ptrFromInt(@as(usize, @bitCast(lparam)));
            size.* = try Dialog.frameSize(d.layout.client, d.dpi, p);
            // Use this size, instead of scaling the old one.
            return 1;
        },
        win32.WM_DPICHANGED => {
            try dialogFromHwnd(hwnd).setDpi(hwnd, win32.hiword(wparam), p);
            const r: *const win32.RECT = @ptrFromInt(@as(usize, @bitCast(lparam)));
            if (0 == win32.SetWindowPos(
                hwnd,
                null,
                r.left,
                r.top,
                r.right - r.left,
                r.bottom - r.top,
                .{ .NOZORDER = 1, .NOACTIVATE = 1 },
            )) return p.lastError("SetWindowPos");
            try Dialog.invalidate(hwnd, p);
            return 0;
        },
        else => return win32.DefWindowProcW(hwnd, msg, wparam, lparam),
    }
}

const std = @import("std");
const win32 = @import("win32").everything;
