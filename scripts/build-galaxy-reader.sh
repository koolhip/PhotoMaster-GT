#!/bin/bash
set -euo pipefail
app="${1:?expected staged app}"
root="$(cd "$(dirname "$0")/.." && pwd)"
# Build pinned sources for the app deployment target. Homebrew bottles can
# target the build host, which would break the reader on earlier macOS.
cache="${PM_GALAXY_SOURCE_CACHE:-${CARGO_TARGET_DIR:-$root/target}/galaxy-sources}"
mkdir -p "$cache"
cache="$(cd "$cache" && pwd)"
work="$(mktemp -d /private/tmp/photomaster-galaxy.XXXXXXXX)"
trap 'rm -rf "$work"' EXIT
export MACOSX_DEPLOYMENT_TARGET=14.0 ac_cv_func_pipe2=no
export CFLAGS="-O2 -mmacosx-version-min=14.0"
export LDFLAGS="-Wl,-headerpad_max_install_names"
source_archive() {
  local name="${1##*/}"
  if [[ ! -f "$cache/$name" ]]; then
    curl --fail --location --retry 2 --max-time 120 -sS "$1" -o "$work/$name"
    (cd "$work" && echo "$2  $name" | shasum -a 256 -c -)
    cp "$work/$name" "$cache/$name"
  fi
  (cd "$cache" && echo "$2  $name" | shasum -a 256 -c -)
  tar -xf "$cache/$name" -C "$work"
}
source_archive https://github.com/libusb/libusb/releases/download/v1.0.30/libusb-1.0.30.tar.bz2 fea36f34f9156400209595e300840767ab1a385ede1dc7ee893015aea9c6dbaf
source_archive https://downloads.sourceforge.net/project/libmtp/libmtp/1.1.23/libmtp-1.1.23.tar.gz 74a2b6e8cb4a0304e95b995496ea3ac644c29371649b892b856e22f12a0bdeed
usb="$work/libusb"
mtp="$work/libmtp"
(cd "$work/libusb-1.0.30" && ./configure --prefix="$usb" --disable-static && make -j4 install)
export PKG_CONFIG_PATH="$usb/lib/pkgconfig"
export LIBUSB_CFLAGS="-I$usb/include/libusb-1.0"
export LIBUSB_LIBS="-L$usb/lib -lusb-1.0"
(cd "$work/libmtp-1.1.23" && ./configure --prefix="$mtp" --disable-static --disable-mtpz --disable-doxygen && make -C src -j4 install)
libs="$app/Contents/Frameworks"
reader="$app/Contents/Helpers/PhotoMasterGalaxyReader"
mkdir -p "$libs" "$app/Contents/Helpers" "$app/Contents/Resources/Licenses"
clang -fobjc-arc -Wall -Werror -mmacosx-version-min=14.0 -O2 -framework Foundation \
  -I"$mtp/include" -L"$mtp/lib" -lmtp "$root/apps/macos/PhotoMasterApp/GalaxyReader/main.m" -o "$reader"
for library in "$mtp/lib/libmtp.dylib" "$usb/lib/libusb-1.0.dylib"; do
  name="$(basename "$library")"
  cp -L "$library" "$libs/$name"
  chmod u+w "$libs/$name"
  install_name_tool -id "@loader_path/$name" "$libs/$name"
done
dependency() { otool -L "$1" | awk -v pattern="$2" '$1 ~ pattern {print $1; exit}'; }
install_name_tool -change "$(dependency "$reader" '/libmtp[.]')" '@executable_path/../Frameworks/libmtp.dylib' "$reader"
install_name_tool -change "$(dependency "$libs/libmtp.dylib" '/libusb-1[.]')" '@loader_path/libusb-1.0.dylib' "$libs/libmtp.dylib"
for file in "$libs/libusb-1.0.dylib" "$libs/libmtp.dylib" "$reader"; do
  codesign --force --sign - "$file"
done
for package in libmtp-1.1.23 libusb-1.0.30; do
  for file in COPYING AUTHORS; do
    cp "$work/$package/$file" "$app/Contents/Resources/Licenses/$package-$file"
  done
  cp "$cache/$package".tar.* "$app/Contents/Resources/Licenses/"
done
