//!PARAM u_time
//!TYPE float
0.0
//!PARAM u_idle
//!TYPE float
0.0
//!PARAM u_audio
//!TYPE float
0.0
//!PARAM u_blur_str
//!TYPE float
1.0
//!PARAM u_refract_str
//!TYPE float
1.0
//!PARAM u_glass_opacity
//!TYPE float
0.85
//!PARAM u_mx
//!TYPE float
-1000.0
//!PARAM u_my
//!TYPE float
-1000.0
//!PARAM u_smin_k
//!TYPE float
16.0
//!PARAM u_dpi
//!TYPE float
1.0
//!PARAM u_vid_x
//!TYPE float
0.0
//!PARAM u_vid_y
//!TYPE float
0.0
//!PARAM u_vid_w
//!TYPE float
1.0
//!PARAM u_vid_h
//!TYPE float
1.0
//!PARAM hv_x
//!TYPE float
0.0
//!PARAM hv_y
//!TYPE float
0.0
//!PARAM hv_w
//!TYPE float
0.0
//!PARAM hv_h
//!TYPE float
0.0
//!PARAM hv_r
//!TYPE float
0.0
//!PARAM hv_a
//!TYPE float
0.0
//!PARAM pb_x
//!TYPE float
0.0
//!PARAM pb_y
//!TYPE float
0.0
//!PARAM pb_r
//!TYPE float
0.0
//!PARAM pb_a
//!TYPE float
0.0
//!PARAM pb_hov
//!TYPE float
0.0
//!PARAM pb_press
//!TYPE float
0.0
//!PARAM s0_x
//!TYPE float
0.0
//!PARAM s0_y
//!TYPE float
0.0
//!PARAM s0_w
//!TYPE float
0.0
//!PARAM s0_h
//!TYPE float
0.0
//!PARAM s0_r
//!TYPE float
24.0
//!PARAM s0_a
//!TYPE float
0.0
//!PARAM s1_x
//!TYPE float
0.0
//!PARAM s1_y
//!TYPE float
0.0
//!PARAM s1_w
//!TYPE float
0.0
//!PARAM s1_h
//!TYPE float
0.0
//!PARAM s1_r
//!TYPE float
18.0
//!PARAM s1_a
//!TYPE float
0.0
//!PARAM s2_x
//!TYPE float
0.0
//!PARAM s2_y
//!TYPE float
0.0
//!PARAM s2_w
//!TYPE float
0.0
//!PARAM s2_h
//!TYPE float
0.0
//!PARAM s2_r
//!TYPE float
18.0
//!PARAM s2_a
//!TYPE float
0.0
//!PARAM s3_x
//!TYPE float
0.0
//!PARAM s3_y
//!TYPE float
0.0
//!PARAM s3_w
//!TYPE float
0.0
//!PARAM s3_h
//!TYPE float
0.0
//!PARAM s3_r
//!TYPE float
24.0
//!PARAM s3_a
//!TYPE float
0.0
//!PARAM s4_x
//!TYPE float
0.0
//!PARAM s4_y
//!TYPE float
0.0
//!PARAM s4_w
//!TYPE float
0.0
//!PARAM s4_h
//!TYPE float
0.0
//!PARAM s4_r
//!TYPE float
18.0
//!PARAM s4_a
//!TYPE float
0.0
//!PARAM s5_x
//!TYPE float
0.0
//!PARAM s5_y
//!TYPE float
0.0
//!PARAM s5_w
//!TYPE float
0.0
//!PARAM s5_h
//!TYPE float
0.0
//!PARAM s5_r
//!TYPE float
16.0
//!PARAM s5_a
//!TYPE float
0.0
//!PARAM s6_x
//!TYPE float
0.0
//!PARAM s6_y
//!TYPE float
0.0
//!PARAM s6_w
//!TYPE float
0.0
//!PARAM s6_h
//!TYPE float
0.0
//!PARAM s6_r
//!TYPE float
16.0
//!PARAM s6_a
//!TYPE float
0.0
//!PARAM s7_x
//!TYPE float
0.0
//!PARAM s7_y
//!TYPE float
0.0
//!PARAM s7_w
//!TYPE float
0.0
//!PARAM s7_h
//!TYPE float
0.0
//!PARAM s7_r
//!TYPE float
26.0
//!PARAM s7_a
//!TYPE float
0.0
//!PARAM s8_x
//!TYPE float
0.0
//!PARAM s8_y
//!TYPE float
0.0
//!PARAM s8_w
//!TYPE float
0.0
//!PARAM s8_h
//!TYPE float
0.0
//!PARAM s8_r
//!TYPE float
12.0
//!PARAM s8_a
//!TYPE float
0.0
//!PARAM s9_x
//!TYPE float
0.0
//!PARAM s9_y
//!TYPE float
0.0
//!PARAM s9_w
//!TYPE float
0.0
//!PARAM s9_h
//!TYPE float
0.0
//!PARAM s9_r
//!TYPE float
18.0
//!PARAM s9_a
//!TYPE float
0.0
//!PARAM s10_x
//!TYPE float
0.0
//!PARAM s10_y
//!TYPE float
0.0
//!PARAM s10_w
//!TYPE float
0.0
//!PARAM s10_h
//!TYPE float
0.0
//!PARAM s10_r
//!TYPE float
18.0
//!PARAM s10_a
//!TYPE float
0.0

//!DESC LiquidGlass v3 Pass 0 - Scene / Spatial Fluid Aurora
//!HOOK OUTPUT
//!BIND HOOKED
vec4 hook() {
    if (u_idle < 0.005) {
        // Full-window canvas mode (keepaspect=no): keep GPU Liquid Glass seamless
        // over fullscreen/windowed black bars while re-boxing video to exact aspect ratio.
        bool needRebox = (abs(u_vid_w - 1.0) > 0.001 || abs(u_vid_h - 1.0) > 0.001
                          || abs(u_vid_x) > 0.001 || abs(u_vid_y) > 0.001);
        if (!needRebox) {
            return HOOKED_tex(HOOKED_pos);
        }
        vec2 vuv = (HOOKED_pos - vec2(u_vid_x, u_vid_y)) / max(vec2(u_vid_w, u_vid_h), vec2(1e-4));
        if (vuv.x <= 0.0 || vuv.x >= 1.0 || vuv.y <= 0.0 || vuv.y >= 1.0) {
            return vec4(0.0, 0.0, 0.0, 1.0);
        }
        vec2 stepUv = HOOKED_pt / max(vec2(u_vid_w, u_vid_h), vec2(1e-4));
        vec2 uvMin = HOOKED_pt * 0.5;
        vec2 uvMax = vec2(1.0) - uvMin;
        vec3 rgb;
        if (u_vid_w < 0.998 && u_vid_h >= 0.998) {
            float y = clamp(vuv.y, uvMin.y, uvMax.y);
            rgb = HOOKED_tex(vec2(clamp(vuv.x - 0.375 * stepUv.x, uvMin.x, uvMax.x), y)).rgb * 0.20
                + HOOKED_tex(vec2(clamp(vuv.x - 0.125 * stepUv.x, uvMin.x, uvMax.x), y)).rgb * 0.30
                + HOOKED_tex(vec2(clamp(vuv.x + 0.125 * stepUv.x, uvMin.x, uvMax.x), y)).rgb * 0.30
                + HOOKED_tex(vec2(clamp(vuv.x + 0.375 * stepUv.x, uvMin.x, uvMax.x), y)).rgb * 0.20;
        } else if (u_vid_h < 0.998 && u_vid_w >= 0.998) {
            float x = clamp(vuv.x, uvMin.x, uvMax.x);
            rgb = HOOKED_tex(vec2(x, clamp(vuv.y - 0.375 * stepUv.y, uvMin.y, uvMax.y))).rgb * 0.20
                + HOOKED_tex(vec2(x, clamp(vuv.y - 0.125 * stepUv.y, uvMin.y, uvMax.y))).rgb * 0.30
                + HOOKED_tex(vec2(x, clamp(vuv.y + 0.125 * stepUv.y, uvMin.y, uvMax.y))).rgb * 0.30
                + HOOKED_tex(vec2(x, clamp(vuv.y + 0.375 * stepUv.y, uvMin.y, uvMax.y))).rgb * 0.20;
        } else {
            rgb = HOOKED_tex(clamp(vuv, uvMin, uvMax)).rgb;
        }
        float edge = smoothstep(0.0, stepUv.x * 0.65, vuv.x)
                   * smoothstep(0.0, stepUv.x * 0.65, 1.0 - vuv.x)
                   * smoothstep(0.0, stepUv.y * 0.65, vuv.y)
                   * smoothstep(0.0, stepUv.y * 0.65, 1.0 - vuv.y);
        return vec4(rgb * edge, 1.0);
    }

    vec2 uv = HOOKED_pos;
    vec2 aspect = vec2(HOOKED_size.x / max(HOOKED_size.y, 1.0), 1.0);
    vec2 p = (uv - 0.5) * aspect;

    vec2 mp = (vec2(u_mx, u_my) / max(HOOKED_size, vec2(1.0)) - 0.5) * aspect;
    float mValid = step(-500.0, u_mx);
    p -= mp * (0.04 * mValid);

    float t = u_time * 0.24;
    float pulse = 1.0 + u_audio * 0.22;

    vec2 q = p;
    q.x += 0.30 * sin(p.y * 2.3 + t * 1.05) + 0.14 * cos(p.x * 3.1 - t * 0.75);
    q.y += 0.26 * cos(p.x * 2.0 - t * 0.85) + 0.14 * sin(p.y * 3.2 + t * 1.15);

    float b1 = exp(-2.2 * length(q - vec2(-0.44 * sin(t * 0.65), -0.20 * cos(t * 0.55))) / pulse);
    float b2 = exp(-2.0 * length(q - vec2( 0.44 * cos(t * 0.50),  0.24 * sin(t * 0.70))) / pulse);
    float b3 = exp(-2.7 * length(q - vec2( 0.10 * sin(t * 1.05), -0.34 * cos(t * 0.80))) / pulse);
    float b4 = exp(-3.2 * length(q - vec2(-0.30 * cos(t * 0.85),  0.34 * sin(t * 0.62))) / pulse);

    float r1 = q.y - 0.24 * sin(q.x * 3.4 - t * 1.3);
    float r2 = q.y + 0.18 + 0.22 * cos(q.x * 2.7 + t * 1.1);
    float rib1 = exp(-r1 * r1 * 27.0);
    float rib2 = exp(-r2 * r2 * 36.0);

    vec3 col = vec3(0.028, 0.042, 0.080);
    col += vec3(0.08, 0.44, 0.92) * b1 * 0.82;
    col += vec3(0.42, 0.18, 0.84) * b2 * 0.74;
    col += vec3(0.04, 0.72, 0.76) * b3 * 0.65;
    col += vec3(0.84, 0.32, 0.56) * b4 * 0.42;
    col += vec3(0.48, 0.84, 1.00) * rib1 * 0.40;
    col += vec3(0.76, 0.52, 1.00) * rib2 * 0.30;

    if (mValid > 0.5) {
        col += vec3(0.28, 0.60, 0.96) * exp(-5.0 * length(p - mp)) * 0.24;
    }

    float vig = 1.0 - 0.28 * dot(p * 0.92, p * 0.92);
    col *= clamp(vig, 0.55, 1.0);

    vec4 src = HOOKED_tex(HOOKED_pos);
    return vec4(mix(src.rgb, clamp(col, 0.0, 1.0), clamp(u_idle, 0.0, 1.0)), 1.0);
}

//!DESC LiquidGlass v3 Pass 0b - Capture Reboxed Scene + Untouched Subtitles
//!HOOK POSTSUB
//!BIND HOOKED
//!SAVE LG_SCENE
vec4 hook() {
    return HOOKED_tex(HOOKED_pos);
}

//!DESC LiquidGlass v4 Pass 1 - Frost Prefilter (1/4 Res, exact 4x4 box)
//!HOOK POSTSUB
//!BIND LG_SCENE
//!SAVE LG_BOX
//!WIDTH POSTSUB.w 0.25 *
//!HEIGHT POSTSUB.h 0.25 *
vec4 hook() {
    float anyGlass = s0_a + s1_a + s2_a + s3_a + s4_a + s5_a + s6_a + s7_a + s8_a + s9_a + s10_a + pb_a;
    if (anyGlass < 0.002) {
        return LG_SCENE_tex(LG_SCENE_pos);
    }
    // Each output texel of the 1/4-res buffer covers a 4x4 block of scene texels.
    // Four bilinear taps placed on the half-texel corners average exactly those
    // 16 texels, so no high-frequency detail is left to alias into the frost
    // (a single tap was the source of the sparkle/dirt look on sharp edges).
    vec2 q = LG_SCENE_pt * 0.5;
    vec4 c = LG_SCENE_tex(LG_SCENE_pos + vec2( q.x,  q.y))
           + LG_SCENE_tex(LG_SCENE_pos + vec2(-q.x,  q.y))
           + LG_SCENE_tex(LG_SCENE_pos + vec2( q.x, -q.y))
           + LG_SCENE_tex(LG_SCENE_pos + vec2(-q.x, -q.y));
    return c * 0.25;
}

//!DESC LiquidGlass v4 Pass 2 - Frost Diffusion H (1/4 Res, 7-tap Gaussian)
//!HOOK POSTSUB
//!BIND LG_BOX
//!SAVE LG_FINE_H
//!WIDTH POSTSUB.w 0.25 *
//!HEIGHT POSTSUB.h 0.25 *
vec4 hook() {
    float anyGlass = s0_a + s1_a + s2_a + s3_a + s4_a + s5_a + s6_a + s7_a + s8_a + s9_a + s10_a + pb_a;
    if (anyGlass < 0.002) {
        return LG_BOX_tex(LG_BOX_pos);
    }
    float dpi = clamp(u_dpi, 0.75, 2.5);
    // Fixed frost radius: u_blur_str now drives the pressed-glass emboss, so the
    // diffusion itself stays a stable material property (was the 1.0 setting).
    float R = 1.25 * dpi;   // radius in 1/4-res texels
    vec2 px = LG_BOX_pt * R;
    // 7-tap normalised Gaussian (sigma = 2.2 R): smoother roll-off than the old
    // truncated 5-tap kernel, which rang around high-contrast edges.
    vec4 c = LG_BOX_tex(LG_BOX_pos) * 0.2299;
    c += (LG_BOX_tex(LG_BOX_pos + vec2(px.x * 1.2, 0.0)) + LG_BOX_tex(LG_BOX_pos - vec2(px.x * 1.2, 0.0))) * 0.1981;
    c += (LG_BOX_tex(LG_BOX_pos + vec2(px.x * 2.4, 0.0)) + LG_BOX_tex(LG_BOX_pos - vec2(px.x * 2.4, 0.0))) * 0.1268;
    c += (LG_BOX_tex(LG_BOX_pos + vec2(px.x * 3.6, 0.0)) + LG_BOX_tex(LG_BOX_pos - vec2(px.x * 3.6, 0.0))) * 0.0602;
    return c;
}

//!DESC LiquidGlass v4 Pass 3 - Frost Diffusion V (1/4 Res, 7-tap Gaussian)
//!HOOK POSTSUB
//!BIND LG_FINE_H
//!SAVE LG_BLUR_FINE
//!WIDTH POSTSUB.w 0.25 *
//!HEIGHT POSTSUB.h 0.25 *
vec4 hook() {
    float anyGlass = s0_a + s1_a + s2_a + s3_a + s4_a + s5_a + s6_a + s7_a + s8_a + s9_a + s10_a + pb_a;
    if (anyGlass < 0.002) {
        return LG_FINE_H_tex(LG_FINE_H_pos);
    }
    float dpi = clamp(u_dpi, 0.75, 2.5);
    // Same radius as the horizontal pass (the old pair used 1.8 vs 1.15, which
    // smeared the frost directionally instead of scattering it evenly).
    // Fixed frost radius: u_blur_str now drives the pressed-glass emboss, so the
    // diffusion itself stays a stable material property (was the 1.0 setting).
    float R = 1.25 * dpi;
    vec2 px = LG_FINE_H_pt * R;
    vec4 c = LG_FINE_H_tex(LG_FINE_H_pos) * 0.2299;
    c += (LG_FINE_H_tex(LG_FINE_H_pos + vec2(0.0, px.y * 1.2)) + LG_FINE_H_tex(LG_FINE_H_pos - vec2(0.0, px.y * 1.2))) * 0.1981;
    c += (LG_FINE_H_tex(LG_FINE_H_pos + vec2(0.0, px.y * 2.4)) + LG_FINE_H_tex(LG_FINE_H_pos - vec2(0.0, px.y * 2.4))) * 0.1268;
    c += (LG_FINE_H_tex(LG_FINE_H_pos + vec2(0.0, px.y * 3.6)) + LG_FINE_H_tex(LG_FINE_H_pos - vec2(0.0, px.y * 3.6))) * 0.0602;
    return c;
}

//!DESC LiquidGlass v4 Pass 4 - Deep Frost (1/8 Res, 3x3 tent)
//!HOOK POSTSUB
//!BIND LG_BLUR_FINE
//!SAVE LG_BLUR_SOFT
//!WIDTH POSTSUB.w 0.125 *
//!HEIGHT POSTSUB.h 0.125 *
vec4 hook() {
    float anyGlass = s0_a + s1_a + s2_a + s3_a + s4_a + s5_a + s6_a + s7_a + s8_a + s9_a + s10_a + pb_a;
    if (anyGlass < 0.002) {
        return LG_BLUR_FINE_tex(LG_BLUR_FINE_pos);
    }
    float dpi = clamp(u_dpi, 0.75, 2.5);
    // 2x downsample lands on an exact 2x2 box (single centred bilinear tap);
    // a 3x3 tent (centre 0.25, edges 0.125, corners 0.0625) then diffuses it
    // isotropically — the old 4-corner cross left diagonal streaks.
    vec2 o = LG_BLUR_FINE_pt * (2.0 * dpi);
    vec4 c = LG_BLUR_FINE_tex(LG_BLUR_FINE_pos) * 0.2500;
    c += (LG_BLUR_FINE_tex(LG_BLUR_FINE_pos + vec2( o.x, 0.0))
        + LG_BLUR_FINE_tex(LG_BLUR_FINE_pos + vec2(-o.x, 0.0))
        + LG_BLUR_FINE_tex(LG_BLUR_FINE_pos + vec2(0.0,  o.y))
        + LG_BLUR_FINE_tex(LG_BLUR_FINE_pos + vec2(0.0, -o.y))) * 0.1250;
    c += (LG_BLUR_FINE_tex(LG_BLUR_FINE_pos + vec2( o.x,  o.y))
        + LG_BLUR_FINE_tex(LG_BLUR_FINE_pos + vec2(-o.x,  o.y))
        + LG_BLUR_FINE_tex(LG_BLUR_FINE_pos + vec2( o.x, -o.y))
        + LG_BLUR_FINE_tex(LG_BLUR_FINE_pos + vec2(-o.x, -o.y))) * 0.0625;
    return c;
}

//!DESC LiquidGlass v4 Pass 5 - High-Speed AABB-Culled Physical Snell Lensing
//!HOOK POSTSUB
//!BIND LG_SCENE
//!BIND LG_BLUR_FINE
//!BIND LG_BLUR_SOFT

// Analytic rounded box SDF + exact unit gradient (zero pow, zero finite-difference overhead)
vec3 sdRoundBoxGradFast(vec2 p, vec2 b, float r) {
    float cr = min(r, min(b.x, b.y));
    vec2 s = vec2(p.x < 0.0 ? -1.0 : 1.0, p.y < 0.0 ? -1.0 : 1.0);
    vec2 q = abs(p) - (b - vec2(cr));
    float l = length(max(q, 0.0));
    float d = l + min(max(q.x, q.y), 0.0) - cr;
    vec2 g;
    if (q.x > 0.0 && q.y > 0.0) {
        g = max(q, 0.0) / max(l, 1e-4);
    } else if (q.x > q.y) {
        g = vec2(1.0, 0.0);
    } else {
        g = vec2(0.0, 1.0);
    }
    return vec3(d, g * s);
}

bool inAABB(vec2 px, float x, float y, float w, float h, float pad) {
    return px.x >= (x - pad) && px.x <= (x + w + pad) && px.y >= (y - pad) && px.y <= (y + h + pad);
}

float sminPoly(float a, float b, float k) {
    float h = max(k - abs(a - b), 0.0) / max(k, 0.0001);
    return min(a, b) - h * h * k * 0.25;
}

vec3 adjustSat(vec3 c, float sat) {
    float l = dot(c, vec3(0.2126, 0.7152, 0.0722));
    return clamp(mix(vec3(l), c, sat), 0.0, 1.0);
}

vec3 sampleClarity(vec2 uv, float frost) {
    vec2 cuv = clamp(uv, vec2(0.002), vec2(0.998));
    vec3 c;
    if (frost < 0.5) {
        c = mix(LG_SCENE_tex(cuv).rgb, LG_BLUR_FINE_tex(cuv).rgb, frost * 2.0);
    } else {
        c = mix(LG_BLUR_FINE_tex(cuv).rgb, LG_BLUR_SOFT_tex(cuv).rgb, (frost - 0.5) * 2.0);
    }
    // Etched-glass scatter: a real frosted surface diffuses in every direction,
    // so the transmitted image loses saturation and gains a faint milkiness.
    // Without this the panel reads as "blurred footage" instead of frosted glass.
    float f = clamp(frost, 0.0, 1.0);
    float l = dot(c, vec3(0.2126, 0.7152, 0.0722));
    c = mix(c, vec3(l), 0.34 * f);
    c += vec3(0.012, 0.013, 0.016) * f;
    return c;
}

// ---------------------------------------------------------------------------
// 方格压花 / double-square pressed glass
//
// The panel background is cut into square cells whose surface carries a 2x2
// array of convex cushions (the classic "双方格" pressed pattern). The gradient
// of that cushion surface is used as a per-cell normal, and the normal is used
// twice: once to BEND the transmitted image (each cell becomes a tiny lens, so
// the picture inside is broken up but still flowing), and once to shade the
// ribs (one side catches a hairline highlight, the other keeps a faint seam
// shadow). Nothing here touches text: UI glyphs are drawn later by ASS.
//
//   h(f)  = cos(2*pi*fx) * cos(2*pi*fy)        cushion surface per cell
//   n(f)  = grad h  ->  ribs along seams AND through the cell mid-lines
// ---------------------------------------------------------------------------

vec3 sampleEmbossed(vec2 uv, float frost, float emb01, vec2 invSize, float dpi, float refrK) {
    const float TAU_C = 6.28318530718;
    float cellPx = mix(56.0, 40.0, emb01) * dpi;   // pressed squares tighten as strength rises
    vec2 cell = 1.0 / max(cellPx * invSize, vec2(1e-6));
    vec2 f = fract(uv * cell) - 0.5;
    // Cushion gradient (magnitude peaks on the ribs, zero at each cushion centre)
    vec2 n = vec2(sin(TAU_C * f.x) * cos(TAU_C * f.y),
                  cos(TAU_C * f.x) * sin(TAU_C * f.y));
    // 光学折射强度 also drives the lens bending: 30% .. 100% of the amplitude.
    // Keep the peak displacement below ~0.1 cell: the sample map folds over
    // itself (sawtooth creases) once amp * 2*pi / cellPx approaches 1.
    float ampPx = cellPx * 0.085 * emb01 * (0.30 + 0.70 * clamp(refrK / 1.8, 0.0, 1.0));
    // 只保留折射：不叠加任何枕形浮雕明暗或格缝高光。
    // 格线上色（哪怕只有 2~5%）在实机上会读成"一个个小方块"，所以这里彻底不加。
    // 格子的存在感完全由 ① 逐格位移造成的画面错位 + ② 格缝处的连续性断裂表达。
    return sampleClarity(uv + n * (ampPx * invSize), frost);
}

/// Single entry point used by the refraction samples: plain frost at 0 strength.
vec3 sampleGlass(vec2 uv, float frost, float emb01, vec2 invSize, float dpi, float refrK) {
    if (emb01 <= 0.002) return sampleClarity(uv, frost);
    return sampleEmbossed(uv, frost, emb01, invSize, dpi, refrK);
}
vec3 evalAppleLiquidGlass(
    vec3 baseCol,
    vec2 px,
    vec2 uv,
    vec2 invSize,
    vec2 localP,
    vec2 halfSize,
    float d,
    vec2 grad,
    float alpha,
    float dpi,
    bool allowHoverPill,
    float assVeil,
    vec3 rawCol,
    inout float throughGlass
) {
    if (alpha < 0.004) return baseCol;
    bool hasLowerPane = (throughGlass < 0.9999);

    // Unified global Liquid Glass opacity: identical curve across ALL 9 glass surfaces
    float opK = clamp(u_glass_opacity, 0.15, 1.0);
    float opT = clamp((opK - 0.15) / 0.85, 0.0, 1.0);

    float shRange = 34.0 * dpi;
    if (d > shRange) return baseCol;

    vec3 outCol = baseCol;
    if (d > -1.0) {
        float shFall = exp(-max(d, 0.0) / (9.5 * dpi));
        outCol *= (1.0 - shFall * mix(0.22, 0.34, opT) * alpha);
    }

    float mask = smoothstep(1.0 * dpi, -0.65 * dpi, d) * alpha;
    if (mask < 0.002) return outCol;

    float refrK = clamp(u_refract_str, 0.0, 2.0);
    // u_blur_str was the frost amount; it now drives the 方格压花 emboss
    // (0 = plain frosted glass, 1.8 = deepest pressed pattern).
    float emb01 = clamp(u_blur_str / 1.8, 0.0, 1.0);
    // 滑块 50% 以下把效果整体淡出到"完全关闭"：位移幅度、柔焦削减、体积明暗三者
    // 同乘这个小包络，所以越低越弱、到 0% 时与纯磨砂玻璃逐像素一致（不会出现
    // "只是变清楚了却没有格子"的状态，也不会去动玻璃不透明度/折射强度本身的曲线）。
    // 50% 以上 embMix 恒为 1 ⇒ 那半段的表现与之前完全相同。
    float embMix = smoothstep(0.0, 0.5, emb01);
    float embEff = emb01 * embMix;
    float refrActive = clamp(refrK, 0.0, 1.8);

    // iOS 26 Thick Convex Squircle Lens Bevel:
    // Adapt bevel width to element dimensions so both compact pills and large cards
    // show unmistakable thick-crystal edge bending without folding past center.
    float minHalf = max(min(halfSize.x, halfSize.y), 8.0 * dpi);
    float bevelW = min(44.0 * dpi, minHalf * 0.72);
    float x = clamp(-d / max(bevelW, 1.0), 0.0, 1.0);
    float omx = 1.0 - x;
    float omx2 = omx * omx;
    float omx3 = omx2 * omx;

    // Convex squircle height h(x) = (1 - (1-x)^4)^(1/4) and physical edge slope
    float hVal = sqrt(sqrt(max(1.0 - omx2 * omx2, 0.0005)));
    float edgeSlope = clamp(omx3 / max(hVal * hVal * hVal, 0.10), 0.0, 4.6);
    // C2-smooth shoulder & clarity transition (zero inner ridge/seam even at 1.80)
    float sOmx = omx2 * (3.0 - 2.0 * omx);
    float shoulder = sOmx * 0.58;
    vec3 N = normalize(vec3(grad * ((edgeSlope * 1.15 + shoulder) * refrK), 1.0));
    vec3 V = vec3(0.0, 0.0, -1.0);

    // Physical Snell's Law Refraction + iOS 26 Prismatic RGB Chromatic Dispersion
    float dispScale = clamp(refrK, 0.0, 2.0);
    float iorG = mix(1.0, 1.52, clamp(dispScale * 0.65 + 0.35, 0.0, 1.0));
    float iorSpread = 0.13 * dispScale;
    vec3 rR = refract(V, N, 1.0 / max(1.02, iorG - iorSpread));
    vec3 rG = refract(V, N, 1.0 / max(1.02, iorG));
    vec3 rB = refract(V, N, 1.0 / max(1.02, iorG + iorSpread));

    // Strong iOS 26 bevel lens displacement + subtle convex dome magnification across body
    float bevelThickness = 68.0 * dpi * (0.35 + 0.65 * hVal) * refrK;
    vec2 relCenter = localP / max(halfSize, vec2(1.0));
    float centerFalloff = clamp(1.0 - dot(relCenter, relCenter) * 0.25, 0.25, 1.0);
    vec2 domeMag = -localP * (0.042 * refrK * centerFalloff) * invSize;

    vec2 offR = (rR.xy / max(-rR.z, 0.20)) * bevelThickness * invSize + domeMag * 0.96;
    vec2 offG = (rG.xy / max(-rG.z, 0.20)) * bevelThickness * invSize + domeMag;
    vec2 offB = (rB.xy / max(-rB.z, 0.20)) * bevelThickness * invSize + domeMag * 1.04;

    // Crisp grazing-edge prismatic dispersion right along the curved crystal rim
    vec2 prismKick = grad * (5.6 * dpi * omx3 * refrK) * invSize;
    offR -= prismKick;
    offB += prismKick;

    // Crystal-clear bevel optics: smooth C2 blend from sharp curved lens rim to uniform frosted body
    // Frost has to yield as the pressed pattern grows, otherwise the lens
    // bending is buried in mush and the cells never read as glass.
    float coreFrost = mix(0.24, 0.78, opT) * (1.0 - 0.18 * embEff);
    float bevelClarity = sOmx * sOmx;
    float sharpFactor = clamp(0.92 * bevelClarity * clamp(refrK * 0.85 + 0.15, 0.0, 1.0), 0.0, 0.94);
    // The pressed pattern fades out over the last ~10 px of the rim: a real pane
    // has a smooth edge, and a displaced sample at the border makes the panel
    // silhouette look chewed. `d` is the signed distance (negative inside).
    float rimFade = smoothstep(0.0, 10.0 * dpi, -d);
    float embMask = embEff * rimFade;
    // ---- 磨砂扩散总开关 ------------------------------------------------------
    // 2026-12-12 试看：置 0 则完全停用磨砂扩散——面板不再混入任何模糊层，
    // 直接采样锐利底图 LG_SCENE，只保留 色调 + 晶体折射/色散 + 方格压花。
    // 想恢复原来的磨砂观感，把这里改回 1.0 即可（其余逻辑无需改动）。
    const float LG_FROST_MUL = 0.0;
    // Pressed glass is TRANSPARENT with local distortion, not frosted: at full
    // strength the diffusion is almost gone so the per-cell lensing and the ribs
    // are what you see. At 0 the panel keeps the plain frosted-glass material.
    // 再乘 embMix：滑块拉到 0% 时连磨砂扩散也一起归零（frost=0 直接采样锐利底图），
    // 这样"0%"才是真正的"这个效果完全不工作"，而不是"格子没了但画面照样糊"。
    float pixelFrost = coreFrost * (1.0 - sharpFactor) * (1.0 - 0.40 * embMask) * embMix * LG_FROST_MUL;

    vec3 refracted = vec3(
        sampleGlass(uv - offR, pixelFrost, embMask, invSize, dpi, refrK).r,
        sampleGlass(uv - offG, pixelFrost, embMask, invSize, dpi, refrK).g,
        sampleGlass(uv - offB, pixelFrost, embMask, invSize, dpi, refrK).b
    );
    // Composite the already-drawn panes behind this one before its own optical
    // train runs.  `throughGlass` is their accumulated raw-light transmittance:
    // the lower composite is kept in place, while the current refraction delta
    // is transmitted through the stack.  With no lower pane body covering this
    // pixel (throughGlass == 1) the branch is skipped, so the single-pane path
    // is the original calculation.
    if (throughGlass < 1.0) {
        refracted = baseCol + throughGlass * (refracted - rawCol);
    }

    // Crystal bevel keeps its rich saturation; the frosted body must NOT be
    // re-saturated — the old uniform +15..35% boost undid the diffusion
    // desaturation and made every panel read as "vivid blurred footage".
    vec3 glassCol = adjustSat(refracted, 1.0 + 0.22 * clamp(refrK, 0.0, 1.4) * bevelClarity);

    // Strictly UNIFORM smoked midnight sapphire body opacity across ALL 9 slots.
    // Popover slots (context menu / tooltip) pass their exact ASS anti-ghosting veil
    // so composited transmittance over video is algebraically identical to all other slots.
    float localLuma = dot(LG_BLUR_SOFT_tex(clamp(uv - offG, vec2(0.01), vec2(0.99))).rgb, vec3(0.2126, 0.7152, 0.0722));
    float baseTint = mix(0.06, 0.78, opT) + 0.045 * smoothstep(0.24, 0.80, localLuma) * opK;
    float rimClearWindow = 1.0 - 0.36 * bevelClarity * clamp(refrActive * 0.72, 0.0, 1.0);
    float targetTint = clamp(baseTint * rimClearWindow, 0.04, 0.86);
    float veil = clamp(assVeil, 0.0, 0.65);
    float gpuTint = clamp((targetTint - veil) / max(1.0 - veil, 0.20), 0.0, 0.86);
    // Over a lower glass pane, defer the ENTIRE body tint to the ASS occlusion
    // fill.  Any tint left on the GPU sits above lower ASS text and cannot dim
    // it; the fill itself attenuates that text through its nominal body tint.
    float lgTint = gpuTint;
    if (hasLowerPane) {
        lgTint = 0.0;
    }
    glassCol = mix(glassCol, vec3(0.055, 0.078, 0.135), lgTint);

    float darkBoost = 1.0 - smoothstep(0.10, 0.55, localLuma);
    glassCol += vec3(0.90, 0.95, 1.0) * (0.025 + 0.045 * darkBoost);

    // Refraction-coupled internal edge caustics & Fresnel glow (scales visibly with refrK!)
    float fTerm = 1.0 - clamp(N.z, 0.0, 1.0);
    float fresnel = fTerm * fTerm;
    float cDist = (-d / dpi) - (3.8 + 1.4 * refrActive);
    float causticBand = exp(-cDist * cDist * 0.085) * (0.08 + 0.22 * refrActive) * (0.75 + 0.45 * darkBoost);
    glassCol += vec3(0.93, 0.97, 1.0) * (causticBand + fresnel * (0.24 * refrActive));

    // Subtle internal dark refraction groove just inside the outer edge (thick glass depth cue)
    float gDist = (-d / dpi) - 2.0;
    float grooveDim = 1.0 - exp(-gDist * gDist * 0.42) * (0.05 + 0.09 * clamp(refrK, 0.0, 1.5));
    glassCol *= grooveDim;

    // Apple iOS 26 signature dual-diagonal specular rim (top-left + bottom-right)
    float rDist = (d + 0.65 * dpi) / (0.85 * dpi);
    float rimLine = exp(-rDist * rDist);
    vec2 lightTL = vec2(-0.622, -0.783);
    vec2 lightBR = vec2( 0.622,  0.783);
    float sTL = clamp(dot(grad, lightTL), 0.0, 1.0);
    float sBR = clamp(dot(grad, lightBR), 0.0, 1.0);
    float rimIntensity = 0.16 + 0.88 * (sTL * sTL) + 0.56 * (sBR * sBR);
    float rimBoost = 0.46 + 0.24 * clamp(refrK, 0.0, 1.5);
    glassCol += vec3(0.96, 0.99, 1.0) * rimLine * (rimBoost * rimIntensity * mix(1.08, 0.98, opT));

    // Curved bevel directional glass sheen (directly proportional to lens refraction curvature)
    float bDot = clamp(dot(N, vec3(-0.38, -0.58, 0.720)), 0.0, 1.0);
    float b2 = bDot * bDot;
    float b4 = b2 * b2;
    float bevelSheen = (b4 * b4 * b4) * bevelClarity * clamp(refrK, 0.0, 1.6);
    glassCol += vec3(0.95, 0.98, 1.0) * (bevelSheen * 0.42 + 0.018 * opK);

    // Interactive cursor specular glow
    if (u_mx > -500.0) {
        float mDist = length(px - vec2(u_mx, u_my)) / dpi;
        if (mDist < 340.0) {
            float mSurface = exp(-mDist * 0.011);
            float mRim = exp(-mDist * 0.013) * rimLine;
            glassCol += vec3(0.86, 0.94, 1.0) * (mSurface * 0.095 + mRim * 0.65);
        }
    }

    // Interactive liquid hover droplet pill (AABB culled)
    float hoverMix = 0.0;
    if (allowHoverPill && hv_a > 0.005 && hv_w > 1.0 && hv_h > 1.0 && inAABB(px, hv_x, hv_y, hv_w, hv_h, 4.0 * dpi)) {
        vec2 hc = vec2(hv_x + hv_w * 0.5, hv_y + hv_h * 0.5);
        vec2 hb = vec2(hv_w * 0.5, hv_h * 0.5);
        vec3 hdg = sdRoundBoxGradFast(px - hc, hb, hv_r);
        float hMask = smoothstep(1.0 * dpi, -0.7 * dpi, hdg.x) * hv_a;
        if (hMask > 0.002) {
            float hrD = (hdg.x + 0.55 * dpi) / (0.85 * dpi);
            float hRim = exp(-hrD * hrD) * hv_a;
            float hs = clamp(dot(hdg.yz, lightTL), 0.0, 1.0);
            float hSpec = 0.32 + 0.68 * (hs * hs);
            vec3 hCore = sampleClarity(uv - offG - hdg.yz * (4.5 * dpi * max(0.3, refrK)) * invSize, pixelFrost * 0.5);
            if (throughGlass < 1.0) {
                hCore = baseCol + throughGlass * (hCore - rawCol);
            }
            hoverMix = hMask * 0.38;
            glassCol = mix(glassCol, adjustSat(hCore, 1.25) * 0.85 + vec3(0.20, 0.24, 0.30), hoverMix);
            glassCol += vec3(0.96, 0.99, 1.0) * (hMask * 0.09 + hRim * 0.44 * hSpec);
        }
    }

    // The pane's own optical train multiplies the incoming composite by
    // bodyTransmit = (1 - lgTint) * grooveDim.  The hover droplet replaces a
    // fraction `hoverMix` with its own sampled core, whose incoming-light gain
    // is 0.85, so the effective incoming gain is (1-h)*bodyTransmit + h*0.85.
    // Mixing over the incoming composite with coverage `mask` multiplies the
    // cumulative transmittance by (1 - mask) + mask * paneTransmit.  At full
    // coverage with no hover this is exactly (1 - lgTint) * grooveDim.  Only
    // GPU-applied tint enters this product; with a lower pane lgTint is zero,
    // and the entire deferred ASS tint is applied once at target -> overlays
    // and is not counted twice here.
    float bodyTransmit = (1.0 - lgTint) * grooveDim;
    float paneTransmit = mix(bodyTransmit, 0.85, hoverMix);
    throughGlass *= 1.0 - mask * (1.0 - paneTransmit);

    return mix(outCol, clamp(glassCol, 0.0, 1.0), mask);
}

// Convex 3D Liquid Glass lens button for the hero play/pause control.
// Renders an etched outer bezel well over the dock plus a crystal-clear spherical
// dome directly refracting LG_SCENE with strong 3D relief and unified UI translucency.
vec3 evalPlayGlassButton(vec3 baseCol, vec2 px, vec2 uv, vec2 invSize, float dpi, vec3 rawCol, inout float throughGlass) {
    if (pb_a < 0.004 || pb_r < 2.0) return baseCol;

    float press = clamp(pb_press, 0.0, 1.0);
    float hov = clamp(pb_hov, 0.0, 1.0);
    float effR = pb_r * mix(1.0 + 0.03 * hov, 0.96, press);

    vec2 center = vec2(pb_x, pb_y);
    vec2 lp = px - center;
    float dist = length(lp);
    float d = dist - effR;
    vec2 grad = (dist > 0.001) ? (lp / dist) : vec2(0.0, -1.0);

    float wellRange = 14.0 * dpi;
    if (d > wellRange) return baseCol;

    float opK = clamp(u_glass_opacity, 0.15, 1.0);
    float opT = clamp((opK - 0.15) / 0.85, 0.0, 1.0);
    float refrK = clamp(u_refract_str, 0.0, 2.0);
    float emb01 = clamp(u_blur_str / 1.8, 0.0, 1.0);
    float embMix = smoothstep(0.0, 0.5, emb01);
    float embEff = emb01 * embMix;

    vec3 outCol = baseCol;

    // 1. Sculpted outer well + soft cast shadow recessed into the dock surface
    if (d > -0.8 * dpi) {
        vec2 shPos = lp - vec2(1.2, 2.5) * dpi * (1.0 - 0.55 * press);
        float dSh = length(shPos) - effR;
        float dropSh = exp(-max(dSh, 0.0) / (5.8 * dpi)) * smoothstep(-0.8 * dpi, 1.8 * dpi, d);
        float aoTight = exp(-max(d, 0.0) / (2.2 * dpi));
        float wellSh = (dropSh * mix(0.20, 0.32, opT) + aoTight * mix(0.14, 0.24, press)) * pb_a;
        outCol *= (1.0 - clamp(wellSh, 0.0, 0.48));

        // Catchlight on the lower-right lip of the recessed socket for crisp bevel depth
        float lipRing = exp(-pow((d - 1.5 * dpi) / (1.25 * dpi), 2.0));
        float lipBR = pow(clamp(dot(grad, vec2(0.622, 0.783)), 0.0, 1.0), 1.5);
        float lipTL = pow(clamp(dot(grad, vec2(-0.622, -0.783)), 0.0, 1.0), 1.5);
        outCol += vec3(0.94, 0.98, 1.0) * lipRing * lipBR * (0.18 + 0.10 * hov) * pb_a;
        outCol *= (1.0 - lipRing * lipTL * 0.11 * pb_a);
    }

    float mask = smoothstep(0.9 * dpi, -0.65 * dpi, d) * pb_a;
    if (mask < 0.002) return outCol;

    // 2. Convex spherical lens normal (flattens / dimples smoothly when pressed)
    float rN = clamp(dist / max(effR, 1.0), 0.0, 1.0);
    float rN2 = rN * rN;
    float hDome = pow(max(1.0 - rN2 * rN, 0.0005), 0.3333);
    float edgeCurv = rN2 / max(hDome * hDome, 0.14);
    float relief = mix(1.0, -0.60, press);
    float nStr = (0.36 + 1.45 * edgeCurv) * max(refrK, 0.35) * relief;
    vec3 N = normalize(vec3(grad * nStr, 1.0));
    vec3 V = vec3(0.0, 0.0, -1.0);

    // 3. Snell refraction + spherical magnification + rim RGB dispersion
    float dispScale = clamp(max(refrK, 0.30), 0.0, 2.0);
    float iorG = mix(1.0, 1.54, clamp(dispScale * 0.65 + 0.35, 0.0, 1.0));
    float iorSpread = 0.14 * dispScale;
    vec3 rR = refract(V, N, 1.0 / max(1.02, iorG - iorSpread));
    vec3 rG = refract(V, N, 1.0 / max(1.02, iorG));
    vec3 rB = refract(V, N, 1.0 / max(1.02, iorG + iorSpread));

    float lensThick = 76.0 * dpi * (0.35 + 0.65 * hDome) * max(refrK, 0.35);
    float magK = mix(-0.085, 0.055, press) * max(refrK, 0.40);
    vec2 domeMag = lp * magK * (1.0 - 0.35 * rN2) * invSize;

    vec2 offR = (rR.xy / max(-rR.z, 0.20)) * lensThick * invSize - domeMag * 0.95;
    vec2 offG = (rG.xy / max(-rG.z, 0.20)) * lensThick * invSize - domeMag;
    vec2 offB = (rB.xy / max(-rB.z, 0.20)) * lensThick * invSize - domeMag * 1.05;

    float rimK = pow(rN, 3.0);
    vec2 prismKick = grad * (4.8 * dpi * rimK * max(refrK, 0.30)) * invSize;
    offR -= prismKick;
    offB += prismKick;

    // Preserve unified translucent Liquid Glass clarity (sampled from crisp LG_SCENE, never muddied)
    float rimFade = smoothstep(0.0, 7.0 * dpi, -d);
    float embMask = embEff * rimFade * 0.55;
    const float PB_FROST = 0.0;
    vec3 refracted = vec3(
        sampleGlass(uv - offR, PB_FROST, embMask, invSize, dpi, refrK).r,
        sampleGlass(uv - offG, PB_FROST, embMask, invSize, dpi, refrK).g,
        sampleGlass(uv - offB, PB_FROST, embMask, invSize, dpi, refrK).b
    );
    // The dome is the next pane in the same optical stack (the dock is drawn
    // before it).  Keep the lower composite and pass the dome's refraction
    // delta through the accumulated body transmittance.  The untouched path
    // when no pane lies below keeps the standalone button identical.
    if (throughGlass < 1.0) {
        refracted = baseCol + throughGlass * (refracted - rawCol);
    }

    vec3 btnCol = adjustSat(refracted, 1.0 + 0.18 * clamp(refrK, 0.0, 1.4));

    // Unified smoked midnight sapphire transparency matching all other glass panels (no flat blue fill)
    float localLuma = dot(LG_BLUR_SOFT_tex(clamp(uv - offG, vec2(0.01), vec2(0.99))).rgb, vec3(0.2126, 0.7152, 0.0722));
    float baseTint = mix(0.06, 0.78, opT) + 0.045 * smoothstep(0.24, 0.80, localLuma) * opK;
    float clearCore = 1.0 - 0.28 * (1.0 - rN2);
    float glassTint = clamp(baseTint * clearCore * 0.82, 0.04, 0.76);
    btnCol = mix(btnCol, vec3(0.055, 0.078, 0.135), glassTint);

    // 4. Strong 3D relief shading (upper-left convex crown glow + lower-right dome shadow + internal wall)
    float tiltDir = clamp(dot(lp / max(effR, 1.0), vec2(-0.56, -0.83)), -1.0, 1.0);
    float reliefShade = tiltDir * mix(1.0, -0.75, press);
    float reliefDim = 1.0 - clamp(-reliefShade, 0.0, 1.0) * 0.22;
    btnCol *= reliefDim;
    btnCol += vec3(0.92, 0.96, 1.0) * (max(reliefShade, 0.0) * 0.075 + 0.03 * hov);

    // Dark internal total-reflection bevel ring just inside perimeter (softer crystal thickness cue)
    float innerGrooveDist = (-d / dpi) - 2.6;
    float grooveDim = 1.0 - exp(-innerGrooveDist * innerGrooveDist * 0.34) * mix(0.11, 0.07, press);
    btnCol *= grooveDim;
    float paneTransmit = (1.0 - glassTint) * reliefDim * grooveDim;
    throughGlass *= 1.0 - mask * (1.0 - paneTransmit);

    // Upper-left sculpted spherical crescent specular highlight
    vec3 L_tl = normalize(vec3(-0.46, -0.72, 0.52));
    float ndl = clamp(dot(N, L_tl), 0.0, 1.0);
    float n2 = ndl * ndl;
    float n4 = n2 * n2;
    float domeSpecBroad = n4 * n2 * mix(0.25, 0.09, press) * (1.0 + 0.25 * hov);
    float domeSpecSharp = n4 * n4 * n4 * mix(0.42, 0.14, press);
    btnCol += vec3(0.97, 0.99, 1.0) * (domeSpecBroad + domeSpecSharp);

    // Lower-right transmitted caustic arc (light focused through curved upper lens face)
    float causticArc = exp(-pow(((-d / dpi) - 4.4) / 2.1, 2.0));
    float causticSide = pow(clamp(dot(grad, vec2(0.60, 0.80)), 0.0, 1.0), 1.6);
    btnCol += vec3(0.88, 0.96, 1.0) * causticArc * causticSide * mix(0.36, 0.14, press) * (0.65 + 0.35 * clamp(refrK, 0.0, 1.5));

    // Crisp Fresnel rim & diagonal Apple crystal edge highlights (flips highlight weight on press)
    float fresnel = pow(1.0 - clamp(N.z, 0.0, 1.0), 2.0);
    btnCol += vec3(0.93, 0.98, 1.0) * fresnel * (0.30 + 0.12 * hov) * mix(1.0, 0.55, press);

    float rDist = (d + 0.55 * dpi) / (0.85 * dpi);
    float rimLine = exp(-rDist * rDist);
    float sTL = clamp(dot(grad, vec2(-0.622, -0.783)), 0.0, 1.0);
    float sBR = clamp(dot(grad, vec2( 0.622,  0.783)), 0.0, 1.0);
    float rimTop = mix(0.98, 0.32, press);
    float rimBot = mix(0.60, 0.92, press);
    float rimI = 0.22 + rimTop * (sTL * sTL) + rimBot * (sBR * sBR);
    btnCol += vec3(0.97, 0.99, 1.0) * rimLine * rimI * (0.58 + 0.18 * clamp(refrK, 0.0, 1.5) + 0.16 * hov);

    if (u_mx > -500.0) {
        float mDist = length(px - vec2(u_mx, u_my)) / dpi;
        if (mDist < 120.0) {
            float mGlow = exp(-mDist * 0.022);
            btnCol += vec3(0.88, 0.95, 1.0) * (mGlow * 0.07 + mGlow * rimLine * 0.35);
        }
    }

    return mix(outCol, clamp(btnCol, 0.0, 1.0), mask);
}

vec4 hook() {
    vec2 uv = LG_SCENE_pos;
    vec2 px = uv * LG_SCENE_size;
    vec2 invSize = LG_SCENE_pt;
    vec3 rawCol = LG_SCENE_tex(uv).rgb;
    vec3 col = rawCol;
    float throughGlass = 1.0;

    float totalA = s0_a + s1_a + s2_a + s3_a + s4_a + s5_a + s6_a + s7_a + s8_a + s9_a + s10_a + pb_a;
    if (totalA < 0.002) {
        return vec4(col, 1.0);
    }

    float dpi = clamp(u_dpi, 0.75, 2.5);
    float pad = 38.0 * dpi;
    float opT_g = clamp((clamp(u_glass_opacity, 0.15, 1.0) - 0.15) / 0.85, 0.0, 1.0);
    float popVeil = 0.04 + 0.28 * opT_g;

    // Layer A: Top bar capsules (Slot 1 & Slot 2)
    bool in1 = (s1_a > 0.004 && s1_w > 1.0 && s1_h > 1.0 && inAABB(px, s1_x, s1_y, s1_w, s1_h, pad));
    bool in2 = (s2_a > 0.004 && s2_w > 1.0 && s2_h > 1.0 && inAABB(px, s2_x, s2_y, s2_w, s2_h, pad));
    if (in1 || in2) {
        vec2 lp1 = px - vec2(s1_x + s1_w * 0.5, s1_y + s1_h * 0.5);
        vec2 hs1 = vec2(s1_w * 0.5, s1_h * 0.5);
        vec2 lp2 = px - vec2(s2_x + s2_w * 0.5, s2_y + s2_h * 0.5);
        vec2 hs2 = vec2(s2_w * 0.5, s2_h * 0.5);
        if (in1 && in2) {
            vec3 dg1 = sdRoundBoxGradFast(lp1, hs1, s1_r);
            vec3 dg2 = sdRoundBoxGradFast(lp2, hs2, s2_r);
            float dm = sminPoly(dg1.x, dg2.x, u_smin_k * dpi);
            bool pick1 = (dg1.x < dg2.x);
            col = evalAppleLiquidGlass(col, px, uv, invSize, pick1 ? lp1 : lp2, pick1 ? hs1 : hs2, dm, pick1 ? dg1.yz : dg2.yz, pick1 ? s1_a : s2_a, dpi, true, 0.0, rawCol, throughGlass);
        } else if (in1) {
            vec3 dg = sdRoundBoxGradFast(lp1, hs1, s1_r);
            col = evalAppleLiquidGlass(col, px, uv, invSize, lp1, hs1, dg.x, dg.yz, s1_a, dpi, true, 0.0, rawCol, throughGlass);
        } else {
            vec3 dg = sdRoundBoxGradFast(lp2, hs2, s2_r);
            col = evalAppleLiquidGlass(col, px, uv, invSize, lp2, hs2, dg.x, dg.yz, s2_a, dpi, true, 0.0, rawCol, throughGlass);
        }
    }

    // Layer B: Bottom floating dock (Slot 0) & Welcome / Stage card (Slot 7)
    if (s0_a > 0.004 && s0_w > 1.0 && s0_h > 1.0 && inAABB(px, s0_x, s0_y, s0_w, s0_h, pad)) {
        vec2 lp = px - vec2(s0_x + s0_w * 0.5, s0_y + s0_h * 0.5);
        vec2 hs = vec2(s0_w * 0.5, s0_h * 0.5);
        vec3 dg = sdRoundBoxGradFast(lp, hs, s0_r);
        col = evalAppleLiquidGlass(col, px, uv, invSize, lp, hs, dg.x, dg.yz, s0_a, dpi, true, 0.0, rawCol, throughGlass);
    }
    if (pb_a > 0.004 && pb_r > 2.0 && inAABB(px, pb_x - pb_r, pb_y - pb_r, pb_r * 2.0, pb_r * 2.0, 18.0 * dpi)) {
        col = evalPlayGlassButton(col, px, uv, invSize, dpi, rawCol, throughGlass);
    }
    if (s7_a > 0.004 && s7_w > 1.0 && s7_h > 1.0 && inAABB(px, s7_x, s7_y, s7_w, s7_h, pad)) {
        vec2 lp = px - vec2(s7_x + s7_w * 0.5, s7_y + s7_h * 0.5);
        vec2 hs = vec2(s7_w * 0.5, s7_h * 0.5);
        vec3 dg = sdRoundBoxGradFast(lp, hs, s7_r);
        col = evalAppleLiquidGlass(col, px, uv, invSize, lp, hs, dg.x, dg.yz, s7_a, dpi, true, 0.0, rawCol, throughGlass);
    }

    // Layer C: Right floating Liquid Glass drawer (Slot 3)
    if (s3_a > 0.004 && s3_w > 1.0 && s3_h > 1.0 && inAABB(px, s3_x, s3_y, s3_w, s3_h, pad)) {
        vec2 lp = px - vec2(s3_x + s3_w * 0.5, s3_y + s3_h * 0.5);
        vec2 hs = vec2(s3_w * 0.5, s3_h * 0.5);
        vec3 dg = sdRoundBoxGradFast(lp, hs, s3_r);
        col = evalAppleLiquidGlass(col, px, uv, invSize, lp, hs, dg.x, dg.yz, s3_a, dpi, true, 0.0, rawCol, throughGlass);
    }

    // Layer D: Seekbar thumbnail preview glass frame (Slot 6)
    if (s6_a > 0.004 && s6_w > 1.0 && s6_h > 1.0 && inAABB(px, s6_x, s6_y, s6_w, s6_h, pad)) {
        vec2 lp = px - vec2(s6_x + s6_w * 0.5, s6_y + s6_h * 0.5);
        vec2 hs = vec2(s6_w * 0.5, s6_h * 0.5);
        vec3 dg = sdRoundBoxGradFast(lp, hs, s6_r);
        col = evalAppleLiquidGlass(col, px, uv, invSize, lp, hs, dg.x, dg.yz, s6_a, dpi, false, 0.0, rawCol, throughGlass);
    }

    // Layer E: Status toast / HUD capsule (Slot 4)
    if (s4_a > 0.004 && s4_w > 1.0 && s4_h > 1.0 && inAABB(px, s4_x, s4_y, s4_w, s4_h, pad)) {
        vec2 lp = px - vec2(s4_x + s4_w * 0.5, s4_y + s4_h * 0.5);
        vec2 hs = vec2(s4_w * 0.5, s4_h * 0.5);
        vec3 dg = sdRoundBoxGradFast(lp, hs, s4_r);
        col = evalAppleLiquidGlass(col, px, uv, invSize, lp, hs, dg.x, dg.yz, s4_a, dpi, false, 0.0, rawCol, throughGlass);
    }

    // Layer F: Right-click Liquid Glass context menu (Slot 5) + cascading submenus (Slots 9, 10)
    if (s5_a > 0.004 && s5_w > 1.0 && s5_h > 1.0 && inAABB(px, s5_x, s5_y, s5_w, s5_h, pad)) {
        vec2 lp = px - vec2(s5_x + s5_w * 0.5, s5_y + s5_h * 0.5);
        vec2 hs = vec2(s5_w * 0.5, s5_h * 0.5);
        vec3 dg = sdRoundBoxGradFast(lp, hs, s5_r);
        col = evalAppleLiquidGlass(col, px, uv, invSize, lp, hs, dg.x, dg.yz, s5_a, dpi, true, popVeil * s5_a, rawCol, throughGlass);
    }
    if (s9_a > 0.004 && s9_w > 1.0 && s9_h > 1.0 && inAABB(px, s9_x, s9_y, s9_w, s9_h, pad)) {
        vec2 lp = px - vec2(s9_x + s9_w * 0.5, s9_y + s9_h * 0.5);
        vec2 hs = vec2(s9_w * 0.5, s9_h * 0.5);
        vec3 dg = sdRoundBoxGradFast(lp, hs, s9_r);
        col = evalAppleLiquidGlass(col, px, uv, invSize, lp, hs, dg.x, dg.yz, s9_a, dpi, true, popVeil * s9_a, rawCol, throughGlass);
    }
    if (s10_a > 0.004 && s10_w > 1.0 && s10_h > 1.0 && inAABB(px, s10_x, s10_y, s10_w, s10_h, pad)) {
        vec2 lp = px - vec2(s10_x + s10_w * 0.5, s10_y + s10_h * 0.5);
        vec2 hs = vec2(s10_w * 0.5, s10_h * 0.5);
        vec3 dg = sdRoundBoxGradFast(lp, hs, s10_r);
        col = evalAppleLiquidGlass(col, px, uv, invSize, lp, hs, dg.x, dg.yz, s10_a, dpi, true, popVeil * s10_a, rawCol, throughGlass);
    }

    // Layer G: Topmost Hover Tooltip Liquid Glass Capsule (Slot 8 — exact ASS veil compensation)
    if (s8_a > 0.004 && s8_w > 1.0 && s8_h > 1.0 && inAABB(px, s8_x, s8_y, s8_w, s8_h, pad)) {
        vec2 lp = px - vec2(s8_x + s8_w * 0.5, s8_y + s8_h * 0.5);
        vec2 hs = vec2(s8_w * 0.5, s8_h * 0.5);
        vec3 dg = sdRoundBoxGradFast(lp, hs, s8_r);
        col = evalAppleLiquidGlass(col, px, uv, invSize, lp, hs, dg.x, dg.yz, s8_a, dpi, false, popVeil * s8_a, rawCol, throughGlass);
    }

    return vec4(col, 1.0);
}
