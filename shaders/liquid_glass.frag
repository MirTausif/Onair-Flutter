#include <flutter/runtime_effect.glsl>

// Real liquid glass (Ruposh reference videos 2026-12-28/29): NOT
// a frost blur. Centre sharp, rim refracts the backdrop the way
// a thick convex glass edge does, dispersion splits rim lines
// into colour fringes, one directional specular rim light.
// Engine sets uSize + uBackdrop; Dart sets uRect/uParams (device
// px): radius, bezel (glass thickness), displacement, saturation.
//
// Direction (Ruposh phone proof 2026-12-29 17:38, Cast
// screenshot: "reflection gula ekhono upside down hocche,
// search bar er reflection navigation bar e asche; jei button
// jei position e thakbe sei position er background soja hobe"):
// two faults stacked. (1) sampleAt flipped uv.y on GLES, but
// on this Impeller build the backdrop texture is already
// upright, so every surface sampled the mirror position
// across the screen's horizontal axis — the top search pill
// showed the bottom row's faces upside down, the bottom nav
// showed the top of the screen. No flip now: a surface reads
// the backdrop at its own position. (2) The rim sampled
// OUTWARD (+normal), pulling content from outside the body
// into the bezel. Now it samples INWARD (-normal): the bezel
// compresses the backdrop that is directly behind this
// surface, strongest at the rim, zero in the flat centre.
// Displacement is capped under the fold limit (see main) so
// the mapping stays monotonic — straight, never upside down.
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
  // No y-flip on any backend: phone proof above shows the
  // backdrop arrives upright; flipping mirrored every
  // surface to the opposite side of the screen, upside down.
  vec2 uv = clamp(px / uSize, 0.0, 1.0);
  return texture(uBackdrop, uv).rgb;
}

// Refracted sample, kept INSIDE the glass body (previous
// staged fix, Ruposh 2026-12-29: "one third ongsho kete
// jacche reflection er" — the bottom bezel band, ~22 of
// 62dp, painted flat black with a straight cut line). The
// inward rim sample already stays in the body; this smooth
// tanh limit is the guard that keeps it there on every
// surface (nav, bubble, pills, dropdown, manga chrome —
// all share this shader), so reflection/refraction runs
// the full height with no cut line.
vec3 sampleGlass(vec2 px, vec2 offset) {
  vec2 lo = uRect.xy + 1.0;
  vec2 hi = uRect.xy + uRect.zw - 1.0;
  vec2 room = vec2(
    offset.x > 0.0 ? hi.x - px.x : px.x - lo.x,
    offset.y > 0.0 ? hi.y - px.y : px.y - lo.y);
  vec2 a = abs(offset);
  float s = min(
    a.x > 0.001 ? room.x / a.x : 1e6,
    a.y > 0.001 ? room.y / a.y : 1e6);
  return sampleAt(px + offset * tanh(max(s, 0.0)));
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
  // Fold limit for the inward sample: along the inward axis
  // the sample position is s + disp*(1-s/bezel)^1.6, whose
  // slope stays positive (straight, no upside-down fold)
  // only while disp*1.6/bezel < 1. Cap disp at 0.34*bezel
  // so even the 1.30x red dispersion tap (0.44*bezel,
  // slope >= 1-0.71) never folds.
  float disp = min(uParams.z, bezel * 0.34);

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
  // rises at the rim (line compress, like thick glass) and is
  // exactly zero in the flat centre, so the middle stays
  // sharp — no fog. Exponent 1.6 with the disp cap above
  // keeps the sample mapping monotonic: straight backdrop,
  // compressed at the rim, never folded upside down.
  float t = clamp(-sd / bezel, 0.0, 1.0);
  float bend = pow(1.0 - t, 1.6);
  // Slight magnification through the whole lens: sample a hair
  // toward the centre so the backdrop reads a touch larger,
  // fading out at the rim where refraction takes over.
  vec2 magnify = -p * 0.035 * smoothstep(0.0, 1.0, t);
  // INWARD: the bezel shows this surface's own backdrop,
  // compressed — not content from outside the body.
  vec2 offset = -normal * disp * bend + magnify;

  // Dispersion: R/G/B refract by different amounts, wide enough
  // to actually see on a sharp backdrop line at the rim.
  vec3 col;
  col.r = sampleGlass(px, offset * 1.30).r;
  col.g = sampleGlass(px, offset).g;
  col.b = sampleGlass(px, offset * 0.70).b;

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
