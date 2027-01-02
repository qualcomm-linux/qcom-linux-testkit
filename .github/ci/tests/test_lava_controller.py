# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

"""Offline controller regression tests, no credentials, targets or PR execution."""

from contextlib import redirect_stdout
from copy import deepcopy
import hashlib
import io
from pathlib import Path, PurePosixPath
import json
import os
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
import time
import unittest
from unittest.mock import Mock, patch

import yaml

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / ".github/workflows"))
import lava_pr_validation as controller
import lava_pr_prepare as preparation

BASE, HEAD, MERGE, PLAN, CONTROLLER = (char * 40 for char in "abcde")
SUITE = "Runner/suites/Kernel/Example"
DEFINITION = f"{SUITE}/Example.yaml"


def pull_request():
    return dict(number=42, state="open", html_url="https://github.com/example/repo/pull/42",
                head=dict(sha=HEAD, repo=dict(full_name="example/testkit")),
                base=dict(sha=BASE, ref="main"), merge_commit_sha=MERGE, mergeable=True)


class OfflineTest(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.folder = Path(self.temporary.name)
        # Fail closed if any test accidentally reaches the real APIs.
        network = patch("requests.sessions.Session.request", side_effect=AssertionError("Unexpected network access"))
        network.start()
        self.addCleanup(network.stop)
        environment = patch.dict(os.environ, {
            "PR_NUMBER": "42", "PR_REVISION": HEAD, "VALIDATION_RUN_ID": "123",
            "GITHUB_RUN_ID": "123", "GITHUB_RUN_ATTEMPT": "1", "GITHUB_RUN_NUMBER": "4",
            "GITHUB_SHA": CONTROLLER, "GITHUB_OUTPUT": str(self.folder / "outputs"),
            "INCLUDE_META_QCOM": "false", "SUBMIT_REQUEST": "true",
        }, clear=True)
        environment.start()
        self.addCleanup(environment.stop)


class ApprovalTests(OfflineTest):
    def test_head_validation_state_uses_latest_controller_status(self):
        gh = Mock()
        gh.pages.return_value = [
            {"context": "LAVA PR validation", "state": "pending", "creator": {"login": "contributor"}},
            {"context": "Other", "state": "success", "creator": {"login": "github-actions[bot]"}},
            {"context": "LAVA PR validation", "state": "success", "creator": {"login": "github-actions[bot]"}},
            {"context": "LAVA PR validation", "state": "failure", "creator": {"login": "github-actions[bot]"}}]
        self.assertEqual(controller.head_validation_state(gh, HEAD), "success")
        gh.pages.assert_called_once_with(f"/repos/{controller.REPOSITORY}/commits/{HEAD}/statuses", per_page=100)
        gh.pages.return_value = [{"context": "LAVA PR validation", "state": "pending", "creator": {"login": "someone"}}]
        self.assertIsNone(controller.head_validation_state(gh, HEAD))


class FakeApprovalGitHub:
    """Serve one approved PR, its changed files and file contents at the head."""

    def __init__(self, files, contents):
        self.files, self.contents = files, contents
        self.dispatched, self.summaries, self.content_reads = [], [], []
        endpoint = f"/repos/{controller.REPOSITORY}"
        self.reviewer = dict(id=7, login="maintainer")
        self.review = dict(id=5, state="APPROVED", commit_id=HEAD, user=self.reviewer)
        self.responses = {
            f"{endpoint}/actions/workflows/lava-pr-approval.yml": dict(id=3),
            f"{endpoint}/actions/runs/99": dict(
                repository=dict(full_name=controller.REPOSITORY), workflow_id=3,
                path=".github/workflows/lava-pr-approval.yml", event="pull_request_review",
                status="completed", conclusion="success", actor=dict(id=7), head_branch="topic", head_sha=HEAD,
                display_title="LAVA PR approval - PR #42 review 5 - approved"),
            f"{endpoint}/pulls/42": dict(state="open", draft=False, changed_files=len(files),
                                         head=dict(sha=HEAD, ref="topic"),
                                         base=dict(ref="main", repo=dict(full_name=controller.REPOSITORY))),
            f"{endpoint}/pulls/42/reviews/5": self.review,
            f"{endpoint}/collaborators/maintainer/permission": dict(permission="write"),
        }

    def get(self, path, **params):
        prefix = f"/repos/{controller.REPOSITORY}/contents/"
        if path.startswith(prefix):
            if params != dict(ref=HEAD):
                raise AssertionError(f"Contents must be read at the PR head, got {params}")
            name = path[len(prefix):]
            self.content_reads.append(name)
            if name not in self.contents:
                raise controller.APIError(f"GET {path}: HTTP 404", 404)
            return dict(type="file", encoding="base64",
                        content=controller.base64.b64encode(self.contents[name].encode()).decode())
        return self.responses[path]

    def pages(self, path, key=None, **params):
        if path.endswith("/pulls/42/reviews"):
            return [self.review]
        if path.endswith("/pulls/42/files"):
            return self.files
        if path.endswith("/check-runs") or path.endswith("/statuses"):
            return []
        raise AssertionError(f"Unexpected page request {path}")

    def request(self, method, path, **kwargs):
        if path.endswith("/dispatches"):
            self.dispatched.append(kwargs["json"]["inputs"])
        elif path.endswith("/check-runs") or "/check-runs/" in path:
            self.summaries.append(kwargs["json"]["output"]["summary"])
        else:
            raise AssertionError(f"Unexpected {method} {path}")
        return Mock(json=Mock(return_value=dict(id=11)))


class ApprovalImageTests(OfflineTest):
    """Approval runs pick the OSTree (catchall) image only for suites that need OSTree."""

    PLAIN = "Runner/suites/Kernel/Baseport/Plain_Check"
    EFI = "Runner/suites/System/check_efi_layout"
    OSTREE = "Runner/suites/System/check_ostree_admin_status"

    def approve(self, files, contents):
        gh = FakeApprovalGitHub([dict(filename=name, status=status) for name, status in files], contents)
        event = self.folder / "event.json"
        event.write_text(json.dumps(dict(workflow_run=dict(id=99))))
        environment = dict(GITHUB_EVENT_NAME="workflow_run", GITHUB_REPOSITORY=controller.REPOSITORY,
                           GITHUB_EVENT_PATH=str(event), GITHUB_STEP_SUMMARY=str(self.folder / "summary.md"))
        output = io.StringIO()
        with patch.object(controller, "github", return_value=gh), patch.dict(os.environ, environment), \
                redirect_stdout(output):
            controller.dispatch_approval()
        self.assertEqual(len(gh.dispatched), 1)
        return gh, output.getvalue()

    def assert_image(self, gh, output, distro):
        self.assertEqual(gh.dispatched[0]["distro"], distro)
        self.assertEqual(gh.dispatched[0]["image_type"], "both")
        self.assertIn(f"latest {distro} base + overlay images", output)
        self.assertIn(f"latest {distro} base + overlay images", (self.folder / "summary.md").read_text())
        self.assertTrue(all(f"latest {distro} base + overlay images" in summary for summary in gh.summaries))

    def test_ostree_suite_path_selects_catchall_without_reading_runners(self):
        gh, output = self.approve([(f"{self.OSTREE}/run.sh", "modified")], {})
        self.assert_image(gh, output, "qcom-distro-catchall")
        self.assertIn(f"{self.OSTREE} is an OSTree suite", output)
        self.assertEqual(gh.content_reads, [])

    def test_runner_reading_ostree_selects_catchall(self):
        runner = "#!/bin/sh\n# Checks the EFI layout.\nif [ ! -d /ostree ]; then\n    exit 0\nfi\n"
        gh, output = self.approve([(f"{self.EFI}/check_efi_layout.yaml", "modified")],
                                  {f"{self.EFI}/run.sh": runner})
        self.assert_image(gh, output, "qcom-distro-catchall")
        self.assertIn(f"{self.EFI}/run.sh uses /ostree", output)
        self.assertNotIn("if [", output)

    def test_runner_dependencies_that_need_ostree(self):
        for line, marker in (("[ -e /run/ostree-booted ] || exit 0", "/ostree"),
                             ("ostree admin status", "the ostree tool"),
                             ("command -v ostree >/dev/null", "the ostree tool"),
                             ("deployment=$(ostree rev-parse x)", "the ostree tool"),
                             ("ls /sysroot/ostree/deploy", "/ostree")):
            with self.subTest(line=line):
                gh = FakeApprovalGitHub([], {f"{self.EFI}/run.sh": f"#!/bin/sh\n{line}\n"})
                distro, reason = controller.approval_distro(
                    gh, [dict(filename=f"{self.EFI}/run.sh", status="added")], HEAD, {})
                self.assertEqual(distro, "qcom-distro-catchall")
                self.assertEqual(reason, f"{self.EFI}/run.sh uses {marker}")

    def test_non_ostree_pr_stays_on_meta_qcom_main(self):
        runner = ("#!/bin/sh\n# Not an OSTree test, see ostree docs.\n. \"$TOOLS/lib_ostree_free.sh\"\n"
                  "OSTREE_HINT=0\nlog_info \"not an OSTree image\"\n")
        gh, output = self.approve([(f"{self.PLAIN}/data/input.txt", "added"), (f"{self.PLAIN}/README.md", "modified"),
                                   ("Runner/suites/System/old_ostree_suite/run.sh", "removed")],
                                  {f"{self.PLAIN}/run.sh": runner})
        self.assert_image(gh, output, "meta-qcom-main")
        self.assertNotIn("OSTree image because", output)
        # The nearest run.sh above a changed file owns it, each runner is read once.
        self.assertEqual(gh.content_reads, [f"{self.PLAIN}/data/run.sh", f"{self.PLAIN}/run.sh"])

    def test_mixed_pr_selects_catchall(self):
        gh, output = self.approve([(f"{self.PLAIN}/run.sh", "modified"), (f"{self.EFI}/run.sh", "modified")],
                                  {f"{self.PLAIN}/run.sh": "#!/bin/sh\nexit 0\n",
                                   f"{self.EFI}/run.sh": "#!/bin/sh\nfindmnt /boot && ls /ostree/deploy\n"})
        self.assert_image(gh, output, "qcom-distro-catchall")
        self.assertIn(f"{self.EFI}/run.sh uses /ostree", output)

    def test_unusual_suite_paths_are_not_echoed(self):
        name = "Runner/suites/System/[x](https://example.invalid)_ostree/run.sh"
        distro, reason = controller.approval_distro(FakeApprovalGitHub([], {}),
                                                    [dict(filename=name, status="added")], HEAD, {})
        self.assertEqual((distro, reason), ("qcom-distro-catchall", "a changed suite is an OSTree suite"))

    def test_association_owner_is_checked(self):
        gh = FakeApprovalGitHub([], {f"{self.EFI}/run.sh": "ostree admin status\n"})
        distro, reason = controller.approval_distro(
            gh, [dict(filename="Runner/utils/lib_boot.sh", status="modified")], HEAD,
            {"Runner/utils/lib_boot.sh": [self.EFI]})
        self.assertEqual((distro, reason), ("qcom-distro-catchall", f"{self.EFI}/run.sh uses the ostree tool"))


class RevisionTests(OfflineTest):
    def test_current_head_requires_exact_merge_parents(self):
        gh = Mock()
        gh.get.side_effect = [{"object": {"sha": BASE}}, {"parents": [{"sha": BASE}, {"sha": HEAD}]}]
        result = controller.test_revision(gh, pull_request(), HEAD)
        self.assertEqual(result, dict(tested_sha=MERGE, tested_repository=controller.REPOSITORY,
                                     base_sha=BASE, source_mode="base-plus-pr"))

    def test_conflicts_stop_before_merge_lookup_or_hardware(self):
        gh = Mock()
        gh.get.return_value = {"object": {"sha": BASE}}
        with self.assertRaisesRegex(ValueError, "merge conflicts"):
            controller.test_revision(gh, pull_request() | {"mergeable": False}, HEAD)
        gh.get.assert_called_once_with(f"/repos/{controller.REPOSITORY}/git/ref/heads/main")

    def test_unknown_merge_is_retried_boundedly(self):
        pr = pull_request() | {"merge_commit_sha": None, "mergeable": None}
        gh = Mock()
        gh.get.side_effect = [{"object": {"sha": BASE}}, pr, pr]
        with patch.object(controller.time, "sleep") as sleep, self.assertRaisesRegex(ValueError, "not available"):
            controller.test_revision(gh, pr, HEAD)
        self.assertEqual(sleep.call_count, 2)
        self.assertEqual(gh.get.call_count, 3)

    def test_merge_becomes_available_after_refresh(self):
        gh = Mock()
        gh.get.side_effect = [{"object": {"sha": BASE}}, pull_request(),
                              {"parents": [{"sha": BASE}, {"sha": HEAD}]}]
        with patch.object(controller.time, "sleep"):
            result = controller.test_revision(gh, pull_request() | {"merge_commit_sha": None}, HEAD)
        self.assertEqual(result["tested_sha"], MERGE)

    def test_wrong_parents_and_moving_head_or_base_are_rejected(self):
        for field in ("base", "head"):
            with self.subTest(field=field), patch.object(controller.time, "sleep"):
                moved = pull_request()
                moved[field]["sha"] = "f" * 40
                gh = Mock()
                gh.get.side_effect = lambda path: (
                    {"object": {"sha": BASE}} if "/git/ref/" in path else
                    {"parents": [{"sha": HEAD}, {"sha": BASE}]} if "/git/commits/" in path else moved)
                with self.assertRaisesRegex(ValueError, "not available"):
                    controller.test_revision(gh, pull_request(), HEAD)

    def test_stale_pr_metadata_cannot_pin_an_old_base(self):
        gh = Mock()
        stale = pull_request()
        stale["base"]["sha"] = "f" * 40
        gh.get.side_effect = [{"object": {"sha": BASE}},
                              {"parents": [{"sha": "f" * 40}, {"sha": HEAD}]}, pull_request(),
                              {"parents": [{"sha": BASE}, {"sha": HEAD}]}]
        with patch.object(controller.time, "sleep"):
            result = controller.test_revision(gh, stale, HEAD)
        self.assertEqual(result["base_sha"], BASE)

    def test_merge_on_an_older_base_is_tested_with_its_real_base(self):
        older = "f" * 40
        gh = Mock()
        gh.get.side_effect = lambda path, **params: (
            {"object": {"sha": BASE}} if "/git/ref/" in path else
            {"parents": [{"sha": older}, {"sha": HEAD}]} if "/git/commits/" in path else
            {"status": "ahead"} if path.endswith(f"/compare/{older}...{BASE}") else pull_request())
        with patch.object(controller.time, "sleep") as sleep:
            result = controller.test_revision(gh, pull_request(), HEAD)
        self.assertEqual(result, dict(tested_sha=MERGE, tested_repository=controller.REPOSITORY,
                                     base_sha=older, source_mode="base-plus-pr"))
        # The current base is still preferred while GitHub may finish rebuilding.
        self.assertEqual(sleep.call_count, 2)

    def test_merge_on_a_base_outside_main_history_is_rejected(self):
        older = "f" * 40
        for status in ("diverged", "behind"):
            with self.subTest(status=status), patch.object(controller.time, "sleep"):
                gh = Mock()
                gh.get.side_effect = lambda path, **params: (
                    {"object": {"sha": BASE}} if "/git/ref/" in path else
                    {"parents": [{"sha": older}, {"sha": HEAD}]} if "/git/commits/" in path else
                    {"status": status} if "/compare/" in path else pull_request())
                with self.assertRaisesRegex(ValueError, "not available"):
                    controller.test_revision(gh, pull_request(), HEAD)

    def test_older_base_merge_is_not_used_after_the_head_moves(self):
        moved = pull_request()
        moved["head"]["sha"] = "f" * 40
        gh = Mock()
        gh.get.side_effect = [{"object": {"sha": BASE}}, {"parents": [{"sha": "9" * 40}, {"sha": HEAD}]}, moved]
        with patch.object(controller.time, "sleep"), self.assertRaisesRegex(ValueError, "not available"):
            controller.test_revision(gh, pull_request(), HEAD)

    def test_historical_head_does_not_require_merge(self):
        gh = Mock()
        result = controller.test_revision(gh, pull_request(), "f" * 40)
        self.assertEqual(result["source_mode"], "historical-head")
        self.assertEqual(result["tested_sha"], "f" * 40)
        gh.get.assert_not_called()

    def test_begin_pins_and_reruns_preserve_legacy_or_merge_inputs(self):
        for mode in ("new", "legacy", "merged"):
            with self.subTest(mode=mode):
                previous = None if mode == "new" else dict(pr=42, sha=HEAD, lava_url=controller.LAVA)
                pins = dict(tested_sha=MERGE, base_sha=BASE, tested_repository=controller.REPOSITORY,
                            source_mode="base-plus-pr", controller_sha=CONTROLLER)
                if mode == "merged":
                    previous.update(pins)
                gh = Mock()
                gh.get.side_effect = [pull_request(), {"status": "identical"},
                                      {"object": {"sha": BASE}}, {"parents": [{"sha": BASE}, {"sha": HEAD}]}]
                # No other run waits on or holds a queue.
                gh.pages.return_value = []
                with patch.object(controller, "github", return_value=gh), \
                        patch.object(controller, "previous_request", return_value=previous), \
                        patch.object(controller, "update_validation_status"):
                    controller.begin_request(self.folder)
                saved = json.loads((self.folder / "context.json").read_text())
                self.assertEqual(saved["sha"], HEAD)
                # An idle lookup gives queue 1. A rerun without a saved queue uses
                # the run-number queue: run 4 maps to queue 4 of six.
                self.assertEqual(saved["validation_slot"], 1 if mode == "new" else 4)
                if mode == "legacy":
                    self.assertNotIn("tested_sha", saved)
                else:
                    self.assertEqual({key: saved[key] for key in pins}, pins)


class FakeRunsGitHub:
    """Serve workflow runs filtered by status in pages of per_page, and jobs per run."""

    def __init__(self, runs, jobs, error=None):
        self.runs, self.jobs, self.error = runs, jobs, error
        self.calls, self.events = [], []

    def get(self, path, **params):
        raise AssertionError("Queue lookup must page through runs")

    def pages(self, path, key=None, **params):
        self.calls.append((path, params))
        if self.error:
            raise self.error
        if path.endswith("/jobs"):
            self.events.append(("jobs", path.split("/")[-2]))
            yield from self.jobs.get(path.split("/")[-2], [])
            return
        self.assert_runs_query(path, key, params)
        matching = [run for run in self.runs if run["status"] == params["status"]]
        for start in range(0, len(matching), params["per_page"]):
            self.events.append(("runs", params["status"], start))
            yield from matching[start:start + params["per_page"]]

    @staticmethod
    def assert_runs_query(path, key, params):
        if not path.endswith("/workflows/lava-pr-validation.yml/runs") or key != "workflow_runs":
            raise AssertionError(f"Unexpected request {path}")
        if params.get("status") not in controller.ACTIVE_RUN_STATUSES:
            raise AssertionError(f"Unexpected run status filter {params}")


class ValidationSlotTests(OfflineTest):
    def test_six_queues(self):
        self.assertEqual(controller.VALIDATION_SLOTS, 6)

    def api(self, runs, jobs):
        for number, run in enumerate(runs, 1):
            run.setdefault("run_number", 1000 + number)
        return FakeRunsGitHub(runs, jobs)

    def queued(self, first_id, counts):
        """Runs with one validate job each: counts maps queue -> (active, pending)."""
        runs, jobs, run_id = [], {}, first_id
        for slot, (active, pending) in counts.items():
            for state in ["in_progress"] * active + ["pending"] * pending:
                runs.append({"id": run_id, "status": "in_progress" if state == "in_progress" else "queued"})
                jobs[str(run_id)] = [{"name": "request", "status": "completed"},
                                     {"name": f"validate (slot {slot})", "status": state}]
                run_id += 1
        return runs, jobs

    def test_lowest_idle_queue_is_selected(self):
        runs = [{"id": 1, "status": "in_progress"}, {"id": 2, "status": "queued"},
                {"id": 3, "status": "completed"}, {"id": 123, "status": "in_progress"}]
        jobs = {"1": [{"name": "validate (slot 1)", "status": "in_progress"}],
                "2": [{"name": "validate (slot 3)", "status": "queued"}],
                "3": [{"name": "validate (slot 2)", "status": "completed"}],
                "123": [{"name": "validate (slot 2)", "status": "queued"}]}
        self.assertEqual(controller.free_validation_slot(self.api(runs, jobs), "123", "381"), 2)

    def test_free_queue_beats_shorter_busy_queues(self):
        runs, jobs = self.queued(1, {1: (1, 5), 3: (1, 0)})
        self.assertEqual(controller.free_validation_slot(self.api(runs, jobs), "123", "381"), 2)

    def test_finished_jobs_do_not_hold_a_queue(self):
        runs = [{"id": 1, "status": "in_progress", "run_number": 380}]
        jobs = {"1": [{"name": "request", "status": "in_progress"},
                      {"name": "validate (slot 1)", "status": "completed"}]}
        self.assertEqual(controller.free_validation_slot(self.api(runs, jobs), "123", "381"), 1)

    def test_legacy_validate_job_holds_its_run_number_queue(self):
        # Run 380 started before queue-named jobs, so it holds queue 2.
        runs = [{"id": 1, "status": "in_progress", "run_number": 380},
                {"id": 2, "status": "in_progress", "run_number": 383}]
        jobs = {"1": [{"name": "validate", "status": "in_progress"}],
                "2": [{"name": "validate (slot 1)", "status": "in_progress"}]}
        self.assertEqual(controller.free_validation_slot(self.api(runs, jobs), "123", "384"), 3)

    def test_all_busy_takes_the_shortest_queue(self):
        # The lab backlog: queue 5 is the shortest, whatever the run number says.
        runs, jobs = self.queued(1, {1: (1, 11), 2: (1, 25), 3: (1, 3), 4: (1, 7), 5: (1, 2), 6: (1, 9)})
        for run_number in ("380", "381", "382", "383", "384", "385"):
            with self.subTest(run_number=run_number):
                self.assertEqual(controller.free_validation_slot(self.api(runs, jobs), "123", run_number), 5)

    def test_requests_queued_on_the_first_three_fill_the_new_queues(self):
        # Runs queued before the change wait on queues 1-3 only.
        runs, jobs = self.queued(1, {1: (1, 3), 2: (1, 4), 3: (1, 3)})
        self.assertEqual(controller.free_validation_slot(self.api(runs, jobs), "123", "381"), 4)
        runs, jobs = self.queued(1, {1: (1, 3), 2: (1, 4), 3: (1, 3), 4: (1, 0), 5: (1, 0)})
        self.assertEqual(controller.free_validation_slot(self.api(runs, jobs), "123", "381"), 6)

    def test_legacy_jobs_count_toward_their_queue_length(self):
        runs, jobs = self.queued(1, {1: (1, 1), 2: (1, 0), 3: (1, 0), 4: (1, 0), 5: (1, 0), 6: (1, 0)})
        # Legacy run 380 waits on queue 2, so queue 3 is now the shortest.
        runs.append({"id": 50, "status": "queued", "run_number": 380})
        jobs["50"] = [{"name": "validate", "status": "pending"}]
        self.assertEqual(controller.free_validation_slot(self.api(runs, jobs), "123", "390"), 3)

    def test_equal_queues_take_the_lowest(self):
        even = {slot: (1, 2) for slot in range(1, 7)}
        for counts, expected in ((even, 1), (even | {1: (1, 4)}, 2), (even | {1: (1, 4), 2: (1, 3)}, 3)):
            with self.subTest(counts=counts):
                runs, jobs = self.queued(1, counts)
                self.assertEqual(controller.free_validation_slot(self.api(runs, jobs), "123", "381"), expected)

    def test_old_pending_run_beyond_the_newest_page_is_counted(self):
        # 120 newer completed runs push the old pending run out of the newest 50.
        runs = [{"id": 1000 + index, "status": "completed"} for index in range(120)]
        busy, jobs = self.queued(1, {1: (1, 0), 3: (1, 0), 4: (1, 0), 5: (1, 0), 6: (1, 0)})
        busy[1]["status"] = "waiting"
        old_runs, old_jobs = [], {}
        for index in range(150):
            # Old runs, oldest last as GitHub lists them, all pending on queue 2.
            old_runs.append({"id": 500 + index, "status": "queued"})
            old_jobs[str(500 + index)] = [{"name": "validate (slot 2)", "status": "pending"}]
        jobs.update(old_jobs)
        for run in runs:
            jobs[str(run["id"])] = [{"name": "validate (slot 2)", "status": "completed"}]
        gh = self.api(runs + busy + old_runs, jobs)
        self.assertEqual(controller.free_validation_slot(gh, "123", "381"), 1)
        statuses = [params["status"] for path, params in gh.calls if path.endswith("/runs")]
        self.assertEqual(sorted(statuses), sorted(controller.ACTIVE_RUN_STATUSES))
        counted = {path.split("/")[-2] for path, _ in gh.calls if path.endswith("/jobs")}
        self.assertIn("649", counted)
        self.assertFalse(counted & {str(run["id"]) for run in runs})
        # Every listing page is read before any jobs, so a run changing status or shifting
        # page offsets meanwhile is still listed.
        kinds = [event[0] for event in gh.events]
        self.assertIn(("runs", "queued", 100), gh.events)
        self.assertEqual(kinds, sorted(kinds, key=lambda kind: kind != "runs"))

    def test_run_listed_under_two_statuses_counts_once(self):
        # Queue lengths 2, 1, 2, 2, 2, 2: counting the queue 2 run twice would make every queue equal.
        runs, jobs = self.queued(1, {1: (1, 1), 2: (1, 0), 3: (1, 1), 4: (1, 1), 5: (1, 1), 6: (1, 1)})
        gh = self.api(runs, jobs)
        real_pages = gh.pages

        def pages(path, key=None, **params):
            if path.endswith("/runs") and params["status"] == "pending":
                # The run changed status between the two queries.
                yield dict(runs[2], status="pending")
                return
            yield from real_pages(path, key, **params)

        gh.pages = pages
        self.assertEqual(controller.free_validation_slot(gh, "123", "381"), 2)

    def test_unreadable_queues_fall_back_to_the_run_number(self):
        errors = (controller.APIError("GET runs: HTTP 502", 502),
                  RuntimeError("GET runs: connection failed or timed out"), KeyError("workflow_runs"))
        # Run numbers cycle through all six queues.
        for run_number, expected in (("381", 3), ("384", 6), ("385", 1), ("388", 4)):
            for error in errors:
                with self.subTest(run_number=run_number, error=error):
                    gh = FakeRunsGitHub([], {}, error=error)
                    with redirect_stdout(io.StringIO()) as output:
                        self.assertEqual(controller.free_validation_slot(gh, "123", run_number), expected)
                    self.assertIn(f"using queue {expected}", output.getvalue())

    def test_error_after_partial_counts_still_falls_back(self):
        runs, jobs = self.queued(1, {1: (1, 0), 2: (1, 0)})
        gh = self.api(runs, jobs)
        real_pages = gh.pages

        def pages(path, key=None, **params):
            if path.endswith("/runs") and params["status"] == "waiting":
                raise controller.APIError("GET runs: HTTP 503", 503)
            yield from real_pages(path, key, **params)

        gh.pages = pages
        with redirect_stdout(io.StringIO()):
            self.assertEqual(controller.free_validation_slot(gh, "123", "380"), 2)

    def test_rerun_keeps_its_saved_queue(self):
        # Run number 4 maps to queue 4. A saved queue outside 1-6 also takes it.
        for saved_slot, expected in ((3, 3), (6, 6), (None, 4), (7, 4), (0, 4)):
            with self.subTest(saved_slot=saved_slot):
                previous = dict(pr=42, sha=HEAD, lava_url=controller.LAVA, tested_sha=MERGE, base_sha=BASE,
                                tested_repository=controller.REPOSITORY, source_mode="base-plus-pr",
                                controller_sha=CONTROLLER)
                if saved_slot:
                    previous["validation_slot"] = saved_slot
                gh = Mock()
                gh.get.side_effect = [pull_request(), {"status": "identical"}]
                with patch.object(controller, "github", return_value=gh), \
                        patch.object(controller, "previous_request", return_value=previous), \
                        patch.object(controller, "update_validation_status"):
                    controller.begin_request(self.folder)
                self.assertEqual(json.loads((self.folder / "context.json").read_text())["validation_slot"], expected)
                self.assertIn(f"validation_slot={expected}", (self.folder / "outputs").read_text())
                gh.pages.assert_not_called()

    def test_queued_message_names_the_queue_count(self):
        gh = Mock()
        gh.get.side_effect = [pull_request(), {"status": "identical"},
                              {"object": {"sha": BASE}}, {"parents": [{"sha": BASE}, {"sha": HEAD}]}]
        gh.pages.return_value = []
        with patch.object(controller, "github", return_value=gh), \
                patch.object(controller, "previous_request", return_value=None), \
                patch.object(controller, "update_validation_status") as status, \
                redirect_stdout(io.StringIO()):
            controller.begin_request(self.folder)
        self.assertIn("validation slot 1/6 ", status.call_args.args[3])

class PreparationTests(OfflineTest):
    def setUp(self):
        super().setUp()
        self.repo = self.folder / "git-fixture"
        self.repo.mkdir()
        self.real_git = preparation.git
        self.git("init", "-b", "base")
        self.git("config", "user.name", "Controller fixture")
        self.git("config", "user.email", "fixture@example.invalid")
        for name in ("Example", "Unrelated"):
            suite = self.repo / "Runner/suites/Kernel" / name
            suite.mkdir(parents=True)
            # This would leave proof if PR code were ever accidentally executed.
            (suite / "run.sh").write_text("#!/bin/sh\ntouch SHOULD_NOT_RUN\n" +
                                          ('"$SCRIPT_DIR/../Unrelated/run.sh"\n' if name == "Example" else ""))
            (suite / f"{name}.yaml").write_text(yaml.safe_dump({
                "metadata": {"name": name, "format": "Lava-Test Test Definition 1.0"},
                "run": {"steps": ["./run.sh"]},
            }))
        (self.repo / "Runner/utils").mkdir()
        (self.repo / "Runner/utils/helper.sh").write_text("# original\n")
        self.commit("common")
        self.git("checkout", "-b", "proposal")
        (self.repo / "Runner/utils/helper.sh").write_text("# PR library change\n")
        (self.repo / DEFINITION).write_text((self.repo / DEFINITION).read_text() + "params:\n  MODE: changed\n")
        self.head = self.commit("PR")
        self.git("checkout", "base")
        (self.repo / "base-only").write_text("new base content\n")
        self.base = self.commit("base")
        self.git("merge", "--no-ff", "proposal", "-m", "merge")
        self.merge = self.git("rev-parse", "HEAD").decode().strip()
        self.pr = pull_request()
        self.pr["head"]["sha"], self.pr["base"]["sha"] = self.head, self.base
        self.pr["merge_commit_sha"] = self.merge
        self.pins = dict(pr=42, sha=self.head, run_id="123", run_attempt="1", lava_url=controller.LAVA,
                         tested_sha=self.merge, base_sha=self.base, tested_repository=controller.REPOSITORY,
                         source_mode="base-plus-pr", controller_sha=CONTROLLER)

        def local_git(directory, *arguments):
            if arguments == ("rev-parse", "HEAD") and str(directory) == "/fixture-plans":
                return PLAN.encode()
            if arguments[0] == "fetch":
                arguments = (*arguments[:2], str(self.repo), *arguments[3:])
            return self.real_git(directory, *arguments)

        redirect = patch.object(preparation, "git", side_effect=local_git)
        redirect.start()
        self.addCleanup(redirect.stop)

    def git(self, *arguments):
        return self.real_git(self.repo, *arguments)

    def commit(self, message):
        self.git("add", ".")
        self.git("commit", "-m", message)
        return self.git("rev-parse", "HEAD").decode().strip()

    def test_snapshot_contains_base_and_pr_but_diff_only_selects_pr(self):
        source, sha, _, changed, _ = preparation.snapshot(self.folder, self.pr, self.head, self.pins)
        self.assertEqual(sha, self.head)
        self.assertTrue((source / "base-only").is_file())
        self.assertEqual((source / "Runner/utils/helper.sh").read_text(), "# PR library change\n")
        self.assertNotIn("base-only", [row["path"] for row in changed])
        owners, _, by_suite = preparation.catalogue(source)
        selected = preparation.affected_suites(changed, owners, {"associations": {}})
        self.assertEqual(set(selected), {SUITE})
        self.assertEqual(set(preparation.named_suites("Example", by_suite)), {SUITE})
        self.assertFalse(list(self.folder.rglob("SHOULD_NOT_RUN")))

    def test_snapshot_rejects_merge_with_wrong_parent(self):
        with self.assertRaisesRegex(ValueError, "exact base and PR head"):
            preparation.snapshot(self.folder, self.pr, self.head, self.pins | {"tested_sha": self.head})

    def test_historical_source_cannot_override_requested_revision(self):
        pins = dict(source_mode="historical-head", tested_sha=self.merge, tested_repository="example/testkit")
        with self.assertRaisesRegex(ValueError, "must match the requested PR revision"):
            preparation.snapshot(self.folder, self.pr, self.head, pins)

    def test_prepare_wires_pinned_archive_and_legacy_git_into_job(self):
        for mode in ("base-plus-pr", "historical-head", "legacy"):
            with self.subTest(mode=mode):
                output = self.folder / mode
                output.mkdir()
                pins = dict(self.pins)
                if mode != "base-plus-pr":
                    pins.pop("base_sha")
                    pins.update(tested_sha=self.head, tested_repository="example/testkit", source_mode=mode)
                if mode == "legacy":
                    for key in ("tested_sha", "tested_repository", "source_mode", "controller_sha"):
                        pins.pop(key)
                controller.save_json(output / "context.json", pins)
                controller.save_json(output / "target-matrix.json", {
                    "selected": ["fixture-board"], "plans_revision": PLAN,
                })
                tested = pins.get("tested_sha", self.head)
                repository = pins.get("tested_repository", "example/testkit")
                url = f"https://github.com/{repository}/archive/{tested}.tar.gz"

                def render(plans, target, context, config, **kwargs):
                    self.assertEqual(context["TEST_DEFINITIONS_REVISION"], tested)
                    self.assertEqual(context["TEST_DEFINITIONS_REPOSITORY"], f"https://github.com/{repository}")
                    context.update(expected_device_type="fixture-board", excluded_definitions=[])
                    definitions = [{"name": name, "path": f"Runner/suites/Kernel/{name}/{name}.yaml",
                                    "from": "url", "repository": url, "strip-components": 1}
                                   for name in ("Example", "Unrelated")]
                    return {"pre-merge-basic": {"device_type": "fixture-board", "actions": [
                        {"test": {"definitions": definitions}}], "timeouts": {"job": {"minutes": 10}}}}, []

                gh = Mock()
                # The base may advance while this request waits for a slot.
                gh.get.return_value = (self.pr | {"base": {"sha": self.merge, "ref": "main"}}
                                       if mode == "base-plus-pr" else self.pr)
                build = dict(id=456, prefix="https://example.invalid/images/", url="https://example.invalid/run",
                             images={"fixture-board": "https://example.invalid/image.tar.gz"})
                # A failed validate job can rerun without rerunning request.
                # Its old context must retain the pinned merge and base.
                with patch.dict(os.environ, {"PR_REVISION": self.head, "LAVA_PLANS_PATH": "/fixture-plans",
                                             "GITHUB_RUN_ATTEMPT": "2"}), \
                        patch.object(preparation, "github", return_value=gh), \
                        patch.object(preparation, "previous_request", return_value=None), \
                        patch.object(preparation, "artifact_token_name", return_value="fixture-token-name"), \
                        patch.object(preparation, "validate_target_templates"), \
                        patch.object(preparation, "select_build", return_value=build), \
                        patch.object(preparation, "check_download"), \
                        patch.object(preparation, "render_baseline", side_effect=render):
                    preparation.prepare(output)
                manifest = json.loads((output / "manifest.json").read_text())
                self.assertEqual(manifest["sha"], self.head)
                self.assertEqual(manifest["run_attempt"], "2")
                self.assertEqual(len(manifest["jobs"]), 1)
                job = yaml.safe_load((output / manifest["jobs"][0]["file"]).read_text())
                definitions = preparation.entries(job)
                self.assertEqual([item["path"] for item in definitions], [DEFINITION])
                # The summary counts the other suite the runner calls as used by the run.
                self.assertEqual([item.get("uses") for item in manifest["jobs"][0]["definitions"]],
                                 [["Runner/suites/Kernel/Unrelated"]])
                self.assertEqual(job["metadata"]["testkit-sha"], self.head)
                if mode == "base-plus-pr":
                    self.assertEqual(job["metadata"]["testkit-tested-sha"], self.merge)
                    self.assertEqual(definitions[0]["from"], "url")
                    self.assertEqual(definitions[0]["repository"], url)
                    self.assertEqual(definitions[0]["strip-components"], 1)
                    self.assertNotIn("revision", definitions[0])
                else:
                    self.assertEqual(definitions[0]["from"], "git")
                    self.assertEqual(definitions[0]["revision"], self.head)
                self.assertFalse(list(output.rglob("SHOULD_NOT_RUN")))

    def test_prepare_keeps_the_dtb_overlay_phases_inline(self):
        output = self.folder / "dtb-overlays"
        output.mkdir()
        controller.save_json(output / "context.json", self.pins)
        controller.save_json(output / "target-matrix.json", {"selected": ["iq-9075-evk"], "plans_revision": PLAN})
        url = f"https://github.com/{controller.REPOSITORY}/archive/{self.merge}.tar.gz"

        def render(plans, target, context, config, **kwargs):
            context.update(expected_device_type="lemans-evk", excluded_definitions=[])
            job = template_jobs()["pre-merge-basic"] | {"device_type": "lemans-evk"}
            job["actions"][3]["test"]["definitions"] = [
                {"name": "Unrelated", "path": "Runner/suites/Kernel/Unrelated/Unrelated.yaml", "from": "url",
                 "repository": url, "strip-components": 1}]
            return {"pre-merge-basic": job}, []

        gh = Mock()
        gh.get.return_value = self.pr | {"base": {"sha": self.merge, "ref": "main"}}
        build = dict(id=456, prefix="https://example.invalid/images/", url="https://example.invalid/run",
                     images={"iq-9075-evk": "https://example.invalid/image.tar.gz"})
        selections = {SUITE: {"path": DEFINITION, "group": "pre-merge-basic", "fresh_boot": True,
                              "dtb_overlays": "staging"}}
        with patch.dict(os.environ, {"PR_REVISION": self.head, "LAVA_PLANS_PATH": "/fixture-plans",
                                     "INCLUDE_META_QCOM": "false", "TEST_SELECTIONS": json.dumps(selections)}), \
                patch.object(preparation, "github", return_value=gh), \
                patch.object(preparation, "previous_request", return_value=None), \
                patch.object(preparation, "artifact_token_name", return_value="fixture-token-name"), \
                patch.object(preparation, "validate_target_templates"), \
                patch.object(preparation, "select_build", return_value=build), \
                patch.object(preparation, "check_download"), \
                patch.object(preparation, "resolve_flash_variants", return_value={}), \
                patch.object(preparation, "render_baseline", side_effect=render):
            preparation.prepare(output)
        manifest = json.loads((output / "manifest.json").read_text())
        (entry,) = manifest["jobs"]
        job = yaml.safe_load((output / entry["file"]).read_text())
        items = preparation.entries(job, inline=True)
        self.assertEqual([item["from"] for item in items], ["inline", "inline", "url", "inline", "inline"])
        # Only the suite definition takes the PR archive, the phases stay inline.
        self.assertEqual([item.get("repository") == url for item in items], [False, False, True, False, False])
        self.assertEqual([item["name"] for item in entry["definitions"]], [item["name"] for item in items])
        self.assertEqual([item["coverage"] for item in entry["definitions"]],
                         ["Setup", "Setup", "PR addition", "Setup", "Setup"])
        self.assertEqual([item.get("inline", False) for item in entry["definitions"]],
                         [True, True, False, True, True])
        self.assertEqual(manifest["selections"][0]["disposition"], "added with fresh boot and dtb_overlays staging")

    def test_prepare_flashes_the_camera_variant_only_for_camera_jobs(self):
        root = FlashVariantTests.ROOT
        files = {"conf/machine/rb3gen2-core-kit.conf": FlashVariantTests.MACHINE,
                 "classes-recipe/image_types_qcom.bbclass": FlashVariantTests.IMAGE_CLASS}
        for saved in (None, {}, {"rb3gen2-core-kit": {}}):
            with self.subTest(saved=saved):
                output = self.folder / f"variant-{saved}"
                output.mkdir()
                controller.save_json(output / "context.json", self.pins)
                controller.save_json(output / "target-matrix.json", {
                    "selected": ["rb3gen2-core-kit"], "plans_revision": PLAN,
                })
                url = f"https://github.com/{controller.REPOSITORY}/archive/{self.merge}.tar.gz"

                def render(plans, target, context, config, **kwargs):
                    context.update(expected_device_type="qcs6490-rb3gen2", excluded_definitions=[])
                    jobs = {}
                    for group in ("pre-merge-basic", "pre-merge-camera"):
                        job = qdl_job(root) | {"device_type": "qcs6490-rb3gen2",
                                               "timeouts": {"job": {"minutes": 10}}}
                        job["actions"][-1]["test"]["definitions"] = [
                            {"name": "Example", "path": DEFINITION, "from": "url", "repository": url,
                             "strip-components": 1}]
                        jobs[group] = job
                    return jobs, []

                gh = Mock()
                gh.get.return_value = self.pr | {"base": {"sha": self.merge, "ref": "main"}}
                build = dict(id=456, sha="f" * 40, prefix="https://example.invalid/images/",
                             url="https://example.invalid/run",
                             images={"rb3gen2-core-kit": "https://example.invalid/image.tar.gz"})
                previous = None
                if saved is not None:
                    # Saved requests keep their resolution, older ones flash the root.
                    previous = dict(pr=42, sha=self.head, lava_url=controller.LAVA, selection_policy="direct-suites",
                                    distro="qcom-distro", image_type="multimedia", plans_revision=PLAN,
                                    repository="example/testkit", merge_base=self.base, changes=[],
                                    test_names="", media_assets={}, media_urls={}, audio_url="",
                                    build=build | ({"flash_variants": saved} if saved else {}),
                                    **{key: self.pins[key] for key in ("tested_sha", "tested_repository",
                                                                        "base_sha", "source_mode",
                                                                        "controller_sha")})
                stdout = io.StringIO()
                with patch.dict(os.environ, {"PR_REVISION": self.head, "LAVA_PLANS_PATH": "/fixture-plans",
                                             "GITHUB_RUN_ATTEMPT": "2"}), \
                        patch.object(preparation, "github", return_value=gh), \
                        patch.object(preparation, "previous_request", return_value=previous), \
                        patch.object(preparation, "artifact_token_name", return_value="fixture-token-name"), \
                        patch.object(preparation, "validate_target_templates"), \
                        patch.object(preparation, "select_build", return_value=build), \
                        patch.object(preparation, "check_download"), \
                        patch.object(preparation, "producer_file",
                                     side_effect=lambda gh, repository, revision, path: files[path]) as read, \
                        patch.object(preparation, "render_baseline", side_effect=render), \
                        redirect_stdout(stdout):
                    preparation.prepare(output)
                manifest = json.loads((output / "manifest.json").read_text())
                paths = {row["group"]: yaml.safe_load((output / row["file"]).read_text())["actions"][1]["boot"]["path"]
                         for row in manifest["jobs"]}
                camera = f"{root}/variants/vision-kit" if saved is None else root
                self.assertEqual(paths, {"pre-merge-basic": root, "pre-merge-camera": camera})
                if saved is None:
                    self.assertEqual(manifest["build"]["flash_variants"], {"rb3gen2-core-kit": {
                        "pre-merge-camera": {"name": "vision-kit", "programmer": ""}}})
                    self.assertIn("Flash variant: rb3gen2-core-kit pre-merge-camera uses variants/vision-kit",
                                  stdout.getvalue())
                else:
                    read.assert_not_called()


    def prepare_two_boards(self, unavailable):
        """Prepare fixture-board and new-board, with the named boards lacking templates."""
        output = self.folder / ("boards-" + "-".join(unavailable or ["none"]))
        output.mkdir()
        controller.save_json(output / "context.json", self.pins)
        controller.save_json(output / "target-matrix.json", {
            "selected": ["fixture-board", "new-board"], "plans_revision": PLAN,
        })
        url = f"https://github.com/{controller.REPOSITORY}/archive/{self.merge}.tar.gz"

        def templates(plans, targets):
            missing = [target for target in targets if target in unavailable]
            if missing:
                raise preparation.TargetUnavailable(
                    ", ".join(f"{target}: device template is absent from the pinned lava-test-plans"
                              for target in missing))

        def render(plans, target, context, config, **kwargs):
            context.update(expected_device_type=target, excluded_definitions=[])
            return {"pre-merge-basic": {"device_type": target, "actions": [{"test": {"definitions": [
                {"name": "Example", "path": DEFINITION, "from": "url", "repository": url,
                 "strip-components": 1}]}}], "timeouts": {"job": {"minutes": 10}}}}, []

        gh = Mock()
        gh.get.return_value = self.pr | {"base": {"sha": self.merge, "ref": "main"}}
        build = dict(id=456, prefix="https://example.invalid/images/", url="https://example.invalid/run",
                     images={board: f"https://example.invalid/{board}.tar.gz"
                             for board in ("fixture-board", "new-board")})
        stdout = io.StringIO()
        with patch.dict(os.environ, {"PR_REVISION": self.head, "LAVA_PLANS_PATH": "/fixture-plans"}), \
                patch.object(preparation, "github", return_value=gh), \
                patch.object(preparation, "previous_request", return_value=None), \
                patch.object(preparation, "artifact_token_name", return_value="fixture-token-name"), \
                patch.object(preparation, "validate_target_templates", side_effect=templates), \
                patch.object(preparation, "select_build", return_value=build), \
                patch.object(preparation, "check_download"), \
                patch.object(preparation, "resolve_flash_variants", return_value={}), \
                patch.object(preparation, "render_baseline", side_effect=render), \
                redirect_stdout(stdout):
            preparation.prepare(output)
        return json.loads((output / "manifest.json").read_text()), stdout.getvalue()

    def test_requests_pin_the_standalone_tool_and_reruns_keep_their_source(self):
        config = json.loads((ROOT / ".github/ci/lava-pr-validation.json").read_text(encoding="utf-8"))
        legacy_urls = {key: value for key, value in config["media_urls"].items() if key not in STANDALONE_TOOLS}
        url = f"https://github.com/{controller.REPOSITORY}/archive/{self.merge}.tar.gz"
        payload = elf_header() + b"code"
        build = dict(id=456, prefix="https://example.invalid/images/", url="https://example.invalid/run",
                     images={"fixture-board": "https://example.invalid/image.tar.gz"})

        def render(plans, target, context, config, **kwargs):
            context.update(expected_device_type=target, excluded_definitions=[])
            return {"pre-merge-basic": {"device_type": target, "actions": [{"test": {"definitions": [
                {"name": "Example", "path": DEFINITION, "from": "url", "repository": url,
                 "strip-components": 1}]}}], "timeouts": {"job": {"minutes": 10}}}}, []

        def download(artifact, access=None, download_path=None):
            if download_path is not None:
                Path(download_path).write_bytes(payload)
                return dict(sha256sum=hashlib.sha256(payload).hexdigest(), bytes=len(payload))

        def stage(job, documents, resolve, token_name, standalone_tools=()):
            # Stand in for a selected stress suite, resolving its tool source.
            staged.append(standalone_tools)
            for tool in standalone_tools:
                resolve(tool)

        for name, previous_urls, expected in (("new", None, STANDALONE_TOOLS),
                                              ("rerun", config["media_urls"], STANDALONE_TOOLS),
                                              ("older-rerun", legacy_urls, ())):
            with self.subTest(name=name):
                output = self.folder / f"standalone-{name}"
                output.mkdir()
                controller.save_json(output / "context.json", self.pins)
                controller.save_json(output / "target-matrix.json", {
                    "selected": ["fixture-board"], "plans_revision": PLAN,
                })
                previous = None
                if previous_urls is not None:
                    previous = dict(pr=42, sha=self.head, lava_url=controller.LAVA, selection_policy="direct-suites",
                                    distro="qcom-distro", image_type="multimedia", plans_revision=PLAN,
                                    repository="example/testkit", merge_base=self.base, changes=[],
                                    test_names="", media_urls=previous_urls, audio_url="", build=build,
                                    media_assets={} if name == "older-rerun" else {tool: dict(
                                        url=config["media_urls"][tool], sha256sum=hashlib.sha256(payload).hexdigest(),
                                        bytes=len(payload)) for tool in STANDALONE_TOOLS},
                                    **{key: self.pins[key] for key in ("tested_sha", "tested_repository",
                                                                        "base_sha", "source_mode",
                                                                        "controller_sha")})
                staged = []
                gh = Mock()
                gh.get.return_value = self.pr | {"base": {"sha": self.merge, "ref": "main"}}
                with patch.dict(os.environ, {"PR_REVISION": self.head, "LAVA_PLANS_PATH": "/fixture-plans"}), \
                        patch.object(preparation, "github", return_value=gh), \
                        patch.object(preparation, "previous_request", return_value=previous), \
                        patch.object(preparation, "artifact_token_name", return_value="fixture-token-name"), \
                        patch.object(preparation, "validate_target_templates"), \
                        patch.object(preparation, "select_build", return_value=build), \
                        patch.object(preparation, "check_download", side_effect=download), \
                        patch.object(preparation, "resolve_flash_variants", return_value={}), \
                        patch.object(preparation, "render_baseline", side_effect=render), \
                        patch.object(preparation, "stage_media", side_effect=stage), \
                        redirect_stdout(io.StringIO()):
                    preparation.prepare(output)
                manifest = json.loads((output / "manifest.json").read_text())
                self.assertEqual(staged, [expected])
                self.assertEqual(manifest["media_urls"], previous_urls or config["media_urls"])
                for tool in STANDALONE_TOOLS:
                    if expected:
                        self.assertEqual(manifest["media_assets"][tool], dict(
                            sha256sum=hashlib.sha256(payload).hexdigest(), bytes=len(payload),
                            url=config["media_urls"][tool], tools={tool: STANDALONE_DIR}))
                    else:
                        self.assertNotIn(tool, manifest["media_assets"])

    def test_guest_kernel_is_pinned_from_the_flashed_run_or_marks_the_board_unavailable(self):
        url = f"https://github.com/{controller.REPOSITORY}/archive/{self.merge}.tar.gz"
        build = dict(id=456, prefix="https://example.invalid/images/", url="https://example.invalid/run",
                     images={"fixture-board": "https://example.invalid/image.tar.gz"})
        image = arm64_image()

        def render(plans, target, context, config, **kwargs):
            context.update(expected_device_type=target, excluded_definitions=[])
            return {"pre-merge-basic": {"device_type": target, "actions": [{"test": {"definitions": [
                {"name": "Example", "path": DEFINITION, "from": "url", "repository": url,
                 "strip-components": 1}]}}], "timeouts": {"job": {"minutes": 10}}}}, []

        def stage(job, documents, resolve, token_name):
            # Stand in for a selected kvmtool suite, resolving this board's kernel.
            resolve()

        for name, error in (("published", None),
                            ("missing", preparation.ArtifactUnavailable("Required artifact unavailable: /Image, HTTP 404"))):
            with self.subTest(name=name):
                output = self.folder / f"guest-kernel-{name}"
                output.mkdir()
                controller.save_json(output / "context.json", self.pins)
                controller.save_json(output / "target-matrix.json", {"selected": ["fixture-board"],
                                                                     "plans_revision": PLAN})
                requested = []

                def download(artifact, access=None, download_path=None):
                    requested.append(artifact)
                    if download_path is None:
                        return None
                    if error:
                        raise error
                    Path(download_path).write_bytes(image)
                    return dict(sha256sum=hashlib.sha256(image).hexdigest(), bytes=len(image))

                gh = Mock()
                gh.get.return_value = self.pr | {"base": {"sha": self.merge, "ref": "main"}}
                stdout = io.StringIO()
                with patch.dict(os.environ, {"PR_REVISION": self.head, "LAVA_PLANS_PATH": "/fixture-plans"}), \
                        patch.object(preparation, "github", return_value=gh), \
                        patch.object(preparation, "previous_request", return_value=None), \
                        patch.object(preparation, "artifact_token_name", return_value="fixture-token-name"), \
                        patch.object(preparation, "validate_target_templates"), \
                        patch.object(preparation, "select_build", return_value=build), \
                        patch.object(preparation, "check_download", side_effect=download), \
                        patch.object(preparation, "resolve_flash_variants", return_value={}), \
                        patch.object(preparation, "render_baseline", side_effect=render), \
                        patch.object(preparation, "stage_media"), \
                        patch.object(preparation, "stage_guest_kernels", side_effect=stage), \
                        redirect_stdout(stdout):
                    if error:
                        # The only board lost its job: the board is unavailable, not a broken request.
                        with self.assertRaisesRegex(ValueError, r"No LAVA jobs prepared, .*fixture-board "
                                                    r"\(base/pre-merge-basic\): Required artifact unavailable: "
                                                    r"/Image, HTTP 404, not published by producer run 456"):
                            preparation.prepare(output)
                    else:
                        preparation.prepare(output)
                if error:
                    self.assertIn("SKIP fixture-board (base/pre-merge-basic): Required artifact unavailable",
                                  stdout.getvalue())
                    self.assertTrue(any(url.endswith("/fixture-board/Image") for url in requested))
                else:
                    manifest = json.loads((output / "manifest.json").read_text())
                    kernel = f"https://example.invalid/images/{manifest['distro']}/fixture-board/Image"
                    self.assertIn(kernel, requested)
                    self.assertEqual(manifest["media_assets"]["guest_kernel:fixture-board"], dict(
                        url=kernel, sha256sum=hashlib.sha256(image).hexdigest(), bytes=len(image)))
                    self.assertEqual(manifest["unavailable_targets"], [])

    def test_board_without_a_template_is_skipped_and_the_others_run(self):
        manifest, stdout = self.prepare_two_boards(["new-board"])
        self.assertEqual([row["target"] for row in manifest["jobs"]], ["fixture-board"])
        self.assertEqual(len(manifest["unavailable_targets"]), 1)
        self.assertIn("new-board", manifest["unavailable_targets"][0])
        self.assertIn("device template is absent", manifest["unavailable_targets"][0])
        self.assertIn("SKIP new-board", stdout)

    def test_no_board_with_a_template_still_fails(self):
        with self.assertRaisesRegex(ValueError, "No LAVA jobs prepared.*fixture-board.*new-board"):
            self.prepare_two_boards(["fixture-board", "new-board"])

    def test_missing_template_and_device_type_mismatch_mark_the_board_unavailable(self):
        plans = self.folder / "plans"
        (plans / "lava_test_plans/projects/meta-qcom/devices").mkdir(parents=True)
        (plans / "lava_test_plans/projects/meta-qcom/devices/present").write_text("")
        preparation.validate_target_templates(plans, ["present"])
        with self.assertRaisesRegex(preparation.TargetUnavailable, "absent-board: device template is absent"):
            preparation.validate_target_templates(plans, ["present", "absent-board"])
        with self.assertRaisesRegex(ValueError, "literal machine names") as raised:
            preparation.validate_target_templates(plans, ["Not A Name"])
        self.assertNotIsInstance(raised.exception, preparation.TargetUnavailable)


    def prepare_ostree(self, distro, bundle=None, missing=False):
        """Prepare the OSTree fixture suite on fixture-board from the producer run PRODUCER."""
        output = self.folder / f"ostree-{distro}-{missing}"
        output.mkdir()
        controller.save_json(output / "context.json", self.pins)
        controller.save_json(output / "target-matrix.json", {"selected": ["fixture-board"], "plans_revision": PLAN})
        url = f"https://github.com/{controller.REPOSITORY}/archive/{self.merge}.tar.gz"
        real_catalogue = preparation.catalogue

        def catalogue(source):
            owners, documents, by_suite = real_catalogue(source)
            documents[OSTREE_YAML] = ostree_documents()[OSTREE_YAML]
            by_suite[OSTREE_SUITE] = [OSTREE_YAML]
            return sorted([*owners, OSTREE_SUITE], key=len, reverse=True), documents, by_suite

        def render(plans, target, context, config, **kwargs):
            context.update(expected_device_type=target, excluded_definitions=[])
            job = template_jobs()["pre-merge-basic"] | {"device_type": target}
            job["actions"][0]["deploy"]["rootfs_image"] = "image/rootfs.img"
            job["actions"][3]["test"]["definitions"][0]["repository"] = url
            return {"pre-merge-basic": job}, []

        requested = []

        def download(artifact, access=None, download_path=None):
            requested.append(artifact)
            # The controller probe fills its own access lazily, the dispatcher's is the LAVA token.
            self.assertIn(access.get("qli_token"), {None, "fixture-secret"})
            if artifact.endswith(".ostreecommit.tar.zst"):
                if missing:
                    raise preparation.ArtifactUnavailable(
                        f"Required artifact unavailable: {preparation.urlsplit(artifact).path}, HTTP 404")
                if download_path is not None:
                    Path(download_path).write_bytes(bundle)
                    return dict(sha256sum=hashlib.sha256(bundle).hexdigest(), bytes=len(bundle))
            return None

        gh = Mock()
        gh.get.return_value = self.pr | {"base": {"sha": self.merge, "ref": "main"}}
        run_url = "https://github.com/example/meta-qcom/actions/runs/50703221506"
        image = PRODUCER + f"{distro}/fixture-board/qcom-multimedia-image-fixture-board.rootfs.qcomflash.tar.gz"
        build = dict(id=50703221506, attempt=1, prefix=PRODUCER, url=run_url,
                     images={"fixture-board": image}, image_jobs={"fixture-board": 77})
        lava = Mock()
        lava.get.return_value = {"token": "fixture-secret"}
        stdout = io.StringIO()
        image_distro = "meta-qcom-main" if distro == "qcom-distro" else distro
        with patch.dict(os.environ, {"PR_REVISION": self.head, "LAVA_PLANS_PATH": "/fixture-plans",
                                     "IMAGE_DISTRO": image_distro, "TEST_NAMES": "OSTree_Commit_Example",
                                     "QLI_S3_TOKEN": "fixture-secret"}), \
                patch.object(preparation, "github", return_value=gh), \
                patch.object(preparation, "lava", return_value=lava), \
                patch.object(preparation, "previous_request", return_value=None), \
                patch.object(preparation, "artifact_token_name", return_value="fixture-token-name"), \
                patch.object(preparation, "validate_target_templates"), \
                patch.object(preparation, "select_build", return_value=build), \
                patch.object(preparation, "check_download", side_effect=download), \
                patch.object(preparation, "resolve_flash_variants", return_value={}), \
                patch.object(preparation, "catalogue", side_effect=catalogue), \
                patch.object(preparation, "render_baseline", side_effect=render), \
                redirect_stdout(stdout):
            try:
                preparation.prepare(output)
                error = None
            except ValueError as failure:
                error = str(failure)
        manifest = json.loads((output / "manifest.json").read_text())
        jobs = {row["file"]: (output / row["file"]).read_text() for row in manifest["jobs"]}
        return manifest, jobs, error, requested, stdout.getvalue()

    def test_prepare_stages_the_same_runs_commit_bundle_on_catchall(self):
        bundle = ostree_bundle(self.folder / "bundle")
        manifest, jobs, error, requested, output = self.prepare_ostree("qcom-distro-catchall", bundle)
        self.assertIsNone(error)
        commit_url = PRODUCER + ("qcom-distro-catchall/fixture-board/"
                                 "qcom-multimedia-proprietary-image-fixture-board.rootfs.ostreecommit.tar.zst")
        # The bundle comes from the flashed image's run, distro and machine.
        self.assertIn(commit_url, requested)
        (text,) = jobs.values()
        job = yaml.safe_load(text)
        overlay = job["actions"][0]["deploy"]["qcomflash"]["overlays"]["testkit-ostree-commit-proprietary"]
        self.assertEqual(overlay, dict(
            url=commit_url, sha256sum=hashlib.sha256(bundle).hexdigest(), format="file",
            path="/home/testkit-media/ostree/qcom-multimedia-proprietary-image-fixture-board.rootfs.ostreecommit.tar.zst",
            headers={"QLIAuthorization": "fixture-token-name"}))
        (definition,) = [item for item in preparation.entries(job) if item["path"] == OSTREE_YAML]
        self.assertEqual(definition["params"]["OSTREE_COMMIT_PROPRIETARY"], overlay["path"])
        # The OSTree hand-off binds the staged directory from the physical sysroot.
        login = job["actions"][2]["boot"]["auto_login"]["login_commands"]
        self.assertTrue(any("source=/sysroot/home/testkit-media" in command for command in login))
        pin = manifest["media_assets"]["ostree_commit:fixture-board:proprietary"]
        self.assertEqual((pin["ref"], pin["checksum"], pin["url"]), ("fixture-board", COMMIT, commit_url))
        # The rendered job and the manifest name the token, never its value.
        self.assertNotIn("fixture-secret", text)
        self.assertNotIn("fixture-secret", json.dumps(manifest))
        self.assertIn(f"ref fixture-board, commit {COMMIT}", output)

    def test_prepare_refuses_ostree_suites_on_qcom_distro(self):
        manifest, jobs, error, requested, output = self.prepare_ostree("qcom-distro")
        self.assertEqual(jobs, {})
        self.assertIn("No runnable PR tests: OSTree suites need an OSTree (qcom-distro-catchall) image", error)
        self.assertIn(f"fixture-board: {OSTREE_YAML}: OSTree suites need an OSTree (qcom-distro-catchall) image",
                      manifest["exclusions"])
        self.assertEqual(len(manifest["exclusions"]), len(set(manifest["exclusions"])))
        (row,) = manifest["selections"]
        self.assertEqual(row["disposition"], "excluded: OSTree suites need an OSTree (qcom-distro-catchall) image")
        self.assertFalse([url for url in requested if url.endswith(".ostreecommit.tar.zst")])
        self.assertIn(f"Excluded {OSTREE_YAML}: OSTree suites need", output)

    def test_prepare_excludes_a_board_whose_producer_job_published_no_bundle(self):
        manifest, jobs, error, requested, output = self.prepare_ostree("qcom-distro-catchall", missing=True)
        self.assertEqual(jobs, {})
        (reason,) = manifest["unavailable_targets"]
        self.assertIn("fixture-board (base/pre-merge-basic): Required artifact unavailable", reason)
        self.assertIn("HTTP 404", reason)
        self.assertIn("producer run 50703221506-1, job "
                      "https://github.com/example/meta-qcom/actions/runs/50703221506/job/77", reason)
        self.assertIn("No LAVA jobs prepared", error)
        self.assertIn(f"SKIP {reason}", output)

    def prepare_upgrade(self, nightly, to_build, capsule=None, distro="qcom-distro-catchall", image_type="overlay",
                        previous=None, flashed_fallback=None):
        """Prepare the upgrade fixture suite on fixture-board, flashed from FROM_RUN."""
        output = self.folder / f"upgrade-{len(list(self.folder.iterdir()))}"
        output.mkdir()
        controller.save_json(output / "context.json", self.pins)
        controller.save_json(output / "target-matrix.json", {"selected": ["fixture-board"], "plans_revision": PLAN})
        url = f"https://github.com/{controller.REPOSITORY}/archive/{self.merge}.tar.gz"
        real_catalogue = preparation.catalogue
        bundle = ostree_bundle(self.folder / f"to-bundle-{output.name}")

        def catalogue(source):
            owners, documents, by_suite = real_catalogue(source)
            documents[UPGRADE_YAML] = upgrade_documents()[UPGRADE_YAML]
            by_suite[UPGRADE_SUITE] = [UPGRADE_YAML]
            return sorted([*owners, UPGRADE_SUITE], key=len, reverse=True), documents, by_suite

        def render(plans, target, context, config, **kwargs):
            context.update(expected_device_type=target, excluded_definitions=[])
            job = template_jobs()["pre-merge-basic"] | {"device_type": target}
            job["actions"][0]["deploy"]["rootfs_image"] = "image/rootfs.img"
            job["actions"][3]["test"]["definitions"][0]["repository"] = url
            return {"pre-merge-basic": job}, []

        requested = []

        def download(artifact, access=None, download_path=None):
            requested.append(artifact)
            payload = bundle if artifact.endswith(".ostreecommit.tar.zst") else capsule
            if artifact.endswith(".cap") and capsule is None:
                raise preparation.ArtifactUnavailable(
                    f"Required artifact unavailable: {preparation.urlsplit(artifact).path}, HTTP 404")
            if download_path is not None and payload is not None:
                Path(download_path).write_bytes(payload)
                return dict(sha256sum=hashlib.sha256(payload).hexdigest(), bytes=len(payload))
            return None

        flashed = dict(id=FROM_RUN, attempt=1, prefix=f"{PRODUCER_ROOT}{FROM_RUN}-1/", url="https://example/from",
                       created_at="2026-12-20T00:00:00Z", images={"fixture-board": "https://qli-prod-artifacts."
                       f"qualcomm.com/x/{FROM_RUN}-1/{distro}/fixture-board/i.rootfs.qcomflash.tar.gz"},
                       image_jobs={"fixture-board": 77})
        if flashed_fallback:
            flashed["fallbacks"] = {"fixture-board": flashed_fallback}
        builds = []

        def select(gh, config, targets, image_distro, override, image_name, before=None, label="images"):
            builds.append((override, before, label))
            return deepcopy(flashed if label == "images" else to_build)

        gh = Mock()
        gh.get.return_value = self.pr | {"base": {"sha": self.merge, "ref": "main"}}
        lava = Mock()
        lava.get.return_value = {"token": "fixture-secret"}
        stdout = io.StringIO()
        with patch.dict(os.environ, {"PR_REVISION": self.head, "LAVA_PLANS_PATH": "/fixture-plans",
                                     "IMAGE_DISTRO": "meta-qcom-main" if distro == "qcom-distro" else distro,
                                     "TEST_NAMES": "Upgrade_Example", "NIGHTLY_RUN_ID": nightly,
                                     "IMAGE_TYPE": image_type,
                                     "QLI_S3_TOKEN": "fixture-secret"}), \
                patch.object(preparation, "github", return_value=gh), \
                patch.object(preparation, "lava", return_value=lava), \
                patch.object(preparation, "previous_request", return_value=previous), \
                patch.object(preparation, "artifact_token_name", return_value="fixture-token-name"), \
                patch.object(preparation, "validate_target_templates"), \
                patch.object(preparation, "select_build", side_effect=select), \
                patch.object(preparation, "producer_run",
                             return_value=dict(id=TO_RUN, created_at="2026-12-28T00:00:00Z")), \
                patch.object(preparation, "check_download", side_effect=download), \
                patch.object(preparation, "resolve_flash_variants", return_value={}), \
                patch.object(preparation, "catalogue", side_effect=catalogue), \
                patch.object(preparation, "render_baseline", side_effect=render), \
                redirect_stdout(stdout):
            try:
                preparation.prepare(output)
                error = None
            except ValueError as failure:
                error = str(failure)
        manifest = json.loads((output / "manifest.json").read_text())
        jobs = {row["file"]: yaml.safe_load((output / row["file"]).read_text()) for row in manifest["jobs"]}
        return manifest, jobs, error, requested, stdout.getvalue(), builds

    def test_prepare_stages_the_to_runs_bundle_and_capsule(self):
        capsule = fmp_capsule()
        manifest, jobs, error, requested, output, builds = self.prepare_upgrade(
            f"{FROM_RUN}..{TO_RUN}", upgrade_build(explicit_created="2026-12-28T00:00:00Z"), capsule=capsule)
        self.assertIsNone(error)
        self.assertEqual(builds, [(str(FROM_RUN), None, "images"), (str(TO_RUN), None, "upgrade images")])
        (job,) = jobs.values()
        overlays = job["actions"][0]["deploy"]["qcomflash"]["overlays"]
        to_prefix = f"{PRODUCER_ROOT}{TO_RUN}-1/qcom-distro-catchall/fixture-board/"
        bundle_url = to_prefix + "qcom-multimedia-proprietary-image-fixture-board.rootfs.ostreecommit.tar.zst"
        self.assertEqual(overlays["testkit-upgrade-ostree-proprietary"]["url"], bundle_url)
        self.assertEqual(overlays["testkit-upgrade-capsule"], dict(
            url=to_prefix + "firmware-qcom-capsule.cap", sha256sum=hashlib.sha256(capsule).hexdigest(),
            format="file", path="/home/testkit-media/upgrade/firmware-qcom-capsule.cap",
            headers={"QLIAuthorization": "fixture-token-name"}))
        (definition,) = [item for item in preparation.entries(job) if item["path"] == UPGRADE_YAML]
        self.assertEqual(definition["params"], {
            "UPGRADE_OSTREE_PROPRIETARY": "/home/testkit-media/upgrade/"
                                          "qcom-multimedia-proprietary-image-fixture-board.rootfs.ostreecommit.tar.zst",
            "UPGRADE_CAPSULE": "/home/testkit-media/upgrade/firmware-qcom-capsule.cap",
            "UPGRADE_FROM": f"{FROM_RUN}-1", "UPGRADE_TO": f"{TO_RUN}-1"})
        self.assertEqual(manifest["upgrade_build"]["id"], TO_RUN)
        self.assertTrue(manifest["upgrade_build"]["explicit"])
        self.assertIn(f"ostree_commit:fixture-board:proprietary:upgrade", manifest["media_assets"])
        self.assertIn("upgrade_capsule:fixture-board", manifest["media_assets"])
        login = job["actions"][2]["boot"]["auto_login"]["login_commands"]
        self.assertTrue(any("source=/sysroot/home/testkit-media" in command for command in login))
        self.assertNotIn("fixture-secret", yaml.safe_dump(job) + json.dumps(manifest))

    def test_prepare_stages_the_bundle_of_the_flashed_image(self):
        manifest, jobs, error, requested, output, _ = self.prepare_upgrade(str(FROM_RUN), upgrade_build(),
                                                                           image_type="base")
        self.assertIsNone(error)
        (job,) = jobs.values()
        overlays = job["actions"][0]["deploy"]["qcomflash"]["overlays"]
        self.assertEqual(sorted(key for key in overlays if key.startswith("testkit-upgrade-ostree")),
                         ["testkit-upgrade-ostree-base"])
        self.assertTrue(overlays["testkit-upgrade-ostree-base"]["url"].endswith(
            f"{TO_RUN}-1/qcom-distro-catchall/fixture-board/qcom-multimedia-image-fixture-board"
            ".rootfs.ostreecommit.tar.zst"))
        (definition,) = [item for item in preparation.entries(job) if item["path"] == UPGRADE_YAML]
        self.assertIn("UPGRADE_OSTREE_BASE", definition["params"])
        self.assertNotIn("UPGRADE_OSTREE_PROPRIETARY", definition["params"])
        self.assertFalse([url for url in requested if "proprietary-image" in url and "ostreecommit" in url])

    def test_to_only_pair_flashes_the_newest_older_nightly(self):
        manifest, jobs, error, _, _, builds = self.prepare_upgrade(f"..{TO_RUN}",
                                                                   upgrade_build(explicit_created="2026-12-28T00:00:00Z"))
        self.assertIsNone(error)
        self.assertEqual(builds, [("", ("2026-12-28T00:00:00Z", TO_RUN), "images"),
                                  (str(TO_RUN), None, "upgrade images")])
        (job,) = jobs.values()
        (definition,) = [item for item in preparation.entries(job) if item["path"] == UPGRADE_YAML]
        self.assertEqual((definition["params"]["UPGRADE_FROM"], definition["params"]["UPGRADE_TO"]),
                         (f"{FROM_RUN}-1", f"{TO_RUN}-1"))

    def test_a_board_flashed_from_a_fallback_compares_with_its_own_run(self):
        # The board's images came from an older run; the implicit TO is newer than that run.
        older = dict(id=FROM_RUN - 1, attempt=1, created_at="2026-12-10T00:00:00Z", url="https://example/older")
        manifest, jobs, error, *_ = self.prepare_upgrade(str(FROM_RUN), upgrade_build(created="2026-12-15T00:00:00Z"),
                                                         flashed_fallback=older)
        self.assertIsNone(error)
        (job,) = jobs.values()
        (definition,) = [item for item in preparation.entries(job) if item["path"] == UPGRADE_YAML]
        self.assertEqual(definition["params"]["UPGRADE_FROM"], f"{FROM_RUN - 1}-1")
        # A TO fallback older than the flashed run is never an upgrade.
        to = upgrade_build()
        to["fallbacks"] = {"fixture-board": dict(id=FROM_RUN - 2, attempt=1, created_at="2026-12-05T00:00:00Z")}
        manifest, jobs, error, *_ = self.prepare_upgrade(str(FROM_RUN), to)
        self.assertEqual(jobs, {})
        self.assertIn(f"fixture-board: {UPGRADE_YAML}: " + preparation.UPGRADE_NO_TO.format(from_ref=f"{FROM_RUN}-1"),
                      manifest["exclusions"])

    def test_rerun_keeps_the_saved_pair_and_an_unpinned_rerun_excludes(self):
        first, jobs, error, *_ = self.prepare_upgrade(f"{FROM_RUN}..{TO_RUN}", upgrade_build(), capsule=fmp_capsule())
        self.assertIsNone(error)
        previous = dict(first, build=first["build"])
        manifest, jobs, error, _, _, builds = self.prepare_upgrade("", upgrade_build(to_run=1), previous=previous)
        self.assertIsNone(error)
        self.assertEqual(builds, [])
        (job,) = jobs.values()
        (definition,) = [item for item in preparation.entries(job) if item["path"] == UPGRADE_YAML]
        self.assertEqual(definition["params"]["UPGRADE_TO"], f"{TO_RUN}-1")
        previous.pop("upgrade_build")
        manifest, jobs, error, *_ = self.prepare_upgrade("", upgrade_build(), previous=previous)
        self.assertEqual(jobs, {})
        self.assertTrue(any("the earlier request pinned no upgrade build" in item for item in manifest["exclusions"]))

    def test_prepare_excludes_images_the_suite_cannot_update(self):
        manifest, jobs, error, requested, output, builds = self.prepare_upgrade(
            str(FROM_RUN), upgrade_build(), image_type="container-orchestration")
        self.assertEqual(jobs, {})
        (line,) = [item for item in manifest["exclusions"] if UPGRADE_YAML in item]
        self.assertIn("they cover qcom-multimedia-image, qcom-multimedia-proprietary-image, not "
                      "qcom-container-orchestration-image", line)
        self.assertEqual([label for _, _, label in builds], ["images"])

    def test_prepare_keeps_the_image_capsule_when_the_to_run_published_none(self):
        manifest, jobs, error, requested, output, _ = self.prepare_upgrade(str(FROM_RUN), upgrade_build())
        self.assertIsNone(error)
        (job,) = jobs.values()
        overlays = job["actions"][0]["deploy"]["qcomflash"]["overlays"]
        self.assertNotIn("testkit-upgrade-capsule", overlays)
        (definition,) = [item for item in preparation.entries(job) if item["path"] == UPGRADE_YAML]
        self.assertNotIn("UPGRADE_CAPSULE", definition["params"])
        self.assertEqual(definition["params"]["UPGRADE_TO"], f"{TO_RUN}-1")
        self.assertIn("uses the flashed image's capsule", output)
        self.assertIn(f"not published by upgrade producer run {TO_RUN}-1", output)
        self.assertFalse(manifest["upgrade_build"]["explicit"])

    def test_prepare_excludes_upgrade_suites_without_a_newer_run(self):
        for nightly, to_build in (("", upgrade_build(to_run=FROM_RUN)),
                                  (str(FROM_RUN), upgrade_build(created="2026-12-19T00:00:00Z"))):
            with self.subTest(nightly=nightly):
                manifest, jobs, error, requested, output, _ = self.prepare_upgrade(nightly, to_build)
                self.assertEqual(jobs, {})
                reason = preparation.UPGRADE_NO_TO.format(from_ref=f"{FROM_RUN}-1")
                self.assertIn(f"fixture-board: {UPGRADE_YAML}: {reason}", manifest["exclusions"])
                self.assertIn(f"Excluded {UPGRADE_YAML}: {reason}", output)
                self.assertFalse([url for url in requested if "ostreecommit" in url or url.endswith(".cap")])

    def test_prepare_excludes_ostree_upgrades_on_non_ostree_images(self):
        manifest, jobs, error, _, output, builds = self.prepare_upgrade(str(FROM_RUN), upgrade_build(),
                                                                        distro="qcom-distro")
        self.assertEqual(jobs, {})
        self.assertIn(f"fixture-board: {UPGRADE_YAML}: {preparation.OSTREE_IMAGE_REQUIRED}", manifest["exclusions"])
        # No TO run is resolved for a suite that cannot run.
        self.assertEqual([label for _, _, label in builds], ["images"])

class TargetSelectionTests(OfflineTest):
    def select(self, requested, settings, config_targets=None, excluded=None):
        workflow = {"jobs": {"test-qcom-distro": {"with": dict(distro_name="qcom-distro",
                                                               lava_test_plans_ref=PLAN, **settings)}}}
        content = __import__("base64").b64encode(yaml.safe_dump(workflow).encode()).decode()

        def get(url, **_):
            if "/contents/" in url:
                return {"content": content}
            return {"sha": PLAN}

        gh = Mock()
        gh.get.side_effect = get
        config = dict(artifact_repository="example/meta-qcom", target_ref="master",
                      target_workflow=".github/workflows/test.yml",
                      targets=config_targets or {}, excluded_targets=excluded or [])
        stdout = io.StringIO()
        with redirect_stdout(stdout):
            matrix = preparation.select_targets(gh, config, "qcom-distro", requested)
        return matrix, stdout.getvalue()

    NIGHTLY = dict(devices="board-a,board-b,new-c,new-d,skip-x", devices_premerge="board-a,board-b")

    def test_default_selection_stays_the_premerge_list(self):
        matrix, _ = self.select("meta-qcom", self.NIGHTLY)
        self.assertEqual(matrix["selected"], ["board-a", "board-b"])
        self.assertEqual(matrix["nightly_targets"], ["new-c", "new-d", "skip-x"])

    def test_nightly_tested_boards_are_selectable_by_name_or_device_type(self):
        matrix, stdout = self.select("board-a,new-c,lab-d", self.NIGHTLY, config_targets={"new-d": "lab-d"})
        self.assertEqual(matrix["selected"], ["board-a", "new-c", "new-d"])
        self.assertIn("new-c is tested by meta-qcom test-qcom-distro nightly, not pre-merge", stdout)
        self.assertIn("Resolved Foundries device type lab-d to meta-qcom machine new-d", stdout)

    def test_unknown_and_excluded_boards_are_still_rejected(self):
        with self.assertRaisesRegex(ValueError, "Targets not enabled.*unknown-z.*"
                                                "Nightly-tested, by explicit name only: new-c, new-d\\."):
            self.select("unknown-z", self.NIGHTLY, excluded=["skip-x"])
        with self.assertRaisesRegex(ValueError, "excluded from Testkit PR validation: skip-x"):
            self.select("skip-x", self.NIGHTLY, excluded=["skip-x"])

    def test_devices_only_profile_is_unchanged(self):
        matrix, _ = self.select("new-c", dict(devices="board-a,new-c"))
        self.assertEqual(matrix["selected"], ["new-c"])
        self.assertEqual(matrix["nightly_targets"], [])
        with self.assertRaisesRegex(ValueError, "unique literal machine names"):
            self.select("meta-qcom", dict(devices="board-a,board-a", devices_premerge="board-a"))


class ImageSelectionTests(OfflineTest):
    def select(self, distro, override=""):
        repository = "example/meta-qcom"
        config = dict(artifact_repository=repository, target_ref="master", artifact_prefix="https://bucket/",
                      artifact_workflows=["nightly-build.yml", "extended-build.yml"])

        def run(number, workflow, created):
            return dict(id=number, run_attempt=1, status="completed", conclusion="success", event="schedule",
                        head_branch="master", path=f".github/workflows/{workflow}", created_at=created,
                        head_sha=HEAD, html_url=f"https://example/{number}",
                        head_repository=dict(full_name=repository))

        runs = {"nightly-build.yml": [run(2, "nightly-build.yml", "2026-12-17T00:00:00Z")],
                "extended-build.yml": [run(1, "extended-build.yml", "2026-12-16T00:00:00Z")]}
        steps = [dict(name=name, conclusion="success") for name in
                 ("Kas build images", "Stage build artifacts for publishing", "Upload artifacts to S3 bucket")]
        gh = Mock()
        gh.get.side_effect = lambda url, **_: dict(workflow_runs=runs[url.rsplit("/", 2)[-2]])
        gh.pages.side_effect = lambda url, *_args, **_kw: [
            dict(name=f"build / x / board/{distro}", run_attempt=1, status="completed", conclusion="success",
                 steps=steps, id=int(url.split("/runs/")[1].split("/")[0]), html_url="https://example/job")]
        return preparation.select_build(gh, config, ["board"], distro, override, "qcom-multimedia-image")

    def test_debug_profiles_select_the_extended_build(self):
        for distro in ("debug", "debug_linux-qcom-6.18", "kernel-debug", "kernel-debug_linux-qcom-6.18"):
            build = self.select(distro)
            self.assertEqual(build["id"], 1)
            self.assertEqual(build["images"]["board"],
                             f"https://bucket/1-1/{distro}/board/qcom-multimedia-image-board.rootfs.qcomflash.tar.gz")
        self.assertEqual(self.select("qcom-distro-catchall")["id"], 2)

    def fallback_select(self, boards_by_run, override="", created=None, completed=None):
        """Producer runs 3 (extended, newest), 2 and 1 (nightlies), each publishing the listed boards."""
        repository = "example/meta-qcom"
        config = dict(artifact_repository=repository, target_ref="master", artifact_prefix="https://bucket/",
                      artifact_workflows=["nightly-build.yml", "extended-build.yml"])
        now = time.time()
        created = created or {3: now - 3600, 2: now - 86400, 1: now - 2 * 86400}
        completed = completed or {}

        def run(number, workflow):
            return dict(id=number, run_attempt=1, status=completed.get(number, "completed"),
                        conclusion="failure", event="schedule", head_branch="master",
                        path=f".github/workflows/{workflow}",
                        created_at=time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(created[number])),
                        head_sha=HEAD, html_url=f"https://example/{number}",
                        head_repository=dict(full_name=repository))

        runs = {"nightly-build.yml": [run(2, "nightly-build.yml"), run(1, "nightly-build.yml")],
                "extended-build.yml": [run(3, "extended-build.yml")]}
        by_id = {item["id"]: item for items in runs.values() for item in items}
        steps = [dict(name=name, conclusion="success") for name in
                 ("Kas build images", "Stage build artifacts for publishing", "Upload artifacts to S3 bucket")]

        def get(url, **_):
            if "/workflows/" in url:
                return dict(workflow_runs=runs[url.rsplit("/", 2)[-2]])
            return by_id[int(url.rsplit("/", 1)[-1])]

        def pages(url, *_args, **_kw):
            number = int(url.split("/runs/")[1].split("/")[0])
            return [dict(name=f"build / x / {board}/qcom-distro", run_attempt=1, status="completed",
                         conclusion="success", steps=steps, id=number * 100 + index, html_url="https://example/job")
                    for index, board in enumerate(boards_by_run.get(number, []))]

        gh = Mock()
        gh.get.side_effect = get
        gh.pages.side_effect = pages
        with redirect_stdout(io.StringIO()):
            return preparation.select_build(gh, config, ["board-a", "board-b"], "qcom-distro", override,
                                            "qcom-multimedia-image")

    def test_board_missing_from_newest_run_uses_last_good_images(self):
        # The newest extended build failed before its board jobs, board-b also failed in run 2.
        build = self.fallback_select({3: [], 2: ["board-a"], 1: ["board-a", "board-b"]})
        self.assertEqual(build["id"], 3)
        self.assertEqual(build["unavailable_images"], {})
        self.assertEqual(build["images"]["board-a"],
                         "https://bucket/2-1/qcom-distro/board-a/qcom-multimedia-image-board-a.rootfs.qcomflash.tar.gz")
        self.assertEqual(build["prefixes"], {"board-a": "https://bucket/2-1/", "board-b": "https://bucket/1-1/"})
        self.assertEqual({target: older["id"] for target, older in build["fallbacks"].items()},
                         {"board-a": 2, "board-b": 1})
        self.assertIn("0 image jobs", build["fallbacks"]["board-b"]["reason"])

    def test_newest_published_board_is_not_replaced(self):
        build = self.fallback_select({3: ["board-a", "board-b"], 2: ["board-a", "board-b"]})
        self.assertEqual(build["fallbacks"], {})
        self.assertEqual(set(build["prefixes"].values()), {"https://bucket/3-1/"})

    def test_fallback_never_uses_images_outside_the_window(self):
        now = time.time()
        build = self.fallback_select({3: ["board-a"], 1: ["board-a", "board-b"]},
                                     created={3: now - 3600, 2: now - 86400, 1: now - 15 * 86400})
        self.assertEqual(build["fallbacks"], {})
        self.assertIn("No completed run in the last 14 days", build["unavailable_images"]["board-b"])

    def test_explicit_run_is_never_substituted(self):
        build = self.fallback_select({2: ["board-a"], 1: ["board-a", "board-b"]}, override="2")
        self.assertEqual(build["fallbacks"], {})
        self.assertIn("No older images were substituted", build["unavailable_images"]["board-b"])
        with self.assertRaisesRegex(ValueError, "leave nightly_run empty"):
            self.fallback_select({3: ["board-a", "board-b"]}, override="3", completed={3: "in_progress"})

    def test_image_types_map_to_published_yocto_images(self):
        self.assertEqual(preparation.image_variants_for("multimedia"), {"base": "qcom-multimedia-image"})
        self.assertEqual(preparation.image_variants_for("proprietary"),
                         {"overlay": "qcom-multimedia-proprietary-image"})
        self.assertEqual(preparation.image_variants_for("both"),
                         {"base": "qcom-multimedia-image", "overlay": "qcom-multimedia-proprietary-image"})
        self.assertEqual(preparation.image_variants_for("container-orchestration"),
                         {"container-orchestration": "qcom-container-orchestration-image"})
        self.assertEqual(preparation.image_variants_for("multimedia", native=True), {"native": "native"})
        workflow = yaml.safe_load((ROOT / ".github/workflows/lava-pr-validation.yml").read_text(encoding="utf-8"))
        options = workflow[True]["workflow_dispatch"]["inputs"]["image_type"]["options"]
        self.assertIn("container-orchestration", options)

    def test_debug_profiles_are_published_and_mapped_to_premerge_targets(self):
        self.assertEqual(preparation.IMAGE_DISTROS["debug"], "debug")
        self.assertEqual(preparation.PREMERGE_PROFILES["debug"], "qcom-distro")
        self.assertEqual(preparation.PREMERGE_PROFILES["debug_linux-qcom-6.18"], "qcom-distro_linux-qcom-6.18")
        workflow = yaml.safe_load((ROOT / ".github/workflows/lava-pr-validation.yml").read_text(encoding="utf-8"))
        options = workflow[True]["workflow_dispatch"]["inputs"]["distro"]["options"]
        self.assertEqual(preparation.IMAGE_DISTROS["kernel-debug"], "kernel-debug")
        self.assertEqual(preparation.PREMERGE_PROFILES["kernel-debug"], "qcom-distro")
        self.assertEqual(preparation.PREMERGE_PROFILES["kernel-debug_linux-qcom-7.3-es"], "qcom-distro_linux-qcom-7.3-es")
        for profile in preparation.PREMERGE_PROFILES:
            if profile.startswith(("debug", "kernel-debug")):
                self.assertIn(profile, options)


class ReportingTests(OfflineTest):
    def test_report_keeps_outcomes_and_warns_for_changed_base_and_head(self):
        gh = Mock()
        pr = pull_request()
        pr["base"]["sha"], pr["head"]["sha"] = "f" * 40, "f" * 40
        gh.get.side_effect = [pr, {"object": {"sha": "f" * 40}},
                              {"status": "ahead", "ahead_by": 2, "files": [{"filename": "Runner/utils/functestlib.sh"}]}]
        gh.pages.return_value = []
        manifest = dict(pr=42, sha=HEAD, base_sha=BASE, tested_sha=MERGE, controller_sha=CONTROLLER,
                        source_mode="base-plus-pr", lava_url=controller.LAVA, run_id="123",
                        run_attempt="1", submit_requested=True, jobs=[])
        rows = [dict(target="fixture-board", group="basic", name=verdict, coverage="PR addition",
                     counts={verdict: 1} if verdict != "error" else {}, job=12,
                     errors=["fixture error"] if verdict == "error" else [], tests=[])
                for verdict in ("pass", "fail", "skip", "error")]
        manifest["jobs"] = [dict(key="fixture", target="fixture-board", group="basic", definitions=[
            dict(name=row["name"], path=f"{row['name']}.yaml") for row in rows])]
        controller.save_json(self.folder / "results.json", dict(
            run_id="123", run_attempt="1", sha=HEAD, request_digest=controller.digest(manifest),
            rows=rows, evidence=[], cleanup_complete=True))
        with patch.object(controller, "github", return_value=gh):
            self.assertEqual(controller.finish_jobs(self.folder, manifest, lifecycle=False), 1)
        report = (self.folder / "pr-summary.md").read_text()
        for expected in (BASE, HEAD, MERGE, CONTROLLER, "base branch has changed", "PR head has changed",
                         "PASS", "FAIL", "SKIP", "ERROR", "touching files these tests use: `Runner/utils/functestlib.sh`",
                         "review affected changes before requesting another hardware run"):
            self.assertIn(expected, report)
        gh.get.assert_any_call(f"/repos/{controller.REPOSITORY}/compare/{BASE}...{'f' * 40}")
        self.assertIn("fixture error", (self.folder / "diagnostics.md").read_text())
        self.assertEqual(gh.request.call_args.kwargs["json"]["body"], report.rstrip())
        changed = manifest | {"tested_sha": HEAD}
        with self.assertRaisesRegex(ValueError, "immutable request"):
            controller.finish_jobs(self.folder, changed, lifecycle=False)


class BaseChangeReportTests(OfflineTest):
    def test_report_says_unrelated_base_commits_keep_the_results(self):
        gh = Mock()
        pr = pull_request()
        pr["head"]["sha"] = HEAD
        gh.get.side_effect = [pr, {"object": {"sha": "f" * 40}},
                              {"status": "ahead", "ahead_by": 2, "files": [{"filename": "README.md"}]}]
        gh.pages.return_value = []
        manifest = dict(pr=42, sha=HEAD, base_sha=BASE, tested_sha=MERGE, controller_sha=CONTROLLER,
                        source_mode="base-plus-pr", lava_url=controller.LAVA, run_id="123",
                        run_attempt="1", submit_requested=True, jobs=[dict(
                            key="fixture", target="fixture-board", group="basic",
                            definitions=[dict(name="pass", path="Runner/suites/Kernel/Example/Example.yaml")])])
        rows = [dict(target="fixture-board", group="basic", name="pass", coverage="PR addition",
                     counts={"pass": 1}, job=12, errors=[], tests=[])]
        controller.save_json(self.folder / "results.json", dict(
            run_id="123", run_attempt="1", sha=HEAD, request_digest=controller.digest(manifest),
            rows=rows, evidence=[], cleanup_complete=True))
        with patch.object(controller, "github", return_value=gh):
            controller.finish_jobs(self.folder, manifest, lifecycle=False)
        report = (self.folder / "pr-summary.md").read_text()
        self.assertIn("Base moved by 2 commits; none touch the files these tests use, so the results stand.", report)
        self.assertNotIn("review affected changes", report)
        self.assertNotIn("PR head has changed", report)
        gh.get.assert_any_call(f"/repos/{controller.REPOSITORY}/compare/{BASE}...{'f' * 40}")


class BaseChangeNoticeTests(unittest.TestCase):
    MAIN = "e" * 40

    @staticmethod
    def manifest():
        return dict(base_sha=BASE, changes=[{"status": "M", "path": "Runner/suites/Kernel/Example/run.sh"}],
                    jobs=[dict(key="fixture", definitions=[
                        dict(name="Example", path="Runner/suites/Kernel/Example/Example.yaml", coverage="PR change",
                             uses=["Runner/suites/Kernel/Shared_Client", "Runner/suites/Kernel/kernel_common.sh"]),
                        dict(name="Other", path="Runner/suites/Audio/Other/Other.yaml", coverage="Baseline")])])

    def notice(self, comparison):
        gh = Mock()
        gh.get.side_effect = comparison if isinstance(comparison, Exception) else [comparison]
        text = controller.base_change_notice(gh, self.manifest(), self.MAIN)
        gh.get.assert_called_once_with(f"/repos/{controller.REPOSITORY}/compare/{BASE}...{self.MAIN}")
        return text

    def test_unrelated_base_commits_keep_the_results(self):
        for commits, label in ((1, "1 commit"), (7, "7 commits")):
            with self.subTest(commits=commits):
                text = self.notice({"status": "ahead", "ahead_by": commits, "files": [
                    {"filename": "Runner/suites/Kernel/Unrelated/run.sh"},
                    {"filename": "README.md"},
                    {"filename": "Runnerx/utils/new.sh"},
                    {"filename": "Runner/suites/Kernel/Example2/run.sh"},
                    {"filename": "Runner/suites/Kernel/Shared_Client2/run.sh"},
                    {"filename": "Runner/suites/Kernel/kernel_common.sh.bak"},
                    {"filename": "Runner/suites/Kernel/kernel_other.sh"}]})
                self.assertEqual(text, f"Base moved by {label}; none touch the files these tests use, "
                                       "so the results stand.")

    def test_base_commits_touching_used_files_keep_the_review_notice(self):
        for touched in ("Runner/suites/Kernel/Example/run.sh", "Runner/suites/Kernel/Example/README.md",
                        "Runner/suites/Audio/Other/run.sh", "Runner/utils/functestlib.sh", "Runner/init_env",
                        "Runner/config/pkg_command_map.conf", "Runner/run-test.sh",
                        "Runner/suites/Kernel/Shared_Client/client.py", "Runner/suites/Kernel/kernel_common.sh",
                        ".github/workflows/lava_pr_prepare.py", ".github/ci/lava-pr-validation.json"):
            with self.subTest(touched=touched):
                text = self.notice({"status": "ahead", "ahead_by": 3, "files": [
                    {"filename": "docs/unrelated.md"}, {"filename": touched}]})
                self.assertIn(f"changed by 3 commits, touching files these tests use: `{touched}`.", text)
                self.assertIn("review affected changes before requesting another hardware run", text)
                self.assertNotIn("unrelated", text)
        # A rename out of a used directory counts, and a long list is cut short.
        text = self.notice({"status": "ahead", "ahead_by": 2, "files": [
            {"filename": "Runner/suites/Kernel/Moved/run.sh", "previous_filename": "Runner/suites/Kernel/Example/a.sh"}]})
        self.assertIn("`Runner/suites/Kernel/Example/a.sh`", text)
        files = [{"filename": f"Runner/utils/lib_{index:02}.sh"} for index in range(12)]
        text = self.notice({"status": "ahead", "ahead_by": 12, "files": files})
        self.assertIn("`Runner/utils/lib_09.sh` and 2 more.", text)
        self.assertNotIn("lib_10", text)

    def test_unknown_comparisons_keep_the_review_notice(self):
        many = [{"filename": f"docs/{index}.md"} for index in range(controller.COMPARE_FILES_MAX)]
        for comparison in (RuntimeError("GET compare: HTTP 404"),
                           {"status": "diverged", "ahead_by": 2, "behind_by": 1, "files": []},
                           {"status": "ahead", "ahead_by": 2},
                           {"status": "ahead", "ahead_by": True, "files": []},
                           {"status": "ahead", "ahead_by": 300, "files": many}):
            with self.subTest(comparison=str(comparison)[:60]):
                text = self.notice(comparison)
                self.assertTrue(text.startswith("The base branch has changed"), text)
                self.assertIn("review affected changes before requesting another hardware run", text)
                self.assertNotIn("results stand", text)


class SchedulingTests(OfflineTest):
    def test_cancellation_refuses_another_run_or_attempt(self):
        api = Mock(username="fixture-user")
        for run, attempt in (("other", "1"), ("123", "2")):
            job = dict(id=12, state="Running", submitter="fixture-user", metadata={
                "testkit-workflow-run": run, "testkit-workflow-attempt": attempt,
                "testkit-request-key": "fixture",
            })
            with self.subTest(run=run, attempt=attempt), self.assertRaisesRegex(RuntimeError, "another run or attempt"):
                controller.cancel_owned_job(api, job, "123", wait_seconds=0, run_attempt="1")
        api.request.assert_not_called()

    def test_busy_matching_board_is_eligible_missing_tag_does_not_block_other_jobs(self):
        path = self.folder / "source" / DEFINITION
        path.parent.mkdir(parents=True)
        path.write_text("metadata: {name: Example}\n")
        jobs = []
        for tag in ("available", "missing"):
            job = dict(device_type="fixture-board", tags=[tag], actions=[{"test": {"definitions": [
                {"name": "Example", "path": DEFINITION}]}}])
            filename = f"{tag}.yaml"
            (self.folder / filename).write_text(yaml.safe_dump(job))
            # A dtb_overlays phase is inline: the job validation checks it, it has no source file.
            jobs.append(dict(key=tag, target="fixture-board", group=tag, file=filename,
                             device_type="fixture-board", definition_hash=controller.digest(job),
                             definitions=[{"path": DEFINITION},
                                          {"path": "inline/dtb-overlays-0123abcd-select.yaml", "inline": True}]))
        api = Mock()
        inventory = {
            "/api/v0.2/tags/": [{"name": "available", "id": 1}, {"name": "missing", "id": 2}],
            "/api/v0.2/devices/": [dict(hostname="board", device_type="fixture-board", tags=[1],
                                       worker_host="worker", health="Good", state="Running")],
            "/api/v0.2/workers/": [dict(hostname="worker", state="Online", health="Active")],
        }
        api.pages.side_effect = lambda path, **kwargs: inventory[path]
        manifest = dict(lava_url=controller.LAVA, artifact_token_name="fixture", jobs=jobs, run_id="123")
        with patch.object(controller, "definition_validation_error", return_value=""):
            results = controller.validate_jobs(api, self.folder, manifest)
        self.assertEqual(results[0]["eligible"], ["board"])
        self.assertEqual(results[0]["error"], "")
        self.assertEqual(controller.tested_paths(manifest), (set(), {SUITE}))
        self.assertTrue(results[1]["skip"])
        self.assertIn("missing tags", results[1]["error"])
        api.request.assert_called_once_with("GET", "/api/v0.2/remote-artifact-tokens/fixture/", stream=True)



class CollectionTests(OfflineTest):
    def manifest(self):
        return dict(submit_requested=True, lava_url=controller.LAVA, run_id="123", run_attempt="1", sha=HEAD,
                    jobs=[dict(key="fixture", target="fixture-board", group="Example")])

    def finished(self, manifest, job_id=7, state="Finished"):
        identity = controller.request_identity(manifest)
        controller.save_json(self.folder / "execution.json", identity | dict(
            started=True, error="", jobs={"fixture": dict(id=job_id, state=state)}))

    def test_reads_retry_transient_connection_failures_and_mutations_do_not(self):
        api = controller.API("https://lava.example", "fixture")
        response = Mock(ok=True, status_code=200)
        failure = controller.requests.ConnectionError("name resolution failed")
        with patch.object(api.session, "request", side_effect=[failure] * 4 + [response]) as request, \
                patch.object(controller.time, "sleep") as sleep:
            self.assertIs(api.request("GET", "/api/v0.2/system/whoami/"), response)
        self.assertEqual(request.call_count, controller.READ_ATTEMPTS)
        self.assertEqual([call.args[0] for call in sleep.call_args_list], [1, 2, 4, 8])
        with patch.object(api.session, "request", side_effect=failure) as request, \
                patch.object(controller.time, "sleep"), self.assertRaisesRegex(RuntimeError, "connection failed"):
            api.request("POST", "/api/v0.2/jobs/")
        request.assert_called_once()

    def test_collection_login_retries_transient_failures_only(self):
        api = Mock(username="fixture-user")
        with patch.object(controller, "lava", side_effect=[RuntimeError("GET /whoami/: connection failed"), api]), \
                patch.object(controller.time, "sleep") as sleep:
            self.assertEqual(controller.collection_api(), (api, ""))
        sleep.assert_called_once_with(controller.COLLECT_RETRY_SECONDS)
        for error in (ValueError("Grant this repository access"), controller.APIError("GET /whoami/: HTTP 401", 401)):
            with self.subTest(error=str(error)), patch.object(controller, "lava", side_effect=error) as login, \
                    patch.object(controller.time, "sleep") as sleep:
                self.assertEqual(controller.collection_api(), (None, str(error)))
            login.assert_called_once()
            sleep.assert_not_called()

    def test_collection_failure_keeps_results_collected_when_the_job_finished(self):
        manifest = self.manifest()
        self.finished(manifest)
        rows = [dict(target="fixture-board", group="Example", coverage="Test", name="Example",
                     counts={"pass": 3, "fail": 1}, job=7, errors=[])]
        observed = [{"suite": "0_Example", "cases": [{"name": "Example", "result": "fail"}]}]
        controller.save_collected(self.folder, manifest, "fixture", dict(id=7, state="Finished"), rows, observed)
        with patch.object(controller, "collection_api", return_value=(None, "GET /whoami/: connection failed")):
            controller.collect_jobs(self.folder, manifest)
        results = json.loads((self.folder / "results.json").read_text())
        self.assertEqual(results["rows"], rows)
        self.assertEqual(results["evidence"], [{"job": 7, "results": observed}])
        self.assertTrue(results["cleanup_complete"])

    def test_saved_results_require_the_same_request_job_and_a_finished_job(self):
        rows = [dict(target="fixture-board", group="Example", coverage="Test", name="Example",
                     counts={"pass": 1}, job=7, errors=[])]
        for case in ("other job", "other request", "running"):
            with self.subTest(case=case):
                manifest = self.manifest()
                self.finished(manifest, job_id=8 if case == "other job" else 7,
                              state="Running" if case == "running" else "Finished")
                saved = manifest | dict(sha=BASE) if case == "other request" else manifest
                controller.save_collected(self.folder, saved, "fixture", dict(id=7), rows, [])
                with patch.object(controller, "collection_api", return_value=(None, "connection failed")):
                    controller.collect_jobs(self.folder, manifest)
                results = json.loads((self.folder / "results.json").read_text())
                self.assertEqual([row["name"] for row in results["rows"]], ["Collection"])
                self.assertEqual(results["rows"][0]["errors"], ["connection failed"])
                self.assertEqual(results["cleanup_complete"], case != "running")
                (self.folder / "collected.json").unlink()


REBOOT_SUITE = "Runner/suites/Kernel/Reboot"
REBOOT_YAML = f"{REBOOT_SUITE}/Reboot.yaml"
SOURCE_URL = "https://github.com/example/testkit/archive/" + MERGE + ".tar.gz"


def template_jobs():
    """A rendered meta-qcom style job: QDL flash, login boot and a baseline test."""
    return {"pre-merge-basic": {"device_type": "fixture-board", "timeouts": {"job": {"minutes": 60}}, "actions": [
        {"deploy": {"to": "qdl", "qcomflash": {"url": "https://example.invalid/image.tar.gz"}}},
        {"boot": {"method": "qdl", "ramdump": True, "ramdump_timeout": 1800, "timeout": {"minutes": 15}}},
        {"boot": {"method": "minimal", "prompts": ["root@fixture"], "timeout": {"minutes": 15},
                  "auto_login": {"login_prompt": "login:", "username": "root", "login_commands": ["true"]}}},
        {"test": {"timeout": {"minutes": 10}, "definitions": [
            {"name": "Baseline", "path": DEFINITION, "repository": SOURCE_URL, "from": "url"}]}}]}}


def native_jobs(distro):
    """A rendered native job: the template's first login as lava-test-plans renders it for the distro."""
    user, host = {"debian": ("debian", "debian"), "centos": ("qcom", "centos"), "ubuntu": ("qcom", "qcom")}[distro]
    prompts = [f"{user}@{host}", f"root@{host}"]
    if distro == "ubuntu":
        # No forced change; sudo asks for the user's password.
        commands = ["sudo -i", user]
        prompts.append(f"password for {user}:")
    else:
        new = preparation.NATIVE_NEW_PASSWORD
        commands = [user, new, new, "sudo -i"]
        prompts += list(preparation.NATIVE_PASSWORD_CHANGE_PROMPTS)
    prompts.append("root@(.*):[/~]#")
    jobs = template_jobs()
    jobs["pre-merge-basic"]["context"] = {"lava_test_results_dir": "/home/lava-%s"}
    jobs["pre-merge-basic"]["actions"][2] = {"boot": {
        "method": "minimal", "prompts": prompts, "timeout": {"minutes": 15},
        "auto_login": {"login_prompt": "login:", "username": user, "password_prompt": "Password",
                       "password": user, "login_commands": commands}}}
    return jobs


def suite_documents(mode=None, params=("PHASE", "STATE_DIR")):
    document = {"metadata": {"name": "Reboot", "format": "Lava-Test Test Definition 1.0"},
                "params": {name: None for name in params} | {"PHASE": "arm"},
                "run": {"steps": ["./run.sh --phase \"${PHASE}\" --state-dir \"${STATE_DIR}\""]}}
    if mode:
        document["testkit"] = {"reboot": {"mode": mode, "minutes": 7}}
    return {REBOOT_YAML: document, DEFINITION: {"metadata": {"name": "Example"}, "run": {"steps": ["./run.sh"]}}}


class RebootPreparationTests(unittest.TestCase):
    config = {"groups": ["pre-merge-basic"], "addition_minutes": 20, "passive_definitions": []}

    def append(self, documents, selections=None, path=REBOOT_YAML, suite=REBOOT_SUITE):
        jobs = template_jobs()
        manifest = preparation.append_tests(jobs, {suite: [f"{suite}/run.sh", path]}, documents,
                                            {suite: [path]}, selections or {}, self.config, SOURCE_URL,
                                            include_meta_qcom=False)
        return jobs, manifest

    def test_warm_and_power_cycle_layouts(self):
        for mode in ("warm", "power-cycle"):
            with self.subTest(mode=mode):
                jobs, manifest = self.append(suite_documents(mode))
                self.assertEqual(len(jobs), 1)
                job = next(iter(jobs.values()))
                kinds = [next(iter(action)) for action in job["actions"]]
                self.assertEqual(kinds, ["deploy", "boot", "boot", "test", "boot", "test"])
                arm, boot, verify = job["actions"][3]["test"], job["actions"][4]["boot"], job["actions"][5]["test"]
                self.assertEqual(arm["timeout"], {"minutes": 20, "skip": True})
                self.assertEqual(verify["timeout"], {"minutes": 7})
                self.assertEqual(boot["reset"], mode == "power-cycle")
                # The reboot login keeps the template's prompts and login commands.
                template = template_jobs()["pre-merge-basic"]["actions"][2]["boot"]
                self.assertEqual({key: value for key, value in boot.items() if key != "reset"}, template)
                (armed,), (checked,) = arm["definitions"], verify["definitions"]
                self.assertTrue(armed["name"].endswith("-arm") and checked["name"].endswith("-verify"))
                self.assertEqual(armed["name"][:-4], checked["name"][:-7])
                state = f"{preparation.OSTREE_WORKSPACE}/testkit-state/{armed['name'][:-4]}"
                self.assertEqual(armed["params"], {"PHASE": "arm", "STATE_DIR": state})
                self.assertEqual(checked["params"], {"PHASE": "verify", "STATE_DIR": state})
                self.assertEqual(job["timeouts"]["job"]["minutes"], 60 + 20 + 15 + 7)
                self.assertEqual(manifest[0]["definitions"], [armed["name"], checked["name"]])
                self.assertEqual(manifest[0]["disposition"], f"added with {mode} reboot")

    def test_cycles_repeat_the_login_boot_and_verify_phase(self):
        documents = suite_documents("warm", params=("PHASE", "STATE_DIR", "CYCLES"))
        documents[REBOOT_YAML]["params"]["CYCLES"] = "3"
        documents[REBOOT_YAML]["testkit"]["reboot"]["cycles"] = "CYCLES"
        for override, cycles in ((None, 3), ("2", 2), ("1", 1)):
            with self.subTest(override=override):
                selection = {"path": REBOOT_YAML, "group": "pre-merge-basic"}
                if override:
                    selection["params"] = {"CYCLES": override}
                jobs, manifest = self.append(documents, {REBOOT_SUITE: selection})
                job = next(iter(jobs.values()))
                kinds = [next(iter(action)) for action in job["actions"]]
                self.assertEqual(kinds, ["deploy", "boot", "boot", "test"] + ["boot", "test"] * cycles)
                tests = [action["test"] for action in job["actions"][3:] if "test" in action]
                names = [test["definitions"][0]["name"] for test in tests]
                stem = names[0][:-4]
                self.assertEqual(names, [stem + "-arm"] + [f"{stem}-verify-{k}" for k in range(1, cycles)] +
                                 [stem + "-verify"])
                # Every verify but the last arms the next reset.
                self.assertEqual([test["timeout"] for test in tests],
                                 [{"minutes": 20, "skip": True}] + [{"minutes": 7, "skip": True}] * (cycles - 1) +
                                 [{"minutes": 7}])
                self.assertEqual({test["definitions"][0]["params"]["STATE_DIR"] for test in tests},
                                 {f"{preparation.OSTREE_WORKSPACE}/testkit-state/{stem}"})
                self.assertEqual([test["definitions"][0]["params"]["PHASE"] for test in tests],
                                 ["arm"] + ["verify"] * cycles)
                self.assertEqual(job["timeouts"]["job"]["minutes"], 60 + 20 + (15 + 7) * cycles)
                self.assertEqual(manifest[0]["definitions"], names)
        for value in ("0", "21", "x"):
            with self.subTest(value=value), self.assertRaisesRegex(ValueError, "CYCLES must be 1..20"):
                self.append(documents, {REBOOT_SUITE: {"path": REBOOT_YAML, "group": "pre-merge-basic",
                                                       "params": {"CYCLES": value}}})

    def test_crashdump_layout_ends_with_the_arm_phase(self):
        jobs, manifest = self.append(suite_documents("crashdump"),
                                     {REBOOT_SUITE: {"path": REBOOT_YAML, "group": "pre-merge-basic",
                                                     "expected": ["Reboot"]}})
        job = next(iter(jobs.values()))
        self.assertEqual([next(iter(action)) for action in job["actions"]], ["deploy", "boot", "boot", "test"])
        (armed,) = job["actions"][3]["test"]["definitions"]
        self.assertEqual(armed["params"]["PHASE"], "arm")
        self.assertEqual(armed["expected"], ["Reboot"])
        # Arm timeout plus the 30 minute ramdump_timeout window.
        self.assertEqual(job["timeouts"]["job"]["minutes"], 60 + 20 + 30)
        self.assertEqual(manifest[0]["definitions"], [armed["name"]])

    def test_crashdump_requires_a_ramdump_boot(self):
        jobs = template_jobs()
        jobs["pre-merge-basic"]["actions"][1]["boot"].pop("ramdump")
        with self.assertRaisesRegex(ValueError, "ramdump enabled"):
            preparation.append_tests(jobs, {REBOOT_SUITE: [REBOOT_YAML]}, suite_documents("crashdump"),
                                     {REBOOT_SUITE: [REBOOT_YAML]}, {}, self.config, SOURCE_URL,
                                     include_meta_qcom=False)

    def test_reboot_declarations_are_validated(self):
        for document, message in (
                (suite_documents("sleep"), "mode must be one of"),
                (suite_documents("warm", params=("PHASE",)), "PHASE and STATE_DIR"),
        ):
            with self.subTest(message=message), self.assertRaisesRegex(ValueError, message):
                self.append(document)
        for mode, cycles in (("warm", "MISSING"), ("warm", 3), ("warm", "PHASE"), ("crashdump", "CYCLES")):
            document = suite_documents(mode, params=("PHASE", "STATE_DIR", "CYCLES"))
            document[REBOOT_YAML]["testkit"]["reboot"]["cycles"] = cycles
            with self.subTest(mode=mode, cycles=cycles), \
                    self.assertRaisesRegex(ValueError, "cycles must name a declared param"):
                self.append(document)
        for choice in ({"params": {"PHASE": "verify"}}, {"fresh_boot": False}):
            with self.subTest(choice=choice), self.assertRaisesRegex(ValueError, "always runs it in an isolated job"):
                self.append(suite_documents("warm"),
                            {REBOOT_SUITE: {"path": REBOOT_YAML, "group": "pre-merge-basic"} | choice})

    def test_reboot_suite_is_never_reused_from_a_shared_baseline_job(self):
        jobs = template_jobs()
        jobs["pre-merge-basic"]["actions"][3]["test"]["definitions"][0]["path"] = REBOOT_YAML
        with self.assertRaisesRegex(ValueError, "cannot run in a shared meta-qcom job"):
            preparation.append_tests(jobs, {REBOOT_SUITE: [f"{REBOOT_SUITE}/run.sh"]}, suite_documents("warm"),
                                     {REBOOT_SUITE: [REBOOT_YAML]}, {}, self.config, SOURCE_URL,
                                     include_meta_qcom=False)

    def test_legacy_suites_are_unchanged(self):
        documents = suite_documents()
        plain = {path.replace("Reboot", "Plain"): document for path, document in documents.items()}
        suite, path = REBOOT_SUITE.replace("Reboot", "Plain"), REBOOT_YAML.replace("Reboot", "Plain")
        jobs, manifest = self.append(plain, path=path, suite=suite)
        job = jobs["pre-merge-basic"]
        expected = template_jobs()["pre-merge-basic"]
        name = job["actions"][3]["test"]["definitions"][0]["name"]
        expected["actions"][3] = {"test": {"timeout": {"minutes": 20}, "definitions": [
            {"path": path, "params": {}, "name": name, "repository": SOURCE_URL,
             "from": "url", "strip-components": 1}]}}
        expected["timeouts"]["job"]["minutes"] = 80
        self.assertEqual(job, expected)
        self.assertEqual(manifest[0]["disposition"], "appended")
        # A risky name still needs an explicit isolated selection.
        risky = {path.replace("Reboot", "Crash"): document for path, document in documents.items()}
        crash = REBOOT_SUITE.replace("Reboot", "Crash")
        with self.assertRaisesRegex(ValueError, "explicit fresh_boot"):
            self.append(risky, path=REBOOT_YAML.replace("Reboot", "Crash"), suite=crash)
        jobs, manifest = self.append(risky, {crash: {"path": f"{crash}/Crash.yaml", "group": "pre-merge-basic",
                                                     "fresh_boot": True}},
                                     path=f"{crash}/Crash.yaml", suite=crash)
        self.assertEqual(manifest[0]["disposition"], "added with fresh boot")
        fresh = next(iter(jobs.values()))
        self.assertEqual([next(iter(action)) for action in fresh["actions"]], ["deploy", "boot", "boot", "test"])
        self.assertNotIn("skip", fresh["actions"][3]["test"]["timeout"])

    def test_native_login_after_a_reset_uses_the_changed_password(self):
        new = preparation.NATIVE_NEW_PASSWORD
        expected = {
            # The first login changed the expired password; later logins send the new one.
            "debian": ("debian", new, ["sudo -i"], ["debian@debian", "root@debian", "root@(.*):[/~]#"]),
            "centos": ("qcom", new, ["sudo -i"], ["qcom@centos", "root@centos", "root@(.*):[/~]#"]),
            # Ubuntu forces no change, so every login matches the first.
            "ubuntu": ("qcom", "qcom", ["sudo -i", "qcom"],
                       ["qcom@qcom", "root@qcom", "password for qcom:", "root@(.*):[/~]#"]),
        }
        documents = suite_documents("power-cycle", params=("PHASE", "STATE_DIR", "CYCLES"))
        documents[REBOOT_YAML]["params"]["CYCLES"] = "2"
        documents[REBOOT_YAML]["testkit"]["reboot"]["cycles"] = "CYCLES"
        for distro, (user, password, commands, prompts) in expected.items():
            for mode, document in (("warm", suite_documents("warm")), ("power-cycle", documents)):
                with self.subTest(distro=distro, mode=mode):
                    jobs = native_jobs(distro)
                    first = deepcopy(jobs["pre-merge-basic"]["actions"][2]["boot"])
                    preparation.append_tests(jobs, {REBOOT_SUITE: [f"{REBOOT_SUITE}/run.sh", REBOOT_YAML]},
                                             document, {REBOOT_SUITE: [REBOOT_YAML]}, {}, self.config,
                                             SOURCE_URL, include_meta_qcom=False)
                    job = next(iter(jobs.values()))
                    boots = [action["boot"] for action in job["actions"]
                             if action.get("boot", {}).get("method") == "minimal"]
                    # The first login is the template's, change exchange included.
                    self.assertEqual(boots[0], first)
                    self.assertEqual(len(boots), 1 + (2 if mode == "power-cycle" else 1))
                    for boot in boots[1:]:
                        self.assertEqual(boot["reset"], mode == "power-cycle")
                        self.assertEqual(boot["auto_login"], {
                            "login_prompt": "login:", "username": user, "password_prompt": "Password",
                            "password": password, "login_commands": commands})
                        self.assertEqual(boot["prompts"], prompts)
                        self.assertEqual(boot["timeout"], first["timeout"])

    def test_reset_login_refuses_an_unknown_change_exchange(self):
        boot = native_jobs("debian")["pre-merge-basic"]["actions"][2]["boot"]
        for commands in (["sudo -i"], ["debian", "a", "b", "sudo -i"], ["other", "x", "x"],
                         ["debian", "debian", "debian"]):
            changed = deepcopy(boot)
            changed["auto_login"]["login_commands"] = commands
            with self.subTest(commands=commands), self.assertRaisesRegex(ValueError, "password change"):
                preparation.reset_login(changed)
        # The reboot layout names the suite it was preparing.
        jobs = native_jobs("debian")
        jobs["pre-merge-basic"]["actions"][2]["boot"]["auto_login"]["login_commands"] = ["sudo -i"]
        with self.assertRaisesRegex(ValueError, "^" + re.escape(REBOOT_YAML) + ": the template login"):
            preparation.append_tests(jobs, {REBOOT_SUITE: [f"{REBOOT_SUITE}/run.sh", REBOOT_YAML]},
                                     suite_documents("warm"), {REBOOT_SUITE: [REBOOT_YAML]}, {}, self.config,
                                     SOURCE_URL, include_meta_qcom=False)
        # A change exchange with nothing after it leaves no login commands.
        bare = deepcopy(boot)
        bare["auto_login"]["login_commands"] = bare["auto_login"]["login_commands"][:3]
        self.assertNotIn("login_commands", preparation.reset_login(bare)["auto_login"])
        # Yocto's template login has no change prompts and is kept as is.
        yocto = template_jobs()["pre-merge-basic"]["actions"][2]["boot"]
        self.assertEqual(preparation.reset_login(yocto), yocto)
        self.assertIsNot(preparation.reset_login(yocto), yocto)

    def test_state_directory_follows_the_job_workspace(self):
        job = template_jobs()["pre-merge-basic"]
        self.assertEqual(preparation.reboot_state_dir(job, "x"), "/var/lib/lava-testkit/testkit-state/x")
        job["context"] = {"lava_test_results_dir": "/home/lava-%s"}
        self.assertEqual(preparation.reboot_state_dir(job, "x"), "/home/testkit-state/x")
        job = {"actions": [{"boot": {"method": "minimal"}}]}
        self.assertEqual(preparation.reboot_state_dir(job, "x"), "/testkit-state/x")


def dtb_documents():
    """A plain suite YAML, as the TGU suites are: no reboot declaration."""
    return {DEFINITION: {"metadata": {"name": "Example", "format": "Lava-Test Test Definition 1.0"},
                         "params": {"MODE": "default"}, "run": {"steps": ["./run.sh"]}}}


class DtbOverlayPreparationTests(unittest.TestCase):
    config = {"groups": ["pre-merge-basic"], "addition_minutes": 20, "passive_definitions": [],
              "dtb_overlay_targets": {"iq-9075-evk": {"staging": "qcom,tgu"}}}
    selection = {"path": DEFINITION, "group": "pre-merge-basic", "fresh_boot": True, "dtb_overlays": "staging"}

    def append(self, choice=None, target="iq-9075-evk", documents=None, jobs=None):
        jobs = jobs or template_jobs()
        choice = self.selection if choice is None else choice
        manifest = preparation.append_tests(jobs, {SUITE: [f"{SUITE}/run.sh"]}, documents or dtb_documents(),
                                            {SUITE: [DEFINITION]}, {SUITE: choice}, self.config, SOURCE_URL,
                                            include_meta_qcom=False, target=target)
        return jobs, manifest

    @staticmethod
    def actions_of(job):
        return [action["test"] for action in job["actions"] if "test" in action]

    def test_layout_selects_runs_and_restores(self):
        jobs, manifest = self.append()
        # The shared baseline job is dropped, only the suite's own job remains.
        self.assertEqual(len(jobs), 1)
        group, job = next(iter(jobs.items()))
        self.assertEqual([next(iter(action)) for action in job["actions"]],
                         ["deploy", "boot", "boot", "test", "boot", "test", "test", "boot", "test", "boot", "test"])
        template = template_jobs()["pre-merge-basic"]["actions"][2]["boot"]
        boots = [action["boot"] for action in job["actions"][4:] if "boot" in action]
        self.assertEqual([boot["reset"] for boot in boots], [False, True, False])
        for boot in boots:
            self.assertEqual({key: value for key, value in boot.items() if key != "reset"}, template)
        select, active, suite, restore, check = self.actions_of(job)
        # Every action before check may skip its timeout, so the restore always runs.
        self.assertEqual([test["timeout"] for test in (select, active, suite, restore, check)],
                         [{"minutes": 5, "skip": True}, {"minutes": 5, "skip": True},
                          {"minutes": 20, "skip": True}, {"minutes": 5, "skip": True}, {"minutes": 5}])
        (definition,) = suite["definitions"]
        # The selected definition runs under its own name, so its rows fold into its suite cell.
        self.assertRegex(definition["name"], r"^pr-Example-[0-9a-f]{8}$")
        self.assertEqual(group, "pre-merge-basic-" + definition["name"])
        self.assertEqual({key: definition[key] for key in ("path", "params", "repository", "from")},
                         {"path": DEFINITION, "params": {}, "repository": SOURCE_URL, "from": "url"})
        phases = [test["definitions"][0] for test in (select, active, restore, check)]
        names = [item["name"] for item in phases]
        key = names[0].split("-")[2]
        self.assertEqual(names, [f"dtb-overlays-{key}-{phase}" for phase in ("select", "active", "restore", "check")])
        state = f"{preparation.OSTREE_WORKSPACE}/testkit-state/dtb-overlays-{key}"
        for item, phase, result in zip(phases, ("select", "active", "restore", "check"),
                                       ("DTB_Overlays_Select", "DTB_Overlays_Active",
                                        "DTB_Overlays_Restore", "DTB_Overlays_Check")):
            self.assertEqual(item["from"], "inline")
            self.assertEqual(item["path"], f"inline/{item['name']}.yaml")
            self.assertEqual(item["expected"], [result])
            script, command = item["repository"]["run"]["steps"]
            self.assertTrue(script.startswith("cat > dtb-overlays.sh <<'TESTKIT_DTB_OVERLAYS'\n"))
            self.assertIn(preparation.DTB_OVERLAY_SCRIPT, script)
            self.assertEqual(command, f"sh ./dtb-overlays.sh {phase} staging {state} {result} 20 qcom,tgu || true")
        # Select, one login, active, the test, a power-cycle login, restore, a login and check.
        self.assertEqual(job["timeouts"]["job"]["minutes"], 60 + 5 + 15 + 5 + 20 + 15 + 5 + 15 + 5)
        self.assertEqual(manifest, [dict(suite=SUITE, path=DEFINITION, group="pre-merge-basic", params={},
                                         execution_group=group, definitions=[definition["name"]],
                                         reasons=[f"{SUITE}/run.sh"],
                                         disposition="added with fresh boot and dtb_overlays staging")])
        # The inline phases never reach the suite YAML checks.
        self.assertEqual(preparation.entries(job), [definition])
        self.assertEqual(len(preparation.entries(job, inline=True)), 5)

    def test_restore_follows_a_test_that_may_time_out(self):
        jobs, _ = self.append(self.selection | {"minutes": 90})
        job = next(iter(jobs.values()))
        actions = job["actions"]
        position = next(index for index, action in enumerate(actions)
                        if action.get("test", {}).get("definitions", [{}])[0].get("path") == DEFINITION)
        self.assertEqual(actions[position]["test"]["timeout"], {"minutes": 90, "skip": True})
        # After a skipped timeout LAVA continues at the next boot: a power reset, then the restore.
        self.assertEqual(actions[position + 1]["boot"]["reset"], True)
        self.assertTrue(actions[position + 2]["test"]["definitions"][0]["name"].endswith("-restore"))
        self.assertEqual(actions[position + 3]["boot"]["reset"], False)
        self.assertTrue(actions[position + 4]["test"]["definitions"][0]["name"].endswith("-check"))
        self.assertEqual(len(actions), position + 5)

    def test_weston_setup_runs_on_the_selected_dtb_boot(self):
        jobs = template_jobs()
        weston = {"name": "Weston", "path": "Runner/suites/Multimedia/Weston_Runtime_Preflight/Weston.yaml",
                  "repository": SOURCE_URL, "from": "url"}
        jobs["pre-merge-basic"]["actions"][3]["test"]["definitions"].append(weston)
        jobs, _ = self.append(jobs=jobs)
        job = next(iter(jobs.values()))
        names = [test["definitions"][0]["name"] for test in self.actions_of(job)]
        self.assertEqual([name.rsplit("-", 1)[-1] if name.startswith("dtb-") else name[:10] for name in names],
                         ["select", "active", "Weston", "pr-Example", "restore", "check"])
        self.assertEqual(job["timeouts"]["job"]["minutes"], 60 + 5 + 15 + 5 + 10 + 20 + 15 + 5 + 15 + 5)

    def test_dtb_overlays_needs_fresh_boot(self):
        for choice in ({"fresh_boot": False}, {}):
            selection = {key: value for key, value in self.selection.items() if key != "fresh_boot"} | choice
            with self.subTest(choice=choice), self.assertRaisesRegex(ValueError, "needs fresh_boot: true"):
                self.append(selection)

    def test_invalid_tokens_are_rejected(self):
        for token in ("", "Staging", "staging,el2kvm", "el2 kvm", "a" * 33, "camx;reboot", 7, None, ["staging"]):
            with self.subTest(token=token), self.assertRaisesRegex(ValueError, "must be one VendorDtbOverlays token"):
                self.append(self.selection | {"dtb_overlays": token})
        # A well-formed token is accepted only where it is verified.
        with self.assertRaisesRegex(ValueError, "'camx_2-x' is not verified on iq-9075-evk \\(verified: staging\\)"):
            self.append(self.selection | {"dtb_overlays": "camx_2-x"})
        config = self.config | {"dtb_overlay_targets": {"iq-9075-evk": {"staging": "qcom,tgu", "camx_2-x": "qcom,camss"}}}
        manifest = preparation.append_tests(template_jobs(), {SUITE: [f"{SUITE}/run.sh"]}, dtb_documents(),
                                            {SUITE: [DEFINITION]}, {SUITE: self.selection | {"dtb_overlays": "camx_2-x"}},
                                            config, SOURCE_URL, include_meta_qcom=False, target="iq-9075-evk")
        self.assertEqual(manifest[0]["disposition"], "added with fresh boot and dtb_overlays camx_2-x")

    def test_malformed_target_maps_are_rejected(self):
        for targets in (["iq-9075-evk"], {"iq-9075-evk": ["staging"]}, {"iq-9075-evk": {"staging": ""}},
                        {"iq-9075-evk": {"Staging": "qcom,tgu"}}, {"iq-9075-evk": {"staging": "qcom,tgu; x"}}):
            with self.subTest(targets=targets), self.assertRaisesRegex(ValueError, "must map each target"):
                preparation.append_tests(template_jobs(), {SUITE: [f"{SUITE}/run.sh"]}, dtb_documents(),
                                         {SUITE: [DEFINITION]}, {SUITE: self.selection},
                                         self.config | {"dtb_overlay_targets": targets}, SOURCE_URL,
                                         include_meta_qcom=False, target="iq-9075-evk")

    def test_targets_without_the_variable_are_rejected(self):
        for target in ("glymur-crd", None):
            with self.subTest(target=target), \
                    self.assertRaisesRegex(ValueError, "VendorDtbOverlays \\(iq-9075-evk\\), not " + str(target)):
                self.append(target=target)

    def test_reboot_suites_and_suspend_pairs_are_rejected(self):
        with self.assertRaisesRegex(ValueError, "resets the board itself"):
            preparation.append_tests(template_jobs(), {REBOOT_SUITE: [REBOOT_YAML]}, suite_documents("warm"),
                                     {REBOOT_SUITE: [REBOOT_YAML]},
                                     {REBOOT_SUITE: {"path": REBOOT_YAML, "group": "pre-merge-basic",
                                                     "fresh_boot": True, "dtb_overlays": "staging"}},
                                     self.config, SOURCE_URL, include_meta_qcom=False, target="iq-9075-evk")
        pair = {"pre": PRE_SUITE, "resume": RESUME_SUITE, "group": "pre-merge-basic"}
        with self.assertRaisesRegex(ValueError, "cannot set dtb_overlays"):
            preparation.suspend_pair_choice(pair, {"pre": PRE_YAML, "resume": RESUME_YAML}, suspend_documents(),
                                            {PRE_SUITE: {"dtb_overlays": "staging"}})

    def test_manifest_entries_of_the_inline_phases(self):
        jobs, _ = self.append()
        job = next(iter(jobs.values()))
        inline = [item for item in preparation.entries(job, inline=True) if item["from"] == "inline"]
        rows = [preparation.dtb_overlay_result_definition(item) for item in inline]
        self.assertEqual([row.get("reboot") for row in rows],
                         [dict(mode="warm", phase="select", rearm=True), None,
                          dict(mode="warm", phase="restore", rearm=True), None])
        self.assertEqual({(row["coverage"], row["inline"]) for row in rows}, {("Setup", True)})
        # No other inline definition is accepted into a job.
        with self.assertRaisesRegex(ValueError, "exact PR archive"):
            preparation.dtb_overlay_result_definition({"name": "other", "path": "inline/other.yaml",
                                                       "from": "inline", "expected": []})

    def test_shipped_config_lists_known_targets(self):
        config = json.loads((ROOT / ".github/ci/lava-pr-validation.json").read_text(encoding="utf-8"))
        # Only supervised pairs: the staging configuration of iq-9075-evk adds the qcom,tgu nodes.
        self.assertEqual(config["dtb_overlay_targets"], {"iq-9075-evk": {"staging": "qcom,tgu"}})
        self.assertLessEqual(set(config["dtb_overlay_targets"]), set(config["targets"]))


class DtbOverlayScriptTests(unittest.TestCase):
    """Run the generated target script against a fake efivarfs directory."""

    GUID = "882f8c2b-9646-435f-8de5-f208ff80c1bd"

    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.root = Path(self.directory.name)
        self.efivars, self.bin, self.state = self.root / "efivars", self.root / "bin", self.root / "state"
        self.efivars.mkdir()
        self.bin.mkdir()
        self.results = self.root / "results"
        fakes = {"lava-test-case": f'printf "%s %s\\n" "$1" "$3" >>"{self.results}"',
                 # efivar fails, so the script writes efivarfs directly.
                 "efivar": "exit 1", "mount": "exit 1", "chattr": "exit 0", "lsattr": "echo fake",
                 "systemctl": "exit 0", "reboot": "exit 0", "sleep": "exit 0"}
        for name, body in fakes.items():
            path = self.bin / name
            path.write_text("#!/bin/sh\n" + body + "\n", encoding="utf-8")
            path.chmod(0o755)
        self.script = self.root / "dtb-overlays.sh"
        self.script.write_text(preparation.DTB_OVERLAY_SCRIPT, encoding="utf-8")
        # A fake device tree: the default configuration, /chosen changes every boot.
        self.dt, self.boot_id = self.root / "devicetree", self.root / "boot_id"
        for node in ("soc@0/serial@1", "chosen/framebuffer", "memory@80000000"):
            (self.dt / node).mkdir(parents=True)
        (self.dt / "soc@0/serial@1/compatible").write_bytes(b"qcom,geni-debug-uart\x00")
        self.console, self.sysrq = self.root / "console", self.root / "sysrq-trigger"
        (self.dt / "model").write_bytes(b"Lemans EVK\x00")
        self.boot_id.write_text("boot-1\n", encoding="utf-8")

    def tearDown(self):
        self.directory.cleanup()

    def reboot(self, number, tgu=False):
        """Boot again, the selected configuration adding a qcom,tgu node, with a new /chosen child."""
        self.boot_id.write_text(f"boot-{number}\n", encoding="utf-8")
        (self.dt / "chosen" / f"boot-{number}").mkdir()
        self.tgu(tgu)

    def tgu(self, present, node="tgu@10b0e000"):
        """Add or remove a qcom,tgu node, the one the staging configuration adds."""
        tgu_node = self.dt / "soc@0" / node
        if present and not tgu_node.exists():
            tgu_node.mkdir()
            (tgu_node / "compatible").write_bytes(b"qcom,tgu\x00arm,primecell\x00")
        elif not present and tgu_node.exists():
            shutil.rmtree(tgu_node)

    @property
    def variable(self):
        return self.efivars / f"VendorDtbOverlays-{self.GUID}"

    def run_phase(self, phase, token="staging", expect="qcom,tgu"):
        # The console and sysrq trigger are files here: the host is never rebooted.
        environment = {"PATH": f"{self.bin}:/usr/bin:/bin", "DTB_OVERLAYS_EFIVARFS": str(self.efivars),
                       "DTB_OVERLAYS_DEVICETREE": str(self.dt), "DTB_OVERLAYS_BOOT_ID": str(self.boot_id),
                       "DTB_OVERLAYS_CONSOLE": str(self.console), "DTB_OVERLAYS_SYSRQ": str(self.sysrq)}
        result = dict(preparation.DTB_OVERLAY_PHASES)[phase][0]
        self.console.write_text("", encoding="utf-8")
        self.sysrq.unlink(missing_ok=True)
        completed = subprocess.run(["sh", str(self.script), phase, token, str(self.state), result, "0", expect],
                                   env=environment, capture_output=True, text=True, timeout=60, check=True)
        output = completed.stdout + completed.stderr
        if dict(preparation.DTB_OVERLAY_PHASES)[phase][1]:
            # select and restore always end in the background reboot; wait for its forced sysrq step.
            for _ in range(100):
                if self.sysrq.exists() and self.sysrq.read_text(encoding="utf-8"):
                    break
                time.sleep(0.05)
            self.assertEqual(self.sysrq.read_text(encoding="utf-8"), "b\n", self.console.read_text(encoding="utf-8"))
        lines = self.results.read_text(encoding="utf-8").splitlines() if self.results.exists() else []
        return output, lines[-1] if lines else ""

    def test_select_adds_the_token_and_restore_writes_the_original_back(self):
        self.variable.write_bytes(b"\x07\x00\x00\x00el2kvm")
        output, result = self.run_phase("select")
        self.assertEqual(result, "DTB_Overlays_Select pass", output)
        self.assertEqual(self.variable.read_bytes(), b"\x07\x00\x00\x00staging,el2kvm")
        self.assertIn("VendorDtbOverlays 'el2kvm' -> 'staging,el2kvm'", output)
        self.reboot(2, tgu=True)
        output, result = self.run_phase("active")
        self.assertEqual(result, "DTB_Overlays_Active pass", output)
        self.assertIn("only in this boot: " + str(self.dt / "soc@0" / "tgu@10b0e000"), output)
        self.assertNotIn("chosen", output)
        # The original is written back once the selected boot is confirmed.
        self.assertEqual(self.variable.read_bytes(), b"\x07\x00\x00\x00el2kvm")
        self.assertIn("the next boot uses the original configuration", output)
        self.reboot(3, tgu=False)
        output, result = self.run_phase("restore")
        self.assertEqual(result, "DTB_Overlays_Restore pass", output)
        self.assertIn("is already the original 'el2kvm'", output)
        self.assertEqual(self.variable.read_bytes(), b"\x07\x00\x00\x00el2kvm")
        self.reboot(4, tgu=False)
        output, result = self.run_phase("check")
        self.assertEqual(result, "DTB_Overlays_Check pass", output)

    def test_active_fails_without_a_reboot_and_still_writes_the_original_back(self):
        self.variable.write_bytes(b"\x07\x00\x00\x00el2kvm")
        self.run_phase("select")
        output, result = self.run_phase("active")
        self.assertEqual(result, "DTB_Overlays_Active fail", output)
        self.assertIn("did not reboot", output)
        self.assertEqual(self.variable.read_bytes(), b"\x07\x00\x00\x00el2kvm")
        self.assertEqual(self.run_phase("restore")[1], "DTB_Overlays_Restore pass")

    def test_active_fails_when_the_token_selected_no_other_device_tree(self):
        self.variable.write_bytes(b"\x07\x00\x00\x00el2kvm")
        self.run_phase("select")
        # Same model, same node set: UEFI booted the default configuration again.
        self.reboot(2, tgu=False)
        output, result = self.run_phase("active")
        self.assertEqual(result, "DTB_Overlays_Active fail", output)
        self.assertIn("UEFI selected no other FIT configuration for 'staging'", output)
        self.assertEqual(self.variable.read_bytes(), b"\x07\x00\x00\x00el2kvm")

    def test_a_value_that_already_carries_the_token_needs_no_other_device_tree(self):
        # The unit already boots the staging configuration, with its qcom,tgu nodes.
        self.variable.write_bytes(b"\x07\x00\x00\x00staging,el2kvm")
        self.tgu(True)
        self.run_phase("select")
        self.reboot(2, tgu=True)
        output, result = self.run_phase("active")
        self.assertEqual(result, "DTB_Overlays_Active pass", output)
        self.assertIn("already carried 'staging' before select", output)
        self.assertEqual(self.variable.read_bytes(), b"\x07\x00\x00\x00staging,el2kvm")
        # Without the nodes the token adds, the configuration did not boot.
        self.reboot(3, tgu=False)
        self.run_phase("select")
        self.reboot(4, tgu=False)
        output, result = self.run_phase("active")
        self.assertEqual(result, "DTB_Overlays_Active fail", output)
        self.assertIn("no node of this boot has compatible 'qcom,tgu'", output)

    def test_active_needs_the_nodes_the_token_adds(self):
        self.variable.write_bytes(b"\x07\x00\x00\x00el2kvm")
        self.run_phase("select")
        # A node set that changed for another reason (a late runtime node) is not the selected boot.
        self.reboot(2, tgu=False)
        (self.dt / "soc@0" / "pcie@1c00000").mkdir()
        output, result = self.run_phase("active")
        self.assertEqual(result, "DTB_Overlays_Active fail", output)
        self.assertIn("no node of this boot has compatible 'qcom,tgu'", output)
        self.assertEqual(self.variable.read_bytes(), b"\x07\x00\x00\x00el2kvm")

    def test_active_fails_when_the_default_boot_had_the_nodes_already(self):
        self.variable.write_bytes(b"\x07\x00\x00\x00el2kvm")
        self.tgu(True, node="tgu@10b0f000")
        output, _ = self.run_phase("select")
        self.assertIn("nodes with compatible 'qcom,tgu' before select: 1", output)
        self.reboot(2, tgu=True)
        output, result = self.run_phase("active")
        self.assertEqual(result, "DTB_Overlays_Active fail", output)
        self.assertIn("the boot before select already had 1 nodes with compatible 'qcom,tgu'", output)

    def test_a_refused_reboot_is_forced_and_logged(self):
        self.variable.write_bytes(b"\x07\x00\x00\x00el2kvm")
        for name in ("systemctl", "reboot"):
            (self.bin / name).write_text("#!/bin/sh\nexit 1\n", encoding="utf-8")
        output, result = self.run_phase("select")
        self.assertEqual(result, "DTB_Overlays_Select pass", output)
        console = self.console.read_text(encoding="utf-8")
        for line in ("run: systemctl reboot", "systemctl reboot exited 1", "run: reboot", "reboot exited 1",
                     f"run: echo b >{self.sysrq}"):
            self.assertIn(line, console)

    def test_check_fails_when_the_selected_device_tree_is_still_booted(self):
        self.variable.write_bytes(b"\x07\x00\x00\x00el2kvm")
        self.run_phase("select")
        self.reboot(2, tgu=True)
        self.run_phase("active")
        self.run_phase("restore")
        self.reboot(3, tgu=True)
        output, result = self.run_phase("check")
        self.assertEqual(result, "DTB_Overlays_Check fail", output)
        self.assertIn("this boot has 1 nodes with compatible 'qcom,tgu', not the 0 booted before select", output)
        self.assertIn("only in this boot: " + str(self.dt / "soc@0" / "tgu@10b0e000"), output)

    def test_check_passes_when_only_an_unrelated_node_differs(self):
        self.variable.write_bytes(b"\x07\x00\x00\x00el2kvm")
        self.run_phase("select")
        self.reboot(2, tgu=True)
        self.run_phase("active")
        self.reboot(3, tgu=False)
        self.run_phase("restore")
        # The default configuration again, with one runtime node the first boot lacked.
        self.reboot(4, tgu=False)
        (self.dt / "soc@0" / "pcie@1c00000").mkdir()
        output, result = self.run_phase("check")
        self.assertEqual(result, "DTB_Overlays_Check pass", output)
        self.assertIn("only in this boot: " + str(self.dt / "soc@0" / "pcie@1c00000"), output)
        self.assertIn("warning: the node set", output)
        self.assertIn("0 nodes with 'qcom,tgu' as before the select phase", output)

    def test_a_value_that_carries_the_token_is_left_unchanged(self):
        self.variable.write_bytes(b"\x07\x00\x00\x00el2kvm,staging")
        output, result = self.run_phase("select")
        self.assertEqual(result, "DTB_Overlays_Select pass", output)
        self.assertIn("already carries 'staging', left unchanged", output)
        self.assertEqual(self.variable.read_bytes(), b"\x07\x00\x00\x00el2kvm,staging")
        # A longer token that only contains the requested one is not a match.
        self.variable.write_bytes(b"\x07\x00\x00\x00nostaging")
        self.run_phase("select")
        self.assertEqual(self.variable.read_bytes(), b"\x07\x00\x00\x00staging,nostaging")

    def test_check_rewrites_a_value_left_changed(self):
        self.variable.write_bytes(b"\x07\x00\x00\x00el2kvm")
        self.run_phase("select")
        output, result = self.run_phase("check")
        self.assertEqual(result, "DTB_Overlays_Check fail", output)
        self.assertEqual(self.variable.read_bytes(), b"\x07\x00\x00\x00el2kvm")

    def test_absent_or_binary_variable_is_never_written(self):
        output, result = self.run_phase("select")
        self.assertEqual(result, "DTB_Overlays_Select fail", output)
        self.assertIn("absent on this unit", output)
        self.assertEqual(self.run_phase("restore")[1], "DTB_Overlays_Restore pass")
        self.variable.write_bytes(b"\x07\x00\x00\x00\x01\x02")
        output, result = self.run_phase("select")
        self.assertEqual(result, "DTB_Overlays_Select fail", output)
        self.assertEqual(self.variable.read_bytes(), b"\x07\x00\x00\x00\x01\x02")

    def test_a_nul_terminated_value_is_restored_byte_for_byte(self):
        self.variable.write_bytes(b"\x07\x00\x00\x00el2kvm\x00")
        output, result = self.run_phase("select")
        self.assertEqual(result, "DTB_Overlays_Select pass", output)
        # The requested value keeps the original's trailing NUL.
        self.assertEqual(self.variable.read_bytes(), b"\x07\x00\x00\x00staging,el2kvm\x00")
        self.reboot(2, tgu=True)
        output, result = self.run_phase("active")
        self.assertEqual(result, "DTB_Overlays_Active pass", output)
        self.assertEqual(self.variable.read_bytes(), b"\x07\x00\x00\x00el2kvm\x00")
        # A value whose text matches but whose NUL was lost is written again.
        self.variable.write_bytes(b"\x07\x00\x00\x00el2kvm")
        self.reboot(3, tgu=False)
        output, result = self.run_phase("restore")
        self.assertEqual(result, "DTB_Overlays_Restore pass", output)
        self.assertEqual(self.variable.read_bytes(), b"\x07\x00\x00\x00el2kvm\x00")
        self.reboot(4, tgu=False)
        output, result = self.run_phase("check")
        self.assertEqual(result, "DTB_Overlays_Check pass", output)
        self.assertIn("payload bytes '101 108 50 107 118 109 0'", output)

    def test_check_fails_when_a_text_match_lost_the_nul(self):
        self.variable.write_bytes(b"\x07\x00\x00\x00el2kvm\x00")
        self.run_phase("select")
        self.reboot(2, tgu=True)
        self.run_phase("active")
        self.run_phase("restore")
        self.variable.write_bytes(b"\x07\x00\x00\x00el2kvm")
        self.reboot(3, tgu=False)
        output, result = self.run_phase("check")
        self.assertEqual(result, "DTB_Overlays_Check fail", output)
        self.assertIn("payload bytes '101 108 50 107 118 109'", output)
        self.assertEqual(self.variable.read_bytes(), b"\x07\x00\x00\x00el2kvm\x00")

    def test_check_fails_on_the_boot_of_the_restore_phase(self):
        self.variable.write_bytes(b"\x07\x00\x00\x00el2kvm")
        self.run_phase("select")
        self.reboot(2, tgu=True)
        self.run_phase("active")
        self.reboot(3, tgu=False)
        self.run_phase("restore")
        output, result = self.run_phase("check")
        self.assertEqual(result, "DTB_Overlays_Check fail", output)
        self.assertIn("did not reboot after the restore phase (same boot_id boot-3)", output)
        self.reboot(4, tgu=False)
        self.assertEqual(self.run_phase("check")[1], "DTB_Overlays_Check pass")

    def test_restore_without_recorded_state_fails(self):
        self.variable.write_bytes(b"\x07\x00\x00\x00staging,el2kvm")
        output, result = self.run_phase("restore")
        self.assertEqual(result, "DTB_Overlays_Restore fail", output)
        self.assertEqual(self.variable.read_bytes(), b"\x07\x00\x00\x00staging,el2kvm")


class DtbOverlayResultTests(unittest.TestCase):
    def collect(self, suites, order, device="lemans-evk-01"):
        key = "0123abcd"
        names = [f"dtb-overlays-{key}-{phase}" for phase in ("select", "active", "restore", "check")]
        inline = [preparation.dtb_overlay_result_definition(
            {"name": name, "path": f"inline/{name}.yaml", "from": "inline",
             "expected": [preparation.DTB_OVERLAY_PHASES[name.rsplit("-", 1)[1]][0]]}) for name in names]
        definitions = inline[:2] + [dict(name="pr-Example-abc12345", path=DEFINITION, coverage="PR addition",
                                         expected=[])] + inline[2:]
        actions = [{"deploy": {}}, {"boot": {}}, {"boot": {}}] + [
            {"boot": {}} if name is None else {"test": {"definitions": [{"name": name}]}} for name in order]
        listing = [{"id": index, "name": name} for index, name in enumerate(suites)]
        api = Mock()
        api.pages.side_effect = lambda path, **kwargs: (
            listing if path.endswith("/suites/") else
            suites[listing[int(path.rstrip("/").split("/")[-2])]["name"]])
        job = dict(id=9, state="Finished", health="Incomplete", actual_device=device,
                   definition=yaml.safe_dump({"actions": actions}))
        entry = dict(target="fixture-board", group="pre-merge-basic-pr-Example-abc12345", definitions=definitions)
        return names, {row["name"]: row for row in controller.collect_results(api, job, entry)[0]}

    def test_a_job_that_ends_after_select_names_the_unit(self):
        names = [f"dtb-overlays-0123abcd-{phase}" for phase in ("select", "active", "restore", "check")]
        order = [names[0], None, names[1], "pr-Example-abc12345", None, names[2], None, names[3]]
        suites = {"lava": [lava_case("lava-test-shell", "fail", level="4.1")],
                  f"3_{names[0]}": [lava_case("DTB_Overlays_Select", "pass")]}
        names, rows = self.collect(suites, order)
        self.assertEqual(rows[names[3]]["errors"][-1],
                         "The board did not reboot after DTB_Overlays_Select or did not reach the login: "
                         "lemans-evk-01 may keep the selected VendorDtbOverlays value, write back the original "
                         "value the select phase printed")
        # After the active phase the value is written back already: only a confirmation is asked for.
        suites[f"4_{names[1]}"] = [lava_case("DTB_Overlays_Active", "pass")]
        names, rows = self.collect(suites, order)
        self.assertIn("DTB_Overlays_Check did not pass: confirm that VendorDtbOverlays on lemans-evk-01",
                      rows[names[3]]["errors"][-1])

    def test_a_result_not_taken_on_the_selected_dtb_says_so(self):
        names = [f"dtb-overlays-0123abcd-{phase}" for phase in ("select", "active", "restore", "check")]
        order = [names[0], None, names[1], "pr-Example-abc12345", None, names[2], None, names[3]]
        passed = {f"3_{names[0]}": [lava_case("DTB_Overlays_Select", "pass")],
                  f"4_{names[1]}": [lava_case("DTB_Overlays_Active", "pass")],
                  "5_pr-Example-abc12345": [lava_case("Example", "pass")],
                  f"6_{names[2]}": [lava_case("DTB_Overlays_Restore", "pass")],
                  f"7_{names[3]}": [lava_case("DTB_Overlays_Check", "pass")]}
        names, rows = self.collect(dict(passed, lava=[]), order)
        self.assertEqual(rows["pr-Example-abc12345"]["errors"], [])
        for failed, result in ((0, "DTB_Overlays_Select"), (1, "DTB_Overlays_Active")):
            suites = dict(passed, lava=[])
            suites[f"{failed + 3}_{names[failed]}"] = [lava_case(result, "fail")]
            names, rows = self.collect(suites, order)
            self.assertEqual(rows["pr-Example-abc12345"]["errors"],
                             [f"Not run on the requested DTB: {result} did not pass, so this result comes from "
                              "the board's default device tree (see the [dtb_overlays] lines of that phase)"])
            self.assertEqual(rows["pr-Example-abc12345"]["counts"], {"pass": 1})
        # A test that never ran keeps its own missing-result errors only.
        suites = {"lava": [], f"3_{names[0]}": [lava_case("DTB_Overlays_Select", "pass")]}
        names, rows = self.collect(suites, order)
        self.assertEqual(rows["pr-Example-abc12345"]["errors"], ["No results", "No executed PASS/FAIL validation"])

    def test_a_timed_out_test_is_reported_and_the_restore_still_counts(self):
        key = "0123abcd"
        names = [f"dtb-overlays-{key}-{phase}" for phase in ("select", "active", "restore", "check")]
        inline = [preparation.dtb_overlay_result_definition(
            {"name": name, "path": f"inline/{name}.yaml", "from": "inline",
             "expected": [preparation.DTB_OVERLAY_PHASES[name.rsplit("-", 1)[1]][0]]}) for name in names]
        definitions = inline[:2] + [dict(name="pr-Example-abc12345", path=DEFINITION, coverage="PR addition",
                                         expected=[])] + inline[2:]
        order = [names[0], None, names[1], "pr-Example-abc12345", None, names[2], None, names[3]]
        actions = [{"deploy": {}}, {"boot": {}}, {"boot": {}}] + [
            {"boot": {}} if name is None else {"test": {"definitions": [{"name": name}]}} for name in order]
        suites = {"lava": [lava_case("lava-test-shell", "fail", level="4.1"),  # select: the reboot ended it
                           lava_case("lava-test-shell", "fail", level="7.1"),  # the selected test timed out
                           lava_case("lava-test-shell", "fail", level="9.1")],  # restore: the reboot ended it
                  f"3_{names[0]}": [lava_case("DTB_Overlays_Select", "pass")],
                  f"4_{names[1]}": [lava_case("DTB_Overlays_Active", "pass")],
                  f"6_{names[2]}": [lava_case("DTB_Overlays_Restore", "pass")],
                  f"7_{names[3]}": [lava_case("DTB_Overlays_Check", "pass")]}
        listing = [{"id": index, "name": name} for index, name in enumerate(suites)]
        api = Mock()
        api.pages.side_effect = lambda path, **kwargs: (
            listing if path.endswith("/suites/") else
            suites[listing[int(path.rstrip("/").split("/")[-2])]["name"]])
        job = dict(id=9, state="Finished", health="Complete", definition=yaml.safe_dump({"actions": actions}))
        entry = dict(target="fixture-board", group="pre-merge-basic-pr-Example-abc12345", definitions=definitions)
        rows = {row["name"]: row for row in controller.collect_results(api, job, entry)[0]}
        for name in names:
            self.assertEqual(rows[name]["errors"], [], name)
            self.assertEqual(rows[name]["coverage"], "Setup")
        self.assertEqual(rows[names[2]]["counts"], {"pass": 1})
        self.assertEqual(rows[names[3]]["counts"], {"pass": 1})
        # The test's own timeout stays visible; the reboots that end select and restore do not.
        self.assertEqual(rows["pr-Example-abc12345"]["errors"],
                         ["No results", "No executed PASS/FAIL validation"])
        self.assertEqual(rows["Deploy/boot/execution"]["errors"], ["Finished/Complete", "lava-test-shell"])


class SuiteReferenceTests(unittest.TestCase):
    def test_other_suite_paths_named_by_a_suite_are_recorded(self):
        with tempfile.TemporaryDirectory() as folder:
            source = Path(folder)
            files = {
                "Runner/suites/Kernel/KPI/KPI.yaml": "run:\n  steps:\n    - cd Runner/suites/Kernel/KPI\n",
                "Runner/suites/Kernel/KPI/run.sh": (
                    '. "$SCRIPT_DIR/../../../init_env"\n'
                    'python3 "$SCRIPT_DIR/../Base/client.py"\n'
                    '"$SCRIPT_DIR/../Base/run.sh" > "$SCRIPT_DIR/../Base/logs_Base/iter_1"\n'
                    'CONFIG=${CONFIG:-$TOOLS/../suites/Multimedia/Video/Runner/$case_name}\n'
                    'ls "$SCRIPT_DIR/../../testdata" "$SCRIPT_DIR/../KPI/self" "$SCRIPT_DIR/.."\n'),
                "Runner/suites/Kernel/KPI/README.md": "See ../Other/README.md.\n",
                "Runner/suites/Kernel/Base/client.py": "",
                "Runner/suites/Kernel/Base/run.sh": "",
                "Runner/suites/Multimedia/Video/Runner/case.json": "",
            }
            for name, text in files.items():
                (source / name).parent.mkdir(parents=True, exist_ok=True)
                (source / name).write_text(text, encoding="utf-8")
            self.assertEqual(preparation.suite_references(source, "Runner/suites/Kernel/KPI/KPI.yaml"), [
                "Runner/suites/Kernel/Base", "Runner/suites/Kernel/Other", "Runner/suites/Multimedia/Video/Runner",
                "Runner/suites/testdata"])
            self.assertEqual(preparation.suite_references(source, "Runner/suites/Kernel/Base/Base.yaml"), [])
            # A shared helper in the area directory stands for itself, and a
            # file in a suite subdirectory resolves from its own directory.
            files = {
                "Runner/suites/Multimedia/Camera/camera_common.sh": "",
                "Runner/suites/Multimedia/Camera/Foo/Foo.yaml": "",
                "Runner/suites/Multimedia/Camera/Foo/run.sh": '. "$SCRIPT_DIR/../camera_common.sh"\n',
                "Runner/suites/Multimedia/Camera/Foo/profiles/p.sh": '. "$HERE/../../Bar/lib.sh"\n. ../own.sh\n',
                "Runner/suites/Multimedia/Camera/Foo/own.sh": "",
                "Runner/suites/Multimedia/Camera/Foo/README.md": "See [the area](../README.md).\n",
                "Runner/suites/Multimedia/Camera/README.md": "",
                "Runner/suites/Multimedia/Camera/Bar/lib.sh": "",
            }
            for name, text in files.items():
                (source / name).parent.mkdir(parents=True, exist_ok=True)
                (source / name).write_text(text, encoding="utf-8")
            self.assertEqual(preparation.suite_references(source, "Runner/suites/Multimedia/Camera/Foo/Foo.yaml"),
                             ["Runner/suites/Multimedia/Camera/Bar", "Runner/suites/Multimedia/Camera/camera_common.sh"])
            # A suite directory too large to read stands for the area above it.
            data = source / "Runner/suites/Multimedia/Camera/Foo/data"
            data.mkdir()
            for index in range(preparation.SUITE_REFERENCE_FILES):
                (data / f"f{index:04}.bin").write_bytes(b"")
            self.assertEqual(preparation.suite_references(source, "Runner/suites/Multimedia/Camera/Foo/Foo.yaml"),
                             ["Runner/suites/Multimedia/Camera"])
            self.assertEqual(preparation.suite_references(source, "Runner/suites/Kernel/Absent/Absent.yaml"), [])


PRE_SUITE = "Runner/suites/Kernel/Baseport/Pre_Suspend_Check"
PRE_YAML = f"{PRE_SUITE}/Pre_Suspend_Check.yaml"
RESUME_SUITE = "Runner/suites/Kernel/Baseport/Resume_Check"
RESUME_YAML = f"{RESUME_SUITE}/Resume_Check.yaml"


def suspend_documents(suffix=(True, True)):
    """The pair's YAMLs from this revision, optionally declaring the result suffix param."""
    documents = {path: yaml.safe_load((ROOT / path).read_text(encoding="utf-8")) for path in (PRE_YAML, RESUME_YAML)}
    for path, declare in zip((PRE_YAML, RESUME_YAML), suffix):
        document, stem = documents[path], Path(path).stem
        if declare:
            document["params"]["SUSPEND_RES_SUFFIX"] = ""
            document["run"]["steps"][-1] = (
                f"$REPO_PATH/Runner/utils/send-to-lava.sh {stem}.res --strict --expected-testcase-id "
                f"\"{stem}${{SUSPEND_MODE:+_${{SUSPEND_MODE}}}}${{SUSPEND_RES_SUFFIX:+_${{SUSPEND_RES_SUFFIX}}}}\"")
        else:
            document["params"].pop("SUSPEND_RES_SUFFIX", None)
    return documents | {DEFINITION: {"metadata": {"name": "Example"}, "run": {"steps": ["./run.sh"]}}}


class SuspendPairTests(unittest.TestCase):
    def setUp(self):
        config = json.loads((ROOT / ".github/ci/lava-pr-validation.json").read_text(encoding="utf-8"))
        self.config = {"groups": ["pre-merge-basic", "pre-merge-audio"], "addition_minutes": 20,
                       "passive_definitions": [], "suspend_pairs": config["suspend_pairs"],
                       "associations": config["associations"]}
        self.by_suite = {PRE_SUITE: [PRE_YAML], RESUME_SUITE: [RESUME_YAML], SUITE: [DEFINITION]}

    def append(self, affected, documents=None, selections=None, suspend_modes=None, jobs=None, excluded=()):
        jobs = template_jobs() if jobs is None else jobs
        manifest = preparation.append_tests(jobs, affected, documents or suspend_documents(), self.by_suite,
                                            selections or {}, self.config, SOURCE_URL, include_meta_qcom=False,
                                            excluded_definitions=excluded, suspend_modes=suspend_modes)
        return jobs, manifest

    @staticmethod
    def layout(job):
        """One label per action: the action kind, the definition or interactive step, or the command."""
        labels = []
        for action in job["actions"]:
            kind, body = next(iter(action.items()))
            if kind == "test" and "definitions" in body:
                labels.append("definition " + Path(body["definitions"][0]["path"]).stem)
            elif kind == "test":
                labels.append("interactive " + "+".join(step["name"] for step in body["interactive"]))
            elif kind == "command":
                labels.append("command " + body["name"])
            else:
                labels.append(kind)
        return labels

    def assert_cycle(self, job, mode, wake, suffix):
        definitions = [item for action in job["actions"] for item in action.get("test", {}).get("definitions", [])]
        pre = next(item for item in definitions if item["path"] == PRE_YAML and item["params"]["SUSPEND_MODE"] == mode
                   and item["params"].get("SUSPEND_RES_SUFFIX", wake) == wake)
        resume = next(item for item in definitions if item["path"] == RESUME_YAML and
                      item["params"]["SUSPEND_MODE"] == mode and item["params"].get("SUSPEND_RES_SUFFIX", wake) == wake)
        # Both halves read and write one state file and name their results alike.
        self.assertEqual(pre["params"]["STATE_FILE"], f"/tmp/pre-suspend-state-{wake}-{mode}.txt")
        self.assertEqual(resume["params"]["STATE_FILE"], pre["params"]["STATE_FILE"])
        tail = f"_{mode}" + (f"_{wake}" if suffix else "")
        self.assertEqual(pre["expected"], ["Pre_Suspend_Check" + tail])
        self.assertEqual(resume["expected"], ["Resume_Check" + tail])
        self.assertEqual(pre["params"].get("SUSPEND_RES_SUFFIX"), wake if suffix else None)
        self.assertEqual(resume["params"].get("SUSPEND_RES_SUFFIX"), wake if suffix else None)
        return pre, resume

    def test_a_pre_only_change_runs_the_whole_pair_in_one_fresh_job(self):
        jobs, manifest = self.append({PRE_SUITE: {f"{PRE_SUITE}/run.sh"}})
        self.assertEqual(len(jobs), 1)
        (group, job), = jobs.items()
        self.assertTrue(group.startswith("pre-merge-basic-pr-suspend-pair-"))
        self.assertEqual(self.layout(job), [
            "deploy", "boot", "boot", "definition Pre_Suspend_Check",
            "interactive suspend-rtc-default", "interactive resume-rtc-default+shell-rtc-default",
            "definition Resume_Check"])
        pre, resume = self.assert_cycle(job, "default", "rtc", True)
        self.assertEqual(set(pre["params"]), {"STATE_FILE", "SUSPEND_MODE", "SUSPEND_RES_SUFFIX"})
        self.assertEqual(set(resume["params"]), {"STATE_FILE", "SUSPEND_MODE", "SUSPEND_RES_SUFFIX"})
        self.assertEqual(pre["repository"], SOURCE_URL)
        suspend, resumed = job["actions"][4]["test"], job["actions"][5]["test"]
        (step,) = suspend["interactive"]
        self.assertEqual(step["prompts"], ["PM: suspend entry"])
        (entry,) = step["script"]
        command = entry["command"]
        for fragment in ("sleep 5", "sync", "for A in /sys/class/rtc/rtc*/wakealarm", "echo 0 > $W",
                         "echo +30 > $W", "echo 7 > /proc/sys/kernel/printk", "echo mem 2>&1 > /sys/power/state",
                         "echo $level > /proc/sys/kernel/printk"):
            self.assertIn(fragment, command)
        # The kernel default mode keeps mem_sleep as it is.
        self.assertNotIn("mem_sleep", command)
        self.assertTrue(command.index("sync") < command.index("wakealarm") < command.index("/sys/power/state"))
        self.assertEqual(command[-1], "&")
        # The markers cannot match the echoed command.
        for marker in ("lava-resumed-3", "lava-suspend-failed-3", "lava-suspend-ended-3", "lava-rtc-unavailable-3",
                       "PM: suspend entry"):
            self.assertNotIn(marker, command)
        subprocess.run(["sh", "-n", "-c", command], check=True)
        # Only the RTC precondition ends the job; a failed suspend is recorded
        # and the job goes on to Resume_Check, which reports it.
        self.assertEqual([(failure["message"], failure.get("exception")) for failure in entry["failures"]],
                         [("lava-rtc-unavailable-3", "TestError"), ("lava-suspend-failed-3", None)])
        self.assertEqual(entry["failures"][0]["error"], "no settable RTC wake alarm in /sys/class/rtc")
        self.assertIs(entry["wait_for_prompt"], False)
        returned, shell = resumed["interactive"]
        self.assertEqual(returned["prompts"], ["lava-resumed-3"])
        self.assertIsNone(returned["script"][0]["command"])
        self.assertEqual(returned["script"][0]["failures"],
                         [{"message": "lava-suspend-failed-3"}, {"message": "lava-suspend-ended-3"}])
        self.assertIs(returned["script"][0]["wait_for_prompt"], False)
        self.assertEqual([pre["lava-signal"], resume["lava-signal"]], ["kmsg", "kmsg"])
        self.assertEqual(shell["prompts"], ["root@fixture", preparation.SHELL_PROMPT_FALLBACK])
        self.assertEqual(shell["script"][0]["command"], "")
        self.assertEqual([suspend["timeout"], resumed["timeout"]], [{"minutes": 1}, {"minutes": 3}])
        self.assertEqual(job["actions"][3]["test"]["timeout"], {"minutes": 5})
        # Template 60, two definitions of 5, entry 1 and the 30 s alarm with the resume 3.
        self.assertEqual(job["timeouts"]["job"]["minutes"], 60 + 5 + 1 + 3 + 5)
        self.assertEqual([(row["suite"], row["disposition"]) for row in manifest],
                         [(PRE_SUITE, "added with suspend cycle"), (RESUME_SUITE, "added with suspend cycle")])
        self.assertEqual(manifest[0]["definitions"], [pre["name"]])
        self.assertEqual(manifest[1]["definitions"], [resume["name"]])
        self.assertEqual({row["execution_group"] for row in manifest}, {group})

    def test_a_resume_only_change_or_selection_runs_the_same_pair(self):
        reference, _ = self.append({PRE_SUITE: {f"{PRE_SUITE}/run.sh"}})
        for affected in ({RESUME_SUITE: {f"{RESUME_SUITE}/run.sh"}}, {RESUME_SUITE: {RESUME_YAML}},
                         {PRE_SUITE: {PRE_YAML}, RESUME_SUITE: {RESUME_YAML}}):
            with self.subTest(affected=affected):
                jobs, manifest = self.append(affected)
                self.assertEqual(jobs, reference)
                self.assertEqual([row["suite"] for row in manifest], [PRE_SUITE, RESUME_SUITE])

    def test_the_shared_helper_selects_both_halves(self):
        owners = sorted([PRE_SUITE, RESUME_SUITE, SUITE], key=len, reverse=True)
        selected = preparation.affected_suites([{"path": "Runner/utils/lib_suspend.sh"}], owners, self.config)
        self.assertEqual(set(selected), {PRE_SUITE, RESUME_SUITE})

    def test_without_the_suffix_param_the_results_carry_the_mode_only(self):
        jobs, _ = self.append({PRE_SUITE: {PRE_YAML}}, documents=suspend_documents((False, False)))
        self.assert_cycle(next(iter(jobs.values())), "default", "rtc", False)
        for suffix in ((True, False), (False, True)):
            with self.subTest(suffix=suffix), self.assertRaisesRegex(ValueError, "must declare SUSPEND_RES_SUFFIX"):
                self.append({PRE_SUITE: {PRE_YAML}}, documents=suspend_documents(suffix))

    def test_explicit_modes_run_one_cycle_each_in_order(self):
        selection = {RESUME_SUITE: {"cycles": [{"mode": "s2idle"}, {"mode": "deep", "wake": "rtc"}],
                                    "params": {"BASELINE_FAIL": "0"}},
                     PRE_SUITE: {"params": {"SLEEP_MODE": "mem"}, "tags": ["rtc-wake"]}}
        jobs, manifest = self.append({PRE_SUITE: {PRE_YAML}, RESUME_SUITE: {"explicit maintainer selection"}},
                                     selections=selection)
        (job,) = jobs.values()
        self.assertEqual(self.layout(job)[3:], [
            "definition Pre_Suspend_Check", "interactive suspend-rtc-s2idle",
            "interactive resume-rtc-s2idle+shell-rtc-s2idle", "definition Resume_Check",
            "definition Pre_Suspend_Check", "interactive suspend-rtc-deep",
            "interactive resume-rtc-deep+shell-rtc-deep", "definition Resume_Check"])
        for mode in ("s2idle", "deep"):
            pre, resume = self.assert_cycle(job, mode, "rtc", True)
            self.assertEqual(pre["params"]["SLEEP_MODE"], "mem")
            self.assertEqual(resume["params"]["BASELINE_FAIL"], "0")
            self.assertNotIn("SLEEP_MODE", resume["params"])
        entry = job["actions"][4]["test"]["interactive"][0]["script"][0]
        self.assertIn("grep -qw s2idle /sys/power/mem_sleep", entry["command"])
        self.assertIn("echo s2idle > /sys/power/mem_sleep && err=$(echo mem 2>&1 > /sys/power/state)", entry["command"])
        self.assertEqual(entry["failures"][0], {"message": "lava-suspend-unsupported-3", "exception": "TestError",
                                                "error": "s2idle not in /sys/power/mem_sleep"})
        subprocess.run(["sh", "-n", "-c", entry["command"]], check=True)
        self.assertEqual(job["tags"], ["rtc-wake"])
        self.assertEqual(job["timeouts"]["job"]["minutes"], 60 + 2 * (5 + 1 + 3 + 5))
        self.assertEqual([len(row["definitions"]) for row in manifest], [2, 2])
        names = [item["name"] for action in job["actions"] for item in action.get("test", {}).get("definitions", [])]
        self.assertEqual(len(set(names)), 4)

    def test_button_wake_only_where_the_template_offers_it(self):
        selection = {PRE_SUITE: {"cycles": [{"mode": "s2idle", "wake": "button"}, {"mode": "deep"}]}}
        output = io.StringIO()
        with redirect_stdout(output):
            jobs, manifest = self.append({PRE_SUITE: {PRE_YAML}}, selections=selection)
        self.assertIn("button-s2idle cycle not offered", output.getvalue())
        (job,) = jobs.values()
        self.assertEqual([label for label in self.layout(job) if label.startswith("interactive suspend")],
                         ["interactive suspend-rtc-deep"])
        self.assertEqual([row["disposition"].split(":")[0] for row in manifest],
                         ["excluded", "excluded", "added with suspend cycle", "added with suspend cycle"])
        with redirect_stdout(io.StringIO()):
            jobs, manifest = self.append({PRE_SUITE: {PRE_YAML}},
                                         selections={PRE_SUITE: {"cycles": [{"wake": "button"}]}})
        self.assertEqual(jobs, {})
        self.assertTrue(all(row["disposition"].startswith("excluded: button-default") for row in manifest))
        jobs, _ = self.append({PRE_SUITE: {PRE_YAML}}, selections=selection,
                              suspend_modes={"button": ["s2idle"], "rtc": ["deep"]})
        (job,) = jobs.values()
        self.assertEqual(self.layout(job)[3:9], [
            "definition Pre_Suspend_Check", "interactive suspend-button-s2idle",
            "command wait_resume", "command wake_up", "command wait_resume",
            "interactive resume-button-s2idle+shell-button-s2idle"])
        pre, _ = self.assert_cycle(job, "s2idle", "button", True)
        self.assertEqual(pre["params"]["INHIBIT_POWER_KEY"], "300")
        rtc_pre, _ = self.assert_cycle(job, "deep", "rtc", True)
        self.assertNotIn("INHIBIT_POWER_KEY", rtc_pre["params"])
        command = job["actions"][4]["test"]["interactive"][0]["script"][0]
        self.assertNotIn("wakealarm", command["command"])
        self.assertNotIn("lava-rtc-unavailable-3", [failure["message"] for failure in command["failures"]])
        self.assertEqual(job["actions"][8]["test"]["timeout"], {"minutes": 2})
        self.assertEqual(job["timeouts"]["job"]["minutes"], 60 + (5 + 1 + 6 + 2 + 5) + (5 + 1 + 3 + 5))

    def test_the_template_suspend_modes_decide_each_cycle(self):
        # No RTC wake (iq-x7181-evk in lava-test-plans PR #123): the configured
        # default cycle takes the first button mode, a selected RTC cycle is excluded.
        no_rtc = {"button": ["s2idle", "deep"]}
        jobs, manifest = self.append({PRE_SUITE: {PRE_YAML}}, suspend_modes=no_rtc)
        (job,) = jobs.values()
        self.assertEqual([label for label in self.layout(job) if label.startswith(("interactive suspend", "command"))],
                         ["interactive suspend-button-s2idle", "command wait_resume", "command wake_up",
                          "command wait_resume"])
        self.assert_cycle(job, "s2idle", "button", True)
        self.assertEqual([row["disposition"] for row in manifest], ["added with suspend cycle"] * 2)
        output = io.StringIO()
        with redirect_stdout(output):
            jobs, manifest = self.append({PRE_SUITE: {PRE_YAML}}, suspend_modes=no_rtc,
                                         selections={PRE_SUITE: {"cycles": [{"mode": "deep", "wake": "rtc"}]}})
        self.assertEqual(jobs, {})
        self.assertIn("rtc-deep cycle not offered: the device template declares no rtc wake", output.getvalue())
        self.assertTrue(all(row["disposition"].startswith("excluded: rtc-deep") for row in manifest))
        # An RTC list without the mode (rb3gen2-core-kit): s2idle is excluded,
        # the configured default cycle runs in the first listed mode.
        deep_only = {"button": ["s2idle", "deep"], "rtc": ["deep"]}
        jobs, _ = self.append({PRE_SUITE: {PRE_YAML}}, suspend_modes=deep_only)
        self.assert_cycle(next(iter(jobs.values())), "deep", "rtc", True)
        with redirect_stdout(io.StringIO()) as output:
            jobs, manifest = self.append({PRE_SUITE: {PRE_YAML}}, suspend_modes=deep_only, selections={
                PRE_SUITE: {"cycles": [{"mode": "s2idle"}, {"mode": "deep"}, {"mode": "default"}]}})
        self.assertIn("rtc-s2idle cycle not offered: the device template SUSPEND_MODES lists deep for rtc wake",
                      output.getvalue())
        self.assertIn("rtc-default cycle not offered", output.getvalue())
        (job,) = jobs.values()
        self.assertEqual([label for label in self.layout(job) if label.startswith("interactive suspend")],
                         ["interactive suspend-rtc-deep"])
        self.assertEqual([row["disposition"].split(":")[0] for row in manifest],
                         ["excluded"] * 4 + ["added with suspend cycle"] * 2)
        # No usable wake source at all: the pair is excluded with the reason.
        with redirect_stdout(io.StringIO()):
            jobs, manifest = self.append({PRE_SUITE: {PRE_YAML}}, suspend_modes={})
        self.assertEqual(jobs, {})
        self.assertTrue(all(row["disposition"].startswith("excluded: rtc-default cycle not offered")
                            for row in manifest))
        # Without SUSPEND_MODES the configured RTC cycle runs in the kernel default.
        jobs, _ = self.append({PRE_SUITE: {PRE_YAML}}, suspend_modes=None)
        self.assert_cycle(next(iter(jobs.values())), "default", "rtc", True)

    def test_a_failed_suspend_reaches_the_shell_with_its_markers(self):
        # Run the cycle's tail with a write that fails, as the target shell would.
        command = preparation.suspend_command("default", "rtc", 30)
        self.assertTrue(command.endswith(") &"))
        tail = command[command.index("err=$("):-len(") &")].replace("echo $level > /proc/sys/kernel/printk; ", "")
        self.assertNotIn("printk", tail)
        with tempfile.TemporaryDirectory() as folder:
            state = Path(folder) / "missing" / "state"
            result = subprocess.run(["sh", "-c", tail.replace("/sys/power/state", str(state))],
                                    capture_output=True, text=True)
        lines = result.stdout.splitlines()
        self.assertEqual(len(lines), 2, result.stdout)
        self.assertTrue(lines[0].startswith("lava-suspend-failed-3: status "), lines[0])
        self.assertIn(str(state), lines[0])
        self.assertEqual(lines[1], "lava-suspend-ended-3")
        # A successful write prints the resume marker only.
        with tempfile.TemporaryDirectory() as folder:
            state = Path(folder) / "state"
            result = subprocess.run(["sh", "-c", tail.replace("/sys/power/state", str(state))],
                                    check=True, capture_output=True, text=True)
            self.assertEqual(state.read_text(encoding="utf-8"), "mem\n")
        self.assertEqual(result.stdout, "lava-resumed-3\n")

    def test_the_rtc_wake_takes_the_first_writable_alarm(self):
        command = preparation.suspend_command("default", "rtc", 30)
        select = command[command.index("W=;"):command.index("; read level")]
        with tempfile.TemporaryDirectory() as folder:
            for rtc, name, alarm in (("rtc0", "rtc-efi", False), ("rtc1", "pm8xxx_rtc", True)):
                (Path(folder) / rtc).mkdir()
                (Path(folder) / rtc / "name").write_text(name + "\n", encoding="utf-8")
                if alarm:
                    (Path(folder) / rtc / "wakealarm").write_text("", encoding="utf-8")
            script = select.replace("/sys/class/rtc", folder)
            result = subprocess.run(["sh", "-c", script], check=True, capture_output=True, text=True)
            self.assertEqual((Path(folder) / "rtc1" / "wakealarm").read_text(encoding="utf-8"), "+30\n")
        self.assertEqual(result.stdout, f"suspend wake alarm: {folder}/rtc1/wakealarm (pm8xxx_rtc) +30 s\n")

    def test_an_explicit_mode_restores_the_selected_mem_sleep(self):
        command = preparation.suspend_command("deep", "rtc", 30)
        self.assertTrue(command.index("old=$(sed") < command.index("echo deep > /sys/power/mem_sleep") <
                        command.index("echo mem 2>&1 > /sys/power/state") <
                        command.index('[ -n "$old" ] && echo $old > /sys/power/mem_sleep') <
                        command.index("lava-resumed-"))
        subprocess.run(["sh", "-n", "-c", command], check=True)
        save = next(part for part in command.strip("() &").split("; ") if part.startswith("old=$(sed"))
        with tempfile.TemporaryDirectory() as folder:
            sleep = Path(folder) / "mem_sleep"
            sleep.write_text("[s2idle] deep\n", encoding="utf-8")
            script = save.replace("/sys/power/mem_sleep", str(sleep)) + '; printf %s "$old"'
            result = subprocess.run(["sh", "-c", script], check=True, capture_output=True, text=True)
        self.assertEqual(result.stdout, "s2idle")
        self.assertNotIn("old=", preparation.suspend_command("default", "rtc", 30))

    def test_a_selection_that_splits_the_pair_is_refused(self):
        other = f"{RESUME_SUITE}/Resume_Check_Only.yaml"
        documents = suspend_documents()
        documents[other] = deepcopy(documents[RESUME_YAML])
        self.by_suite[RESUME_SUITE] = [RESUME_YAML, other]
        for selections, affected, message in (
                ({RESUME_SUITE: [{"path": RESUME_YAML, "group": "pre-merge-basic"}]}, {}, "must be one object"),
                ({RESUME_SUITE: {"path": other, "group": "pre-merge-basic"}}, {}, "would run one half"),
                ({}, {RESUME_SUITE: {other}}, "would run one half"),
                ({RESUME_SUITE: {"fresh_boot": False}}, {}, "always runs in its own fresh_boot job"),
                ({RESUME_SUITE: {"params": {"STATE_FILE": "/tmp/x"}}}, {}, "cannot set STATE_FILE"),
                ({PRE_SUITE: {"params": {"SUSPEND_MODE": "deep"}}}, {}, "cannot set SUSPEND_MODE"),
                ({PRE_SUITE: {"expected": ["Pre_Suspend_Check"]}}, {}, "cannot set expected"),
                ({PRE_SUITE: {"group": "pre-merge-audio"}}, {}, "runs in pre-merge-basic"),
                ({PRE_SUITE: {"cycles": [{"mode": "deep"}]}, RESUME_SUITE: {"cycles": [{"mode": "s2idle"}]}}, {},
                 "disagree on cycles"),
                ({PRE_SUITE: {"cycles": [{"mode": "deep"}, {"mode": "deep"}]}}, {}, "repeat a mode and wake"),
                ({PRE_SUITE: {"cycles": [{"mode": "mem"}]}}, {}, "mode must be one of"),
                ({PRE_SUITE: {"cycles": [{"wake": "usb"}]}}, {}, "wake must be one of"),
                ({PRE_SUITE: {"cycles": []}}, {}, "list of 1..8"),
                ({PRE_SUITE: {"params": {"UNKNOWN": "1"}}}, {}, "Unknown YAML parameters"),
        ):
            with self.subTest(message=message, selections=selections), self.assertRaisesRegex(ValueError, message):
                self.append(affected or {suite: {"explicit maintainer selection"} for suite in selections},
                            documents=documents, selections=selections)
        with self.assertRaisesRegex(ValueError, r"repeat a mode: .*\(the suite YAMLs declare no SUSPEND_RES_SUFFIX\)"):
            self.append({PRE_SUITE: {PRE_YAML}}, documents=suspend_documents((False, False)),
                        selections={PRE_SUITE: {"cycles": [{"mode": "deep"}, {"mode": "deep", "wake": "button"}]}},
                        suspend_modes={"button": ["deep"], "rtc": ["deep"]})

    def test_a_template_exclusion_or_missing_half_is_reported(self):
        jobs, manifest = self.append({PRE_SUITE: {PRE_YAML}}, jobs={})
        self.assertEqual([row["disposition"] for row in manifest], ["excluded by target template"] * 2)
        documents = suspend_documents()
        del documents[RESUME_YAML]
        with self.assertRaisesRegex(ValueError, "Resume_Check.yaml is missing"):
            self.append({PRE_SUITE: {PRE_YAML}}, documents=documents)

    def test_other_suites_keep_their_layout_next_to_the_pair(self):
        jobs, manifest = self.append({PRE_SUITE: {PRE_YAML}, SUITE: {f"{SUITE}/run.sh"}})
        self.assertEqual(sorted(jobs)[0], "pre-merge-basic")
        self.assertEqual(self.layout(jobs["pre-merge-basic"]), ["deploy", "boot", "boot", "definition Example"])
        self.assertEqual(manifest[-1]["disposition"], "selected from baseline")

    def test_result_ids_follow_the_shell_expansion(self):
        word = "Resume_Check${SUSPEND_MODE:+_${SUSPEND_MODE}}${SUSPEND_RES_SUFFIX:+_${SUSPEND_RES_SUFFIX}}"
        for params, expected in (({}, "Resume_Check"), ({"SUSPEND_MODE": "deep"}, "Resume_Check_deep"),
                                 ({"SUSPEND_MODE": "deep", "SUSPEND_RES_SUFFIX": "rtc"}, "Resume_Check_deep_rtc"),
                                 ({"SUSPEND_RES_SUFFIX": "rtc"}, "Resume_Check_rtc")):
            self.assertEqual(preparation.expand_result_id(word, params), expected)
        for word in ("X${A:-b}", "X$(id)"):
            with self.subTest(word=word), self.assertRaisesRegex(ValueError, "Cannot derive"):
                preparation.expand_result_id(word, {"A": "1"})
        with self.assertRaisesRegex(ValueError, "expected-testcase-id"):
            preparation.strict_result_id({"run": {"steps": ["./run.sh"]}}, {}, "x.yaml")

    def test_invalid_pair_declarations_are_refused(self):
        for pair, message in (({"pre": PRE_SUITE, "resume": PRE_SUITE, "group": "pre-merge-basic"}, "distinct"),
                              ({"pre": PRE_SUITE, "resume": RESUME_SUITE, "group": "unknown"}, "not a configured"),
                              ({"pre": PRE_SUITE, "resume": RESUME_SUITE, "group": "pre-merge-basic",
                                "rtc_wake_seconds": 1}, "rtc_wake_seconds")):
            with self.subTest(message=message), self.assertRaisesRegex(ValueError, message):
                preparation.suspend_pairs(self.config | {"suspend_pairs": [pair]})


def lava_case(name, result, **metadata):
    return {"name": name, "result": result, "metadata": yaml.safe_dump(metadata)}


class RebootResultTests(unittest.TestCase):
    def collect(self, mode, arm=(), verify=None, lava=(), health="Complete"):
        definitions = [dict(name="pr-Reboot-abc-arm", path=REBOOT_YAML, coverage="PR addition", expected=[],
                            reboot=dict(mode=mode, phase="arm"))]
        actions = [{"deploy": {}}, {"boot": {}}, {"boot": {}},
                   {"test": {"timeout": {"minutes": 5, "skip": True},
                             "definitions": [{"name": "pr-Reboot-abc-arm"}]}}]
        suites = {"lava": list(lava), "3_pr-Reboot-abc-arm": list(arm)}
        if mode != "crashdump":
            definitions.append(dict(name="pr-Reboot-abc-verify", path=REBOOT_YAML, coverage="PR addition",
                                    expected=[], reboot=dict(mode=mode, phase="verify")))
            actions += [{"boot": {}}, {"test": {"definitions": [{"name": "pr-Reboot-abc-verify"}]}}]
            if verify is not None:
                suites["5_pr-Reboot-abc-verify"] = list(verify)
        api = Mock()
        listing = [{"id": index, "name": name} for index, name in enumerate(suites)]

        def pages(path, **kwargs):
            if path.endswith("/suites/"):
                return listing
            return suites[listing[int(path.rstrip("/").split("/")[-2])]["name"]]

        api.pages.side_effect = pages
        job = dict(id=9, state="Finished", health=health, definition=yaml.safe_dump({"actions": actions}))
        entry = dict(target="fixture-board", group="pre-merge-basic-pr-Reboot-abc", definitions=definitions)
        rows, _ = controller.collect_results(api, job, entry)
        return {row["name"]: row for row in rows}

    def test_warm_verdict_comes_from_the_verify_phase(self):
        reset = [lava_case("lava-test-shell", "fail", level="4.1"), lava_case("4_pr-Reboot-abc-arm", "fail")]
        rows = self.collect("warm", arm=[lava_case("Reboot", "pass")], verify=[lava_case("Reboot", "fail")],
                            lava=reset)
        arm, verify = rows["pr-Reboot-abc-arm"], rows["pr-Reboot-abc-verify"]
        self.assertEqual([case["name"] for case in arm["tests"]], ["Reboot_Arm"])
        self.assertEqual(arm["errors"], [])
        self.assertEqual(verify["counts"], {"fail": 1})
        # The skipped arm timeout is not reported as an infrastructure failure.
        self.assertNotIn("Deploy/boot/execution", rows)

    def test_interrupted_arm_does_not_hide_the_verify_result(self):
        rows = self.collect("power-cycle", verify=[lava_case("Reboot", "pass")])
        self.assertEqual(rows["pr-Reboot-abc-arm"]["errors"], ["The arm phase published no result before the board reset"])
        self.assertEqual(rows["pr-Reboot-abc-verify"]["counts"], {"pass": 1})

    def test_missing_verify_phase_is_interrupted_with_the_reason(self):
        rows = self.collect("warm", arm=[lava_case("Reboot", "pass")],
                            lava=[lava_case("job", "fail", error_msg="auto-login-action timed out after 900 seconds")],
                            health="Incomplete")
        verify = rows["pr-Reboot-abc-verify"]
        self.assertEqual(verify["execution_status"], "INTERRUPTED")
        self.assertIn("did not return to a login shell after the warm reset", verify["errors"][0])
        self.assertIn("auto-login-action timed out", verify["errors"][0])
        self.assertIn("Deploy/boot/execution", rows)

    def test_rearming_verify_reset_is_not_an_infrastructure_failure(self):
        definitions = [dict(name="pr-Reboot-abc-arm", path=REBOOT_YAML, coverage="PR addition", expected=[],
                            reboot=dict(mode="warm", phase="arm")),
                       dict(name="pr-Reboot-abc-verify-1", path=REBOOT_YAML, coverage="PR addition", expected=[],
                            reboot=dict(mode="warm", phase="verify", rearm=True)),
                       dict(name="pr-Reboot-abc-verify", path=REBOOT_YAML, coverage="PR addition", expected=[],
                            reboot=dict(mode="warm", phase="verify"))]
        actions = [{"deploy": {}}, {"boot": {}}, {"boot": {}},
                   {"test": {"definitions": [{"name": "pr-Reboot-abc-arm"}]}}, {"boot": {}},
                   {"test": {"definitions": [{"name": "pr-Reboot-abc-verify-1"}]}}, {"boot": {}},
                   {"test": {"definitions": [{"name": "pr-Reboot-abc-verify"}]}}]
        suites = {"lava": [lava_case("lava-test-shell", "fail", level="6.1"),
                           lava_case("5_pr-Reboot-abc-verify-1", "fail")],
                  "3_pr-Reboot-abc-arm": [lava_case("Reboot", "pass")],
                  "5_pr-Reboot-abc-verify-1": [lava_case("Reboot", "pass")],
                  "7_pr-Reboot-abc-verify": [lava_case("Reboot", "pass")]}
        listing = [{"id": index, "name": name} for index, name in enumerate(suites)]
        api = Mock()
        api.pages.side_effect = lambda path, **kwargs: (
            listing if path.endswith("/suites/") else
            suites[listing[int(path.rstrip("/").split("/")[-2])]["name"]])
        job = dict(id=9, state="Finished", health="Complete", definition=yaml.safe_dump({"actions": actions}))
        entry = dict(target="fixture-board", group="pre-merge-basic-pr-Reboot-abc", definitions=definitions)
        rows = {row["name"]: row for row in controller.collect_results(api, job, entry)[0]}
        self.assertNotIn("Deploy/boot/execution", rows)
        # The re-arming verify keeps its own verdict name, only the arm phase gets _Arm.
        self.assertEqual([case["name"] for case in rows["pr-Reboot-abc-verify-1"]["tests"]], ["Reboot"])
        self.assertEqual(rows["pr-Reboot-abc-verify-1"]["counts"], {"pass": 1})
        self.assertEqual(rows["pr-Reboot-abc-verify"]["counts"], {"pass": 1})

    def test_crashdump_verdict(self):
        ramdump_pass, ramdump_fail = [lava_case("ramdump", "pass")], [lava_case("ramdump", "fail")]
        for arm, lava, result, reason in (
                ("pass", ramdump_pass, "pass", ""),
                ("skip", (), "skip", ""),
                ("fail", ramdump_pass, "fail", "arm phase failed"),
                ("pass", ramdump_fail, "fail", "ramdump capture failed"),
                ("pass", (), "fail", "recorded no ramdump")):
            with self.subTest(arm=arm, lava=lava):
                rows = self.collect("crashdump", arm=[lava_case("Reboot", arm)], lava=lava)
                verdict = rows["pr-Reboot-abc"]
                self.assertEqual(verdict["tests"], [{"name": "Reboot", "result": result}])
                self.assertEqual(verdict["counts"], {result: 1})
                self.assertIn(reason, verdict["reason"])
                self.assertEqual([case["name"] for case in rows["pr-Reboot-abc-arm"]["tests"]], ["Reboot_Arm"])
        rows = self.collect("crashdump")
        self.assertIn("no crash-dump verdict", rows["pr-Reboot-abc"]["errors"][0].lower())

    def test_legacy_rows_are_unchanged(self):
        api = Mock()
        api.pages.side_effect = lambda path, **kwargs: (
            [{"id": 0, "name": "lava"}, {"id": 1, "name": "1_Example"}] if path.endswith("/suites/") else
            [lava_case("Example", "pass")] if "/suites/1/" in path else [])
        job = dict(id=9, state="Finished", health="Complete",
                   definition=yaml.safe_dump({"actions": [{"test": {"definitions": [{"name": "Example"}]}}]}))
        entry = dict(target="fixture-board", group="pre-merge-basic",
                     definitions=[dict(name="Example", path=DEFINITION, coverage="PR addition", expected=[])])
        rows, _ = controller.collect_results(api, job, entry)
        self.assertEqual(rows, [dict(target="fixture-board", group="pre-merge-basic", coverage="PR addition",
                                     name="Example", counts={"pass": 1}, errors=[], job=9,
                                     tests=[lava_case("Example", "pass")], execution_status=None)])


VIDEO_SUITES = ("Runner/suites/Multimedia/Video/Video_Runtime_PM_Validation",
                "Runner/suites/Multimedia/Video/Video_Driver_Rebind_Validation")
VIDEO_CLIPS = "/home/testkit-media/video_clips_iris.tar.gz"
QLI_MEDIA = "https://qli-prod-artifacts.qualcomm.com/qli-prd-kernel-gh-artifacts/test/"


def lifecycle_documents(steps=None):
    """The two lifecycle YAMLs as PR #707 adds them, keyed by definition path."""
    documents = {}
    for suite in VIDEO_SUITES:
        name = PurePosixPath(suite).name
        documents[f"{suite}/{name}.yaml"] = {
            "metadata": {"name": name, "format": "Lava-Test Test Definition 1.0"},
            "params": {"STREAMS": VIDEO_CLIPS, "CODEC": "h264", "APP": None,
                       "APP_FALLBACK_DIR": "/home/testkit-media/tools/Lava_binaries"},
            "run": {"steps": steps or [
                f"cd {suite}",
                './run.sh ${STREAMS:+--streams "${STREAMS}"} ${APP:+--app "${APP}"} '
                '${APP_FALLBACK_DIR:+--app-dir "${APP_FALLBACK_DIR}"} || true']}}
    return documents | {DEFINITION: {"metadata": {"name": "Example"}, "run": {"steps": ["./run.sh"]}}}


class MediaStagingTests(unittest.TestCase):
    def stage(self, documents, params=None, paths=None):
        job = template_jobs()["pre-merge-basic"]
        job["actions"][0]["deploy"]["rootfs_image"] = "image/rootfs.img"
        definitions = job["actions"][-1]["test"]["definitions"]
        for path in paths if paths is not None else [path for path in documents if path != DEFINITION]:
            definitions.append({"name": PurePosixPath(path).stem, "path": path, "repository": SOURCE_URL,
                                "from": "url", "params": dict(params or {})})
        bundles = {"video": dict(url=QLI_MEDIA + "test-media-assets/video_clips_iris.tar.gz", sha256sum="1" * 64),
                   "test_binaries": dict(url=QLI_MEDIA + "Test_binaries.tar.gz", sha256sum="2" * 64,
                                         directory="/home/testkit-media/tools/bin",
                                         tools={"iris_v4l2_test": "/home/testkit-media/tools/bin"})}
        resolve = Mock(side_effect=bundles.__getitem__)
        output = io.StringIO()
        with redirect_stdout(output):
            preparation.stage_media(job, documents, resolve, "fixture-token-name")
        self.output = output.getvalue()
        return job, {item["name"]: item.get("params", {}) for item in definitions}, resolve

    def test_lifecycle_defaults_stage_clips_and_tool_fallback(self):
        job, params, resolve = self.stage(lifecycle_documents())
        self.assertEqual(sorted(call.args[0] for call in resolve.call_args_list), ["test_binaries", "video"])
        overlays = job["actions"][0]["deploy"]["qcomflash"]["overlays"]
        self.assertEqual(overlays["testkit-video"]["path"], VIDEO_CLIPS)
        self.assertEqual(overlays["testkit-video"]["format"], "file")
        self.assertEqual(overlays["testkit-video"]["headers"], {"QLIAuthorization": "fixture-token-name"})
        self.assertEqual(overlays["testkit-test_binaries"]["path"], "/home/testkit-media/tools")
        for suite in VIDEO_SUITES:
            self.assertEqual(params[PurePosixPath(suite).name],
                             {"STREAMS": VIDEO_CLIPS, "APP_FALLBACK_DIR": "/home/testkit-media/tools/bin"})
        self.assertEqual(params["Baseline"], {})

    def test_v4l2_runner_defaults_stage_its_tool_and_clips(self):
        path = "Runner/suites/Multimedia/Video/Video_V4L2_Runner/Video_V4L2_Runner.yaml"
        documents = {path: {"metadata": {"name": "Video_V4L2_Runner"},
                            "params": {"APP_PATH": "/usr/bin/iris_v4l2_test", "APP_FALLBACK_DIR": None, "CLIPS_TAR": None},
                            "run": {"steps": ['export PATH="${PATH}:${APP_FALLBACK_DIR}"',
                                              './run.sh --app "${APP_PATH}" ${CLIPS_TAR:+--clips-tar "${CLIPS_TAR}"}']}},
                     DEFINITION: {"metadata": {"name": "Example"}, "run": {"steps": ["./run.sh"]}}}
        job, params, resolve = self.stage(documents)
        self.assertEqual(sorted(call.args[0] for call in resolve.call_args_list), ["test_binaries", "video"])
        self.assertEqual(params["Video_V4L2_Runner"], {"APP_FALLBACK_DIR": "/home/testkit-media/tools/bin",
                                                       "CLIPS_TAR": VIDEO_CLIPS})

    def test_bundle_without_the_video_tool_fails_video_preparation(self):
        job = template_jobs()["pre-merge-basic"]
        job["actions"][0]["deploy"]["rootfs_image"] = "image/rootfs.img"
        path = f"{VIDEO_SUITES[0]}/{PurePosixPath(VIDEO_SUITES[0]).name}.yaml"
        job["actions"][-1]["test"]["definitions"].append(
            {"name": PurePosixPath(path).stem, "path": path, "repository": SOURCE_URL, "from": "url",
             "params": {"STREAMS": "/data/clips"}})
        bundle = dict(url=QLI_MEDIA + "Test_binaries.tar.gz", sha256sum="2" * 64,
                      tools={"stressapptest": "/home/testkit-media/tools/bin"})
        with self.assertRaisesRegex(ValueError, "must contain one ARM64 iris_v4l2_test at an unambiguous path, "
                                                f"required by {path}"), redirect_stdout(io.StringIO()):
            preparation.stage_media(job, lifecycle_documents(), Mock(return_value=bundle), "fixture-token-name")

    def test_lifecycle_overrides_are_kept(self):
        for override, staged in (({"STREAMS": "/data/clips"}, ["test_binaries"]),
                                 ({"APP": "/opt/iris_v4l2_test"}, ["video"]),
                                 ({"APP_FALLBACK_DIR": "/opt/tools"}, ["video"]),
                                 ({"STREAMS": "/data/clips", "APP": "/opt/iris_v4l2_test"}, [])):
            with self.subTest(override=override):
                job, params, resolve = self.stage(lifecycle_documents(), override)
                self.assertEqual(sorted({call.args[0] for call in resolve.call_args_list}), staged)
                for suite in VIDEO_SUITES:
                    for key, value in override.items():
                        self.assertEqual(params[PurePosixPath(suite).name][key], value)
                if not staged:
                    self.assertNotIn("overlays", job["actions"][0]["deploy"]["qcomflash"])

    def test_lifecycle_yaml_must_consume_the_staged_parameter(self):
        with self.assertRaisesRegex(ValueError, "does not consume STREAMS"):
            self.stage(lifecycle_documents(steps=['./run.sh ${APP_FALLBACK_DIR:+--app-dir "${APP_FALLBACK_DIR}"}']))

    def test_jobs_without_media_suites_are_unchanged(self):
        job, params, resolve = self.stage(lifecycle_documents(), paths=[])
        resolve.assert_not_called()
        self.assertNotIn("overlays", job["actions"][0]["deploy"]["qcomflash"])
        self.assertEqual(params, {"Baseline": {}})

    def test_listed_suites_keep_their_table_rules(self):
        # Listed suites do not depend on what their YAML declares.
        for suite, use in preparation.STAGED_TOOL_SUITES.items():
            with self.subTest(suite=suite):
                self.assertIs(preparation.staged_tool_use(suite, {"run": {"steps": []}}), use)
                self.assertEqual(preparation.video_opt_ins(suite, video_suite_documents(suite)[
                    f"{suite}/{PurePosixPath(suite).name}.yaml"]), {})
        self.assertEqual(preparation.staged_tool_use(VIDEO_SUITES[0], {})["override"], "APP")
        self.assertEqual(preparation.staged_tool_use(
            "Runner/suites/Multimedia/Video/Video_V4L2_Runner", {})["override"], "APP_PATH")
        self.assertEqual(preparation.STAGED_TOOLS, ("idregs-arm64", "iris_v4l2_test", "lkvm", "stressapptest",
                                                    "sysMonApp", "tee-shm-reclaim", "vkcube"))

    def test_declared_video_suite_stages_the_tool_bundle(self):
        job, params, resolve = self.stage(video_suite_documents())
        resolve.assert_called_once_with("test_binaries")
        overlays = job["actions"][0]["deploy"]["qcomflash"]["overlays"]
        self.assertEqual(overlays["testkit-test_binaries"], dict(
            url=QLI_MEDIA + "Test_binaries.tar.gz", sha256sum="2" * 64,
            headers={"QLIAuthorization": "fixture-token-name"},
            format="tar", compression="gz", path="/home/testkit-media/tools"))
        self.assertNotIn("testkit-video", overlays)
        self.assertEqual(params[VIDEO_ENCODE_NAME], {"APP_FALLBACK_DIR": "/home/testkit-media/tools/bin"})
        self.assertEqual(params["Baseline"], {})

    def test_video_suite_without_the_tool_opt_in_is_not_staged(self):
        # Both APP and an APP_FALLBACK_DIR default naming Lava_binaries opt in.
        for change in ({"remove": "APP_FALLBACK_DIR"}, {"remove": "APP"}, {"APP_FALLBACK_DIR": None},
                       {"APP_FALLBACK_DIR": ""}, {"APP_FALLBACK_DIR": "/home/testkit-media/tools/Kernel"}):
            with self.subTest(change=change):
                documents = video_suite_documents()
                declared = documents[VIDEO_ENCODE_DEFINITION]["params"]
                if "remove" in change:
                    del declared[change["remove"]]
                else:
                    declared.update(change)
                job, params, resolve = self.stage(documents)
                resolve.assert_not_called()
                self.assertNotIn("overlays", job["actions"][0]["deploy"]["qcomflash"])
                self.assertEqual(params[VIDEO_ENCODE_NAME], {})

    def test_tool_opt_in_accepts_a_trailing_slash(self):
        documents = video_suite_documents()
        documents[VIDEO_ENCODE_DEFINITION]["params"]["APP_FALLBACK_DIR"] = "/home/testkit-media/tools/Lava_binaries/"
        job, params, resolve = self.stage(documents)
        self.assertEqual(params[VIDEO_ENCODE_NAME], {"APP_FALLBACK_DIR": "/home/testkit-media/tools/bin"})

    def test_declared_fallback_outside_video_suites_is_not_staged(self):
        # APP_FALLBACK_DIR alone does not name the tool such a suite needs.
        for suite in ("Runner/suites/Multimedia/GSTreamer/Video/Video_Encode_RateControl",
                      "Runner/suites/Kernel/Baseport/Example_Tool"):
            with self.subTest(suite=suite):
                job, params, resolve = self.stage(video_suite_documents(suite))
                resolve.assert_not_called()
                self.assertNotIn("overlays", job["actions"][0]["deploy"]["qcomflash"])

    def test_declared_video_suite_keeps_an_explicit_app_or_directory(self):
        for override in ({"APP": "/usr/bin/iris_v4l2_test"}, {"APP": "/opt/iris_v4l2_test"},
                         {"APP_FALLBACK_DIR": "/opt/tools"}):
            with self.subTest(override=override):
                job, params, resolve = self.stage(video_suite_documents(), override)
                resolve.assert_not_called()
                self.assertNotIn("overlays", job["actions"][0]["deploy"]["qcomflash"])
                self.assertEqual(params[VIDEO_ENCODE_NAME], override)

    def test_declared_video_suite_needs_the_tool_in_the_bundle(self):
        job = template_jobs()["pre-merge-basic"]
        job["actions"][0]["deploy"]["rootfs_image"] = "image/rootfs.img"
        job["actions"][-1]["test"]["definitions"].append(
            {"name": VIDEO_ENCODE_NAME, "path": VIDEO_ENCODE_DEFINITION, "repository": SOURCE_URL, "from": "url"})
        before = deepcopy(job)
        bundle = dict(url=QLI_MEDIA + "Test_binaries.tar.gz", sha256sum="2" * 64,
                      tools={"stressapptest": "/home/testkit-media/tools/bin"})
        with self.assertRaisesRegex(ValueError, "must contain one ARM64 iris_v4l2_test at an unambiguous path, "
                                                f"required by {VIDEO_ENCODE_DEFINITION}"), \
                redirect_stdout(io.StringIO()):
            preparation.stage_media(job, video_suite_documents(), Mock(return_value=bundle), "fixture-token-name")
        self.assertEqual(job, before)

    def test_unconsumed_video_opt_ins_are_reported_and_not_staged(self):
        # LAVA does not export params to run.sh, so the declaration is inert.
        for clips, key in (({}, "APP_FALLBACK_DIR"), ({"STREAMS": VIDEO_CLIPS}, "STREAMS")):
            with self.subTest(key=key):
                documents = video_suite_documents(clips=clips, tool=not clips, steps=["./run.sh"])
                job, params, resolve = self.stage(documents)
                resolve.assert_not_called()
                self.assertNotIn("overlays", job["actions"][0]["deploy"]["qcomflash"])
                self.assertIn(f"Media not staged: {VIDEO_ENCODE_NAME} declares {key} with the staged default "
                              f"but run.steps never passes it, pass ${{{key}}} or drop the declaration", self.output)

    def test_clip_parameters_defaulting_to_the_staged_clips_receive_them(self):
        for clips, expected in (({"STREAMS": VIDEO_CLIPS}, "STREAMS"), ({"CLIPS_TAR": VIDEO_CLIPS}, "CLIPS_TAR"),
                                ({"STREAMS": VIDEO_CLIPS, "CLIPS_TAR": None}, "STREAMS"),
                                ({"STREAMS": None, "CLIPS_TAR": VIDEO_CLIPS}, "CLIPS_TAR")):
            with self.subTest(clips=clips):
                job, params, resolve = self.stage(video_suite_documents(clips=clips, tool=False))
                resolve.assert_called_once_with("video")
                overlays = job["actions"][0]["deploy"]["qcomflash"]["overlays"]
                self.assertEqual(overlays["testkit-video"], dict(
                    url=QLI_MEDIA + "test-media-assets/video_clips_iris.tar.gz", sha256sum="1" * 64,
                    headers={"QLIAuthorization": "fixture-token-name"}, format="file", path=VIDEO_CLIPS))
                self.assertEqual(params[VIDEO_ENCODE_NAME], {expected: VIDEO_CLIPS})
        # A selection that clears the parameter still takes the staged clips.
        job, params, resolve = self.stage(video_suite_documents(clips={"STREAMS": VIDEO_CLIPS}, tool=False),
                                          {"STREAMS": ""})
        self.assertEqual(params[VIDEO_ENCODE_NAME], {"STREAMS": VIDEO_CLIPS})

    def test_staged_clips_and_tool_for_one_suite(self):
        job, params, resolve = self.stage(video_suite_documents(clips={"STREAMS": VIDEO_CLIPS}))
        self.assertEqual(sorted(call.args[0] for call in resolve.call_args_list), ["test_binaries", "video"])
        self.assertEqual(params[VIDEO_ENCODE_NAME],
                         {"APP_FALLBACK_DIR": "/home/testkit-media/tools/bin", "STREAMS": VIDEO_CLIPS})

    def test_suite_with_its_own_clip_directory_gets_only_the_tool(self):
        # The decode conformance shape: CLIP_DIR names its pack, CLIPS_TAR is an
        # optional archive of that pack, not of the iris clips.
        clips = {"CLIP_DIR": "/home/testkit-media/video_conformance", "CLIPS_TAR": None, "MANIFEST": None}
        job, params, resolve = self.stage(video_suite_documents(clips=clips))
        resolve.assert_called_once_with("test_binaries")
        self.assertNotIn("testkit-video", job["actions"][0]["deploy"]["qcomflash"]["overlays"])
        self.assertEqual(params[VIDEO_ENCODE_NAME], {"APP_FALLBACK_DIR": "/home/testkit-media/tools/bin"})

    def test_declared_clip_parameters_keep_explicit_paths(self):
        for clips, override in (({"STREAMS": VIDEO_CLIPS}, {"STREAMS": "/data/clips"}),
                                ({"CLIPS_TAR": VIDEO_CLIPS}, {"CLIPS_TAR": "/data/clips.tar.gz"}),
                                # An explicit source in one parameter keeps the other unstaged.
                                ({"STREAMS": VIDEO_CLIPS, "CLIPS_TAR": VIDEO_CLIPS}, {"STREAMS": "/data/clips"}),
                                ({"STREAMS": VIDEO_CLIPS, "CLIPS_TAR": VIDEO_CLIPS},
                                 {"CLIPS_TAR": "/data/clips.tar.gz"})):
            with self.subTest(clips=clips, override=override):
                job, params, resolve = self.stage(video_suite_documents(clips=clips, tool=False), override)
                resolve.assert_not_called()
                self.assertNotIn("overlays", job["actions"][0]["deploy"]["qcomflash"])
                self.assertEqual(params[VIDEO_ENCODE_NAME], override)

    def test_clip_parameters_without_the_staged_default_are_not_staged(self):
        for suite, clips in ((VIDEO_ENCODE_SUITE, {"STREAMS": None}), (VIDEO_ENCODE_SUITE, {"CLIPS_TAR": None}),
                             (VIDEO_ENCODE_SUITE, {"STREAMS": "/data/clips", "CLIPS_TAR": None}),
                             (VIDEO_ENCODE_SUITE, {"CLIP": None, "CLIP_DIR": "/home/testkit-media/video_conformance"}),
                             ("Runner/suites/Multimedia/GSTreamer/Video/Video_Decode_DRC", {"STREAMS": VIDEO_CLIPS}),
                             ("Runner/suites/Multimedia/GSTreamer/Video/Video_Decode_DRC", {"VIDEO_CLIP_PATH": ""})):
            with self.subTest(suite=suite, clips=clips):
                job, params, resolve = self.stage(video_suite_documents(suite, clips=clips, tool=False))
                resolve.assert_not_called()
                self.assertNotIn("overlays", job["actions"][0]["deploy"]["qcomflash"])


VIDEO_ENCODE_SUITE = "Runner/suites/Multimedia/Video/Video_V4L2_Encode_Temporal_Layers"
VIDEO_ENCODE_NAME = PurePosixPath(VIDEO_ENCODE_SUITE).name
VIDEO_ENCODE_DEFINITION = f"{VIDEO_ENCODE_SUITE}/{VIDEO_ENCODE_NAME}.yaml"


def video_suite_documents(suite=VIDEO_ENCODE_SUITE, clips=None, tool=True, steps=None):
    """A video suite YAML that is not listed in STAGED_TOOL_SUITES, keyed by definition path."""
    name = PurePosixPath(suite).name
    params = {"CODECS": "avc hevc", **(clips or {})}
    if tool:
        params.update(APP=None, APP_FALLBACK_DIR="/home/testkit-media/tools/Lava_binaries")
    options = " ".join(f'${{{key}:+--{key.lower().replace("_", "-")} "${{{key}}}"}}' for key in params)
    document = {"metadata": {"name": name, "format": "Lava-Test Test Definition 1.0"}, "params": params,
                "run": {"steps": steps or [f"cd {suite}", f"./run.sh {options} || true"]}}
    return {f"{suite}/{name}.yaml": document,
            DEFINITION: {"metadata": {"name": "Example"}, "run": {"steps": ["./run.sh"]}}}


def qdl_job(root, stages=("",)):
    """A meta-qcom QDL job, with a QDL boot per flash stage below the bundle root."""
    boots = [{"boot": {"method": "qdl", "firehose_program": "prog_firehose_ddr.elf",
                       "rawprogram": "rawprogram0.xml rawprogram1.xml", "patch": "patch0.xml patch1.xml",
                       "path": f"{root}/{stage}" if stage else root, "storage": "spinor" if stage else "ufs"}}
             for stage in stages]
    return {"actions": [{"deploy": {"to": "qdl", "rootfs_image": f"{root}/rootfs.img",
                                    "qcomflash": {"url": "https://example.invalid/image.tar.gz"}}},
                        *boots, {"boot": {"method": "minimal"}}, {"test": {"definitions": []}}]}


class FlashVariantTests(unittest.TestCase):
    ROOT = "qcom-multimedia-image-rb3gen2-core-kit"
    MACHINE = ('QCOM_FLASH_VARIANTS ?= "core-kit vision-kit industrial-kit industrial-mezz-kit"\n'
               'QCOM_FLASH_VARIANT_CDT[vision-kit] = "cdt_vision_kit"\n')
    IMAGE_CLASS = 'create_qcomflash_variants() {\n        vdir="variants/$name"\n}\n'

    def setUp(self):
        self.config = json.loads((ROOT / ".github/ci/lava-pr-validation.json").read_text(encoding="utf-8"))

    def resolve(self, target="rb3gen2-core-kit", machine=None, image_class=None, build=None):
        # None keeps the fixture file, False removes it from the commit.
        files = {f"conf/machine/{target}.conf": self.MACHINE if machine is None else machine or None,
                 "classes-recipe/image_types_qcom.bbclass":
                     self.IMAGE_CLASS if image_class is None else image_class or None}

        def read(gh, repository, revision, path):
            self.assertEqual(repository, "qualcomm-linux/meta-qcom")
            self.reads.append((revision, path))
            if files.get(path) is None:
                raise controller.APIError("Not Found", 404)
            return files[path]

        self.reads = []
        output = io.StringIO()
        with patch.object(preparation, "producer_file", side_effect=read), redirect_stdout(output):
            resolved = preparation.resolve_flash_variants(
                Mock(), self.config, {"sha": "f" * 40} if build is None else build, target)
        return resolved, output.getvalue()

    def apply(self, job, group="pre-merge-camera", variant=None):
        output = io.StringIO()
        with redirect_stdout(output):
            applied = preparation.apply_flash_variant(job, "rb3gen2-core-kit", group,
                                                      variant or {"name": "vision-kit", "programmer": ""})
        return applied, output.getvalue()

    def test_camera_on_rb3gen2_flashes_the_listed_vision_kit_variant(self):
        resolved, _ = self.resolve()
        self.assertEqual(resolved, {"pre-merge-camera": {"name": "vision-kit", "programmer": ""}})
        job = qdl_job(self.ROOT)
        applied, output = self.apply(job, variant=resolved["pre-merge-camera"])
        self.assertTrue(applied)
        self.assertIn("Flash variant: rb3gen2-core-kit pre-merge-camera uses variants/vision-kit", output)
        boot = job["actions"][1]["boot"]
        self.assertEqual(boot["path"], f"{self.ROOT}/variants/vision-kit")
        # Variant XMLs keep the root names and its programmer copy, and the
        # rootfs, where media and the LAVA overlay are applied, stays shared.
        expected = qdl_job(self.ROOT)
        expected["actions"][1]["boot"]["path"] = boot["path"]
        self.assertEqual(job, expected)

    def test_fallback_images_are_checked_at_their_own_commit(self):
        build = {"sha": "f" * 40, "fallbacks": {"rb3gen2-core-kit": {"sha": "9" * 40}}}
        resolved, _ = self.resolve(build=build)
        self.assertIn("pre-merge-camera", resolved)
        self.assertEqual({revision for revision, _ in self.reads}, {"9" * 40})

    def test_root_is_kept_when_the_image_commit_lacks_the_variant(self):
        for case, machine, image_class in (
                ("older machine", 'QCOM_CDT_FILE = "cdt_core_kit"\n', None),
                ("other boards", 'QCOM_FLASH_VARIANTS ?= "core-kit industrial-kit"\n', None),
                ("unresolved append", self.MACHINE + 'QCOM_FLASH_VARIANTS:remove = "vision-kit"\n', None),
                ("older image class", None, "create_qcomflash_pkg() {\n}\n"),
                ("missing machine", False, None),
                ("missing image class", None, False)):
            with self.subTest(case=case):
                resolved, output = self.resolve(machine=machine, image_class=image_class)
                self.assertEqual(resolved, {})
                self.assertIn("Flash variant: rb3gen2-core-kit pre-merge-camera keeps the bundle root", output)
        resolved, output = self.resolve(build={})
        self.assertEqual((resolved, self.reads), ({}, []))
        self.assertIn("image commit unknown", output)

    def test_producer_service_errors_are_not_hidden(self):
        with patch.object(preparation, "producer_file", side_effect=controller.APIError("Bad gateway", 502)), \
                self.assertRaises(controller.APIError):
            preparation.resolve_flash_variants(Mock(), self.config, {"sha": "f" * 40}, "rb3gen2-core-kit")

    def test_other_targets_and_groups_are_unchanged(self):
        with patch.object(preparation, "producer_file") as read:
            self.assertEqual(preparation.resolve_flash_variants(Mock(), self.config, {"sha": "f" * 40},
                                                                "iq-9075-evk"), {})
        read.assert_not_called()
        resolved, _ = self.resolve()
        self.assertEqual(set(resolved), {"pre-merge-camera"})

    def test_root_is_kept_for_variant_less_layouts(self):
        for case, job, variant in (
                ("fastboot", {"actions": [{"deploy": {"to": "fastboot", "images": {}}},
                                          {"boot": {"method": "fastboot"}}]}, None),
                ("several root stages", qdl_job(self.ROOT, stages=("", "")), None),
                ("programmer differs", qdl_job(self.ROOT), {"name": "vision-kit", "programmer": "other.elf"})):
            with self.subTest(case=case):
                original = yaml.safe_dump(job)
                applied, output = self.apply(job, variant=variant)
                self.assertFalse(applied)
                self.assertIn("keeps the bundle root", output)
                self.assertEqual(yaml.safe_dump(job), original)
        # A subdirectory stage such as spinor is flashed as before.
        job = qdl_job(self.ROOT, stages=("sail_nor", ""))
        self.assertTrue(self.apply(job)[0])
        self.assertEqual([action["boot"]["path"] for action in job["actions"][1:3]],
                         [f"{self.ROOT}/sail_nor", f"{self.ROOT}/variants/vision-kit"])

    def test_invalid_configuration_is_rejected(self):
        for group, name in (("pre-merge-unknown", "vision-kit"), ("pre-merge-camera", "../vision-kit")):
            with self.subTest(group=group, name=name):
                config = dict(self.config, flash_variants={group: {"rb3gen2-core-kit": name}})
                with self.assertRaisesRegex(ValueError, "Invalid flash variant"):
                    preparation.resolve_flash_variants(Mock(), config, {"sha": "f" * 40}, "rb3gen2-core-kit")


AIML_CPU = "Runner/suites/AI_ML/TFLite_Benchmark_CPU/AI_ML_Tflite_Benchmark_CPU_3_thread_inception_v3_quant.tflite.yaml"
AIML_HTP = "Runner/suites/AI_ML/TFLite_Benchmark_QNNHTP/AI_ML_Tflite_Benchmark_QNNHTP_1_thread_yolov8_det_quantized.tflite.yaml"
AIML_GRAPH = "/home/testkit-media/aiml/classification/inception-v3-w8a8.tflite"


def aiml_documents(steps=None, assets=("inception-v3-w8a8.tflite", "missing-graph.tflite")):
    """Benchmark YAMLs as PR #769 shapes them, each naming its bundled graph."""
    documents = {}
    for path, asset in zip((AIML_CPU, AIML_HTP), assets):
        documents[path] = {
            "metadata": {"name": PurePosixPath(path).stem, "format": "Lava-Test Test Definition 1.0"},
            "params": {"TFLITE_TIMEOUT": "120", "TFLITE_MODEL": None, "TFLITE_MODEL_ASSET": asset},
            "run": {"steps": steps or [
                f"cd {PurePosixPath(path).parent}",
                './run.sh --timeout "${TFLITE_TIMEOUT:-120}" ${TFLITE_MODEL:+--model "$TFLITE_MODEL"} || true']}}
    return documents | {DEFINITION: {"metadata": {"name": "Example"}, "run": {"steps": ["./run.sh"]}}}


class ModelStagingTests(unittest.TestCase):
    def stage(self, documents, params=None):
        job = template_jobs()["pre-merge-basic"]
        job["actions"][0]["deploy"]["rootfs_image"] = "image/rootfs.img"
        definitions = job["actions"][-1]["test"]["definitions"]
        for path in (AIML_CPU, AIML_HTP):
            definitions.append({"name": PurePosixPath(path).stem, "path": path, "repository": SOURCE_URL,
                                "from": "url", "params": dict(params or {})})
        bundles = {"aiml": dict(url=QLI_MEDIA + "AI_ML/classification.tar.gz", sha256sum="3" * 64,
                                models={"inception-v3-w8a8.tflite": AIML_GRAPH})}
        resolve = Mock(side_effect=bundles.__getitem__)
        output = io.StringIO()
        with redirect_stdout(output):
            preparation.stage_media(job, documents, resolve, "fixture-token-name")
        return job, {item["name"]: item.get("params", {}) for item in definitions}, resolve, output.getvalue()

    def test_named_graph_is_staged_and_unknown_graph_is_left_unset(self):
        job, params, resolve, output = self.stage(aiml_documents())
        resolve.assert_called_once_with("aiml")
        overlay = job["actions"][0]["deploy"]["qcomflash"]["overlays"]["testkit-aiml"]
        self.assertEqual(overlay, dict(url=QLI_MEDIA + "AI_ML/classification.tar.gz", sha256sum="3" * 64,
                                       headers={"QLIAuthorization": "fixture-token-name"},
                                       format="tar", compression="gz", path="/home/testkit-media/aiml"))
        self.assertEqual(params[PurePosixPath(AIML_CPU).stem], {"TFLITE_MODEL": AIML_GRAPH})
        self.assertEqual(params[PurePosixPath(AIML_HTP).stem], {})
        self.assertIn("names missing-graph.tflite, the AI/ML bundle has inception-v3-w8a8.tflite", output)

    def test_explicit_model_or_no_asset_is_not_staged(self):
        for documents, override in ((aiml_documents(), {"TFLITE_MODEL": "/opt/models/own.tflite"}),
                                    (aiml_documents(assets=(None, "")), {})):
            with self.subTest(override=override):
                job, params, resolve, output = self.stage(documents, override)
                resolve.assert_not_called()
                self.assertNotIn("overlays", job["actions"][0]["deploy"]["qcomflash"])
                self.assertEqual(params[PurePosixPath(AIML_CPU).stem], override)

    def test_yaml_must_consume_the_model_parameter(self):
        with self.assertRaisesRegex(ValueError, "does not consume TFLITE_MODEL"):
            self.stage(aiml_documents(steps=['./run.sh --timeout "${TFLITE_TIMEOUT:-120}"']))


class ModelBundleTests(unittest.TestCase):
    def inspect(self, members, saved=None, urls=None):
        def download(url, access, download_path=None):
            with tarfile.open(download_path, "w:gz") as archive:
                for member in members:
                    info = tarfile.TarInfo(member)
                    info.size = 4
                    archive.addfile(info, io.BytesIO(b"TFL3"))
            return dict(sha256sum="4" * 64, bytes=Path(download_path).stat().st_size)
        cache = {}
        access = {}
        with patch.object(preparation, "check_download", side_effect=download), redirect_stdout(io.StringIO()):
            return preparation.media_asset("aiml", urls if urls is not None else {"aiml": QLI_MEDIA + "AI_ML/classification.tar.gz"},
                                           saved, cache, access, access)

    def test_graph_names_map_to_staged_paths(self):
        metadata = self.inspect(["classification/inception-v3-w8a8.tflite", "./googlenet-w8a8.tflite",
                                 "classification/labels.txt"])
        self.assertEqual(metadata["models"], {
            "googlenet-w8a8.tflite": "/home/testkit-media/aiml/googlenet-w8a8.tflite",
            "inception-v3-w8a8.tflite": AIML_GRAPH})

    def test_rejects_bundles_without_unique_graphs(self):
        for members, message in ((["classification/labels.txt"], "no .tflite graphs"),
                                 (["a/model.tflite", "b/model.tflite"], "model.tflite is ambiguous"),
                                 (["a b/model.tflite"], "not a portable shell path")):
            with self.subTest(members=members), self.assertRaisesRegex(ValueError, message):
                self.inspect(members)

    def test_presigned_urls_are_refused(self):
        for query in ("X-Amz-Signature=abc&X-Amz-Credential=x", "Expires=1&Signature=s&Key-Pair-Id=k"):
            with self.subTest(query=query), self.assertRaisesRegex(ValueError, "not a pre-signed URL"):
                preparation.check_download(QLI_MEDIA + "AI_ML/classification.tar.gz?" + query, {"qli_token": "t"})

    def test_rerun_without_a_pinned_bundle_needs_a_new_run(self):
        with self.assertRaisesRegex(ValueError, "No aiml media bundle is pinned"):
            self.inspect(["model.tflite"], urls={})


STRESS_SUITES = ("Runner/suites/Kernel/Stress/Stressapptest", "Runner/suites/Kernel/Stress/Cache_Coherency_Stress")
STRESS_DEFINITIONS = (f"{STRESS_SUITES[0]}/Stressapptest.yaml", f"{STRESS_SUITES[0]}/Stressapptest_Warm.yaml",
                      f"{STRESS_SUITES[1]}/Cache_Coherency_Stress.yaml")
STAGED_TOOLS_DIR = "/home/testkit-media/tools/Lava_binaries"
STANDALONE_URL = QLI_MEDIA + "Kernel/stressapptest"
STANDALONE_DIR = "/home/testkit-media/tools/Kernel"
# Every staged tool with its own media URL in lava-pr-validation.json.
STANDALONE_TOOLS = ("idregs-arm64", "lkvm", "stressapptest", "sysMonApp", "tee-shm-reclaim", "vkcube")


def stress_documents(steps=None):
    """Stress YAMLs as PR #713 shapes them, with BINARY and APP_FALLBACK_DIR."""
    documents = {}
    for path in STRESS_DEFINITIONS:
        documents[path] = {
            "metadata": {"name": PurePosixPath(path).stem, "format": "Lava-Test Test Definition 1.0"},
            "params": {"BINARY": None, "APP_FALLBACK_DIR": None, "DURATION": 300},
            "run": {"steps": steps or [
                f"cd {PurePosixPath(path).parent}",
                'if [ -n "${BINARY:-}" ]; then set -- "$@" --binary "${BINARY}"; fi',
                'if [ -n "${APP_FALLBACK_DIR:-}" ]; then set -- "$@" --binary-dir "${APP_FALLBACK_DIR}"; fi',
                './run.sh -s "${DURATION}" "$@" || true']}}
    return documents | {DEFINITION: {"metadata": {"name": "Example"}, "run": {"steps": ["./run.sh"]}}}


class StressToolStagingTests(unittest.TestCase):
    def stage(self, documents, params=None, tools=None, standalone=(), paths=STRESS_DEFINITIONS, resolve=None):
        job = template_jobs()["pre-merge-basic"]
        job["actions"][0]["deploy"]["rootfs_image"] = "image/rootfs.img"
        definitions = job["actions"][-1]["test"]["definitions"]
        for path in paths:
            definitions.append({"name": PurePosixPath(path).stem, "path": path, "repository": SOURCE_URL,
                                "from": "url", "params": dict(params or {})})
        bundles = {"test_binaries": dict(url=QLI_MEDIA + "Test_binaries.tar.gz", sha256sum="2" * 64,
                                         directory=STAGED_TOOLS_DIR,
                                         tools={"iris_v4l2_test": STAGED_TOOLS_DIR,
                                                "stressapptest": STAGED_TOOLS_DIR} if tools is None else tools),
                   "stressapptest": dict(url=STANDALONE_URL, sha256sum="3" * 64, bytes=4096,
                                         tools={"stressapptest": STANDALONE_DIR}),
                   "video": dict(url=QLI_MEDIA + "test-media-assets/video_clips_iris.tar.gz", sha256sum="1" * 64)}
        resolve = resolve or Mock(side_effect=bundles.__getitem__)
        output = io.StringIO()
        with redirect_stdout(output):
            preparation.stage_media(job, documents, resolve, "fixture-token-name", standalone)
        return job, {item["name"]: item.get("params", {}) for item in definitions}, resolve, output.getvalue()

    def test_defaults_stage_the_tool_bundle(self):
        job, params, resolve, output = self.stage(stress_documents())
        resolve.assert_called_once_with("test_binaries")
        overlay = job["actions"][0]["deploy"]["qcomflash"]["overlays"]["testkit-test_binaries"]
        self.assertEqual(overlay, dict(url=QLI_MEDIA + "Test_binaries.tar.gz", sha256sum="2" * 64,
                                       headers={"QLIAuthorization": "fixture-token-name"},
                                       format="tar", compression="gz", path="/home/testkit-media/tools"))
        for path in STRESS_DEFINITIONS:
            self.assertEqual(params[PurePosixPath(path).stem], {"APP_FALLBACK_DIR": STAGED_TOOLS_DIR})
            self.assertIn(f"Media staged: {PurePosixPath(path).stem} uses APP_FALLBACK_DIR={STAGED_TOOLS_DIR}", output)
        self.assertEqual(params["Baseline"], {})

    def test_stressapptest_uses_its_own_directory(self):
        tools = {"iris_v4l2_test": "/home/testkit-media/tools/video", "stressapptest": "/home/testkit-media/tools/stress"}
        job, params, resolve, output = self.stage(stress_documents(), tools=tools)
        self.assertEqual(params["Cache_Coherency_Stress"], {"APP_FALLBACK_DIR": "/home/testkit-media/tools/stress"})

    def test_overrides_are_kept(self):
        for override in ({"BINARY": "/opt/stressapptest"}, {"APP_FALLBACK_DIR": "/opt/tools"}):
            with self.subTest(override=override):
                job, params, resolve, output = self.stage(stress_documents(), override)
                resolve.assert_not_called()
                self.assertNotIn("overlays", job["actions"][0]["deploy"]["qcomflash"])
                for path in STRESS_DEFINITIONS:
                    self.assertEqual(params[PurePosixPath(path).stem], override)

    def test_bundle_without_stressapptest_fails_preparation(self):
        with self.assertRaisesRegex(ValueError, "one ARM64 stressapptest at an unambiguous path, required by "
                                                "Runner/suites/Kernel/Stress/Stressapptest/Stressapptest.yaml"):
            self.stage(stress_documents(), tools={"iris_v4l2_test": STAGED_TOOLS_DIR})

    def test_failed_tool_check_leaves_the_deployment_unchanged(self):
        job = template_jobs()["pre-merge-basic"]
        job["actions"][0]["deploy"]["rootfs_image"] = "image/rootfs.img"
        job["actions"][-1]["test"]["definitions"].append(
            {"name": "Stressapptest", "path": STRESS_DEFINITIONS[0], "repository": SOURCE_URL, "from": "url"})
        before = deepcopy(job)
        bundle = dict(url=QLI_MEDIA + "Test_binaries.tar.gz", sha256sum="2" * 64, tools={})
        with self.assertRaisesRegex(ValueError, "one ARM64 stressapptest"), redirect_stdout(io.StringIO()):
            preparation.stage_media(job, stress_documents(), Mock(return_value=bundle), "fixture-token-name")
        self.assertEqual(job, before)

    def test_yaml_must_consume_the_declared_fallback_parameter(self):
        with self.assertRaisesRegex(ValueError, "does not consume APP_FALLBACK_DIR"):
            self.stage(stress_documents(steps=['./run.sh ${BINARY:+--binary "${BINARY}"}']))

    def test_standalone_binary_is_staged_as_one_file(self):
        job, params, resolve, output = self.stage(stress_documents(), standalone=("stressapptest",))
        resolve.assert_called_once_with("stressapptest")
        overlays = job["actions"][0]["deploy"]["qcomflash"]["overlays"]
        self.assertNotIn("testkit-test_binaries", overlays)
        self.assertEqual(overlays["testkit-stressapptest"], dict(
            url=STANDALONE_URL, sha256sum="3" * 64, headers={"QLIAuthorization": "fixture-token-name"},
            format="file", path=f"{STANDALONE_DIR}/stressapptest"))
        for path in STRESS_DEFINITIONS:
            self.assertEqual(params[PurePosixPath(path).stem], {"APP_FALLBACK_DIR": STANDALONE_DIR})
            self.assertIn(f"Media staged: {PurePosixPath(path).stem} uses APP_FALLBACK_DIR={STANDALONE_DIR}", output)

    def test_standalone_overrides_are_kept(self):
        for override in ({"BINARY": "/opt/stressapptest"}, {"APP_FALLBACK_DIR": "/opt/tools"}):
            with self.subTest(override=override):
                job, params, resolve, output = self.stage(stress_documents(), override, standalone=("stressapptest",))
                resolve.assert_not_called()
                self.assertNotIn("overlays", job["actions"][0]["deploy"]["qcomflash"])

    def test_unusable_standalone_binary_fails_preparation_with_its_url(self):
        job = template_jobs()["pre-merge-basic"]
        job["actions"][0]["deploy"]["rootfs_image"] = "image/rootfs.img"
        for reason in (f"Cannot download standalone stressapptest from {STANDALONE_URL}: Artifact access denied",
                       f"Standalone stressapptest at {STANDALONE_URL} is not an ARM64 ELF executable"):
            with self.subTest(reason=reason):
                resolve = Mock(side_effect=ValueError(reason))
                with self.assertRaises(ValueError) as raised:
                    self.stage(stress_documents(), standalone=("stressapptest",), resolve=resolve)
                consumers = ", ".join(sorted(STRESS_DEFINITIONS))
                self.assertEqual(str(raised.exception), f"{reason}, required by {consumers}")
                resolve.assert_called_once_with("stressapptest")
        # A failed check must leave the original deployment valid.
        job["actions"][-1]["test"]["definitions"].append(
            {"name": "Cache_Coherency_Stress", "path": STRESS_DEFINITIONS[2], "repository": SOURCE_URL, "from": "url"})
        before = deepcopy(job)
        with self.assertRaisesRegex(ValueError, "required by " + STRESS_DEFINITIONS[2]), \
                redirect_stdout(io.StringIO()):
            preparation.stage_media(job, stress_documents(), Mock(side_effect=ValueError("bad")),
                                    "fixture-token-name", ("stressapptest",))
        self.assertEqual(job, before)

    def test_video_tool_keeps_the_bundle_beside_a_standalone_stressapptest(self):
        documents = lifecycle_documents() | stress_documents()
        paths = [*STRESS_DEFINITIONS, *(f"{suite}/{PurePosixPath(suite).name}.yaml" for suite in VIDEO_SUITES)]
        job, params, resolve, output = self.stage(documents, standalone=("stressapptest",), paths=paths)
        self.assertEqual(sorted(call.args[0] for call in resolve.call_args_list),
                         ["stressapptest", "test_binaries", "video"])
        overlays = job["actions"][0]["deploy"]["qcomflash"]["overlays"]
        self.assertEqual(overlays["testkit-test_binaries"]["path"], "/home/testkit-media/tools")
        self.assertEqual(overlays["testkit-stressapptest"]["path"], f"{STANDALONE_DIR}/stressapptest")
        names = list(overlays)
        self.assertLess(names.index("testkit-test_binaries"), names.index("testkit-stressapptest"))
        for suite in VIDEO_SUITES:
            self.assertEqual(params[PurePosixPath(suite).name]["APP_FALLBACK_DIR"], STAGED_TOOLS_DIR)
        for path in STRESS_DEFINITIONS:
            self.assertEqual(params[PurePosixPath(path).stem], {"APP_FALLBACK_DIR": STANDALONE_DIR})

    def test_video_tool_is_not_affected_by_a_failing_standalone_stressapptest(self):
        bundles = {"test_binaries": dict(url=QLI_MEDIA + "Test_binaries.tar.gz", sha256sum="2" * 64,
                                         tools={"iris_v4l2_test": STAGED_TOOLS_DIR}),
                   "video": dict(url=QLI_MEDIA + "test-media-assets/video_clips_iris.tar.gz", sha256sum="1" * 64)}
        resolve = Mock(side_effect=bundles.__getitem__)
        paths = [f"{suite}/{PurePosixPath(suite).name}.yaml" for suite in VIDEO_SUITES]
        job, params, resolve, output = self.stage(lifecycle_documents(), standalone=("stressapptest",),
                                                  paths=paths, resolve=resolve)
        self.assertEqual(sorted(call.args[0] for call in resolve.call_args_list), ["test_binaries", "video"])
        for suite in VIDEO_SUITES:
            self.assertEqual(params[PurePosixPath(suite).name]["APP_FALLBACK_DIR"], STAGED_TOOLS_DIR)

    def test_older_yaml_without_the_fallback_parameter_is_not_staged(self):
        documents = stress_documents(steps=['./run.sh ${BINARY:+--binary "${BINARY}"}'])
        for path in STRESS_DEFINITIONS:
            del documents[path]["params"]["APP_FALLBACK_DIR"]
        for standalone in ((), ("stressapptest",)):
            with self.subTest(standalone=standalone):
                job, params, resolve, output = self.stage(documents, standalone=standalone)
                resolve.assert_not_called()
                self.assertNotIn("overlays", job["actions"][0]["deploy"]["qcomflash"])
                self.assertEqual(params["Stressapptest"], {})
        self.assertIn("Media not staged: Stressapptest does not take APP_FALLBACK_DIR, "
                      "it needs stressapptest from the image", output)



CPU_TOOL_SUITES = ("Runner/suites/Kernel/Baseport/CPU_ID_Register_Views_Validation",
                   "Runner/suites/Kernel/Baseport/CPU_Feature_Expectations_Validation",
                   "Runner/suites/Kernel/Baseport/CPU_Pointer_Auth_Keys_Validation",
                   "Runner/suites/Kernel/Baseport/CPU_SVE_SME_Consistency_Validation",
                   "Runner/suites/Virtualization/KVM/KVM_Guest_Pointer_Auth_Validation")
TEE_TOOL_SUITE = "Runner/suites/Kernel/Baseport/TEE_Memory_Reclaim_Validation"


def operator_tool_documents(suites, steps=None):
    """Consumer YAMLs with BINARY and APP_FALLBACK_DIR, passed as --binary and --binary-dir."""
    documents = {}
    for suite in suites:
        documents[f"{suite}/{PurePosixPath(suite).name}.yaml"] = {
            "metadata": {"name": PurePosixPath(suite).name, "format": "Lava-Test Test Definition 1.0"},
            "params": {"BINARY": None, "APP_FALLBACK_DIR": None},
            "run": {"steps": steps or [
                f"cd {suite}",
                'if [ -n "${BINARY:-}" ]; then set -- "$@" --binary "${BINARY}"; fi',
                'if [ -n "${APP_FALLBACK_DIR:-}" ]; then set -- "$@" --binary-dir "${APP_FALLBACK_DIR}"; fi',
                './run.sh "$@" || true']}}
    return documents


class OperatorToolStagingTests(unittest.TestCase):
    """idregs-arm64 and tee-shm-reclaim are staged like stressapptest, each as its own file."""

    def stage(self, documents, params=None, resolve=None):
        job = template_jobs()["pre-merge-basic"]
        job["actions"][0]["deploy"]["rootfs_image"] = "image/rootfs.img"
        definitions = job["actions"][-1]["test"]["definitions"]
        for path in documents:
            definitions.append({"name": PurePosixPath(path).stem, "path": path, "repository": SOURCE_URL,
                                "from": "url", "params": dict(params or {})})
        bundles = {tool: dict(url=QLI_MEDIA + "Kernel/" + tool, sha256sum=str(index) * 64, bytes=4096,
                              tools={tool: STANDALONE_DIR})
                   for index, tool in enumerate(("idregs-arm64", "tee-shm-reclaim"), start=4)}
        resolve = resolve or Mock(side_effect=bundles.__getitem__)
        output = io.StringIO()
        with redirect_stdout(output):
            preparation.stage_media(job, documents | {DEFINITION: {"metadata": {"name": "Example"},
                                                                   "run": {"steps": ["./run.sh"]}}},
                                    resolve, "fixture-token-name", ("idregs-arm64", "tee-shm-reclaim"))
        return job, {item["name"]: item.get("params", {}) for item in definitions}, resolve, output.getvalue()

    def test_consumers_are_listed_with_their_override(self):
        for suite in CPU_TOOL_SUITES:
            self.assertEqual(preparation.staged_tool_use(suite, {})["tool"], "idregs-arm64")
            self.assertEqual(preparation.staged_tool_use(suite, {})["override"], "BINARY")
        self.assertEqual(preparation.staged_tool_use(TEE_TOOL_SUITE, {})["tool"], "tee-shm-reclaim")
        self.assertTrue(all(preparation.staged_tool_use(suite, {})["optional"]
                            for suite in (*CPU_TOOL_SUITES, TEE_TOOL_SUITE)))

    def test_each_tool_is_one_file_overlay_in_the_kernel_tools_folder(self):
        job, params, resolve, output = self.stage(operator_tool_documents((*CPU_TOOL_SUITES, TEE_TOOL_SUITE)))
        self.assertEqual(sorted(call.args[0] for call in resolve.call_args_list), ["idregs-arm64", "tee-shm-reclaim"])
        overlays = job["actions"][0]["deploy"]["qcomflash"]["overlays"]
        self.assertNotIn("testkit-test_binaries", overlays)
        for index, tool in enumerate(("idregs-arm64", "tee-shm-reclaim"), start=4):
            self.assertEqual(overlays[f"testkit-{tool}"], dict(
                url=QLI_MEDIA + "Kernel/" + tool, sha256sum=str(index) * 64,
                headers={"QLIAuthorization": "fixture-token-name"},
                format="file", path=f"{STANDALONE_DIR}/{tool}"))
        for suite in (*CPU_TOOL_SUITES, TEE_TOOL_SUITE):
            self.assertEqual(params[PurePosixPath(suite).name], {"APP_FALLBACK_DIR": STANDALONE_DIR})
            self.assertIn(f"Media staged: {PurePosixPath(suite).name} uses APP_FALLBACK_DIR={STANDALONE_DIR}", output)
        self.assertEqual(params["Baseline"], {})

    def test_overrides_are_kept(self):
        for override in ({"BINARY": "/opt/idregs-arm64"}, {"APP_FALLBACK_DIR": "/opt/tools"}):
            with self.subTest(override=override):
                job, params, resolve, output = self.stage(operator_tool_documents(CPU_TOOL_SUITES), override)
                resolve.assert_not_called()
                self.assertNotIn("overlays", job["actions"][0]["deploy"]["qcomflash"])
                for suite in CPU_TOOL_SUITES:
                    self.assertEqual(params[PurePosixPath(suite).name], override)

    def test_definition_without_the_fallback_parameter_is_not_staged(self):
        steps = ['./run.sh ${BINARY:+--binary "${BINARY}"}']
        documents = operator_tool_documents((TEE_TOOL_SUITE,), steps=steps)
        for document in documents.values():
            del document["params"]["APP_FALLBACK_DIR"]
        job, params, resolve, output = self.stage(documents)
        resolve.assert_not_called()
        self.assertIn("Media not staged: TEE_Memory_Reclaim_Validation does not take APP_FALLBACK_DIR, "
                      "it needs tee-shm-reclaim from the image", output)

    def test_unhosted_tool_fails_preparation_with_its_url_and_consumers(self):
        reason = f"Cannot download standalone idregs-arm64 from {QLI_MEDIA}Kernel/idregs-arm64: Artifact access denied"
        with self.assertRaises(ValueError) as raised:
            self.stage(operator_tool_documents(CPU_TOOL_SUITES[:2]), resolve=Mock(side_effect=ValueError(reason)))
        consumers = ", ".join(sorted(f"{suite}/{PurePosixPath(suite).name}.yaml" for suite in CPU_TOOL_SUITES[:2]))
        self.assertEqual(str(raised.exception), f"{reason}, required by {consumers}")


# Consumers of the operator-hosted graphics and DSP payloads, by media_urls key.
PAYLOAD_URLS = {"vk-gl-cts": QLI_MEDIA + "Graphics/vk-gl-cts.tar.gz",
                "vulkan-examples": QLI_MEDIA + "Graphics/vulkan-examples.tar.gz",
                "hexagon-sdk-examples": QLI_MEDIA + "DSP/hexagon-sdk-examples.tar.gz",
                "fastrpc-cpz": QLI_MEDIA + "DSP/fastrpc-cpz.tar.gz"}
CTS_SUITES = ("Runner/suites/Multimedia/Graphics/Khronos_CTS_Mustpass",
              "Runner/suites/Multimedia/Graphics/Khronos_CTS_Mustpass_Stability",
              "Runner/suites/Multimedia/Graphics/Khronos_CTS_Mustpass_KPI")
HEXAGON_SUITES = tuple(f"Runner/suites/Multimedia/Hexagon_SDK_{name}" for name in (
    "Example_Validation", "Example_Concurrency", "Example_Stability", "Example_KPI", "QPrintf_Validation",
    "QPrintf_Concurrency", "QPrintf_Stability", "Profiling_Validation", "Profiling_Stability", "Profiling_KPI"))
VKCUBE_SUITES = tuple(f"Runner/suites/Multimedia/Graphics/Vulkan_Vkcube_{name}"
                      for name in ("Validation", "Stability", "KPI"))
SYSMON_SUITES = tuple(f"Runner/suites/Multimedia/SysMonApp_Stress_{name}" for name in (
    "Smoke", "Validation", "HVX_Validation", "HMX_Validation", "VTCM_Validation", "Negative_Validation",
    "Concurrency", "Stability", "KPI"))


def payload_documents(suites, paths=("CTS_DIR",), steps=None):
    """Consumer YAMLs with their own path parameters and APP_FALLBACK_DIR, all null by default."""
    documents = {}
    for suite in suites:
        documents[f"{suite}/{PurePosixPath(suite).name}.yaml"] = {
            "metadata": {"name": PurePosixPath(suite).name, "format": "Lava-Test Test Definition 1.0"},
            "params": {**{key: None for key in paths}, "APP_FALLBACK_DIR": None},
            "run": {"steps": steps or [
                f"cd {suite}",
                './run.sh ${APP_FALLBACK_DIR:+--app-dir "${APP_FALLBACK_DIR}"} || true']}}
    return documents


class PayloadArchiveStagingTests(unittest.TestCase):
    """Operator payload trees are extracted once and their top directory is the consumers' APP_FALLBACK_DIR."""

    def stage(self, documents, params=None, resolve=None, standalone=()):
        job = template_jobs()["pre-merge-basic"]
        job["actions"][0]["deploy"]["rootfs_image"] = "image/rootfs.img"
        definitions = job["actions"][-1]["test"]["definitions"]
        for path in documents:
            definitions.append({"name": PurePosixPath(path).stem, "path": path, "repository": SOURCE_URL,
                                "from": "url", "params": dict(params or {})})
        bundles = {name: dict(url=url, sha256sum=str(index) * 64, bytes=4096,
                              directory=f"/home/testkit-media/{name}/{name}")
                   for index, (name, url) in enumerate(PAYLOAD_URLS.items(), start=6)}
        bundles |= {tool: dict(url=QLI_MEDIA + folder + tool, sha256sum="5" * 64, bytes=4096,
                               tools={tool: STANDALONE_DIR})
                    for tool, folder in (("vkcube", "Graphics/"), ("sysMonApp", "DSP/"))}
        resolve = resolve or Mock(side_effect=bundles.__getitem__)
        output = io.StringIO()
        with redirect_stdout(output):
            preparation.stage_media(job, documents | {DEFINITION: {"metadata": {"name": "Example"},
                                                                   "run": {"steps": ["./run.sh"]}}},
                                    resolve, "fixture-token-name", standalone)
        return job, {item["name"]: item.get("params", {}) for item in definitions}, resolve, output.getvalue()

    def test_every_payload_has_a_media_url_and_its_consumers(self):
        config = json.loads((ROOT / ".github/ci/lava-pr-validation.json").read_text(encoding="utf-8"))
        self.assertEqual(preparation.PAYLOAD_ARCHIVES, tuple(sorted(PAYLOAD_URLS)))
        for name, url in PAYLOAD_URLS.items():
            self.assertEqual(config["media_urls"][name], url)
        # Payload consumers and staged tool consumers are separate tables.
        self.assertFalse(set(preparation.PAYLOAD_ARCHIVE_SUITES) & set(preparation.STAGED_TOOL_SUITES))
        self.assertFalse(set(preparation.PAYLOAD_ARCHIVES) & set(preparation.STAGED_TOOLS))
        for suite in CTS_SUITES:
            self.assertEqual(preparation.PAYLOAD_ARCHIVE_SUITES[suite]["archive"], "vk-gl-cts")
        for suite in HEXAGON_SUITES:
            self.assertEqual(preparation.PAYLOAD_ARCHIVE_SUITES[suite]["archive"], "hexagon-sdk-examples")
        for suite in VKCUBE_SUITES:
            self.assertEqual(preparation.staged_tool_use(suite, {})["tool"], "vkcube")
        for suite in SYSMON_SUITES:
            self.assertEqual(preparation.staged_tool_use(suite, {})["tool"], "sysMonApp")
            self.assertEqual(preparation.override_parameters(preparation.staged_tool_use(suite, {})),
                             ("SYSMON_BIN", "SYSMON_DIR"))
        self.assertNotIn(SUITE, preparation.PAYLOAD_ARCHIVE_SUITES)

    def test_consumers_share_one_extracted_tree(self):
        documents = payload_documents(CTS_SUITES) | payload_documents(HEXAGON_SUITES[:3], paths=("SDK_EXAMPLES_DIR",))
        job, params, resolve, output = self.stage(documents)
        self.assertEqual(sorted(call.args[0] for call in resolve.call_args_list),
                         ["hexagon-sdk-examples", "vk-gl-cts"])
        overlays = job["actions"][0]["deploy"]["qcomflash"]["overlays"]
        for index, name in enumerate(PAYLOAD_URLS, start=6):
            if name not in {"vk-gl-cts", "hexagon-sdk-examples"}:
                self.assertNotIn(f"testkit-{name}", overlays)
                continue
            self.assertEqual(overlays[f"testkit-{name}"], dict(
                url=PAYLOAD_URLS[name], sha256sum=str(index) * 64, headers={"QLIAuthorization": "fixture-token-name"},
                format="tar", compression="gz", path=f"/home/testkit-media/{name}"))
        for suites, name in ((CTS_SUITES, "vk-gl-cts"), (HEXAGON_SUITES[:3], "hexagon-sdk-examples")):
            for suite in suites:
                destination = f"/home/testkit-media/{name}/{name}"
                self.assertEqual(params[PurePosixPath(suite).name], {"APP_FALLBACK_DIR": destination})
                self.assertIn(f"Media staged: {PurePosixPath(suite).name} uses APP_FALLBACK_DIR={destination}", output)
        self.assertEqual(params["Baseline"], {})

    def test_a_path_the_job_names_is_kept(self):
        for override in ({"CTS_BINARY": "/opt/cts/deqp-vk"}, {"CTS_DIR": "/opt/cts"},
                         {"APP_FALLBACK_DIR": "/opt/payloads"}):
            with self.subTest(override=override):
                job, params, resolve, output = self.stage(payload_documents(CTS_SUITES[:1]), override)
                resolve.assert_not_called()
                self.assertNotIn("overlays", job["actions"][0]["deploy"]["qcomflash"])
                self.assertEqual(params["Khronos_CTS_Mustpass"], override)
                self.assertIn(f"Media not staged: Khronos_CTS_Mustpass names its own vk-gl-cts payload through "
                              f"{next(iter(override))}", output)

    def test_definition_without_the_fallback_parameter_is_not_staged(self):
        documents = payload_documents(CTS_SUITES[:1], steps=['./run.sh ${CTS_DIR:+--cts-dir "${CTS_DIR}"}'])
        for document in documents.values():
            del document["params"]["APP_FALLBACK_DIR"]
        job, params, resolve, output = self.stage(documents)
        resolve.assert_not_called()
        self.assertNotIn("overlays", job["actions"][0]["deploy"]["qcomflash"])
        self.assertIn("Media not staged: Khronos_CTS_Mustpass does not take APP_FALLBACK_DIR, "
                      "it needs the vk-gl-cts payload from the image or a pushed path", output)

    def test_declared_but_unused_fallback_parameter_fails_preparation(self):
        with self.assertRaisesRegex(ValueError, "does not consume APP_FALLBACK_DIR"):
            self.stage(payload_documents(CTS_SUITES[:1], steps=["./run.sh"]))

    def test_unhosted_payload_fails_preparation_with_its_url_and_consumers(self):
        job = template_jobs()["pre-merge-basic"]
        job["actions"][0]["deploy"]["rootfs_image"] = "image/rootfs.img"
        documents = payload_documents(HEXAGON_SUITES[:2], paths=("SDK_EXAMPLES_DIR",))
        reason = (f"Cannot stage the hexagon-sdk-examples payload from {PAYLOAD_URLS['hexagon-sdk-examples']}: "
                  "Artifact not found")
        for error in (ValueError(reason), preparation.ArtifactUnavailable(reason)):
            with self.subTest(error=type(error).__name__), self.assertRaises(ValueError) as raised:
                self.stage(documents, resolve=Mock(side_effect=error))
            consumers = ", ".join(sorted(documents))
            self.assertEqual(str(raised.exception), f"{reason}, required by {consumers}")
            # A missing payload is not a board gap, the request fails for its consumers.
            self.assertNotIsInstance(raised.exception, preparation.ArtifactUnavailable)
        for path in documents:
            job["actions"][-1]["test"]["definitions"].append(
                {"name": PurePosixPath(path).stem, "path": path, "repository": SOURCE_URL, "from": "url"})
        before = deepcopy(job)
        with self.assertRaises(ValueError), redirect_stdout(io.StringIO()):
            preparation.stage_media(job, documents | {DEFINITION: {"metadata": {"name": "Example"},
                                                                   "run": {"steps": ["./run.sh"]}}},
                                    Mock(side_effect=ValueError(reason)), "fixture-token-name")
        self.assertEqual(job, before)

    def test_vkcube_and_sysmonapp_are_standalone_tools(self):
        documents = operator_tool_documents(VKCUBE_SUITES[:1]) | payload_documents(
            SYSMON_SUITES[:2], paths=("SYSMON_BIN", "SYSMON_DIR"))
        job, params, resolve, output = self.stage(documents, standalone=("sysMonApp", "vkcube"))
        self.assertEqual(sorted(call.args[0] for call in resolve.call_args_list), ["sysMonApp", "vkcube"])
        overlays = job["actions"][0]["deploy"]["qcomflash"]["overlays"]
        for tool, folder in (("vkcube", "Graphics/"), ("sysMonApp", "DSP/")):
            self.assertEqual(overlays[f"testkit-{tool}"], dict(
                url=QLI_MEDIA + folder + tool, sha256sum="5" * 64, headers={"QLIAuthorization": "fixture-token-name"},
                format="file", path=f"{STANDALONE_DIR}/{tool}"))
        for suite in (*VKCUBE_SUITES[:1], *SYSMON_SUITES[:2]):
            self.assertEqual(params[PurePosixPath(suite).name], {"APP_FALLBACK_DIR": STANDALONE_DIR})
        # Either sysMonApp path parameter keeps the job's own payload.
        for override in ({"SYSMON_BIN": "/opt/sysMonApp"}, {"SYSMON_DIR": "/opt/sysmon"}):
            with self.subTest(override=override):
                job, params, resolve, output = self.stage(
                    payload_documents(SYSMON_SUITES[:1], paths=("SYSMON_BIN", "SYSMON_DIR")), override,
                    standalone=("sysMonApp",))
                resolve.assert_not_called()
                self.assertEqual(params["SysMonApp_Stress_Smoke"], override)


KVMTOOL_SUITES = tuple(f"Runner/suites/Virtualization/KVM/KVM_Kvmtool_Guest_{name}" for name in (
    "Validation", "Virtio_Validation", "Negative_Validation", "Concurrency", "Stability", "KPI"))
LKVM_URL = QLI_MEDIA + "Virtualization/lkvm"


def kvmtool_documents(suites, steps=None):
    """kvmtool YAMLs with LKVM and APP_FALLBACK_DIR, the runner reads APP_FALLBACK_DIR from its environment."""
    documents = {}
    for suite in suites:
        documents[f"{suite}/{PurePosixPath(suite).name}.yaml"] = {
            "metadata": {"name": PurePosixPath(suite).name, "format": "Lava-Test Test Definition 1.0"},
            "params": {"GUEST_KERNEL": None, "LKVM": None, "APP_FALLBACK_DIR": None},
            "run": {"steps": steps or [
                f"cd {suite}",
                'APP_FALLBACK_DIR="${APP_FALLBACK_DIR:-}" ./run.sh ${GUEST_KERNEL:+--kernel "${GUEST_KERNEL}"} '
                '${LKVM:+--lkvm "${LKVM}"} || true']}}
    return documents


class KvmtoolStagingTests(unittest.TestCase):
    """The operator-hosted lkvm is one standalone file for the kvmtool guest suites."""

    def stage(self, documents, params=None, resolve=None, standalone=("lkvm",)):
        job = template_jobs()["pre-merge-basic"]
        job["actions"][0]["deploy"]["rootfs_image"] = "image/rootfs.img"
        definitions = job["actions"][-1]["test"]["definitions"]
        for path in documents:
            definitions.append({"name": PurePosixPath(path).stem, "path": path, "repository": SOURCE_URL,
                                "from": "url", "params": dict(params or {})})
        bundles = {"lkvm": dict(url=LKVM_URL, sha256sum="9" * 64, bytes=4096, tools={"lkvm": STANDALONE_DIR})}
        resolve = resolve or Mock(side_effect=bundles.__getitem__)
        output = io.StringIO()
        with redirect_stdout(output):
            preparation.stage_media(job, documents | {DEFINITION: {"metadata": {"name": "Example"},
                                                                   "run": {"steps": ["./run.sh"]}}},
                                    resolve, "fixture-token-name", standalone)
        return job, {item["name"]: item.get("params", {}) for item in definitions}, resolve, output.getvalue()

    def test_consumers_are_listed_with_their_override(self):
        config = json.loads((ROOT / ".github/ci/lava-pr-validation.json").read_text(encoding="utf-8"))
        self.assertEqual(config["media_urls"]["lkvm"], LKVM_URL)
        self.assertEqual(sorted(suite for suite, use in preparation.STAGED_TOOL_SUITES.items()
                                if use["tool"] == "lkvm"), sorted(KVMTOOL_SUITES))
        for suite in KVMTOOL_SUITES:
            use = preparation.staged_tool_use(suite, {})
            self.assertEqual((use["tool"], use["override"], use["optional"]), ("lkvm", "LKVM", True))
        self.assertIsNone(preparation.staged_tool_use("Runner/suites/Virtualization/KVM/KVM_Runtime_Validation", {}))

    def test_lkvm_is_one_file_overlay_in_the_kernel_tools_folder(self):
        job, params, resolve, output = self.stage(kvmtool_documents(KVMTOOL_SUITES))
        resolve.assert_called_once_with("lkvm")
        overlays = job["actions"][0]["deploy"]["qcomflash"]["overlays"]
        self.assertNotIn("testkit-test_binaries", overlays)
        self.assertEqual(overlays["testkit-lkvm"], dict(
            url=LKVM_URL, sha256sum="9" * 64, headers={"QLIAuthorization": "fixture-token-name"},
            format="file", path=f"{STANDALONE_DIR}/lkvm"))
        for suite in KVMTOOL_SUITES:
            self.assertEqual(params[PurePosixPath(suite).name], {"APP_FALLBACK_DIR": STANDALONE_DIR})
            self.assertIn(f"Media staged: {PurePosixPath(suite).name} uses APP_FALLBACK_DIR={STANDALONE_DIR}", output)
        self.assertEqual(params["Baseline"], {})

    def test_a_path_the_job_names_is_kept(self):
        for override in ({"LKVM": "/opt/kvmtool/lkvm"}, {"APP_FALLBACK_DIR": "/opt/kvmtool"}):
            with self.subTest(override=override):
                job, params, resolve, output = self.stage(kvmtool_documents(KVMTOOL_SUITES[:2]), override)
                resolve.assert_not_called()
                self.assertNotIn("overlays", job["actions"][0]["deploy"]["qcomflash"])
                for suite in KVMTOOL_SUITES[:2]:
                    self.assertEqual(params[PurePosixPath(suite).name], override)

    def test_definition_without_the_fallback_parameter_is_not_staged(self):
        documents = kvmtool_documents(KVMTOOL_SUITES[:1], steps=['./run.sh ${LKVM:+--lkvm "${LKVM}"}'])
        for document in documents.values():
            del document["params"]["APP_FALLBACK_DIR"]
        job, params, resolve, output = self.stage(documents)
        resolve.assert_not_called()
        self.assertIn("Media not staged: KVM_Kvmtool_Guest_Validation does not take APP_FALLBACK_DIR, "
                      "it needs lkvm from the image", output)

    def test_unhosted_lkvm_fails_only_its_consumers(self):
        reason = f"Cannot download standalone lkvm from {LKVM_URL}: Artifact not found"
        with self.assertRaises(ValueError) as raised:
            self.stage(kvmtool_documents(KVMTOOL_SUITES[:2]), resolve=Mock(side_effect=ValueError(reason)))
        consumers = ", ".join(sorted(f"{suite}/{PurePosixPath(suite).name}.yaml" for suite in KVMTOOL_SUITES[:2]))
        self.assertEqual(str(raised.exception), f"{reason}, required by {consumers}")
        # A request with another staged tool but no kvmtool suite never looks lkvm up and prepares.
        vkcube = dict(url=QLI_MEDIA + "Graphics/vkcube", sha256sum="5" * 64, bytes=4096,
                      tools={"vkcube": STANDALONE_DIR})

        def resolve(name):
            if name == "lkvm":
                raise ValueError(reason)
            return vkcube

        unhosted = Mock(side_effect=resolve)
        job, params, _, output = self.stage(operator_tool_documents(VKCUBE_SUITES[:1]), resolve=unhosted,
                                            standalone=("lkvm", "vkcube"))
        unhosted.assert_called_once_with("vkcube")
        overlays = job["actions"][0]["deploy"]["qcomflash"]["overlays"]
        self.assertEqual(sorted(overlays), ["testkit-vkcube"])
        self.assertEqual(params["Vulkan_Vkcube_Validation"], {"APP_FALLBACK_DIR": STANDALONE_DIR})


GUEST_KERNEL_PRODUCER = "https://qli-prod-artifacts.qualcomm.com/qcom-prd-gh-artifacts/qualcomm-linux/meta-qcom/50703221506-1/"
GUEST_KERNEL_URL = GUEST_KERNEL_PRODUCER + "qcom-distro/fixture-board/Image"


def arm64_image(magic=b"ARM\x64", size=4096):
    """A minimal arm64 kernel Image: the 64-byte header with its magic at offset 56."""
    return bytes(56) + magic + bytes(size - 60)


class GuestKernelStagingTests(unittest.TestCase):
    """The kvmtool suites boot the flashed build's own kernel Image as their guest."""

    KERNEL = dict(url=GUEST_KERNEL_URL, sha256sum="7" * 64, bytes=4096)

    def stage(self, documents, params=None, resolve=None, tools=True):
        job = template_jobs()["pre-merge-basic"]
        job["actions"][0]["deploy"]["rootfs_image"] = "image/rootfs.img"
        definitions = job["actions"][-1]["test"]["definitions"]
        for path in documents:
            definitions.append({"name": PurePosixPath(path).stem, "path": path, "repository": SOURCE_URL,
                                "from": "url", "params": dict(params or {})})
        documents = documents | {DEFINITION: {"metadata": {"name": "Example"}, "run": {"steps": ["./run.sh"]}}}
        resolve = resolve or Mock(return_value=self.KERNEL)
        output = io.StringIO()
        with redirect_stdout(output):
            if tools:
                lkvm = dict(url=LKVM_URL, sha256sum="9" * 64, bytes=4096, tools={"lkvm": STANDALONE_DIR})
                preparation.stage_media(job, documents, Mock(return_value=lkvm), "fixture-token-name", ("lkvm",))
            preparation.stage_guest_kernels(job, documents, resolve, "fixture-token-name")
        return job, {item["name"]: item.get("params", {}) for item in definitions}, resolve, output.getvalue()

    def test_consumers_are_the_lkvm_suites(self):
        self.assertEqual(preparation.GUEST_KERNEL_SUITES, tuple(sorted(KVMTOOL_SUITES)))

    def test_url_follows_the_flashed_images_run_distro_and_machine(self):
        self.assertEqual(preparation.guest_kernel_url(dict(prefix=GUEST_KERNEL_PRODUCER), "qcom-distro",
                                                      "fixture-board"), GUEST_KERNEL_URL)
        older = GUEST_KERNEL_PRODUCER.replace("50703221506-1", "50600000000-2")
        build = dict(prefix=GUEST_KERNEL_PRODUCER, prefixes={"fixture-board": older})
        self.assertEqual(preparation.guest_kernel_url(build, "qcom-distro", "fixture-board"),
                         older + "qcom-distro/fixture-board/Image")
        # Same folder as the board's OSTree commit bundle, only the file differs.
        self.assertEqual(preparation.ostree_commit_url(build, "qcom-distro", "fixture-board", "base").rsplit("/", 1)[0],
                         preparation.guest_kernel_url(build, "qcom-distro", "fixture-board").rsplit("/", 1)[0])

    def test_kernel_and_lkvm_are_staged_together(self):
        job, params, resolve, output = self.stage(kvmtool_documents(KVMTOOL_SUITES))
        resolve.assert_called_once_with()
        overlays = job["actions"][0]["deploy"]["qcomflash"]["overlays"]
        self.assertEqual(overlays["testkit-guest-kernel"], dict(
            url=GUEST_KERNEL_URL, sha256sum="7" * 64, format="file", path="/home/testkit-media/kvm-guest/Image",
            headers={"QLIAuthorization": "fixture-token-name"}))
        self.assertEqual(overlays["testkit-lkvm"]["path"], f"{STANDALONE_DIR}/lkvm")
        for suite in KVMTOOL_SUITES:
            name = PurePosixPath(suite).name
            self.assertEqual(params[name], {"APP_FALLBACK_DIR": STANDALONE_DIR,
                                            "GUEST_KERNEL": "/home/testkit-media/kvm-guest/Image"})
            self.assertIn(f"Guest kernel staged: {name} uses GUEST_KERNEL=/home/testkit-media/kvm-guest/Image "
                          f"(flashed build kernel, SHA256 {'7' * 64})", output)
        self.assertEqual(params["Baseline"], {})

    def test_the_jobs_own_kernel_or_payload_is_kept(self):
        for override, reason in (({"GUEST_KERNEL": "/opt/guest/Image"}, "names its own guest kernel through GUEST_KERNEL"),
                                 ({"APP_FALLBACK_DIR": "/opt/kvmtool"},
                                  "names its own payload directory through APP_FALLBACK_DIR")):
            with self.subTest(override=override):
                job, params, resolve, output = self.stage(kvmtool_documents(KVMTOOL_SUITES[:1]), override)
                resolve.assert_not_called()
                self.assertNotIn("testkit-guest-kernel", job["actions"][0]["deploy"]["qcomflash"].get("overlays", {}))
                self.assertEqual(params["KVM_Kvmtool_Guest_Validation"].get("GUEST_KERNEL"),
                                 override.get("GUEST_KERNEL"))
                self.assertIn(f"Media not staged: KVM_Kvmtool_Guest_Validation {reason}", output)

    def test_definition_that_does_not_pass_the_kernel_is_not_staged(self):
        documents = kvmtool_documents(KVMTOOL_SUITES[:1], steps=[
            'APP_FALLBACK_DIR="${APP_FALLBACK_DIR:-}" ./run.sh ${LKVM:+--lkvm "${LKVM}"}'])
        job, params, resolve, output = self.stage(documents)
        resolve.assert_not_called()
        self.assertIn("Media not staged: KVM_Kvmtool_Guest_Validation does not pass GUEST_KERNEL, "
                      "it needs a guest kernel from the image", output)

    def test_other_suites_never_look_the_kernel_up(self):
        resolve = Mock(side_effect=AssertionError("resolved"))
        job, params, _, output = self.stage(operator_tool_documents(CPU_TOOL_SUITES[:1]), resolve=resolve, tools=False)
        resolve.assert_not_called()
        self.assertNotIn("overlays", job["actions"][0]["deploy"]["qcomflash"])

    def test_fastboot_job_is_left_to_the_suites_own_check(self):
        documents = kvmtool_documents(KVMTOOL_SUITES[:1])
        job = template_jobs()["pre-merge-basic"]
        job["actions"][0]["deploy"] = {"to": "fastboot", "images": {"rootfs": {
            "url": "https://example.invalid/rootfs.img", "format": "ext4", "sparse": False}}}
        job["actions"][-1]["test"]["definitions"].append(
            {"name": "KVM_Kvmtool_Guest_Validation", "path": next(iter(documents)), "repository": SOURCE_URL,
             "from": "url"})
        before = deepcopy(job)
        resolve = Mock(side_effect=AssertionError("resolved"))
        output = io.StringIO()
        with redirect_stdout(output):
            preparation.stage_guest_kernels(job, documents, resolve, "fixture-token-name")
        resolve.assert_not_called()
        self.assertEqual(job, before)
        self.assertIn("Media not staged: KVM_Kvmtool_Guest_Validation guest kernel staging needs one QDL rootfs "
                      "deployment", output.getvalue())

    def test_missing_kernel_stays_an_unavailable_artifact(self):
        missing = preparation.ArtifactUnavailable("Required artifact unavailable: /Image, HTTP 404")
        with self.assertRaises(preparation.ArtifactUnavailable):
            self.stage(kvmtool_documents(KVMTOOL_SUITES[:1]), resolve=Mock(side_effect=missing))


class GuestKernelAssetTests(unittest.TestCase):
    def pin(self, payload, pinned=None):
        def download(url, access=None, download_path=None):
            self.assertEqual(url, GUEST_KERNEL_URL)
            if download_path is None:
                return None
            Path(download_path).write_bytes(payload)
            return dict(sha256sum=hashlib.sha256(payload).hexdigest(), bytes=len(payload))

        with patch.object(preparation, "check_download", side_effect=download), redirect_stdout(io.StringIO()):
            access = {"qli_token": "a"}
            return preparation.guest_kernel_asset("guest_kernel:fixture-board", GUEST_KERNEL_URL, pinned, access, access)

    def test_arm64_image_is_pinned(self):
        image = arm64_image()
        self.assertEqual(self.pin(image), dict(sha256sum=hashlib.sha256(image).hexdigest(), bytes=len(image),
                                               url=GUEST_KERNEL_URL))

    def test_other_files_are_refused(self):
        for payload in (arm64_image(magic=b"\x7fELF"), b"short", elf_header() + bytes(64)):
            with self.subTest(payload=payload[:8]), self.assertRaisesRegex(ValueError, "not an arm64 kernel Image"):
                self.pin(payload)
        with self.assertRaisesRegex(ValueError, "changed since the original attempt"):
            self.pin(arm64_image(), pinned={"sha256sum": "0" * 64})

    def test_media_asset_routes_and_caches_kernels(self):
        cache = {}
        with patch.object(preparation, "guest_kernel_asset", return_value={"url": GUEST_KERNEL_URL}) as pin:
            for _ in range(2):
                preparation.media_asset("guest_kernel:fixture-board", {"guest_kernel:fixture-board": GUEST_KERNEL_URL},
                                        None, cache, {}, {})
        pin.assert_called_once()


class PayloadArchiveTests(unittest.TestCase):
    def inspect(self, members, name="vk-gl-cts", saved=None, urls=None):
        def download(url, access, download_path=None):
            with tarfile.open(download_path, "w:gz") as archive:
                for member, payload in members:
                    info = tarfile.TarInfo(member)
                    if payload is None:
                        info.type = tarfile.DIRTYPE
                        info.mode = 0o755
                        archive.addfile(info)
                    elif isinstance(payload, str):
                        info.type = tarfile.SYMTYPE
                        info.linkname = payload
                        archive.addfile(info)
                    else:
                        info.size = len(payload)
                        info.mode = 0o755
                        archive.addfile(info, io.BytesIO(payload))
            return dict(sha256sum="6" * 64, bytes=Path(download_path).stat().st_size)
        access = {}
        output = io.StringIO()
        with patch.object(preparation, "check_download", side_effect=download), redirect_stdout(output):
            metadata = preparation.media_asset(name, PAYLOAD_URLS if urls is None else urls, saved, {}, access, access)
        return metadata, output.getvalue()

    def test_top_directory_is_the_fallback_directory(self):
        for prefix in ("", "./"):
            with self.subTest(prefix=prefix):
                members = [(f"{prefix}vk-gl-cts", None), (f"{prefix}vk-gl-cts/deqp-vk", elf_header() + b"code"),
                           (f"{prefix}vk-gl-cts/mustpass/vk-default.txt", b"dEQP-VK.api.smoke.triangle\n")]
                if prefix:
                    members.insert(0, (".", None))
                metadata, output = self.inspect(members)
                self.assertEqual(metadata["directory"], "/home/testkit-media/vk-gl-cts/vk-gl-cts")
                self.assertEqual(metadata["url"], PAYLOAD_URLS["vk-gl-cts"])
                self.assertEqual(metadata["sha256sum"], "6" * 64)
                self.assertIn("Staged payload: vk-gl-cts at /home/testkit-media/vk-gl-cts/vk-gl-cts, "
                              "ARM64 ELF: vk-gl-cts/deqp-vk", output)

    def test_rejects_unsafe_or_misplaced_entries(self):
        elf = elf_header() + b"code"
        url = PAYLOAD_URLS["fastrpc-cpz"]
        for members, message in (
                ([("fastrpc-cpz/migrate_to_cpz", elf), ("other/libx.so", elf)],
                 "below one top directory fastrpc-cpz/, found fastrpc-cpz, other"),
                ([("cpz/migrate_to_cpz", elf)], "found cpz$"),
                ([("fastrpc-cpz/migrate_to_cpz", elf), ("README", b"text")], "README \\(a file at the archive root\\)"),
                ([("fastrpc-cpz", elf)], "fastrpc-cpz \\(a file at the archive root\\)"),
                ([("fastrpc-cpz/../../etc/passwd", b"x")], "Unsafe entry"),
                ([("/fastrpc-cpz/migrate_to_cpz", elf)], "Unsafe entry"),
                ([("fastrpc-cpz/migrate_to_cpz", elf), ("fastrpc-cpz/link", "/etc/passwd")], "Unsafe entry"),
                ([("fastrpc-cpz/README", b"text"), ("fastrpc-cpz/x86", elf_header(machine=b"\x3e\x00"))],
                 "contains no ARM64 ELF executable")):
            with self.subTest(members=[member for member, _ in members]):
                with self.assertRaisesRegex(ValueError, message) as raised:
                    self.inspect(members, name="fastrpc-cpz")
                self.assertIn(url, str(raised.exception))

    def test_missing_payload_names_its_url_once(self):
        cache = {}
        download = Mock(side_effect=preparation.ArtifactUnavailable("Artifact not found: /test/Graphics/x"))
        url = PAYLOAD_URLS["vulkan-examples"]
        with patch.object(preparation, "check_download", download), redirect_stdout(io.StringIO()):
            for _ in range(2):
                with self.assertRaises(preparation.ArtifactUnavailable) as raised:
                    preparation.media_asset("vulkan-examples", PAYLOAD_URLS, None, cache, {}, {})
                self.assertEqual(str(raised.exception), f"Cannot stage the vulkan-examples payload from {url}: "
                                                        "Artifact not found: /test/Graphics/x")
        download.assert_called_once()

    def test_reruns_keep_the_pinned_payload(self):
        members = [("hexagon-sdk-examples/calculator_plus/calculator_plus", elf_header() + b"code")]
        pinned = dict(url=PAYLOAD_URLS["hexagon-sdk-examples"], sha256sum="6" * 64)
        metadata, output = self.inspect(members, name="hexagon-sdk-examples", saved={"hexagon-sdk-examples": pinned})
        self.assertEqual(metadata["directory"], "/home/testkit-media/hexagon-sdk-examples/hexagon-sdk-examples")
        with self.assertRaisesRegex(ValueError, "media changed since the original attempt"):
            self.inspect(members, name="hexagon-sdk-examples",
                         saved={"hexagon-sdk-examples": pinned | {"sha256sum": "7" * 64}})
        with self.assertRaisesRegex(ValueError, "No vulkan-examples media bundle is pinned"):
            self.inspect(members, name="vulkan-examples", urls={})


def elf_header(machine=b"\xb7\x00", kind=b"\x02\x00"):
    """A 64-byte little-endian ELF64 header for the given e_type and e_machine."""
    return (b"\x7fELF\x02\x01\x01" + bytes(9) + kind + machine).ljust(64, b"\0")


class ToolBundleTests(unittest.TestCase):
    def inspect(self, members, saved=None):
        def download(url, access, download_path=None):
            with tarfile.open(download_path, "w:gz") as archive:
                for member, payload in members:
                    info = tarfile.TarInfo(member)
                    info.size = len(payload)
                    info.mode = 0o755
                    archive.addfile(info, io.BytesIO(payload))
            return dict(sha256sum="5" * 64, bytes=Path(download_path).stat().st_size)
        access = {}
        output = io.StringIO()
        with patch.object(preparation, "check_download", side_effect=download), redirect_stdout(output):
            metadata = preparation.media_asset("test_binaries", {"test_binaries": QLI_MEDIA + "Test_binaries.tar.gz"},
                                               saved, {}, access, access)
        return metadata, output.getvalue()

    def test_each_arm64_tool_maps_to_its_directory(self):
        metadata, output = self.inspect([("Lava_binaries/iris_v4l2_test", elf_header()),
                                         ("Lava_binaries/stressapptest", elf_header(kind=b"\x03\x00")),
                                         ("Lava_binaries/README", b"text")])
        self.assertEqual(metadata["tools"], {"iris_v4l2_test": STAGED_TOOLS_DIR, "stressapptest": STAGED_TOOLS_DIR})
        self.assertEqual(metadata["directory"], STAGED_TOOLS_DIR)
        self.assertIn("Staged tool: stressapptest at Lava_binaries/stressapptest", output)

    def test_unusable_stressapptest_is_not_offered(self):
        x86 = elf_header(machine=b"\x3e\x00")
        for members, reason in (
                ([], "0 ARM64 ELF of 0 entries: none"),
                ([("Lava_binaries/stressapptest", x86)], "0 ARM64 ELF of 1 entries: Lava_binaries/stressapptest"),
                ([("Lava_binaries/stressapptest", b"#!/bin/sh\n".ljust(64))], "0 ARM64 ELF of 1 entries"),
                ([("Lava_binaries/stressapptest", elf_header(kind=b"\x01\x00"))], "0 ARM64 ELF of 1 entries"),
                ([("a/stressapptest", elf_header()), ("b/stressapptest", elf_header())], "2 ARM64 ELF of 2 entries"),
                ([("a b/stressapptest", elf_header())], "1 ARM64 ELF of 1 entries: a b/stressapptest")):
            with self.subTest(reason=reason):
                metadata, output = self.inspect([("Lava_binaries/iris_v4l2_test", elf_header()), *members])
                self.assertEqual(metadata["tools"], {"iris_v4l2_test": STAGED_TOOLS_DIR})
                self.assertIn(f"Staged tool unavailable: stressapptest, {reason}", output)

    def test_bundle_without_the_video_tool_still_serves_stressapptest(self):
        metadata, output = self.inspect([("tools/stressapptest", elf_header())])
        self.assertEqual(metadata["tools"], {"stressapptest": "/home/testkit-media/tools/tools"})
        self.assertNotIn("directory", metadata)

    def test_duplicate_entries_cannot_replace_an_inspected_tool(self):
        x86 = elf_header(machine=b"\x3e\x00")
        for later in ("Lava_binaries/stressapptest", "./Lava_binaries/stressapptest", "Lava_binaries//stressapptest"):
            with self.subTest(later=later), self.assertRaisesRegex(
                    ValueError, "entry Lava_binaries/stressapptest occurs more than once"):
                self.inspect([("Lava_binaries/stressapptest", elf_header()), (later, x86)])

    def test_pins_from_earlier_requests_remain_valid(self):
        members = [("Lava_binaries/iris_v4l2_test", elf_header()), ("Lava_binaries/stressapptest", elf_header())]
        current, _ = self.inspect(members)
        legacy = {key: current[key] for key in ("url", "sha256sum", "bytes", "expanded_bytes", "directory")}
        self.assertEqual(self.inspect(members, saved={"test_binaries": legacy})[0], current)
        for key, value in (("sha256sum", "6" * 64), ("directory", "/home/testkit-media/tools/other")):
            with self.subTest(key=key), self.assertRaisesRegex(ValueError, "media changed since the original attempt"):
                self.inspect(members, saved={"test_binaries": legacy | {key: value}})


class StandaloneToolTests(unittest.TestCase):
    URLS = {"test_binaries": QLI_MEDIA + "Test_binaries.tar.gz", "stressapptest": STANDALONE_URL}

    def inspect(self, payload=None, saved=None, error=None, urls=None, dispatcher=None, cache=None):
        """Resolve the standalone tool from a fake download of payload or a download error."""
        calls = []

        def download(url, access, download_path=None):
            calls.append((url, access, download_path is not None))
            if error:
                raise error
            if download_path is None:
                return None
            Path(download_path).write_bytes(payload)
            return dict(sha256sum=hashlib.sha256(payload).hexdigest(), bytes=len(payload))
        access = {}
        output = io.StringIO()
        with patch.object(preparation, "check_download", side_effect=download), redirect_stdout(output):
            metadata = preparation.media_asset("stressapptest", self.URLS if urls is None else urls, saved,
                                               {} if cache is None else cache, access,
                                               access if dispatcher is None else dispatcher)
        return metadata, output.getvalue(), calls

    def test_arm64_executable_is_pinned_and_mapped_to_the_kernel_tools_directory(self):
        for kind in (b"\x02\x00", b"\x03\x00"):
            with self.subTest(kind=kind):
                payload = elf_header(kind=kind) + b"code"
                metadata, output, calls = self.inspect(payload)
                self.assertEqual(metadata, dict(sha256sum=hashlib.sha256(payload).hexdigest(), bytes=len(payload),
                                                url=STANDALONE_URL, tools={"stressapptest": STANDALONE_DIR}))
                self.assertEqual(calls, [(STANDALONE_URL, {}, True)])
                self.assertIn(f"Staged tool: stressapptest at {STANDALONE_URL}", output)
                self.assertIn(f"Media verified: stressapptest, {len(payload)} bytes", output)

    def test_unusable_binary_is_rejected_with_its_url(self):
        for payload, found in (
                (elf_header(machine=b"\x3e\x00"), "ELF class 2, data 1, type 0x0002, machine 0x003e"),
                (b"#!/bin/sh\nexec stressapptest\n".ljust(64), "not an ELF file"),
                (elf_header(kind=b"\x01\x00"), "type 0x0001, machine 0x00b7"),
                (b"\x7fELF\x01\x01\x01" + bytes(9) + b"\x02\x00\xb7\x00" + bytes(44), "ELF class 1"),
                (b"\x7fELF\x02\x01\x01", "a truncated ELF of 7 bytes")):
            with self.subTest(found=found):
                cache = {}
                with self.assertRaisesRegex(ValueError, f"^Standalone stressapptest at {STANDALONE_URL} is not "
                                                        f"an ARM64 ELF executable \\(.*{found}"):
                    self.inspect(payload, cache=cache)
                # One rejection serves every board and variant without another download.
                with self.assertRaisesRegex(ValueError, "not an ARM64 ELF executable"):
                    metadata, output, calls = self.inspect(error=AssertionError("downloaded again"), cache=cache)

    def test_download_failure_names_the_url(self):
        for error in (RuntimeError("Artifact access denied: /qli-prd-kernel-gh-artifacts/test/Kernel/stressapptest, "
                                   "HTTP 403"),
                      preparation.ArtifactUnavailable("Required artifact unavailable: /x, HTTP 404"),
                      ValueError("Empty or incomplete media download: /x")):
            with self.subTest(error=error), self.assertRaisesRegex(
                    ValueError, f"^Cannot download standalone stressapptest from {STANDALONE_URL}: {error}"):
                self.inspect(error=error)

    def test_presigned_url_is_refused_by_the_shared_download_path(self):
        with self.assertRaisesRegex(ValueError, "Cannot download standalone stressapptest .*not a pre-signed URL"), \
                redirect_stdout(io.StringIO()):
            preparation.media_asset("stressapptest", {"stressapptest": STANDALONE_URL + "?X-Amz-Signature=abc"},
                                    None, {}, {"qli_token": "t"}, {"qli_token": "t"})

    def test_dispatcher_credentials_are_checked_first(self):
        payload = elf_header()
        metadata, output, calls = self.inspect(payload, dispatcher={"qli_token": "dispatcher"})
        self.assertEqual(calls, [(STANDALONE_URL, {"qli_token": "dispatcher"}, False), (STANDALONE_URL, {}, True)])

    def test_reruns_reuse_the_pinned_binary(self):
        payload = elf_header() + b"code"
        current, _, _ = self.inspect(payload)
        pinned = {key: current[key] for key in ("url", "sha256sum", "bytes")}
        # The pinned URL wins over a later configuration.
        metadata, _, calls = self.inspect(payload, saved={"stressapptest": pinned},
                                          urls={"stressapptest": QLI_MEDIA + "Kernel/other"})
        self.assertEqual(metadata, current)
        self.assertEqual([call[0] for call in calls], [STANDALONE_URL])
        with self.assertRaisesRegex(ValueError, f"Standalone stressapptest at {STANDALONE_URL} changed since "
                                                "the original attempt"):
            self.inspect(payload + b"rebuilt", saved={"stressapptest": pinned})

    def test_rerun_without_a_pinned_url_needs_a_new_run(self):
        with self.assertRaisesRegex(ValueError, "No stressapptest media bundle is pinned"):
            self.inspect(elf_header(), urls={})

    def test_request_media_urls_select_the_tool_source(self):
        config = json.loads((ROOT / ".github/ci/lava-pr-validation.json").read_text(encoding="utf-8"))
        self.assertEqual(config["media_urls"]["stressapptest"], STANDALONE_URL)
        for tool in ("idregs-arm64", "tee-shm-reclaim"):
            self.assertEqual(config["media_urls"][tool], QLI_MEDIA + "Kernel/" + tool)
        self.assertEqual(config["media_urls"]["vkcube"], QLI_MEDIA + "Graphics/vkcube")
        self.assertEqual(config["media_urls"]["sysMonApp"], QLI_MEDIA + "DSP/sysMonApp")
        self.assertEqual(config["media_urls"]["lkvm"], QLI_MEDIA + "Virtualization/lkvm")
        self.assertEqual(preparation.standalone_tool_names(config["media_urls"]), STANDALONE_TOOLS)
        # tflite-run has a URL but no consumer suite yet, so it is not a staged tool.
        self.assertEqual(config["media_urls"]["tflite-run"], QLI_MEDIA + "AI_ML/tflite-run")
        self.assertNotIn("tflite-run", preparation.STAGED_TOOLS)
        # Requests saved before the standalone URL keep the test_binaries lookup.
        legacy = {key: value for key, value in config["media_urls"].items() if key != "stressapptest"}
        self.assertEqual(preparation.standalone_tool_names(legacy), ("idregs-arm64", "lkvm", "sysMonApp",
                                                                     "tee-shm-reclaim", "vkcube"))
        legacy = {key: value for key, value in legacy.items() if key not in STANDALONE_TOOLS}
        self.assertEqual(preparation.standalone_tool_names(legacy), ())
        self.assertEqual(preparation.standalone_tool_names({}), ())


class TestkitDeclaration(unittest.TestCase):
    def test_declarations(self):
        self.assertEqual(preparation.testkit_declaration({}, "x.yaml"), {})
        reboot = {"mode": "warm"}
        self.assertEqual(preparation.testkit_declaration({"testkit": {"reboot": reboot}}, "x.yaml"), {"reboot": reboot})
        for bad in ({}, {"unknown": {}}, {"reboot": "warm"}, ["reboot"]):
            with self.assertRaisesRegex(ValueError, "testkit may contain only ostree_commit, reboot, upgrade mappings"):
                preparation.testkit_declaration({"testkit": bad}, "x.yaml")

    def test_registered_key(self):
        preparation.TESTKIT_KEYS.add("example")
        try:
            document = {"testkit": {"example": {"a": 1}}}
            self.assertEqual(preparation.testkit_declaration(document, "x.yaml"), {"example": {"a": 1}})
            self.assertIsNone(preparation.reboot_declaration(document, "x.yaml"))
        finally:
            preparation.TESTKIT_KEYS.discard("example")

OSTREE_SUITE = "Runner/suites/System/OSTree_Commit_Example"
OSTREE_YAML = f"{OSTREE_SUITE}/OSTree_Commit_Example.yaml"
PRODUCER = "https://qli-prod-artifacts.qualcomm.com/qcom-prd-gh-artifacts/qualcomm-linux/meta-qcom/50703221506-1/"
COMMIT = "c0" * 32


def ostree_documents(variants=("proprietary",), reboot=None, params=None, steps=None):
    """An OSTree commit suite YAML that passes one OSTREE_COMMIT_<VARIANT> param per variant."""
    names = [preparation.ostree_commit_parameter(variant) for variant in variants]
    document = {"metadata": {"name": "OSTree_Commit_Example", "format": "Lava-Test Test Definition 1.0"},
                "testkit": {"ostree_commit": {"variants": list(variants)}},
                "params": {name: None for name in names} if params is None else params,
                "run": {"steps": steps or [f"cd {OSTREE_SUITE}"] +
                        [f'./run.sh --commit "${{{name}}}" || true' for name in names]}}
    if reboot:
        document["testkit"]["reboot"] = reboot
        document["params"].update(PHASE="arm", STATE_DIR=None)
        if reboot.get("cycles"):
            document["params"][reboot["cycles"]] = "2"
        document["run"]["steps"][-1] = (document["run"]["steps"][-1][:-len(" || true")] +
                                        ' --phase "${PHASE}" --state-dir "${STATE_DIR}" || true')
    return {OSTREE_YAML: document, DEFINITION: {"metadata": {"name": "Example"}, "run": {"steps": ["./run.sh"]}}}


def ostree_bundle(folder, refs=None, commits=(COMMIT,), mode="archive-z2", extra=(), raw=None):
    """A zstd-compressed tar of an archive-mode OSTree repository, as image_types_ostree.bbclass publishes it."""
    folder.mkdir(parents=True, exist_ok=True)
    tar_path, zst_path = folder / "repo.tar", folder / "repo.tar.zst"
    refs = {"fixture-board": COMMIT} if refs is None else refs
    with tarfile.open(tar_path, "w") as archive:
        def add(name, payload=b"", kind=tarfile.REGTYPE, **fields):
            info = tarfile.TarInfo(name)
            info.type, info.size = kind, len(payload) if kind == tarfile.REGTYPE else 0
            for key, value in fields.items():
                setattr(info, key, value)
            archive.addfile(info, io.BytesIO(payload) if kind == tarfile.REGTYPE else None)
        add(".", kind=tarfile.DIRTYPE, mode=0o755)
        add("./config", f"[core]\nrepo_version=1\nmode={mode}\n".encode())
        for ref, checksum in refs.items():
            add(f"./refs/heads/{ref}", checksum.encode() + b"\n")
        for checksum in commits:
            add(f"./objects/{checksum[:2]}/{checksum[2:]}.commit", b"commit")
            add(f"./objects/{checksum[:2]}/{'ab' * 31}.dirtree", b"tree")
        for name, kind, fields in extra:
            add(name, b"x" if kind == tarfile.REGTYPE else b"", kind, **fields)
    if raw is not None:
        zst_path.write_bytes(raw)
    else:
        subprocess.run(["zstd", "-q", "-f", "-o", str(zst_path), str(tar_path)], check=True)
    return zst_path.read_bytes()


class OstreeCommitDeclarationTests(unittest.TestCase):
    def test_declared_variants_and_reboot_are_returned(self):
        reboot = {"mode": "warm", "minutes": 9, "cycles": "CYCLES"}
        documents = ostree_documents(("base", "proprietary"), reboot=reboot)
        document = documents[OSTREE_YAML]
        self.assertIn("ostree_commit", preparation.TESTKIT_KEYS)
        self.assertEqual(preparation.ostree_commit_variants(document, OSTREE_YAML), ("base", "proprietary"))
        self.assertEqual(preparation.reboot_declaration(document, OSTREE_YAML), reboot)
        plain = documents[DEFINITION]
        self.assertEqual(preparation.ostree_commit_variants(plain, DEFINITION), ())
        self.assertIsNone(preparation.reboot_declaration(plain, DEFINITION))

    def test_variants_map_to_the_published_image_names(self):
        self.assertEqual(preparation.OSTREE_COMMIT_IMAGES, {"base": "qcom-multimedia-image",
                                                            "proprietary": "qcom-multimedia-proprietary-image"})
        self.assertEqual(preparation.ostree_commit_parameter("proprietary"), "OSTREE_COMMIT_PROPRIETARY")

    def test_invalid_declarations_are_rejected(self):
        base = ostree_documents()[OSTREE_YAML]
        cases = []
        for variants in ([], ["overlay"], ["base", "base"], "base", [1]):
            document = deepcopy(base)
            document["testkit"]["ostree_commit"]["variants"] = variants
            cases.append((document, "variants must be a nonempty list"))
        document = deepcopy(base)
        document["testkit"]["ostree_commit"]["image"] = "x"
        cases.append((document, "variants must be a nonempty list"))
        document = deepcopy(base)
        document["testkit"]["install"] = {}
        cases.append((document, "only ostree_commit, reboot, upgrade mappings"))
        document = deepcopy(base)
        document["testkit"] = {}
        cases.append((document, "only ostree_commit, reboot, upgrade mappings"))
        cases.append((ostree_documents(params={})[OSTREE_YAML], "declare the OSTREE_COMMIT_PROPRIETARY param"))
        cases.append((ostree_documents(steps=["./run.sh"])[OSTREE_YAML], "pass it in run.steps"))
        for document, message in cases:
            with self.subTest(message=message, declaration=document["testkit"]), \
                    self.assertRaisesRegex(ValueError, message):
                preparation.ostree_commit_variants(document, OSTREE_YAML)


class OstreeCommitUrlTests(unittest.TestCase):
    def test_bundle_url_follows_the_flashed_images_run_distro_and_machine(self):
        gh = Mock()
        steps = [{"name": name, "conclusion": "success"} for name in (
            "Kas build images", "Stage build artifacts for publishing", "Upload artifacts to S3 bucket")]
        gh.pages.return_value = [dict(name="build / rb3gen2-core-kit/qcom-distro-catchall", run_attempt=1, id=77,
                                      status="completed", conclusion="success", steps=steps,
                                      html_url="https://github.com/example/run/job/77")]
        run = dict(id=50703221506, run_attempt=1)
        config = {"artifact_prefix": PRODUCER[:-len("50703221506-1/")]}
        for image in preparation.OSTREE_COMMIT_IMAGES.values():
            prefix, urls, unavailable, jobs = preparation.board_images(
                gh, "/repos/example/actions", config, run, ["rb3gen2-core-kit"], "qcom-distro-catchall", image)
            self.assertEqual((prefix, unavailable, jobs), (PRODUCER, {}, {"rb3gen2-core-kit": 77}))
            build = dict(prefix=prefix, images=urls)
            variant = next(key for key, value in preparation.OSTREE_COMMIT_IMAGES.items() if value == image)
            commit = preparation.ostree_commit_url(build, "qcom-distro-catchall", "rb3gen2-core-kit", variant)
            self.assertEqual(commit, PRODUCER + f"qcom-distro-catchall/rb3gen2-core-kit/{image}-rb3gen2-core-kit"
                                                ".rootfs.ostreecommit.tar.zst")
            # Same run, distro and machine as the flashed image, only the file type differs.
            self.assertEqual(commit.replace(".rootfs.ostreecommit.tar.zst", ".rootfs.qcomflash.tar.gz"),
                             urls["rb3gen2-core-kit"])

    def test_fallback_boards_use_their_own_producer_run(self):
        older = PRODUCER.replace("50703221506-1", "50600000000-2")
        build = dict(prefix=PRODUCER, prefixes={"fixture-board": older, "other-board": PRODUCER})
        self.assertTrue(preparation.ostree_commit_url(build, "qcom-distro-catchall", "fixture-board", "base")
                        .startswith(older + "qcom-distro-catchall/fixture-board/qcom-multimedia-image-"))
        self.assertTrue(preparation.ostree_commit_url(build, "qcom-distro-catchall", "new-board", "base")
                        .startswith(PRODUCER))
        build.update(id=1, attempt=1, url="https://example.invalid/run", image_jobs={"fixture-board": 5},
                     fallbacks={"fixture-board": dict(id=50600000000, attempt=2, url="https://example.invalid/older")})
        self.assertEqual(preparation.producer_job_reference(build, "fixture-board"),
                         "producer run 50600000000-2, job https://example.invalid/older/job/5")


class OstreeCommitBundleTests(unittest.TestCase):
    NAME = "ostree_commit:fixture-board:proprietary"
    URL = PRODUCER + "qcom-distro-catchall/fixture-board/qcom-multimedia-proprietary-image-fixture-board.rootfs.ostreecommit.tar.zst"

    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.folder = Path(temporary.name)

    def inspect(self, payload, saved=None, cache=None, error=None):
        def download(url, access, download_path=None):
            self.assertEqual(url, self.URL)
            if error:
                raise error
            if download_path is not None:
                Path(download_path).write_bytes(payload)
                return dict(sha256sum=hashlib.sha256(payload).hexdigest(), bytes=len(payload))
        access = {"qli_token": "fixture-secret"}
        with patch.object(preparation, "check_download", side_effect=download) as fetch, \
                redirect_stdout(io.StringIO()):
            metadata = preparation.media_asset(self.NAME, {self.NAME: self.URL}, saved,
                                               {} if cache is None else cache, access, access)
        fetch.assert_called_once()
        return metadata

    def test_bundle_is_pinned_with_its_ref_and_commit(self):
        payload = ostree_bundle(self.folder / "ok")
        metadata = self.inspect(payload)
        self.assertEqual(metadata["ref"], "fixture-board")
        self.assertEqual(metadata["checksum"], COMMIT)
        self.assertEqual(metadata["refs"], {"fixture-board": COMMIT})
        self.assertEqual(metadata["commits"], 1)
        self.assertEqual(metadata["sha256sum"], hashlib.sha256(payload).hexdigest())
        self.assertNotIn("fixture-secret", json.dumps(metadata))
        # A rerun keeps the pinned bundle and refuses a changed one.
        self.assertEqual(self.inspect(payload, saved={self.NAME: metadata}), metadata)
        changed = ostree_bundle(self.folder / "changed", refs={"fixture-board": "d1" * 32}, commits=("d1" * 32,))
        with self.assertRaisesRegex(ValueError, "changed since the original attempt"):
            self.inspect(changed, saved={self.NAME: metadata})

    def test_a_bundle_with_several_refs_is_refused(self):
        # The suites receive only the path and use the bundle's only ref.
        other = "e2" * 32
        payload = ostree_bundle(self.folder / "two", refs={"fixture-board": COMMIT, "other": other},
                                commits=(COMMIT, other))
        with self.assertRaisesRegex(ValueError, "has refs fixture-board, other, expected the one OSTREE_BRANCHNAME ref"):
            self.inspect(payload)

    def test_malformed_bundles_are_rejected(self):
        other = "e2" * 32
        for name, payload, message in (
                ("ambiguous", dict(refs={"a": COMMIT, "b": COMMIT}), "expected the one OSTREE_BRANCHNAME ref"),
                ("norefs", dict(refs={}), "has refs none"),
                ("dangling", dict(refs={"fixture-board": other}), "which the bundle lacks"),
                ("notcommit", dict(refs={"fixture-board": "main"}), "not a commit checksum"),
                ("bare", dict(mode="bare"), "not an archive-mode OSTree repository"),
                ("symlink", dict(extra=[("./objects/link", tarfile.SYMTYPE, {"linkname": "/etc"})]), "Unsafe entry"),
                ("absolute", dict(extra=[("/etc/passwd", tarfile.REGTYPE, {})]), "Unsafe entry"),
                ("setuid", dict(extra=[("./tmp/x", tarfile.REGTYPE, {"mode": 0o4755})]), "Unsafe entry"),
                ("corrupt", dict(raw=b"(\xb5/\xfd" + b"\0" * 32), "")):
            with self.subTest(name=name), self.assertRaisesRegex(ValueError, message):
                self.inspect(ostree_bundle(self.folder / name, **payload))

    def test_missing_bundle_stays_an_unavailable_artifact(self):
        cache = {}
        missing = preparation.ArtifactUnavailable("Required artifact unavailable: /x, HTTP 404")
        for _ in range(2):
            with self.assertRaises(preparation.ArtifactUnavailable):
                self.inspect(b"", cache=cache, error=missing) if not cache else \
                    preparation.media_asset(self.NAME, {}, None, cache, {}, {})
        denied = RuntimeError("Artifact access denied: /x, HTTP 403")
        with self.assertRaises(ValueError) as raised:
            self.inspect(b"", error=denied)
        self.assertNotIsInstance(raised.exception, preparation.ArtifactUnavailable)


class OstreeCommitStagingTests(unittest.TestCase):
    BUNDLES = {variant: dict(url=PRODUCER + f"qcom-distro-catchall/fixture-board/{image}-fixture-board"
                                            ".rootfs.ostreecommit.tar.zst",
                             sha256sum=str(index) * 64, ref="fixture-board", checksum=COMMIT)
               for index, (variant, image) in enumerate(preparation.OSTREE_COMMIT_IMAGES.items(), 1)}

    def job(self, documents, params=None, reboot=False):
        job = template_jobs()["pre-merge-basic"]
        job["actions"][0]["deploy"]["rootfs_image"] = "image/rootfs.img"
        if reboot:
            jobs = {"pre-merge-basic": job}
            manifest = preparation.append_tests(
                jobs, {OSTREE_SUITE: [OSTREE_YAML]}, documents, {OSTREE_SUITE: [OSTREE_YAML]},
                {}, RebootPreparationTests.config, SOURCE_URL, include_meta_qcom=False, ostree_image=True)
            self.assertEqual(manifest[0]["disposition"], "added with warm reboot")
            return manifest, jobs
        job["actions"][-1]["test"]["definitions"].append(
            {"name": "OSTree_Commit_Example", "path": OSTREE_YAML, "repository": SOURCE_URL, "from": "url",
             "params": dict(params or {})})
        return job

    def stage(self, job, documents):
        resolve = Mock(side_effect=self.BUNDLES.__getitem__)
        output = io.StringIO()
        with redirect_stdout(output):
            preparation.stage_ostree_commits(job, documents, resolve, "fixture-token-name")
        self.output = output.getvalue()
        return resolve

    def test_declared_variants_are_staged_as_authenticated_file_overlays(self):
        documents = ostree_documents(("base", "proprietary"))
        job = self.job(documents)
        resolve = self.stage(job, documents)
        self.assertEqual(sorted(call.args[0] for call in resolve.call_args_list), ["base", "proprietary"])
        overlays = job["actions"][0]["deploy"]["qcomflash"]["overlays"]
        for variant, image in preparation.OSTREE_COMMIT_IMAGES.items():
            overlay = overlays[f"testkit-ostree-commit-{variant}"]
            path = f"/home/testkit-media/ostree/{image}-fixture-board.rootfs.ostreecommit.tar.zst"
            self.assertEqual(overlay, dict(url=self.BUNDLES[variant]["url"], sha256sum=self.BUNDLES[variant]["sha256sum"],
                                           format="file", path=path, headers={"QLIAuthorization": "fixture-token-name"}))
        definition = preparation.entries(job)[-1]
        self.assertEqual(definition["params"], {
            "OSTREE_COMMIT_BASE": overlays["testkit-ostree-commit-base"]["path"],
            "OSTREE_COMMIT_PROPRIETARY": overlays["testkit-ostree-commit-proprietary"]["path"]})
        self.assertEqual(preparation.entries(job)[0].get("params", {}), {})
        self.assertIn(f"(ref fixture-board, commit {COMMIT})", self.output)
        # The hand-off binds the staged directory on OSTree boots.
        preparation.prepare_ostree_handoff(job)
        login = job["actions"][2]["boot"]["auto_login"]["login_commands"]
        self.assertTrue(any("destination=/home/testkit-media" in command for command in login))
        self.assertNotIn("fixture-secret", yaml.safe_dump(job))

    def test_every_reboot_phase_receives_the_staged_path(self):
        documents = ostree_documents(reboot={"mode": "warm", "minutes": 9, "cycles": "CYCLES"})
        manifest, jobs = self.job(documents, reboot=True)
        job = next(iter(jobs.values()))
        self.stage(job, documents)
        phases = [item for item in preparation.entries(job) if item["path"] == OSTREE_YAML]
        self.assertEqual([item["params"]["PHASE"] for item in phases], ["arm", "verify", "verify"])
        self.assertEqual({item["params"]["OSTREE_COMMIT_PROPRIETARY"] for item in phases},
                         {"/home/testkit-media/ostree/qcom-multimedia-proprietary-image-fixture-board"
                          ".rootfs.ostreecommit.tar.zst"})

    def test_explicit_path_is_kept_and_plain_jobs_are_unchanged(self):
        documents = ostree_documents()
        job = self.job(documents, params={"OSTREE_COMMIT_PROPRIETARY": "/data/commit.tar.zst"})
        before = deepcopy(job)
        resolve = self.stage(job, documents)
        resolve.assert_not_called()
        self.assertEqual(job, before)
        self.assertIn("sets OSTREE_COMMIT_PROPRIETARY=/data/commit.tar.zst", self.output)
        plain = template_jobs()["pre-merge-basic"]
        self.stage(plain, documents)
        self.assertEqual(plain, template_jobs()["pre-merge-basic"])

    def test_a_job_without_one_qdl_rootfs_is_refused_unchanged(self):
        documents = ostree_documents()
        job = self.job(documents)
        del job["actions"][0]["deploy"]["rootfs_image"]
        before = deepcopy(job)
        with self.assertRaisesRegex(ValueError, "one QDL rootfs deployment"):
            self.stage(job, documents)
        self.assertEqual(job, before)


class OstreeCommitSelectionTests(unittest.TestCase):
    def append(self, documents, ostree_image):
        jobs = template_jobs()
        output = io.StringIO()
        with redirect_stdout(output):
            manifest = preparation.append_tests(jobs, {OSTREE_SUITE: [OSTREE_YAML]}, documents,
                                                {OSTREE_SUITE: [OSTREE_YAML]}, {}, RebootPreparationTests.config,
                                                SOURCE_URL, include_meta_qcom=False, ostree_image=ostree_image)
        return jobs, manifest, output.getvalue()

    def test_non_ostree_images_exclude_the_suite_visibly(self):
        jobs, manifest, output = self.append(ostree_documents(), ostree_image=False)
        self.assertEqual(jobs, {})
        self.assertEqual(manifest[0]["disposition"], "excluded: " + preparation.OSTREE_IMAGE_REQUIRED)
        self.assertEqual(preparation.OSTREE_IMAGE_REQUIRED, "OSTree suites need an OSTree (qcom-distro-catchall) image")
        self.assertIn(preparation.OSTREE_IMAGE_REQUIRED, output)

    def test_ostree_images_append_the_suite(self):
        jobs, manifest, _ = self.append(ostree_documents(), ostree_image=True)
        self.assertEqual(manifest[0]["disposition"], "appended")
        self.assertEqual([item["path"] for item in preparation.entries(jobs["pre-merge-basic"])][-1], OSTREE_YAML)


UPGRADE_SUITE = "Runner/suites/System/Upgrade_Example"
UPGRADE_YAML = f"{UPGRADE_SUITE}/Upgrade_Example.yaml"
PRODUCER_ROOT = "https://qli-prod-artifacts.qualcomm.com/qcom-prd-gh-artifacts/qualcomm-linux/meta-qcom/"
FROM_RUN, TO_RUN = 50703221506, 50803221506


def upgrade_documents(upgrade=None, params=None, steps=None):
    """An upgrade suite YAML that passes every UPGRADE_* param it declares."""
    upgrade = {"ostree": ["base", "proprietary"], "capsule": True} if upgrade is None else upgrade
    names = [preparation.upgrade_parameter(variant) for variant in upgrade.get("ostree", [])]
    names += ["UPGRADE_CAPSULE"] if upgrade.get("capsule") else []
    names += ["UPGRADE_FROM", "UPGRADE_TO"]
    defaults = {name: None for name in names} | ({"UPGRADE_CAPSULE": "image"} if upgrade.get("capsule") else {})
    document = {"metadata": {"name": "Upgrade_Example", "format": "Lava-Test Test Definition 1.0"},
                "testkit": {"upgrade": upgrade},
                "params": defaults if params is None else params,
                "run": {"steps": steps or [f"cd {UPGRADE_SUITE}",
                                           "./run.sh " + " ".join(f'--x "${{{name}}}"' for name in names)]}}
    return {UPGRADE_YAML: document, DEFINITION: {"metadata": {"name": "Example"}, "run": {"steps": ["./run.sh"]}}}


def upgrade_build(to_run=TO_RUN, created="2026-12-28T00:00:00Z", explicit_created=None, unavailable=None):
    """A select_build result for the TO run."""
    created = explicit_created or created
    return dict(id=to_run, attempt=1, prefix=f"{PRODUCER_ROOT}{to_run}-1/", url=f"https://example/{to_run}",
                created_at=created, prefixes={"fixture-board": f"{PRODUCER_ROOT}{to_run}-1/"}, fallbacks={},
                image_jobs={"fixture-board": 88}, unavailable_images=unavailable or {})


def fmp_capsule(guid=None, image_size=None, header_size=32):
    """A minimal EFI_CAPSULE_HEADER followed by a payload, as generate_capsule.py lays it out."""
    payload = b"\x00" * 64
    size = header_size + len(payload)
    guid = preparation.EFI_FMP_CAPSULE_GUID if guid is None else guid
    return (guid + header_size.to_bytes(4, "little") + (0x10000).to_bytes(4, "little") +
            (size if image_size is None else image_size).to_bytes(4, "little") +
            b"\x00" * (header_size - 28) + payload)


class UpgradeDeclarationTests(unittest.TestCase):
    def test_valid_declarations(self):
        self.assertIn("upgrade", preparation.TESTKIT_KEYS)
        for upgrade, expected in (({"ostree": ["proprietary"], "capsule": True}, (("proprietary",), True)),
                                  ({"ostree": ["base", "proprietary"]}, (("base", "proprietary"), False)),
                                  ({"capsule": True}, ((), True))):
            with self.subTest(upgrade=upgrade):
                document = upgrade_documents(upgrade)[UPGRADE_YAML]
                self.assertEqual(preparation.upgrade_declaration(document, UPGRADE_YAML),
                                 dict(ostree=expected[0], capsule=expected[1]))
        self.assertEqual(preparation.upgrade_declaration(upgrade_documents()[DEFINITION], DEFINITION), {})
        self.assertEqual(preparation.upgrade_parameter("proprietary"), "UPGRADE_OSTREE_PROPRIETARY")

    def test_invalid_declarations_are_rejected(self):
        for upgrade in ({}, {"ostree": []}, {"ostree": ["unknown"]}, {"ostree": ["base", "base"]},
                        {"capsule": False}, {"capsule": "yes"}, {"ostree": ["base"], "image": "x"},
                        {"ostree": "base"}):
            with self.subTest(upgrade=upgrade), self.assertRaisesRegex(ValueError, "testkit.upgrade takes"):
                document = upgrade_documents({"ostree": ["base"]})[UPGRADE_YAML]
                document["testkit"]["upgrade"] = upgrade
                preparation.upgrade_declaration(document, UPGRADE_YAML)
        with self.assertRaisesRegex(ValueError, "testkit may contain only"):
            preparation.upgrade_declaration({"testkit": {"upgrade": []}}, UPGRADE_YAML)
        for missing in ("UPGRADE_CAPSULE", "UPGRADE_TO", "UPGRADE_OSTREE_PROPRIETARY"):
            with self.subTest(missing=missing):
                document = upgrade_documents()[UPGRADE_YAML]
                document["run"]["steps"][-1] = document["run"]["steps"][-1].replace(f"${{{missing}}}", "x")
                with self.assertRaisesRegex(ValueError, f"must declare the {missing} param and pass it"):
                    preparation.upgrade_declaration(document, UPGRADE_YAML)

    def test_nightly_run_names_the_flashed_and_upgrade_runs(self):
        for value, expected in (("", ("", "")), (" 12 ", ("12", "")), ("12-1..34", ("12-1", "34")),
                                ("..34-2", ("", "34-2"))):
            with self.subTest(value=value):
                self.assertEqual(preparation.image_runs(value), expected)
        with self.assertRaisesRegex(ValueError, "needs the TO run"):
            preparation.image_runs("12..")
        with self.assertRaisesRegex(ValueError, "same run twice"):
            preparation.image_runs("12..12")


class CapsuleAssetTests(unittest.TestCase):
    URL = PRODUCER_ROOT + f"{TO_RUN}-1/nodistro/fixture-board/firmware-qcom-capsule.cap"

    def pin(self, payload, pinned=None):
        def download(url, access=None, download_path=None):
            self.assertEqual(url, self.URL)
            if download_path is None:
                return None
            Path(download_path).write_bytes(payload)
            return dict(sha256sum=hashlib.sha256(payload).hexdigest(), bytes=len(payload))

        with patch.object(preparation, "check_download", side_effect=download), redirect_stdout(io.StringIO()):
            access = {"qli_token": "a"}
            return preparation.capsule_asset("upgrade_capsule:fixture-board", self.URL, pinned, access, access)

    def test_fmp_capsule_is_pinned(self):
        capsule = fmp_capsule()
        self.assertEqual(self.pin(capsule), dict(sha256sum=hashlib.sha256(capsule).hexdigest(), bytes=len(capsule),
                                                 url=self.URL))

    def test_other_files_are_refused(self):
        for payload, message in ((fmp_capsule(guid=b"\x01" * 16), "not a UEFI firmware management capsule"),
                                 (b"short", "not a UEFI firmware management capsule"),
                                 (fmp_capsule(image_size=4096), "capsule header gives 4096 bytes"),
                                 (fmp_capsule(header_size=24), "header 24")):
            with self.subTest(message=message), self.assertRaisesRegex(ValueError, message):
                self.pin(payload)
        with self.assertRaisesRegex(ValueError, "changed since the original attempt"):
            self.pin(fmp_capsule(), pinned={"sha256sum": "0" * 64})

    def test_media_asset_routes_and_caches_capsules(self):
        cache = {}
        with patch.object(preparation, "capsule_asset", return_value={"url": self.URL}) as pin:
            for _ in range(2):
                preparation.media_asset("upgrade_capsule:fixture-board", {"upgrade_capsule:fixture-board": self.URL},
                                        None, cache, {}, {})
        pin.assert_called_once()


class UpgradeStagingTests(unittest.TestCase):
    BUNDLE = dict(url=PRODUCER_ROOT + f"{TO_RUN}-1/qcom-distro-catchall/fixture-board/"
                  "qcom-multimedia-proprietary-image-fixture-board.rootfs.ostreecommit.tar.zst", sha256sum="b" * 64)
    CAPSULE = dict(url=PRODUCER_ROOT + f"{TO_RUN}-1/qcom-distro-catchall/fixture-board/firmware-qcom-capsule.cap",
                   sha256sum="c" * 64)

    def job(self, documents, params=None, reboot=False):
        jobs = template_jobs()
        jobs["pre-merge-basic"]["actions"][0]["deploy"]["rootfs_image"] = "image/rootfs.img"
        selections = {UPGRADE_SUITE: {"path": UPGRADE_YAML, "group": "pre-merge-basic", "params": params}} if params else {}
        with redirect_stdout(io.StringIO()):
            preparation.append_tests(jobs, {UPGRADE_SUITE: [UPGRADE_YAML]}, documents, {UPGRADE_SUITE: [UPGRADE_YAML]},
                                     selections, RebootPreparationTests.config, SOURCE_URL,
                                     include_meta_qcom=False, ostree_image=True)
        return next(iter(jobs.values()))

    def stage(self, job, documents, reason="", capsule=True, image="qcom-multimedia-proprietary-image"):
        def resolve(kind, variant):
            if kind == "ostree":
                return self.BUNDLE
            if not capsule:
                raise preparation.ArtifactUnavailable("Required artifact unavailable: x.cap, HTTP 404")
            return self.CAPSULE

        output = io.StringIO()
        with redirect_stdout(output):
            preparation.stage_upgrade(job, documents, lambda: (f"{FROM_RUN}-1", "" if reason else f"{TO_RUN}-1",
                                                               reason), resolve, "fixture-token-name", image)
        self.output = output.getvalue()

    def definition(self, job):
        (definition,) = [item for item in preparation.entries(job) if item["path"] == UPGRADE_YAML]
        return definition

    def test_bundle_and_capsule_are_staged_apart_from_the_flashed_bundle(self):
        documents = upgrade_documents()
        job = self.job(documents)
        self.stage(job, documents)
        overlays = job["actions"][0]["deploy"]["qcomflash"]["overlays"]
        self.assertEqual(overlays["testkit-upgrade-ostree-proprietary"]["path"],
                         "/home/testkit-media/upgrade/qcom-multimedia-proprietary-image-fixture-board"
                         ".rootfs.ostreecommit.tar.zst")
        self.assertEqual(overlays["testkit-upgrade-capsule"]["headers"], {"QLIAuthorization": "fixture-token-name"})
        self.assertEqual(self.definition(job)["params"]["UPGRADE_TO"], f"{TO_RUN}-1")
        self.assertIn("Upgrade staged: pr-Upgrade_Example", self.output)

    def test_capsule_only_suite_without_a_to_run_keeps_the_image_capsule(self):
        documents = upgrade_documents({"capsule": True})
        job = self.job(documents)
        self.stage(job, documents, reason="no producer run newer than the flashed run")
        self.assertNotIn("overlays", job["actions"][0]["deploy"]["qcomflash"])
        self.assertEqual(self.definition(job)["params"], {"UPGRADE_FROM": f"{FROM_RUN}-1"})
        self.assertIn("uses the flashed image's capsule, no producer run newer", self.output)

    def test_unpublished_capsule_still_stages_the_bundle(self):
        documents = upgrade_documents()
        job = self.job(documents)
        self.stage(job, documents, capsule=False)
        params = self.definition(job)["params"]
        self.assertNotIn("UPGRADE_CAPSULE", params)
        self.assertIn("UPGRADE_OSTREE_PROPRIETARY", params)
        self.assertEqual(self.output.count("uses the flashed image's capsule"), 1)

    def test_explicit_paths_and_runs_are_kept(self):
        documents = upgrade_documents()
        explicit = {"UPGRADE_OSTREE_PROPRIETARY": "/data/to.tar.zst", "UPGRADE_CAPSULE": "/data/fw.cap",
                    "UPGRADE_FROM": "1.0", "UPGRADE_TO": "2.0"}
        job = self.job(documents, params=explicit)
        self.stage(job, documents)
        self.assertNotIn("overlays", job["actions"][0]["deploy"]["qcomflash"])
        self.assertEqual(self.definition(job)["params"], explicit)
        self.assertIn("sets UPGRADE_OSTREE_PROPRIETARY=/data/to.tar.zst", self.output)

    def test_an_image_the_suite_does_not_list_is_refused(self):
        documents = upgrade_documents({"ostree": ["proprietary"]})
        job = self.job(documents)
        with self.assertRaisesRegex(ValueError, "they cover qcom-multimedia-proprietary-image, not qcom-multimedia-image"):
            self.stage(job, documents, image="qcom-multimedia-image")

    def test_an_ostree_upgrade_without_a_to_run_is_refused(self):
        documents = upgrade_documents()
        job = self.job(documents)
        with self.assertRaisesRegex(ValueError, "no producer run newer"):
            self.stage(job, documents, reason="no producer run newer than the flashed run")

    def test_selection_names_why_no_to_run_applies(self):
        documents = upgrade_documents()
        jobs = template_jobs()
        with redirect_stdout(io.StringIO()):
            manifest = preparation.append_tests(jobs, {UPGRADE_SUITE: [UPGRADE_YAML]}, documents,
                                                {UPGRADE_SUITE: [UPGRADE_YAML]}, {}, RebootPreparationTests.config,
                                                SOURCE_URL, include_meta_qcom=False, ostree_image=True,
                                                upgrade_unavailable=lambda path, params: "no newer run")
        self.assertEqual(jobs, {})
        self.assertEqual(manifest[0]["disposition"], "excluded: no newer run")


class UpgradeRunSelectionTests(ImageSelectionTests):
    def runs(self, branch="release-2.0"):
        repository = "example/meta-qcom"
        config = dict(artifact_repository=repository, target_ref="master", artifact_prefix="https://bucket/",
                      artifact_workflows=["nightly-build.yml"])
        steps = [dict(name=name, conclusion="success") for name in
                 ("Kas build images", "Stage build artifacts for publishing", "Upload artifacts to S3 bucket")]

        def run(number, created, head_branch="master"):
            return dict(id=number, run_attempt=1, status="completed", conclusion="success", event="schedule",
                        head_branch=head_branch, path=".github/workflows/nightly-build.yml", created_at=created,
                        head_sha=HEAD, html_url=f"https://example/{number}", head_repository=dict(full_name=repository))

        runs = [run(3, "2026-12-28T00:00:00Z"), run(2, "2026-12-27T00:00:00Z"), run(1, "2026-12-26T00:00:00Z"),
                run(9, "2026-12-01T00:00:00Z", branch)]
        gh = Mock()
        gh.get.side_effect = lambda url, **_: (dict(workflow_runs=[item for item in runs if item["id"] != 9])
                                               if "/workflows/" in url else
                                               next(item for item in runs if item["id"] == int(url.rsplit("/", 1)[-1])))
        gh.pages.side_effect = lambda url, *_args, **_kw: [
            dict(name="build / x / board/qcom-distro-catchall", run_attempt=1, status="completed",
                 conclusion="success", steps=steps, id=int(url.split("/runs/")[1].split("/")[0]),
                 html_url="https://example/job")]
        return gh, config

    def test_explicit_release_run_is_accepted_from_another_branch(self):
        gh, config = self.runs()
        with redirect_stdout(io.StringIO()) as output:
            build = preparation.select_build(gh, config, ["board"], "qcom-distro-catchall", "9",
                                             "qcom-multimedia-image", label="upgrade images")
        self.assertEqual((build["id"], build["branch"]), (9, "release-2.0"))
        self.assertIn("Selected upgrade images: example/meta-qcom:release-2.0", output.getvalue())

    def test_before_selects_the_newest_older_nightly(self):
        gh, config = self.runs()
        with redirect_stdout(io.StringIO()):
            build = preparation.select_build(gh, config, ["board"], "qcom-distro-catchall", "",
                                             "qcom-multimedia-image", before=("2026-12-28T00:00:00Z", 3))
            self.assertEqual(build["id"], 2)
            with self.assertRaisesRegex(ValueError, "created before 2026-12-26T00:00:00Z"):
                preparation.select_build(gh, config, ["board"], "qcom-distro-catchall", "",
                                         "qcom-multimedia-image", before=("2026-12-26T00:00:00Z", 1))


class UbuntuFlashInventoryTests(unittest.TestCase):
    """The Ubuntu QDL stages follow the storage directories the producer packaged."""

    LOG = "\n".join([
        "2026-12-31T02:25:19.1Z ##[group]Flash deploy \u2014 kernel: qcom-next",
        "2026-12-31T02:25:21.9Z [INFO] Target 0: iq-x7181-evk  (ptool: iq-x7181-evk)",
        "2026-12-31T02:25:21.9Z [INFO] Supported storages: nvme ufs spinor",
        "2026-12-31T02:25:28.9Z [INFO] Building iq-x7181-evk/nvme/",
        "2026-12-31T02:25:43.8Z [INFO] Building iq-x7181-evk/ufs/",
        "2026-12-31T02:25:44.0Z [INFO] Building iq-x7181-evk/spinor/",
        "2026-12-31T02:25:46.7Z [INFO] Target 2: iq-9075-evk  (ptool: iq-9075-evk)",
        "2026-12-31T02:25:46.7Z [INFO] Supported storages: ufs emmc",
        "2026-12-31T02:25:51.8Z [INFO] Building iq-9075-evk/ufs/",
        "2026-12-31T02:25:52.0Z [INFO] Building iq-9075-evk/emmc/",
        "2026-12-31T02:25:52.1Z [INFO] Building iq-9075-evk/ufs/",
        "2026-12-31T02:29:30.1Z ##[endgroup]",
        "2026-12-31T02:29:30.1Z ##[group]Flash deploy \u2014 kernel: canonical",
        "2026-12-31T02:29:55.0Z [INFO] Building iq-9075-evk/spinor/",
        "2026-12-31T02:29:55.7Z [INFO] Building canonical-only-board/ufs/",
        "2026-12-31T02:30:00.0Z ##[endgroup]",
        "2026-12-31T02:31:00.0Z [INFO] Building late-board/ufs/",
    ])
    LEMANS = [{"storage": "spinor", "path": "sail_nor", "rawprogram": "rawprogram0.xml", "patch": "patch0.xml"},
              {"storage": "ufs", "path": "", "rawprogram": "rawprogram0.xml rawprogram1.xml",
               "patch": "patch0.xml patch1.xml"}]

    def test_reads_only_the_qcom_next_flash_group(self):
        self.assertEqual(preparation.ubuntu_flash_storages(self.LOG, "qcom-next"),
                         {"iq-x7181-evk": ["nvme", "ufs", "spinor"], "iq-9075-evk": ["ufs", "emmc"]})
        self.assertEqual(preparation.ubuntu_flash_storages(self.LOG, "canonical"),
                         {"iq-9075-evk": ["spinor"], "canonical-only-board": ["ufs"]})
        self.assertEqual(preparation.ubuntu_flash_storages("[INFO] Building iq-9075-evk/ufs/", "qcom-next"), {})

    def test_drops_a_stage_without_a_packaged_directory(self):
        with redirect_stdout(io.StringIO()) as output:
            stages = preparation.ubuntu_qdl_stages("iq-9075-evk", self.LEMANS, ["ufs", "emmc"])
        self.assertEqual(stages, [dict(self.LEMANS[1], path="ufs")])
        self.assertIn("skipping the spinor QDL stage", output.getvalue())

    def test_keeps_a_packaged_firmware_stage_in_order(self):
        stages = preparation.ubuntu_qdl_stages("iq-x7181-evk", self.LEMANS, ["nvme", "ufs", "spinor"])
        self.assertEqual([(stage["storage"], stage["path"]) for stage in stages], [("spinor", "spinor"), ("ufs", "ufs")])
        self.assertEqual(stages[1]["rawprogram"], "rawprogram0.xml rawprogram1.xml")

    def test_missing_os_storage_is_unavailable(self):
        for storages in (["spinor"], [], ["emmc"]):
            with self.subTest(storages=storages), self.assertRaisesRegex(ValueError, "no ufs directory for the OS flash stage"):
                preparation.ubuntu_qdl_stages("shikra-evk", self.LEMANS, storages)

    def test_saved_request_without_inventory_keeps_every_stage(self):
        stages = preparation.ubuntu_qdl_stages("iq-9075-evk", self.LEMANS, None)
        self.assertEqual([stage["path"] for stage in stages], ["spinor", "ufs"])

    def _response(self, text):
        response = Mock()
        response.__enter__ = Mock(return_value=response)
        response.__exit__ = Mock(return_value=False)
        response.iter_content = Mock(return_value=[text.encode()[:100], text.encode()[100:]])
        return response

    def test_producer_log_is_bounded_and_labelled(self):
        gh = Mock()
        gh.request.return_value = self._response(self.LOG)
        self.assertEqual(preparation.producer_job_log(gh, "/repos/o/r/actions", 7, "Ubuntu"), self.LOG)
        gh.request.assert_called_once_with("GET", "/repos/o/r/actions/jobs/7/logs", stream=True)
        gh.request.side_effect = controller.APIError("gone", 410)
        with self.assertRaisesRegex(ValueError, "Cannot read Ubuntu packaging evidence for job 7 .HTTP 410"):
            preparation.producer_job_log(gh, "/repos/o/r/actions", 7, "Ubuntu")
        gh.request.side_effect = None
        gh.request.return_value = self._response("x" * 100)
        with patch.object(preparation.time, "monotonic", side_effect=[0, 200, 200]), \
                self.assertRaisesRegex(ValueError, "Ubuntu packaging inventory exceeds"):
            preparation.producer_job_log(gh, "/repos/o/r/actions", 7, "Ubuntu")

    def _ubuntu_source(self, log):
        repository = "qualcomm-linux/qcom-distro-images"
        run = dict(id=11, run_attempt=1, head_sha="f" * 40, status="completed", conclusion="success",
                   event="schedule", head_branch="main", path=".github/workflows/build-distro-workflow.yml",
                   workflow_id=5, created_at="2026-12-31T02:00:00Z", html_url="https://example/run/11",
                   repository=dict(full_name=repository))
        steps = [dict(name=name, conclusion="success") for name in (
            "Build Rootfs", "Deploy image and manifest products (flat-meta path)",
            "Generate Final Image Tarballs", "Upload Image Tarballs to S3")]
        gh = Mock()
        gh.get.side_effect = lambda path, **_: (dict(id=5) if path.endswith("build-distro-workflow.yml")
                                                else dict(workflow_runs=[run]))
        gh.pages.return_value = [dict(id=99, name="build (resolute, iot, server)", run_attempt=1,
                                      conclusion="success", steps=steps)]
        gh.request.return_value = self._response(log)
        files = {"config/resolute/iot/qcom-product.conf": "Distro: ubuntu\nkernel_variants: qcom-next canonical\n",
                 "config/resolute/iot/targets.json": json.dumps([{"name": "iq-x7181-evk"}, {"name": "iq-9075-evk"}])}
        config = dict(native_images=dict(ubuntu=dict(repository=repository, workflow="build-distro-workflow.yml",
                                                     bucket="bucket")))
        with patch.object(preparation, "producer_file", side_effect=lambda _gh, _repo, _rev, path: files[path]):
            return preparation.native_image_source(gh, config, "ubuntu", ""), gh

    def test_ubuntu_build_records_the_packaged_storages(self):
        build, gh = self._ubuntu_source(self.LOG)
        self.assertEqual(build["storages"], {"iq-x7181-evk": ["nvme", "ufs", "spinor"], "iq-9075-evk": ["ufs", "emmc"]})
        self.assertEqual(build["inventory_job"], 99)
        gh.request.assert_called_once_with("GET", "/repos/qualcomm-linux/qcom-distro-images/actions/jobs/99/logs",
                                           stream=True)

    def test_ubuntu_build_without_flash_inventory_fails_closed(self):
        with self.assertRaisesRegex(ValueError, "No qcom-next flash directories in the Ubuntu packaging log of job 99"):
            self._ubuntu_source("2026-12-31T02:00:00Z nothing packaged")


if __name__ == "__main__":
    unittest.main()
