#!/bin/bash
set -euo pipefail

repository_root="$(cd "$(dirname "$0")/.." && pwd)"
if [[ -n "${PM_SUPABASE_REF:-}" || -n "${PM_SUPABASE_PUBLISHABLE_KEY:-}" ]]; then
  if [[ ! "${PM_SUPABASE_REF:-}" =~ ^[a-z0-9]{20}$ ||
        ! "${PM_SUPABASE_PUBLISHABLE_KEY:-}" =~ ^sb_publishable_[A-Za-z0-9_-]{20,128}$ ]]; then
    echo 'Set a valid PM_SUPABASE_REF and PM_SUPABASE_PUBLISHABLE_KEY together. Never use a secret key.' >&2
    exit 1
  fi
fi
app_root="${1:-$repository_root/dist/PhotoMaster GT.app}"
if [[ -e "$app_root" || -L "$app_root" ]]; then
  echo "App output already exists; choose a new path: $app_root" >&2
  exit 1
fi
target_dir="${CARGO_TARGET_DIR:-$repository_root/target}"
if [[ "$target_dir" != /* ]]; then
  target_dir="$(pwd -P)/$target_dir"
fi
export CARGO_TARGET_DIR="$target_dir"
if [[ -z "${DEVELOPER_DIR:-}" ]]; then
  if [[ -d /Applications/Xcode.app/Contents/Developer ]]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
  else
    export DEVELOPER_DIR="$(xcode-select -p)"
  fi
fi
export SDKROOT="${SDKROOT:-$(xcrun --sdk macosx --show-sdk-path)}"
export CC="${CC:-$(xcrun --find cc)}"

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo 'PhotoMaster GT app packaging requires macOS' >&2
  exit 1
fi

cargo build --manifest-path "$repository_root/Cargo.toml" -p pm-compare --release --locked
swift_package_args=(--package-path "$repository_root/apps/macos/PhotoMasterApp")
if [[ -n "${SWIFT_BUILD_PATH:-}" ]]; then
  swift_package_args+=(--scratch-path "$SWIFT_BUILD_PATH")
fi
swift build -c release "${swift_package_args[@]}"
swift_bin="$(swift build -c release "${swift_package_args[@]}" --show-bin-path)"

app_parent="$(dirname "$app_root")"
mkdir -p "$app_parent"
app_parent="$(cd "$app_parent" && pwd -P)"
app_root="$app_parent/$(basename "$app_root")"
staging_root="$(mktemp -d "$app_parent/.PhotoMaster-build-XXXXXX")"
trap 'rm -rf "$staging_root"' EXIT
staged_app="$staging_root/PhotoMaster GT.app"
comparison_helper_app="$staged_app/Contents/Helpers/PhotoMasterComparisonHelper.app"
preview_helper_app="$staged_app/Contents/Helpers/PhotoMasterPreviewHelper.app"
mkdir -p "$staged_app/Contents/MacOS" "$staged_app/Contents/Resources/bin" \
  "$preview_helper_app/Contents/MacOS" "$comparison_helper_app/Contents/MacOS"
cp "$swift_bin/PhotoMasterComparisonHelper" "$comparison_helper_app/Contents/MacOS/PhotoMasterComparisonHelper"
cp "$repository_root/apps/macos/PhotoMasterApp/Resources/ComparisonHelper-Info.plist" "$comparison_helper_app/Contents/Info.plist"
cp "$swift_bin/PhotoMasterApp" "$staged_app/Contents/MacOS/PhotoMasterApp"
cp "$swift_bin/PhotoMasterPreviewHelper" "$preview_helper_app/Contents/MacOS/PhotoMasterPreviewHelper"
cp "$repository_root/apps/macos/PhotoMasterApp/Resources/PreviewHelper-Info.plist" \
  "$preview_helper_app/Contents/Info.plist"
cp "$target_dir/release/pm-compare" "$staged_app/Contents/Resources/bin/pm-compare"
cp "$repository_root/apps/macos/PhotoMasterApp/Resources/Info.plist" "$staged_app/Contents/Info.plist"
if [[ -n "${PM_SUPABASE_REF:-}" ]]; then
  plutil -insert PMSupabaseRef -string "$PM_SUPABASE_REF" "$staged_app/Contents/Info.plist"
  plutil -insert PMSupabasePublishableKey -string "$PM_SUPABASE_PUBLISHABLE_KEY" "$staged_app/Contents/Info.plist"
fi
cp "$repository_root/apps/macos/PhotoMasterApp/Resources/AppIcon.icns" "$staged_app/Contents/Resources/AppIcon.icns"
localization_bundle="$swift_bin/PhotoKitBridge_PhotoMasterLocalization.bundle"
if [[ ! -d "$localization_bundle" ]]; then
  echo 'Missing localization resource bundle' >&2
  exit 1
fi
cp -R "$localization_bundle" "$staged_app/Contents/Resources/"
python3 "$repository_root/scripts/localization/write-info-localizations.py" "$staged_app"
chmod 755 "$staged_app/Contents/MacOS/PhotoMasterApp" "$staged_app/Contents/Resources/bin/pm-compare" \
  "$preview_helper_app/Contents/MacOS/PhotoMasterPreviewHelper" \
  "$comparison_helper_app/Contents/MacOS/PhotoMasterComparisonHelper"
plutil -lint "$staged_app/Contents/Info.plist"
# Local preview only. Developer ID signing and notarization remain a separate release gate.
bash "$repository_root/scripts/build-galaxy-reader.sh" "$staged_app"
bash "$repository_root/scripts/build-galaxy-frames.sh" "$staged_app"
codesign --force --sign - "$staged_app/Contents/Resources/bin/pm-compare"
codesign --force --sign - \
  --entitlements "$repository_root/apps/macos/PhotoMasterApp/Resources/PreviewHelper.entitlements.plist" \
  "$preview_helper_app"
codesign --force --sign - \
  --entitlements "$repository_root/apps/macos/PhotoMasterApp/Resources/PreviewHelper.entitlements.plist" \
  "$comparison_helper_app"
codesign --force --sign - "$staged_app"
codesign --verify --deep --strict --verbose=2 "$staged_app"
if [[ -e "$app_root" || -L "$app_root" ]]; then
  echo "App output appeared during build; refusing to overwrite it: $app_root" >&2
  exit 1
fi
mv "$staged_app" "$app_root"
echo "$app_root"
