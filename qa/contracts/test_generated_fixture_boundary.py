"""Generated-oracle paths must fail before native QA tools create outputs."""
import hashlib
import json
from pathlib import Path
import subprocess
import sys

import pytest

ROOT = Path(__file__).resolve().parents[2]


@pytest.mark.parametrize("attack", ["leave-reenter", "absolute"])
def test_oracle_cannot_escape_owned_output(tmp_path, attack):
    source = tmp_path / "input/PhotoMaster-Test-50000-demo/source"
    source.mkdir(parents=True)
    payload = b"generated-test-bytes"
    original = source / "photo.png"
    original.write_bytes(payload)
    key = ("../../../input/PhotoMaster-Test-50000-demo/source/photo.png"
           if attack == "leave-reenter" else str(original))
    entry = {"sha256": hashlib.sha256(payload).hexdigest(), "bytes": len(payload), "kind": "original"}
    oracle = {key: entry}
    while len(oracle) < 50000:
        oracle[f"missing-{len(oracle)}.png"] = entry
    truth = tmp_path / "truth.json"
    truth.write_text(json.dumps(oracle))
    debug = tmp_path / "debug"
    debug.mkdir()
    (debug / "PhotoMasterApp").write_text("PhotoMasterDevelopmentSupportDirectory\n")
    parent = tmp_path / "owned-output"
    parent.mkdir()
    output = parent / "deep"
    escaped = parent / "input/PhotoMaster-Test-50000-demo/source/photo.png"
    args = [ROOT / "scripts/prepare-native-qa.py", "--base-app", tmp_path / "base",
            "--debug-bin", debug, "--photo-corpus", source, "--photo-truth", truth, "--directory", output]
    result = subprocess.run([sys.executable, *map(str, args)], capture_output=True, text=True, timeout=30)
    assert result.returncode != 0
    assert original.read_bytes() == payload
    assert not escaped.exists()
    assert not output.exists()
