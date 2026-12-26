"""New native messages must be packaged, not silently show 'Message unavailable'."""
import json
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import sys

import pytest


ROOT = Path(__file__).resolve().parents[2]
CATALOGS = ROOT / "apps/macos/PhotoKitBridge/Sources/PhotoMasterLocalization/Resources/Catalogs"
WRITER = ROOT / "scripts/localization/write-info-localizations.py"


def test_every_native_message_key_is_in_each_packaged_catalog():
    keys = set()
    for folder in ("apps/macos/PhotoMasterApp/Sources", "apps/macos/PhotoKitBridge/Sources"):
        for path in (ROOT / folder).rglob("*.swift"):
            keys.update(re.findall(r'AppL10n\.(?:text|message)\(\s*"([^"]+)"', path.read_text()))
    assert keys, "No native message calls found"
    catalogs = list(CATALOGS.glob("*.json"))
    assert {path.stem for path in catalogs} == {"en", "ko", "ja", "zh-Hans", "zh-Hant", "es", "fr", "de", "pt", "it"}
    for path in catalogs:
        values = json.loads(path.read_text())
        assert not (keys - values.keys()), f"{path.name}: missing {sorted(keys - values.keys())}"


@pytest.fixture
def staged_app(tmp_path):
    app = tmp_path / "PhotoMaster GT.app"
    bundle = app / "Contents/Resources/PhotoKitBridge_PhotoMasterLocalization.bundle"
    bundle.mkdir(parents=True)
    (app / "Contents/Info.plist").write_bytes(plistlib.dumps({"CFBundleName": "PhotoMaster GT"}))
    return app, bundle


@pytest.mark.parametrize("layout", ["Catalogs", "Resources/Catalogs", "Contents/Resources/Catalogs"])
def test_info_localizations_use_packaged_catalogs(staged_app, layout):
    app, bundle = staged_app
    catalogs = shutil.copytree(CATALOGS, bundle / layout)
    key = "NSPhotoLibraryUsageDescription"
    (catalogs / "en.json").write_text(json.dumps({"info." + key: "Packaged English"}))
    (catalogs / "ko.json").write_text("{}")
    subprocess.run([sys.executable, WRITER, app], check=True)
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    assert info[key] == "Packaged English"
    assert info["CFBundleDevelopmentRegion"] == "en"
    assert set(info["CFBundleLocalizations"]) == {p.stem for p in CATALOGS.glob("*.json")}
    for code in info["CFBundleLocalizations"]:
        expected = json.loads((catalogs / f"{code}.json").read_text()).get("info." + key, "Packaged English")
        strings = app / "Contents/Resources" / f"{code}.lproj/InfoPlist.strings"
        assert f'"{key}" = {json.dumps(expected, ensure_ascii=False)};' in strings.read_text()


@pytest.mark.parametrize("missing", ["en", "it"])
def test_incomplete_packaged_catalogs_fail_before_writing(staged_app, missing):
    app, bundle = staged_app
    catalogs = shutil.copytree(CATALOGS, bundle / "Catalogs")
    (catalogs / f"{missing}.json").unlink()
    result = subprocess.run([sys.executable, WRITER, app], capture_output=True, text=True)
    assert result.returncode != 0
    assert f"{missing}.json" in result.stderr
    assert not list((app / "Contents/Resources").glob("*.lproj"))


def test_conflicting_bundle_layouts_are_rejected(staged_app):
    app, bundle = staged_app
    for layout in ("Catalogs", "Contents/Resources/Catalogs"):
        shutil.copytree(CATALOGS, bundle / layout)
    result = subprocess.run([sys.executable, WRITER, app], capture_output=True, text=True)
    assert result.returncode != 0
    assert "Expected one Catalogs directory" in result.stderr


@pytest.mark.skipif(sys.platform != "darwin", reason="macOS resource lookup")
def test_app_reads_embedded_catalogs_without_a_swiftpm_build_directory(staged_app, tmp_path):
    app, bundle = staged_app
    shutil.copytree(CATALOGS, bundle / "Catalogs")
    (app / "Contents/Info.plist").write_bytes(plistlib.dumps({"CFBundleExecutable": "Probe"}))
    executable = app / "Contents/MacOS/Probe"
    executable.parent.mkdir()
    main = tmp_path / "main.swift"
    main.write_text("""
import Foundation
extension Bundle {
    static var module: Bundle { fatalError("SwiftPM build directory unavailable") }
}
for code in AppL10n.supportedLanguages {
    precondition(AppL10n.catalog(code)["info.NSPhotoLibraryUsageDescription"] != nil, code)
}
""")
    source = ROOT / "apps/macos/PhotoKitBridge/Sources/PhotoMasterLocalization/AppL10n.swift"
    subprocess.run(["swiftc", source, main, "-o", executable], check=True)
    subprocess.run([executable], check=True)
