# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

"""Build a pinned software decode reference for clips of a configured media pack.

Only the LAVA media reference workflow runs this. The pack is one of the media_urls
of .github/ci/lava-pr-validation.json, the same object LAVA jobs stage, fetched by
lava_pr_prepare.check_download with the QLI artifact token the workflow holds. The
pack must have the SHA256 the caller pins. Each requested clip is decoded by the
FFmpeg software decoder; a clip whose decoded format is not 8-bit limited-range
4:2:0 (yuv420p) is refused, so every pinned md5 is that of the decoder's own frame,
tightly packed as I420, never of a converted one. The output is a reference
manifest in the format video_reference_manifest_clip of the
Video_Framework_Decode_Conformance suite reads (proposed in PR #643): one "pack"
line, then per clip a "clip <name> <sha256> <codec> <width> <height> <frames>"
line followed by "<name> <frame> <md5>" lines. The clips themselves are never
written outside the temporary work directory, and the decoders run without the
artifact credentials in their environment.
"""

import argparse
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
from pathlib import Path, PurePosixPath

sys.path.insert(0, str(Path(__file__).resolve().parent))
import lava_pr_prepare as preparation  # noqa: E402

CONFIG = Path(__file__).resolve().parents[1] / "ci/lava-pr-validation.json"
# FFprobe codec_name to the codec names the decode suites use.
CODECS = {"h264": "h264", "hevc": "hevc", "vp9": "vp9"}
FRAMEMD5 = ("-map", "0:v:0", "-fps_mode", "passthrough", "-pix_fmt", "yuv420p", "-f", "framemd5", "-")
# FFmpeg before 5.1 has no -fps_mode; -vsync 0 is the same passthrough there.
LEGACY_FRAMEMD5 = ("-map", "0:v:0", "-vsync", "0", "-pix_fmt", "yuv420p", "-f", "framemd5", "-")
SHA256 = re.compile(r"[0-9a-f]{64}")
MD5 = re.compile(r"[0-9a-f]{32}")
CLIP_NAME = re.compile(r"[A-Za-z0-9][A-Za-z0-9._+-]{0,127}")
# The only decoded format whose frames FFmpeg hashes unconverted as I420: 8-bit
# 4:2:0, limited (or unspecified) range. 10-bit, 4:2:2/4:4:4 or full-range frames
# would be converted by -pix_fmt yuv420p first, so the md5s would not be the
# decoder's output.
PIX_FMT = "yuv420p"
RANGES = {"tv", "unknown", "", None}
CREDENTIALS = ("QLI_S3_TOKEN", "QLI_ARTIFACT_TOKEN", "LAVATOKEN")


def tool_environment():
    """The environment for the media tools: the job's, without artifact credentials."""
    return {key: value for key, value in os.environ.items() if key not in CREDENTIALS}


def media_url(config, key):
    """The configured URL of one media pack, which must be a tar archive."""
    url = config.get("media_urls", {}).get(key)
    if not isinstance(url, str) or not url:
        raise ValueError(f"No media pack named {key!r} in {CONFIG.name} media_urls")
    if not url.endswith((".tar.gz", ".tgz", ".tar")):
        raise ValueError(f"Media pack {key!r} is not a tar archive: {url.rsplit('/', 1)[-1]}")
    return url


def clip_names(text):
    """Comma-separated clip file names, each a plain file name, without duplicates."""
    names = [name.strip() for name in text.split(",") if name.strip()]
    if not names:
        raise ValueError("No clip names given")
    for name in names:
        if not CLIP_NAME.fullmatch(name):
            raise ValueError(f"Clip name is not a plain file name: {name!r}")
    if len(set(names)) != len(names):
        raise ValueError("Clip names repeat")
    return names


def extract_clips(archive, names, destination):
    """Copy each named regular file of the archive, matched by file name, into destination.

    Member paths are never used as output paths, so traversal or link members cannot
    write outside destination. A name found twice or not at all is an error.
    """
    found = {}
    with tarfile.open(archive) as pack:
        for member in pack:
            name = PurePosixPath(member.name).name
            if name not in names:
                continue
            if not member.isfile():
                raise ValueError(f"Clip {name} in the pack is not a regular file")
            if name in found:
                raise ValueError(f"Clip {name} appears more than once in the pack: {found[name]}, {member.name}")
            source = pack.extractfile(member)
            with source, open(destination / name, "wb") as output:
                shutil.copyfileobj(source, output)
            found[name] = member.name
    missing = [name for name in names if name not in found]
    if missing:
        raise ValueError(f"Clips not in the pack: {', '.join(missing)}")
    return found


def sha256_file(path):
    checksum = hashlib.sha256()
    with open(path, "rb") as source:
        for chunk in iter(lambda: source.read(1024 * 1024), b""):
            checksum.update(chunk)
    return checksum.hexdigest()


def probe(path):
    """(codec, width, height) of the first video stream, which must decode to 8-bit yuv420p."""
    result = subprocess.run(["ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries",
                             "stream=codec_name,width,height,pix_fmt,color_range", "-of", "json", str(path)],
                            capture_output=True, text=True, check=False, env=tool_environment())
    if result.returncode:
        raise ValueError(f"ffprobe cannot read {path.name}: {result.stderr.strip()[-300:]}")
    streams = json.loads(result.stdout or "{}").get("streams") or []
    if not streams:
        raise ValueError(f"{path.name} has no video stream")
    stream = streams[0]
    codec = CODECS.get(stream.get("codec_name"))
    if not codec:
        raise ValueError(f"{path.name} codec {stream.get('codec_name')!r} is not one of {', '.join(CODECS)}")
    width, height = stream.get("width"), stream.get("height")
    if not isinstance(width, int) or not isinstance(height, int) or width < 2 or height < 2:
        raise ValueError(f"{path.name} has no usable frame size: {width}x{height}")
    if stream.get("pix_fmt") != PIX_FMT or stream.get("color_range") not in RANGES:
        raise ValueError(f"{path.name} decodes to {stream.get('pix_fmt')} ({stream.get('color_range') or 'unspecified'} "
                         f"range); only {PIX_FMT} limited range can be pinned without a conversion")
    return codec, width, height


def framemd5_command(path, options=FRAMEMD5):
    return ["ffmpeg", "-nostdin", "-hide_banner", "-i", str(path), *options]


def parse_framemd5(text, name):
    """The md5 of each frame line, in order, from FFmpeg framemd5 output."""
    hashes = []
    for line in text.splitlines():
        if not line.strip() or line.startswith("#"):
            continue
        fields = [field.strip() for field in line.split(",")]
        if len(fields) != 6 or fields[0] != "0" or not MD5.fullmatch(fields[5]):
            raise ValueError(f"Unexpected framemd5 line for {name}: {line[:200]}")
        hashes.append(fields[5])
    if not hashes:
        raise ValueError(f"FFmpeg decoded no frame of {name}")
    return hashes


def frame_md5s(path):
    """(frame md5s, the framemd5 options used) for one clip."""
    for options in (FRAMEMD5, LEGACY_FRAMEMD5):
        result = subprocess.run(framemd5_command(path, options), capture_output=True, text=True, check=False,
                                env=tool_environment())
        if result.returncode and options is FRAMEMD5 and "Unrecognized option 'fps_mode'" in result.stderr:
            continue
        if result.returncode:
            raise ValueError(f"FFmpeg failed to decode {path.name}: {result.stderr.strip()[-300:]}")
        return parse_framemd5(result.stdout, path.name), options
    raise ValueError(f"FFmpeg failed to decode {path.name}")


def ffmpeg_version():
    result = subprocess.run(["ffmpeg", "-hide_banner", "-version"], capture_output=True, text=True, check=False,
                            env=tool_environment())
    line = (result.stdout or "").splitlines()[:1]
    if result.returncode or not line:
        raise ValueError("FFmpeg is not available")
    return line[0].strip()


def render(pack, pack_sha256, clips, version, options=FRAMEMD5):
    """Manifest text: header, pack line, then each clip line with its frame lines."""
    lines = [
        "# Video_Framework_Decode_Conformance pinned software reference.",
        "#",
        '# "pack <name> <sha256>" pins the clip pack. Each "clip <name> <sha256>',
        '# <codec> <width> <height> <frames>" line pins one clip of the pack and is',
        '# followed by one "<name> <frame> <md5>" line per decoded frame, frames 0 to',
        "# <frames> - 1: the md5 of the tightly packed I420 frame that the host FFmpeg",
        "# software decoder produces (only 8-bit limited-range yuv420p clips, so no",
        "# conversion takes place) with",
        "#   ffmpeg -nostdin -hide_banner -i <clip> " + " ".join(options),
        "# keeping the md5 column of each frame line. Generated by the LAVA media",
        "# reference workflow (.github/workflows/lava-media-reference.yml).",
        "#",
        f"# FFmpeg: {version}",
        f"pack {pack} {pack_sha256}",
    ]
    for clip in clips:
        lines.append("clip {name} {sha256} {codec} {width} {height} {frames}".format(frames=len(clip["md5"]), **clip))
        lines.extend(f"{clip['name']} {index} {md5}" for index, md5 in enumerate(clip["md5"]))
    return "\n".join(lines) + "\n"


def build(media, pack_sha256, names, output, work):
    if not SHA256.fullmatch(pack_sha256):
        raise ValueError("--sha256 must be 64 lowercase hex digits")
    config = json.loads(CONFIG.read_text())
    url = media_url(config, media)
    pack = url.rsplit("/", 1)[-1]
    archive = work / pack
    metadata = preparation.check_download(url, download_path=archive)
    print(f"Media fetched: {pack}, {metadata['bytes']} bytes, SHA256 {metadata['sha256sum']}")
    if metadata["sha256sum"] != pack_sha256:
        raise ValueError(f"{pack} has SHA256 {metadata['sha256sum']}, the caller pins {pack_sha256}; "
                         "no manifest is written for an unpinned pack")
    clips_dir = work / "clips"
    clips_dir.mkdir()
    members = extract_clips(archive, set(names), clips_dir)
    version = ffmpeg_version()
    clips, used = [], FRAMEMD5
    for name in names:
        path = clips_dir / name
        codec, width, height = probe(path)
        hashes, used = frame_md5s(path)
        clips.append(dict(name=name, sha256=sha256_file(path), codec=codec, width=width, height=height, md5=hashes))
        print(f"Clip {members[name]}: {codec} {width}x{height}, {len(hashes)} frames")
    text = render(pack, pack_sha256, clips, version, used)
    output.mkdir(parents=True, exist_ok=True)
    (output / "reference_manifest.txt").write_text(text)
    return text


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--media", required=True, help="media_urls key of .github/ci/lava-pr-validation.json")
    parser.add_argument("--sha256", required=True, help="SHA256 the pack must have")
    parser.add_argument("--clips", required=True, help="comma-separated clip file names inside the pack")
    parser.add_argument("--output", required=True, type=Path, help="directory for reference_manifest.txt")
    args = parser.parse_args(argv)
    try:
        names = clip_names(args.clips)
        with tempfile.TemporaryDirectory(dir=os.environ.get("RUNNER_TEMP") or None) as work:
            text = build(args.media, args.sha256.strip().lower(), names, args.output, Path(work))
    except (ValueError, RuntimeError, OSError, tarfile.TarError) as error:
        print(f"Media reference failed: {error}", file=sys.stderr)
        return 1
    print(text, end="")
    return 0


if __name__ == "__main__":
    sys.exit(main())
