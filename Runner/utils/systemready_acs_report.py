#!/usr/bin/env python3
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
"""Import the verdicts of a completed Arm SystemReady ACS merged_results.json.

Usage: systemready_acs_report.py <merged_results.json> <output-dir> \
           <required-suites-csv-or-empty> <expected-sha256-or-empty>

Writes source.json, source.sha256, compliance.tsv (verdict<TAB>detail per
suite plus the overall result) and provenance.json into <output-dir>.
Verdicts follow the ACS log parser (common/log_parser/merge_jsons.py):
Compliant and Compliant with waivers are PASS, Not Compliant is FAIL, Not Run
is SKIP for optional suites and FAIL for mandatory or required ones. Unknown,
duplicate or missing verdicts and a digest mismatch exit 1.
"""
import hashlib
import json
from pathlib import Path
import re
import sys

source, output, required, expected_hash = sys.argv[1:]
output = Path(output)


def unique_object(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError('Duplicate JSON key: ' + key)
        result[key] = value
    return result


def verdict(value, mandatory=False):
    if not isinstance(value, str) or not value.strip():
        raise ValueError('Missing or non-string compliance verdict')
    value = value.strip()
    if re.fullmatch(r'Compliant(?: with waivers(?::.*)?)?', value, re.I):
        return 'PASS'
    if re.fullmatch(r'Not Run', value, re.I):
        return 'FAIL' if mandatory else 'SKIP'
    if re.match(r'^Not Compliant(?:\s*:|$)', value, re.I):
        return 'FAIL'
    raise ValueError('Unknown compliance verdict: ' + value)


try:
    with open(source, 'rb') as stream:
        raw = stream.read(67108865)
    if len(raw) > 67108864:
        raise ValueError('ACS summary exceeds the 64 MiB ingestion limit')
    digest = hashlib.sha256(raw).hexdigest()
    (output / 'source.json').write_bytes(raw)
    (output / 'source.sha256').write_text(digest + '\n')
    if expected_hash and digest.lower() != expected_hash.lower():
        raise ValueError('ACS summary does not match the producing-job SHA256')
    report = json.loads(raw, object_pairs_hook=unique_object)
    summary = report['Suite_Name: acs_info']['ACS Results Summary']
    for field in ['Band', 'Date']:
        if not isinstance(summary.get(field), str) or not summary[field].strip():
            raise ValueError('ACS summary lacks provenance field: ' + field)
    rows = []
    names = set()
    states = {}
    for key, value in summary.items():
        match = re.fullmatch(r'Suite_Name:\s*(Mandatory|Conditional-Mandatory|Recommended|Extension)\s*:\s*(.+?)_compliance', key)
        if not match:
            if key.startswith('Suite_Name:') or key.endswith('_compliance'):
                raise ValueError('Unrecognized suite compliance field: ' + key)
            continue
        requirement, name = match.groups()
        if name in names:
            raise ValueError('Duplicate suite identity: ' + name)
        names.add(name)
        states[name] = verdict(value, requirement == 'Mandatory')
        rows.append((states[name], requirement + ' ' + name, value))
    if not rows:
        raise ValueError('ACS summary contains no per-suite compliance results')
    expected_names = [name.strip() for name in required.split(',')] if required else []
    if len(set(expected_names)) != len(expected_names) or '' in expected_names:
        raise ValueError('Required suite names must be unique and nonempty')
    missing = sorted(set(expected_names) - names)
    if missing:
        raise ValueError('Required ACS results are absent: ' + ', '.join(missing))
    for name in expected_names:
        if states[name] == 'SKIP':
            raise ValueError('Required ACS suite did not run: ' + name)
    overall = verdict(summary.get('Overall Compliance Result'), True)
    # Keep source waivers visible and do not turn a failed suite into PASS merely
    # because the producer considers it optional for certification.
    rows.append((overall, 'Overall compliance', summary['Overall Compliance Result']))
    with (output / 'compliance.tsv').open('w') as stream:
        for state, title, reason in rows:
            detail = ' '.join((title + ': ' + reason).replace(';', ',').split())
            stream.write(state + '\t' + detail + '\n')
    (output / 'provenance.json').write_text(json.dumps({
        'source': str(Path(source).resolve()), 'sha256': digest,
        'band': summary['Band'], 'date': summary['Date'],
        'reported_suites': sorted(names), 'required_suites': expected_names}, indent=2))
except (ValueError, TypeError, KeyError, OSError) as error:
    print(str(error))
    sys.exit(1)
