#!/usr/bin/env python3
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
import sys
import re
import subprocess
import argparse

def normalize_mbus_fmt(fmt):
    if not fmt:
        return fmt
 
    fmt = fmt.strip()
    fmt = fmt.replace("MEDIA_BUS_FMT_", "")
 
    alias = {
        "RGGB8": "SRGGB8_1X8",
        "GRBG8": "SGRBG8_1X8",
        "GBRG8": "SGBRG8_1X8",
        "BGGR8": "SBGGR8_1X8",
 
        "RGGB10": "SRGGB10_1X10",
        "GRBG10": "SGRBG10_1X10",
        "GBRG10": "SGBRG10_1X10",
        "BGGR10": "SBGGR10_1X10",
 
        "SRGGB10": "SRGGB10_1X10",
        "SGRBG10": "SGRBG10_1X10",
        "SGBRG10": "SGBRG10_1X10",
        "SBGGR10": "SBGGR10_1X10",
 
        "SRGGB12": "SRGGB12_1X12",
        "SGRBG12": "SGRBG12_1X12",
        "SGBRG12": "SGBRG12_1X12",
        "SBGGR12": "SBGGR12_1X12",
    }
 
    return alias.get(fmt, fmt)
 
 
def fourcc_map(fmt):
    fmt = normalize_mbus_fmt(fmt)
 
    mapping = {
        "SRGGB8_1X8": "SRGGB8",
        "SGRBG8_1X8": "SGRBG8",
        "SGBRG8_1X8": "SGBRG8",
        "SBGGR8_1X8": "SBGGR8",
 
        "SRGGB10_1X10": "SRGGB10P",
        "SGRBG10_1X10": "SGRBG10P",
        "SGBRG10_1X10": "SGBRG10P",
        "SBGGR10_1X10": "SBGGR10P",
 
        "SRGGB12_1X12": "SRGGB12P",
        "SGRBG12_1X12": "SGRBG12P",
        "SGBRG12_1X12": "SGBRG12P",
        "SBGGR12_1X12": "SBGGR12P",
 
        "SRGGB14_1X14": "SRGGB14P",
        "SGRBG14_1X14": "SGRBG14P",
        "SGBRG14_1X14": "SGBRG14P",
        "SBGGR14_1X14": "SBGGR14P",
 
        "YUYV8_2X8": "YUYV",
        "UYVY8_2X8": "UYVY",
    }
 
    return mapping.get(fmt, fmt)

def parse_entities(lines):
    entities = {}
    entity_pat = re.compile(r"^- entity (\d+): ([^\(]+)")
    device_pat = re.compile(r"device node name (.+)")
    type_pat = re.compile(r"type V4L2 subdev subtype (\w+)")
    pad_pat = re.compile(r"^\s*pad(\d+): (\w+)")
    link_pat = re.compile(r'-> "([^"]+)":(\d+) \[([^\]]*)\]')
    fmt_pat = re.compile(r"\[stream:(\d+) fmt:([^\s/]+)/(\d+)x(\d+)")
    fmt2_pat = re.compile(r"\[fmt:([^\s/]+)/(\d+)x(\d+)")
    sensor_pat = re.compile(r"type V4L2 subdev subtype Sensor flags")
    cur_entity = None
    cur_pad = None
    for line in lines:
        line = line.rstrip('\n')
        m = entity_pat.match(line)
        if m:
            idx, name = int(m.group(1)), m.group(2).strip()
            cur_entity = {
                'id': idx, 'name': name, 'pads': {}, 'devnode': None,
                'type': None, 'is_sensor': False
            }
            entities[idx] = cur_entity
            cur_pad = None
            continue
        if cur_entity is None:
            continue
        m = device_pat.search(line)
        if m:
            cur_entity['devnode'] = m.group(1).strip()
        m = type_pat.search(line)
        if m:
            cur_entity['type'] = m.group(1).strip()
        if sensor_pat.search(line):
            cur_entity['is_sensor'] = True
        m = pad_pat.match(line)
        if m:
            pad_idx, pad_type = int(m.group(1)), m.group(2)
            cur_entity['pads'][pad_idx] = {'type': pad_type, 'links': [], 'fmt': None, 'w': None, 'h': None}
            cur_pad = pad_idx
        m = link_pat.search(line)
        if m and cur_pad is not None:
            target, pad_idx, flags = m.group(1), int(m.group(2)), m.group(3)
            cur_entity['pads'][cur_pad]['links'].append({'target': target, 'pad': pad_idx, 'flags': flags})
        m = fmt_pat.search(line)
        if m and cur_pad is not None:
            _, fmt, w, h = m.groups()
            cur_entity['pads'][cur_pad].update({'fmt': fmt, 'w': w, 'h': h})
        m = fmt2_pat.search(line)
        if m and cur_pad is not None:
            fmt, w, h = m.groups()
            cur_entity['pads'][cur_pad].update({'fmt': fmt, 'w': w, 'h': h})
        if cur_pad is not None and 'fmt:' in line:
            field = re.search(r'\bfield:([A-Za-z0-9_-]+)', line)
            cur_entity['pads'][cur_pad]['field'] = field.group(1) if field else None
    return entities

def collect_supported_fourccs(video_ent, entities, fallback_fmt=None):
    fourccs = set()
    for pad in video_ent.get('pads', {}).values():
        if pad.get('fmt'):
            fourccs.add(pad['fmt'])
    if not fourccs:
        video_name = video_ent['name']
        for ent in entities.values():
            for pad in ent.get('pads', {}).values():
                for link in pad.get('links', []):
                    if link['target'] == video_name and pad.get('fmt'):
                        fourccs.add(pad['fmt'])
    if not fourccs and fallback_fmt:
        fourccs.add(fallback_fmt)
    return ','.join(sorted(fourccs)) if fourccs else 'None'

def collect_supported_modes(video_devnode):
    modes = set()
    if not video_devnode or not video_devnode.startswith('/dev/video'):
        return []
    try:
        output = subprocess.check_output(
            ["v4l2-ctl", "--device", video_devnode, "--list-formats-ext"],
            encoding="utf-8", stderr=subprocess.DEVNULL
        )
        current_fmt = None
        for line in output.splitlines():
            line = line.strip()
            if line.startswith('['):
                m = re.match(r"\[\d+\]:\s+'(\w+)'", line)
                if m:
                    current_fmt = m.group(1)
            elif "Size:" in line and current_fmt:
                matches = re.findall(r"(\d+)x(\d+)", line)
                for (w, h) in matches:
                    modes.add(f"{current_fmt}/{w}x{h}")
        return sorted(modes)
    except Exception:
        return []

def run_text_cmd(cmd):
    try:
        return subprocess.check_output(
            cmd,
            encoding="utf-8",
            stderr=subprocess.DEVNULL
        )
    except Exception:
        return ""


def collect_sensor_mbus_codes(sensor_subdev):
    """
    Query sensor subdev media-bus codes.

    Expected v4l2-ctl output example:
      0x300d: MEDIA_BUS_FMT_SGRBG10_1X10

    Returns:
      [(code_arg, mbus_fmt), ...]
    """
    if not sensor_subdev or not sensor_subdev.startswith("/dev/"):
        return []

    out = run_text_cmd([
        "v4l2-ctl",
        "--device", sensor_subdev,
        "--list-subdev-mbus-codes", "pad=0"
    ])

    if not out:
        return []

    codes = []
    seen = set()

    for line in out.splitlines():
        line = line.strip()

        code_arg = ""
        mbus_fmt = ""

        m = re.search(r"(0x[0-9a-fA-F]+).*MEDIA_BUS_FMT_([A-Za-z0-9_]+)", line)
        if m:
            code_arg = m.group(1)
            mbus_fmt = normalize_mbus_fmt(m.group(2))
        else:
            m = re.search(r"MEDIA_BUS_FMT_([A-Za-z0-9_]+)", line)
            if m:
                mbus_fmt = normalize_mbus_fmt(m.group(1))
                code_arg = mbus_fmt

        if mbus_fmt and mbus_fmt not in seen:
            seen.add(mbus_fmt)
            codes.append((code_arg, mbus_fmt))

    return codes


def collect_sensor_framesizes(sensor_subdev, code_arg, mbus_fmt=None):
    """
    Query frame sizes for one sensor media-bus code.
    """
    if not sensor_subdev or not code_arg:
        return []

    code_candidates = [code_arg]

    if mbus_fmt:
        mbus_fmt = normalize_mbus_fmt(mbus_fmt)
        code_candidates.append(mbus_fmt)
        code_candidates.append(f"MEDIA_BUS_FMT_{mbus_fmt}")

    sizes = set()

    for code in code_candidates:
        out = run_text_cmd([
            "v4l2-ctl",
            "--device", sensor_subdev,
            "--list-subdev-framesizes", f"pad=0,code={code}"
        ])

        if not out:
            continue

        for line in out.splitlines():
            for w, h in re.findall(r"(\d+)x(\d+)", line):
                sizes.add((int(w), int(h)))

        if sizes:
            break

    return sorted(sizes)


def collect_sensor_max_mode(sensor_subdev, preferred_fmt=None):
    """
    Select the largest advertised sensor mode dynamically.

    Tie-break:
      1. Larger width * height wins.
      2. If same area, prefer the active topology format.
    """
    preferred_fmt = normalize_mbus_fmt(preferred_fmt)
    best = None

    for code_arg, mbus_fmt in collect_sensor_mbus_codes(sensor_subdev):
        for w, h in collect_sensor_framesizes(sensor_subdev, code_arg, mbus_fmt):
            area = w * h
            prefer_score = 1 if preferred_fmt and mbus_fmt == preferred_fmt else 0

            candidate = {
                "mbus_fmt": mbus_fmt,
                "fourcc": fourcc_map(mbus_fmt),
                "w": str(w),
                "h": str(h),
                "area": area,
                "prefer_score": prefer_score,
            }

            if best is None:
                best = candidate
                continue

            if candidate["area"] > best["area"]:
                best = candidate
                continue

            if candidate["area"] == best["area"] and candidate["prefer_score"] > best["prefer_score"]:
                best = candidate

    return best or {}

def emit_media_ctl_v(entity, fmt, w, h):
    cmds = []
    for pad_num in [0, 1]:
        if pad_num in entity['pads']:
            pad = entity['pads'][pad_num]
            _fmt = fmt if fmt else pad.get('fmt', 'None')
            _w = w if w else pad.get('w', 'None')
            _h = h if h else pad.get('h', 'None')
            cmds.append(f'"{entity["name"]}":{pad_num}[fmt:{_fmt}/{_w}x{_h} field:none]')
    return cmds

def build_pipeline_cmds(sensor_ent, entities):
    results = []
 
    src_pad = sensor_ent['pads'].get(0)
    if not src_pad or not src_pad['links']:
        return results
 
    for lnk in src_pad['links']:
        csiphy_ent = next((e for e in entities.values() if e['name'] == lnk['target']), None)
        if not csiphy_ent:
            continue
 
        csid_ent = next((e for l in csiphy_ent['pads'].get(1, {}).get('links', []) if
                         (e := next((e for e in entities.values() if e['name'] == l['target']), None))), None)
        if not csid_ent:
            continue
 
        vfe_ent = next((e for l in csid_ent['pads'].get(1, {}).get('links', []) if
                        (e := next((e for e in entities.values() if e['name'] == l['target']), None))), None)
        if not vfe_ent:
            continue
 
        vid_ent = next((e for l in vfe_ent['pads'].get(1, {}).get('links', []) if
                        (e := next((e for e in entities.values() if e['name'] == l['target']), None))), None)
        if not vid_ent or not vid_ent.get('devnode'):
            continue
 
        video_node = vid_ent['devnode']
        if not video_supports_format(video_node):
            continue
 
        active_fmt = normalize_mbus_fmt(src_pad.get('fmt', 'None'))
        active_w = src_pad.get('w')
        active_h = src_pad.get('h')
 
        max_mode = collect_sensor_max_mode(sensor_ent.get('devnode'), active_fmt)
 
        if max_mode:
            fmt = max_mode.get("mbus_fmt", active_fmt)
            short_fmt = max_mode.get("fourcc", fourcc_map(fmt))
            w = max_mode.get("w", active_w)
            h = max_mode.get("h", active_h)
            max_mode_source = "sensor-subdev"
        else:
            fmt = active_fmt
            short_fmt = fourcc_map(fmt)
            w = active_w
            h = active_h
            max_mode_source = "media-topology-active"
 
        results.append({
            'SENSOR': sensor_ent['name'],
            'ENTITY': sensor_ent['id'],
            'CSIPHY': csiphy_ent['name'],
            'CSID': csid_ent['name'],
            'VFE': vfe_ent['name'],
            'VIDEO': video_node,
            'FMT': fmt,
            'W': w,
            'H': h,
            'SUBDEV': sensor_ent.get('devnode'),
            'MAX_MODE_SOURCE': max_mode_source,
            'MAX_MODE_MBUS': fmt,
            'MAX_MODE_FOURCC': short_fmt,
            'SUPPORTED_FOURCCS': collect_supported_fourccs(vid_ent, entities, fmt),
            'SUPPORTED_MODE': collect_supported_modes(video_node),
            'MEDIA_CTL_V': (
                emit_media_ctl_v(sensor_ent, fmt, w, h) +
                emit_media_ctl_v(csiphy_ent, fmt, w, h) +
                emit_media_ctl_v(csid_ent, fmt, w, h) +
                emit_media_ctl_v(vfe_ent, fmt, w, h)
            ),
            'MEDIA_CTL_L': [
                f'"{sensor_ent["name"]}":0->"{csiphy_ent["name"]}":0[1]',
                f'"{csiphy_ent["name"]}":1->"{csid_ent["name"]}":0[1]',
                f'"{csid_ent["name"]}":1->"{vfe_ent["name"]}":0[1]',
                f'"{vfe_ent["name"]}":1->"{vid_ent["name"]}":0[1]',
            ],
            'YAVTA_DEV': video_node,
            'YAVTA_FMT': short_fmt,
            'YAVTA_W': w,
            'YAVTA_H': h,
            'YAVTA_CTRL_PRE': f"{sensor_ent.get('devnode')} 0x009f0903 0" if sensor_ent.get('devnode') else "",
            'YAVTA_CTRL': f"{sensor_ent.get('devnode')} 0x009f0903 9" if sensor_ent.get('devnode') else "",
            'YAVTA_CTRL_POST': f"{sensor_ent.get('devnode')} 0x009f0903 0" if sensor_ent.get('devnode') else ""
        })
 
    return results

def video_supports_format(video, fmt=None, w=None, h=None):
    if not video or video == "None":
        return False
    try:
        out = subprocess.check_output(["v4l2-ctl", "--device", video, "--list-formats-ext"],
                                      encoding="utf-8", stderr=subprocess.DEVNULL)
        if fmt:
            found_fmt = False
            for line in out.splitlines():
                if fmt in line:
                    found_fmt = True
                if found_fmt and w and h and f"{w}x{h}" in line:
                    return True
                if found_fmt and (not w or not h):
                    return True
            return False
        return True
    except Exception:
        return False


def tpg_outgoing(entity, entities):
    """Yield existing source-pad links and their destination entities."""
    by_name = {item['name']: item for item in entities.values()}
    for pad_id, pad in entity['pads'].items():
        if pad['type'].lower() != 'source':
            continue
        for link in pad['links']:
            target = by_name.get(link['target'])
            if target is not None:
                yield entity, pad_id, link, target


def tpg_link_spec(edge, enabled):
    """Format a discovered media link, without interpreting it as shell code."""
    source, pad_id, link, target = edge
    return f'"{source["name"]}":{pad_id}->"{target["name"]}":{link["pad"]}[{int(enabled)}]'


def build_tpg_pipeline_cmds(tpg, entities, mbus=None, width=None, height=None):
    """Discover TPG -> CSID -> RDI -> video routes and the state they change."""
    results = []
    all_edges = [edge for entity in entities.values()
                 for edge in tpg_outgoing(entity, entities)]
    for first in tpg_outgoing(tpg, entities):
        csid = first[3]
        if not re.fullmatch(r'msm_csid\d+', csid['name']):
            continue
        for second in tpg_outgoing(csid, entities):
            vfe = second[3]
            if not re.fullmatch(r'msm_vfe\d+_rdi\d+', vfe['name']):
                continue
            for third in tpg_outgoing(vfe, entities):
                video = third[3]
                if not re.fullmatch(r'/dev/video\d+', video.get('devnode') or ''):
                    continue
                route = [first, second, third]
                if any('IMMUTABLE' in edge[2]['flags'] and
                       'ENABLED' not in edge[2]['flags'] for edge in route):
                    continue
                source_pad = tpg['pads'][first[1]]
                fmt = normalize_mbus_fmt(mbus or source_pad.get('fmt'))
                route_width = width or source_pad.get('w')
                route_height = height or source_pad.get('h')
                if not fmt or not route_width or not route_height or not tpg.get('devnode'):
                    continue
                changed = [edge for edge in route if 'IMMUTABLE' not in edge[2]['flags']]
                sinks = {(edge[3]['name'], edge[2]['pad']) for edge in route}
                conflict = False
                for edge in all_edges:
                    touches_route = ((edge[3]['name'], edge[2]['pad']) in sinks or
                                     edge[0]['name'] in (tpg['name'], csid['name'], vfe['name']))
                    if edge in route or not touches_route or 'ENABLED' not in edge[2]['flags']:
                        continue
                    if 'IMMUTABLE' in edge[2]['flags']:
                        conflict = True
                        break
                    if edge not in changed:
                        changed.append(edge)
                if conflict:
                    continue
                # Setting a CSID/VFE sink format propagates to its source pads.
                # Snapshot those pads too, including CSID outputs not selected here.
                pads = [(tpg, first[1])]
                for entity in (csid, vfe):
                    pads.extend((entity, pad_id) for pad_id in sorted(entity['pads']))
                before = []
                for entity, pad_id in pads:
                    pad = entity['pads'].get(pad_id, {})
                    if not all(pad.get(key) for key in ('fmt', 'w', 'h', 'field')):
                        break
                    before.append(f'"{entity["name"]}":{pad_id}'
                                  f'[fmt:{pad["fmt"]}/{pad["w"]}x{pad["h"]} field:{pad["field"]}]')
                if len(before) != len(pads):
                    continue
                results.append({
                    'SENSOR': tpg['name'], 'VIDEO': video['devnode'],
                    'YAVTA_DEV': video['devnode'], 'YAVTA_FMT': fourcc_map(fmt),
                    'YAVTA_W': route_width, 'YAVTA_H': route_height, 'TPG_SUBDEV': tpg['devnode'],
                    'TPG_ENABLED_LINKS': sum('ENABLED' in edge[2]['flags'] for edge in route),
                    'MEDIA_CTL_V': [f'"{entity["name"]}":{pad_id}'
                                    f'[fmt:{fmt}/{route_width}x{route_height} field:none]'
                                    for entity, pad_id in [(tpg, first[1]),
                                        (csid, first[2]['pad']), (csid, second[1]),
                                        (vfe, second[2]['pad']), (vfe, third[1])]],
                    'MEDIA_CTL_L': [tpg_link_spec(edge, True) for edge in route
                                    if 'IMMUTABLE' not in edge[2]['flags']],
                    'TPG_DISABLE_LINK': [tpg_link_spec(edge, False) for edge in changed
                                         if 'ENABLED' in edge[2]['flags']],
                    'TPG_RESTORE_LINK': [tpg_link_spec(edge, 'ENABLED' in edge[2]['flags'])
                                         for edge in changed],
                    'TPG_RESTORE_FORMAT': before,
                    'TPG_EXPECT_LINK': [tpg_link_spec(edge, True) for edge in route],
                })
    return results


def verify_tpg_restore(entities, block, configured=False):
    """Verify only the link and pad-format state changed by a captured route."""
    by_name = {item['name']: item for item in entities.values()}
    checked_formats = 0
    checked_links = 0
    format_key = 'MEDIA_CTL_V' if configured else 'TPG_RESTORE_FORMAT'
    link_key = 'TPG_EXPECT_LINK' if configured else 'TPG_RESTORE_LINK'
    for line in block.splitlines():
        if line.startswith(format_key + ':'):
            match = re.fullmatch(format_key + r':"([^"]+)":(\d+)'
                                 r'\[fmt:([^/]+)/([0-9]+)x([0-9]+) field:([A-Za-z0-9_-]+)\]', line)
            if match is None:
                return False
            name, pad_id, fmt, width, height, field = match.groups()
            pad = by_name.get(name, {}).get('pads', {}).get(int(pad_id), {})
            if (pad.get('fmt'), pad.get('w'), pad.get('h'), pad.get('field')) != (fmt, width, height, field):
                print(f'Pad state mismatch for {name}:{pad_id}', file=sys.stderr)
                return False
            checked_formats += 1
        elif line.startswith(link_key + ':'):
            match = re.fullmatch(link_key + r':"([^"]+)":(\d+)->"([^"]+)":(\d+)\[([01])\]', line)
            if match is None:
                return False
            name, pad_id, target, target_pad, enabled = match.groups()
            links = by_name.get(name, {}).get('pads', {}).get(int(pad_id), {}).get('links', [])
            found = next((link for link in links if link['target'] == target and
                          link['pad'] == int(target_pad)), None)
            if found is None or ('ENABLED' in found['flags']) != (enabled == '1'):
                print(f'Restoration mismatch for {name}:{pad_id} -> {target}:{target_pad}',
                      file=sys.stderr)
                return False
            checked_links += 1
    return checked_formats > 0 and (checked_links > 0 or not configured)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("topo", help="media-ctl -p output text file")
    parser.add_argument('--source', choices=('sensor', 'tpg'), default='sensor')
    parser.add_argument('--routes', choices=('single', 'all'), default='all',
                        help='TPG route selection, retain all routes for existing parser callers')
    parser.add_argument('--capture-method', choices=('yavta', 'gstreamer'), default='yavta',
                        help='Capture format compatibility for single TPG route selection')
    parser.add_argument('--verify-restored', help='Check a saved TPG pipeline block after cleanup')
    parser.add_argument('--verify-configured', help='Check a TPG pipeline block before capture')
    parser.add_argument('--format', help='TPG media-bus format override')
    parser.add_argument('--width', type=int)
    parser.add_argument('--height', type=int)
    args = parser.parse_args()
    if bool(args.width) != bool(args.height) or any(value is not None and value <= 0
                                                  for value in (args.width, args.height)):
        parser.error('--width and --height must be supplied together as positive integers')
    if args.format and not re.fullmatch(r'S(RGGB|GRBG|GBRG|BGGR)(8|10|12|14)_1X\2', args.format):
        parser.error('--format must be a RAW Bayer media-bus code, such as SBGGR8_1X8')
 
    with open(args.topo) as f:
        lines = f.readlines()
 
    entities = parse_entities(lines)
    found = False

    if args.verify_restored or args.verify_configured:
        with open(args.verify_restored or args.verify_configured) as saved:
            sys.exit(0 if verify_tpg_restore(entities, saved.read(), bool(args.verify_configured)) else 1)

    if args.source == 'tpg':
        sources = [entity for entity in entities.values()
                   if re.fullmatch(r'msm_tpg\d+', entity['name'])]
        pipelines = [pipeline for source in sources for pipeline in
                     build_tpg_pipeline_cmds(source, entities, args.format, args.width, args.height)]
        if not pipelines:
            print('No usable TPG -> CSID -> RDI -> video route found.', file=sys.stderr)
            sys.exit(1 if sources else 2)
        candidate_count = len(pipelines)
        if args.routes == 'single':
            if args.capture_method == 'gstreamer':
                pipelines = [pipeline for pipeline in pipelines
                             if re.fullmatch(r'S(RGGB|GRBG|GBRG|BGGR)8', pipeline['YAVTA_FMT'])]
                if not pipelines:
                    print('No discovered TPG route has an unpacked 8-bit Bayer format for JPEG capture.',
                          file=sys.stderr)
                    sys.exit(3)
            # Prefer the enabled path, then fewer conflicting links to change.
            # Identity tie-breakers make selection independent of topology order.
            pipelines = [min(pipelines, key=lambda pipeline: (
                -pipeline['TPG_ENABLED_LINKS'], len(pipeline['TPG_DISABLE_LINK']),
                pipeline['SENSOR'], pipeline['VIDEO'], tuple(pipeline['TPG_EXPECT_LINK'])))]
        print(f'TPG routes: discovered={candidate_count} selected={len(pipelines)} mode={args.routes}',
              file=sys.stderr)
        for pipeline in pipelines:
            if args.routes == 'single':
                print(f'Selected source={pipeline["SENSOR"]} video={pipeline["VIDEO"]} '
                      f'enabled-links={pipeline["TPG_ENABLED_LINKS"]}/'
                      f'{len(pipeline["TPG_EXPECT_LINK"])} format={pipeline["YAVTA_FMT"]}',
                      file=sys.stderr)
            for key, value in pipeline.items():
                for item in value if isinstance(value, list) else [value]:
                    print(f'{key}:{item}')
            print('--')
        return
 
    for eid, ent in entities.items():
        if not ent.get('is_sensor'):
            continue
 
        pipelines = build_pipeline_cmds(ent, entities)
 
        for r in pipelines:
            found = True
 
            for k in [
                'SENSOR',
                'ENTITY',
                'CSIPHY',
                'CSID',
                'VFE',
                'VIDEO',
                'FMT',
                'W',
                'H',
                'SUBDEV',
                'MAX_MODE_SOURCE',
                'MAX_MODE_MBUS',
                'MAX_MODE_FOURCC',
                'SUPPORTED_FOURCCS',
            ]:
                print(f"{k}:{r[k]}")
 
            for mode in r['SUPPORTED_MODE']:
                print(f"SUPPORTED_MODE:{mode}")
 
            for v in r['MEDIA_CTL_V']:
                print(f"MEDIA_CTL_V:{v}")
 
            for l in r['MEDIA_CTL_L']:
                print(f"MEDIA_CTL_L:{l}")
 
            if r['YAVTA_CTRL_PRE']:
                print(f"YAVTA_CTRL_PRE:{r['YAVTA_CTRL_PRE']}")
 
            if r['YAVTA_CTRL']:
                print(f"YAVTA_CTRL:{r['YAVTA_CTRL']}")
 
            if r['YAVTA_CTRL_POST']:
                print(f"YAVTA_CTRL_POST:{r['YAVTA_CTRL_POST']}")
 
            print(f"YAVTA_DEV:{r['YAVTA_DEV']}")
            print(f"YAVTA_FMT:{r['YAVTA_FMT']}")
            print(f"YAVTA_W:{r['YAVTA_W']}")
            print(f"YAVTA_H:{r['YAVTA_H']}")
            print("--")
 
    if not found:
        print("SKIP: No valid camera pipelines found in topology.")
        sys.exit(2)

if __name__ == "__main__":
    main()

