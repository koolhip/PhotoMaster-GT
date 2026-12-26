import os
from pathlib import Path
import plistlib
import subprocess
import sys

import pytest

ROOT = Path(__file__).resolve().parents[2]
RELEASE = ROOT / "scripts/release-macos-app.sh"
pytestmark = pytest.mark.skipif(sys.platform != "darwin", reason="macOS bundle packaging")


def test_release_requires_apple_credentials_not_server_schema(tmp_path):
    env = {k: v for k, v in os.environ.items() if not k.startswith("PM_")}
    result = subprocess.run([RELEASE, str(tmp_path / "absent.app")],
                            env=env, capture_output=True, text=True)
    assert result.returncode != 0
    assert "Developer ID" in result.stderr
    assert "database" not in result.stderr.lower()
    assert list(tmp_path.iterdir()) == []


GALAXY_COMPONENTS = (
    "Helpers/PhotoMasterGalaxyReader",
    "Helpers/PhotoMasterGalaxyFrames",
    "Frameworks/libmtp.dylib",
    "Frameworks/libusb-1.0.dylib",
)


@pytest.fixture
def candidate(tmp_path):
    """Use real plists and packaging. Never invoke Apple's signing or notary services."""
    app = tmp_path / "Input.app"
    tools = tmp_path / "tools"
    tools.mkdir()
    env = {k: v for k, v in os.environ.items() if not k.startswith("PM_")}
    env.update(PATH=f"{tools}:/usr/bin:/bin:/usr/sbin:/sbin",
               PM_RELEASE_VERSION="0.1.1", PM_RELEASE_BUILD="2",
               PM_DEVELOPER_IDENTITY="Developer ID Application: Fixture (1234567890)",
               PM_NOTARY_PROFILE="fixture", PM_RELEASE_OUTPUT_DIR=str(tmp_path / "release"),
               PM_CALLS=str(tmp_path / "calls"))
    stub = """#!/bin/sh
echo "${0##*/} $*" >> "$PM_CALLS"
case "${0##*/}" in
    security) echo '1) ABCD "Developer ID Application: Fixture (1234567890)"' ;;
    xcrun) if [ "$2" = history ]; then exit "${PM_HISTORY_STATUS:-0}"; fi ;;
    spctl) exit "${PM_ASSESS_STATUS:-0}" ;;
esac
"""
    for tool in ["codesign", "security", "xcrun", "spctl"]:
        path = tools / tool
        path.write_text(stub)
        path.chmod(0o755)

    def executable(path):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(b"fixture")
        path.chmod(0o755)

    executable(app / "Contents/Resources/bin/pm-compare")
    for component in GALAXY_COMPONENTS:
        executable(app / "Contents" / component)
    for name in ("PhotoMasterApp", "PhotoMasterPreviewHelper", "PhotoMasterComparisonHelper"):
        bundle = app if name == "PhotoMasterApp" else app / "Contents/Helpers" / f"{name}.app"
        executable(bundle / "Contents/MacOS" / name)
        info = dict(CFBundleExecutable=name, CFBundleVersion="1", CFBundleShortVersionString="0.1.0")
        (bundle / "Contents/Info.plist").write_bytes(plistlib.dumps(info))
    return app, env


@pytest.mark.parametrize("key,value", [
    ("PM_RELEASE_BUILD", ""), ("PM_RELEASE_BUILD", "0"), ("PM_RELEASE_BUILD", "02"),
    ("PM_RELEASE_BUILD", "10000"), ("PM_RELEASE_BUILD", "2.0"), ("PM_RELEASE_BUILD", "-1"),
    ("PM_RELEASE_VERSION", "1.2"), ("PM_RELEASE_VERSION", "../1.2.3"),
    ("PM_RELEASE_VERSION", "0.1.01"), ("PM_RELEASE_VERSION", "1.0.0-beta"),
])
def test_invalid_versions_rejected_before_credentials_or_changes(candidate, key, value):
    app, env = candidate
    env[key] = value
    result = subprocess.run([RELEASE, app], env=env, capture_output=True)
    assert result.returncode != 0
    assert not Path(env["PM_CALLS"]).exists()
    assert not Path(env["PM_RELEASE_OUTPUT_DIR"]).exists()


@pytest.mark.parametrize("component", GALAXY_COMPONENTS)
@pytest.mark.parametrize("defect", ["missing", "symlink", "non-executable"])
def test_rejects_incomplete_galaxy_tools_before_signing(candidate, component, defect):
    app, env = candidate
    target = app / "Contents" / component
    if defect == "non-executable":
        target.chmod(0o644)
    else:
        target.unlink()
        if defect == "symlink":
            target.symlink_to(app / "Contents/Resources/bin/pm-compare")
    result = subprocess.run([RELEASE, "--preflight", app], env=env, capture_output=True, text=True)
    assert result.returncode != 0
    assert component in result.stderr
    assert not Path(env["PM_CALLS"]).exists()
    assert not Path(env["PM_RELEASE_OUTPUT_DIR"]).exists()


@pytest.mark.parametrize("status", [0, 69])
def test_preflight_only_reads_identity_signature_and_notary_history(candidate, status):
    app, env = candidate
    env["PM_HISTORY_STATUS"] = str(status)
    env["PM_RELEASE_BUILD"] = "9999"
    result = subprocess.run([RELEASE, "--preflight", app], env=env, capture_output=True)
    assert (result.returncode == 0) is (status == 0)
    assert Path(env["PM_CALLS"]).read_text().splitlines() == [
        f"codesign --verify --deep --strict {app}", "security find-identity -v -p codesigning",
        "xcrun notarytool history --keychain-profile fixture",
    ]
    assert not Path(env["PM_RELEASE_OUTPUT_DIR"]).exists()


def test_release_refuses_partial_signer_name(candidate):
    app, env = candidate
    env["PM_DEVELOPER_IDENTITY"] = "Developer ID Application: Fixture"
    result = subprocess.run([RELEASE, app], env=env, capture_output=True)
    assert result.returncode != 0
    assert "xcrun" not in Path(env["PM_CALLS"]).read_text()
    assert not Path(env["PM_RELEASE_OUTPUT_DIR"]).exists()


@pytest.mark.parametrize("gatekeeper", [0, 3])
def test_stamped_versions_and_gatekeeper_before_publication(candidate, gatekeeper):
    app, env = candidate
    env["PM_ASSESS_STATUS"] = str(gatekeeper)
    result = subprocess.run([RELEASE, app], env=env, capture_output=True, text=True)
    calls = Path(env["PM_CALLS"]).read_text()
    assert calls.index("xcrun stapler validate") < calls.index("spctl --assess --type execute")
    assert result.returncode == gatekeeper, result.stderr
    output = Path(env["PM_RELEASE_OUTPUT_DIR"])
    assert all(plistlib.loads(p.read_bytes())["CFBundleVersion"] == "1" for p in app.rglob("Info.plist"))
    if gatekeeper:
        assert list(output.iterdir()) == []
        return
    release = output / "PhotoMaster-0.1.1-2-macos"
    assert (release / f"{release.name}.zip.sha256").is_file()
    plists = list((release / "PhotoMaster GT.app").rglob("Info.plist"))
    assert len(plists) == 3
    for path in plists:
        info = plistlib.loads(path.read_bytes())
        assert (info["CFBundleShortVersionString"], info["CFBundleVersion"]) == ("0.1.1", "2")


def test_prepare_signs_without_submission_or_release(candidate, tmp_path):
    import shutil
    app, env = candidate
    env.pop("PM_NOTARY_PROFILE")
    repo = tmp_path / "candidate-repo"
    (repo / "scripts/lib").mkdir(parents=True)
    for rel in ["scripts/release-macos-app.sh", "scripts/lib/publish-release.py"]:
        shutil.copy2(ROOT / rel, repo / rel)
    args = [repo / "scripts/release-macos-app.sh", "--prepare-notary", app]
    result = subprocess.run(args, env=env, capture_output=True, text=True)
    assert result.returncode == 0, result.stderr
    calls = Path(env["PM_CALLS"]).read_text()
    assert calls.count("codesign --force") == 4 + len(GALAXY_COMPONENTS)
    for component in GALAXY_COMPONENTS:
        assert f"/Contents/{component}" in calls
    assert "xcrun" not in calls and "spctl" not in calls
    assert not Path(env["PM_RELEASE_OUTPUT_DIR"]).exists()
    staged = repo / "dist/notary-inputs/PhotoMaster-0.1.1-2-macos-UNNOTARIZED"
    assert (staged / f"{staged.name}.zip.sha256").is_file()
    assert subprocess.run(args, env=env, capture_output=True).returncode != 0


@pytest.mark.parametrize("ref,key", [
    ("", "sb_publishable_" + "x" * 24),
    ("a" * 20, ""), ("a" * 20, "sb_secret_" + "y" * 24),
    ("evil.example.org", "sb_publishable_" + "x" * 24),
])
def test_build_rejects_unsafe_auth_settings_before_packaging(ref, key, tmp_path):
    env = dict(os.environ, PM_SUPABASE_REF=ref, PM_SUPABASE_PUBLISHABLE_KEY=key)
    target = tmp_path / "Preview.app"
    result = subprocess.run([ROOT / "scripts/build-macos-app.sh", target],
                            env=env, text=True, capture_output=True, timeout=5)
    assert result.returncode != 0
    assert "PM_SUPABASE_REF" in result.stderr and "sb_secret_" not in result.stderr
    assert not target.exists()
