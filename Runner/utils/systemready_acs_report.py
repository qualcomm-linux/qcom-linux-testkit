#!/usr/bin/env python3
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
"""Turn the parsed results of an Arm SystemReady ACS run into testcases.

Usage:
  systemready_acs_report.py compliance <acs_results> <output-dir> \
      <required-suites-csv-or-empty> <expected-sha256-or-empty>
  systemready_acs_report.py suite <sct|bsa|fwts|dt|standalone|pfdi|post-script> \
      <acs_results> <output-dir>

<acs_results> is the directory the ACS log parser fills at the end of the
automated run; its acs_summary/acs_jsons holds merged_results.json and one
JSON per suite. Only those JSON files are read, so every verdict here is the
ACS parser's own verdict for that test.

Writes <output-dir>/cases.tsv, one "verdict<TAB>case<TAB>detail" line per
testcase. A case named "-" carries a suite-level verdict with no testcase of
its own (a component the ACS band does not run, or results that are missing).
Also writes summary.txt (counts and every failing case with its reasons) and
provenance.json, and prints the summary. Exit status 1 with the reason on the
last stdout line for malformed, oversized or mismatched input.

Compliance verdicts follow common/log_parser/merge_jsons.py: Compliant and
Compliant with waivers are PASS, Not Compliant is FAIL, Not Run is SKIP for
optional suites and FAIL for mandatory or required ones.
"""
import hashlib
import json
from pathlib import Path
import re
import sys

LIMIT = 64 * 1024 * 1024
NAME_LIMIT = 96
DETAIL_LIMIT = 400

# Suite -> (JSON file, suite name in the merged_results.json compliance labels),
# following common/log_parser/suite_registry.json.
SUITES = {
    'sct': (('sct.json', 'SCT'),),
    'bsa': (('bsa.json', 'BSA'),),
    'fwts': (('fwts.json', 'FWTS'),),
    'dt': (('dt_validate.json', 'DT-VALIDATE'), ('dt_kselftest.json', 'DT-KSELFTEST'),
           ('dtb_alignment.json', 'DTB-ALIGNMENT'),
           ('reserved_memory_map.json', 'RESERVED-MEMORY-MAP'),
           ('spin_table_check.json', 'SPIN-TABLE-CHECK')),
    'standalone': (('capsule_update.json', 'CAPSULE-UPDATE'), ('psci.json', 'PSCI'),
                   ('smbios_check.json', 'SMBIOS'),
                   ('read_write_check_blk_devices.json', 'READ-WRITE-CHECK-BLK-DEVICES'),
                   ('ethtool_test.json', 'ETHTOOL-TEST'), ('network_boot.json', 'NETWORK-BOOT'),
                   ('runtime_dev_map.json', 'RUNTIME-DEV-MAP'), ('ffa.json', 'FFA')),
    'pfdi': (('pfdi.json', 'PFDI'),),
    'post-script': (('post_script.json', 'POST-SCRIPT'),),
}
LABEL = re.compile(r'Suite_Name:\s*(Mandatory|Conditional-Mandatory|Recommended|Extension)'
                   r'\s*:\s*(.+?)_compliance')
# SCT and FWTS labels carry the band, for example EBBR-SCT.
BAND_PREFIX = re.compile(r'^(?:EBBR|SBBR|BBR)_(?=(?:SCT|FWTS)$)')
FAIL_COUNTS = {'FAILED', 'ABORTED'}
WAIVED_COUNTS = {'FAILED_WITH_WAIVER'}
PASS_COUNTS = {'PASSED', 'PASSED_PARTIAL', 'WARNING', 'WARNINGS'}
SKIP_COUNTS = {'SKIPPED', 'IGNORED', 'NOT_IMPLEMENTED', 'PAL_NOT_SUPPORTED', 'NOT_SUPPORTED'}
SKIP_WORDS = ('SKIP', 'IGNORED', 'KNOWN ', 'NOT TESTED', 'TEST NOT IMPLEMENTED',
              'PAL NOT SUPPORTED', 'NOT IMPLEMENTED', 'NOT SUPPORTED', 'NOT RUN')


class Input(ValueError):
    """Malformed, oversized or mismatched ACS input."""


def unique_object(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise Input('Duplicate JSON key: ' + key)
        result[key] = value
    return result


def read_json(path):
    with open(path, 'rb') as stream:
        raw = stream.read(LIMIT + 1)
    if len(raw) > LIMIT:
        raise Input(path.name + ' exceeds the 64 MiB ingestion limit')
    try:
        return raw, json.loads(raw, object_pairs_hook=unique_object)
    except ValueError as error:
        if isinstance(error, Input):
            raise
        raise Input(path.name + ' is not valid JSON: ' + str(error)) from None


def norm_suite(name):
    return BAND_PREFIX.sub('', re.sub(r'[\s_-]+', '_', name.strip().upper()))


def flat(value):
    """Reason strings of a str, a list or a list of lists, without empty or N/A ones."""
    if isinstance(value, list):
        out = []
        for item in value:
            out.extend(flat(item))
        return out
    text = ' '.join(str(value or '').split())
    return [] if text in ('', 'N/A') else [text]


def reasons(entry):
    out = []
    result = entry.get('sub_test_result')
    if isinstance(result, dict):
        for key in ('fail_reasons', 'abort_reasons', 'warning_reasons', 'skip_reasons'):
            out.extend(flat(result.get(key)))
    for key in ('reason', 'waiver_reason'):
        out.extend(flat(entry.get(key)))
    return out


def from_counts(counts):
    """Verdict of an ACS counter block: PASSED/FAILED/... or total_* or the BSA summary."""
    totals = {'fail': 0, 'waived': 0, 'pass': 0, 'skip': 0}
    for key, value in counts.items():
        if isinstance(value, bool) or not isinstance(value, int):
            continue
        key = re.sub(r'[^A-Z]+', '_', key.upper()).strip('_')
        key = key[6:] if key.startswith('TOTAL_') else key
        for group, names in (('fail', FAIL_COUNTS), ('waived', WAIVED_COUNTS),
                             ('pass', PASS_COUNTS), ('skip', SKIP_COUNTS)):
            if key in names:
                totals[group] += value
    summary = ' '.join('%s=%d' % item for item in totals.items())
    if totals['fail']:
        return 'FAIL', summary
    if totals['waived']:
        return 'PASS', 'failures waived (' + summary + ')'
    if totals['pass']:
        return 'PASS', summary
    if totals['skip']:
        return 'SKIP', 'not run by the ACS (' + summary + ')'
    return 'FAIL', 'the ACS recorded no counted result (' + summary + ')'


def classify(value):
    """Verdict and note of an ACS result: a sub_test_result_string or a counter object."""
    if isinstance(value, dict):
        return from_counts(value)
    text = ' '.join(str(value or '').split()).upper()
    if not text:
        return 'FAIL', 'the ACS recorded no verdict'
    if 'WAIVER' in text:
        return 'PASS', 'failure waived: ' + text
    if text.startswith(('FAIL', 'ABORT')):
        return 'FAIL', text
    if text.startswith('WARN'):
        return 'PASS', 'passed with warnings: ' + text
    if text.startswith('PASS'):
        return 'PASS', text
    if text.startswith(SKIP_WORDS):
        return 'SKIP', 'not run by the ACS: ' + text
    if text == 'STATUS':
        return 'INFO', text
    return 'FAIL', 'unrecognized ACS verdict: ' + text


def combine(verdicts):
    verdicts = set(verdicts) - {'INFO'}
    for verdict in ('FAIL', 'PASS', 'SKIP'):
        if verdict in verdicts:
            return verdict
    return 'FAIL'


def sub_details(subtests):
    """One line per non-passing subtest, nested BSA subtests included."""
    out = []
    for sub in subtests or []:
        if not isinstance(sub, dict):
            continue
        verdict, note = classify(sub.get('sub_test_result'))
        if verdict in ('FAIL', 'SKIP'):
            title = ' '.join(str(sub.get('sub_Test_Description') or sub.get('sub_Test_Number') or '').split())
            why = '; '.join([note] + reasons(sub))
            out.append('%s %s (%s)' % (verdict, title, why))
        out.extend(sub_details(sub.get('subtests')))
    return out


def sub_verdicts(subtests):
    return [classify(sub.get('sub_test_result'))[0] for sub in subtests or [] if isinstance(sub, dict)]


class Cases:
    def __init__(self):
        self.rows = []
        self.names = set()

    def add(self, name, verdict, details):
        base = re.sub(r'[^A-Za-z0-9_.-]+', '_', name).strip('_.-')[:NAME_LIMIT] or 'unnamed'
        unique, index = base, 2
        while unique in self.names:
            suffix = '-%d' % index
            unique = base[:NAME_LIMIT - len(suffix)] + suffix
            index += 1
        self.names.add(unique)
        self.rows.append((verdict, unique, details))

    def suite(self, verdict, detail):
        self.rows.append((verdict, '-', [detail]))


def entries(data):
    if isinstance(data, dict):
        data = data.get('test_results')
    if not isinstance(data, list):
        raise Input('no test_results list')
    # Standalone JSONs close their list with a suite_summary object.
    return [entry for entry in data if isinstance(entry, dict) and set(entry) != {'suite_summary'}]


def add_sct(cases, data):
    for entry in entries(data):
        if entry.get('reason') and entry.get('test_result'):
            # A whole-test override of the edk2-test-parser carries its reason.
            verdict, note = classify(entry['test_result'])
        elif isinstance(entry.get('test_case_summary'), dict):
            verdict, note = from_counts(entry['test_case_summary'])
        elif entry.get('subtests'):
            verdict, note = combine(sub_verdicts(entry['subtests'])), 'from subtests'
        else:
            verdict, note = classify(entry.get('test_result'))
        name = entry.get('Test_case') or entry.get('Test Entry Point GUID') or 'test'
        sub = entry.get('Sub_test_suite')
        if sub and sub != 'Unknown':
            name = '%s.%s' % (sub, name)
        cases.add('%s.%s' % (entry.get('Test_suite') or 'SCT', name), verdict,
                  [note] + flat(entry.get('reason')) + sub_details(entry.get('subtests')))


def add_rules(cases, data):
    """BSA and PFDI: one case per rule."""
    for entry in entries(data):
        for case in entry.get('testcases') or []:
            rule = str(case.get('Test_case') or '').split(':')[0].strip()
            verdict, note = classify(case.get('Test_result'))
            description = ' '.join(str(case.get('Test_case_description') or '').split())
            cases.add('%s.%s' % (entry.get('Test_suite') or 'rules', rule or description), verdict,
                      [note, description] + flat(case.get('reason')) + flat(case.get('waiver_reason')) +
                      sub_details(case.get('subtests')))


def add_fwts(cases, data):
    for entry in entries(data):
        if isinstance(entry.get('test_suite_summary'), dict):
            verdict, note = from_counts(entry['test_suite_summary'])
        else:
            verdict, note = combine(sub_verdicts(entry.get('subtests'))), 'from subtests'
        cases.add('fwts.%s' % (entry.get('Test_suite') or 'test'), verdict,
                  [note] + sub_details(entry.get('subtests')))


def add_checks(cases, data, component):
    """Linux tool checks (DT, standalone, post-script): one case per subtest."""
    for entry in entries(data):
        base = entry.get('Test_case') or entry.get('Test_suite') or component
        subtests = [sub for sub in entry.get('subtests') or [] if isinstance(sub, dict)]
        if not subtests:
            value = entry.get('test_result') or entry.get('test_suite_summary')
            verdict, note = classify(value)
            if verdict != 'INFO':
                cases.add(base, verdict, [note])
            continue
        for sub in subtests:
            verdict, note = classify(sub.get('sub_test_result'))
            if verdict == 'INFO':
                continue
            number = ' '.join(str(sub.get('sub_Test_Number') or '').split())
            description = ' '.join(str(sub.get('sub_Test_Description') or '').split())
            cases.add('.'.join(part for part in (base, number, description) if part), verdict,
                      [note, description] + reasons(sub) + sub_details(sub.get('subtests')))


ADDERS = {'sct': add_sct, 'bsa': add_rules, 'pfdi': add_rules, 'fwts': add_fwts}


def compliance_labels(summary):
    labels = {}
    for key, value in summary.items():
        match = LABEL.fullmatch(key)
        if not match:
            if key.startswith('Suite_Name:') or key.endswith('_compliance'):
                raise Input('Unrecognized suite compliance field: ' + key)
            continue
        requirement, name = match.groups()
        if not isinstance(value, str) or not value.strip():
            raise Input('Missing or non-string compliance verdict for ' + name)
        if norm_suite(name) in labels:
            raise Input('Duplicate suite identity: ' + name)
        labels[norm_suite(name)] = (requirement, name, ' '.join(value.split()))
    return labels


def acs_summary(results):
    raw, report = read_json(results / 'merged_results.json')
    try:
        info = report['Suite_Name: acs_info']
        summary = info['ACS Results Summary']
    except (KeyError, TypeError):
        raise Input('merged_results.json has no acs_info ACS Results Summary') from None
    if not isinstance(summary, dict):
        raise Input('merged_results.json ACS Results Summary is not an object')
    for field in ('Band', 'Date'):
        if not isinstance(summary.get(field), str) or not summary[field].strip():
            raise Input('ACS summary lacks provenance field: ' + field)
    system = info.get('System Info') if isinstance(info.get('System Info'), dict) else {}
    return raw, summary, system


def compliance_verdict(value, mandatory):
    if re.fullmatch(r'Compliant(?: with waivers(?::.*)?)?', value, re.I):
        return 'PASS'
    if re.fullmatch(r'Not Run', value, re.I):
        return 'FAIL' if mandatory else 'SKIP'
    if re.match(r'^Not Compliant(?:\s*:|$)', value, re.I):
        return 'FAIL'
    raise Input('Unknown compliance verdict: ' + value)


def compliance(summary, cases, required, expected_hash, provenance):
    digest = provenance['sha256']
    if expected_hash and digest.lower() != expected_hash.lower():
        raise Input('ACS summary SHA256 %s does not match the producing-job SHA256 %s' % (digest, expected_hash))
    labels = compliance_labels(summary)
    if not labels:
        raise Input('ACS summary contains no per-suite compliance results')
    expected = [name.strip() for name in required.split(',')] if required else []
    if len(set(expected)) != len(expected) or '' in expected:
        raise Input('Required suite names must be unique and nonempty')
    missing = sorted(name for name in expected if norm_suite(name) not in labels)
    if missing:
        raise Input('Required ACS results are absent: ' + ', '.join(missing))
    required_ids = {norm_suite(name) for name in expected}
    for key, (requirement, name, value) in labels.items():
        verdict = compliance_verdict(value, requirement == 'Mandatory' or key in required_ids)
        detail = '%s %s: %s' % (requirement, name, value)
        if key in required_ids and verdict != 'PASS':
            detail += ' (required by --required-suites)'
        cases.add('%s-%s' % (requirement.lower(), key.lower().replace('_', '-')), verdict, [detail])
    # BBSR and SCMI are reported apart from the overall result.
    for field, case in (('BBSR compliance results', 'extension-bbsr'),
                        ('SCMI compliance results', 'extension-scmi')):
        value = summary.get(field)
        if isinstance(value, str) and value.strip():
            value = ' '.join(value.split())
            cases.add(case, compliance_verdict(value, False), ['%s: %s' % (field, value)])
    overall = summary.get('Overall Compliance Result')
    if not isinstance(overall, str) or not overall.strip():
        raise Input('ACS summary lacks the Overall Compliance Result')
    overall = ' '.join(overall.split())
    cases.add('overall-compliance', compliance_verdict(overall, True), ['Overall compliance: ' + overall])
    provenance['reported_suites'] = sorted(name for _, name, _ in labels.values())
    provenance['required_suites'] = expected


def suite(name, results, summary, cases, provenance):
    labels = compliance_labels(summary)
    files = provenance['files'] = {}
    for filename, component in SUITES[name]:
        path = results / filename
        label = labels.get(norm_suite(component))
        arm = '%s %s: %s' % label if label else ''
        if not path.is_file():
            if label is None:
                cases.suite('SKIP', '%s absent and merged_results.json reports no %s compliance, '
                            'the ACS %s band does not run it' % (filename, component, summary['Band']))
            elif label[0] != 'Mandatory' and label[2].lower() == 'not run':
                cases.suite('SKIP', '%s absent, the ACS did not run it (%s)' % (filename, arm))
            else:
                cases.suite('FAIL', '%s absent although merged_results.json reports %s, the suite ran '
                            'but its results are missing' % (filename, arm))
            print('%s: %s' % (filename, cases.rows[-1][2][0]))
            continue
        raw, data = read_json(path)
        files[filename] = hashlib.sha256(raw).hexdigest()
        before = len(cases.rows)
        try:
            if name in ADDERS:
                ADDERS[name](cases, data)
            else:
                add_checks(cases, data, component.lower())
        except Input as error:
            raise Input('%s: %s' % (filename, error)) from None
        except (AttributeError, TypeError) as error:
            raise Input('%s does not follow the ACS results schema: %s' % (filename, error)) from None
        if len(cases.rows) == before:
            cases.suite('FAIL', '%s holds no test results although the ACS wrote it' % filename)
        print('%s: %d cases, SHA256 %s, Arm verdict %s' % (filename, len(cases.rows) - before,
                                                          files[filename], arm or 'not reported'))


def write(output, label, cases):
    counts = {verdict: 0 for verdict in ('PASS', 'FAIL', 'SKIP')}
    lines = []
    with (output / 'cases.tsv').open('w') as stream:
        for verdict, name, details in cases.rows:
            detail = '; '.join(part for part in details if part)
            detail = ' '.join(detail.replace('\t', ' ').split())[:DETAIL_LIMIT]
            stream.write('%s\t%s\t%s\n' % (verdict, name, detail))
            if name != '-':
                counts[verdict] += 1
            if verdict == 'FAIL':
                lines.append('  FAIL %s' % (detail if name == '-' else name + ': ' + detail))
    text = ['SystemReady ACS %s: %d cases, pass=%d fail=%d skip=%d' %
            (label, sum(counts.values()), counts['PASS'], counts['FAIL'], counts['SKIP'])] + lines
    (output / 'summary.txt').write_text('\n'.join(text) + '\n')
    print('\n'.join(text))


def main(argv):
    if len(argv) == 5 and argv[0] == 'compliance':
        mode, label, results, output, required, expected_hash = 'compliance', 'compliance', *argv[1:]
    elif len(argv) == 4 and argv[0] == 'suite' and argv[1] in SUITES:
        mode, label, results, output = 'suite', argv[1], argv[2], argv[3]
    else:
        print(__doc__.split('\n\n')[1])
        return 2
    results = Path(results) / 'acs_summary' / 'acs_jsons'
    output = Path(output)
    cases = Cases()
    try:
        raw, summary, system = acs_summary(results)
        provenance = {'results': str(results.resolve()), 'sha256': hashlib.sha256(raw).hexdigest(),
                      'band': summary['Band'], 'date': summary['Date']}
        provenance.update({key: system[key] for key in ('ACS version', 'System Name', 'Firmware Version',
                                                        'UEFI Version', 'SoC Family', 'Vendor')
                           if isinstance(system.get(key), str)})
        (output / 'merged_results.json').write_bytes(raw)
        print('ACS results: ' + ', '.join('%s=%s' % item for item in provenance.items()))
        if mode == 'compliance':
            compliance(summary, cases, required, expected_hash, provenance)
        else:
            suite(label, results, summary, cases, provenance)
        (output / 'provenance.json').write_text(json.dumps(provenance, indent=2) + '\n')
        write(output, label, cases)
    except (Input, OSError) as error:
        print(str(error))
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
