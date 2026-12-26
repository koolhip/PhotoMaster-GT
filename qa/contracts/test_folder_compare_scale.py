"""The opt-in comparison measurement must validate its data and clean its fixture."""
import hashlib
import json
from pathlib import Path
import subprocess
import sys

import pytest

from qa.harness import runner_path


@pytest.mark.skipif(sys.platform == "win32", reason="benchmark uses Unix child resource accounting")
def test_comparison_benchmark_smoke_validates_all_inputs_and_results():
    cli = runner_path()
    script = Path(__file__).resolve().parents[1] / "benchmarks/folder_compare_scale.py"
    process = subprocess.run([sys.executable, str(script), "--cli", str(cli), "--count", "1001"],
                             capture_output=True, text=True, timeout=90, check=False)
    assert process.returncode == 0, process.stderr[-4000:]
    result = json.loads(process.stdout)
    assert result["cli_sha256"] == hashlib.sha256(cli.read_bytes()).hexdigest()
    assert result["files_per_folder"] == 1001
    assert result["report"]["copies"] == [
        {"matched": 1001, "missing": 0, "changed": 0, "extra": 0},
        {"matched": 980, "missing": 11, "changed": 10, "extra": 11},
    ]
    assert result["inputs_unchanged"] is True
    assert result["temporary_root_removed"] is True
    assert result["physical_independence_verified"] is False
    assert result["comparison_seconds"] > 0
    assert result["child_peak_rss_platform_units"] > 0


@pytest.mark.skipif(sys.platform == "win32", reason="benchmark uses Unix child resource accounting")
@pytest.mark.parametrize("count", ["0", "100001"])
def test_comparison_benchmark_rejects_unsupported_count(count):
    script = Path(__file__).resolve().parents[1] / "benchmarks/folder_compare_scale.py"
    process = subprocess.run([sys.executable, str(script), "--cli", "nonexistent", "--count", count],
                             capture_output=True, text=True, timeout=10, check=False)
    assert process.returncode != 0
    assert process.stdout == ""
    assert "count must be" in process.stderr
