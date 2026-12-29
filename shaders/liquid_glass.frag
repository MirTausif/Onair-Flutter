#include <flutter/runtime_effect.glsl>

// Real liquid glass (Ruposh reference videos 2026-12-28/29): NOT
// a frost blur. Centre sharp, rim refracts the backdrop the way
// a thick convex glass edge does, dispersion splits rim lines
// into colour fringes, one directional specular rim light.
// Engine sets uSize + uBackdrop; Dart sets uRect/uParams (device
// px): radius, bezel (glass thickness), displacement, saturation.
//
// Direction (Ruposh 2026-12-29: "reflection ulta hocche, soja
// korte hobe"): the old shader sampled INWARD (-normal), so the
// backdrop appeared pushed OUTWARD past the rim — a mirrored,
// split reflection. A real convex glass edge shows what sits
// just OUTSIDE the rim, compressed into the bezel band, so the
// sample point moves OUTWARD (+normal), strongest at the rim,
// zero in the flat centre.
uniform vec2 uSize;
uniform vec4 uRect;   // x, y, w, h of the glass body, device px
uniform vec4 uParams; // radius, bezel, displacement, saturation
uniform sampler2D uBackdrop;

out vec4 fragColor;

float sdRoundRect(vec2 p, vec2 halfSize, float r) {
  vec2 q = abs(p) - halfSize + r;
  return length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - r;
}

vec3 sampleAt(vec2 px) {
  vec2 uv = clamp(px / uSize, 0.0, 1.0);
  #ifdef IMPELLER_TARGET_OPENGLES
    uv.y = 1.0 - uv.y;
  #endif
  return texture(uBackdrop, uv).rgb;
}

void main() {
  vec2 px = FlutterFragCoord().xy;
  vec2 centre = uRect.xy + uRect.zw * 0.5;
  vec2 halfSize = uRect.zw * 0.5;
  float radius = min(uParams.x, min(halfSize.x, halfSize.y));
  // Bezel = glass thickness for this surface (Dart sizes it per
  // surface). Cap it so opposite bands never meet in the middle
  // of a short bar; displacement stays under the fold limit so
  // the rim compresses like a lens instead of doubling.
  float bezel = max(min(uParams.y, min(halfSize.x, halfSize.y) * 0.8), 1.0);
  float disp = min(uParams.z, bezel * 0.62);

  vec2 p = px - centre;
  float sd = sdRoundRect(p, halfSize, radius);

  // SDF gradient = outward surface normal of the rim.
  float e = 1.5;
  vec2 grad = vec2(
    sdRoundRect(p + vec2(e, 0.0), halfSize, radius) -
      sdRoundRect(p - vec2(e, 0.0), halfSize, radius),
    sdRoundRect(p + vec2(0.0, e), halfSize, radius) -
      sdRoundRect(p - vec2(0.0, e), halfSize, radius));
  vec2 normal = grad / max(length(grad), 0.001);

  // 0 at the rim, 1 deep inside. Convex-lens profile: the bend
  // rises steeply at the rim (line compress + slight fold, like
  // thick glass) and is exactly zero in the flat centre, so the
  // middle stays sharp — no fog.
  float t = clamp(-sd / bezel, 0.0, 1.0);
  float bend = pow(1.0 - t, 2.4);
  // Slight magnification through the whole lens: sample a hair
  // toward the centre so the backdrop reads a touch larger,
  // fading out at the rim where refraction takes over.
  vec2 magnify = -p * 0.035 * smoothstep(0.0, 1.0, t);
  vec2 offset = normal * disp * bend + magnify;

  // Dispersion: R/G/B refract by different amounts, wide enough
  // to actually see on a sharp backdrop line at the rim.
  vec3 col;
  col.r = sampleAt(px + offset * 1.30).r;
  col.g = sampleAt(px + offset).g;
  col.b = sampleAt(px + offset * 0.70).b;

  // Near-natural colour: no neon saturation, no brightness lift.
  float lum = dot(col, vec3(0.299, 0.587, 0.114));
  col = mix(vec3(lum), col, uParams.w);

  // Specular rim: a real band (bezel-relative, not 2px), lit
  // from the top-left so one side glows and the opposite side
  // nearly vanishes — that asymmetry is the round-glass read.
  // A fainter counter-glint bottom-right, plus a soft inner
  // glow just inside the lit rim. No painted colour hairlines:
  // the only colour split is the dispersion above.
  float rimBand = smoothstep(bezel * 0.30, 0.0, abs(sd + bezel * 0.05));
  float facing = clamp(dot(normal, normalize(vec2(-0.55, -0.84))), 0.0, 1.0);
  float back = clamp(dot(normal, normalize(vec2(0.55, 0.84))), 0.0, 1.0);
  float spec = rimBand * (0.06 + 0.94 * facing * facing);
  float innerGlow = smoothstep(bezel * 0.9, 0.0, -sd) * 0.16 * facing;
  col += vec3(spec * 0.55 + rimBand * back * back * 0.14 + innerGlow);

  fragColor = vec4(col, 1.0);
}
