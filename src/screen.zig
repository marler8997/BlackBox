//! Screen capture, through Windows.Graphics.Capture.

test "Windows says whether it can capture screens" {
    const capture = winrt.Windows.Graphics.Capture;
    {
        const hr = win32.RoInitialize(.MULTITHREADED);
        if (hr.failed) win32.panicHresult("RoInitialize", hr);
    }
    defer win32.RoUninitialize();

    const class_name = win32.L(capture.GraphicsCaptureSession.winrt_name);
    var header: win32.HSTRING_HEADER = undefined;
    var class: ?win32.HSTRING = null;
    {
        const hr = win32.WindowsCreateStringReference(class_name, class_name.len, &header, &class);
        if (hr.failed) win32.panicHresult("WindowsCreateStringReference", hr);
    }
    var statics: *capture.IGraphicsCaptureSessionStatics = undefined;
    {
        const hr = win32.RoGetActivationFactory(class, capture.IGraphicsCaptureSessionStatics.IID, @ptrCast(&statics));
        if (hr.failed) win32.panicHresult("RoGetActivationFactory", hr);
    }
    defer _ = statics.IUnknown.Release();
    var supported: bool = undefined;
    const hr = statics.IsSupported(&supported);
    if (hr.failed) win32.panicHresult("IGraphicsCaptureSessionStatics.IsSupported", hr);
}

const win32 = @import("win32").everything;
const winrt = @import("winrt");
