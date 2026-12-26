"""Executable/bundle boundaries, tested against built artifacts rather than source strings."""
import os
from pathlib import Path
import plistlib
import subprocess

import pytest

ROOT = Path(__file__).resolve().parents[2]


def test_comparison_executable_has_no_storage_product_commands():
    executable = Path(os.environ.get("PM_COMPARE_EXECUTABLE", ROOT / "target/debug/pm-compare"))
    result = subprocess.run([str(executable), "--help"], capture_output=True, text=True, check=True)
    for command in ("archive-folder", "restore-source", "initialize-target", "archive-s3-target", "enroll-node-trust"):
        assert command not in result.stdout
        rejected = subprocess.run([str(executable), command], capture_output=True, text=True)
        assert rejected.returncode != 0
    assert "organize-visual" in result.stdout
    assert "render-preview" in result.stdout


def test_macos_bundle_only_packages_comparison_tools():
    path = os.environ.get("PM_DUPLICATE_ONLY_APP")
    if not path:
        pytest.skip("Set PM_DUPLICATE_ONLY_APP to the newly built bundle")
    app = Path(path)
    tools = {p.name for p in (app / "Contents/Resources/bin").iterdir()}
    assert tools == {"pm-compare"}
    with (app / "Contents/Info.plist").open("rb") as stream:
        info = plistlib.load(stream)
    assert "PhotoMasterDatabaseSchemaVersion" not in info
    subprocess.run(["codesign", "--verify", "--deep", "--strict", str(app)], check=True)
