# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

"""Offline tests of the SystemReady ACS job builder, no credentials, network or LAVA."""

from contextlib import redirect_stdout
from copy import deepcopy
import io
import json
from pathlib import Path
import re
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch

import yaml

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / ".github/ci"))
import systemready_acs_job as acs  # noqa: E402

REVISION = "a" * 40
FINGERPRINT = "RB3G2FP-261005-174956-sr"
SUITES = ["Compliance", "SCT", "BSA", "FWTS", "DT", "Standalone", "PFDI", "PostScript"]
BASE = "Runner/suites/System/SystemReady_ACS"
URL = "https://qli-prod-artifacts.qualcomm.com/qli-prd-foundri-lava-gh-artifacts/acs/rb3gen2-acs.qcomflash.tar.gz"
SMOKE_URL = "https://qli-prod-artifacts.qualcomm.com/qli-prd-foundri-lava-gh-artifacts/acs/rb3gen2-acs-smoke.qcomflash.tar.gz"
RESTORE_URL = ("https://qli-prod-artifacts.qualcomm.com/qli-prd-foundri-lava-gh-artifacts/health-check/mini/"
               "qcs6490-rb3gen2/qcs6490-rb3gen2.qcomflash.tar.gz")
# Banners of one cold boot of the open-boot-stack firmware, as the reference
# jobs print them (lava.infra.foundries.io 471091 and 554879).
BANNERS = ("NOTICE:  BL2: v2.12.0(release):{fp} (Oct  5 2026)\r\n"
           "NOTICE:  BL31: v2.12.0(release):{fp} (Oct  5 2026)\r\n"
           "I/TC: OP-TEE version: 4.7.0-{fp} (gcc version 13.3.0) #1 Sun Oct  5 17:49:56 UTC 2026 aarch64\r\n"
           "U-Boot 2026.01-{fp}-3-g1a2b3c4-dirty (Oct 05 2026 - 17:49:56 +0000)\r\n")


def first_revision_monitor(stages, fingerprint):
    """The fingerprint pattern of the first revision of this builder, whose fail
    branch needed only the family and '-<digit>'."""
    alternatives = "|".join(re.escape(stage) for stage in sorted(stages, key=len, reverse=True))
    family = fingerprint.split("-", 1)[0]
    result = re.escape(fingerprint) + acs.FINGERPRINT_TAIL + "|" + re.escape(family) + r"(?=-[0-9])"
    return {"pattern": rf"(?P<test_case_id>{alternatives})[^\r\n]*?(?P<result>{result})",
            "fixupdict": {fingerprint: "pass", family: "fail"}}


def verdict_of(monitor, match):
    return (re.sub(r"\W+", "_", match["test_case_id"].strip().lower()),
            monitor["fixupdict"].get(match["result"], match["result"]))


def cut_verdicts(monitor, line):
    """The verdict of every cut point of a line: what the monitor records when a
    serial chunk ends there and the regex is tried on the part received so far."""
    pattern = re.compile(monitor["pattern"])
    verdicts = []
    for cut in range(1, len(line) + 1):
        match = pattern.search(line[:cut])
        verdicts.append(verdict_of(monitor, match) if match else None)
    return verdicts


def streamed_verdicts(monitor, text):
    """Feed text one character at a time like pexpect's expect loop in LAVA's
    monitor (lava_dispatcher/actions/test/monitor.py): try the regex on the
    buffer after each arrival, record a match and drop the buffer up to its end."""
    pattern = re.compile(monitor["pattern"])
    buffer, verdicts = "", []
    for character in text:
        buffer += character
        match = pattern.search(buffer)
        if match:
            verdicts.append(verdict_of(monitor, match))
            buffer = buffer[match.end():]
    return verdicts


def plan(names):
    steps = ["REPO_PATH=$PWD"]
    for name in names:
        suite = f"SystemReady_ACS_{name}_Validation"
        steps += [f'cd "$REPO_PATH/{BASE}/{suite}" && ./run.sh || true',
                  f"$REPO_PATH/Runner/utils/send-to-lava.sh {suite}_cases.res || true",
                  f"$REPO_PATH/Runner/utils/send-to-lava.sh {suite}.res || true"]
    return yaml.safe_dump({"metadata": {"name": "systemready-acs"}, "run": {"steps": steps}})


def suite_yaml(name):
    params = {"RESULTS": None}
    if name == acs.COMPLIANCE:
        params.update(REQUIRED_SUITES=None, SUMMARY_SHA256=None, FIRMWARE_FINGERPRINT=None, DUMP="0")
    return yaml.safe_dump({"metadata": {"name": name}, "params": params, "run": {"steps": ["./run.sh"]}})


def repository(names=SUITES, plan_text=None):
    files = {"Runner/plans/systemready-acs.yaml": plan_text or plan(names)}
    for name in names:
        suite = f"SystemReady_ACS_{name}_Validation"
        files[f"{BASE}/{suite}/{suite}.yaml"] = suite_yaml(suite)

    def read(path):
        if path not in files:
            raise ValueError(f"missing {path}")
        return files[path]
    return read


class SystemReadyAcsJob(unittest.TestCase):
    def setUp(self):
        self.config = json.loads(acs.CONFIG.read_text(encoding="utf-8"))
        self.lab = json.loads(acs.LAB.read_text(encoding="utf-8"))
        self.lab["media_urls"] = dict(self.lab["media_urls"], **{"acs_rb3gen2-core-kit": URL,
                                                                 "acs_smoke_rb3gen2-core-kit": SMOKE_URL})

    def build(self, **overrides):
        arguments = dict(config=self.config, lab=self.lab, board="rb3gen2-core-kit", fingerprint=FINGERPRINT,
                         revision=REVISION, smoke=False, read=repository(), token_name="Q_QLI_S3_TOKEN")
        arguments.update(overrides)
        return acs.build_job(**arguments)

    def test_configured_boards_use_lab_device_types(self):
        for board, layout in self.config["boards"].items():
            self.assertIn(board, self.lab["targets"])
            self.assertGreater(layout["luns"], 0)
            self.assertTrue(layout["fingerprint_stages"])

    def test_refuses_board_without_bundle_key(self):
        lab = deepcopy(self.lab)
        del lab["media_urls"]["acs_rb3gen2-core-kit"]
        with self.assertRaisesRegex(ValueError, "has no acs_rb3gen2-core-kit.*never derived"):
            self.build(lab=lab)
        with self.assertRaisesRegex(ValueError, "has no acs_smoke_eliza-evk-emmc"):
            self.build(board="eliza-evk-emmc", smoke=True)

    def test_main_media_urls_carry_no_invented_bundle(self):
        lab = json.loads(acs.LAB.read_text(encoding="utf-8"))
        for board in self.config["boards"]:
            for smoke in (False, True):
                if ("acs_smoke_" if smoke else "acs_") + board not in lab["media_urls"]:
                    with self.assertRaises(ValueError):
                        acs.bundle(lab["media_urls"], board, smoke)

    def test_refuses_bundle_not_named_as_qcomflash(self):
        for url in ("https://qli-prod-artifacts.qualcomm.com/x/acs.tar.gz",
                    "https://qli-prod-artifacts.qualcomm.com/x/.qcomflash.tar.gz"):
            with self.assertRaisesRegex(ValueError, "qcomflash"):
                acs.bundle({"acs_b": url}, "b", False)

    def test_rejects_invalid_inputs(self):
        with self.assertRaisesRegex(ValueError, "Unknown ACS board"):
            self.build(board="no-such-board")
        with self.assertRaisesRegex(ValueError, "fingerprint"):
            self.build(fingerprint="bad fingerprint")
        with self.assertRaisesRegex(ValueError, "40-character"):
            self.build(revision="main")
        lab = deepcopy(self.lab)
        del lab["targets"]["rb3gen2-core-kit"]
        with self.assertRaisesRegex(ValueError, "no Foundries device type"):
            self.build(lab=lab)

    def test_job_shape(self):
        job = self.build()
        self.assertEqual(job["device_type"], "qcs6490-rb3gen2")
        kinds = [next(iter(action)) for action in job["actions"]]
        self.assertEqual(kinds, ["deploy", "boot", "boot", "test", "test", "boot", "test", "test",
                                 "deploy", "boot", "boot"])
        deploy = job["actions"][0]["deploy"]
        self.assertEqual(deploy["to"], "qdl")
        self.assertEqual(deploy["rootfs_image"], "rb3gen2-acs/rootfs.img")
        self.assertEqual(deploy["qcomflash"], {"url": URL, "headers": {"QLIAuthorization": "Q_QLI_S3_TOKEN"},
                                               "format": "ext4", "overlays": {"lava": True}})
        qdl = job["actions"][1]["boot"]
        self.assertEqual((qdl["method"], qdl["path"], qdl["storage"], qdl["firehose_program"]),
                         ("qdl", "rb3gen2-acs", "ufs", "prog_firehose_ddr.elf"))
        self.assertEqual(qdl["rawprogram"].split(), [f"rawprogram{lun}.xml" for lun in range(6)])
        self.assertEqual(qdl["patch"].split(), [f"patch{lun}.xml" for lun in range(6)])
        self.assertEqual(job["actions"][2]["boot"]["method"], "minimal")
        cold, reboots = (job["actions"][index]["test"]["monitors"][0] for index in (3, 4))
        self.assertEqual((cold["start"], cold["end"]), ("SBL1, End", "UEFI Interactive Shell"))
        self.assertEqual(reboots["end"], "Please wait acs results are syncing on storage medium")
        self.assertEqual(reboots["expected"], ["bl2", "bl31", "op_tee_version", "u_boot"])
        self.assertEqual(job["actions"][4]["test"]["timeout"]["minutes"], 720)
        self.assertEqual(job["timeouts"]["connections"]["lava-test-monitor"]["minutes"], 720)
        login = job["actions"][5]["boot"]
        self.assertIs(login["reset"], False)
        self.assertEqual(login["auto_login"]["login_prompt"], "ACS automated test suites run is completed")
        self.assertEqual(login["auto_login"]["username"], "root")
        self.assertEqual(login["prompts"], ["root@genericarm64:~#"])
        definitions = job["actions"][6]["test"]["definitions"]
        self.assertEqual([item["name"] for item in definitions],
                         [f"SystemReady_ACS_{name}_Validation" for name in SUITES])
        for item in definitions:
            self.assertEqual(item["repository"],
                             f"https://github.com/qualcomm-linux/qcom-linux-testkit/archive/{REVISION}.tar.gz")
            self.assertEqual((item["from"], item["strip-components"]), ("url", 1))
            self.assertEqual(item["path"], f"{BASE}/{item['name']}/{item['name']}.yaml")
            self.assertRegex(item["name"], r"^[\w-]+$")
        self.assertEqual(definitions[0]["params"], {"FIRMWARE_FINGERPRINT": FINGERPRINT, "DUMP": "1"})
        self.assertTrue(all("params" not in item for item in definitions[1:]))
        poweroff = job["actions"][7]["test"]["interactive"][0]
        self.assertEqual(poweroff["script"], [{"name": "poweroff", "command": "poweroff"}])
        self.assertEqual(job["metadata"]["acs-bundle"], "acs_rb3gen2-core-kit")
        restore = job["actions"][8]["deploy"]
        self.assertEqual(restore["to"], "qdl")
        self.assertEqual(restore["qcomflash"], {"url": RESTORE_URL, "headers": {"QLIAuthorization": "Q_QLI_S3_TOKEN"}})
        self.assertNotIn("rootfs_image", restore)
        flash = job["actions"][9]["boot"]
        self.assertEqual((flash["method"], flash["path"], flash["storage"], flash["firehose_program"]),
                         ("qdl", "flash_qcs6490-rb3gen2", "ufs", "prog_firehose_ddr.elf"))
        self.assertEqual(flash["rawprogram"], qdl["rawprogram"])
        self.assertEqual(flash["patch"], qdl["patch"])
        baseline = job["actions"][10]["boot"]
        self.assertEqual(baseline["method"], "minimal")
        self.assertNotIn("reset", baseline)
        self.assertEqual(baseline["auto_login"], {"login_prompt": "qcs6490-rb3gen2 login:", "username": "root"})
        self.assertEqual(baseline["prompts"], ["root@qcs6490\\-rb3gen2:[^\\r\\n#]*# "])
        self.assertEqual(job["metadata"]["restore-bundle"], RESTORE_URL)
        # A timed-out monitor, suite run or poweroff keeps its fail result and
        # the job goes on to the restore (LAVA Pipeline.run_actions, timeout
        # skip), as in 554879. A boot timeout is a JobError LAVA never skips,
        # so the ACS login carries no skip.
        blocks = [action[next(iter(action))] for action in job["actions"]]
        self.assertEqual([index for index, block in enumerate(blocks) if block["timeout"].get("skip")],
                         [3, 4, 6, 7])
        # One namespace: LAVA refuses a job where only some actions have one.
        self.assertTrue(all("namespace" not in block for block in blocks))
        steps = sum(action[next(iter(action))]["timeout"]["minutes"] for action in job["actions"])
        self.assertGreaterEqual(job["timeouts"]["job"]["minutes"], steps)
        self.assertEqual(yaml.safe_load(yaml.safe_dump(job, sort_keys=False)), job)

    def test_smoke_selects_the_trimmed_bundle(self):
        job = self.build(smoke=True)
        self.assertEqual(job["actions"][0]["deploy"]["qcomflash"]["url"], SMOKE_URL)
        self.assertEqual(job["actions"][1]["boot"]["path"], "rb3gen2-acs-smoke")
        self.assertEqual(job["actions"][4]["test"]["timeout"]["minutes"], 180)
        self.assertEqual(job["metadata"]["acs-bundle"], "acs_smoke_rb3gen2-core-kit")
        self.assertIn("acs-smoke", job["metadata"])
        self.assertLess(job["timeouts"]["job"]["minutes"], self.build()["timeouts"]["job"]["minutes"])

    def test_fingerprint_monitor_pattern(self):
        monitor = self.build()["actions"][4]["test"]["monitors"][0]
        pattern = re.compile(monitor["pattern"])

        def verdict(line):
            match = pattern.search(line)
            if not match:
                return None
            result = monitor["fixupdict"].get(match["result"], match["result"])
            return re.sub(r"\W+", "_", match["test_case_id"].strip().lower()), result

        self.assertEqual(verdict(f"NOTICE:  BL31: v2.12.0(release):{FINGERPRINT} (Oct  5 2026)\r\n"),
                         ("bl31", "pass"))
        self.assertEqual(verdict(f"U-Boot 2026.01-{FINGERPRINT}-3-g1a2b3c4-dirty (Oct 05 2026)\r\n"),
                         ("u_boot", "pass"))
        self.assertEqual(verdict(f"I/TC: OP-TEE version: 4.7.0 ({FINGERPRINT}) #1\r\n"),
                         ("op_tee_version", "pass"))
        self.assertEqual(verdict("NOTICE:  BL2: v2.12.0(release):RB3G2FP-261001-000000-sr \r\n"),
                         ("bl2", "fail"))
        self.assertEqual(verdict(f"NOTICE:  BL31: v2.12.0(release):{FINGERPRINT}2 \r\n"), ("bl31", "fail"))
        self.assertIsNone(verdict("Format: Log Type - Time(microsec) - Message\r\n"))

    def test_fingerprint_monitor_waits_for_the_whole_token(self):
        for board, fingerprint in (("rb3gen2-core-kit", FINGERPRINT), ("eliza-evk-emmc", "QCDFP-261105-704")):
            stages = self.config["boards"][board]["fingerprint_stages"]
            monitor = acs.fingerprint_monitor("m", "s", "e", stages, fingerprint, 4)["test"]["monitors"][0]
            old = first_revision_monitor(stages, fingerprint)
            boot = BANNERS.format(fp=fingerprint)
            old_fails = 0
            for line in boot.splitlines(keepends=True):
                cuts = cut_verdicts(monitor, line)
                self.assertNotIn("fail", [item[1] for item in cuts if item], (board, line))
                self.assertEqual(cuts[-1][1], "pass", (board, line))
                old_fails += sum(1 for item in cut_verdicts(old, line) if item and item[1] == "fail")
            self.assertGreater(old_fails, 0, f"the first revision's pattern passes every cut on {board}")
            expected = [("bl2", "pass"), ("bl31", "pass"), ("op_tee_version", "pass"), ("u_boot", "pass")]
            self.assertEqual(streamed_verdicts(monitor, boot), expected, board)
            self.assertIn("fail", [item[1] for item in streamed_verdicts(old, boot)], board)

    def test_fingerprint_monitor_fails_another_fingerprint_once_complete(self):
        for fingerprint, other in ((FINGERPRINT, "RB3G2FP-261001-000000-sr"), (FINGERPRINT, FINGERPRINT + "2"),
                                   ("QCDFP-261105-704", "QCDFP-261121-18"), ("QCDFP-261105-704", "QCDFP-261105-7045")):
            monitor = acs.fingerprint_monitor("m", "s", "e", ["BL2", "BL31", "OP-TEE version", "U-Boot"],
                                              fingerprint, 4)["test"]["monitors"][0]
            line = f"NOTICE:  BL31: v2.12.0(release):{other} (Oct  5 2026)\r\n"
            cuts = cut_verdicts(monitor, line)
            first = next(index for index, item in enumerate(cuts) if item)
            self.assertEqual(first, line.index(other) + len(other), (fingerprint, other))
            self.assertEqual(cuts[first], ("bl31", "fail"))
            self.assertEqual(streamed_verdicts(monitor, line), [("bl31", "fail")])

    def test_refuses_board_without_restore(self):
        config = deepcopy(self.config)
        del config["boards"]["rb3gen2-core-kit"]["restore"]
        with self.assertRaisesRegex(ValueError, "no restore entry.*ACS boot chain"):
            self.build(config=config)
        config = deepcopy(self.config)
        config["boards"]["rb3gen2-core-kit"]["restore"]["url"] = "https://example.com/x.qcomflash.tar.gz"
        with self.assertRaisesRegex(ValueError, "restore url"):
            self.build(config=config)
        config = deepcopy(self.config)
        config["boards"]["rb3gen2-core-kit"]["restore"]["path"] = "../x"
        with self.assertRaisesRegex(ValueError, "restore path"):
            self.build(config=config)

    def test_every_board_restores_from_its_health_check_bundle(self):
        for board, layout in self.config["boards"].items():
            restore = layout["restore"]
            device_type = self.lab["targets"][board]
            self.assertEqual(restore["url"].rsplit("/", 2)[1:], [device_type, f"{device_type}.qcomflash.tar.gz"])
            self.assertEqual(restore["path"], f"flash_{device_type}")
            self.assertEqual(restore["login_prompt"], f"{device_type} login:")
            self.assertTrue(re.match(restore["shell_prompt"], f"root@{device_type}:~# "))
            self.assertIsInstance(restore["health_check_job"], int)

    def test_fingerprint_without_family_matches_only_itself(self):
        monitor = acs.fingerprint_monitor("m", "s", "e", ["BL31"], "FP2026", 4)["test"]["monitors"][0]
        self.assertEqual(monitor["fixupdict"], {"FP2026": "pass"})
        self.assertIsNone(re.search(monitor["pattern"], "BL31: FP2025 \r\n"))

    def test_plan_order_and_shape(self):
        with self.assertRaisesRegex(ValueError, "Compliance_Validation first"):
            self.build(read=repository(["SCT", "Compliance"]))
        with self.assertRaisesRegex(ValueError, "once"):
            self.build(read=repository(["Compliance", "SCT", "SCT"]))
        with self.assertRaisesRegex(ValueError, "no run.steps"):
            self.build(read=repository(plan_text="metadata: {}\n"))
        self.assertEqual(len(self.build(read=repository(["Compliance", "SCT"]))["actions"][6]["test"]["definitions"]), 2)

    def test_suite_yaml_must_match_and_declare_params(self):
        read = repository()

        def renamed(path):
            text = read(path)
            return text.replace("SystemReady_ACS_BSA_Validation", "Other") if path.endswith("BSA_Validation.yaml") else text
        with self.assertRaisesRegex(ValueError, "definition of SystemReady_ACS_BSA_Validation"):
            self.build(read=renamed)

        def undeclared(path):
            text = read(path)
            return text.replace("  FIRMWARE_FINGERPRINT: null\n", "") if "Compliance" in path else text
        with self.assertRaisesRegex(ValueError, "does not declare FIRMWARE_FINGERPRINT"):
            self.build(read=undeclared)

    def test_repository_reader_refuses_other_paths(self):
        gh = Mock()
        read = acs.repository_reader(gh, REVISION)
        for path in ("Runner/../.github/x.yaml", ".github/ci/x.yaml", "Runner/suites/x.sh"):
            with self.assertRaisesRegex(ValueError, "Refusing"):
                read(path)
        gh.get.return_value = {"encoding": "base64", "content": "bWV0YWRhdGE6IHt9Cg=="}
        self.assertEqual(read("Runner/plans/systemready-acs.yaml"), "metadata: {}\n")
        gh.get.assert_called_once_with("/repos/qualcomm-linux/qcom-linux-testkit/contents/"
                                       "Runner/plans/systemready-acs.yaml", ref=REVISION)

    def run_main(self, submit, validation=""):
        gh = Mock()
        gh.get.side_effect = lambda path, **params: (
            {"sha": REVISION} if path.endswith(f"/commits/{REVISION}") else None)
        api = Mock()
        api.request.return_value.json.return_value = {"job_ids": [471091]}
        with tempfile.TemporaryDirectory() as temporary, \
                patch.object(acs.controller, "github", return_value=gh), \
                patch.object(acs.controller, "lava", return_value=api), \
                patch.object(acs.controller, "definition_validation_error", return_value=validation) as validate, \
                patch.object(acs, "repository_reader", return_value=repository()), \
                patch.object(acs, "verify_bundle") as verify, \
                patch.object(acs, "LAB", Path(temporary) / "lab.json"), \
                patch.dict("os.environ", {"LAVA_ARTIFACT_TOKEN_NAME": "Q_QLI_S3_TOKEN", "GITHUB_SHA": REVISION}), \
                redirect_stdout(io.StringIO()):
            (Path(temporary) / "lab.json").write_text(json.dumps(self.lab), encoding="utf-8")
            arguments = ["--board", "rb3gen2-core-kit", "--fingerprint", FINGERPRINT,
                         "--output", str(Path(temporary) / "out")] + (["--submit"] if submit else [])
            status = acs.main(arguments)
            output = Path(temporary) / "out"
            job = yaml.safe_load((output / "job.yaml").read_text(encoding="utf-8"))
            submitted = json.loads((output / "job.json").read_text()) if (output / "job.json").exists() else None
        return status, job, submitted, verify, validate, api

    def test_main_validates_without_submitting(self):
        status, job, submitted, verify, validate, api = self.run_main(False)
        self.assertEqual(status, 0)
        self.assertEqual([call.args for call in verify.call_args_list], [(URL,), (RESTORE_URL,)])
        self.assertEqual(validate.call_args.args[1], "/api/v0.2/jobs/validate/")
        self.assertIsNone(submitted)
        api.request.assert_not_called()
        self.assertNotIn("token", json.dumps(job).lower().replace("q_qli_s3_token", ""))

    def test_main_submits_one_job(self):
        status, _, submitted, _, _, api = self.run_main(True)
        self.assertEqual(status, 0)
        self.assertEqual(submitted, {"id": 471091, "url": "https://lava.infra.foundries.io/scheduler/job/471091"})
        self.assertEqual(api.request.call_args.args[:2], ("POST", "/api/v0.2/jobs/"))

    def test_main_stops_when_lava_rejects_the_job(self):
        with self.assertRaisesRegex(ValueError, "LAVA rejected"):
            self.run_main(True, validation="Invalid job: bad")

    def test_verify_bundle_checks_dispatcher_token(self):
        api = Mock()
        api.get.return_value = {"token": "dispatcher"}
        with patch.object(acs.preparation, "check_download") as check, \
                patch.object(acs.controller, "lava", return_value=api), \
                patch.dict("os.environ", {"QLI_S3_TOKEN": "controller", "LAVA_ARTIFACT_TOKEN_NAME": "Q_QLI_S3_TOKEN"}):
            check.side_effect = lambda url, access: access.setdefault("qli_token", "controller")
            acs.verify_bundle(URL)
        self.assertEqual([call.args[1] for call in check.call_args_list],
                         [{"qli_token": "controller"}, {"qli_token": "dispatcher"}])
        api.get.assert_called_once_with("/api/v0.2/remote-artifact-tokens/Q_QLI_S3_TOKEN/")


if __name__ == "__main__":
    unittest.main()
