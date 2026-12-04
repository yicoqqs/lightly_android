#!/usr/bin/env bash
set -euo pipefail

# Build the download muxer and live TV casting helper for ARM64 Android.
# Usage: ANDROID_NDK_HOME=/path/to/ndk bash scripts/build-android-video.sh /path/to/ffmpeg-7.1.5
: "${ANDROID_NDK_HOME:?Set ANDROID_NDK_HOME to the Android NDK directory}"
source_dir=$(cd "${1:?Pass the unpacked FFmpeg source directory}" && pwd)
root=$(cd "$(dirname "$0")/.." && pwd)
case "$(uname -s)" in
  MINGW*|MSYS*) host=windows-x86_64; suffix=.exe ;;
  Linux*) host=linux-x86_64; suffix= ;;
  Darwin*) host=darwin-x86_64; suffix= ;;
  *) printf 'Unsupported NDK host\n' >&2; exit 1 ;;
esac
ndk="$ANDROID_NDK_HOME/toolchains/llvm/prebuilt/$host/bin"
clang="$ndk/clang$suffix --target=aarch64-linux-android24"
clangxx="$ndk/clang++$suffix --target=aarch64-linux-android24"
hostcc=${HOSTCC:-cc}
if [[ "$host" == windows-x86_64 && -z "${HOSTCC:-}" ]] && ! command -v cc >/dev/null; then
  # This configuration does not run native host generators.
  hostcc="$clang"
fi
build="$root/build/ffmpeg-android"
destination="$root/build/android-engine/arm64-v8a"
assets="$root/build/ffmpeg-assets/licenses"
mkdir -p "$build" "$destination" "$assets"
cd "$build"

sh "$source_dir/configure" \
  --target-os=android --arch=aarch64 --enable-cross-compile \
  --cc="$clang" --cxx="$clangxx" --ld="$clang" \
  --host-cc="$hostcc" --host-ld="${HOSTLD:-$hostcc}" \
  --ar="$ndk/llvm-ar$suffix" --ranlib="$ndk/llvm-ranlib$suffix" \
  --nm="$ndk/llvm-nm$suffix" --strip="$ndk/llvm-strip$suffix" \
  --extra-ldflags=-Wl,-z,max-page-size=16384 \
  --disable-everything --disable-autodetect \
  --disable-doc --disable-debug --disable-ffprobe --disable-ffplay \
  --disable-avdevice --disable-symver --enable-pic --enable-jni --enable-mediacodec \
  --enable-protocol=file,pipe,http,tcp,crypto --enable-demuxer=hls,mpegts,mov,flv,matroska \
  --enable-parser=h264,hevc,aac \
  --enable-decoder=h264,hevc,aac,mpeg2video,mp2,mp3,ac3,opus,h264_mediacodec,hevc_mediacodec \
  --enable-encoder=h264_mediacodec,mpeg2video,aac \
  --enable-muxer=mp4,mpegts --enable-bsf=aac_adtstoasc,extract_extradata \
  --enable-filter=null,anull,scale,fps,setsar,format,aresample

"${MAKE:-make}" -j "${JOBS:-8}" ffmpeg
cp ffmpeg "$destination/liblightly_ffmpeg.so"
cp "$source_dir/COPYING.LGPLv2.1" "$assets/ffmpeg-LGPL-2.1.txt"
