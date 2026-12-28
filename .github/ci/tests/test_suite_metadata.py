# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

import importlib.util
import os
import subprocess
import tempfile
import unittest
from contextlib import redirect_stdout
from io import StringIO
from pathlib import Path
from unittest import mock

SPEC = importlib.util.spec_from_file_location(
    "check_suite_metadata", Path(__file__).resolve().parents[1] / "check_suite_metadata.py")
check = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(check)

PATH = "Runner/suites/Kernel/Baseport/Foo_Validation/Foo_Validation.yaml"
RUN = "run:\n  steps:\n    - ./run.sh\n"


def definition(extra=""):
    return "metadata:\n  name: Foo_Validation\n" + extra + RUN


class Problems(unittest.TestCase):
    def test_new_definition_needs_level_and_area(self):
        found = check.problems(PATH, check.definition_metadata(definition()), new=True)
        self.assertEqual(len(found), 2)
        self.assertIn("metadata.level", found[0])
        self.assertIn("'Kernel/Baseport'", found[1])

    def test_valid_new_definition(self):
        text = definition("  level: functional\n  area: Kernel/Baseport\n  requirements:\n    - PR40232\n    - FR1234\n")
        self.assertEqual(check.problems(PATH, check.definition_metadata(text), new=True), [])

    def test_requirements_are_optional(self):
        text = definition("  level: kpi\n  area: Kernel/Baseport\n")
        self.assertEqual(check.problems(PATH, check.definition_metadata(text), new=True), [])

    def test_bad_requirements(self):
        for value, needle in (("[]", "nonempty"), ("PR40232", "nonempty"), ("[AX12345]", "AX12345"),
                              ("[PR40232, PR40232]", "more than once"), ("[pr40232]", "pr40232")):
            text = definition("  level: smoke\n  area: Kernel/Baseport\n  requirements: " + value + "\n")
            found = check.problems(PATH, check.definition_metadata(text), new=True)
            self.assertTrue(any(needle in message for message in found), (value, found))

    def test_existing_definition_without_keys_is_not_required(self):
        self.assertEqual(check.problems(PATH, check.definition_metadata(definition()), new=False), [])

    def test_existing_definition_with_keys_is_validated(self):
        text = definition("  level: Functional\n")
        found = check.problems(PATH, check.definition_metadata(text), new=False)
        self.assertEqual(len(found), 2)

    def test_nested_area(self):
        path = "Runner/suites/Multimedia/Graphics/KGSL/KGSL_Foo/KGSL_Foo.yaml"
        self.assertEqual(check.expected_area(path), "Multimedia/Graphics/KGSL")

    def test_null_requirements_count_as_absent(self):
        text = definition("  level: functional\n  area: Kernel/Baseport\n  requirements:\n")
        self.assertEqual(check.problems(PATH, check.definition_metadata(text), new=True), [])
        self.assertEqual(check.problems(PATH, check.definition_metadata(definition("  requirements: ~\n")),
                                        new=False), [])

    def test_definition_outside_a_suite_directory(self):
        for path in ("Runner/suites/Foo.yaml", "Runner/suites/Foo/Foo.yaml"):
            found = check.problems(path, check.definition_metadata(definition("  level: smoke\n  area: x\n")),
                                   new=True)
            self.assertTrue(any("Runner/suites/<area>/<suite>/" in message for message in found), (path, found))

    def test_plans_and_data_are_ignored(self):
        self.assertIsNone(check.definition_metadata("metadata:\n  name: plan\n"))
        self.assertIsNone(check.definition_metadata("- a\n- b\n"))


class Repository(unittest.TestCase):
    def git(self, *arguments):
        subprocess.run(["git", "-C", self.root, *arguments], check=True, capture_output=True)

    def write(self, path, text):
        target = Path(self.root, path)
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(text)

    def run_check(self, base):
        out = StringIO()
        with mock.patch("sys.argv", ["check", "--base", base]), redirect_stdout(out):
            cwd = os.getcwd()
            os.chdir(self.root)
            try:
                status = check.main()
            finally:
                os.chdir(cwd)
        return status, out.getvalue()

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = self.tmp.name
        self.git("init", "-q")
        self.git("config", "user.email", "ci@example.com")
        self.git("config", "user.name", "ci")
        self.write("Runner/suites/Kernel/Baseport/Old/Old.yaml", "metadata:\n  name: Old\n" + RUN)
        self.git("add", ".")
        self.git("commit", "-q", "-m", "base")
        self.base = subprocess.check_output(["git", "-C", self.root, "rev-parse", "HEAD"]).decode().strip()

    def tearDown(self):
        self.tmp.cleanup()

    def test_added_definition_without_metadata_fails(self):
        self.write(PATH, definition())
        self.write("Runner/suites/Kernel/Baseport/Old/Old.yaml", "metadata:\n  name: Old\n  description: x\n" + RUN)
        self.git("add", ".")
        self.git("commit", "-q", "-m", "change")
        status, out = self.run_check(self.base)
        self.assertEqual(status, 1)
        self.assertIn("Foo_Validation.yaml", out)
        self.assertNotIn("Old.yaml,line=1::metadata", out)

    def test_added_definition_with_metadata_passes(self):
        self.write(PATH, definition("  level: functional\n  area: Kernel/Baseport\n  requirements: [PR40232]\n"))
        self.git("add", ".")
        self.git("commit", "-q", "-m", "change")
        status, out = self.run_check(self.base)
        self.assertEqual(status, 0, out)
        self.assertIn("Checked 1 test definition(s), 0 problem(s)", out)

    def test_moved_definition_without_metadata_passes(self):
        Path(self.root, "Runner/suites/Kernel/Storage").mkdir(parents=True)
        self.git("mv", "Runner/suites/Kernel/Baseport/Old", "Runner/suites/Kernel/Storage/Old")
        self.git("commit", "-q", "-m", "move")
        status, out = self.run_check(self.base)
        self.assertEqual(status, 0, out)

    def test_moved_definition_with_stale_area_fails(self):
        self.write("Runner/suites/Kernel/Baseport/Old/Old.yaml",
                   "metadata:\n  name: Old\n  level: smoke\n  area: Kernel/Baseport\n" + RUN)
        self.git("add", ".")
        self.git("commit", "-q", "-m", "keys")
        base = subprocess.check_output(["git", "-C", self.root, "rev-parse", "HEAD"]).decode().strip()
        Path(self.root, "Runner/suites/Kernel/Storage").mkdir(parents=True)
        self.git("mv", "Runner/suites/Kernel/Baseport/Old", "Runner/suites/Kernel/Storage/Old")
        self.git("commit", "-q", "-m", "move")
        status, out = self.run_check(base)
        self.assertEqual(status, 1)
        self.assertIn("'Kernel/Storage'", out)

    def test_added_definition_with_special_characters_is_checked(self):
        path = "Runner/suites/Kernel/Baseport/\u00dcber Test/\u00dcber Test.yaml"
        self.write(path, definition())
        self.git("add", ".")
        self.git("commit", "-q", "-m", "change")
        status, out = self.run_check(self.base)
        self.assertEqual(status, 1)
        self.assertIn("metadata.level", out)

    def test_full_audit_without_base(self):
        self.write(PATH, definition("  level: nope\n  area: Kernel/Baseport\n"))
        self.git("add", ".")
        self.git("commit", "-q", "-m", "change")
        status, out = self.run_check("")
        self.assertEqual(status, 1)
        self.assertIn("metadata.level", out)


if __name__ == "__main__":
    unittest.main()
