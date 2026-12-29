#!/usr/bin/env python3
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
"""Headless GLES feature scene matrix checked by glReadPixels.

Shares the GBM/EGL/DRM device selection of gles_readback.py (msm render node,
or the msm-kms card node with the Adreno EGL on the KGSL path). Each scene is
rendered into a 64x64 RGBA8 texture framebuffer and verified against pixels
computed analytically from the scene definition, never against a recorded
image. One result line per scene:
  scene <name> PASS|FAIL|SKIP <detail>
ES3-only scenes SKIP when the context is below ES 3.0, a scene whose GL entry
point or capability is absent SKIPs, a GL error or pixel mismatch FAILs.
Exit status: 0 no scene failed and one passed, 1 failure, 2 nothing could run.
"""

import argparse
import ctypes
import os
import re
import struct
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import gles_readback as base  # noqa: E402

Failure, Unavailable = base.Failure, base.Unavailable
SIZE = 64

TYPES = {
    "v": None, "u": ctypes.c_uint, "i": ctypes.c_int, "f": ctypes.c_float,
    "p": ctypes.c_void_p, "s": ctypes.c_char_p, "z": ctypes.c_ssize_t,
    "U": ctypes.POINTER(ctypes.c_uint), "I": ctypes.POINTER(ctypes.c_int),
    "F": ctypes.POINTER(ctypes.c_float), "S": ctypes.POINTER(ctypes.c_char_p),
    "B": ctypes.c_ubyte,
}
# name: (return, arguments), one letter per type in TYPES.
GL_TABLE = {
    "GetString": ("s", "u"), "GetError": ("u", ""),
    "CreateShader": ("u", "u"), "ShaderSource": ("v", "uiSI"),
    "CompileShader": ("v", "u"), "GetShaderiv": ("v", "uuI"),
    "GetShaderInfoLog": ("v", "uiIp"), "DeleteShader": ("v", "u"),
    "CreateProgram": ("u", ""), "AttachShader": ("v", "uu"),
    "BindAttribLocation": ("v", "uus"), "LinkProgram": ("v", "u"),
    "GetProgramiv": ("v", "uuI"), "GetProgramInfoLog": ("v", "uiIp"),
    "UseProgram": ("v", "u"), "DeleteProgram": ("v", "u"),
    "GetUniformLocation": ("i", "us"), "Uniform1i": ("v", "ii"),
    "Uniform1f": ("v", "if"), "Uniform2f": ("v", "iff"),
    "Uniform3f": ("v", "ifff"), "Uniform4f": ("v", "iffff"),
    "GenTextures": ("v", "iU"), "DeleteTextures": ("v", "iU"),
    "BindTexture": ("v", "uu"), "ActiveTexture": ("v", "u"),
    "TexImage2D": ("v", "uiiiiiuup"), "TexImage3D": ("v", "uiiiiiiuup"),
    "TexParameteri": ("v", "uui"), "GenerateMipmap": ("v", "u"),
    "GenFramebuffers": ("v", "iU"), "DeleteFramebuffers": ("v", "iU"),
    "BindFramebuffer": ("v", "uu"), "FramebufferTexture2D": ("v", "uuuui"),
    "CheckFramebufferStatus": ("u", "u"),
    "GenRenderbuffers": ("v", "iU"), "DeleteRenderbuffers": ("v", "iU"),
    "BindRenderbuffer": ("v", "uu"), "RenderbufferStorage": ("v", "uuii"),
    "FramebufferRenderbuffer": ("v", "uuuu"),
    "GenBuffers": ("v", "iU"), "DeleteBuffers": ("v", "iU"),
    "BindBuffer": ("v", "uu"), "BufferData": ("v", "uzpu"),
    "BufferSubData": ("v", "uzzp"),
    "Viewport": ("v", "iiii"), "ClearColor": ("v", "ffff"), "Clear": ("v", "u"),
    "ClearDepthf": ("v", "f"), "Enable": ("v", "u"), "Disable": ("v", "u"),
    "DepthFunc": ("v", "u"), "PixelStorei": ("v", "ui"),
    "VertexAttribPointer": ("v", "uiuBip"),
    "EnableVertexAttribArray": ("v", "u"),
    "DisableVertexAttribArray": ("v", "u"),
    "DrawArrays": ("v", "uii"), "DrawElements": ("v", "uiup"),
    "Finish": ("v", ""), "ReadPixels": ("v", "iiiiuup"),
    "GetFloatv": ("v", "uF"), "GetIntegerv": ("v", "uI"),
    # ES 3.0 entry points.
    "DrawBuffers": ("v", "iU"), "ReadBuffer": ("v", "u"),
    "DrawArraysInstanced": ("v", "uiii"),
    "TransformFeedbackVaryings": ("v", "uiSu"),
    "BeginTransformFeedback": ("v", "u"), "EndTransformFeedback": ("v", ""),
    "BindBufferBase": ("v", "uuu"), "MapBufferRange": ("p", "uzzu"),
    "UnmapBuffer": ("u", "u"),
}

GL_TEXTURE_2D, GL_TEXTURE_3D, GL_TEXTURE_CUBE_MAP = 0x0DE1, 0x806F, 0x8513
GL_CUBE_FACE0 = 0x8515
GL_RGBA, GL_UNSIGNED_BYTE, GL_FLOAT, GL_UNSIGNED_SHORT = 0x1908, 0x1401, 0x1406, 0x1403
GL_NEAREST, GL_LINEAR = 0x2600, 0x2601
GL_NEAREST_MIPMAP_NEAREST = 0x2700
GL_MAG, GL_MIN = 0x2800, 0x2801
GL_WRAP_S, GL_WRAP_T = 0x2802, 0x2803
GL_REPEAT, GL_CLAMP_TO_EDGE, GL_MIRRORED_REPEAT = 0x2901, 0x812F, 0x8370
GL_FRAMEBUFFER, GL_RENDERBUFFER = 0x8D40, 0x8D41
GL_COLOR0 = 0x8CE0
GL_DEPTH_ATTACHMENT, GL_DEPTH16 = 0x8D00, 0x81A5
GL_COMPLETE = 0x8CD5
GL_DEPTH_TEST, GL_LESS = 0x0B71, 0x0201
GL_COLOR_BUFFER_BIT, GL_DEPTH_BUFFER_BIT = 0x4000, 0x0100
GL_TRIANGLES, GL_TRIANGLE_STRIP, GL_POINTS = 4, 5, 0
GL_ARRAY_BUFFER, GL_ELEMENT_ARRAY_BUFFER, GL_STATIC_DRAW = 0x8892, 0x8893, 0x88E4
GL_TEXTURE0 = 0x84C0
GL_SRGB8_ALPHA8 = 0x8C43
GL_TF_BUFFER, GL_TF_SEPARATE, GL_DISCARD = 0x8C8E, 0x8C8D, 0x8C89
GL_VS_TEXTURES, GL_MAX_DRAW_BUFFERS, GL_POINT_RANGE = 0x8B4C, 0x8824, 0x846D
VS_QUAD = "attribute vec4 pos; void main() { gl_Position = pos; }\n"
FS_UNIFORM = ("precision mediump float; uniform vec4 color;\n"
              "void main() { gl_FragColor = color; }\n")
ES3 = "#version 300 es\nprecision mediump float; precision mediump sampler3D;\n"
QUAD = [-1.0, -1.0, 1.0, -1.0, -1.0, 1.0, 1.0, 1.0]


class Skip(Exception):
    """A scene prerequisite is absent."""


class Api:
    """Lazily bound GLES entry points, an absent symbol is Unavailable."""

    def __init__(self, lib):
        self.lib = lib
        self.bound = {}

    def __getattr__(self, name):
        if name not in GL_TABLE:
            raise AttributeError(name)
        if name not in self.bound:
            ret, args = GL_TABLE[name]
            self.bound[name] = base.bind(self.lib, "gl" + name, TYPES[ret],
                                         [TYPES[a] for a in args])
        return self.bound[name]


def srgb_encode(linear):
    if linear <= 0.0031308:
        return 12.92 * linear
    return 1.055 * linear ** (1 / 2.4) - 0.055


def srgb_decode(encoded):
    if encoded <= 0.04045:
        return encoded / 12.92
    return ((encoded + 0.055) / 1.055) ** 2.4


def farray(values):
    return (ctypes.c_float * len(values))(*values)


def bytes_ptr(data):
    buf = ctypes.create_string_buffer(bytes(data), len(data))
    return buf


class Ctx:
    def __init__(self, gl, es_major):
        self.gl, self.es = gl, es_major
        self.keep, self.programs, self.textures = [], [], []
        self.buffers, self.fbos, self.rbs = [], [], []
        self.target = self.make_target()

    def need_es3(self):
        if self.es < 3:
            raise Skip("needs an OpenGL ES 3.0 context, have ES %d" % self.es)

    def gen(self, kind):
        value = ctypes.c_uint()
        getattr(self.gl, "Gen" + kind)(1, ctypes.byref(value))
        return value.value

    def make_target(self):
        gl = self.gl
        texture = self.gen("Textures")
        gl.BindTexture(GL_TEXTURE_2D, texture)
        gl.TexParameteri(GL_TEXTURE_2D, GL_MIN, GL_NEAREST)
        gl.TexParameteri(GL_TEXTURE_2D, GL_MAG, GL_NEAREST)
        gl.TexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, SIZE, SIZE, 0, GL_RGBA, GL_UNSIGNED_BYTE, None)
        fbo = self.gen("Framebuffers")
        gl.BindFramebuffer(GL_FRAMEBUFFER, fbo)
        gl.FramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR0, GL_TEXTURE_2D, texture, 0)
        status = gl.CheckFramebufferStatus(GL_FRAMEBUFFER)
        if status != GL_COMPLETE:
            raise Failure("RGBA8 target framebuffer incomplete status=0x%04x" % status)
        return fbo

    def reset(self):
        gl = self.gl
        while gl.GetError():
            pass
        gl.BindFramebuffer(GL_FRAMEBUFFER, self.target)
        gl.Viewport(0, 0, SIZE, SIZE)
        gl.Disable(GL_DEPTH_TEST)
        gl.ClearColor(0.0, 0.0, 0.0, 1.0)
        gl.Clear(GL_COLOR_BUFFER_BIT)

    def release(self):
        gl = self.gl
        for index in range(4):
            gl.DisableVertexAttribArray(index)
        gl.BindBuffer(GL_ARRAY_BUFFER, 0)
        gl.BindBuffer(GL_ELEMENT_ARRAY_BUFFER, 0)
        gl.BindFramebuffer(GL_FRAMEBUFFER, self.target)
        gl.UseProgram(0)
        for items, name in ((self.programs, "DeleteProgram"),):
            for item in items:
                getattr(gl, name)(item)
        for items, name in ((self.textures, "DeleteTextures"), (self.buffers, "DeleteBuffers"),
                            (self.fbos, "DeleteFramebuffers"), (self.rbs, "DeleteRenderbuffers")):
            for item in items:
                getattr(gl, name)(1, ctypes.byref(ctypes.c_uint(item)))
        self.keep, self.programs, self.textures = [], [], []
        self.buffers, self.fbos, self.rbs = [], [], []
        gl.ActiveTexture(GL_TEXTURE0)

    def program(self, vs, fs, attribs=("pos",), tf=None):
        gl = self.gl
        program = gl.CreateProgram()
        self.programs.append(program)
        for kind, source in ((0x8B31, vs), (0x8B30, fs)):
            shader = gl.CreateShader(kind)
            text = (ctypes.c_char_p * 1)(source.encode())
            gl.ShaderSource(shader, 1, text, None)
            gl.CompileShader(shader)
            status = ctypes.c_int()
            gl.GetShaderiv(shader, 0x8B81, ctypes.byref(status))
            if not status.value:
                log = ctypes.create_string_buffer(1024)
                gl.GetShaderInfoLog(shader, 1024, None, log)
                raise Failure("shader compile failed: %s" % log.value.decode("utf-8", "replace"))
            gl.AttachShader(program, shader)
            gl.DeleteShader(shader)
        for index, name in enumerate(attribs):
            gl.BindAttribLocation(program, index, name.encode())
        if tf:
            names = (ctypes.c_char_p * len(tf))(*[n.encode() for n in tf])
            gl.TransformFeedbackVaryings(program, len(tf), names, GL_TF_SEPARATE)
        gl.LinkProgram(program)
        status = ctypes.c_int()
        gl.GetProgramiv(program, 0x8B82, ctypes.byref(status))
        if not status.value:
            log = ctypes.create_string_buffer(1024)
            gl.GetProgramInfoLog(program, 1024, None, log)
            raise Failure("program link failed: %s" % log.value.decode("utf-8", "replace"))
        gl.UseProgram(program)
        return program

    def uniform(self, program, name):
        location = self.gl.GetUniformLocation(program, name.encode())
        if location < 0:
            raise Failure("uniform %s is not active in the linked program" % name)
        return location

    def color(self, program, rgb):
        self.gl.Uniform4f(self.uniform(program, "color"), rgb[0] / 255.0, rgb[1] / 255.0,
                          rgb[2] / 255.0, 1.0)

    def attrib(self, index, comps, values):
        array = farray(values)
        self.keep.append(array)
        self.gl.VertexAttribPointer(index, comps, GL_FLOAT, 0, 0, ctypes.cast(array, ctypes.c_void_p))
        self.gl.EnableVertexAttribArray(index)

    def quad(self, scale=1.0, offset=(0.0, 0.0)):
        self.attrib(0, 2, [QUAD[i] * scale + offset[i % 2] for i in range(8)])
        self.gl.DrawArrays(GL_TRIANGLE_STRIP, 0, 4)

    def texture(self, target=GL_TEXTURE_2D, filt=GL_NEAREST):
        texture = self.gen("Textures")
        self.textures.append(texture)
        self.gl.BindTexture(target, texture)
        self.gl.TexParameteri(target, GL_MIN, filt)
        self.gl.TexParameteri(target, GL_MAG, GL_LINEAR if filt == GL_LINEAR else GL_NEAREST)
        return texture

    def upload(self, width, height, rgba, level=0, target=GL_TEXTURE_2D, internal=GL_RGBA):
        self.keep.append(bytes_ptr(rgba))
        self.gl.TexImage2D(target, level, internal, width, height, 0, GL_RGBA, GL_UNSIGNED_BYTE,
                           ctypes.cast(self.keep[-1], ctypes.c_void_p))

    def finish(self, step):
        self.gl.Finish()
        error = self.gl.GetError()
        if error:
            raise Failure("%s raised GL error 0x%04x" % (step, error))

    def image(self):
        self.finish("draw")
        buf = (ctypes.c_ubyte * (SIZE * SIZE * 4))()
        self.gl.ReadPixels(0, 0, SIZE, SIZE, GL_RGBA, GL_UNSIGNED_BYTE, buf)
        self.finish("glReadPixels")
        return bytes(buf)

    def px(self, x, y):
        self.finish("draw")
        buf = (ctypes.c_ubyte * 4)()
        self.gl.ReadPixels(x, y, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, buf)
        self.finish("glReadPixels")
        return tuple(buf)


def expect(ctx, label, x, y, want, tol=0):
    got = ctx.px(x, y)
    print("  %s pixel (%d,%d) = %s expected %s tol=%d" % (label, x, y, got[:3], tuple(want), tol))
    for have, need in zip(got[:3], want):
        if abs(have - need) > tol:
            raise Failure("%s pixel (%d,%d) = %s, expected %s +-%d"
                          % (label, x, y, got[:3], tuple(want), tol))
    return got


def count_color(image, rgb, tol=0):
    total = 0
    for off in range(0, len(image), 4):
        if all(abs(image[off + k] - rgb[k]) <= tol for k in range(3)):
            total += 1
    return total


RED, GREEN, BLUE, YELLOW = (255, 0, 0), (0, 255, 0), (0, 0, 255), (255, 255, 0)
BLACK = (0, 0, 0)


def scene_simple_vertex_shader(ctx):
    vs = ("attribute vec4 pos; uniform vec2 scale;\n"
          "void main() { gl_Position = vec4(pos.xy * scale, 0.0, 1.0); }\n")
    program = ctx.program(vs, FS_UNIFORM)
    ctx.color(program, (200, 100, 50))
    ctx.gl.Uniform2f(ctx.uniform(program, "scale"), 0.5, 0.5)
    ctx.quad()
    expect(ctx, "inside", 32, 32, (200, 100, 50), 1)
    expect(ctx, "outside", 4, 4, BLACK)
    image = ctx.image()
    inside = count_color(image, (200, 100, 50), 1)
    print("  covered pixels=%d expected=1024" % inside)
    if inside != 1024:
        raise Failure("scaled quad covers %d pixels, expected 1024" % inside)
    return "scaled quad covers 1024 px"


def bary_expected(x, y):
    nx, ny = -1 + 2 * (x + 0.5) / SIZE, -1 + 2 * (y + 0.5) / SIZE
    green, blue = (nx + 1) / 2, (ny + 1) / 2
    red = 1 - green - blue
    if red < 0:
        raise ValueError("pixel outside triangle")
    return tuple(int(round(255 * v)) for v in (red, green, blue))


def scene_multicolor_triangle(ctx):
    vs = ("attribute vec4 pos; attribute vec3 col; varying vec3 c;\n"
          "void main() { c = col; gl_Position = pos; }\n")
    fs = "precision mediump float; varying vec3 c; void main() { gl_FragColor = vec4(c, 1.0); }\n"
    ctx.program(vs, fs, ("pos", "col"))
    ctx.attrib(0, 2, [-1.0, -1.0, 1.0, -1.0, -1.0, 1.0])
    ctx.attrib(1, 3, [1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0])
    ctx.gl.DrawArrays(GL_TRIANGLES, 0, 3)
    for x, y in ((1, 1), (60, 1), (1, 60), (20, 20), (10, 40)):
        expect(ctx, "interpolated", x, y, bary_expected(x, y), 4)
    expect(ctx, "outside", 60, 60, BLACK)
    return "barycentric interpolation matches at 5 pixels"


def scene_triangle_frame_loop(ctx):
    frames = ctx.loop_frames
    program = ctx.program(VS_QUAD, FS_UNIFORM)
    verts = [-1.0, -1.0, 1.0, -1.0, -1.0, 1.0]
    start = time.monotonic()
    for frame in range(frames):
        rgb = ((frame * 37 + 11) % 256, (frame * 91 + 53) % 256, (frame * 53 + 101) % 256)
        ctx.gl.Clear(GL_COLOR_BUFFER_BIT)
        ctx.color(program, rgb)
        ctx.attrib(0, 2, verts)
        ctx.gl.DrawArrays(GL_TRIANGLES, 0, 3)
        inside, outside = ctx.px(10, 10), ctx.px(60, 60)
        if any(abs(inside[k] - rgb[k]) > 1 for k in range(3)) or outside[:3] != BLACK:
            raise Failure("frame %d inside=%s expected %s outside=%s expected %s"
                          % (frame, inside[:3], rgb, outside[:3], BLACK))
        ctx.keep = []
    elapsed = time.monotonic() - start
    rate = frames / elapsed if elapsed > 0 else 0.0
    print("  %d frames in %.3f s (%.1f fps)" % (frames, elapsed, rate))
    return "%d frames with per-frame colours, %.1f fps" % (frames, rate)


def scene_indexed_draw(ctx):
    program = ctx.program(VS_QUAD, FS_UNIFORM)
    # 3x2 vertex grid, two quads of two triangles each, drawn with one index
    # array and a pointer offset for the second quad.
    ctx.attrib(0, 2, [-1.0, -1.0, 0.0, -1.0, 1.0, -1.0, -1.0, 1.0, 0.0, 1.0, 1.0, 1.0])
    indices = (ctypes.c_ushort * 12)(0, 1, 4, 0, 4, 3, 1, 2, 5, 1, 5, 4)
    ctx.keep.append(indices)
    ctx.color(program, RED)
    ctx.gl.DrawElements(GL_TRIANGLES, 6, GL_UNSIGNED_SHORT, ctypes.cast(indices, ctypes.c_void_p))
    ctx.color(program, GREEN)
    second = ctypes.c_void_p(ctypes.addressof(indices) + 12)
    ctx.gl.DrawElements(GL_TRIANGLES, 6, GL_UNSIGNED_SHORT, second)
    expect(ctx, "left quad", 16, 32, RED)
    expect(ctx, "right quad", 48, 32, GREEN)
    image = ctx.image()
    red, green = count_color(image, RED), count_color(image, GREEN)
    print("  red=%d green=%d expected 2048 each" % (red, green))
    if red != 2048 or green != 2048:
        raise Failure("indexed quads cover red=%d green=%d pixels, expected 2048 each" % (red, green))
    return "two index ranges cover 2048 px each"


def scene_vertex_buffer_objects(ctx):
    gl = ctx.gl
    program = ctx.program(VS_QUAD, FS_UNIFORM)
    ctx.color(program, (10, 220, 90))
    vbo = ctx.gen("Buffers")
    ctx.buffers.append(vbo)
    data = farray(QUAD)
    gl.BindBuffer(GL_ARRAY_BUFFER, vbo)
    gl.BufferData(GL_ARRAY_BUFFER, ctypes.sizeof(data), ctypes.cast(data, ctypes.c_void_p), GL_STATIC_DRAW)
    gl.VertexAttribPointer(0, 2, GL_FLOAT, 0, 0, None)
    gl.EnableVertexAttribArray(0)
    gl.DrawArrays(GL_TRIANGLE_STRIP, 0, 4)
    expect(ctx, "full buffer", 5, 5, (10, 220, 90), 1)
    expect(ctx, "full buffer", 58, 58, (10, 220, 90), 1)
    # Shrink the quad in place with glBufferSubData, the redraw must follow.
    half = farray([v * 0.5 for v in QUAD])
    gl.BufferSubData(GL_ARRAY_BUFFER, 0, ctypes.sizeof(half), ctypes.cast(half, ctypes.c_void_p))
    gl.Clear(GL_COLOR_BUFFER_BIT)
    gl.DrawArrays(GL_TRIANGLE_STRIP, 0, 4)
    expect(ctx, "updated buffer centre", 32, 32, (10, 220, 90), 1)
    expect(ctx, "updated buffer outside", 5, 5, BLACK)
    return "buffer upload and glBufferSubData update drawn"


def scene_point_sprite(ctx):
    gl = ctx.gl
    out = (ctypes.c_float * 2)()
    gl.GetFloatv(GL_POINT_RANGE, out)
    if out[1] < 16:
        raise Skip("aliased point size range maximum %.1f is below 16" % out[1])
    vs = ("attribute vec4 pos; void main() { gl_Position = pos; gl_PointSize = 16.0; }\n")
    fs = ("precision mediump float;\n"
          "void main() { gl_FragColor = vec4(gl_PointCoord.x, gl_PointCoord.y, 0.0, 1.0); }\n")
    ctx.program(vs, fs)
    ctx.attrib(0, 2, [0.0, 0.0])
    gl.DrawArrays(GL_POINTS, 0, 1)
    # Sprite covers pixels 24..39. PointCoord.y is 0 at the top row (y=39).
    for x, y in ((28, 35), (35, 28), (25, 38)):
        pc_x, pc_y = (x - 24 + 0.5) / 16, (39 - y + 0.5) / 16
        expect(ctx, "point sprite", x, y, (int(round(pc_x * 255)), int(round(pc_y * 255)), 0), 8)
    expect(ctx, "outside sprite", 10, 10, BLACK)
    expect(ctx, "outside sprite", 45, 32, BLACK)
    return "gl_PointCoord gradient matches over a 16 px sprite"


def scene_texture2d(ctx):
    vs = ("attribute vec4 pos; varying vec2 uv;\n"
          "void main() { uv = pos.xy * 0.5 + 0.5; gl_Position = pos; }\n")
    fs = ("precision mediump float; uniform sampler2D tex; varying vec2 uv;\n"
          "void main() { gl_FragColor = texture2D(tex, uv); }\n")
    program = ctx.program(vs, fs)
    ctx.texture()
    ctx.upload(2, 2, [255, 0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 255, 255, 255, 0, 255])
    ctx.gl.Uniform1i(ctx.uniform(program, "tex"), 0)
    ctx.quad()
    for (x, y), want in (((16, 16), RED), ((48, 16), GREEN), ((16, 48), BLUE), ((48, 48), YELLOW)):
        expect(ctx, "texel", x, y, want)
    return "2x2 texture quadrants exact"


WRAP_VS = ("attribute vec4 pos; varying vec2 uv;\n"
           "void main() { uv = vec2((pos.x * 0.5 + 0.5) * 2.0, 0.5); gl_Position = pos; }\n")
SAMPLE_FS = ("precision mediump float; uniform sampler2D tex; varying vec2 uv;\n"
             "void main() { gl_FragColor = texture2D(tex, uv); }\n")


def scene_texture_wrap_modes(ctx):
    gl = ctx.gl
    program = ctx.program(WRAP_VS, SAMPLE_FS)
    gl.Uniform1i(ctx.uniform(program, "tex"), 0)
    ctx.texture()
    ctx.upload(2, 1, [255, 0, 0, 255, 0, 255, 0, 255])
    gl.TexParameteri(GL_TEXTURE_2D, GL_WRAP_T, GL_CLAMP_TO_EDGE)
    # s runs 0..2 across the target: x=8,24 sample s=0.25,0.75, x=40,56 sample 1.25,1.75.
    cases = (("REPEAT", GL_REPEAT, (RED, GREEN, RED, GREEN)),
             ("CLAMP_TO_EDGE", GL_CLAMP_TO_EDGE, (RED, GREEN, GREEN, GREEN)),
             ("MIRRORED_REPEAT", GL_MIRRORED_REPEAT, (RED, GREEN, GREEN, RED)))
    for name, mode, wants in cases:
        gl.TexParameteri(GL_TEXTURE_2D, GL_WRAP_S, mode)
        gl.Clear(GL_COLOR_BUFFER_BIT)
        ctx.quad()
        for x, want in zip((8, 24, 40, 56), wants):
            expect(ctx, name, x, 32, want)
    return "REPEAT, CLAMP_TO_EDGE and MIRRORED_REPEAT sample the expected texels"


def scene_mipmap_lod(ctx):
    gl = ctx.gl
    vs = ("attribute vec4 pos; uniform float range; varying vec2 uv;\n"
          "void main() { uv = (pos.xy * 0.5 + 0.5) * range; gl_Position = pos; }\n")
    program = ctx.program(vs, SAMPLE_FS)
    gl.Uniform1i(ctx.uniform(program, "tex"), 0)
    ctx.texture(filt=GL_NEAREST_MIPMAP_NEAREST)
    gl.TexParameteri(GL_TEXTURE_2D, GL_WRAP_S, GL_REPEAT)
    gl.TexParameteri(GL_TEXTURE_2D, GL_WRAP_T, GL_REPEAT)
    levels = (RED, GREEN, BLUE, (255, 255, 255))
    for level, rgb in enumerate(levels):
        edge = 8 >> level
        ctx.upload(edge, edge, list(rgb + (255,)) * (edge * edge), level)
    # An 8 texel level repeated range times over 64 px has range/8 texels per
    # pixel, so range 8, 16, 32 and 64 select LOD 0, 1, 2 and 3.
    for rng, want in ((8, RED), (16, GREEN), (32, BLUE), (64, (255, 255, 255))):
        gl.Uniform1f(ctx.uniform(program, "range"), float(rng))
        gl.Clear(GL_COLOR_BUFFER_BIT)
        ctx.quad()
        expect(ctx, "LOD %d" % (rng.bit_length() - 4), 32, 32, want)
    # glGenerateMipmap of a solid level 0 must reproduce that colour in level 2.
    solid = (10, 200, 30)
    ctx.texture(filt=GL_NEAREST_MIPMAP_NEAREST)
    gl.TexParameteri(GL_TEXTURE_2D, GL_WRAP_S, GL_REPEAT)
    gl.TexParameteri(GL_TEXTURE_2D, GL_WRAP_T, GL_REPEAT)
    ctx.upload(8, 8, list(solid + (255,)) * 64)
    gl.GenerateMipmap(GL_TEXTURE_2D)
    gl.Uniform1f(ctx.uniform(program, "range"), 32.0)
    gl.Clear(GL_COLOR_BUFFER_BIT)
    ctx.quad()
    expect(ctx, "generated mip LOD 2", 32, 32, solid, 1)
    return "per-level colours selected by LOD 0-3 and glGenerateMipmap checked"


def scene_cubemap(ctx):
    gl = ctx.gl
    vs = ("attribute vec4 pos; void main() { gl_Position = pos; }\n")
    fs = ("precision mediump float; uniform samplerCube tex; uniform vec3 dir;\n"
          "void main() { gl_FragColor = textureCube(tex, dir); }\n")
    program = ctx.program(vs, fs)
    gl.Uniform1i(ctx.uniform(program, "tex"), 0)
    ctx.texture(GL_TEXTURE_CUBE_MAP)
    gl.TexParameteri(GL_TEXTURE_CUBE_MAP, GL_WRAP_S, GL_CLAMP_TO_EDGE)
    gl.TexParameteri(GL_TEXTURE_CUBE_MAP, GL_WRAP_T, GL_CLAMP_TO_EDGE)
    faces = ((255, 0, 0), (0, 255, 0), (0, 0, 255), (255, 255, 0), (255, 0, 255), (0, 255, 255))
    for index, rgb in enumerate(faces):
        ctx.upload(1, 1, list(rgb + (255,)), 0, GL_CUBE_FACE0 + index)
    dirs = ((1, 0, 0), (-1, 0, 0), (0, 1, 0), (0, -1, 0), (0, 0, 1), (0, 0, -1))
    names = ("+X", "-X", "+Y", "-Y", "+Z", "-Z")
    for name, vec, want in zip(names, dirs, faces):
        gl.Uniform3f(ctx.uniform(program, "dir"), *[float(v) for v in vec])
        gl.Clear(GL_COLOR_BUFFER_BIT)
        ctx.quad()
        expect(ctx, "face " + name, 32, 32, want)
    return "six cube faces return their own colour"


def scene_multitexture(ctx):
    gl = ctx.gl
    vs = ("attribute vec4 pos; varying vec2 uv;\n"
          "void main() { uv = pos.xy * 0.5 + 0.5; gl_Position = pos; }\n")
    fs = ("precision mediump float; uniform sampler2D a; uniform sampler2D b; varying vec2 uv;\n"
          "void main() { gl_FragColor = texture2D(a, uv) * texture2D(b, uv); }\n")
    program = ctx.program(vs, fs)
    for unit, rgb in enumerate(((255, 255, 0), (0, 255, 255))):
        gl.ActiveTexture(GL_TEXTURE0 + unit)
        ctx.texture()
        ctx.upload(1, 1, list(rgb + (255,)))
    gl.Uniform1i(ctx.uniform(program, "a"), 0)
    gl.Uniform1i(ctx.uniform(program, "b"), 1)
    ctx.quad()
    expect(ctx, "modulate", 32, 32, GREEN)
    gl.ActiveTexture(GL_TEXTURE0)
    ctx.upload(1, 1, [200, 100, 50, 255])
    gl.ActiveTexture(GL_TEXTURE0 + 1)
    ctx.upload(1, 1, [255, 255, 255, 255])
    ctx.quad()
    expect(ctx, "modulate identity", 32, 32, (200, 100, 50), 2)
    return "two texture units modulate to the product colour"


def scene_depth_test(ctx):
    gl = ctx.gl
    vs = ("attribute vec4 pos; uniform float z;\n"
          "void main() { gl_Position = vec4(pos.xy, z, 1.0); }\n")
    program = ctx.program(vs, FS_UNIFORM)
    depth, fbo = ctx.gen("Renderbuffers"), ctx.gen("Framebuffers")
    ctx.rbs.append(depth)
    ctx.fbos.append(fbo)
    texture = ctx.texture()
    ctx.upload(SIZE, SIZE, [0] * (SIZE * SIZE * 4))
    gl.BindRenderbuffer(GL_RENDERBUFFER, depth)
    gl.RenderbufferStorage(GL_RENDERBUFFER, GL_DEPTH16, SIZE, SIZE)
    gl.BindFramebuffer(GL_FRAMEBUFFER, fbo)
    gl.FramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR0, GL_TEXTURE_2D, texture, 0)
    gl.FramebufferRenderbuffer(GL_FRAMEBUFFER, GL_DEPTH_ATTACHMENT, GL_RENDERBUFFER, depth)
    status = gl.CheckFramebufferStatus(GL_FRAMEBUFFER)
    if status != GL_COMPLETE:
        raise Skip("RGBA8 plus DEPTH16 framebuffer incomplete status=0x%04x" % status)
    gl.Viewport(0, 0, SIZE, SIZE)
    gl.ClearColor(0.0, 0.0, 0.0, 1.0)
    gl.ClearDepthf(1.0)
    gl.Clear(GL_COLOR_BUFFER_BIT | GL_DEPTH_BUFFER_BIT)
    gl.Enable(GL_DEPTH_TEST)
    gl.DepthFunc(GL_LESS)
    zloc = ctx.uniform(program, "z")
    # Near green quad covers x in [-1, 0.5], then a far red full-screen quad.
    gl.Uniform1f(zloc, -0.5)
    ctx.color(program, GREEN)
    ctx.attrib(0, 2, [-1.0, -1.0, 0.5, -1.0, -1.0, 1.0, 0.5, 1.0])
    gl.DrawArrays(GL_TRIANGLE_STRIP, 0, 4)
    gl.Uniform1f(zloc, 0.5)
    ctx.color(program, RED)
    ctx.quad()
    expect(ctx, "near wins", 16, 32, GREEN)
    expect(ctx, "far visible", 56, 32, RED)
    gl.Disable(GL_DEPTH_TEST)
    ctx.quad()
    expect(ctx, "depth test off", 16, 32, RED)
    return "depth test keeps the nearer fragment, disabling it lets the later draw win"


def scene_vertex_lighting(ctx):
    vs = ("attribute vec4 pos; uniform vec3 light; uniform vec3 base; varying vec3 c;\n"
          "void main() {\n"
          "  vec3 n = vec3(0.0, 0.0, 1.0);\n"
          "  c = base * max(dot(n, normalize(light)), 0.0);\n"
          "  gl_Position = pos; }\n")
    fs = "precision mediump float; varying vec3 c; void main() { gl_FragColor = vec4(c, 1.0); }\n"
    program = ctx.program(vs, fs)
    base_rgb = (200, 100, 50)
    ctx.gl.Uniform3f(ctx.uniform(program, "base"), *[v / 255.0 for v in base_rgb])
    for light, factor in (((0.0, 0.0, 1.0), 1.0), ((0.0, 0.6, 0.8), 0.8), ((0.0, 0.0, -1.0), 0.0)):
        ctx.gl.Uniform3f(ctx.uniform(program, "light"), *light)
        ctx.gl.Clear(GL_COLOR_BUFFER_BIT)
        ctx.quad()
        want = tuple(int(round(v * factor)) for v in base_rgb)
        expect(ctx, "diffuse factor %.1f" % factor, 32, 32, want, 3)
    return "diffuse N.L colour within 3 levels for three light directions"


def scene_vertex_texture_fetch(ctx):
    gl = ctx.gl
    units = ctypes.c_int()
    gl.GetIntegerv(GL_VS_TEXTURES, ctypes.byref(units))
    if units.value < 1:
        raise Skip("MAX_VERTEX_TEXTURE_IMAGE_UNITS=%d, no vertex texture fetch" % units.value)
    vs = ("attribute vec4 pos; uniform sampler2D height; uniform vec2 at;\n"
          "void main() {\n"
          "  float h = texture2D(height, at).r;\n"
          "  float top = -1.0 + 2.0 * h;\n"
          "  gl_Position = vec4(pos.x, pos.y > 0.0 ? top : -1.0, 0.0, 1.0); }\n")
    program = ctx.program(vs, FS_UNIFORM)
    ctx.color(program, (255, 255, 255))
    gl.Uniform1i(ctx.uniform(program, "height"), 0)
    ctx.texture()
    ctx.upload(2, 2, [64, 0, 0, 255, 192, 0, 0, 255, 192, 0, 0, 255, 192, 0, 0, 255])
    # Texel (0,0) height 64/255 puts the top edge at row 16.06, texel (1,1)
    # height 192/255 at row 48.2. Rows below the edge centre are filled.
    for at, filled, empty in (((0.25, 0.25), 12, 20), ((0.75, 0.75), 44, 52)):
        gl.Uniform2f(ctx.uniform(program, "at"), *at)
        gl.Clear(GL_COLOR_BUFFER_BIT)
        ctx.quad()
        expect(ctx, "height %s below edge" % (at,), 32, filled, (255, 255, 255))
        expect(ctx, "height %s above edge" % (at,), 32, empty, BLACK)
    return "heightmap sampled in the vertex shader displaces the top edge"


def scene_texture3d(ctx):
    ctx.need_es3()
    gl = ctx.gl
    vs = ("#version 300 es\nin vec4 pos; out float depth;\n"
          "void main() { depth = pos.x * 0.5 + 0.5; gl_Position = pos; }\n")
    fs = (ES3 + "uniform sampler3D tex; uniform float r; in float depth; out vec4 o;\n"
          "void main() { o = texture(tex, vec3(0.5, 0.5, r)); }\n")
    program = ctx.program(vs, fs)
    gl.Uniform1i(ctx.uniform(program, "tex"), 0)
    ctx.texture(GL_TEXTURE_3D)
    gl.TexParameteri(GL_TEXTURE_3D, 0x8072, GL_CLAMP_TO_EDGE)
    gl.TexParameteri(GL_TEXTURE_3D, GL_WRAP_S, GL_CLAMP_TO_EDGE)
    gl.TexParameteri(GL_TEXTURE_3D, GL_WRAP_T, GL_CLAMP_TO_EDGE)
    slices = [RED] * 16 + [BLUE] * 16
    data = []
    for rgb in slices:
        data += list(rgb + (255,))
    ctx.keep.append(bytes_ptr(data))
    gl.TexImage3D(GL_TEXTURE_3D, 0, GL_RGBA, 4, 4, 2, 0, GL_RGBA, GL_UNSIGNED_BYTE,
                  ctypes.cast(ctx.keep[-1], ctypes.c_void_p))
    for depth, want in ((0.25, RED), (0.75, BLUE)):
        gl.Uniform1f(ctx.uniform(program, "r"), depth)
        gl.Clear(GL_COLOR_BUFFER_BIT)
        ctx.quad()
        expect(ctx, "slice r=%.2f" % depth, 32, 32, want)
    return "3D texture slices selected by the r coordinate"


def scene_srgb_fbo(ctx):
    ctx.need_es3()
    gl = ctx.gl
    # Encode: clear a linear 0.5 into an SRGB8_ALPHA8 target, readback is encoded.
    texture = ctx.texture()
    gl.TexImage2D(GL_TEXTURE_2D, 0, GL_SRGB8_ALPHA8, SIZE, SIZE, 0, GL_RGBA, GL_UNSIGNED_BYTE, None)
    fbo = ctx.gen("Framebuffers")
    ctx.fbos.append(fbo)
    gl.BindFramebuffer(GL_FRAMEBUFFER, fbo)
    gl.FramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR0, GL_TEXTURE_2D, texture, 0)
    status = gl.CheckFramebufferStatus(GL_FRAMEBUFFER)
    if status != GL_COMPLETE:
        raise Skip("SRGB8_ALPHA8 framebuffer incomplete status=0x%04x" % status)
    gl.Viewport(0, 0, SIZE, SIZE)
    gl.ClearColor(0.5, 0.5, 0.5, 1.0)
    gl.Clear(GL_COLOR_BUFFER_BIT)
    encoded = int(round(255 * srgb_encode(0.5)))
    expect(ctx, "sRGB encode of linear 0.5", 32, 32, (encoded,) * 3, 2)
    # Decode: sample an SRGB8_ALPHA8 texture holding the encoded byte into RGBA8.
    gl.BindFramebuffer(GL_FRAMEBUFFER, ctx.target)
    gl.Viewport(0, 0, SIZE, SIZE)
    gl.Clear(GL_COLOR_BUFFER_BIT)
    ctx.texture()
    ctx.upload(1, 1, [188, 188, 188, 255], internal=GL_SRGB8_ALPHA8)
    vs = "#version 300 es\nin vec4 pos; void main() { gl_Position = pos; }\n"
    fs = (ES3 + "uniform sampler2D tex; out vec4 o;\n"
          "void main() { o = texture(tex, vec2(0.5)); }\n")
    program = ctx.program(vs, fs)
    gl.Uniform1i(ctx.uniform(program, "tex"), 0)
    ctx.quad()
    decoded = int(round(255 * srgb_decode(188 / 255.0)))
    expect(ctx, "sRGB decode of byte 188", 32, 32, (decoded,) * 3, 2)
    return "sRGB encode on write (%d) and decode on sample (%d)" % (encoded, decoded)


def scene_multiple_render_targets(ctx):
    ctx.need_es3()
    gl = ctx.gl
    count = ctypes.c_int()
    gl.GetIntegerv(GL_MAX_DRAW_BUFFERS, ctypes.byref(count))
    if count.value < 4:
        raise Failure("MAX_DRAW_BUFFERS=%d, OpenGL ES 3.0 requires at least 4" % count.value)
    fbo = ctx.gen("Framebuffers")
    ctx.fbos.append(fbo)
    gl.BindFramebuffer(GL_FRAMEBUFFER, fbo)
    for index in range(4):
        ctx.texture()
        gl.TexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, SIZE, SIZE, 0, GL_RGBA, GL_UNSIGNED_BYTE, None)
        gl.FramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR0 + index, GL_TEXTURE_2D, ctx.textures[-1], 0)
    status = gl.CheckFramebufferStatus(GL_FRAMEBUFFER)
    if status != GL_COMPLETE:
        raise Failure("4-attachment framebuffer incomplete status=0x%04x" % status)
    bufs = (ctypes.c_uint * 4)(*[GL_COLOR0 + i for i in range(4)])
    gl.DrawBuffers(4, bufs)
    gl.Viewport(0, 0, SIZE, SIZE)
    colors = (RED, GREEN, BLUE, (255, 255, 0))
    vs = "#version 300 es\nin vec4 pos; void main() { gl_Position = pos; }\n"
    fs = (ES3 + "layout(location = 0) out vec4 o0; layout(location = 1) out vec4 o1;\n"
          "layout(location = 2) out vec4 o2; layout(location = 3) out vec4 o3;\n"
          "void main() { o0 = vec4(1.0, 0.0, 0.0, 1.0); o1 = vec4(0.0, 1.0, 0.0, 1.0);\n"
          "  o2 = vec4(0.0, 0.0, 1.0, 1.0); o3 = vec4(1.0, 1.0, 0.0, 1.0); }\n")
    ctx.program(vs, fs)
    ctx.quad()
    for index, want in enumerate(colors):
        gl.ReadBuffer(GL_COLOR0 + index)
        expect(ctx, "attachment %d" % index, 32, 32, want)
        expect(ctx, "attachment %d" % index, 2, 61, want)
    return "one draw wrote four distinct colours to four attachments"


def scene_instancing(ctx):
    ctx.need_es3()
    vs = ("#version 300 es\nin vec4 pos; flat out int id;\n"
          "void main() {\n"
          "  id = gl_InstanceID;\n"
          "  vec2 off = vec2((gl_InstanceID & 1) == 1 ? 0.5 : -0.5, (gl_InstanceID & 2) == 2 ? 0.5 : -0.5);\n"
          "  gl_Position = vec4(pos.xy * 0.5 + off, 0.0, 1.0); }\n")
    fs = (ES3 + "flat in int id; out vec4 o;\n"
          "void main() {\n"
          "  vec4 c[4] = vec4[4](vec4(1.0, 0.0, 0.0, 1.0), vec4(0.0, 1.0, 0.0, 1.0),\n"
          "                      vec4(0.0, 0.0, 1.0, 1.0), vec4(1.0, 1.0, 0.0, 1.0));\n"
          "  o = c[id]; }\n")
    ctx.program(vs, fs)
    ctx.attrib(0, 2, QUAD)
    ctx.gl.DrawArraysInstanced(GL_TRIANGLE_STRIP, 0, 4, 4)
    image = ctx.image()
    for (x, y), want in (((16, 16), RED), ((48, 16), GREEN), ((16, 48), BLUE), ((48, 48), YELLOW)):
        expect(ctx, "instance", x, y, want)
    for rgb in (RED, GREEN, BLUE, YELLOW):
        covered = count_color(image, rgb)
        print("  instance colour %s covers %d px, expected 1024" % (rgb, covered))
        if covered != 1024:
            raise Failure("instance %s covers %d px, expected 1024" % (rgb, covered))
    return "four instances fill four quadrants by gl_InstanceID"


def scene_transform_feedback(ctx):
    ctx.need_es3()
    gl = ctx.gl
    vs = ("#version 300 es\nin float x; out float y;\n"
          "void main() { y = x * 2.0 + 1.0; gl_Position = vec4(0.0); }\n")
    fs = ES3 + "out vec4 o; void main() { o = vec4(1.0); }\n"
    ctx.program(vs, fs, ("x",), tf=("y",))
    source = [0.0, 1.0, 2.0, 3.0]
    data = farray(source)
    buffers = []
    for init in (data, None):
        buf = ctx.gen("Buffers")
        ctx.buffers.append(buf)
        buffers.append(buf)
        gl.BindBuffer(GL_ARRAY_BUFFER, buf)
        gl.BufferData(GL_ARRAY_BUFFER, 16, ctypes.cast(init, ctypes.c_void_p) if init else None,
                      0x88EA)
    gl.Enable(GL_DISCARD)
    result = []
    # Two ping-pong passes, the second one consumes the first one's output.
    for src, dst in ((buffers[0], buffers[1]), (buffers[1], buffers[0])):
        gl.BindBufferBase(GL_TF_BUFFER, 0, dst)
        gl.BindBuffer(GL_ARRAY_BUFFER, src)
        gl.VertexAttribPointer(0, 1, GL_FLOAT, 0, 0, None)
        gl.EnableVertexAttribArray(0)
        gl.BeginTransformFeedback(GL_POINTS)
        gl.DrawArrays(GL_POINTS, 0, 4)
        gl.EndTransformFeedback()
        gl.Finish()
        gl.BindBuffer(GL_ARRAY_BUFFER, dst)
        pointer = gl.MapBufferRange(GL_ARRAY_BUFFER, 0, 16, 1)
        if not pointer:
            raise Failure("glMapBufferRange returned NULL after transform feedback")
        result.append(struct.unpack("4f", ctypes.string_at(pointer, 16)))
        gl.UnmapBuffer(GL_ARRAY_BUFFER)
    gl.Disable(GL_DISCARD)
    gl.BindBufferBase(GL_TF_BUFFER, 0, 0)
    first = [v * 2 + 1 for v in source]
    second = [v * 2 + 1 for v in first]
    print("  pass1=%s expected %s" % (result[0], first))
    print("  pass2=%s expected %s" % (result[1], second))
    for got, want in zip(result, (first, second)):
        if any(abs(a - b) > 1e-4 for a, b in zip(got, want)):
            raise Failure("transform feedback output %s, expected %s" % (got, want))
    ctx.finish("transform feedback")
    return "two ping-pong transform feedback passes return y=2x+1 twice"


SCENES = (
    ("simple_vertex_shader", scene_simple_vertex_shader),
    ("multicolor_triangle", scene_multicolor_triangle),
    ("triangle_frame_loop", scene_triangle_frame_loop),
    ("indexed_draw", scene_indexed_draw),
    ("vertex_buffer_objects", scene_vertex_buffer_objects),
    ("point_sprite", scene_point_sprite),
    ("texture2d", scene_texture2d),
    ("texture_wrap_modes", scene_texture_wrap_modes),
    ("mipmap_lod", scene_mipmap_lod),
    ("cubemap", scene_cubemap),
    ("multitexture", scene_multitexture),
    ("depth_test", scene_depth_test),
    ("vertex_lighting", scene_vertex_lighting),
    ("vertex_texture_fetch", scene_vertex_texture_fetch),
    ("texture3d", scene_texture3d),
    ("srgb_fbo", scene_srgb_fbo),
    ("multiple_render_targets", scene_multiple_render_targets),
    ("instancing", scene_instancing),
    ("transform_feedback", scene_transform_feedback),
)


def run_scene(ctx, name, func, label=None):
    label = label or name
    status, detail = "PASS", ""
    try:
        ctx.reset()
        detail = func(ctx)
        ctx.finish(name)
    except Skip as exc:
        status, detail = "SKIP", str(exc)
    except Unavailable as exc:
        status, detail = "SKIP", str(exc)
    except Failure as exc:
        status, detail = "FAIL", str(exc)
    except (OSError, ValueError, struct.error) as exc:
        status, detail = "FAIL", "%s: %s" % (type(exc).__name__, exc)
    try:
        ctx.release()
    except (Failure, Unavailable, OSError) as exc:
        if status == "PASS":
            status, detail = "FAIL", "cleanup after scene failed: %s" % exc
    print("scene %s %s %s" % (label, status, detail))
    return status


def process_usage():
    """Return (open fd count, VmRSS in kB) of this process."""
    fds = len(os.listdir("/proc/self/fd"))
    rss = 0
    try:
        with open("/proc/self/status") as handle:
            for line in handle:
                if line.startswith("VmRSS:"):
                    rss = int(line.split()[1])
    except (OSError, ValueError, IndexError):
        pass
    return fds, rss


def measure(ctx, name, func, samples):
    """Time samples runs of one scene after a warm-up and print a kpi line."""
    import contextlib
    import statistics
    times = []
    with open(os.devnull, "w") as quiet, contextlib.redirect_stdout(quiet):
        for _ in range(samples):
            begin = time.monotonic()
            status = run_scene(ctx, name, func)
            times.append((time.monotonic() - begin) * 1000.0)
            if status != "PASS":
                break
    if len(times) < samples or status != "PASS":
        print("kpi scene=%s INVALID status=%s after %d samples" % (name, status, len(times)))
        return
    median = statistics.median(times)
    print("kpi scene=%s samples=%d median_ms=%.2f min_ms=%.2f max_ms=%.2f per_sec=%.2f"
          % (name, samples, median, min(times), max(times), 1000.0 / median if median else 0.0))


def es_major(version):
    match = re.search(r"OpenGL ES (\d+)\.", version)
    return int(match.group(1)) if match else 0


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--device", default="auto")
    parser.add_argument("--driver", default="msm")
    parser.add_argument("--node-type", choices=("render", "card"), default="render")
    parser.add_argument("--scenes", default="", help="comma separated scene names, default all")
    parser.add_argument("--loop-frames", type=int, default=300)
    parser.add_argument("--iterations", type=int, default=1,
                        help="passes of the matrix, with fd and RSS usage after each")
    parser.add_argument("--samples", type=int, default=0,
                        help="timed samples per passing scene after one warm-up pass (kpi lines)")
    parser.add_argument("--list", action="store_true")
    args = parser.parse_args()
    names = [n for n, _ in SCENES]
    if args.list:
        print("\n".join(names))
        return base.PASS
    selected = [n for n in args.scenes.split(",") if n]
    unknown = [n for n in selected if n not in names]
    if unknown or args.loop_frames < 1 or args.iterations < 1 or args.samples < 0:
        print("gles-scenes: FAIL unknown scene %s or invalid --loop-frames, --iterations or --samples" % ",".join(unknown))
        return base.FAIL
    counts = {"PASS": 0, "FAIL": 0, "SKIP": 0}
    try:
        node, fd, name = base.select_node(args.device, args.driver, args.node_type)
        print("%s: %s" % (node, name))
        if name != args.driver:
            raise Failure("node %s is owned by DRM driver=%s, expected %s" % (node, name, args.driver))
        try:
            handles = base.egl_context(fd, SIZE, 3)
        except Failure as exc:
            print("ES3 context unavailable (%s), falling back to ES2" % exc)
            handles = base.egl_context(fd, SIZE, 2)
        gl = Api(base.load("GLESv2", "libGLESv2.so.2"))
        version = ""
        for label, key in (("GL_VENDOR", base.GL_VENDOR), ("GL_RENDERER", base.GL_RENDERER),
                           ("GL_VERSION", base.GL_VERSION)):
            value = (gl.GetString(key) or b"").decode("utf-8", "replace")
            print("%s %s" % (label, value))
            if label == "GL_VERSION":
                version = value
        ctx = Ctx(gl, es_major(version))
        ctx.loop_frames = args.loop_frames
        for path in base.gpu_device_fds():
            print("gpu-device-fd %s" % path)
        active = [(n, f) for n, f in SCENES if not selected or n in selected]
        for iteration in range(1, args.iterations + 1):
            for scene, func in active:
                label = scene if args.iterations == 1 else "%s@%d" % (scene, iteration)
                counts[run_scene(ctx, scene, func, label)] += 1
            fds, rss = process_usage()
            print("iteration %d fds=%d rss_kb=%d gpu_fds=%s"
                  % (iteration, fds, rss, ",".join(base.gpu_device_fds())))
        if args.samples:
            for scene, func in active:
                measure(ctx, scene, func, args.samples)
        del handles
    except Unavailable as exc:
        print("gles-scenes: SKIP %s" % exc)
        return base.SKIP
    except (Failure, OSError) as exc:
        print("gles-scenes: FAIL %s" % exc)
        return base.FAIL
    print("scenes passed=%d failed=%d skipped=%d" % (counts["PASS"], counts["FAIL"], counts["SKIP"]))
    if counts["FAIL"]:
        print("gles-scenes: FAIL %d scene(s) did not match" % counts["FAIL"])
        return base.FAIL
    if not counts["PASS"]:
        print("gles-scenes: SKIP no scene could run")
        return base.SKIP
    print("gles-scenes: PASS")
    return base.PASS


if __name__ == "__main__":
    sys.stdout.reconfigure(line_buffering=True)
    sys.exit(main())
