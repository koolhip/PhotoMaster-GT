#!/bin/bash
set -euo pipefail

mode=release
if [[ "${1:-}" == --preflight || "${1:-}" == --prepare-notary ]]; then
  mode="$1"
  shift
fi
if [[ $# -gt 1 || "${1:-}" == -* ]]; then
  echo "Usage: $0 [--preflight|--prepare-notary] [APP_PATH]" >&2
  exit 2
fi

repository_root="$(cd "$(dirname "$0")/.." && pwd)"
app_root="${1:-$repository_root/dist/PhotoMaster GT.app}"
release_dir="${PM_RELEASE_OUTPUT_DIR:-$repository_root/dist/releases}"
if [[ "$(uname -s)" != "Darwin" ]]; then
  echo 'PhotoMaster GT release signing requires macOS' >&2
  exit 1
fi
if [[ -z "${PM_DEVELOPER_IDENTITY:-}" || ( "$mode" != --prepare-notary && -z "${PM_NOTARY_PROFILE:-}" ) || -z "${PM_RELEASE_VERSION:-}" || -z "${PM_RELEASE_BUILD:-}" ]]; then
  echo 'Set PM_DEVELOPER_IDENTITY (Developer ID Application), PM_NOTARY_PROFILE, PM_RELEASE_VERSION and PM_RELEASE_BUILD' >&2
  exit 1
fi
if [[ ! "$PM_DEVELOPER_IDENTITY" == "Developer ID Application: "* || ! "$PM_RELEASE_VERSION" =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]]; then
  echo 'Use a Developer ID Application identity and a numeric X.Y.Z release version' >&2
  exit 1
fi
if [[ ! "$PM_RELEASE_BUILD" =~ ^[1-9][0-9]{0,3}$ ]]; then
  echo 'Use a PM_RELEASE_BUILD integer from 1 to 9999' >&2
  exit 1
fi
if [[ -L "$app_root" || ! -d "$app_root" || ! -x "$app_root/Contents/Resources/bin/pm-compare" || -L "$release_dir" ]]; then
  echo 'Choose a built duplicate-only app and a safe release directory' >&2
  exit 1
fi
galaxy_components=(
  Frameworks/libusb-1.0.dylib Frameworks/libmtp.dylib
  Helpers/PhotoMasterGalaxyReader Helpers/PhotoMasterGalaxyFrames
)
for component in "${galaxy_components[@]}"; do
  file="$app_root/Contents/$component"
  if [[ -L "$app_root/Contents" || -L "${file%/*}" || -L "$file" || ! -f "$file" || ! -x "$file" || ! -s "$file" ]]; then
    echo "Invalid or missing Galaxy component: $component" >&2
    exit 1
  fi
done
helpers=(PhotoMasterPreviewHelper PhotoMasterComparisonHelper)
check_bundle() {
  local bundle="$1" executable="$2" plist="$1/Contents/Info.plist"
  if [[ -L "$bundle" || -L "$plist" || ! -x "$bundle/Contents/MacOS/$executable" ]] ||
     [[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$plist")" != "$executable" ]]; then
    echo "Invalid or missing bundle for $executable" >&2
    exit 1
  fi
  /usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$plist" >/dev/null
  /usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$plist" >/dev/null
}
check_bundle "$app_root" PhotoMasterApp
for helper in "${helpers[@]}"; do
  check_bundle "$app_root/Contents/Helpers/$helper.app" "$helper"
done
release_name="PhotoMaster-$PM_RELEASE_VERSION-$PM_RELEASE_BUILD-macos"
if [[ "$mode" == --prepare-notary ]]; then
  release_dir="$repository_root/dist/notary-inputs"
  release_name="$release_name-UNNOTARIZED"
  [[ ! -L "$release_dir" ]] || exit 1
fi
release_bundle="$release_dir/$release_name"
if [[ -e "$release_bundle" || -L "$release_bundle" ]]; then
  echo 'Release output exists; refusing to overwrite it' >&2
  exit 1
fi
codesign --verify --deep --strict "$app_root"
if ! security find-identity -v -p codesigning | grep -F "\"$PM_DEVELOPER_IDENTITY\"" >/dev/null; then
  echo 'The requested valid Developer ID Application identity is unavailable' >&2
  exit 1
fi
if [[ "$mode" != --prepare-notary ]] && ! xcrun notarytool history --keychain-profile "$PM_NOTARY_PROFILE" >/dev/null 2>&1; then
  echo 'The requested notary keychain profile is unavailable or cannot authenticate' >&2
  exit 1
fi
if [[ "$mode" == --preflight ]]; then
  echo "Release preflight passed for $PM_RELEASE_VERSION ($PM_RELEASE_BUILD). No signing or submission performed."
  exit 0
fi

set_release_version() {
  local plist="$1/Contents/Info.plist"
  /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $PM_RELEASE_VERSION" "$plist"
  /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $PM_RELEASE_BUILD" "$plist"
}
mkdir -p "$release_dir"
staging_dir="$(mktemp -d "$release_dir/.$release_name.staging.XXXXXX")"
trap 'if [[ -n "$staging_dir" ]]; then rm -rf "$staging_dir"; fi' EXIT
staged_app="$staging_dir/PhotoMaster GT.app"
ditto "$app_root" "$staged_app"
set_release_version "$staged_app"
codesign --force --options runtime --timestamp --sign "$PM_DEVELOPER_IDENTITY" "$staged_app/Contents/Resources/bin/pm-compare"
for component in "${galaxy_components[@]}"; do
  codesign --force --options runtime --timestamp --sign "$PM_DEVELOPER_IDENTITY" "$staged_app/Contents/$component"
done
for helper in "${helpers[@]}"; do
  set_release_version "$staged_app/Contents/Helpers/$helper.app"
  codesign --force --options runtime --timestamp --sign "$PM_DEVELOPER_IDENTITY" \
    --entitlements "$repository_root/apps/macos/PhotoMasterApp/Resources/PreviewHelper.entitlements.plist" \
    "$staged_app/Contents/Helpers/$helper.app"
done
codesign --force --options runtime --timestamp --sign "$PM_DEVELOPER_IDENTITY" "$staged_app"
codesign --verify --deep --strict "$staged_app"
if [[ "$mode" == --prepare-notary ]]; then
  # Keep pre-notary artifacts entirely separate from the release directory.
  artifact="$staging_dir/$release_name.zip"
  ditto -c -k --keepParent "$staged_app" "$artifact"
  (cd "$staging_dir" && shasum -a 256 "$release_name.zip" > "$release_name.zip.sha256")
  python3 "$repository_root/scripts/lib/publish-release.py" "$staging_dir" "$release_bundle"
  staging_dir=''
  echo "Signed, NOT submitted or notarized. Do not distribute: $release_bundle/$release_name.zip"
  exit 0
fi
notary_archive="$staging_dir/.notary.zip"
ditto -c -k --keepParent "$staged_app" "$notary_archive"
xcrun notarytool submit "$notary_archive" --keychain-profile "$PM_NOTARY_PROFILE" --wait
xcrun stapler staple "$staged_app"
xcrun stapler validate "$staged_app"
codesign --verify --deep --strict "$staged_app"
spctl --assess --type execute --verbose=4 "$staged_app"
rm "$notary_archive"
artifact="$staging_dir/$release_name.zip"
ditto -c -k --keepParent "$staged_app" "$artifact"
shasum -a 256 "$artifact" | awk -v name="$release_name.zip" '{print $1 "  " name}' > "$artifact.sha256"
python3 "$repository_root/scripts/lib/publish-release.py" "$staging_dir" "$release_bundle"
staging_dir=''
echo "Notarized app: $release_bundle/PhotoMaster GT.app"
echo "Manual-install package: $release_bundle/$release_name.zip"
