// A captured screen (BGRA) to NV12, what the encoders take: BT.709, limited range. One thread
// a 2x2 block: its four lumas, and its chroma from their average (a 2x2 box filter). The
// output is the source rounded up to even sizes; texels past the source's edge repeat it.
// Compiled by build.zig with fxc (cs_5_0).

Texture2D<float4> src : register(t0);
RWTexture2D<unorm float> luma : register(u0);
RWTexture2D<unorm float2> chroma : register(u1);

static const float kr = 0.2126;
static const float kb = 0.0722;
static const float3 luma_weights = float3(kr, 1.0 - kr - kb, kb);

float lumaOf(float3 rgb) {
    return dot(rgb, luma_weights);
}

[numthreads(16, 16, 1)]
void main(uint3 id : SV_DispatchThreadID) {
    uint out_w, out_h;
    luma.GetDimensions(out_w, out_h);
    if (id.x * 2 >= out_w || id.y * 2 >= out_h) return;
    uint src_w, src_h;
    src.GetDimensions(src_w, src_h);
    const uint2 last = uint2(src_w - 1, src_h - 1);

    const uint2 p = id.xy * 2;
    const float3 c00 = src.Load(int3(min(p, last), 0)).rgb;
    const float3 c10 = src.Load(int3(min(p + uint2(1, 0), last), 0)).rgb;
    const float3 c01 = src.Load(int3(min(p + uint2(0, 1), last), 0)).rgb;
    const float3 c11 = src.Load(int3(min(p + uint2(1, 1), last), 0)).rgb;

    // Limited range: luma 16..235, chroma 16..240 around 128, of 255.
    luma[p] = (16.0 + 219.0 * lumaOf(c00)) / 255.0;
    luma[p + uint2(1, 0)] = (16.0 + 219.0 * lumaOf(c10)) / 255.0;
    luma[p + uint2(0, 1)] = (16.0 + 219.0 * lumaOf(c01)) / 255.0;
    luma[p + uint2(1, 1)] = (16.0 + 219.0 * lumaOf(c11)) / 255.0;

    const float3 avg = (c00 + c10 + c01 + c11) * 0.25;
    const float y = lumaOf(avg);
    const float cb = (avg.b - y) / (2.0 * (1.0 - kb));
    const float cr = (avg.r - y) / (2.0 * (1.0 - kr));
    chroma[id.xy] = (128.0 + 224.0 * float2(cb, cr)) / 255.0;
}
