#include <metal_stdlib>
using namespace metal;

struct ProxyLanczosParams {
    uint srcW;
    uint srcH;
    uint dstW;
    uint dstH;
};

static inline float3 proxySrgbToLinear(float3 c) {
    c = clamp(c, 0.0f, 1.0f);
    return select(fast::powr((c + 0.055f) / 1.055f, 2.4f), c / 12.92f, c <= 0.04045f);
}

static inline float3 proxyLinearToSrgb(float3 l) {
    l = clamp(l, 0.0f, 1.0f);
    return select(1.055f * fast::powr(l, 1.0f / 2.4f) - 0.055f, l * 12.92f, l <= 0.0031308f);
}

static inline float proxyLanczos3(float x) {
    float ax = fabs(x);
    if (ax < 1e-6f) return 1.0f;
    if (ax >= 3.0f) return 0.0f;
    float pix = 3.14159265359f * ax;
    return (fast::sin(pix) / pix) * (fast::sin(pix / 3.0f) / (pix / 3.0f));
}

kernel void proxyLanczos3H(texture2d<float, access::read> src [[texture(0)]],
                           texture2d<half, access::write> dst [[texture(1)]],
                           constant ProxyLanczosParams &p [[buffer(0)]],
                           uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= p.dstW || gid.y >= p.srcH) return;
    float scale = max(1.0f, float(p.srcW) / float(p.dstW));
    float support = 3.0f * scale;
    float center = (float(gid.x) + 0.5f) * (float(p.srcW) / float(p.dstW)) - 0.5f;
    int startX = max(0, int(floor(center - support)));
    int endX = min(int(p.srcW) - 1, int(ceil(center + support)));
    float3 sum = float3(0.0f);
    float wsum = 0.0f;
    for (int ix = startX; ix <= endX; ix++) {
        float w = proxyLanczos3((float(ix) - center) / scale);
        sum += proxySrgbToLinear(src.read(uint2(uint(ix), gid.y)).rgb) * w;
        wsum += w;
    }
    dst.write(half4(half3(wsum > 1e-6f ? sum / wsum : float3(0.0f)), 1.0h), gid);
}

struct ProxyFullscreenOut {
    float4 pos [[position]];
};

vertex ProxyFullscreenOut proxyFullscreenVert(uint vid [[vertex_id]]) {
    float2 pos[3] = { float2(-1.0f, -1.0f), float2(3.0f, -1.0f), float2(-1.0f, 3.0f) };
    ProxyFullscreenOut out;
    out.pos = float4(pos[vid], 0.0f, 1.0f);
    return out;
}

fragment float4 proxyLanczos3VFrag(ProxyFullscreenOut in [[stage_in]],
                                   texture2d<half, access::read> midTex [[texture(0)]],
                                   constant ProxyLanczosParams &p [[buffer(0)]]) {
    uint x = min(uint(in.pos.x), p.dstW - 1);
    uint y = min(uint(in.pos.y), p.dstH - 1);
    float scale = max(1.0f, float(p.srcH) / float(p.dstH));
    float support = 3.0f * scale;
    float center = (float(y) + 0.5f) * (float(p.srcH) / float(p.dstH)) - 0.5f;
    int startY = max(0, int(floor(center - support)));
    int endY = min(int(p.srcH) - 1, int(ceil(center + support)));
    float3 sum = float3(0.0f);
    float wsum = 0.0f;
    for (int iy = startY; iy <= endY; iy++) {
        float w = proxyLanczos3((float(iy) - center) / scale);
        sum += float3(midTex.read(uint2(x, uint(iy))).rgb) * w;
        wsum += w;
    }
    return float4(proxyLinearToSrgb(wsum > 1e-6f ? sum / wsum : float3(0.0f)), 1.0f);
}
