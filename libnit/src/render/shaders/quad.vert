#version 450

layout(push_constant) uniform Quad {
    vec2 origin;
    vec2 extent;
    vec2 source;
    vec2 span;
    float transform;
};

layout(location = 0) out vec2 uv;

void main() {
    vec2 pos = vec2(gl_VertexIndex & 1, gl_VertexIndex >> 1);
    gl_Position = vec4(origin + pos * extent, 0.0, 1.0);

    // map surface coordinates to the pre-transformed client buffer
    pos = source + pos * span;
    int t = int(transform);
    if (t >= 4) pos.x = 1.0 - pos.x;
    switch (t & 3) {
        case 1:
        uv = vec2(pos.y, 1.0 - pos.x);
        break;
        case 2:
        uv = 1.0 - pos;
        break;
        case 3:
        uv = vec2(1.0 - pos.y, pos.x);
        break;
        default:
        uv = pos;
    }
}
