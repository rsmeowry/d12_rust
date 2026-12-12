#include "../lib/Core.hlsl"

SamplerState PointClamp : register(s2);

cbuffer SnowPass : register(b2) {
    uint sourceColor;
    uint worldNormals;
    uint worldMaterials;
    uint topDepth;
    uint worldDepth;

    uint snowDetail;
    uint snowNoise;
    uint snowNoiseNormals;
    uint regularSnowAlbedo;
    uint regularSnowNormals;
    uint thinSnowAlbedo;
    uint thinSnowNormals;

    uint snowGlitter;
    uint snowGlitterNormals;

    uint2 _spad3;
}

float4 vert(uint id : SV_VertexID) : SV_Position {
    float2 uv = float2((id << 1) & 2, id & 2);
    return float4(uv * float2(2, -2) + float2(-1, 1), 0, 1);
}

struct Surface {
    float3 pos;
    float3 normal;
    float3 albedo;
    float roughness;
    float metallic;
    float ao;
};

bool LoadSurface(float2 pixel, out Surface s) {
    s = (Surface) 0;
    int3 px = int3(pixel, 0);
    float depth = g_Tex2D[worldDepth].Load(px).r;
    if (depth == 0.0)
        return false;
    s.albedo = g_Tex2D[sourceColor].Load(px).rgb;
    s.normal = normalize(g_Tex2D[worldNormals].Load(px).xyz * 2 - 1);
    float4 m = g_Tex2D[worldMaterials].Load(px);
    s.roughness = m.r;
    s.metallic = m.g;
    s.ao = m.b;
    s.pos = WorldPosFromDepth(pixel / resolution, depth);
    return true;
}

struct SnowResult {
    float4 color : SV_Target0;
    float4 normal : SV_Target1;
    float4 materials : SV_Target2;
};

SnowResult frag(float4 pos : SV_Position) {
    SnowResult res;

    float4 originalColor = g_Tex2D[sourceColor].Load(int3(pos.xy, 0));
    float4 originalNormal = g_Tex2D[worldNormals].Load(int3(pos.xy, 0));
    float4 originalMaterials = g_Tex2D[worldMaterials].Load(int3(pos.xy, 0));
    res.color = originalColor;
    res.normal = originalNormal;
    res.materials = originalMaterials;

    Surface s;
    if (!LoadSurface(pos.xy, s)) {
        return res;
    }

    float td = g_Tex2D[topDepth].SampleLevel(PointClamp, float2(s.pos.xz / 100), 0).x;

//    if(topDepth > (s.pos.y + 0.001))
//        return res;

    res.color = td == 0 ? float4(1, 0, 0, 1) : float4(1, 1, 0, 1);

    return res;
}