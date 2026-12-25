#!/usr/bin/env python3
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
"""Bundled OpenCL compute client (ctypes, no third-party modules).

Runs one named case against the single Adreno GPU device and prints
machine-readable lines on stdout:

  INFO <text>
  CASE <name> PASS|FAIL|SKIP <detail>

Exit status: 0 when the case ran (verdict is in the CASE line), 2 for bad
arguments. Kernels are built at run time from the embedded OpenCL C source and
every build log is printed on failure.
"""
import argparse
import ctypes as C
import math
import os
import struct
import sys
import time

CL_SUCCESS = 0
CL_DEVICE_TYPE_GPU = 4
CL_DEVICE_TYPE = 0x1000
CL_DEVICE_NAME = 0x102B
CL_DEVICE_VERSION = 0x102F
CL_DEVICE_EXTENSIONS = 0x1030
CL_DEVICE_OPENCL_C_VERSION = 0x103D
CL_DEVICE_SVM_CAPABILITIES = 0x1053
CL_DEVICE_IMAGE_SUPPORT = 0x1016
CL_PLATFORM_NAME = 0x0902
CL_PROGRAM_BUILD_LOG = 0x1183
CL_MEM_READ_WRITE = 1
CL_MEM_READ_ONLY = 4
CL_MEM_COPY_HOST_PTR = 32
CL_MEM_SVM_FINE_GRAIN_BUFFER = 1 << 10
CL_MAP_READ = 1
CL_MAP_WRITE = 2
CL_RGBA = 0x10B5
CL_HALF_FLOAT = 0x10DD
CL_FLOAT = 0x10DE
CL_MEM_OBJECT_IMAGE2D = 0x10F1
SVM_COARSE = 1
SVM_FINE_BUFFER = 2


class Skip(Exception):
    pass


class Fail(Exception):
    pass


class ImageFormat(C.Structure):
    _fields_ = [("order", C.c_uint32), ("dtype", C.c_uint32)]


class ImageDesc(C.Structure):
    _fields_ = [("image_type", C.c_uint32), ("width", C.c_size_t),
                ("height", C.c_size_t), ("depth", C.c_size_t),
                ("array_size", C.c_size_t), ("row_pitch", C.c_size_t),
                ("slice_pitch", C.c_size_t), ("num_mip_levels", C.c_uint32),
                ("num_samples", C.c_uint32), ("buffer", C.c_void_p)]


def info(text):
    print("INFO " + text, flush=True)


def load_cl(path):
    try:
        lib = C.CDLL(path)
    except OSError as exc:
        raise Skip("cannot load %s: %s" % (path, exc))
    for fn in ("clCreateBuffer", "clCreateImage", "clCreateContext",
               "clCreateCommandQueue", "clCreateProgramWithSource",
               "clCreateKernel", "clEnqueueMapBuffer", "clSVMAlloc"):
        try:
            getattr(lib, fn).restype = C.c_void_p
        except AttributeError:
            pass
    return lib


class CL:
    def __init__(self, path):
        self.lib = load_cl(path)
        self.platform = None
        self.dev = None
        self.ctx = None
        self.queues = []
        self.objs = []
        self.version = (1, 0)
        self.exts = ""
        self.devname = ""

    def check(self, rc, what):
        if rc != CL_SUCCESS:
            raise Fail("%s failed rc=%d" % (what, rc))

    def dev_info(self, param, as_str=True):
        size = C.c_size_t(0)
        self.check(self.lib.clGetDeviceInfo(C.c_void_p(self.dev), param, 0, None,
                                            C.byref(size)), "clGetDeviceInfo size")
        buf = C.create_string_buffer(size.value)
        self.check(self.lib.clGetDeviceInfo(C.c_void_p(self.dev), param, size,
                                            buf, None), "clGetDeviceInfo")
        if as_str:
            return buf.value.decode("utf-8", "replace")
        return buf.raw

    def enumerate(self):
        n = C.c_uint32(0)
        rc = self.lib.clGetPlatformIDs(0, None, C.byref(n))
        if rc != CL_SUCCESS or n.value == 0:
            raise Skip("no OpenCL platform (clGetPlatformIDs rc=%d n=%d)" % (rc, n.value))
        plats = (C.c_void_p * n.value)()
        self.check(self.lib.clGetPlatformIDs(n, plats, None), "clGetPlatformIDs")
        gpus = []
        for p in plats:
            size = C.c_size_t(0)
            self.lib.clGetPlatformInfo(C.c_void_p(p), CL_PLATFORM_NAME, 0, None, C.byref(size))
            pb = C.create_string_buffer(max(size.value, 1))
            self.lib.clGetPlatformInfo(C.c_void_p(p), CL_PLATFORM_NAME, size, pb, None)
            nd = C.c_uint32(0)
            rc = self.lib.clGetDeviceIDs(C.c_void_p(p), CL_DEVICE_TYPE_GPU, 0, None, C.byref(nd))
            info("platform=%s gpu_devices=%d rc=%d" % (pb.value.decode(), nd.value if rc == 0 else 0, rc))
            if rc != CL_SUCCESS or nd.value == 0:
                continue
            devs = (C.c_void_p * nd.value)()
            self.check(self.lib.clGetDeviceIDs(C.c_void_p(p), CL_DEVICE_TYPE_GPU, nd, devs, None),
                       "clGetDeviceIDs")
            for d in devs:
                gpus.append((p, d))
        return gpus

    def select(self):
        gpus = self.enumerate()
        if not gpus:
            raise Skip("no CL_DEVICE_TYPE_GPU device")
        if len(gpus) != 1:
            raise Fail("expected exactly one GPU device, found %d" % len(gpus))
        self.platform, self.dev = gpus[0]
        self.devname = self.dev_info(CL_DEVICE_NAME)
        ver = self.dev_info(CL_DEVICE_VERSION)
        self.exts = self.dev_info(CL_DEVICE_EXTENSIONS)
        info("device=%s version=%s c_version=%s" % (
            self.devname, ver, self.dev_info(CL_DEVICE_OPENCL_C_VERSION)))
        info("extensions=%s" % self.exts)
        parts = ver.split()
        try:
            major, minor = parts[1].split(".")[:2]
            self.version = (int(major), int(minor))
        except (IndexError, ValueError):
            raise Fail("cannot parse CL_DEVICE_VERSION '%s'" % ver)
        if "adreno" not in self.devname.lower():
            raise Fail("GPU device name '%s' is not Adreno" % self.devname)

    def open(self, nqueues=1):
        err = C.c_int(0)
        devarr = (C.c_void_p * 1)(self.dev)
        self.ctx = self.lib.clCreateContext(None, 1, devarr, None, None, C.byref(err))
        self.check(err.value, "clCreateContext")
        for _ in range(nqueues):
            q = self.lib.clCreateCommandQueue(C.c_void_p(self.ctx), C.c_void_p(self.dev), 0, C.byref(err))
            self.check(err.value, "clCreateCommandQueue")
            self.queues.append(q)

    def build(self, src, options=""):
        err = C.c_int(0)
        s = C.c_char_p(src.encode())
        ln = C.c_size_t(len(src))
        prog = self.lib.clCreateProgramWithSource(C.c_void_p(self.ctx), 1, C.byref(s), C.byref(ln), C.byref(err))
        self.check(err.value, "clCreateProgramWithSource")
        devarr = (C.c_void_p * 1)(self.dev)
        rc = self.lib.clBuildProgram(C.c_void_p(prog), 1, devarr, options.encode(), None, None)
        size = C.c_size_t(0)
        self.lib.clGetProgramBuildInfo(C.c_void_p(prog), C.c_void_p(self.dev), CL_PROGRAM_BUILD_LOG, 0, None, C.byref(size))
        buf = C.create_string_buffer(max(size.value, 1))
        self.lib.clGetProgramBuildInfo(C.c_void_p(prog), C.c_void_p(self.dev), CL_PROGRAM_BUILD_LOG, size, buf, None)
        log = buf.value.decode("utf-8", "replace").strip()
        if rc != CL_SUCCESS:
            for line in log.splitlines()[:40]:
                info("build-log: " + line)
            raise Fail("clBuildProgram rc=%d options='%s'" % (rc, options))
        if log:
            info("build-log: " + log.splitlines()[0][:200])
        return prog

    def kernel(self, prog, name):
        err = C.c_int(0)
        k = self.lib.clCreateKernel(C.c_void_p(prog), name.encode(), C.byref(err))
        self.check(err.value, "clCreateKernel " + name)
        return k

    def arg(self, k, idx, value):
        if isinstance(value, C.c_void_p) or isinstance(value, int) and not isinstance(value, bool):
            if isinstance(value, int):
                value = C.c_void_p(value)
            rc = self.lib.clSetKernelArg(C.c_void_p(k), idx, C.sizeof(C.c_void_p), C.byref(value))
        else:
            rc = self.lib.clSetKernelArg(C.c_void_p(k), idx, C.sizeof(value), C.byref(value))
        self.check(rc, "clSetKernelArg %d" % idx)

    def buf(self, size, flags=CL_MEM_READ_WRITE, data=None):
        err = C.c_int(0)
        host = None
        if data is not None:
            host = C.c_char_p(data)
            flags |= CL_MEM_COPY_HOST_PTR
        m = self.lib.clCreateBuffer(C.c_void_p(self.ctx), flags, size, host, C.byref(err))
        self.check(err.value, "clCreateBuffer %d" % size)
        self.objs.append(m)
        return m

    def run(self, k, gws, lws=None, q=0):
        dims = len(gws)
        g = (C.c_size_t * dims)(*gws)
        l = (C.c_size_t * dims)(*lws) if lws else None
        self.check(self.lib.clEnqueueNDRangeKernel(C.c_void_p(self.queues[q]), C.c_void_p(k), dims,
                                                   None, g, l, 0, None, None), "clEnqueueNDRangeKernel")

    def finish(self, q=0):
        self.check(self.lib.clFinish(C.c_void_p(self.queues[q])), "clFinish")

    def read(self, mem, size, q=0):
        out = C.create_string_buffer(size)
        self.check(self.lib.clEnqueueReadBuffer(C.c_void_p(self.queues[q]), C.c_void_p(mem), 1, 0,
                                                size, out, 0, None, None), "clEnqueueReadBuffer")
        return out.raw

    def write(self, mem, data, q=0):
        self.check(self.lib.clEnqueueWriteBuffer(C.c_void_p(self.queues[q]), C.c_void_p(mem), 1, 0,
                                                 len(data), C.c_char_p(data), 0, None, None),
                   "clEnqueueWriteBuffer")

    def image(self, dtype, w, h, data):
        fmt = ImageFormat(CL_RGBA, dtype)
        desc = ImageDesc()
        desc.image_type = CL_MEM_OBJECT_IMAGE2D
        desc.width = w
        desc.height = h
        err = C.c_int(0)
        host = C.c_char_p(data) if data is not None else None
        flags = CL_MEM_READ_ONLY | CL_MEM_COPY_HOST_PTR if data is not None else CL_MEM_READ_WRITE
        im = self.lib.clCreateImage(C.c_void_p(self.ctx), flags, C.byref(fmt), C.byref(desc), host, C.byref(err))
        self.check(err.value, "clCreateImage")
        self.objs.append(im)
        return im

    def read_image(self, im, w, h, bpp, q=0):
        out = C.create_string_buffer(w * h * bpp)
        origin = (C.c_size_t * 3)(0, 0, 0)
        region = (C.c_size_t * 3)(w, h, 1)
        self.check(self.lib.clEnqueueReadImage(C.c_void_p(self.queues[q]), C.c_void_p(im), 1, origin,
                                               region, 0, 0, out, 0, None, None), "clEnqueueReadImage")
        return out.raw

    def close(self):
        for m in self.objs:
            try:
                self.lib.clReleaseMemObject(C.c_void_p(m))
            except Exception:
                pass
        for q in self.queues:
            try:
                self.lib.clReleaseCommandQueue(C.c_void_p(q))
            except Exception:
                pass
        if self.ctx:
            try:
                self.lib.clReleaseContext(C.c_void_p(self.ctx))
            except Exception:
                pass


def int_matrix(n, seed):
    return [float((i * 7 + j * 3 + seed) % 3) for i in range(n) for j in range(n)]


def ref_matmul(a, b, n):
    bt = [b[j::n] for j in range(n)]
    out = []
    for i in range(n):
        row = a[i * n:(i + 1) * n]
        for j in range(n):
            out.append(sum(x * y for x, y in zip(row, bt[j])))
    return out


def compare(got, want, tol, what):
    bad = 0
    first = None
    worst = 0.0
    for idx, (g, w) in enumerate(zip(got, want)):
        err = abs(g - w)
        lim = tol * max(1.0, abs(w))
        if err > worst:
            worst = err
        if not (err <= lim):
            bad += 1
            if first is None:
                first = (idx, g, w)
    if bad:
        raise Fail("%s mismatch: %d of %d elements differ, first idx=%d got=%r want=%r" % (
            what, bad, len(want), first[0], first[1], first[2]))
    return worst


MATMUL_SRC = """
%(pragma)s
__kernel void mm(__global const %(t)s *a, __global const %(t)s *b, __global %(t)s *c, int n)
{
    int j = get_global_id(0), i = get_global_id(1);
    %(t)s acc = 0;
    for (int k = 0; k < n; k++)
        acc += a[i * n + k] * b[k * n + j];
    c[i * n + j] = acc;
}
"""

IMAGE_SRC = """
__constant sampler_t smp = CLK_NORMALIZED_COORDS_FALSE | CLK_ADDRESS_CLAMP | CLK_FILTER_NEAREST;
__kernel void mmimg(__read_only image2d_t a, __read_only image2d_t b, __write_only image2d_t c, int n)
{
    int j = get_global_id(0), i = get_global_id(1);
    float4 acc = (float4)(0.0f);
    for (int kb = 0; kb < n / 4; kb++) {
        float4 av = read_imagef(a, smp, (int2)(kb, i));
        acc += av.x * read_imagef(b, smp, (int2)(j, 4 * kb));
        acc += av.y * read_imagef(b, smp, (int2)(j, 4 * kb + 1));
        acc += av.z * read_imagef(b, smp, (int2)(j, 4 * kb + 2));
        acc += av.w * read_imagef(b, smp, (int2)(j, 4 * kb + 3));
    }
    write_imagef(c, (int2)(j, i), acc);
}
"""

FFT_SRC = """
__kernel void stage_a(__global const float2 *x, __global float2 *t)
{
    /* t[n1][k2] = W_1024^(n1*k2) * sum_n2 x[n1 + 32*n2] * W_32^(n2*k2) */
    int n1 = get_global_id(0), k2 = get_global_id(1);
    float2 acc = (float2)(0.0f, 0.0f);
    for (int n2 = 0; n2 < 32; n2++) {
        float ang = -2.0f * M_PI_F * (float)((n2 * k2) & 31) / 32.0f;
        float2 w = (float2)(cos(ang), sin(ang));
        float2 v = x[n1 + 32 * n2];
        acc += (float2)(v.x * w.x - v.y * w.y, v.x * w.y + v.y * w.x);
    }
    float ang2 = -2.0f * M_PI_F * (float)((n1 * k2) & 1023) / 1024.0f;
    float2 tw = (float2)(cos(ang2), sin(ang2));
    t[n1 * 32 + k2] = (float2)(acc.x * tw.x - acc.y * tw.y, acc.x * tw.y + acc.y * tw.x);
}
__kernel void stage_b(__global const float2 *t, __global float2 *y)
{
    /* y[32*k1 + k2] = sum_n1 t[n1][k2] * W_32^(n1*k1) */
    int k1 = get_global_id(0), k2 = get_global_id(1);
    float2 acc = (float2)(0.0f, 0.0f);
    for (int n1 = 0; n1 < 32; n1++) {
        float ang = -2.0f * M_PI_F * (float)((n1 * k1) & 31) / 32.0f;
        float2 w = (float2)(cos(ang), sin(ang));
        float2 v = t[n1 * 32 + k2];
        acc += (float2)(v.x * w.x - v.y * w.y, v.x * w.y + v.y * w.x);
    }
    y[32 * k1 + k2] = acc;
}
"""

SVM_SRC = """
__kernel void mmacc(__global const float *a, __global const float *b, __global float *c, int n)
{
    int j = get_global_id(0), i = get_global_id(1);
    float acc = 0.0f;
    for (int k = 0; k < n; k++)
        acc += a[i * n + k] * b[k * n + j];
    c[i * n + j] += acc;
}
"""


def case_enumerate(cl, args):
    return "one Adreno GPU device, OpenCL %d.%d" % cl.version


def case_matmul(cl, args, half):
    n = args.size
    if half and "cl_khr_fp16" not in cl.exts.split():
        raise Skip("cl_khr_fp16 not advertised by device")
    a, b = int_matrix(n, 1), int_matrix(n, 2)
    t = "half" if half else "float"
    pragma = "#pragma OPENCL EXTENSION cl_khr_fp16 : enable" if half else ""
    if half:
        pack = lambda v: struct.pack("<%de" % len(v), *v)
        unpack = lambda raw: struct.unpack("<%de" % (len(raw) // 2), raw)
        esz = 2
    else:
        pack = lambda v: struct.pack("<%df" % len(v), *v)
        unpack = lambda raw: struct.unpack("<%df" % (len(raw) // 4), raw)
        esz = 4
    prog = cl.build(MATMUL_SRC % {"t": t, "pragma": pragma})
    k = cl.kernel(prog, "mm")
    ba = cl.buf(n * n * esz, CL_MEM_READ_ONLY, pack(a))
    bb = cl.buf(n * n * esz, CL_MEM_READ_ONLY, pack(b))
    bc = cl.buf(n * n * esz)
    cl.arg(k, 0, ba)
    cl.arg(k, 1, bb)
    cl.arg(k, 2, bc)
    cl.arg(k, 3, C.c_int(n))
    t0 = time.time()
    cl.run(k, (n, n))
    cl.finish()
    dt = time.time() - t0
    got = unpack(cl.read(bc, n * n * esz))
    want = ref_matmul(a, b, n)
    worst = compare(got, want, args.fp16_tol if half else 0.0, "matmul " + t)
    return "n=%d %s max_abs_err=%g time_ms=%.2f" % (n, t, worst, dt * 1000)


def case_image(cl, args, half):
    n = args.size
    if not int(C.c_uint32.from_buffer_copy(cl.dev_info(CL_DEVICE_IMAGE_SUPPORT, False)[:4]).value):
        raise Skip("CL_DEVICE_IMAGE_SUPPORT is false")
    a, b = int_matrix(n, 1), int_matrix(n, 2)
    w = n // 4
    if half:
        pack = lambda v: struct.pack("<%de" % len(v), *v)
        unpack = lambda raw: struct.unpack("<%de" % (len(raw) // 2), raw)
        dtype, bpp = CL_HALF_FLOAT, 8
    else:
        pack = lambda v: struct.pack("<%df" % len(v), *v)
        unpack = lambda raw: struct.unpack("<%df" % (len(raw) // 4), raw)
        dtype, bpp = CL_FLOAT, 16
    prog = cl.build(IMAGE_SRC)
    k = cl.kernel(prog, "mmimg")
    ia = cl.image(dtype, w, n, pack(a))
    ib = cl.image(dtype, w, n, pack(b))
    ic = cl.image(dtype, w, n, None)
    cl.arg(k, 0, ia)
    cl.arg(k, 1, ib)
    cl.arg(k, 2, ic)
    cl.arg(k, 3, C.c_int(n))
    t0 = time.time()
    cl.run(k, (w, n))
    cl.finish()
    dt = time.time() - t0
    got = unpack(cl.read_image(ic, w, n, bpp))
    want = ref_matmul(a, b, n)
    worst = compare(got, want, args.fp16_tol if half else 0.0, "image matmul")
    return "n=%d RGBA %s max_abs_err=%g time_ms=%.2f" % (n, "half" if half else "float", worst, dt * 1000)


def case_fft(cl, args):
    n = 1024
    xs = []
    state = 12345
    for _ in range(2 * n):
        state = (state * 1103515245 + 12345) & 0x7FFFFFFF
        xs.append(state / float(0x3FFFFFFF) - 1.0)
    prog = cl.build(FFT_SRC)
    ka = cl.kernel(prog, "stage_a")
    kb = cl.kernel(prog, "stage_b")
    bx = cl.buf(n * 8, CL_MEM_READ_ONLY, struct.pack("<%df" % (2 * n), *xs))
    bt = cl.buf(n * 8)
    by = cl.buf(n * 8)
    cl.arg(ka, 0, bx)
    cl.arg(ka, 1, bt)
    cl.arg(kb, 0, bt)
    cl.arg(kb, 1, by)
    t0 = time.time()
    cl.run(ka, (32, 32))
    cl.run(kb, (32, 32))
    cl.finish()
    dt = time.time() - t0
    got = struct.unpack("<%df" % (2 * n), cl.read(by, n * 8))
    tw = [(math.cos(-2 * math.pi * i / n), math.sin(-2 * math.pi * i / n)) for i in range(n)]
    worst = 0.0
    peak = 0.0
    for k in range(n):
        re = im = 0.0
        for j in range(n):
            c, s = tw[(j * k) % n]
            xr, xi = xs[2 * j], xs[2 * j + 1]
            re += xr * c - xi * s
            im += xr * s + xi * c
        peak = max(peak, math.hypot(re, im))
        err = math.hypot(got[2 * k] - re, got[2 * k + 1] - im)
        worst = max(worst, err)
    rel = worst / peak if peak else float("inf")
    if not rel <= args.fft_tol:
        raise Fail("fft N=1024 max error %g relative to peak %g is %g, tolerance %g" % (worst, peak, rel, args.fft_tol))
    return "N=1024 radix-32x32 max_abs_err=%g peak=%g rel=%g time_ms=%.2f" % (worst, peak, rel, dt * 1000)


def case_svm(cl, args, fine):
    if cl.version < (2, 0):
        raise Skip("SVM needs OpenCL >= 2.0, device reports %d.%d" % cl.version)
    caps = struct.unpack("<Q", cl.dev_info(CL_DEVICE_SVM_CAPABILITIES, False)[:8])[0]
    info("svm_capabilities=0x%x" % caps)
    need = SVM_FINE_BUFFER if fine else SVM_COARSE
    if not caps & need:
        raise Skip("CL_DEVICE_SVM_CAPABILITIES 0x%x lacks %s grain buffer" % (caps, "fine" if fine else "coarse"))
    lib = cl.lib
    lib.clSVMAlloc.argtypes = [C.c_void_p, C.c_uint64, C.c_size_t, C.c_uint32]
    lib.clSVMAlloc.restype = C.c_void_p
    n = min(args.size, 128)
    nbytes = n * n * 4
    flags = CL_MEM_READ_WRITE | (CL_MEM_SVM_FINE_GRAIN_BUFFER if fine else 0)
    ptrs = []
    for _ in range(3):
        p = lib.clSVMAlloc(C.c_void_p(cl.ctx), flags, nbytes, 0)
        if not p:
            raise Fail("clSVMAlloc(%d, fine=%s) returned NULL" % (nbytes, fine))
        ptrs.append(p)
    q = C.c_void_p(cl.queues[0])
    try:
        a, b = int_matrix(n, 1), int_matrix(n, 2)

        def hostfill(p, vals):
            raw = struct.pack("<%df" % len(vals), *vals)
            if not fine:
                rc = lib.clEnqueueSVMMap(q, 1, CL_MAP_WRITE, C.c_void_p(p), nbytes, 0, None, None)
                cl.check(rc, "clEnqueueSVMMap")
            C.memmove(p, raw, nbytes)
            if not fine:
                cl.check(lib.clEnqueueSVMUnmap(q, C.c_void_p(p), 0, None, None), "clEnqueueSVMUnmap")

        hostfill(ptrs[0], a)
        hostfill(ptrs[1], b)
        hostfill(ptrs[2], [0.0] * (n * n))
        prog = cl.build(SVM_SRC, "-cl-std=CL2.0")
        k = cl.kernel(prog, "mmacc")
        for idx, p in enumerate(ptrs):
            cl.check(lib.clSetKernelArgSVMPointer(C.c_void_p(k), idx, C.c_void_p(p)), "clSetKernelArgSVMPointer")
        cl.arg(k, 3, C.c_int(n))
        rounds = 3
        for _ in range(rounds):
            cl.run(k, (n, n))
        cl.finish()
        if not fine:
            cl.check(lib.clEnqueueSVMMap(q, 1, CL_MAP_READ, C.c_void_p(ptrs[2]), nbytes, 0, None, None), "clEnqueueSVMMap")
        got = struct.unpack("<%df" % (n * n), C.string_at(ptrs[2], nbytes))
        if not fine:
            cl.check(lib.clEnqueueSVMUnmap(q, C.c_void_p(ptrs[2]), 0, None, None), "clEnqueueSVMUnmap")
        want = [rounds * v for v in ref_matmul(a, b, n)]
        compare(got, want, 0.0, "svm cumulative matmul")
    finally:
        cl.finish()
        for p in ptrs:
            lib.clSVMFree(C.c_void_p(cl.ctx), C.c_void_p(p))
    return "n=%d %s-grain, %d accumulating launches match %dx(A*B)" % (n, "fine" if fine else "coarse", rounds, rounds)


def pattern(size, salt):
    block = bytes(((i * 131 + salt) & 255) for i in range(256))
    return (block * (size // 256 + 1))[:size]


def case_copy(cl, args):
    lib = cl.lib
    lib.clEnqueueMapBuffer.restype = C.c_void_p
    q = C.c_void_p(cl.queues[0])
    sizes = []
    s = 4096
    while s <= args.copy_max:
        sizes.append(s)
        s *= 16
    if args.copy_max not in sizes:
        sizes.append(args.copy_max)
    done = []
    for size in sizes:
        src = cl.buf(size)
        dst = cl.buf(size)
        p1 = pattern(size, 17)
        cl.write(src, p1)
        cl.check(lib.clEnqueueCopyBuffer(q, C.c_void_p(src), C.c_void_p(dst), 0, 0, size, 0, None, None),
                 "clEnqueueCopyBuffer")
        cl.finish()
        if cl.read(dst, size) != p1:
            raise Fail("copy of %d bytes: destination differs from source pattern" % size)
        err = C.c_int(0)
        ptr = lib.clEnqueueMapBuffer(q, C.c_void_p(src), 1, CL_MAP_WRITE, 0, size, 0, None, None, C.byref(err))
        cl.check(err.value, "clEnqueueMapBuffer write")
        p2 = pattern(size, 91)
        C.memmove(ptr, p2, size)
        cl.check(lib.clEnqueueUnmapMemObject(q, C.c_void_p(src), C.c_void_p(ptr), 0, None, None), "clEnqueueUnmapMemObject")
        cl.check(lib.clEnqueueCopyBuffer(q, C.c_void_p(src), C.c_void_p(dst), 0, 0, size, 0, None, None),
                 "clEnqueueCopyBuffer 2")
        ptr = lib.clEnqueueMapBuffer(q, C.c_void_p(dst), 1, CL_MAP_READ, 0, size, 0, None, None, C.byref(err))
        cl.check(err.value, "clEnqueueMapBuffer read")
        same = C.string_at(ptr, size) == p2
        cl.check(lib.clEnqueueUnmapMemObject(q, C.c_void_p(dst), C.c_void_p(ptr), 0, None, None), "clEnqueueUnmapMemObject")
        cl.finish()
        if not same:
            raise Fail("map-write then copy of %d bytes: mapped destination differs" % size)
        done.append(size)
        info("copy size=%d verified (write/copy/read and map-write/copy/map-read)" % size)
    return "sizes=%s" % ",".join(str(x) for x in done)


def wait_start_gate(args):
    # Optional start gate: announce readiness (program built, buffers filled),
    # then poll for the go file so several processes begin the timed launch
    # phase together instead of one after another.
    if not args.ready_file:
        return
    open(args.ready_file, "w").close()
    if not args.go_file:
        return
    deadline = time.monotonic() + args.gate_timeout
    while not os.path.exists(args.go_file):
        if time.monotonic() > deadline:
            raise Fail("start gate %s not released within %ds" % (args.go_file, args.gate_timeout))
        time.sleep(0.005)


def case_multi_queue(cl, args):
    import threading
    n = args.size
    nq = args.queues
    prog = cl.build(MATMUL_SRC % {"t": "float", "pragma": ""})
    jobs = []
    for q in range(nq):
        a, b = int_matrix(n, q + 1), int_matrix(n, q + 5)
        k = cl.kernel(prog, "mm")
        ba = cl.buf(n * n * 4, CL_MEM_READ_ONLY, struct.pack("<%df" % (n * n), *a))
        bb = cl.buf(n * n * 4, CL_MEM_READ_ONLY, struct.pack("<%df" % (n * n), *b))
        bc = cl.buf(n * n * 4)
        cl.arg(k, 0, ba)
        cl.arg(k, 1, bb)
        cl.arg(k, 2, bc)
        cl.arg(k, 3, C.c_int(n))
        jobs.append((k, bc, ref_matmul(a, b, n)))
    errors = {}
    barrier = threading.Barrier(nq)

    def worker(q):
        k, bc, want = jobs[q]
        try:
            barrier.wait()
            for _ in range(args.reps):
                cl.run(k, (n, n), None, q)
            cl.finish(q)
            got = struct.unpack("<%df" % (n * n), cl.read(bc, n * n * 4, q))
            compare(got, want, 0.0, "queue %d matmul" % q)
        except Exception as exc:
            errors[q] = str(exc)

    threads = [threading.Thread(target=worker, args=(q,)) for q in range(nq)]
    wait_start_gate(args)
    t0 = time.monotonic()
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    t1 = time.monotonic()
    dt = t1 - t0
    info("WINDOW %.6f %.6f" % (t0, t1))
    for q in range(nq):
        info("queue %d: %s" % (q, errors.get(q, "ok")))
    if errors:
        raise Fail("%d of %d queues failed, first: %s" % (len(errors), nq, errors[sorted(errors)[0]]))
    return "queues=%d n=%d reps=%d all results exact time_ms=%.2f" % (nq, n, args.reps, dt * 1000)


CASES = {
    "multi_queue_matmul": case_multi_queue,
    "enumerate": lambda cl, a: case_enumerate(cl, a),
    "matmul_fp32": lambda cl, a: case_matmul(cl, a, False),
    "matmul_fp16": lambda cl, a: case_matmul(cl, a, True),
    "image_matmul_float": lambda cl, a: case_image(cl, a, False),
    "image_matmul_half": lambda cl, a: case_image(cl, a, True),
    "fft_1d_radix32": case_fft,
    "svm_coarse": lambda cl, a: case_svm(cl, a, False),
    "svm_fine": lambda cl, a: case_svm(cl, a, True),
    "buffer_copy": case_copy,
}


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--case", required=True, help="one of: " + ",".join(CASES))
    ap.add_argument("--lib", default="libOpenCL.so.1")
    ap.add_argument("--size", type=int, default=128)
    ap.add_argument("--fp16-tol", type=float, default=0.001)
    ap.add_argument("--fft-tol", type=float, default=0.001)
    ap.add_argument("--queues", type=int, default=1)
    ap.add_argument("--ready-file", default="")
    ap.add_argument("--go-file", default="")
    ap.add_argument("--gate-timeout", type=int, default=120)
    ap.add_argument("--reps", type=int, default=4)
    ap.add_argument("--copy-max", type=int, default=64 * 1024 * 1024)
    args = ap.parse_args()
    if args.case not in CASES:
        print("unknown case %s" % args.case, file=sys.stderr)
        return 2
    if args.size < 4 or args.size % 4:
        print("--size must be a positive multiple of 4", file=sys.stderr)
        return 2
    cl = None
    try:
        cl = CL(args.lib)
        cl.select()
        cl.open(max(1, args.queues))
        detail = CASES[args.case](cl, args)
        print("CASE %s PASS %s" % (args.case, detail), flush=True)
    except Skip as exc:
        print("CASE %s SKIP %s" % (args.case, exc), flush=True)
    except Fail as exc:
        print("CASE %s FAIL %s" % (args.case, exc), flush=True)
    except Exception as exc:  # report unexpected client errors as FAIL
        print("CASE %s FAIL client error %s: %s" % (args.case, type(exc).__name__, exc), flush=True)
    finally:
        if cl is not None:
            cl.close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
