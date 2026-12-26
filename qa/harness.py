"""Locate the read-only comparison executable used by integration contracts."""
import os
from pathlib import Path
import subprocess

ROOT = Path(__file__).resolve().parents[1]


def runner_path():
    configured = os.environ.get("PM_COMPARE_EXECUTABLE") or os.environ.get("PM_CLI_EXECUTABLE")
    if configured:
        path = Path(configured)
        if not path.is_file():
            raise FileNotFoundError(path)
        return path
    path = ROOT / "target/debug" / ("pm-compare.exe" if os.name == "nt" else "pm-compare")
    if not path.is_file():
        subprocess.run(["cargo", "build", "-p", "pm-compare", "--locked"], cwd=ROOT, check=True)
    return path
