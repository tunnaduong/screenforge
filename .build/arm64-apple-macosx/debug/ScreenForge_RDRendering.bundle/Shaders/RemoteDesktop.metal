// RemoteDesktop.metal — draws one decoded remote frame as a textured quad.
//
// Inputs come straight from VideoToolbox as IOSurface-backed CVPixelBuffers wrapped by
// CVMetalTextureCache (no CPU copies). Y'CbCr → RGB conversion happens here on the GPU.

#include <metal_stdlib>
using namespace metal;

/// Selects the bicubic path when the frame is magnified (set per pipeline variant).
constant bool rdBicubic [[function_constant(0)]];

struct RDVertexOut {
    float4 position [[position]];
    float2 uv;
};

/// Destination rectangle in normalized device coordinates: (left, bottom, right, top).
struct RDQuad {
    float4 rect;
};

vertex RDVertexOut rd_vertex(uint vid [[vertex_id]], constant RDQuad &quad [[buffer(0)]]) {
    const float2 positions[4] = {
        float2(quad.rect.x, quad.rect.y),
        float2(quad.rect.z, quad.rect.y),
        float2(quad.rect.x, quad.rect.w),
        float2(quad.rect.z, quad.rect.w),
    };
    const float2 uvs[4] = { float2(0, 1), float2(1, 1), float2(0, 0), float2(1, 0) };
    RDVertexOut out;
    out.position = float4(positions[vid], 0.0, 1.0);
    out.uv = uvs[vid];
    return out;
}

static inline float4 rd_sample(texture2d<float> tex, sampler s, float2 uv) {
    if (rdBicubic) {
        return rd_sample_catmull_rom(tex, s, uv);
    }
    return tex.sample(s, uv);
}

/// 4:2:0 bi-planar, BT.709 full range.
fragment float4 rd_fragment_ycbcr(RDVertexOut in [[stage_in]],
                                  texture2d<float> lumaTex [[texture(0)]],
                                  texture2d<float> chromaTex [[texture(1)]],
                                  sampler s [[sampler(0)]]) {
    float y = rd_sample(lumaTex, s, in.uv).r;
    // Chroma is half resolution; bilinear is visually sufficient.
    float2 c = chromaTex.sample(s, in.uv).rg - float2(0.5);
    float3 rgb = float3(y + 1.5748 * c.y,
                        y - 0.187324 * c.x - 0.468124 * c.y,
                        y + 1.8556 * c.x);
    return float4(saturate(rgb), 1.0);
}

/// Packed BGRA (raw debug codec). The texture is bgra8Unorm so sampling yields RGBA.
fragment float4 rd_fragment_bgra(RDVertexOut in [[stage_in]],
                                 texture2d<float> tex [[texture(0)]],
                                 sampler s [[sampler(0)]]) {
    return float4(rd_sample(tex, s, in.uv).rgb, 1.0);
}

/// Pointer overlay: premultiplied BGRA sprite blended over the frame.
fragment float4 rd_fragment_cursor(RDVertexOut in [[stage_in]],
                                   texture2d<float> tex [[texture(0)]],
                                   sampler s [[sampler(0)]]) {
    return tex.sample(s, in.uv);
}
