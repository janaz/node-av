#!/usr/bin/env bash
# Package this build's FFmpeg as one static library for resizer-rs (revizly/resizer-rs), which
# links FFmpeg statically next to libvips' own static bundle:
#
#   scripts/bundle-ffmpeg-static.sh <prefix> <builder-image> <out.tar.gz>
#
# <prefix> is the FFmpeg build prefix (/opt/ffbuild/prefix: lib/*.a incl. the codec libraries,
# include/). FFmpeg + its codec libraries are pre-linked into one relocatable object and only
# FFmpeg's public API (av*, sws_*, swr_*, swscale_*, swresample_*) stays global: libvips' bundle
# carries its own (different) libwebp, SVT-AV1 and zlib, and this lets both live in one static
# binary without symbol clashes. The link runs in <builder-image> (the image that built the
# libraries): SVT-AV1 is GCC LTO bytecode, which only that image's GCC reads.
#
# Output tarball: lib/libffmpeg-static.a, lib/link-args.txt, include/lib{avcodec,...}/
set -euo pipefail

PREFIX="$(cd "${1:?prefix}" && pwd)"
IMAGE="${2:?builder image}"
OUT="${3:?output tarball}"
case "$OUT" in /*) ;; *) OUT="$PWD/$OUT" ;; esac

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

cat > "$WORK/bundle.sh" << 'BUNDLESCRIPT'
set -xe
cd /prefix/lib
FFLIBS="libavformat.a libavcodec.a libavfilter.a libswscale.a libswresample.a libavutil.a"
# Root the partial link at every public API symbol (pulling archive members exactly like a final
# link would; --whole-archive would drag in the per-library duplicate internals).
"${FFBUILD_CROSS_PREFIX}nm" --defined-only -g $FFLIBS 2>/dev/null \
  | awk 'NF==3 && $2 ~ /[TDBRV]/ {print $3}' | grep -E '^(av|sws_|swr_|swscale_|swresample_)' | sort -u \
  | sed 's/^/-u /' > /work/roots.txt
# Through the gcc driver with LTO: some deps (SVT-AV1) are GCC LTO bytecode, which a plain
# `ld -r` cannot compile; nolto-rel emits real machine code into the relocatable object.
"${FFBUILD_CROSS_PREFIX}gcc" -r -nostdlib -flto=auto -flinker-output=nolto-rel -O2 -fPIC \
  -o /work/ffmpeg.o -Wl,@/work/roots.txt \
  -Wl,--start-group $FFLIBS libwebpmux.a libwebp.a libsharpyuv.a libdav1d.a libSvtAv1Enc.a libz.a libiconv.a -Wl,--end-group
"${FFBUILD_CROSS_PREFIX}objcopy" --wildcard \
  --keep-global-symbol='av*' --keep-global-symbol='sws_*' --keep-global-symbol='swr_*' \
  --keep-global-symbol='swscale_*' --keep-global-symbol='swresample_*' /work/ffmpeg.o
# Nothing but the public API may stay global
if "${FFBUILD_CROSS_PREFIX}nm" --defined-only -g /work/ffmpeg.o | awk '{print $3}' \
  | grep -v -E '^(av|sws_|swr_|swscale_|swresample_)'; then
  echo "non-API global symbols left" >&2
  exit 1
fi
"${FFBUILD_CROSS_PREFIX}ar" rcs /work/libffmpeg-static.a /work/ffmpeg.o
rm -f /work/ffmpeg.o
chown "$HOST_UID:$HOST_GID" /work/libffmpeg-static.a
BUNDLESCRIPT

docker run --rm -e HOST_UID="$(id -u)" -e HOST_GID="$(id -g)" \
  -v "$PREFIX":/prefix:ro -v "$WORK":/work "$IMAGE" bash /work/bundle.sh

mkdir -p "$WORK/pkg/lib" "$WORK/pkg/include"
cp "$WORK/libffmpeg-static.a" "$WORK/pkg/lib/"
echo "-lm -lpthread" > "$WORK/pkg/lib/link-args.txt"
cp -r "$PREFIX"/include/lib{avcodec,avfilter,avformat,avutil,swresample,swscale} "$WORK/pkg/include/"
tar czf "$OUT" -C "$WORK/pkg" lib include
ls -la "$OUT"
