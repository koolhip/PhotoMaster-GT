"""Opt-in three-folder comparison benchmark using disposable opaque bytes."""
from __future__ import annotations

import argparse
import hashlib
import json
import platform
from pathlib import Path
import resource
import shutil
import subprocess
import sys
import tempfile
import time


def payload(index: int, changed: bool = False) -> bytes:
    data = hashlib.sha256(str(index).encode("ascii")).digest() * 2
    return bytes([data[0] ^ 1]) + data[1:] if changed else data


def relative(index: int) -> Path:
    return Path(f"{index // 1000:03}") / f"photo-{index:06}.bin"


def generate(roots: list[Path], count: int) -> tuple[int, int]:
    missing = changed = 0
    for root in roots:
        root.mkdir()
    for index in range(count):
        name = relative(index)
        if index % 1000 == 0:
            for root in roots:
                (root / name.parent).mkdir()
        for root in roots[:2]:
            (root / name).write_bytes(payload(index))
        if index % 100 == 0:
            missing += 1
        else:
            (roots[2] / name).write_bytes(payload(index, index % 100 == 1))
            changed += int(index % 100 == 1)
        if index % 10000 == 0:
            print(f"[compare scale] generated {index}/{count}", file=sys.stderr, flush=True)
    (roots[2] / "extra").mkdir()
    for index in range(missing):
        (roots[2] / "extra" / f"extra-{index:06}.bin").write_bytes(payload(index))
    return missing, changed


def verify_inputs(roots: list[Path], count: int, missing: int) -> None:
    for slot, root in enumerate(roots):
        expected: set[Path] = set()
        for index in range(count):
            if slot == 2 and index % 100 == 0:
                continue
            name = relative(index)
            expected.add(name)
            path = root / name
            if path.is_symlink() or path.read_bytes() != payload(index, slot == 2 and index % 100 == 1):
                raise AssertionError(f"input changed: slot={slot}, item={index}")
        if slot == 2:
            for index in range(missing):
                name = Path("extra") / f"extra-{index:06}.bin"
                expected.add(name)
                if (root / name).is_symlink() or (root / name).read_bytes() != payload(index):
                    raise AssertionError("extra input changed")
        actual = {path.relative_to(root) for path in root.rglob("*") if not path.is_dir()}
        if actual != expected:
            raise AssertionError("input paths changed")


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--cli", type=Path, required=True)
    parser.add_argument("--count", type=int, default=100_000)
    args = parser.parse_args()
    if not 2 <= args.count <= 100_000:
        parser.error("count must be between 2 and 100000")
    with tempfile.TemporaryDirectory(prefix="PhotoMaster-compare-scale-") as directory:
        base = Path(directory)
        pinned = base / "pm-compare"
        shutil.copyfile(args.cli.resolve(strict=True), pinned)
        pinned.chmod(0o700)
        cli_digest = hashlib.sha256(pinned.read_bytes()).hexdigest()
        roots = [base / name for name in ("origin", "copy-one", "copy-two")]
        started = time.perf_counter()
        missing, changed = generate(roots, args.count)
        generation_seconds = time.perf_counter() - started
        print("[compare scale] comparison started", file=sys.stderr, flush=True)
        started = time.perf_counter()
        process = subprocess.run([str(pinned), "compare-folders", "--origin", str(roots[0]),
                                  "--copy-one", str(roots[1]), "--copy-two", str(roots[2])],
                                 capture_output=True, text=True, check=False)
        comparison_seconds = time.perf_counter() - started
        if process.returncode:
            raise RuntimeError(process.stderr[-4000:])
        report = json.loads(process.stdout)
        expected = {"schema_version": 1, "source_files": args.count, "source_bytes": str(args.count * 64),
                    "copies": [{"matched": args.count, "missing": 0, "changed": 0, "extra": 0},
                               {"matched": args.count - missing - changed, "missing": missing,
                                "changed": changed, "extra": missing}]}
        if report != expected:
            raise AssertionError(f"unexpected report: {report}")
        print("[compare scale] checking all input bytes and paths", file=sys.stderr, flush=True)
        started = time.perf_counter()
        verify_inputs(roots, args.count, missing)
        verification_seconds = time.perf_counter() - started
        result = {"schema_version": 1, "platform": platform.system(), "release": platform.release(),
                  "machine": platform.machine(), "cli_sha256": cli_digest, "files_per_folder": args.count,
                  "bytes_per_file": 64, "report": report, "inputs_unchanged": True,
                  "generation_seconds": generation_seconds, "comparison_seconds": comparison_seconds,
                  "input_verification_seconds": verification_seconds,
                  "child_peak_rss_platform_units": resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss,
                  "physical_independence_verified": False}
    if base.exists():
        raise AssertionError("temporary root not removed")
    result["temporary_root_removed"] = True
    print(json.dumps(result, indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
