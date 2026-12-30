#include <metal_stdlib>
using namespace metal;

// Layouts mirror Renderer.swift.
struct Vtx   { float4 posU; float4 nrmS; };          // xyz + u, normal + s
struct Scene { float4 view; float4 shadow; };        // size, origin | dx/z, dy/z, wall distance, scale
struct Part  {
    float4 xform;   // anchor x, anchor y, zoom, z base
    float4 look;    // material, opacity, facet, extra shade
    float4 cut;     // low s, low perforation, high s, high perforation
    float4 text;    // s of text top, texture height, opacity, perforation of s = 0
    float4 roll;    // roll shadow strength, y where it ends, tube radius (paper: shadow fade, -1...0), roll radius
};

constant float W = 248.0, H = 168.0;
constant float TAU = 6.2831853;

struct Raster {
    float4 clip [[position]];
    float3 world;
    float3 n;
    float2 us;
};

// MARK: Noise

static float hash(float2 p) {
    p = fract(p * float2(0.1031, 0.1030));
    p += dot(p, p.yx + 33.33);
    return fract((p.x + p.y) * p.x);
}
static float vnoise(float2 p) {
    float2 i = floor(p), f = fract(p);
    f = f * f * (3 - 2 * f);
    return mix(mix(hash(i), hash(i + float2(1, 0)), f.x),
               mix(hash(i + float2(0, 1)), hash(i + float2(1, 1)), f.x), f.y);
}
static float fbm(float2 p) { return 0.55 * vnoise(p) + 0.3 * vnoise(p * 2.1 + 7.7) + 0.15 * vnoise(p * 4.3 + 3.1); }

// MARK: Paper

/// Where the ragged edge of a perforation runs. The same index gives the same edge, so the two
/// halves of a tear always match.
static float ragged(float x, float idx) {
    float seed = idx * 17.31;
    float slit = abs(fract(x / 6.2) - 0.5) * 2;              // 0 mid-slit, 1 mid-bridge
    float drift = (vnoise(float2(x * 0.045, seed)) - 0.5) * 3.0;
    float bridge = smoothstep(0.45, 1.0, slit) * (vnoise(float2(floor(x / 6.2) * 3.7, seed + 5)) - 0.35) * 3.4;
    float fibre = (vnoise(float2(x * 1.7, seed + 9)) - 0.5) * 1.1;
    return drift + bridge + fibre;
}

static float paperAlpha(float2 us, constant Part &p, float px) {
    float x = us.x * W, s = us.y;
    float soft = max(0.55, px);
    float a = 1;
    a *= smoothstep(-soft, soft * 0.6, s - (p.cut.x + ragged(x, p.cut.y)));
    a *= smoothstep(-soft, soft * 0.6, (p.cut.z + ragged(x, p.cut.w)) - s);
    float side = min(x, W - x) - vnoise(float2(s * 0.9, x > 124 ? 1.0 : 9.0)) * 0.5;
    if (p.look.z >= 0) a *= smoothstep(-0.1, max(0.6, px), side);
    return a;
}

/// Height of the embossing in points. Quilted diamonds with stitched seams, a small
/// flower in every other diamond, and the fine crosswise crinkle that makes it tissue.
static float emboss(float2 p, float fine) {
    float2 q = float2(p.x / 31.0, p.y / 28.0);
    float a = q.x + q.y, b = q.x - q.y;
    float la = 0.5 - abs(fract(a) - 0.5), lb = 0.5 - abs(fract(b) - 0.5);
    float pillow = smoothstep(0.0, 0.26, la) * smoothstep(0.0, 0.26, lb);
    float stitch = max(exp(-la * la * 900) * smoothstep(-0.2, 0.6, cos(b * TAU * 5)),
                       exp(-lb * lb * 900) * smoothstep(-0.2, 0.6, cos(a * TAU * 5)));
    float h = pillow * 0.95 - stitch * 0.5 * fine;

    float2 cell = floor(float2(a, b));
    if (fmod(abs(cell.x + cell.y), 2.0) < 0.5 && fmod(abs(cell.x), 2.0) < 0.5) {
        float2 c = float2(cell.x + 0.5, cell.y + 0.5);
        float2 centre = float2((c.x + c.y) * 0.5 * 31.0, (c.x - c.y) * 0.5 * 28.0);
        float2 d = p - centre;
        float r = length(d), t = atan2(d.y, d.x);
        float petal = 3.4 + 1.5 * cos(t * 5);
        h -= exp(-pow((r - petal) * 1.5, 2)) * 0.42 * fine;
    }
    float crepe = vnoise(float2(p.x * 0.16, p.y * 1.05)) * 0.34 + vnoise(float2(p.x * 0.5, p.y * 2.4 + 40)) * 0.15;
    return h + crepe * fine;
}

static float3 shadePaper(float3 N, float grain, float extra) {
    // Tissue scatters light, so even the far side of a fold glows a little.
    const float3 L = normalize(float3(-0.30, 0.70, 0.66));
    float d = saturate((dot(N, L) + 0.55) / 1.55);
    float e = 0.42 + 0.70 * d;
    e *= extra;
    e += (grain - 0.5) * 0.022;
    e = min(e, 0.94 + (e - 0.94) * 0.38);                    // soft shoulder, never a flat white
    float3 tint = mix(float3(0.90, 0.93, 1.0), float3(1.0, 0.995, 0.985), smoothstep(0.40, 0.95, e));
    return saturate(e * tint);
}

// MARK: Other materials

static float3 studio(float3 r) {
    float y = r.y + r.x * 0.12;
    float v = mix(0.16, 0.74, smoothstep(-0.55, 0.5, y));
    v += 0.62 * smoothstep(0.50, 0.58, y) * (1 - smoothstep(0.80, 0.90, y));   // softbox
    v -= 0.30 * exp(-pow((y + 0.06) * 6.5, 2));                                // dark horizon
    v += 0.30 * smoothstep(-0.62, -0.95, y);                                   // desk bounce
    return v * mix(float3(0.93, 0.96, 1.0), float3(1.0, 0.975, 0.93), smoothstep(-0.4, 0.7, y));
}

static float3 solid(float material, float3 N, float2 us, constant Part &p, float px) {
    const float3 card = float3(0.74, 0.605, 0.455);
    if (material < 1.5) {                                    // nickel
        float3 r = reflect(float3(0, 0, -1), N);
        float rim = pow(1 - saturate(N.z), 3);
        return saturate(studio(r) * 0.95 + rim * 0.12);
    }
    if (material < 2.5) {                                    // wound edge of the roll
        float r = us.x, a = us.y, t = saturate((r - p.roll.z) / max(1.0, p.roll.w - p.roll.z));
        float fine = 1 - smoothstep(0.5, 1.6, px);
        float wob = vnoise(float2(a * 3.0 + 20, r * 0.12)) * 1.6 + 0.5 * sin(a * 2 + 1);
        float ring = vnoise(float2(r * 0.95 + wob, 3)) - 0.5;
        float line = sin((r + wob * 0.6) * TAU / 1.9);
        float3 c = shadePaper(normalize(float3(-0.55 * sign(N.x) * -1, sin(a) * 0.18, 0.8)), 0.5, 1);
        float e = 0.90 + 0.17 * ring * mix(0.45, 1, fine) + 0.035 * line * fine;
        e *= mix(0.72, 1.0, smoothstep(0, 0.16, t));
        e *= mix(1.0, 0.94, smoothstep(0.93, 1.0, t));
        return c * e;
    }
    if (material < 3.5) {                                    // cardboard
        float ply = 0.94 + 0.10 * vnoise(float2(us.x * 2.5, us.y * 4)) ;
        const float3 L = normalize(float3(-0.42, 0.74, 0.58));
        return card * ply * (0.48 + 0.62 * saturate(dot(N, L) * 0.8 + 0.3));
    }
    if (material > 4.5) return float3(0);                    // the notch
    float depth = saturate(us.x / 46);                       // inside of the tube
    float top = 0.75 + 0.25 * sin(us.y);
    return card * mix(0.50, 0.05, sqrt(depth)) * top;
}

// MARK: Main pass

vertex Raster sceneVertex(uint id [[vertex_id]], const device Vtx *v [[buffer(0)]],
                          constant Scene &sc [[buffer(1)]], constant Part &p [[buffer(2)]]) {
    Raster o;
    float3 q = v[id].posU.xyz;
    float2 xy = p.xform.xy + q.xy * p.xform.z - sc.view.zw;
    o.clip = float4(xy / sc.view.xy * 2 - 1, 0.5 - (q.z * p.xform.z + p.xform.w) / 9000, 1);
    o.world = q;
    o.n = v[id].nrmS.xyz;
    o.us = float2(v[id].posU.w, v[id].nrmS.w);
    return o;
}

fragment float4 sceneFragment(Raster in [[stage_in]], constant Part &p [[buffer(2)]],
                              texture2d<float> ink [[texture(0)]]) {
    constexpr sampler smp(filter::linear, mip_filter::linear, address::clamp_to_zero);
    float px = 1 / max(0.05, p.xform.z) * 0.5;               // points of paper per pixel
    if (p.look.x > 0.5) {
        float a = p.look.y;
        return float4(solid(p.look.x, normalize(in.n), in.us, p, px) * p.look.w, 1) * a;
    }

    float x = in.us.x * W, s = in.us.y;
    float alpha = paperAlpha(in.us, p, px) * p.look.y;
    if (alpha < 0.004) discard_fragment();

    float3 N = normalize(in.n);
    bool back = N.z < 0;
    if (back) N = -N;
    if (p.look.z > 0) {                                      // crumpled: hard creases
        float3 f = normalize(cross(dfdx(in.world), dfdy(in.world)));
        if (f.z < 0) f = -f;
        N = normalize(mix(N, f, p.look.z));
    }

    float2 at = float2(x, s + fmod(p.text.w, 64.0) * H);
    float fine = 1 - smoothstep(0.7, 1.9, px);
    const float e = 0.45;
    float h0 = emboss(at, fine);
    float2 g = float2(emboss(at + float2(e, 0), fine) - h0, emboss(at + float2(0, e), fine) - h0) / e;
    g *= mix(0.22, 0.34, fine) * (back ? -1 : 1);

    // Perforation: a row of slits with a slight pucker around them.
    float ds = (fract(s / H + 0.5) - 0.5) * H;
    bool interior = s > p.cut.x + 20 && s < p.cut.z - 20;
    float slit = 0;
    if (interior) {
        float lw = max(0.36, px * 0.6);
        slit = (1 - smoothstep(lw * 0.6, lw * 1.5, abs(ds))) * smoothstep(0.50, 0.36, abs(fract(x / 6.2) - 0.5) * 1.55) * (0.65 + 0.5 * vnoise(float2(x * 0.3, p.cut.y)));
        g.y += ds * 0.16 * exp(-ds * ds * 0.16);
    }

    float3 T = normalize(float3(1, 0, 0) - N * N.x), B = cross(N, T);
    N = normalize(N - T * g.x - B * g.y);

    float grain = fbm(at * float2(1.1, 1.7));
    float shade = p.look.w;
    if (p.roll.x > 0) {                                      // the roll in front of the paper
        float d = p.roll.y - in.world.y;
        shade *= 1 - p.roll.x * exp(-max(0.0, d) / 26);
    }
    float3 col = shadePaper(N, grain, shade);
    col *= 1 - 0.34 * slit;
    alpha *= 1 - 0.22 * slit;

    // Ink soaks in a little and follows the fibres.
    float op = p.text.z * (back ? 0.10 : 1);
    if (op > 0 && s < p.text.x + 4) {
        float2 wob = (float2(vnoise(at * 1.3), vnoise(at * 1.3 + 50)) - 0.5) * 0.55 * fine;
        float2 tc = float2((x + wob.x) / W, (p.text.x - s + wob.y) / p.text.y);
        float4 c = ink.sample(smp, tc), soak = ink.sample(smp, tc, level(2.2));
        float a = c.a * (0.90 + 0.10 * smoothstep(0.25, 0.6, grain));
        float3 cc = c.rgb;
        float extra = max(0.0, soak.a * 0.20 - a);
        cc = cc * (a / max(c.a, 1e-3)) + soak.rgb / max(soak.a, 1e-3) * extra;
        a += extra;
        float lum = dot(col, float3(0.33));
        col = col * (1 - a * op) + cc * op * (0.35 + 0.65 * lum);
    }
    return float4(col, 1) * alpha;
}

// MARK: Shadow on the desktop

vertex Raster shadowVertex(uint id [[vertex_id]], const device Vtx *v [[buffer(0)]],
                           constant Scene &sc [[buffer(1)]], constant Part &p [[buffer(2)]]) {
    Raster o;
    float3 q = v[id].posU.xyz;
    float lift = max(0.0, q.z * p.xform.z + sc.shadow.z * p.xform.z);
    float2 xy = p.xform.xy + q.xy * p.xform.z + sc.shadow.xy * lift - sc.view.zw;
    o.clip = float4(xy / sc.view.xy * 2 - 1, 0.5, 1);
    o.world = q; o.n = v[id].nrmS.xyz;
    o.us = float2(v[id].posU.w, v[id].nrmS.w);
    return o;
}
fragment float shadowFragment(Raster in [[stage_in]], constant Part &p [[buffer(2)]]) {
    float fade = p.look.x < 0.5 ? 1 + min(p.roll.z, 0.0) : 1;   // paper still inside the notch
    return (p.look.x > 0.5 ? 1 : paperAlpha(in.us, p, 2)) * p.look.y * fade;
}

struct Quad { float4 clip [[position]]; float2 uv; };
vertex Quad quadVertex(uint id [[vertex_id]]) {
    float2 t = float2((id << 1) & 2, id & 2);
    return { float4(t * float2(2, -2) + float2(-1, 1), 0, 1), t };
}
fragment float4 shadowComposite(Quad in [[stage_in]], constant Scene &sc [[buffer(1)]],
                                texture2d<float> tight [[texture(0)]], texture2d<float> wide [[texture(1)]]) {
    constexpr sampler smp(filter::linear, address::clamp_to_edge);
    float2 off = float2(6 * sign(sc.shadow.x), 12) / sc.view.xy;
    float a = 0.30 * tight.sample(smp, in.uv).r + 0.24 * wide.sample(smp, in.uv - off).r;
    return float4(float3(0.03, 0.04, 0.09) * a, a);
}
