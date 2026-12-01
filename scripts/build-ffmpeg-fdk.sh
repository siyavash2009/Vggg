#!/usr/bin/env bash
#
# Builds FFmpeg with libfdk_aac (+ libx265, libx264, OpenSSL) into /opt/ffmpeg-fdk.
# libfdk_aac is not in Ubuntu's ffmpeg package (non-free licence), so it must be compiled.
# The result is for your own use only: a build with libfdk_aac must not be redistributed.
# Used by the workflow only when config/encode.txt contains "libfdk_aac".

set -Eeuo pipefail

FFMPEG_VERSION=${FFMPEG_VERSION:-7.1.1}
PREFIX=${FFMPEG_PREFIX:-/opt/ffmpeg-fdk}

sudo add-apt-repository -y multiverse > /dev/null
sudo apt-get update -qq
sudo apt-get install -y -qq --no-install-recommends \
  build-essential pkg-config nasm curl xz-utils ca-certificates \
  libfdk-aac-dev libx265-dev libx264-dev libssl-dev

# Reuse a cached build if the workflow restored one.
if [[ -x $PREFIX/bin/ffmpeg ]]; then
  echo "Using cached FFmpeg build in $PREFIX"
else
  work=$(mktemp -d)
  trap 'rm -rf "$work"' EXIT
  cd "$work"
  curl -fsSL --retry 3 -o ffmpeg.tar.xz "https://ffmpeg.org/releases/ffmpeg-${FFMPEG_VERSION}.tar.xz"
  tar -xf ffmpeg.tar.xz
  cd "ffmpeg-${FFMPEG_VERSION}"
  ./configure --prefix="$PREFIX" --disable-doc --disable-debug --disable-ffplay \
    --enable-gpl --enable-nonfree --enable-openssl \
    --enable-libfdk-aac --enable-libx265 --enable-libx264
  make -j"$(nproc)"
  sudo make install
fi

if [[ -n ${GITHUB_PATH:-} ]]; then echo "$PREFIX/bin" >> "$GITHUB_PATH"; fi
export PATH="$PREFIX/bin:$PATH"
ffmpeg -version | sed -n '1p'
