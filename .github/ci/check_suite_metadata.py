# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

"""Validate the level, area and requirements metadata of suite test definitions.

A test definition is a YAML under Runner/suites with a metadata mapping and a
run mapping. A definition that a pull request adds must declare:

  level:        one of smoke, functional, concurrency, stress, stability, kpi
  area:         its suite path under Runner/suites without the suite directory
  requirements: optional, a nonempty list of PR or FR requirement ids

A changed, renamed or existing definition that declares any of these keys must
declare valid values. Existing definitions without them, including ones only
moved, are not required to add them. Without a comparison base every tracked
definition is checked that way. A null requirements value counts as absent.
"""

import argparse
import os
import re
import subprocess
from pathlib import PurePosixPath

import yaml

LEVELS = ("smoke", "functional", "concurrency", "stress", "stability", "kpi")
REQUIREMENT_ID = re.compile(r"^(?:PR|FR)\d{4,7}$")
KEYS = ("level", "area", "requirements")
SUITES = "Runner/suites/"


def git(*arguments):
    return subprocess.check_output(["git", *arguments], stderr=subprocess.PIPE).decode()


def annotate(level, message, path=None):
    """Escape untrusted filenames and text for GitHub Actions annotations."""
    def escape(value):
        return value.replace("%", "%25").replace("\r", "%0D").replace("\n", "%0A")

    location = ""
    if path is not None:
        location = " file=" + escape(path).replace(":", "%3A").replace(",", "%2C") + ",line=1"
    print(f"::{level}{location}::{escape(message)}")


def definition_metadata(text):
    """The metadata mapping of a test definition, None for plans and data files."""
    document = yaml.safe_load(text)
    if not isinstance(document, dict):
        return None
    metadata, run = document.get("metadata"), document.get("run")
    if not isinstance(metadata, dict) or not isinstance(run, dict):
        return None
    return metadata


def expected_area(path):
    """Runner/suites/Kernel/Baseport/Foo/Foo.yaml -> Kernel/Baseport, None outside an area/suite directory."""
    try:
        area = PurePosixPath(path).parent.parent.relative_to(SUITES.rstrip("/")).as_posix()
    except ValueError:
        return None
    return None if area == "." else area


def problems(path, metadata, new):
    """Messages for one definition, empty when its metadata is valid."""
    found = []
    declared = [key for key in KEYS if metadata.get(key) is not None]
    if not new and not declared:
        return found
    level = metadata.get("level")
    if level not in LEVELS:
        found.append("metadata.level must be one of " + ", ".join(LEVELS) + f", found {level!r}")
    area = expected_area(path)
    if area is None:
        found.append("a test definition must live in Runner/suites/<area>/<suite>/, so its area can be derived")
    elif metadata.get("area") != area:
        found.append(f"metadata.area must be {area!r} (the suite path under Runner/suites), "
                     f"found {metadata.get('area')!r}")
    if metadata.get("requirements") is not None:
        values = metadata["requirements"]
        if not isinstance(values, list) or not values:
            found.append("metadata.requirements must be a nonempty list of PR or FR requirement ids")
        else:
            bad = [str(value) for value in values if not REQUIREMENT_ID.match(str(value))]
            if bad:
                found.append("metadata.requirements lists PR or FR requirement ids only, found " + ", ".join(bad))
            if len(set(map(str, values))) != len(values):
                found.append("metadata.requirements lists an id more than once")
    return found


def definitions(base):
    """(path, added) for every tracked suite YAML to check."""
    if base:
        # -z keeps paths unquoted; a rename (R<score> old new) is checked like a modification.
        fields = git("diff", "-z", "--name-status", "--find-renames", "--diff-filter=AMR", base, "HEAD",
                     "--", SUITES).split("\0")
        index = 0
        while index < len(fields) - 1:
            status = fields[index]
            if status.startswith("R"):
                path, index = fields[index + 2], index + 3
            else:
                path, index = fields[index + 1], index + 2
            if path.endswith((".yaml", ".yml")):
                yield path, status == "A"
        return
    for path in git("ls-files", "-z", "--", SUITES).split("\0"):
        if path.endswith((".yaml", ".yml")):
            yield path, False


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--base", default=os.environ.get("BASE_REVISION", ""),
                        help="Base commit SHA; definitions added since it must declare the metadata")
    base = parser.parse_args().base
    os.chdir(git("rev-parse", "--show-toplevel").rstrip("\r\n"))
    if base and set(base) == {"0"}:
        base = ""
    if base and not re.fullmatch(r"(?:[0-9a-fA-F]{40}|[0-9a-fA-F]{64})", base):
        raise SystemExit("The comparison base must be a full Git commit SHA")
    failed = checked = 0
    for path, new in definitions(base):
        try:
            with open(path, encoding="utf-8") as handle:
                metadata = definition_metadata(handle.read())
        except (OSError, UnicodeDecodeError, yaml.YAMLError) as error:
            annotate("error", f"Cannot read test definition: {error}", path)
            failed += 1
            continue
        if metadata is None:
            continue
        checked += 1
        for message in problems(path, metadata, new):
            annotate("error", message, path)
            failed += 1
        if new and "requirements" not in metadata:
            annotate("notice", "No metadata.requirements: list the PR or FR ids this suite validates "
                     "when it covers a product requirement", path)
    print(f"Checked {checked} test definition(s), {failed} problem(s)")
    return 1 if failed else 0


if __name__ == "__main__":
    raise SystemExit(main())
