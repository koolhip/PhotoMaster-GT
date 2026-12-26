"""Default comparison is read-only and must not emit results for unsafe inputs."""
import os
import subprocess

import pytest

from qa.harness import runner_path


@pytest.mark.parametrize("fault", ["overlap", "empty_origin", "missing_root", "symlink", "fifo"])
def test_failed_comparison_has_no_result_and_keeps_input_files(tmp_path, fault):
    if fault in {"symlink", "fifo"} and os.name != "posix":
        pytest.skip("Unix filesystem fixture")
    cli = runner_path()
    roots = [tmp_path / name for name in ("origin", "one", "two")]
    for root in roots:
        root.mkdir()
        (root / "photo.bin").write_bytes(b"original bytes")
    if fault == "overlap":
        roots[1] = roots[0]
    elif fault == "empty_origin":
        (roots[0] / "photo.bin").unlink()
    elif fault == "missing_root":
        roots[2] = tmp_path / "unavailable"
    elif fault == "symlink":
        (roots[2] / "linked.bin").symlink_to(roots[0] / "photo.bin")
    else:
        os.mkfifo(roots[2] / "named-pipe")
    before = {path: path.read_bytes() for root in roots if root.exists()
              for path in root.glob("photo.bin")}
    result = subprocess.run([str(cli), "compare-folders", "--origin", str(roots[0]),
                             "--copy-one", str(roots[1]), "--copy-two", str(roots[2])],
                            capture_output=True, text=True, timeout=15, check=False)
    assert result.returncode != 0
    assert result.stdout == ""
    assert result.stderr
    for path, data in before.items():
        assert path.read_bytes() == data
    if fault == "symlink":
        assert (roots[2] / "linked.bin").is_symlink()
