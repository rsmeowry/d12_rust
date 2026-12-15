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
    [unroll] for (int y = -PCF_RADIUS; y <= PCF_RADIUS; y++)
    [unroll] for (int x = -PCF_RADIUS; x <= PCF_RADIUS; x++) {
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

float3 PosAt(int2 px) {
    float d = g_Tex2D[worldDepth].Load(int3(px, 0)).r;
    return WorldPosFromDepth((float2(px) + 0.5) / resolution, d);
}
void PosDerivs(int2 px, float3 P, out float3 dPdx, out float3 dPdy) {
    float3 l = P - PosAt(px + int2(-1, 0));
    float3 r = PosAt(px + int2(1, 0)) - P;
    float3 u = P - PosAt(px + int2(0, -1));
    float3 d = PosAt(px + int2(0, 1)) - P;
    dPdx = dot(l, l) < dot(r, r) ? l : r;
    dPdy = dot(u, u) < dot(d, d) ? u : d;
}

#define COV_SOFT 0.04
#define THIN_LO 0.1
#define THIN_HI 2
#define NORMAL_STRENGTH 1
#define SNOW_DEPTH 3
#define LEVELING 0.4
#define DRIFT_STRENGTH 0.07
#define PARALLAX_MIP 3
#define PARALLAX_HEIGHT 0.2

float H(float2 uv, float slopeMask) {
    return SNOW_DEPTH * slopeMask * g_Tex2D[snowNoise].SampleLevel(AnisoWrap, uv, 0).x;
}

float SnowH(float2 xz, float depthAtP) {
    return depthAtP * g_Tex2D[snowNoise].SampleLevel(AnisoWrap, xz / 6., PARALLAX_MIP).x;
}

float2 SnowParallax(float3 P, float3 V, float depthAtP) {
    float3 Vp = float3(V.x, max(V.y, 0.15), V.z);
    float hMax = depthAtP; // noise <= 1
    float tMax = hMax / Vp.y;
    const int N = 12;
    float dt = tMax / N;

    float prevT = tMax;
    float prevD = hMax - SnowH(P.xz + Vp.xz * tMax, depthAtP); // >= 0
    float tHit = 0; // ray reached the ground
    [loop] for (int i = 1; i <= N; ++i) {
        float t = tMax - dt * i;
        float d = t * Vp.y - SnowH(P.xz + Vp.xz * t, depthAtP);
        if (d <= 0) {
            tHit = prevT + (t - prevT) * prevD / (prevD - d);
            break;
        }
        prevT = t; prevD = d;
    }
    return P.xz + Vp.xz * tHit;
}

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

    float slopeMask = smoothstep(0.1, 1., s.normal.y);
    if(slopeMask <= 0)
        return res;
    float skyVis = SkyVisibility(g_Tex2D[topDepth], s.pos.xyz, s.normal);
    if(skyVis <= 0)
        return res;

    float2 uvP = s.pos.xz / 6.;
    float noiseP = g_Tex2D[snowNoise].SampleLevel(AnisoWrap, uvP, 0).x;
    float thicknessP = SNOW_DEPTH * slopeMask * noiseP * skyVis ;
    if (thicknessP <= 0)
        return res;

    float3 V = normalize(cameraPos.xyz - s.pos);
    float depthAtP = PARALLAX_HEIGHT * thicknessP / (SNOW_DEPTH * noiseP + 1e-4);
    float2 Q = SnowParallax(s.pos, V, depthAtP);
    float fade = smoothstep(0.2, 0.5, V.y) * smoothstep(0.7, 0.9, s.normal.y); // for bad angles (too grazing or too steep)
    Q = lerp(s.pos.xz, Q, fade);

    float2 uvQ = Q / 6.;
    float noiseQ = g_Tex2D[snowNoise].SampleLevel(AnisoWrap, uvQ, 0).x;
    float thickness = SNOW_DEPTH * slopeMask * noiseQ * skyVis;

    float3 dPdx;
    float3 dPdy;
    PosDerivs(int2(pos.xy), s.pos, dPdx, dPdy);
    float3 Ng = normalize(cross(dPdx, dPdy));
    if(dot(Ng, s.normal) < 0)
        Ng = -Ng;

    float2 dUVdx = dPdx.xz / 6.;
    float2 dUVdy = dPdy.xz / 6.;

    float det = g_Tex2D[snowDetail].SampleGrad(AnisoWrap, uvQ, dUVdx, dUVdy).x;

    float coverage = smoothstep(0.0, COV_SOFT + 0.8 * det, thickness);
    float thickMix = smoothstep(THIN_LO, THIN_HI, thickness);

    float level = LEVELING * smoothstep(0.5, 0.9, Ng.y); // slopes
    float3 Nsmooth = normalize(lerp(Ng, float3(0, 1, 0), level));
    float bury = smoothstep(THIN_LO, THIN_HI, thickness);
    float e = 0.15;
    float eu = e / 6.;
    float2 gradH = float2(
        H(uvQ + float2(eu, 0), slopeMask) - H(uvQ - float2(eu, 0), slopeMask),
        H(uvQ + float2(0, eu), slopeMask) - H(uvQ - float2(0, eu), slopeMask)
    ) / (2 * e);
    float3 baseN = normalize(lerp(s.normal, Nsmooth, bury));
    baseN = normalize(baseN - float3(gradH.x, 0, gradH.y) * DRIFT_STRENGTH);

    // thin / soft blending
    float3 thinAlbedo = g_Tex2D[thinSnowAlbedo].SampleGrad(AnisoWrap, uvQ, dUVdx, dUVdy).xyz * 0.6;
    float3 regAlbedo = g_Tex2D[regularSnowAlbedo].SampleGrad(AnisoWrap, uvQ, dUVdx, dUVdy).xyz;
    float3 regNTex = g_Tex2D[regularSnowNormals].SampleGrad(AnisoWrap, uvQ, dUVdx, dUVdy).xyz;
    float3 thinNTex = g_Tex2D[thinSnowNormals].SampleGrad(AnisoWrap, uvQ, dUVdx, dUVdy).xyz;

    float3 snowAlbedo = lerp(thinAlbedo, regAlbedo, bury);
    float3 dn = lerp(DecodeDiamond(thinNTex.rg), DecodeDiamond(regNTex.rg), bury);
    float snowRough = lerp(thinNTex.b, regNTex.b, bury);

    float detailMask = smoothstep(0.866, 0.906, s.normal.y);
    float3 snowN = normalize(baseN + float3(dn.x, 0, dn.y) * NORMAL_STRENGTH * detailMask);

    res.color = float4(lerp(s.albedo, snowAlbedo, coverage), originalColor.w);
    res.normal = float4(normalize(lerp(s.normal, snowN, coverage)) * 0.5 + 0.5, originalNormal.w);
    res.materials = float4(lerp(originalMaterials.x, snowRough * 1.5, coverage), lerp(originalMaterials.y, 0., coverage), originalMaterials.z, originalMaterials.w);

    return res;
}