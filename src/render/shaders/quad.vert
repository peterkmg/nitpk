#version 450

layout(push_constant) uniform Quad {
    vec2 origin;
    vec2 extent;
};

layout(location = 0) out vec2 uv;

void main() {
    uv = vec2(gl_VertexIndex & 1, gl_VertexIndex >> 1);
    gl_Position = vec4(origin + uv * extent, 0.0, 1.0);
}
