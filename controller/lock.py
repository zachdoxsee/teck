"""Checks and regenerates the hashed lock files that setup.sh installs from.

requirements.lock has NOCA's runtime packages, and requirements-tests.lock has
what the test suite adds. Both list every package, including indirect ones,
with its exact version and the SHA-256 of its wheel for this Mac.

To regenerate both from PyPI, after setup.sh has run once:

    controller/venv/bin/python3.12 -I controller/lock.py update

Then run "setup.sh --with-tests" and NOCA's test suite before committing them.
"""

import json
import os
import subprocess
import sys
import tempfile
from pathlib import Path

from pip._vendor.packaging.requirements import Requirement
from pip._vendor.packaging.utils import canonicalize_name

HERE = Path(__file__).resolve().parent
NOCA_REQUIREMENTS = HERE / "noca/controllers/computer_controller/requirements.txt"
RUNTIME_LOCK = HERE / "requirements.lock"
TESTS_LOCK = HERE / "requirements-tests.lock"
TEST_PACKAGES = ["pytest", "httpx", "hypothesis", "jsonschema", "openapi-spec-validator"]

# The one package of NOCA's requirements that is left out, with everything only
# it needs. It has no wheel, so installing it would run its setup code. On macOS
# NOCA sends input through Quartz and uses PyAutoGUI only as a fallback, which
# fails with an error and sends nothing when the package is missing.
LEFT_OUT = "pyautogui"


def needed(path):
    """The requirements that apply to this Mac, without the one left out."""
    lines = (line.split("#")[0].strip() for line in path.read_text().splitlines())
    found = [Requirement(line) for line in lines if line]
    return [
        item
        for item in found
        if canonicalize_name(item.name) != LEFT_OUT
        and (item.marker is None or item.marker.evaluate())
    ]


def locked(path):
    versions = {}
    for line in path.read_text().splitlines():
        if line and not line.startswith(("#", " ")):
            name, version = line.split()[0].split("==")
            versions[canonicalize_name(name)] = version
    return versions


def check(requirements):
    versions = locked(RUNTIME_LOCK)
    problems = [
        f"NOCA needs {item}, but requirements.lock has "
        f"{versions.get(canonicalize_name(item.name), 'no such package')}"
        for item in needed(requirements)
        if not item.specifier.contains(
            versions.get(canonicalize_name(item.name), "0.dev0"), prereleases=True
        )
        or canonicalize_name(item.name) not in versions
    ]
    if LEFT_OUT in versions:
        problems.append(f"{LEFT_OUT} must stay out of requirements.lock")
    if problems:
        sys.exit("\n".join(problems))


def resolve(requirements):
    """Ask pip which wheels it would install, without installing them."""
    with tempfile.TemporaryDirectory() as work:
        wanted = Path(work, "wanted.txt")
        wanted.write_text("\n".join(requirements))
        report = Path(work, "report.json")
        subprocess.run(
            [
                *(sys.executable, "-I", "-m", "pip", "--isolated"),
                *("--disable-pip-version-check", "--no-cache-dir", "install"),
                *("--quiet", "--dry-run", "--ignore-installed"),
                *("--only-binary", ":all:"),
                *("--index-url", "https://pypi.org/simple"),
                *("--report", report, "-r", wanted),
            ],
            check=True,
            env={**os.environ, "PIP_CONFIG_FILE": os.devnull},
        )
        installs = json.loads(report.read_text())["install"]
    return {
        canonicalize_name(item["metadata"]["name"]): (
            item["metadata"]["version"],
            item["download_info"]["archive_info"]["hashes"]["sha256"],
        )
        for item in installs
    }


def write(path, title, packages):
    lines = [f"# {title} Made by lock.py; do not edit by hand."]
    for name, (version, sha256) in sorted(packages.items()):
        lines.append(f"{name}=={version} \\\n    --hash=sha256:{sha256}")
    path.write_text("\n".join(lines) + "\n")


def update():
    runtime = resolve([str(item) for item in needed(NOCA_REQUIREMENTS)])
    pins = [f"{name}=={version}" for name, (version, _) in runtime.items()]
    both = resolve(pins + TEST_PACKAGES)
    tests = {name: both[name] for name in both.keys() - runtime.keys()}
    write(RUNTIME_LOCK, "NOCA's packages.", runtime)
    write(TESTS_LOCK, "What --with-tests adds.", tests)


match sys.argv[1:]:
    case ["check", requirements]:
        check(Path(requirements))
    case ["update"]:
        update()
    case _:
        sys.exit("usage: lock.py check REQUIREMENTS | lock.py update")
