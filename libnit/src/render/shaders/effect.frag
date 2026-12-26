#version 450
#extension GL_EXT_buffer_reference : require

layout(buffer_reference, std430, buffer_reference_align = 16) readonly buffer Effect {
    vec4 bounds;
    vec4 style;
};

layout(push_constant) uniform Params {
    layout(offset = 40) Effect effect;
};

layout(set = 0, binding = 0) uniform sampler2D pixels;
layout(location = 0) in vec2 uv;
layout(location = 0) out vec4 color;

void main() {
    vec4 rect = effect.bounds;
    vec2 halfSize = rect.zw * 0.5;
    float radius = min(effect.style.y, min(halfSize.x, halfSize.y));
    vec2 edges = abs(gl_FragCoord.xy - rect.xy - halfSize) - halfSize + radius;
    float distance = length(max(edges, vec2(0))) + min(max(edges.x, edges.y), 0.0) - radius;
    float coverage = radius > 0.0 ? clamp(0.5 - distance, 0.0, 1.0) : 1.0;
    color = texture(pixels, uv) * (effect.style.x * coverage);
}
