//! Screen capture, through Windows.Graphics.Capture.

const Size = struct { width: u32, height: u32 };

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

const std = @import("std");
const win32 = @import("win32").everything;
const winrt = @import("winrt");
const video = @import("video.zig");
const Problem = video.Problem;
const check = video.check;
