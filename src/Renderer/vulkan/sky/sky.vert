#version 460 core

layout(location = 0) out vec2 out_ndc;

void main() {
    out_ndc = vec2((gl_VertexIndex << 1) & 2, gl_VertexIndex & 2) * 2.0f - 1.0f;
    gl_Position = vec4(out_ndc, 0.0f, 1.0f);
}
