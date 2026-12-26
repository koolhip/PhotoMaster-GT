#!/bin/bash
# Standalone LGPL frame extractor. No network protocols, playlists or hardware
# capture. Include the exact source archive and build recipe for redistribution.
set -euo pipefail
app="${1:?expected staged app}"
cache="${PM_GALAXY_SOURCE_CACHE:-${CARGO_TARGET_DIR:-target}/galaxy-sources}"
mkdir -p "$cache" "$app/Contents/Helpers" "$app/Contents/Resources/Licenses"
cache="$(cd "$cache" && pwd)"
version=9.1
archive="ffmpeg-$version.tar.xz"
sha=1a4d394ae63d190a526cd052eb4415c156b5c5e2df37efab41a7de0b8fde2433
work="$(mktemp -d /private/tmp/photomaster-frames.XXXXXXXX)"
trap 'rm -rf "$work"' EXIT
if [[ ! -f "$cache/$archive" ]]; then
  curl -fsSL --retry 2 --max-time 150 "https://ffmpeg.org/releases/$archive" -o "$work/$archive"
  (cd "$work" && echo "$sha  $archive" | shasum -a 256 -c -)
  cp "$work/$archive" "$cache/$archive"
fi
(cd "$cache" && echo "$sha  $archive" | shasum -a 256 -c -)
tar -xf "$cache/$archive" -C "$work"
export MACOSX_DEPLOYMENT_TARGET=14.0
(
  cd "$work/ffmpeg-$version"
  ./configure --disable-autodetect --disable-everything --disable-network --disable-doc \
    --disable-ffplay --disable-ffprobe --disable-debug --disable-x86asm \
    --enable-ffmpeg --enable-protocol=file,pipe --enable-demuxer=mov,matroska,avi \
    --enable-decoder=vp8,vp9,h264,hevc,mpeg4,mjpeg,av1 --enable-parser=h264,hevc,vp9,av1 \
    --enable-filter=scale,format,transpose,hflip,vflip,trim,null \
    --enable-encoder=rawvideo --enable-muxer=rawvideo --enable-swscale
  make -j6 ffmpeg
)
exe="$app/Contents/Helpers/PhotoMasterGalaxyFrames"
cp "$work/ffmpeg-$version/ffmpeg" "$exe"
cp "$work/ffmpeg-$version/COPYING.LGPLv2.1" "$app/Contents/Resources/Licenses/FFmpeg-LGPL.txt"
cp "$cache/$archive" "$app/Contents/Resources/Licenses/"
cp "$0" "$app/Contents/Resources/Licenses/FFmpeg-build.txt"
codesign --force --sign - "$exe"
