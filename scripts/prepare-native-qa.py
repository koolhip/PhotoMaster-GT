#!/usr/bin/env python3
"""Prepare an isolated DEBUG app and generated organizer workload; never installs it."""
import argparse
import hashlib
import json
from pathlib import Path, PureWindowsPath
import plistlib
import shutil
import subprocess
import uuid


def validate_oracle_paths(oracle):
    # Validate the entire oracle before creating any output directories.
    for relative in oracle:
        if (not isinstance(relative, str) or not relative or "\\" in relative
                or Path(relative).is_absolute() or PureWindowsPath(relative).drive
                or any(part in ("", ".", "..") for part in relative.split("/"))):
            raise ValueError("Oracle paths must be nonempty relative paths without traversal")


def owned_destination(root, relative):
    destination = root / relative
    if not destination.resolve().is_relative_to(root.resolve(strict=True)):
        raise ValueError("Fixture destination escaped its owned root")
    return destination


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--base-app", type=Path, required=True)
    parser.add_argument("--debug-bin", type=Path, required=True)
    parser.add_argument("--samples", type=Path)
    parser.add_argument("--photo-corpus", type=Path, help="Existing generated SSD 50k PNG source")
    parser.add_argument("--photo-truth", type=Path, help="Its 50k path/hash/length oracle")
    parser.add_argument("--directory", type=Path, required=True)
    parser.add_argument("--files-per-root", type=int, default=200_000)
    args = parser.parse_args()
    if not 20 <= args.files_per_root <= 200_000:
        parser.error("Use 20..200000 generated files per root")
    output = args.directory.resolve()
    if output.exists():
        parser.error("Choose a new QA directory")
    binary = args.debug_bin / "PhotoMasterApp"
    owned = subprocess.check_output(["strings", str(binary)], text=True)
    if "PhotoMasterDevelopmentSupportDirectory" not in owned:
        parser.error("The executable must contain the DEBUG isolation hook")
    if bool(args.samples) == bool(args.photo_corpus) or bool(args.photo_corpus) != bool(args.photo_truth):
        parser.error("Choose --samples or both --photo-corpus/--photo-truth")
    if args.photo_corpus:
        source = args.photo_corpus.resolve(strict=True)
        if args.photo_corpus.is_symlink() or not source.parent.name.startswith("PhotoMaster-Test-50000-"):
            parser.error("Use the explicitly generated disposable SSD corpus")
        truth = json.loads(args.photo_truth.read_text())
        if len(truth) != 50000:
            parser.error("Expected the generated 50,000-image oracle")
        validate_oracle_paths(truth)
    output.mkdir()
    fixture = output / "fixture"
    o, t = fixture / "O", fixture / "T"
    for root in [o, t]:
        root.mkdir(parents=True)
    if args.photo_corpus:
        counts = {"O": 0, "T": 0}
        for relative, entry in truth.items():
            path = source / relative
            if path.is_symlink() or not path.resolve(strict=True).is_relative_to(source):
                parser.error("Fixture path escaped its generated root")
            data = path.read_bytes()
            if len(data) != entry["bytes"] or hashlib.sha256(data).hexdigest() != entry["sha256"]:
                parser.error("Generated PNG bytes changed")
            side = "O" if entry["kind"] == "original" else "T"
            destination = owned_destination(o if side == "O" else t, relative)
            destination.parent.mkdir(parents=True, exist_ok=True)
            with destination.open("xb") as stream:
                stream.write(data)
            counts[side] += 1
        if counts != {"O": 35000, "T": 15000}:
            parser.error("Unexpected source/copy/rotation distribution")
        metadata = {"schema_version": 1, "generated_fixture": True,
                    "total_files": 50000, "valid_images": 50000, "opaque_files": 0,
                    "files_by_root": counts, "roots": [str(o), str(t)],
                    "oracle_sha256": hashlib.sha256(args.photo_truth.read_bytes()).hexdigest(),
                    "source_unchanged": True}
    else:
        truth = json.loads((args.samples / "truth.json").read_text())
        if len(truth["files"]) != 50:
            parser.error("Use the generated 50-image fixture")
        samples = sorted((v for v in truth["files"] if v["root"] == "O" and v["kind"] == "original"), key=lambda v:v["path"])
        if len(samples) != 20:
            parser.error("Expected 20 generated original samples")
        images = []
        for entry in samples:
            data = (args.samples / "O" / entry["path"]).read_bytes()
            if hashlib.sha256(data).hexdigest() != entry["sha256"]:
                parser.error("Synthetic sample checksum changed")
            images.append(data)
        for index in range(args.files_per_root):
            data = images[index] if index < 20 else index.to_bytes(8, "little")
            name = f"sample-{index:02}.png" if index < 20 else f"photo-{index:06}.bin"
            for root in [o, t]:
                with (root / name).open("xb") as handle:
                    handle.write(data)
        metadata = {"schema_version":1,"generated_fixture":True,"files_per_root":args.files_per_root,
                    "total_files":2*args.files_per_root,"valid_images":40,"opaque_files":2*args.files_per_root-40,
                    "sample_sha256":[hashlib.sha256(v).hexdigest() for v in images],"roots":[str(o),str(t)]}
    (fixture / ".photomaster-fixture.json").write_text(json.dumps(metadata, indent=2)+"\n")
    app = output / "PhotoMaster Native QA.app"
    shutil.copytree(args.base_app, app)
    shutil.copy2(binary, app / "Contents/MacOS/PhotoMasterApp")
    bundle = args.debug_bin / "PhotoKitBridge_PhotoMasterLocalization.bundle"
    resources = app / "Contents/Resources/PhotoKitBridge_PhotoMasterLocalization.bundle"
    shutil.rmtree(resources)
    shutil.copytree(bundle, resources)
    info_path = app / "Contents/Info.plist"
    info = plistlib.loads(info_path.read_bytes())
    info.update(CFBundleIdentifier="com.photomaster.productqa."+uuid.uuid4().hex,
                CFBundleName="PhotoMaster Native QA",CFBundleDisplayName="PhotoMaster Native QA",
                PhotoMasterDevelopmentLanguage="ko",PhotoMasterDevelopmentSupportDirectory=str(output/"support"),
                PhotoMasterDevelopmentOrigin=str(o),PhotoMasterDevelopmentTarget=str(t),
                PMPerformanceLog=str(output/"performance.jsonl"))
    info_path.write_bytes(plistlib.dumps(info, sort_keys=False))
    # Sign the changed outer app only; retain the existing sandboxed helpers.
    subprocess.run(["codesign","--force","--sign","-",str(app)],check=True,capture_output=True)
    subprocess.run(["codesign","--verify","--deep","--strict",str(app)],check=True,capture_output=True)
    (output/"qa-state.json").write_text(json.dumps({"app":str(app),"support":str(output/"support"),
        "performance_log":str(output/"performance.jsonl"),"fixture":metadata},indent=2)+"\n")
    print(app)


if __name__ == "__main__":
    main()
