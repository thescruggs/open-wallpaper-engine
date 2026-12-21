// SPDX-License-Identifier: GPL-3.0-or-later
// Barrel distortion for the tube's text: straight rows bow outwards in the
// middle, like an image on bulged CRT glass. Build barrel.frag.qsb with:
//   qsb --qt6 -o barrel.frag.qsb barrel.frag
#version 440

layout(location = 0) in vec2 qt_TexCoord0;
layout(location = 0) out vec4 fragColor;

layout(std140, binding = 0) uniform buf {
    mat4 qt_Matrix;
    float qt_Opacity;
    float curvature;
};
layout(binding = 1) uniform sampler2D source;

void main()
{
    vec2 p = qt_TexCoord0 * 2.0 - 1.0;
    // The edge midpoints stay put; the corners are pulled in.
    vec2 q = vec2(p.x * (1.0 + curvature * p.y * p.y), p.y * (1.0 + curvature * p.x * p.x));
    vec2 uv = q * 0.5 + 0.5;
    vec4 c = texture(source, uv);
    if (uv.x < 0.0 || uv.y < 0.0 || uv.x > 1.0 || uv.y > 1.0)
        c = vec4(0.0);
    fragColor = c * qt_Opacity;
}
