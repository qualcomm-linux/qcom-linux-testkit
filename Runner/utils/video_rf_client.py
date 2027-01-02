#!/usr/bin/env python3
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
"""Rotation and flip helpers of the V4L2 encoder suites, stdlib only.

  selftest                         print struct sizes and run the SPS parser self check
  ctrl-nodes ID [ID...]            encoder nodes (BITRATE present) answering QUERYCTRL
                                   for every ID; "node ID=min..max,def ..."; exit 1 if none;
                                   stderr: "OPENERR node ERRNO" per node that cannot be opened
  yuv OUT W H FRAMES               deterministic NV12 pattern that is asymmetric in x and y
  sps FILE avc|hevc                key=value: width, height (cropped), frames, idr_frames
  psnr-xform REF TEST W H ROT HF VF NFRAMES [CONV_PREFIX]
                                   luma PSNR of the decoded TEST (rotated size) against the
                                   input REF transformed on the host; the first case on a node
                                   learns the rotate=90 direction and the flip order into
                                   CONV_PREFIX.dir/.order, later cases must match; prints
                                   psnr_min, psnr_pixels, psnr_dir (cw|ccw|none), psnr_order
  flipmatch REF TEST W H HF VF FNUM FRAMES MINPSNR
                                   per frame PSNR against the unflipped and flipped input;
                                   prints first_flip_frame and the table
  nv12-crop IN OUT W H FRAMES      crop a decoder dump stored at an aligned size (16..128)
                                   to W x H NV12; prints decoded_dims, exit 1 if no layout fits
  sessions NODE avc|hevc W H MAX   hold up to MAX encoder sessions of W x H on NODE at once,
                                   each opened, formatted (S_FMT on both queues),
                                   cropped to W x H (S_SELECTION on OUTPUT), given
                                   the encode's 32 buffers per queue (REQBUFS) and
                                   started (STREAMON on both queues),
                                   until the driver refuses one for load (ENOMEM/ENOSPC at
                                   REQBUFS/STREAMON); prints "SESSCAP-HELD n=N" per held
                                   session as it goes, then "SESSCAP status=refused|all|
                                   error accepted=N [stage=S errno=E]", error for any other
                                   errno or a refused open
"""
import errno, fcntl, glob, math, os, struct, sys

BITRATE = 0x00990900 + 207
QC_FMT = "=II32siiiiI2I"
QC_SIZE = struct.calcsize(QC_FMT)
VIDIOC_QUERYCTRL = (3 << 30) | (QC_SIZE << 16) | (ord("V") << 8) | 36


def queryctrl(fd, cid, node="?"):
    buf = bytearray(struct.pack(QC_FMT, cid, 0, b"", 0, 0, 0, 0, 0, 0, 0))
    try:
        fcntl.ioctl(fd, VIDIOC_QUERYCTRL, buf)
    except OSError as e:
        sys.stderr.write("%s: QUERYCTRL 0x%x errno %s (%s)\n" % (node, cid, e.errno, os.strerror(e.errno or 0)))
        return None
    f = struct.unpack(QC_FMT, bytes(buf))
    if f[7] & 1:
        sys.stderr.write("%s: control 0x%x is disabled\n" % (node, cid))
        return None
    return f[3], f[4], f[6]


def cmd_ctrl_nodes(args):
    ids = [int(a, 0) for a in args]
    found = 0
    for node in sorted(glob.glob("/dev/video*")):
        try:
            fd = os.open(node, os.O_RDWR | os.O_NONBLOCK)
        except OSError as exc:
            # the codec drivers boot their firmware at the first open, so a
            # node that exists but cannot be opened is reported, not skipped
            sys.stderr.write("OPENERR %s %s\n" % (
                node, errno.errorcode.get(exc.errno, str(exc.errno))))
            continue
        try:
            if queryctrl(fd, BITRATE, node) is None:
                continue
            parts = []
            for cid in ids:
                q = queryctrl(fd, cid, node)
                if q is None:
                    break
                parts.append("0x%x=%d..%d,%d" % (cid, q[0], q[1], q[2]))
            else:
                print(node, " ".join(parts))
                found += 1
        finally:
            os.close(fd)
    return 0 if found else 1


def cmd_yuv(args):
    out, w, h, n = args[0], int(args[1]), int(args[2]), int(args[3])
    line = bytes((x * 180) // w for x in range(w))
    u = bytes(64 + (k * 100) // max(1, w // 2) for k in range(w // 2))
    with open(out, "wb") as f:
        for i in range(n):
            for r in range(h):
                shift = (r * 70) // h + i * 2
                f.write(line.translate(bytes((v + shift) & 0xFF for v in range(256))))
            for r in range(h // 2):
                row = bytearray(w)
                row[0::2] = u
                row[1::2] = bytes([192 - (r * 100) // max(1, h // 2)]) * (w // 2)
                f.write(bytes(row))
    return 0


class Bits:
    def __init__(self, data):
        self.d, self.p = data, 0

    def u(self, n):
        v = 0
        for _ in range(n):
            byte = self.d[self.p >> 3] if (self.p >> 3) < len(self.d) else 0
            v = (v << 1) | ((byte >> (7 - (self.p & 7))) & 1)
            self.p += 1
        return v

    def ue(self):
        z = 0
        while self.p < len(self.d) * 8 and self.u(1) == 0:
            z += 1
        return (1 << z) - 1 + (self.u(z) if z else 0)

    def se(self):
        k = self.ue()
        return (k + 1) // 2 if k & 1 else -(k // 2)


def unescape(b):
    return bytes(b).replace(b"\x00\x00\x03", b"\x00\x00")


def nal_list(data):
    pos, starts = 0, []
    while True:
        i = data.find(b"\x00\x00\x01", pos)
        if i < 0:
            break
        starts.append(i + 3)
        pos = i + 3
    for k, p in enumerate(starts):
        e = (data.find(b"\x00\x00\x01", p) if k + 1 < len(starts) else len(data))
        if e < 0:
            e = len(data)
        yield p, e


def skip_scaling(b, count):
    for _ in range(count):
        if b.u(1):
            size = 16 if count <= 6 else 64
            last = nxt = 8
            for _ in range(size):
                if nxt:
                    nxt = (last + b.se()) & 0xFF
                last = nxt or last


def parse_avc_sps(rbsp):
    b = Bits(rbsp)
    prof = b.u(8)
    b.u(16)
    b.ue()
    cf = 1
    if prof in (100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135):
        cf = b.ue()
        if cf == 3:
            b.u(1)
        b.ue(); b.ue(); b.u(1)
        if b.u(1):
            skip_scaling(b, 8 if cf != 3 else 12)
    b.ue()
    poc = b.ue()
    if poc == 0:
        b.ue()
    elif poc == 1:
        b.u(1); b.se(); b.se()
        for _ in range(b.ue()):
            b.se()
    b.ue(); b.u(1)
    wm, hm = b.ue() + 1, b.ue() + 1
    fmo = b.u(1)
    if not fmo:
        b.u(1)
    b.u(1)
    cl = cr = ct = cb = 0
    if b.u(1):
        cl, cr, ct, cb = b.ue(), b.ue(), b.ue(), b.ue()
    cux = 1 if cf in (0, 3) else 2
    cuy = (1 if cf in (0, 3) else 2) * (2 - fmo)
    return wm * 16 - cux * (cl + cr), hm * 16 * (2 - fmo) - cuy * (ct + cb)


def parse_hevc_sps(rbsp):
    b = Bits(rbsp)
    b.u(4)
    mx = b.u(3)
    b.u(1)
    b.u(96)
    pf = []
    for _ in range(mx):
        pf.append((b.u(1), b.u(1)))
    if mx > 0:
        for _ in range(mx, 8):
            b.u(2)
    for pp, lp in pf:
        if pp:
            b.u(88)
        if lp:
            b.u(8)
    b.ue()
    cf = b.ue()
    if cf == 3:
        b.u(1)
    w, h = b.ue(), b.ue()
    cl = cr = ct = cb = 0
    if b.u(1):
        cl, cr, ct, cb = b.ue(), b.ue(), b.ue(), b.ue()
    sx = 2 if cf in (1, 2) else 1
    sy = 2 if cf == 1 else 1
    return w - sx * (cl + cr), h - sy * (ct + cb)


def stream_info(data, codec):
    dims, frames, idr = None, 0, []
    for p, e in nal_list(data):
        if p >= len(data):
            continue
        hdr = data[p]
        if codec == "avc":
            t = hdr & 0x1F
            if t == 7 and dims is None:
                dims = parse_avc_sps(unescape(data[p + 1:e]))
            if t in (1, 5) and Bits(data[p + 1:p + 6]).ue() == 0:
                if t == 5:
                    idr.append(frames)
                frames += 1
        else:
            t = (hdr >> 1) & 0x3F
            if t == 33 and dims is None:
                dims = parse_hevc_sps(unescape(data[p + 2:e]))
            if (t <= 9 or 16 <= t <= 21) and len(data) > p + 2 and data[p + 2] & 0x80:
                if t in (19, 20):
                    idr.append(frames)
                frames += 1
    return dims, frames, idr


def cmd_sps(args):
    with open(args[0], "rb") as f:
        dims, frames, idr = stream_info(f.read(), args[1])
    if not dims:
        print("sps_found=0")
        return 1
    print("width=%d" % dims[0])
    print("height=%d" % dims[1])
    print("frames=%d" % frames)
    print("idr_frames=%s" % ",".join(str(i) for i in idr))
    return 0


def luma_frame(fh, idx, w, h):
    fh.seek(idx * (w * h * 3 // 2))
    d = fh.read(w * h)
    if len(d) != w * h:
        return None
    return [d[r * w:(r + 1) * w] for r in range(h)]


def hflip(rows):
    return [r[::-1] for r in rows]


def vflip(rows):
    return rows[::-1]


def rot_cw(rows):
    return [bytes(t) for t in zip(*rows[::-1])]


def rot_ccw(rows):
    return [bytes(t) for t in list(zip(*rows))[::-1]]


def rot180(rows):
    return [r[::-1] for r in rows[::-1]]


def variants(rows, rot, hf, vf):
    """(direction, order) -> transformed rows.

    The direction is the physical turn of this rotation (cw or ccw); order says
    whether the flips were applied before or after the turn."""
    def flips(x):
        if hf:
            x = hflip(x)
        if vf:
            x = vflip(x)
        return x
    out = {}
    if rot == 0:
        out[("none", "-")] = flips(rows)
    elif rot == 180:
        # rot180 is hflip+vflip, it commutes with the flips: one result only
        out[("none", "-")] = rot180(flips(rows))
    else:
        for d, fn in (("cw", rot_cw), ("ccw", rot_ccw)):
            out[(d, "flip-first")] = fn(flips(rows))
            out[(d, "rot-first")] = flips(fn(rows))
    return out


def opposite(d):
    return "ccw" if d == "cw" else "cw"


def conv_get(prefix, name):
    """Convention learned earlier on this node, or None."""
    if not prefix:
        return None
    try:
        with open("%s.%s" % (prefix, name)) as f:
            v = f.read().strip()
        return v or None
    except OSError:
        return None


def conv_put(prefix, name, value):
    """Publish the convention once, the first writer wins. Returns the value kept."""
    if not prefix:
        return value
    path = "%s.%s" % (prefix, name)
    tmp = "%s.%d.tmp" % (path, os.getpid())
    try:
        with open(tmp, "w") as f:
            f.write(value + "\n")
        try:
            os.link(tmp, path)
        except OSError:
            pass
    finally:
        try:
            os.unlink(tmp)
        except OSError:
            pass
    return conv_get(prefix, name) or value


def psnr_rows(a, b, stats=None):
    """Luma PSNR over a skewed grid: row r samples columns r%7, r%7+7, ..."""
    err = cnt = 0
    for r, (ra, rb) in enumerate(zip(a, b)):
        o = r % 7
        sa, sb = ra[o::7], rb[o::7]
        err += sum((x - y) ** 2 for x, y in zip(sa, sb))
        cnt += len(sa)
    if stats is not None:
        stats.append(cnt)
    if cnt == 0:
        return 0.0
    return 99.0 if err == 0 else 10 * math.log10(255.0 * 255.0 * cnt / err)


def cmd_psnr_xform(args):
    ref, test = args[0], args[1]
    w, h, rot, hf, vf, nf = (int(x) for x in args[2:8])
    prefix = args[8] if len(args) > 8 else ""
    tw, th = (h, w) if rot in (90, 270) else (w, h)
    tsz = tw * th * 3 // 2
    n_ref = os.path.getsize(ref) // (w * h * 3 // 2)
    n_test = os.path.getsize(test) // tsz
    n = min(nf, n_ref, n_test)
    print("test_frames=%d expected_frames>=%d" % (n_test, nf))
    if n < 1 or n_test < nf:
        print("psnr_frames=%d" % n)
        return 1
    # up to 8 frames spread over the clip, first and last included
    k = min(n, 8)
    idxs = sorted(set((i * (n - 1)) // (k - 1) if k > 1 else 0 for i in range(k)))
    # conventions pinned by an earlier case on this node: direction of rotate=90
    # and the flip/rotate order. An encoder must keep one convention.
    pin_dir = conv_get(prefix, "dir")
    pin_ord = conv_get(prefix, "order")
    want_dir = None
    if pin_dir and rot in (90, 270):
        want_dir = pin_dir if rot == 90 else opposite(pin_dir)
    want_ord = pin_ord if (pin_ord and rot in (90, 270) and (hf or vf)) else None
    print("pinned_dir90=%s pinned_order=%s" % (pin_dir or "none", pin_ord or "none"))
    with open(ref, "rb") as fr, open(test, "rb") as ft:
        first = luma_frame(fr, idxs[0], w, h)
        t0 = luma_frame(ft, idxs[0], tw, th)
        if first is None or t0 is None:
            return 1
        scores = {}
        for key, rows in variants(first, rot, hf, vf).items():
            if want_dir and key[0] != want_dir:
                continue
            if want_ord and key[1] != want_ord:
                continue
            scores[key] = psnr_rows(rows, t0)
            print("candidate %s/%s frame0 psnr=%.2f" % (key[0], key[1], scores[key]))
        key = max(scores, key=lambda x: scores[x])
        if rot in (90, 270):
            d90 = key[0] if rot == 90 else opposite(key[0])
            conv_put(prefix, "dir", d90)
            if hf or vf:
                conv_put(prefix, "order", key[1])
        worst = None
        stats = []
        for i in idxs:
            rows = luma_frame(fr, i, w, h)
            tr = luma_frame(ft, i, tw, th)
            if rows is None or tr is None:
                return 1
            p = psnr_rows(variants(rows, rot, hf, vf)[key], tr, stats)
            print("frame %d psnr=%.2f" % (i, p))
            worst = p if worst is None else min(worst, p)
    print("psnr_frames=%d" % len(idxs))
    print("psnr_pixels=%d" % sum(stats))
    print("psnr_min=%.2f" % worst)
    print("psnr_dir=%s" % key[0])
    print("psnr_order=%s" % key[1])
    return 0


def cmd_flipmatch(args):
    ref, test = args[0], args[1]
    w, h, hf, vf, fnum, nf = (int(x) for x in args[2:8])
    fsz = w * h * 3 // 2
    minp = float(args[8])
    n = min(nf, os.path.getsize(test) // fsz, os.path.getsize(ref) // fsz)
    print("frames=%d min_psnr=%.2f" % (n, minp))
    if n < 1:
        return 1
    flipped_from = None
    bad = []
    with open(ref, "rb") as fr, open(test, "rb") as ft:
        for i in range(n):
            a = luma_frame(fr, i, w, h)
            t = luma_frame(ft, i, w, h)
            pn = psnr_rows(a, t)
            pf = psnr_rows(variants(a, 0, hf, vf)[("none", "-")], t)
            is_flip = pf > pn and pf >= minp
            if i < fnum:
                if pn < minp:
                    bad.append(i)
            elif max(pn, pf) < minp:
                bad.append(i)
            print("frame %d psnr_noflip=%.2f psnr_flip=%.2f %s" % (i, pn, pf, "flip" if is_flip else "noflip"))
            if is_flip and flipped_from is None:
                flipped_from = i
            if not is_flip:
                flipped_from = None
    print("bad_frames=%s" % ",".join(str(b) for b in bad[:20]))
    print("bad_count=%d" % len(bad))
    print("first_flip_frame=%s" % ("" if flipped_from is None else flipped_from))
    return 0


def nv12_layout(size, w, h, nf):
    """Stored (width, height, frames) of a decoder dump of nf w x h frames."""
    cands = []
    for wa in (1, 16, 32, 64, 128):
        for ha in (1, 16, 32, 64):
            d = (-(-w // wa) * wa, -(-h // ha) * ha)
            if d not in cands:
                cands.append(d)
    for exact in (True, False):
        for cw, ch in cands:
            fs = cw * ch * 3 // 2
            if exact and size == fs * nf:
                return cw, ch, nf
            if not exact and size and size % fs == 0:
                return cw, ch, size // fs
    return None


def cmd_nv12_crop(args):
    src, dst = args[0], args[1]
    w, h, nf = (int(x) for x in args[2:5])
    size = os.path.getsize(src)
    lay = nv12_layout(size, w, h, nf)
    print("decoded_bytes=%d expected_frames=%d of %dx%d" % (size, nf, w, h))
    if lay is None:
        print("decoded_dims=none")
        return 1
    cw, ch, n = lay
    print("decoded_dims=%dx%d decoded_frames=%d" % (cw, ch, n))
    with open(src, "rb") as fi, open(dst, "wb") as fo:
        for _ in range(n):
            y = fi.read(cw * ch)
            uv = fi.read(cw * ch // 2)
            for r in range(h):
                fo.write(y[r * cw:r * cw + w])
            for r in range(h // 2):
                fo.write(uv[r * cw:r * cw + w])
    return 0


CAP_MP, OUT_MP, MEM_MMAP = 9, 10, 1
# struct v4l2_selection takes the single-planar type: VIDEO_OUTPUT (2)
SEL_OUT, SEL_TGT_CROP = 2, 0
FMT_SIZE, REQ_SIZE, SEL_SIZE = 208, 20, 64
VIDIOC_S_FMT = (3 << 30) | (FMT_SIZE << 16) | (ord("V") << 8) | 5
VIDIOC_S_SELECTION = (3 << 30) | (SEL_SIZE << 16) | (ord("V") << 8) | 95
VIDIOC_REQBUFS = (3 << 30) | (REQ_SIZE << 16) | (ord("V") << 8) | 8
VIDIOC_STREAMON = (1 << 30) | (4 << 16) | (ord("V") << 8) | 18
CODED = {"avc": b"H264", "hevc": b"HEVC"}
# A configured session the driver refuses for load: ENOMEM or ENOSPC from
# REQBUFS or STREAMON (the in-kernel iris driver sums the core load in
# queue_setup and again at STREAMON and returns ENOMEM over it). Opens are not
# a load refusal here: the probe stops at the instance capacity found by the
# open-only probe, so a refused open is below it. Any other errno (EINVAL from
# a failed firmware session open, ETIMEDOUT, EIO, EBUSY of an errored
# instance) is a failure, not the capacity.
LOAD_REFUSAL = (errno.ENOMEM, errno.ENOSPC)
# Buffers per queue, as the encode asks for (lib_video_rf.sh vrf_write_cfg
# InputBufferCount/OutputBufferCount), so the held sessions also hold the
# memory the overlapping encodes need.
ENC_BUFFERS = 32
LOAD_STAGES = ("REQBUFS", "STREAMON")


def fmt_mp(qtype, fourcc, w, h, sizeimage=0):
    b = bytearray(FMT_SIZE)
    struct.pack_into("=I", b, 0, qtype)
    struct.pack_into("=III", b, 8, w, h, struct.unpack("<I", fourcc)[0])
    if sizeimage:
        struct.pack_into("=I", b, 28, sizeimage)
        b[188] = 1
    return b


def sel_crop(w, h):
    b = bytearray(SEL_SIZE)
    struct.pack_into("=IIIiiII", b, 0, SEL_OUT, SEL_TGT_CROP, 0, 0, 0, w, h)
    return b


def encoder_session(node, codec, w, h):
    """Open one encoder session configured like the encode: S_FMT on both
    queues, the OUTPUT crop set to W x H (S_SELECTION, as the stateful encoder
    interface and the encode tool do: S_FMT of the raw queue leaves the coded
    size at the aligned height, 736 for 720, and the out-of-tree msm_vidc
    driver refuses that at STREAMON as an upscale), ENC_BUFFERS MMAP buffers
    each, STREAMON on both. Returns (fd, None) or (None, (stage, errno)); the fd is
    closed on a refusal."""
    try:
        fd = os.open(node, os.O_RDWR | os.O_NONBLOCK)
    except OSError as e:
        return None, ("open", e.errno)
    steps = [("S_FMT", VIDIOC_S_FMT, fmt_mp(CAP_MP, CODED[codec], w, h, w * h * 3 // 2)),
             ("S_FMT", VIDIOC_S_FMT, fmt_mp(OUT_MP, b"NV12", w, h)),
             ("S_SELECTION", VIDIOC_S_SELECTION, sel_crop(w, h)),
             ("REQBUFS", VIDIOC_REQBUFS, bytearray(struct.pack("=IIII4x", ENC_BUFFERS, OUT_MP, MEM_MMAP, 0))),
             ("REQBUFS", VIDIOC_REQBUFS, bytearray(struct.pack("=IIII4x", ENC_BUFFERS, CAP_MP, MEM_MMAP, 0))),
             ("STREAMON", VIDIOC_STREAMON, bytearray(struct.pack("=I", OUT_MP))),
             ("STREAMON", VIDIOC_STREAMON, bytearray(struct.pack("=I", CAP_MP)))]
    for stage, req, buf in steps:
        try:
            fcntl.ioctl(fd, req, buf)
        except OSError as e:
            os.close(fd)
            return None, (stage, e.errno)
    return fd, None


def cmd_sessions(args):
    node, codec, w, h, most = args[0], args[1], int(args[2]), int(args[3]), int(args[4])
    held, refusal = [], None
    while len(held) < most:
        fd, refusal = encoder_session(node, codec, w, h)
        if fd is None:
            break
        held.append(fd)
        # one line per held session, flushed, so a console cut by a reset
        # shows how far the probe got
        print("SESSCAP-HELD n=%d node=%s size=%dx%d codec=%s" % (len(held), node, w, h, codec), flush=True)
    for fd in held:
        os.close(fd)
    if refusal is None:
        print("SESSCAP status=all accepted=%d max=%d node=%s size=%dx%d codec=%s" % (len(held), most, node, w, h, codec))
        return 0
    name = errno.errorcode.get(refusal[1], str(refusal[1]))
    status = "refused" if refusal[0] in LOAD_STAGES and refusal[1] in LOAD_REFUSAL else "error"
    print("SESSCAP status=%s accepted=%d max=%d node=%s size=%dx%d codec=%s stage=%s errno=%s" % (
        status, len(held), most, node, w, h, codec, refusal[0], name))
    return 0 if status == "refused" else 1


def cmd_selftest(args):
    print("queryctrl_size=%d request=0x%08x" % (QC_SIZE, VIDIOC_QUERYCTRL))
    assert VIDIOC_S_SELECTION == 0xc040565f and len(sel_crop(1280, 720)) == SEL_SIZE
    rows = [bytes([1, 2, 3]), bytes([4, 5, 6])]
    assert rot_cw(rows) == [bytes([4, 1]), bytes([5, 2]), bytes([6, 3])]
    assert rot_ccw(rows) == [bytes([3, 6]), bytes([2, 5]), bytes([1, 4])]
    print("selftest=ok")
    return 0


def main(argv):
    cmds = {"selftest": cmd_selftest, "ctrl-nodes": cmd_ctrl_nodes, "yuv": cmd_yuv, "sps": cmd_sps,
            "psnr-xform": cmd_psnr_xform, "flipmatch": cmd_flipmatch, "nv12-crop": cmd_nv12_crop,
            "sessions": cmd_sessions}
    if len(argv) < 2 or argv[1] in ("-h", "--help"):
        print(__doc__)
        return 0 if len(argv) >= 2 else 2
    if argv[1] not in cmds:
        print("unknown command %s" % argv[1], file=sys.stderr)
        return 2
    try:
        return cmds[argv[1]](argv[2:])
    except (IndexError, ValueError, OSError) as exc:
        print("bad arguments or input: %s" % exc, file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
