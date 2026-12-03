#!/bin/bash
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP="${1:?usage: build-finder-decoder.sh /path/to/Speech Runtime.app}"
VERSION=8.1.3
SHA256=7138d28c96d9d3e3af4ee3d8cad72741f8ffb40da90c1112235dea3ecd3178a3
SOURCE_URL="https://ffmpeg.org/releases/ffmpeg-${VERSION}.tar.xz"
INSTALL_PREFIX=/usr/local
CONTENTS="$APP/Contents"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/speech-runtime-ffmpeg.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

command -v curl >/dev/null || { echo 'curl is required to fetch pinned FFmpeg source.' >&2; exit 2; }
command -v xcrun >/dev/null || { echo 'Xcode command line tools are required to build the Finder decoder.' >&2; exit 2; }
command -v make >/dev/null || { echo 'make is required to build the Finder decoder.' >&2; exit 2; }
[[ "$(uname -m)" == arm64 ]] || { echo 'The current app bundle targets Apple Silicon; build the Finder decoder on arm64.' >&2; exit 2; }

ARCHIVE="$HERE/ffmpeg-${VERSION}.tar.xz"
if [[ ! -f "$ARCHIVE" ]]; then
  ARCHIVE="$WORK/ffmpeg-${VERSION}.tar.xz"
  curl --fail --location --silent --show-error "$SOURCE_URL" -o "$ARCHIVE"
fi
ACTUAL="$(shasum -a 256 "$ARCHIVE" | awk '{print $1}')"
[[ "$ACTUAL" == "$SHA256" ]] || { echo "FFmpeg source SHA-256 mismatch: $ACTUAL" >&2; exit 1; }

mkdir "$WORK/source" "$WORK/stage"
mkdir -p "$CONTENTS/Frameworks" "$CONTENTS/Resources/ThirdParty/FFmpeg"
tar -xf "$ARCHIVE" -C "$WORK/source" --strip-components=1
PATCH_FILE="$HERE/ffmpeg-${VERSION}-local.patch"
if [[ ! -f "$PATCH_FILE" ]]; then
  PATCH_FILE="$HERE/../patches/ffmpeg-${VERSION}-local.patch"
fi
[[ -f "$PATCH_FILE" ]] || { echo "Missing local FFmpeg patch: $PATCH_FILE" >&2; exit 1; }
patch --directory "$WORK/source" --strip=1 --forward --batch < "$PATCH_FILE"
CONFIGURE_ARGS=(
  --prefix="$INSTALL_PREFIX"
  --install-name-dir=@rpath
  --extra-cflags=-mmacosx-version-min=15.0
  --extra-ldflags="-mmacosx-version-min=15.0 -Wl,-headerpad_max_install_names"
  --disable-gpl --disable-nonfree --disable-version3
  --disable-autodetect --disable-network --disable-doc --disable-debug
  --disable-everything --enable-small --enable-shared --disable-static
  --enable-avcodec --enable-avformat --enable-avfilter --enable-avutil --enable-swresample
  --disable-avdevice --disable-swscale --disable-ffplay --disable-ffprobe
  --enable-filter=aresample,aformat,anull,atrim,crop,format,hflip,null,rotate,transpose,trim,vflip
  --enable-parser=aac,ac3,flac,mpegaudio,opus,vorbis
  --enable-demuxer=wav,aac,ac3,mp3,flac,ogg,opus,matroska,mov,avi,caf,aiff,asf,mpegps,mpegts,wv
  --enable-decoder=aac,ac3,eac3,alac,flac,mp2,mp3,opus,vorbis,wavpack,wmav1,wmav2,pcm_f32le,pcm_s16le,pcm_s24le,pcm_s32le,pcm_s16be,pcm_s24be,pcm_s32be,pcm_u8
  --enable-protocol=file,pipe --enable-muxer=wav,pcm_f32le --enable-encoder=pcm_f32le
)
(
  cd "$WORK/source"
  ./configure "${CONFIGURE_ARGS[@]}"
  make -j"$(sysctl -n hw.ncpu)"
  make install DESTDIR="$WORK/stage"
)
INSTALL="$WORK/stage$INSTALL_PREFIX"

cp "$INSTALL/bin/ffmpeg" "$CONTENTS/MacOS/sr-media-decode"
cp -P "$INSTALL/lib"/lib*.dylib "$CONTENTS/Frameworks/"
install_name_tool -add_rpath '@executable_path/../Frameworks' "$CONTENTS/MacOS/sr-media-decode"
for library in "$CONTENTS/Frameworks"/lib*.dylib; do
  name="$(basename "$library")"
  if [[ ! -L "$library" ]]; then
    install_name_tool -id "@rpath/$name" "$library"
    install_name_tool -add_rpath '@loader_path' "$library"
  fi
done

for binary in "$CONTENTS/MacOS/sr-media-decode" "$CONTENTS/Frameworks"/lib*.dylib; do
  [[ ! -L "$binary" ]] || continue
  while IFS= read -r dependency; do
    case "$dependency" in
      @rpath/lib*.dylib) requested="${dependency#@rpath/}" ;;
      "$INSTALL/lib/"*) requested="$(basename "$dependency")" ;;
      *) continue ;;
    esac
    installed="$CONTENTS/Frameworks/$requested"
    [[ -e "$installed" ]] || { echo "Missing bundled Finder decoder dependency: $dependency" >&2; exit 1; }
    canonical="$(basename "$(realpath "$installed")")"
    [[ "$dependency" == "@rpath/$canonical" ]] || \
      install_name_tool -change "$dependency" "@rpath/$canonical" "$binary"
  done < <(otool -L "$binary" | awk 'NR > 1 { print $1 }')
done

for binary in "$CONTENTS/MacOS/sr-media-decode" "$CONTENTS/Frameworks"/lib*.dylib; do
  [[ ! -L "$binary" ]] || continue
  MIN_OS="$(vtool -show-build "$binary" | awk '$1 == "minos" { print $2 }')"
  [[ "$MIN_OS" == 15.0 ]] || { echo "Unexpected Finder decoder deployment target in $binary: $MIN_OS" >&2; exit 1; }
done

# Fail packaging if any non-system dynamic dependency escaped the app bundle.
otool -L "$CONTENTS/MacOS/sr-media-decode" "$CONTENTS/Frameworks"/lib*.dylib > "$WORK/dependencies.txt"
if grep -E '^[[:space:]]+(/opt/|/usr/local/|/Users/|/tmp/)' "$WORK/dependencies.txt"; then
  echo 'Finder decoder has an external non-system dependency.' >&2
  exit 1
fi

PACKAGED_ARCHIVE="$CONTENTS/Resources/ThirdParty/FFmpeg/ffmpeg-${VERSION}.tar.xz"
PACKAGED_ARCHIVE="$(cd "$(dirname "$PACKAGED_ARCHIVE")" && pwd)/$(basename "$PACKAGED_ARCHIVE")"
if [[ "$(cd "$(dirname "$ARCHIVE")" && pwd)/$(basename "$ARCHIVE")" != "$PACKAGED_ARCHIVE" ]]; then
  cp "$ARCHIVE" "$PACKAGED_ARCHIVE"
fi
cp "$WORK/source/COPYING.LGPLv2.1" "$CONTENTS/Resources/ThirdParty/FFmpeg/"
cp "$PATCH_FILE" "$CONTENTS/Resources/ThirdParty/FFmpeg/ffmpeg-${VERSION}-local.patch"
cp "$HERE/build-finder-decoder.sh" "$CONTENTS/Resources/ThirdParty/FFmpeg/"
cat > "$CONTENTS/Resources/ThirdParty/FFmpeg/BUILD.txt" <<EOF
FFmpeg ${VERSION}; upstream: ${SOURCE_URL}
Source archive SHA-256: ${SHA256}
The upstream source is modified by ffmpeg-${VERSION}-local.patch, also shipped here.
The patch fixes an uninitialized return in MOV chnl handling, limits the data-demuxer
helper to builds that include that demuxer, initializes a configuration-dependent parser
value before use, and removes obsolete -single_module from macOS linker flags.
Modification date: 2026-12-03.
License: LGPL 2.1 or later (GPL and nonfree code disabled; version 3 disabled).
Mach-O minimum OS: macOS 15.0 (arm64).
The original source archive, local patch, LGPL license text, and build script are
packaged beside this file as the corresponding source materials and build instructions.

Configure arguments:
$(printf '  %q\n' "${CONFIGURE_ARGS[@]}")

This executable dynamically links the shared FFmpeg libraries under Contents/Frameworks.
EOF

HELPER="$CONTENTS/MacOS/sr-media-decode"
"$HELPER" -version | grep -F "ffmpeg version ${VERSION}" >/dev/null \
  || { echo "Bundled Finder decoder does not report FFmpeg ${VERSION}." >&2; exit 1; }
"$HELPER" -hide_banner -muxers | grep -Eq '^[[:space:]]*E[[:space:]]+f32le[[:space:]]' \
  || { echo 'Bundled Finder decoder is missing the f32le muxer required by sr transcribe.' >&2; exit 1; }
# `ffmpeg -L` prints "version 2.1 of the License" only for LGPL 2.1-or-later; GPL, LGPLv3 and nonfree builds name another version or text.
"$HELPER" -L | grep -F 'version 2.1 of the License, or (at your option) any later version.' >/dev/null \
  || { echo 'Bundled Finder decoder is not under LGPL 2.1 or later.' >&2; exit 1; }
if "$HELPER" -buildconf | grep -E -- '--enable-(gpl|nonfree|version3)' >/dev/null; then
  echo 'Finder decoder unexpectedly enables a restricted FFmpeg license flag.' >&2
  exit 1
fi

echo "Built pinned LGPL FFmpeg ${VERSION} Finder decoder in $APP"
