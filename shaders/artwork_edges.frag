#include <flutter/runtime_effect.glsl>

uniform vec2 uSize;
out vec4 fragColor;

void main() {
  vec2 position = FlutterFragCoord().xy / uSize;
  // 与原来的两层线性遮罩相同，横向和纵向的透明度相乘。
  vec2 edges = clamp(min(position, vec2(1.0) - position) / 0.13, 0.0, 1.0);
  fragColor = vec4(edges.x * edges.y);
}
