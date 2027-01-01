// A captured picture (BGRA) to NV12, what the encoders take: BT.709, limited range. One draw
// for each of its planes, luma then chroma. Compiled by build.zig with fxc.
//
// Not a compute shader: on Intel's integrated GPUs that took three times as long.

Texture2D<float4> src : register(t0);

cbuffer Constants : register(b0) {
    // The picture is the source's top left. What's left of the output is black.
    int2 picture_size;
};

static const float kr = 0.2126;
static const float kb = 0.0722;
static const float3 luma_weights = float3(kr, 1.0 - kr - kb, kb);

// A triangle that covers the whole output.
float4 triangleVertex(uint id : SV_VertexID) : SV_Position {
    return float4(id == 1 ? 3 : -1, id == 2 ? -3 : 1, 0, 1);
}

// The picture's edges repeat past it.
float3 colorAt(int2 p) {
    return src.Load(int3(clamp(p, 0, picture_size - 1), 0)).rgb;
}

// Limited range: luma 16..235, chroma 16..240 around 128, of 255.
float lumaPixel(float4 position : SV_Position) : SV_Target {
    const int2 p = position.xy;
    // By 2x2 block, as the chroma is.
    const float3 color = any((p & ~1) >= picture_size) ? 0 : colorAt(p);
    return (16.0 + 219.0 * dot(color, luma_weights)) / 255.0;
}

float2 chromaPixel(float4 position : SV_Position) : SV_Target {
    const int2 p = int2(position.xy) * 2;
    float3 color = 0;
    // H.264's default place for chroma samples, which players assume: at the block's left
    // column, between its two rows.
    if (all(p < picture_size)) {
        for (int y = 0; y < 2; y++)
            color += colorAt(p + int2(-1, y)) + 2.0 * colorAt(p + int2(0, y)) + colorAt(p + int2(1, y));
        color /= 8.0;
    }
    const float y = dot(color, luma_weights);
    const float2 cb_cr = float2((color.b - y) / (2.0 * (1.0 - kb)), (color.r - y) / (2.0 * (1.0 - kr)));
    return (128.0 + 224.0 * cb_cr) / 255.0;
}
