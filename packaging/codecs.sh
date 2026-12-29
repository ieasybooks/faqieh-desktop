#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
root="$PWD"
mkdir -p runtime build/codecs
cd build/codecs

source_archive() {
  local url="$1" digest="$2" archive="${1##*/}"
  if [[ ! -s "$archive" ]]; then
    curl --fail --location --retry 3 --proto '=https' "$url" -o "$archive.tmp"
    mv "$archive.tmp" "$archive"
  fi
  if command -v sha256sum >/dev/null; then
    echo "$digest  $archive" | sha256sum --check -
  else
    echo "$digest  $archive" | shasum -a 256 --check -
  fi
  tar -xf "$archive"
}

source_archive https://deb.debian.org/debian/pool/main/l/lame/lame_3.100.orig.tar.gz ddfe36cab873794038ae2c1210557ad34857a4b6bdc515785d1da9e175b1da1e
source_archive https://ffmpeg.org/releases/ffmpeg-8.1.4.tar.xz 8155bdaf6640bfcec206d543a152832d1737a225eb64edf7d9e4f912f0f04bac
tar -cf ../codec-sources.tar -C "$root" packaging/codecs.sh build/codecs/lame_3.100.orig.tar.gz build/codecs/ffmpeg-8.1.4.tar.xz

prefix="$PWD/install"
exe=ffmpeg
ldflags="-L$prefix/lib"
host=(--enable-static)
if [[ $(uname) == Darwin && $(uname -m) == arm64 ]]; then host=(--build=aarch64-apple-darwin); fi
if [[ $(uname) == MINGW* || $(uname) == MSYS* ]]; then
  exe=ffmpeg.exe
  ldflags="$ldflags -static-libgcc"
  host=(--build=x86_64-w64-mingw32 --host=x86_64-w64-mingw32)
fi
(
  cd lame-3.100
  CFLAGS="-O2 -std=gnu99" ./configure "${host[@]}" --prefix="$prefix" --disable-shared --enable-static --disable-frontend --disable-decoder
  make -j4
  make install
  cp COPYING "$root/runtime/LAME-LICENSE.txt"
)
(
  cd ffmpeg-8.1.4
  ./configure --disable-autodetect --disable-everything --disable-network --disable-shared --enable-static \
    --disable-doc --disable-debug --disable-x86asm --disable-ffplay --disable-ffprobe --enable-ffmpeg \
    --enable-protocol=file --enable-demuxer=matroska,ogg,mp3,mov,wav,aac,flac --enable-muxer=mp3 \
    --enable-parser=opus,vorbis,mpegaudio,aac,flac --enable-decoder=opus,vorbis,mp3,mp3float,aac,flac,pcm_s16le \
    --enable-filter=aresample,aformat,anull,atrim --enable-libmp3lame --enable-encoder=libmp3lame \
    --extra-cflags="-I$prefix/include" --extra-ldflags="$ldflags"
  make -j4 "$exe"
  cp "$exe" "$root/runtime/"
  cp COPYING.LGPLv2.1 "$root/runtime/FFmpeg-LICENSE.txt"
)
"$root/runtime/$exe" -hide_banner -version
