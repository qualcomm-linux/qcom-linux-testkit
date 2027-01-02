# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

"""Offline tests of the build identity expectations the controller derives for the build validation suites."""

from pathlib import Path
import gzip
import sys
import tempfile
import unittest
from unittest.mock import patch

import yaml

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / ".github/workflows"))
import lava_pr_prepare as preparation


class BuildIdentityTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.folder = Path(self.temporary.name)

    def test_kernel_release_comes_from_one_image_banner(self):
        image = self.folder / "Image.gz"
        with gzip.open(image, "wb") as output:
            output.write(b"\0" * 4096 + b"Linux version 6.18.0-qli-1 (builder@host) #1 SMP\0")
        self.assertEqual(preparation.kernel_release_from_image(image), "6.18.0-qli-1")
        conflicting = self.folder / "Image"
        conflicting.write_bytes(b"Linux version 6.18.0-a (x)\0Linux version 6.18.0-b (x)\0")
        with self.assertRaisesRegex(ValueError, "conflicting"):
            preparation.kernel_release_from_image(conflicting)

    def test_build_id_must_match_the_selected_run_and_attempt(self):
        kas = self.folder / "kas-build.yml"
        kas.write_text(yaml.safe_dump({"local_conf_header": {"build-id": 'BUILD_ID = "123-2"\n'}}))
        self.assertEqual(preparation.published_build_id(kas, "123-2"), "123-2")
        with self.assertRaisesRegex(ValueError, "does not confirm"):
            preparation.published_build_id(kas, "123-1")

    def test_fallback_board_uses_its_own_run_prefix_and_build_id(self):
        build = dict(id=200, attempt=1, sha="f" * 40, prefix="https://store/200-1/",
                     prefixes={"board": "https://store/100-3/"},
                     fallbacks={"board": dict(id=100, attempt=3, sha="e" * 40)})
        seen = []

        def download(url, access=None, download_path=None, max_bytes=0):
            seen.append(url)
            Path(download_path).write_text(yaml.safe_dump(
                {"local_conf_header": {"build-id": 'BUILD_ID = "100-3"'}}))
            return {"sha256sum": "0" * 64}

        with patch.object(preparation, "check_download", side_effect=download):
            record = preparation.build_identity_metadata(
                build, {"artifact_repository": "example/images"}, "qcom-distro", "board",
                [preparation.ROOTFS_BUILD_VALIDATION_PATH], access=None)
        self.assertEqual(seen, ["https://store/100-3/qcom-distro/board/kas-build.yml"])
        self.assertEqual(record["parameters"][preparation.ROOTFS_BUILD_VALIDATION_PATH],
                         {"EXPECTED_BUILD_ID": "100-3"})

    def test_explicit_expectations_are_preserved_and_shared_params_are_not_mutated(self):
        shared = {"EXPECTED_RELEASE": ""}
        jobs = {"one": {"actions": [{"test": {"definitions": [
            dict(name="Kernel_Build_Validation", path=preparation.KERNEL_BUILD_VALIDATION_PATH, params=shared),
            dict(name="Rootfs_Build_Validation", path=preparation.ROOTFS_BUILD_VALIDATION_PATH,
                 params={"EXPECTED_BUILD_ID": "7-1"})]}}]}}
        self.assertEqual(preparation.build_identity_paths_needed(jobs), [preparation.KERNEL_BUILD_VALIDATION_PATH])
        identity = {"parameters": {
            preparation.KERNEL_BUILD_VALIDATION_PATH: {"EXPECTED_RELEASE": "6.18.0"},
            preparation.ROOTFS_BUILD_VALIDATION_PATH: {"EXPECTED_BUILD_ID": "9-1"}}, "provenance": {}}
        outcomes = preparation.apply_build_identity_parameters(jobs, identity)
        self.assertEqual(shared, {"EXPECTED_RELEASE": ""})
        self.assertEqual({row["status"] for row in outcomes}, {"populated", "preserved"})
        definitions = jobs["one"]["actions"][0]["test"]["definitions"]
        self.assertEqual(definitions[0]["params"]["EXPECTED_RELEASE"], "6.18.0")
        self.assertEqual(definitions[1]["params"]["EXPECTED_BUILD_ID"], "7-1")


if __name__ == "__main__":
    unittest.main()
