# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

"""Build, validate and optionally submit the SystemReady DT ACS LAVA job of one board.

Only the SystemReady ACS workflow runs this. The ACS boots an image of its own,
not the image under test, so this job is separate from LAVA PR validation:

1. deploy the board's ACS bundle (media_urls key acs_<board>, or
   acs_smoke_<board> for the trimmed SCT sequence) to QDL, with the Testkit
   tree at the chosen revision in the LAVA overlay;
2. boot it with QDL, then minimal;
3. watch the firmware fingerprint in the boot banners on the cold boot and on
   every boot of the ACS's unattended reboot sequence, until the ACS syncs its
   results;
4. log in at the ACS prompt without resetting the board;
5. run every SystemReady_ACS suite of Runner/plans/systemready-acs.yaml as its
   own definition, then power off;
6. restore the board: flash the lab's health-check bundle (the board's restore
   entry) and boot it to its login prompt, so the next job on the shared board
   starts from the lab baseline and not from the ACS boot chain.

The fingerprint monitors, the suite run and the poweroff have skippable
timeouts, as in the reference job 554879: when one times out it keeps its fail
result and LAVA goes on to the next stage (Pipeline.run_actions), so the
restore still runs. The login at the ACS prompt is a boot action, whose timeout
LAVA raises as a job error that cannot be skipped: a login that times out
(which also follows an ACS hang) ends the job before the restore, as does any
other error (a lost connection, an infrastructure error).

The restore shares the job's one LAVA namespace, so its deploy prepares the
test overlay again and fetches the Testkit archive a second time, from the URL
the tests fetched before. A namespace of its own would need a second serial
session or connection-namespace reuse on the board, which no job of the lab
runs.

The fingerprint check means: every banner stage carried the fingerprint on at
least one boot, and no banner stage on any boot carried another fingerprint of
the same family. LAVA logs a result row for every banner, so a fail on any boot
stays in the results. Its expected list only reports a stage that never
reported at all, so a stage that passed on one boot and printed no banner on a
later one is not reported.

A board without the bundle key or without a restore entry is refused: the URL
is never derived. The ACS and restore bundles are probed with
lava_pr_prepare.check_download, the job is validated by LAVA, and it is
submitted only with --submit. Nothing here changes the PR validation
controller.
"""

import argparse
import base64
import json
import os
from pathlib import Path, PurePosixPath
import re
import sys
from urllib.parse import urlsplit

import yaml

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / ".github/workflows"))
import lava_pr_prepare as preparation  # noqa: E402
import lava_pr_validation as controller  # noqa: E402

CONFIG = ROOT / ".github/ci/systemready-acs.json"
LAB = ROOT / ".github/ci/lava-pr-validation.json"
BUNDLE_SUFFIX = ".qcomflash.tar.gz"
STEM = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]{0,127}")
FINGERPRINT = re.compile(r"[A-Za-z0-9][A-Za-z0-9._+-]{2,63}")
REVISION = re.compile(r"[0-9a-f]{40}")
BOARD = re.compile(r"[a-z0-9][a-z0-9-]{1,63}")
SUITE_STEP = re.compile(r'^cd "\$REPO_PATH/(Runner/suites/System/SystemReady_ACS/'
                        r'(SystemReady_ACS_[A-Za-z]+_Validation))" && \./run\.sh \|\| true$')
COMPLIANCE = "SystemReady_ACS_Compliance_Validation"
# Suffixes a build may append to its fingerprint in a banner: commit count,
# git hash, dirty tree. Anything else after it is another fingerprint.
FINGERPRINT_TAIL = r"(?=(?:-\d+)?(?:-g[0-9a-f]+)?(?:-dirty)?[\s(),])"
# Another fingerprint of the family: the whole token up to its terminator.
# LAVA's monitor runs pexpect on whatever part of a line has arrived
# (lava_dispatcher/actions/test/monitor.py), so the fail branch must not match
# before the token is complete; it then loses to the pass branch, tried first
# at the same position, whenever the banner carries the right fingerprint.
OTHER_TOKEN = r"(?=-[0-9][A-Za-z0-9._+-]*[\s(),])"
RESTORE_HOST = "https://qli-prod-artifacts.qualcomm.com/"


def bundle(media_urls, board, smoke):
    """Return the media_urls key, URL and directory stem of the board's ACS bundle."""
    key = ("acs_smoke_" if smoke else "acs_") + board
    url = media_urls.get(key)
    if not isinstance(url, str) or not url:
        raise ValueError(f"No ACS bundle for {board}: media_urls in .github/ci/lava-pr-validation.json "
                         f"has no {key}. Publish the board's ACS qcomflash bundle and add the key; "
                         "the URL is never derived")
    name = PurePosixPath(urlsplit(url).path).name
    stem = name[:-len(BUNDLE_SUFFIX)] if name.endswith(BUNDLE_SUFFIX) else ""
    if not STEM.fullmatch(stem):
        raise ValueError(f"{key} must name a <stem>{BUNDLE_SUFFIX} bundle whose top directory is <stem>, got {name}")
    return key, url, stem


def plan_suites(read, plan):
    """Ordered (directory, name) of the suites in the ACS plan, the Compliance suite first."""
    document = yaml.safe_load(read(plan))
    steps = document.get("run", {}).get("steps") if isinstance(document, dict) else None
    if not isinstance(steps, list):
        raise ValueError(f"{plan} has no run.steps list")
    suites = [match.groups() for match in (SUITE_STEP.match(str(step)) for step in steps) if match]
    names = [name for _, name in suites]
    if not suites or names[0] != COMPLIANCE or len(set(names)) != len(names):
        raise ValueError(f"{plan} must list each SystemReady_ACS suite once, {COMPLIANCE} first, got "
                         + (", ".join(names) or "none"))
    for directory, name in suites:
        if PurePosixPath(directory).name != name:
            raise ValueError(f"{plan}: {directory} is not the directory of {name}")
    return suites


def suite_definition(read, directory, name, source, params):
    """One LAVA test definition of a suite YAML, checked against its declared params."""
    path = f"{directory}/{name}.yaml"
    document = yaml.safe_load(read(path))
    if not isinstance(document, dict) or document.get("metadata", {}).get("name") != name:
        raise ValueError(f"{path} must be the definition of {name}")
    declared = document.get("params") or {}
    unknown = sorted(set(params) - set(declared))
    if unknown:
        raise ValueError(f"{path} does not declare {', '.join(unknown)}")
    definition = {"from": "url", "repository": source, "strip-components": 1, "path": path, "name": name}
    if params:
        definition["params"] = params
    return definition


def slug(stage):
    """LAVA's monitor test case id of a banner stage (lava_dispatcher/actions/test/monitor.py)."""
    return re.sub(r"\W+", "_", stage.strip().lower())


def fingerprint_monitor(name, start, end, stages, fingerprint, minutes):
    """A monitor passing each banner stage that carries the fingerprint.

    A stage line carrying another fingerprint of the same family (the part before
    the first '-', then '-<digit>' and the rest of the token up to whitespace,
    '(', ')' or ',') is a fail, a stage that never shows it is a missing
    expected case. Both branches need the token's terminator, so a banner
    still arriving matches neither.
    """
    alternatives = "|".join(re.escape(stage) for stage in sorted(stages, key=len, reverse=True))
    result = re.escape(fingerprint) + FINGERPRINT_TAIL
    fixup = {fingerprint: "pass"}
    family = fingerprint.split("-", 1)[0]
    if family != fingerprint and len(family) >= 3:
        result += "|" + re.escape(family) + OTHER_TOKEN
        fixup[family] = "fail"
    return {"test": {"timeout": {"minutes": minutes, "skip": True}, "monitors": [{
        "name": name, "start": start, "end": end,
        "pattern": rf"(?P<test_case_id>{alternatives})[^\r\n]*?(?P<result>{result})",
        "fixupdict": fixup, "expected": [slug(stage) for stage in stages]}]}}


def restore_actions(layout, board, token_name):
    """Flash the lab's health-check bundle of the board and boot it to its login prompt."""
    restore = layout.get("restore")
    if not isinstance(restore, dict):
        raise ValueError(f"{board} has no restore entry in .github/ci/systemready-acs.json: the job would "
                         "leave the shared board on the ACS boot chain")
    url, path = restore.get("url"), restore.get("path")
    if not isinstance(url, str) or not url.startswith(RESTORE_HOST) or not url.endswith(BUNDLE_SUFFIX):
        raise ValueError(f"{board} restore url must be a {RESTORE_HOST} <name>{BUNDLE_SUFFIX} bundle")
    if not isinstance(path, str) or not STEM.fullmatch(path):
        raise ValueError(f"{board} restore path must be the bundle's top directory")
    luns = range(layout["luns"])
    return [
        {"deploy": {"to": "qdl", "qcomflash": {"url": url, "headers": {"QLIAuthorization": token_name}},
                    "timeout": {"minutes": 30}}},
        {"boot": {"method": "qdl", "firehose_program": layout["firehose_program"],
                  "rawprogram": " ".join(f"rawprogram{lun}.xml" for lun in luns),
                  "patch": " ".join(f"patch{lun}.xml" for lun in luns),
                  "path": path, "storage": layout["storage"], "timeout": {"minutes": 20}}},
        {"boot": {"method": "minimal",
                  "auto_login": {"login_prompt": restore["login_prompt"], "username": "root"},
                  "prompts": [restore["shell_prompt"]], "timeout": {"minutes": 10}}},
    ]


def build_job(config, lab, board, fingerprint, revision, smoke, read, token_name, run_id=""):
    """The LAVA job definition of the board's ACS run."""
    if not BOARD.fullmatch(board) or board not in config["boards"]:
        raise ValueError(f"Unknown ACS board {board}, choose from: {', '.join(sorted(config['boards']))}")
    device_type = lab["targets"].get(board)
    if not device_type:
        raise ValueError(f"{board} has no Foundries device type in .github/ci/lava-pr-validation.json targets")
    if not FINGERPRINT.fullmatch(fingerprint):
        raise ValueError("The firmware fingerprint must be 3-64 letters, digits, '.', '_', '+' or '-'")
    if not REVISION.fullmatch(revision):
        raise ValueError("The Testkit revision must be a full 40-character commit SHA")
    layout = config["boards"][board]
    acs = config["acs"]
    run = config["runs"]["smoke" if smoke else "full"]
    key, url, stem = bundle(lab["media_urls"], board, smoke)
    source = f"https://github.com/{controller.REPOSITORY}/archive/{revision}.tar.gz"
    definitions = [suite_definition(read, directory, name, source,
                                    {"FIRMWARE_FINGERPRINT": fingerprint, "DUMP": "1"} if name == COMPLIANCE else {})
                   for directory, name in plan_suites(read, config["plan"])]
    luns = range(layout["luns"])
    stages = layout["fingerprint_stages"]
    restore = restore_actions(layout, board, token_name)
    actions = [
        {"deploy": {"to": "qdl", "rootfs_image": f"{stem}/rootfs.img",
                    "qcomflash": {"url": url, "headers": {"QLIAuthorization": token_name},
                                  "format": "ext4", "overlays": {"lava": True}},
                    "timeout": {"minutes": 40}}},
        {"boot": {"method": "qdl", "firehose_program": layout["firehose_program"],
                  "rawprogram": " ".join(f"rawprogram{lun}.xml" for lun in luns),
                  "patch": " ".join(f"patch{lun}.xml" for lun in luns),
                  "path": stem, "storage": layout["storage"], "timeout": {"minutes": 15}}},
        {"boot": {"method": "minimal", "timeout": {"minutes": 1}}},
        fingerprint_monitor("firmware-fingerprint-cold", layout["boot_marker"], acs["cold_end"],
                            stages, fingerprint, 4),
        fingerprint_monitor("firmware-fingerprint-acs-reboots", layout["boot_marker"], acs["results_synced"],
                            stages, fingerprint, run["acs_minutes"]),
        {"boot": {"method": "minimal", "reset": False, "parameters": {"kernel-start-message": ""},
                  "auto_login": {"login_prompt": acs["completed_prompt"], "username": acs["username"],
                                 "login_commands": ["dmesg -n 1"]},
                  "prompts": [acs["shell_prompt"]], "timeout": {"minutes": 5}}},
        {"test": {"timeout": {"minutes": run["tests_minutes"], "skip": True}, "definitions": definitions}},
        {"test": {"timeout": {"minutes": 3, "skip": True}, "interactive": [{
            "name": "poweroff", "prompts": [acs["poweroff_prompt"]],
            "script": [{"name": "poweroff", "command": "poweroff"}]}]}},
    ] + restore
    restore_minutes = sum(action[next(iter(action))]["timeout"]["minutes"] for action in restore)
    minutes = 40 + 15 + 1 + 4 + run["acs_minutes"] + 5 + run["tests_minutes"] + 3 + restore_minutes + 30
    kind = "smoke (trimmed SCT sequence)" if smoke else "full"
    metadata = {"testkit-systemready-acs": kind, "board": board, "acs-bundle": key,
                "firmware-fingerprint": fingerprint, "testkit-revision": revision,
                "reference-job": str(layout["reference_job"]),
                "restore-bundle": restore[0]["deploy"]["qcomflash"]["url"]}
    if smoke:
        metadata["acs-smoke"] = "SCT sequence trimmed in the bundle: a pipeline check, not compliance results"
    if run_id:
        metadata["testkit-workflow-run"] = run_id
    return {
        "device_type": device_type,
        "job_name": f"SystemReady DT ACS {kind} {board} {fingerprint} testkit {revision[:12]}",
        "priority": 50, "visibility": "public", "metadata": metadata,
        "timeouts": {"job": {"minutes": minutes}, "action": {"minutes": 10}, "connection": {"minutes": 2},
                     "connections": {"lava-test-monitor": {"minutes": run["acs_minutes"]}},
                     "queue": {"minutes": lab["queue_minutes"]}},
        "context": {"test_character_delay": 10},
        "actions": actions,
    }


def repository_reader(gh, revision):
    """Read files of the Testkit repository at a revision through the GitHub API."""
    def read(path):
        if not re.fullmatch(r"Runner/[A-Za-z0-9_./-]+\.yaml", path) or ".." in PurePosixPath(path).parts:
            raise ValueError(f"Refusing to read {path}")
        content = gh.get(f"/repos/{controller.REPOSITORY}/contents/{path}", ref=revision)
        if not isinstance(content, dict) or content.get("encoding") != "base64":
            raise ValueError(f"{path} at {revision} is not a file")
        return base64.b64decode(content["content"]).decode("utf-8")
    return read


def verify_bundle(url):
    """Probe the bundle with the controller's credentials and, when it holds its own token,
    with the token LAVA will use, never printing either."""
    access = {}
    preparation.check_download(url, access)
    if os.environ.get("QLI_S3_TOKEN") or os.environ.get("QLI_ARTIFACT_TOKEN"):
        record = controller.lava().get(f"/api/v0.2/remote-artifact-tokens/{controller.artifact_token_name()}/")
        dispatcher = {"qli_token": record.get("token")}
        if dispatcher["qli_token"] != access.get("qli_token"):
            preparation.check_download(url, dispatcher)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--board", required=True)
    parser.add_argument("--fingerprint", required=True)
    parser.add_argument("--revision", default="")
    parser.add_argument("--smoke", action="store_true")
    parser.add_argument("--submit", action="store_true")
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args(argv)
    revision = args.revision or os.environ.get("GITHUB_SHA", "")
    config = json.loads(CONFIG.read_text(encoding="utf-8"))
    lab = json.loads(LAB.read_text(encoding="utf-8"))
    token_name = controller.artifact_token_name()
    gh = controller.github()
    if REVISION.fullmatch(revision):
        commit = gh.get(f"/repos/{controller.REPOSITORY}/commits/{revision}")
        if commit.get("sha") != revision:
            raise ValueError(f"{revision} is not a commit GitHub serves for {controller.REPOSITORY} "
                             "(its branches, pull requests and their forks)")
    job = build_job(config, lab, args.board, args.fingerprint, revision, args.smoke,
                    repository_reader(gh, revision), token_name, os.environ.get("GITHUB_RUN_ID", ""))
    url = job["actions"][0]["deploy"]["qcomflash"]["url"]
    verify_bundle(url)
    verify_bundle(job["metadata"]["restore-bundle"])
    definition = yaml.safe_dump(job, sort_keys=False)
    args.output.mkdir(parents=True, exist_ok=True)
    (args.output / "job.yaml").write_text(definition, encoding="utf-8")
    api = controller.lava()
    error = controller.definition_validation_error(api, "/api/v0.2/jobs/validate/",
                                                   {"definition": definition, "strict": True}, "Job valid.")
    if error:
        raise ValueError(f"LAVA rejected the ACS job: {error}")
    print(f"Prepared and validated {job['job_name']} on {job['device_type']} from {url}")
    if not args.submit:
        print("Not submitted, rerun with submit to run it.")
        return 0
    result = api.request("POST", "/api/v0.2/jobs/", json={"definition": definition}).json()
    ids = result.get("job_ids", []) if isinstance(result, dict) else []
    if not isinstance(ids, list) or len(ids) != 1 or not re.fullmatch(r"[1-9][0-9]*", str(ids[0])):
        raise RuntimeError("Expected one LAVA job ID")
    link = f"{controller.LAVA}/scheduler/job/{ids[0]}"
    (args.output / "job.json").write_text(json.dumps({"id": int(ids[0]), "url": link}) + "\n", encoding="utf-8")
    print(f"Submitted LAVA job {ids[0]}: {link}")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (ValueError, RuntimeError, controller.APIError) as failure:
        print(f"::error::{failure}")
        sys.exit(1)
