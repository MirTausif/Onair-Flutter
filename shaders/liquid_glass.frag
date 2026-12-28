#include <flutter/runtime_effect.glsl>

// Real liquid glass (Ruposh reference videos 2026-12-28): NOT a
// frost blur. The centre stays sharp, the rim bends the backdrop
// (refraction), splits it into colour fringes (dispersion) and
// catches a directional specular rim light. Engine sets uSize +
// uBackdrop; Dart sets uRect/uParams in device px.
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
  // Short bars (nav): top and bottom bands must never meet in the
  // middle, and the bend must stay below the fold-over limit, or
  // the backdrop shows twice (split reflection).
  float bezel = max(min(uParams.y, min(radius, min(halfSize.x, halfSize.y) * 0.65)), 1.0);
  float disp = min(uParams.z, bezel * 0.40);

  vec2 p = px - centre;
  float sd = sdRoundRect(p, halfSize, radius);

  // SDF gradient = surface normal direction of the rim.
  float e = 1.5;
  vec2 grad = vec2(
    sdRoundRect(p + vec2(e, 0.0), halfSize, radius) -
      sdRoundRect(p - vec2(e, 0.0), halfSize, radius),
    sdRoundRect(p + vec2(0.0, e), halfSize, radius) -
      sdRoundRect(p - vec2(0.0, e), halfSize, radius));
  vec2 normal = grad / max(length(grad), 0.001);

  // 0 at the rim, 1 deep inside. Refraction is strongest in the
  // bezel band and zero in the flat centre (sharp, like the
  // videos), with a convex-lens profile.
  float t = clamp(-sd / bezel, 0.0, 1.0);
  float bend = pow(1.0 - t, 2.0);
  vec2 offset = -normal * disp * bend;

  // Dispersion: R/G/B bend by slightly different amounts, so
  // backdrop lines split into colour fringes at the rim.
  vec3 col;
  col.r = sampleAt(px + offset * 1.10).r;
  col.g = sampleAt(px + offset).g;
  col.b = sampleAt(px + offset * 0.90).b;

  // Saturation + slight lift so colour stays alive through glass.
  float lum = dot(col, vec3(0.299, 0.587, 0.114));
  col = mix(vec3(lum), col, uParams.w);
  col *= 1.04;

  // Specular rim: sharp band at the edge, lit from top-left,
  // plus a soft inner glow just inside the rim.
  float rimBand = smoothstep(2.2, 0.0, abs(sd + 1.0));
  float facing = clamp(dot(normal, normalize(vec2(-0.55, -0.84))), 0.0, 1.0);
  float spec = rimBand * (0.25 + 0.75 * facing * facing);
  float innerGlow = smoothstep(bezel, 0.0, -sd) * 0.10 *
      clamp(dot(normal, normalize(vec2(0.4, 0.9))), 0.0, 1.0);
  // Second, softer glint on the opposite corner + thin colour
  // edge (cool top-left, warm bottom-right) like real glass.
  float back = clamp(dot(normal, normalize(vec2(0.55, 0.84))), 0.0, 1.0);
  float edge = smoothstep(4.5 , 1.0, -sd) * step(sd, 0.0);
  col += vec3(spec * 0.85 + innerGlow + rimBand * back * back * 0.45);
  col += edge * (vec3(0.02, 0.06, 0.11) * facing + vec3(0.10, 0.04, 0.02) * back);

  fragColor = vec4(col, 1.0);
}
