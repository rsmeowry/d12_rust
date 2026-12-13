#include "../lib/Core.hlsl"

SamplerState AnisoWrap : register(s3);
SamplerComparisonState ShadowCmp : register(s4);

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

    float4x4 topdownVp;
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

#define PCF_RADIUS 1

float PCF(Texture2D map, float2 uv, float z) {
    float w;
    float h;

    map.GetDimensions(w, h);
    float2 t = 1.0 / float2(w, h);

    float sum = 0;
    [unroll]
    for (int y = -PCF_RADIUS; y <= PCF_RADIUS; y++)
        [unroll]
        for (int x = -PCF_RADIUS; x <= PCF_RADIUS; x++)
            sum += map.SampleCmpLevelZero(ShadowCmp, uv + float2(x, y) * t, z);
    const float n = 2 * PCF_RADIUS + 1;
    return sum / (n * n);
}

struct SnowResult {
    float4 color : SV_Target0;
    float4 normal : SV_Target1;
    float4 materials : SV_Target2;
};

float3 ProjTop(float3 P) {
    float4 c = mul(topdownVp, float4(P, 1));
    c.xyz /= c.w;
    return float3(c.x * 0.5 + 0.5, -c.y * 0.5 + 0.5, c.z); // uv + depth
}

#define NORMAL_OFFSET 0.01
#define MAX_SLOPE 0.3
#define CONST_BIAS 0.001
float SkyVisibility(Texture2D map, float3 P, float3 N) {
    float3 q = ProjTop(P + N * NORMAL_OFFSET);
    if (any(q.xy < 0) || any(q.xy > 1)) return 0;
    if (q.z > 1) return 1;
    if (q.z < 0) return 0;

    float3 T = normalize(abs(N.y) < 0.99 ? cross(N, float3(0,1,0)) : cross(N, float3(1,0,0)));
    float3 B = cross(N, T);
    float3 p0 = ProjTop(P);
    float3 a = ProjTop(P + T) - p0;
    float3 b = ProjTop(P + B) - p0;
    float det = a.x * b.y - a.y * b.x;
    float2 dz = 0;
    if (abs(det) > 1e-8)
        dz = float2(a.z * b.y - a.y * b.z, a.x * b.z - a.z * b.x) / det;
    dz *= saturate((N.y - 0.3) / 0.3);
    dz = clamp(dz, -MAX_SLOPE, MAX_SLOPE);

    float w, h; map.GetDimensions(w, h);
    float2 texel = 1.0 / float2(w, h);
    float sum = 0;
    [unroll] for (int y = -1; y <= 1; y++)
    [unroll] for (int x = -1; x <= 1; x++) {
        float2 o = float2(x, y) * texel;
        float k = (2 - abs(x)) * (2 - abs(y));
        sum += k * map.SampleCmpLevelZero(ShadowCmp, q.xy + o, q.z + CONST_BIAS + dot(o, dz));
    }
    return sum / 16;
}

float3 DecodeDiamond(float2 rg) {
    float a = rg.x + rg.y - 1.003922;
    float b = rg.x - rg.y;
    return normalize(float3(a, -b, 1 - abs(a) - abs(b)));
}

#define COV_SOFT 0.02
#define THIN_LO 0.6
#define THIN_HI 2.
#define NORMAL_STRENGTH 1.5
#define SNOW_DEPTH 4.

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
    float3 p = ProjTop(s.pos.xyz);
    float2 planarTexCoord = s.pos.xz / 6.;
    float skyVis = SkyVisibility(g_Tex2D[topDepth], s.pos.xyz, s.normal);
    float slopeMask = smoothstep(0.1, 1., s.normal.y);
    float sNoise = g_Tex2D[snowNoise].SampleLevel(AnisoWrap, planarTexCoord, 0).x;
    float det = g_Tex2D[snowDetail].Sample(AnisoWrap, planarTexCoord, 0).x;

    float thickness = SNOW_DEPTH * slopeMask * sNoise * skyVis;

    // thin / soft blending
    float3 thinAlbedo = g_Tex2D[thinSnowAlbedo].Sample(AnisoWrap, planarTexCoord).xyz;
    float3 regAlbedo = g_Tex2D[regularSnowAlbedo].Sample(AnisoWrap, planarTexCoord).xyz;
    float3 regNTex = g_Tex2D[regularSnowNormals].Sample(AnisoWrap, planarTexCoord).xyz;
    float3 thinNTex = g_Tex2D[thinSnowNormals].Sample(AnisoWrap, planarTexCoord).xyz;

    float coverage = smoothstep(0.0, COV_SOFT + det, thickness);
    float thickMix = smoothstep(THIN_LO, THIN_HI, thickness);

    float3 snowAlbedo = lerp(thinAlbedo, regAlbedo, thickMix);
    float3 dn = lerp(DecodeDiamond(thinNTex.rg), DecodeDiamond(regNTex.rg), thickMix);
    float snowRough = lerp(thinNTex.b, regNTex.b, thickMix);

    float detailMask = smoothstep(0.866, 0.906, s.normal.y);
    float3 snowN = normalize(s.normal + float3(dn.x, 0, dn.y) * NORMAL_STRENGTH * detailMask);

    res.color = float4(lerp(s.albedo, snowAlbedo, coverage), 1.);
    res.normal = float4(normalize(lerp(s.normal, snowN, coverage)) * 0.5 + 0.5, originalNormal.w);
    res.materials = float4(lerp(originalMaterials.x, snowRough, coverage), lerp(originalMaterials.y, 0, coverage), originalMaterials.z, originalMaterials.w);

    return res;
}