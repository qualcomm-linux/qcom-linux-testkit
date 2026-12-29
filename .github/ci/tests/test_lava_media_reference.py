# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

"""Offline tests of the media reference builder, no credentials, network or FFmpeg."""

from contextlib import redirect_stderr, redirect_stdout
import hashlib
import io
import json
from pathlib import Path
import os
import shutil
import subprocess
import sys
import tarfile
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / ".github/workflows"))
import lava_media_reference as reference  # noqa: E402

FRAMES = ["0123456789abcdef0123456789abcdef", "fedcba9876543210fedcba9876543210"]
FRAMEMD5 = ("#format: frame checksums\n#version: 2\n#hash: MD5\n#software: Lavf\n#tb 0: 1/25\n"
            "#media_type 0: video\n#codec_id 0: rawvideo\n#dimensions 0: 256x144\n"
            "#sar 0: 1/1\n#stream#, dts,        pts, duration,     size, hash\n"
            f"0,          0,          0,        1,    55296, {FRAMES[0]}\n"
            f"0,          1,          1,        1,    55296, {FRAMES[1]}\n")


def make_pack(path, members):
    with tarfile.open(path, "w:gz") as pack:
        for name, data in members.items():
            info = tarfile.TarInfo(name)
            info.size = len(data)
            pack.addfile(info, io.BytesIO(data))
    return hashlib.sha256(path.read_bytes()).hexdigest()


def fake_tools(command, **_):
    if command[0] == "ffprobe":
        stream = dict(codec_name="h264", width=256, height=144, pix_fmt="yuv420p", color_range="tv")
        return subprocess.CompletedProcess(command, 0, json.dumps(dict(streams=[stream])), "")
    if "-version" in command:
        return subprocess.CompletedProcess(command, 0, "ffmpeg version 6.1.1-3ubuntu5 Copyright\n", "")
    return subprocess.CompletedProcess(command, 0, FRAMEMD5, "")


class MediaReferenceTest(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.root = Path(self.temporary.name)
        self.source = self.root / "source.tar.gz"
        self.clip = b"\x00\x00\x00\x01h264 clip"
        self.sha = make_pack(self.source, {"clips/256_144p_h264.h264": self.clip, "clips/other.ivf": b"vp9"})

    def tearDown(self):
        self.temporary.cleanup()

    def download(self, url, download_path=None, access=None):
        download_path.write_bytes(self.source.read_bytes())
        return dict(sha256sum=self.sha, bytes=self.source.stat().st_size)

    def run_main(self, *args):
        out, err = io.StringIO(), io.StringIO()
        with redirect_stdout(out), redirect_stderr(err):
            status = reference.main(list(args))
        return status, out.getvalue(), err.getvalue()

    def test_media_pack_must_be_a_configured_tar_archive(self):
        config = dict(media_urls=dict(video="https://example.invalid/test/video_clips_iris.tar.gz",
                                      stressapptest="https://example.invalid/test/Kernel/stressapptest"))
        self.assertTrue(reference.media_url(config, "video").endswith("video_clips_iris.tar.gz"))
        with self.assertRaisesRegex(ValueError, "not a tar archive"):
            reference.media_url(config, "stressapptest")
        with self.assertRaisesRegex(ValueError, "No media pack"):
            reference.media_url(config, "https://example.invalid/free.tar.gz")

    def test_configured_video_pack_is_the_one_lava_jobs_stage(self):
        config = json.loads(reference.CONFIG.read_text())
        self.assertTrue(reference.media_url(config, "video").endswith("/video_clips_iris.tar.gz"))

    def test_clip_names_are_plain_unique_file_names(self):
        self.assertEqual(reference.clip_names(" a.h264, b.ivf ,"), ["a.h264", "b.ivf"])
        for bad in ("../a.h264", "dir/a.h264", "", "a.h264,a.h264", ".hidden"):
            with self.assertRaises(ValueError, msg=bad):
                reference.clip_names(bad)

    def test_extraction_uses_file_names_only_and_rejects_ambiguity(self):
        out = self.root / "out"
        out.mkdir()
        archive = self.root / "pack.tar.gz"
        make_pack(archive, {"../../escape/a.h264": b"data", "clips/b.ivf": b"vp9"})
        reference.extract_clips(archive, {"a.h264"}, out)
        self.assertEqual(sorted(p.name for p in out.iterdir()), ["a.h264"])
        self.assertFalse((self.root / "escape").exists())
        make_pack(archive, {"x/a.h264": b"1", "y/a.h264": b"2"})
        with self.assertRaisesRegex(ValueError, "more than once"):
            reference.extract_clips(archive, {"a.h264"}, self.root)
        with self.assertRaisesRegex(ValueError, "not in the pack: c.h265"):
            reference.extract_clips(archive, {"c.h265"}, self.root)

    def test_link_members_are_refused(self):
        archive = self.root / "link.tar.gz"
        with tarfile.open(archive, "w:gz") as pack:
            info = tarfile.TarInfo("clips/a.h264")
            info.type, info.linkname = tarfile.SYMTYPE, "/etc/passwd"
            pack.addfile(info)
        with self.assertRaisesRegex(ValueError, "not a regular file"):
            reference.extract_clips(archive, {"a.h264"}, self.root)

    def test_framemd5_frame_lines_give_the_md5s_in_order(self):
        self.assertEqual(reference.parse_framemd5(FRAMEMD5, "a.h264"), FRAMES)
        with self.assertRaisesRegex(ValueError, "Unexpected framemd5 line"):
            reference.parse_framemd5("0, 0, 0, 1, 10, NOTHEX\n", "a.h264")
        with self.assertRaisesRegex(ValueError, "Unexpected framemd5 line"):
            reference.parse_framemd5(f"1, 0, 0, 1, 10, {FRAMES[0]}\n", "a.h264")
        with self.assertRaisesRegex(ValueError, "decoded no frame"):
            reference.parse_framemd5("#hash: MD5\n", "a.h264")

    def test_manifest_has_the_lines_the_suite_parser_reads(self):
        with patch.object(reference.preparation, "check_download", side_effect=self.download), \
                patch.object(reference.subprocess, "run", side_effect=fake_tools):
            status, out, err = self.run_main("--media", "video", "--sha256", self.sha,
                                             "--clips", "256_144p_h264.h264", "--output", str(self.root / "m"))
        self.assertEqual(status, 0, err)
        text = (self.root / "m/reference_manifest.txt").read_text()
        self.assertIn(text, out)
        lines = [line for line in text.splitlines() if not line.startswith("#")]
        self.assertEqual(lines[0], f"pack video_clips_iris.tar.gz {self.sha}")
        clip_sha = hashlib.sha256(self.clip).hexdigest()
        self.assertEqual(lines[1], f"clip 256_144p_h264.h264 {clip_sha} h264 256 144 2")
        self.assertEqual(lines[2:], [f"256_144p_h264.h264 {i} {md5}" for i, md5 in enumerate(FRAMES)])
        self.assertIn("# FFmpeg: ffmpeg version 6.1.1-3ubuntu5", text)
        self.assertIn("-fps_mode passthrough -pix_fmt yuv420p -f framemd5 -", text)
        self.assertEqual(sorted(p.name for p in (self.root / "m").iterdir()), ["reference_manifest.txt"])

    def test_ffmpeg_without_fps_mode_uses_vsync_passthrough(self):
        calls = []

        def tools(command, **kwargs):
            calls.append(command)
            if "-fps_mode" in command:
                return subprocess.CompletedProcess(command, 1, "", "Unrecognized option 'fps_mode'.\n")
            return fake_tools(command, **kwargs)
        with patch.object(reference.subprocess, "run", side_effect=tools):
            hashes, options = reference.frame_md5s(Path("a.h264"))
        self.assertEqual(hashes, FRAMES)
        self.assertEqual(options, reference.LEGACY_FRAMEMD5)
        self.assertIn("-vsync 0 -pix_fmt yuv420p", reference.render("p.tar.gz", "0" * 64, [], "v", options))
        self.assertEqual(len(calls), 2)

    def test_unpinned_pack_writes_no_manifest(self):
        with patch.object(reference.preparation, "check_download", side_effect=self.download), \
                patch.object(reference.subprocess, "run", side_effect=fake_tools):
            status, _, err = self.run_main("--media", "video", "--sha256", "0" * 64,
                                           "--clips", "256_144p_h264.h264", "--output", str(self.root / "m"))
        self.assertEqual(status, 1)
        self.assertIn("no manifest is written for an unpinned pack", err)
        self.assertFalse((self.root / "m").exists())

    def test_invalid_pin_is_refused_before_any_download(self):
        with patch.object(reference.preparation, "check_download") as download:
            status, _, err = self.run_main("--media", "video", "--sha256", "not-a-sha",
                                           "--clips", "a.h264", "--output", str(self.root / "m"))
        self.assertEqual(status, 1)
        self.assertIn("64 lowercase hex", err)
        download.assert_not_called()

    def test_unsupported_codec_fails(self):
        def tools(command, **kwargs):
            if command[0] == "ffprobe":
                stream = dict(codec_name="mpeg4", width=256, height=144, pix_fmt="yuv420p")
                return subprocess.CompletedProcess(command, 0, json.dumps(dict(streams=[stream])), "")
            return fake_tools(command, **kwargs)
        with patch.object(reference.preparation, "check_download", side_effect=self.download), \
                patch.object(reference.subprocess, "run", side_effect=tools):
            status, _, err = self.run_main("--media", "video", "--sha256", self.sha,
                                           "--clips", "256_144p_h264.h264", "--output", str(self.root / "m"))
        self.assertEqual(status, 1)
        self.assertIn("'mpeg4' is not one of", err)

    def test_converted_formats_are_never_pinned(self):
        for pix_fmt, color_range in (("yuv420p10le", "tv"), ("yuv422p", "tv"), ("yuvj420p", "pc"), ("yuv420p", "pc")):
            def tools(command, **kwargs):
                if command[0] == "ffprobe":
                    stream = dict(codec_name="hevc", width=256, height=144, pix_fmt=pix_fmt, color_range=color_range)
                    return subprocess.CompletedProcess(command, 0, json.dumps(dict(streams=[stream])), "")
                return fake_tools(command, **kwargs)
            with patch.object(reference.preparation, "check_download", side_effect=self.download), \
                    patch.object(reference.subprocess, "run", side_effect=tools):
                status, _, err = self.run_main("--media", "video", "--sha256", self.sha, "--clips",
                                               "256_144p_h264.h264", "--output", str(self.root / pix_fmt))
            self.assertEqual(status, 1, pix_fmt)
            self.assertIn("can be pinned without a conversion", err)
            self.assertFalse((self.root / pix_fmt).exists())

    def test_media_tools_run_without_artifact_credentials(self):
        seen = []

        def tools(command, **kwargs):
            seen.append(kwargs.get("env"))
            return fake_tools(command, **kwargs)
        secrets = dict(QLI_S3_TOKEN="s3", QLI_ARTIFACT_TOKEN="art", LAVATOKEN="lava")
        with patch.dict(os.environ, secrets), \
                patch.object(reference.preparation, "check_download", side_effect=self.download), \
                patch.object(reference.subprocess, "run", side_effect=tools):
            status, _, err = self.run_main("--media", "video", "--sha256", self.sha,
                                           "--clips", "256_144p_h264.h264", "--output", str(self.root / "m"))
        self.assertEqual(status, 0, err)
        self.assertEqual(len(seen), 3)
        for env in seen:
            self.assertIsNotNone(env)
            self.assertFalse(set(secrets) & set(env))

    @unittest.skipUnless(shutil.which("ffmpeg") and shutil.which("ffprobe"), "FFmpeg is not installed")
    def test_real_framemd5_is_the_md5_of_each_packed_i420_frame(self):
        clip = self.root / "real.mkv"
        subprocess.run(["ffmpeg", "-nostdin", "-loglevel", "error", "-f", "lavfi", "-i",
                        "testsrc2=size=64x48:rate=5", "-frames:v", "5", "-pix_fmt", "yuv420p",
                        "-c:v", "ffv1", str(clip)], check=True)
        raw = subprocess.run(["ffmpeg", "-nostdin", "-loglevel", "error", "-i", str(clip), "-f", "rawvideo",
                              "-pix_fmt", "yuv420p", "-"], check=True, capture_output=True).stdout
        size = 64 * 48 * 3 // 2
        expected = [hashlib.md5(raw[i:i + size]).hexdigest() for i in range(0, len(raw), size)]
        hashes, options = reference.frame_md5s(clip)
        self.assertEqual(len(expected), 5)
        self.assertEqual(hashes, expected)
        self.assertIn(options, (reference.FRAMEMD5, reference.LEGACY_FRAMEMD5))

    def test_workflow_fetches_with_the_environment_token_and_uploads_only_the_manifest(self):
        workflow = (ROOT / ".github/workflows/lava-media-reference.yml").read_text()
        self.assertIn("environment: lava-foundries", workflow)
        self.assertIn("QLI_S3_TOKEN: ${{ secrets.QLI_S3_TOKEN }}", workflow)
        self.assertIn("github.ref == 'refs/heads/main'", workflow)
        self.assertIn("path: media-reference/reference_manifest.txt", workflow)
        run_lines = [line for line in workflow.splitlines() if "${{ inputs." in line]
        self.assertTrue(all(line.strip().startswith(("run-name:", "group:", "MEDIA:", "PACK_SHA256:", "CLIPS:"))
                            for line in run_lines), run_lines)


if __name__ == "__main__":
    unittest.main()
