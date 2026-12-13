#include "../../lib/Core.hlsl"
#include "../../lib/FFD.hlsl"
#include "../../lib/GBuffer.hlsl"

GBufferOut frag(Varyings i) {
    GBufferOut o;
    o.albedo = float4(1, 0, 0, 1);
    o.normal = float4(0, 1, 0, 0);
    o.material = float4(1, 0, 1, 0);
    o.emissive = float4(1, 0, 0, 1);
    o.velocity = float2(0, 0);
    return o;
}