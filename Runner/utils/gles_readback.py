#!/usr/bin/env python3
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
"""Headless GLES2 render and pixel readback on one DRM device.

Renders a solid triangle over a cleared background into a texture-backed
framebuffer through GBM, EGL (surfaceless context, or a pbuffer when the EGL
lacks EGL_KHR_surfaceless_context) and GLES2, then reads the pixels back with
glReadPixels. The first frame is verified pixel by pixel and
every later frame of the loop is verified at a triangle and a background
coordinate with colors that change per frame, so a stale or skipped frame is
detected. Uses only the image-provided libgbm, libEGL and libGLESv2 through
ctypes, without a compositor or display.

The msm DRM path opens a render node owned by the msm driver. The KGSL path
(--node-type card --driver msm-kms) opens the KMS-only msm-kms card node for
GBM, while the vendor EGL renders through /dev/kgsl-3d0. After frame 0 is
rendered, the GPU device nodes the process holds open are printed, so the
caller can prove which kernel GPU driver executed the render.

Output lines (one per item) match the qcom-buildroot egl-readback helper:
  <node>: <drm driver name>
  EGL_VENDOR <string>, EGL surface=<surfaceless|pbuffer>
  gpu-device-fd <path>, one per open /dev/dri or /dev/kgsl node
  GL_VENDOR / GL_RENDERER / GL_VERSION <string>
  pixel (x,y) = r g b a
  <n> frames in <seconds> s (<fps> fps), last pixel r g b
  gles-readback: PASS | gles-readback: FAIL <reason>
Exit status: 0 pass, 1 fail, 2 prerequisite unavailable.
"""

import argparse
import ctypes
import ctypes.util
import fcntl
import glob
import os
import sys
import time

PASS = 0
FAIL = 1
SKIP = 2

EGL_NONE = 0x3038
EGL_RENDERABLE_TYPE = 0x3040
EGL_SURFACE_TYPE = 0x3033
EGL_OPENGL_ES2_BIT = 0x0004
EGL_OPENGL_ES3_BIT = 0x0040
EGL_OPENGL_ES_API = 0x30A0
EGL_CONTEXT_CLIENT_VERSION = 0x3098
EGL_EXTENSIONS = 0x3055
EGL_VENDOR = 0x3053
EGL_PBUFFER_BIT = 0x0001
EGL_WIDTH = 0x3057
EGL_HEIGHT = 0x3056
EGL_PLATFORM_GBM_KHR = 0x31D7

GL_VENDOR = 0x1F00
GL_RENDERER = 0x1F01
GL_VERSION = 0x1F02
GL_TEXTURE_2D = 0x0DE1
GL_RGBA = 0x1908
GL_UNSIGNED_BYTE = 0x1401
GL_FLOAT = 0x1406
GL_TEXTURE_MIN_FILTER = 0x2801
GL_TEXTURE_MAG_FILTER = 0x2800
GL_NEAREST = 0x2600
GL_FRAMEBUFFER = 0x8D40
GL_COLOR_ATTACHMENT0 = 0x8CE0
GL_FRAMEBUFFER_COMPLETE = 0x8CD5
GL_COLOR_BUFFER_BIT = 0x4000
GL_TRIANGLES = 0x0004
GL_VERTEX_SHADER = 0x8B31
GL_FRAGMENT_SHADER = 0x8B30
GL_COMPILE_STATUS = 0x8B81
GL_LINK_STATUS = 0x8B82
GL_NO_ERROR = 0

# Components are 0 or 255 only, so an 8-bit RGBA target stores them exactly.
PALETTE = (
    ((0, 0, 255), (255, 0, 0)),
    ((0, 255, 0), (255, 0, 255)),
    ((255, 255, 0), (0, 0, 255)),
    ((255, 0, 255), (0, 255, 0)),
)

VERTEX_SHADER = b"""
attribute vec2 pos;
void main() { gl_Position = vec4(pos, 0.0, 1.0); }
"""
FRAGMENT_SHADER = b"""
precision mediump float;
uniform vec4 color;
void main() { gl_FragColor = color; }
"""


class DrmVersion(ctypes.Structure):
    """struct drm_version from include/uapi/drm/drm.h."""

    _fields_ = [
        ("version_major", ctypes.c_int),
        ("version_minor", ctypes.c_int),
        ("version_patchlevel", ctypes.c_int),
        ("name_len", ctypes.c_size_t),
        ("name", ctypes.c_char_p),
        ("date_len", ctypes.c_size_t),
        ("date", ctypes.c_char_p),
        ("desc_len", ctypes.c_size_t),
        ("desc", ctypes.c_char_p),
    ]


def _iowr(group, number, size):
    return (3 << 30) | (size << 16) | (ord(group) << 8) | number


DRM_IOCTL_VERSION = _iowr("d", 0x00, ctypes.sizeof(DrmVersion))


class Unavailable(Exception):
    """A prerequisite library, symbol or EGL capability is absent."""


class Failure(Exception):
    """The render or readback operation ran and did not meet its criteria."""


def drm_driver_name(fd):
    """Return the DRM driver name of an open node through DRM_IOCTL_VERSION."""
    version = DrmVersion()
    fcntl.ioctl(fd, DRM_IOCTL_VERSION, version)
    buf = ctypes.create_string_buffer(version.name_len + 1)
    version = DrmVersion(name_len=version.name_len,
                         name=ctypes.cast(buf, ctypes.c_char_p))
    fcntl.ioctl(fd, DRM_IOCTL_VERSION, version)
    return buf.value.decode("ascii", "replace")


def select_node(requested, driver, node_type):
    """Open the requested node, or the first node of node_type owned by driver."""
    if requested != "auto":
        fd = os.open(requested, os.O_RDWR | os.O_CLOEXEC)
        return requested, fd, drm_driver_name(fd)
    pattern = "/dev/dri/renderD*" if node_type == "render" else "/dev/dri/card*"
    for node in sorted(glob.glob(pattern)):
        try:
            fd = os.open(node, os.O_RDWR | os.O_CLOEXEC)
        except OSError as exc:
            print("skip-node %s open errno=%d %s" % (node, exc.errno, exc.strerror))
            continue
        name = drm_driver_name(fd)
        if name == driver:
            return node, fd, name
        print("skip-node %s driver=%s" % (node, name))
        os.close(fd)
    raise Unavailable("no openable %s node owned by DRM driver=%s" % (pattern, driver))


def gpu_device_fds():
    """Return the /dev/dri and /dev/kgsl nodes this process holds open."""
    nodes = set()
    for entry in os.listdir("/proc/self/fd"):
        try:
            target = os.readlink("/proc/self/fd/" + entry)
        except OSError:
            continue
        if target.startswith(("/dev/dri/", "/dev/kgsl")):
            nodes.add(target)
    return sorted(nodes)


def load(name, soname):
    """Load an image-provided shared library by soname, then by lookup."""
    for candidate in (soname, ctypes.util.find_library(name)):
        if not candidate:
            continue
        try:
            return ctypes.CDLL(candidate)
        except OSError:
            continue
    raise Unavailable("shared library %s is not provided by the image" % soname)


def bind(lib, symbol, restype, argtypes):
    try:
        func = getattr(lib, symbol)
    except AttributeError as exc:
        raise Unavailable("symbol %s is missing" % symbol) from exc
    func.restype = restype
    func.argtypes = argtypes
    return func


class Gles:
    """Minimal GLES2 entry points used by the readback."""

    def __init__(self, lib):
        u, i, f, p = ctypes.c_uint, ctypes.c_int, ctypes.c_float, ctypes.c_void_p
        pu = ctypes.POINTER(ctypes.c_uint)
        pi = ctypes.POINTER(ctypes.c_int)
        self.GetString = bind(lib, "glGetString", ctypes.c_char_p, [u])
        self.GetError = bind(lib, "glGetError", u, [])
        self.CreateShader = bind(lib, "glCreateShader", u, [u])
        self.ShaderSource = bind(lib, "glShaderSource", None,
                                 [u, i, ctypes.POINTER(ctypes.c_char_p), pi])
        self.CompileShader = bind(lib, "glCompileShader", None, [u])
        self.GetShaderiv = bind(lib, "glGetShaderiv", None, [u, u, pi])
        self.GetShaderInfoLog = bind(lib, "glGetShaderInfoLog", None, [u, i, pi, ctypes.c_char_p])
        self.CreateProgram = bind(lib, "glCreateProgram", u, [])
        self.AttachShader = bind(lib, "glAttachShader", None, [u, u])
        self.BindAttribLocation = bind(lib, "glBindAttribLocation", None, [u, u, ctypes.c_char_p])
        self.LinkProgram = bind(lib, "glLinkProgram", None, [u])
        self.GetProgramiv = bind(lib, "glGetProgramiv", None, [u, u, pi])
        self.UseProgram = bind(lib, "glUseProgram", None, [u])
        self.GetUniformLocation = bind(lib, "glGetUniformLocation", i, [u, ctypes.c_char_p])
        self.Uniform4f = bind(lib, "glUniform4f", None, [i, f, f, f, f])
        self.GenTextures = bind(lib, "glGenTextures", None, [i, pu])
        self.BindTexture = bind(lib, "glBindTexture", None, [u, u])
        self.TexImage2D = bind(lib, "glTexImage2D", None, [u, i, i, i, i, i, u, u, p])
        self.TexParameteri = bind(lib, "glTexParameteri", None, [u, u, i])
        self.GenFramebuffers = bind(lib, "glGenFramebuffers", None, [i, pu])
        self.BindFramebuffer = bind(lib, "glBindFramebuffer", None, [u, u])
        self.FramebufferTexture2D = bind(lib, "glFramebufferTexture2D", None, [u, u, u, u, i])
        self.CheckFramebufferStatus = bind(lib, "glCheckFramebufferStatus", u, [u])
        self.Viewport = bind(lib, "glViewport", None, [i, i, i, i])
        self.ClearColor = bind(lib, "glClearColor", None, [f, f, f, f])
        self.Clear = bind(lib, "glClear", None, [u])
        self.VertexAttribPointer = bind(lib, "glVertexAttribPointer", None,
                                        [u, i, u, ctypes.c_ubyte, i, p])
        self.EnableVertexAttribArray = bind(lib, "glEnableVertexAttribArray", None, [u])
        self.DrawArrays = bind(lib, "glDrawArrays", None, [u, i, i])
        self.Finish = bind(lib, "glFinish", None, [])
        self.ReadPixels = bind(lib, "glReadPixels", None, [i, i, i, i, u, u, p])

    def check(self, step):
        error = self.GetError()
        if error != GL_NO_ERROR:
            raise Failure("%s raised GL error 0x%04x" % (step, error))


def egl_context(fd, size, version=2):
    """Create a GBM-backed GLES context (2 by default, 3 on request) and return its handles.

    Prefer a surfaceless context. Without EGL_KHR_surfaceless_context, make the
    context current on a size x size pbuffer, the render still targets the
    caller's framebuffer object.
    """
    gbm = load("gbm", "libgbm.so.1")
    egl = load("EGL", "libEGL.so.1")
    p = ctypes.c_void_p
    pi = ctypes.POINTER(ctypes.c_int32)
    gbm_create_device = bind(gbm, "gbm_create_device", p, [ctypes.c_int])
    get_proc = bind(egl, "eglGetProcAddress", p, [ctypes.c_char_p])
    get_display = bind(egl, "eglGetDisplay", p, [p])
    initialize = bind(egl, "eglInitialize", ctypes.c_uint, [p, pi, pi])
    query_string = bind(egl, "eglQueryString", ctypes.c_char_p, [p, ctypes.c_int32])
    bind_api = bind(egl, "eglBindAPI", ctypes.c_uint, [ctypes.c_uint])
    choose_config = bind(egl, "eglChooseConfig", ctypes.c_uint,
                         [p, pi, ctypes.POINTER(p), ctypes.c_int32, pi])
    create_context = bind(egl, "eglCreateContext", p, [p, p, p, pi])
    create_pbuffer = bind(egl, "eglCreatePbufferSurface", p, [p, p, pi])
    make_current = bind(egl, "eglMakeCurrent", ctypes.c_uint, [p, p, p, p])
    get_error = bind(egl, "eglGetError", ctypes.c_int32, [])

    device = gbm_create_device(fd)
    if not device:
        raise Failure("gbm_create_device failed on the selected render node")
    display = None
    address = get_proc(b"eglGetPlatformDisplayEXT")
    if address:
        platform_display = ctypes.CFUNCTYPE(p, ctypes.c_uint, p, pi)(address)
        display = platform_display(EGL_PLATFORM_GBM_KHR, device, None)
    if not display:
        display = get_display(device)
    if not display:
        raise Failure("no EGL display for the GBM device, eglGetError=0x%04x" % get_error())
    major, minor = ctypes.c_int32(), ctypes.c_int32()
    if not initialize(display, ctypes.byref(major), ctypes.byref(minor)):
        raise Failure("eglInitialize failed, eglGetError=0x%04x" % get_error())
    extensions = (query_string(display, EGL_EXTENSIONS) or b"").split()
    print("EGL_VERSION %d.%d" % (major.value, minor.value))
    print("EGL_VENDOR %s" % (query_string(display, EGL_VENDOR) or b"").decode("utf-8", "replace"))
    surfaceless = b"EGL_KHR_surfaceless_context" in extensions
    print("EGL surface=%s" % ("surfaceless" if surfaceless else "pbuffer"))
    if not bind_api(EGL_OPENGL_ES_API):
        raise Failure("eglBindAPI(OpenGL ES) failed, eglGetError=0x%04x" % get_error())
    # A surfaceless context needs no surface capability, the default
    # EGL_SURFACE_TYPE of EGL_WINDOW_BIT would exclude valid configs.
    attributes = (ctypes.c_int32 * 5)(EGL_RENDERABLE_TYPE,
                                      EGL_OPENGL_ES3_BIT if version >= 3 else EGL_OPENGL_ES2_BIT,
                                      EGL_SURFACE_TYPE,
                                      0 if surfaceless else EGL_PBUFFER_BIT, EGL_NONE)
    config, count = p(), ctypes.c_int32()
    if not choose_config(display, attributes, ctypes.byref(config), 1, ctypes.byref(count)) \
            or count.value < 1:
        raise Failure("no GLES%d-renderable EGL config, eglGetError=0x%04x" % (version, get_error()))
    context_attributes = (ctypes.c_int32 * 3)(EGL_CONTEXT_CLIENT_VERSION, version, EGL_NONE)
    context = create_context(display, config, None, context_attributes)
    if not context:
        raise Failure("eglCreateContext failed, eglGetError=0x%04x" % get_error())
    surface = None
    if not surfaceless:
        surface_attributes = (ctypes.c_int32 * 5)(EGL_WIDTH, size, EGL_HEIGHT, size, EGL_NONE)
        surface = create_pbuffer(display, config, surface_attributes)
        if not surface:
            raise Failure("eglCreatePbufferSurface failed, eglGetError=0x%04x" % get_error())
    if not make_current(display, surface, surface, context):
        raise Failure("%s eglMakeCurrent failed, eglGetError=0x%04x"
                      % ("surfaceless" if surfaceless else "pbuffer", get_error()))
    # Keep the libraries referenced for the process lifetime.
    return (gbm, egl, device, display, context, surface)


def compile_program(gl):
    program = gl.CreateProgram()
    for kind, source in ((GL_VERTEX_SHADER, VERTEX_SHADER), (GL_FRAGMENT_SHADER, FRAGMENT_SHADER)):
        shader = gl.CreateShader(kind)
        text = (ctypes.c_char_p * 1)(source)
        gl.ShaderSource(shader, 1, text, None)
        gl.CompileShader(shader)
        status = ctypes.c_int()
        gl.GetShaderiv(shader, GL_COMPILE_STATUS, ctypes.byref(status))
        if not status.value:
            log = ctypes.create_string_buffer(1024)
            gl.GetShaderInfoLog(shader, 1024, None, log)
            raise Failure("shader compile failed: %s" % log.value.decode("utf-8", "replace"))
        gl.AttachShader(program, shader)
    gl.BindAttribLocation(program, 0, b"pos")
    gl.LinkProgram(program)
    status = ctypes.c_int()
    gl.GetProgramiv(program, GL_LINK_STATUS, ctypes.byref(status))
    if not status.value:
        raise Failure("program link failed")
    gl.UseProgram(program)
    location = gl.GetUniformLocation(program, b"color")
    if location < 0:
        raise Failure("uniform color is not active in the linked program")
    gl.check("program setup")
    return location


def render(gl, location, vertices, size, frame):
    background, triangle = PALETTE[frame % len(PALETTE)]
    gl.ClearColor(*(c / 255.0 for c in background), 1.0)
    gl.Clear(GL_COLOR_BUFFER_BIT)
    gl.Uniform4f(location, *(c / 255.0 for c in triangle), 1.0)
    gl.VertexAttribPointer(0, 2, GL_FLOAT, 0, 0, ctypes.cast(vertices, ctypes.c_void_p))
    gl.EnableVertexAttribArray(0)
    gl.DrawArrays(GL_TRIANGLES, 0, 3)
    gl.Finish()
    gl.check("frame %d draw" % frame)
    return background, triangle


def read(gl, x, y, width, height):
    buf = (ctypes.c_ubyte * (width * height * 4))()
    gl.ReadPixels(x, y, width, height, GL_RGBA, GL_UNSIGNED_BYTE, buf)
    gl.check("glReadPixels")
    return bytes(buf)


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--device", default="auto",
                        help="render node, or auto for the first node of --driver")
    parser.add_argument("--driver", default="msm",
                        help="DRM driver owning the node: msm, or msm-kms for the KGSL path")
    parser.add_argument("--node-type", choices=("render", "card"), default="render",
                        help="auto-select a render node, or a KMS card node for the KGSL path")
    parser.add_argument("--frames", type=int, default=120)
    parser.add_argument("--size", type=int, default=64)
    args = parser.parse_args()
    if args.frames < 1 or not 16 <= args.size <= 4096:
        print("gles-readback: FAIL invalid --frames or --size")
        return FAIL
    size = args.size
    try:
        node, fd, name = select_node(args.device, args.driver, args.node_type)
        print("%s: %s" % (node, name))
        if name != args.driver:
            raise Failure("node %s is owned by DRM driver=%s, expected %s" % (node, name, args.driver))
        handles = egl_context(fd, size)
        gl = Gles(load("GLESv2", "libGLESv2.so.2"))
        for label, key in (("GL_VENDOR", GL_VENDOR), ("GL_RENDERER", GL_RENDERER),
                           ("GL_VERSION", GL_VERSION)):
            print("%s %s" % (label, (gl.GetString(key) or b"").decode("utf-8", "replace")))
        texture, framebuffer = ctypes.c_uint(), ctypes.c_uint()
        gl.GenTextures(1, ctypes.byref(texture))
        gl.BindTexture(GL_TEXTURE_2D, texture)
        gl.TexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST)
        gl.TexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST)
        gl.TexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, size, size, 0, GL_RGBA, GL_UNSIGNED_BYTE, None)
        gl.GenFramebuffers(1, ctypes.byref(framebuffer))
        gl.BindFramebuffer(GL_FRAMEBUFFER, framebuffer)
        gl.FramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, texture, 0)
        status = gl.CheckFramebufferStatus(GL_FRAMEBUFFER)
        if status != GL_FRAMEBUFFER_COMPLETE:
            raise Failure("RGBA8 texture framebuffer incomplete status=0x%04x" % status)
        gl.Viewport(0, 0, size, size)
        location = compile_program(gl)
        vertices = (ctypes.c_float * 6)(-0.5, -0.5, 0.5, -0.5, 0.0, 0.5)

        # Frame 0: every pixel must be the triangle or the background color and
        # the triangle must cover its geometric area (1/8 of the target).
        background, triangle = render(gl, location, vertices, size, 0)
        image = read(gl, 0, 0, size, size)
        # The device nodes held open while frame 0 is resident identify the
        # kernel driver that executed it.
        for path in gpu_device_fds():
            print("gpu-device-fd %s" % path)
        inside = other = 0
        for offset in range(0, len(image), 4):
            rgba = tuple(image[offset:offset + 4])
            if rgba == triangle + (255,):
                inside += 1
            elif rgba != background + (255,):
                other += 1
        expected = size * size / 8.0
        center, corner = (size // 2, size // 2), (1, 1)
        for x, y in (center, corner):
            pixel = image[(y * size + x) * 4:(y * size + x) * 4 + 4]
            print("pixel (%d,%d) = %d %d %d %d" % ((x, y) + tuple(pixel)))
        print("coverage triangle=%d expected=%.0f other=%d" % (inside, expected, other))
        if other or abs(inside - expected) > expected * 0.1:
            raise Failure("frame 0 readback differs from the rendered scene")

        start = time.monotonic()
        last = None
        for frame in range(1, args.frames + 1):
            background, triangle = render(gl, location, vertices, size, frame)
            last = tuple(read(gl, center[0], center[1], 1, 1))
            edge = tuple(read(gl, corner[0], corner[1], 1, 1))
            if last != triangle + (255,) or edge != background + (255,):
                raise Failure("frame %d readback center=%s corner=%s expected %s/%s"
                              % (frame, last, edge, triangle, background))
        elapsed = time.monotonic() - start
        print("%d frames in %.3f s (%.1f fps), last pixel %d %d %d"
              % (args.frames, elapsed, args.frames / elapsed if elapsed > 0 else 0.0,
                 last[0], last[1], last[2]))
        del handles
    except Unavailable as exc:
        print("gles-readback: SKIP %s" % exc)
        return SKIP
    except (Failure, OSError) as exc:
        print("gles-readback: FAIL %s" % exc)
        return FAIL
    print("gles-readback: PASS")
    return PASS


if __name__ == "__main__":
    sys.stdout.reconfigure(line_buffering=True)
    sys.exit(main())
