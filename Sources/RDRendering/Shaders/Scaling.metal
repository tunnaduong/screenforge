// Scaling.metal — resampling helpers for the remote desktop renderer.
//
// Compiled at runtime together with RemoteDesktop.metal (this file is prepended), which keeps
// `swift build` and Xcode builds identical. See RenderPipeline.swift.

#include <metal_stdlib>
using namespace metal;

/// Catmull-Rom bicubic filter evaluated with 9 bilinear taps.
/// Used when the remote image is magnified so text stays crisp instead of turning blurry.
static inline float4 rd_sample_catmull_rom(texture2d<float> tex, sampler s, float2 uv) {
    float2 texSize = float2(tex.get_width(), tex.get_height());
    float2 samplePos = uv * texSize;
    float2 texPos1 = floor(samplePos - 0.5) + 0.5;
    float2 f = samplePos - texPos1;

    float2 w0 = f * (-0.5 + f * (1.0 - 0.5 * f));
    float2 w1 = 1.0 + f * f * (-2.5 + 1.5 * f);
    float2 w2 = f * (0.5 + f * (2.0 - 1.5 * f));
    float2 w3 = f * f * (-0.5 + 0.5 * f);

    float2 w12 = w1 + w2;
    float2 offset12 = w2 / w12;

    float2 texPos0 = (texPos1 - 1.0) / texSize;
    float2 texPos3 = (texPos1 + 2.0) / texSize;
    float2 texPos12 = (texPos1 + offset12) / texSize;

    float4 result = 0.0;
    result += tex.sample(s, float2(texPos0.x,  texPos0.y))  * w0.x  * w0.y;
    result += tex.sample(s, float2(texPos12.x, texPos0.y))  * w12.x * w0.y;
    result += tex.sample(s, float2(texPos3.x,  texPos0.y))  * w3.x  * w0.y;
    result += tex.sample(s, float2(texPos0.x,  texPos12.y)) * w0.x  * w12.y;
    result += tex.sample(s, float2(texPos12.x, texPos12.y)) * w12.x * w12.y;
    result += tex.sample(s, float2(texPos3.x,  texPos12.y)) * w3.x  * w12.y;
    result += tex.sample(s, float2(texPos0.x,  texPos3.y))  * w0.x  * w3.y;
    result += tex.sample(s, float2(texPos12.x, texPos3.y))  * w12.x * w3.y;
    result += tex.sample(s, float2(texPos3.x,  texPos3.y))  * w3.x  * w3.y;
    return result;
}
