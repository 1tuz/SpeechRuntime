#!/bin/bash
set -euo pipefail

HELPER="${1:?usage: test-finder-decoder.sh /path/to/sr-media-decode}"
HELPER="$(cd "$(dirname "$HELPER")" && pwd)/$(basename "$HELPER")"
UI="$(cd "$(dirname "$0")/.." && pwd)"
command -v ffmpeg >/dev/null || { echo 'Install FFmpeg locally to generate disposable format fixtures.' >&2; exit 2; }
[[ -x "$HELPER" ]] || { echo "Finder decoder is not executable: $HELPER" >&2; exit 2; }
WORK="$(mktemp -d "${TMPDIR:-/tmp}/speech-runtime-finder-fixtures.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
ffmpeg_bin="$(command -v ffmpeg)"

audio=(-nostdin -hide_banner -loglevel error -f lavfi -i 'sine=frequency=440:sample_rate=44100:duration=0.5' -map 0:a:0 -vn)
"$ffmpeg_bin" "${audio[@]}" -c:a pcm_s16le "$WORK/fixture.wav" -y
"$ffmpeg_bin" "${audio[@]}" -c:a libmp3lame "$WORK/fixture.mp3" -y
"$ffmpeg_bin" "${audio[@]}" -c:a aac -f adts "$WORK/fixture.aac" -y
"$ffmpeg_bin" "${audio[@]}" -c:a aac "$WORK/fixture.m4a" -y
"$ffmpeg_bin" "${audio[@]}" -c:a alac "$WORK/fixture.alac.m4a" -y
mv "$WORK/fixture.alac.m4a" "$WORK/fixture.alac"
"$ffmpeg_bin" "${audio[@]}" -c:a flac "$WORK/fixture.flac" -y
"$ffmpeg_bin" "${audio[@]}" -c:a vorbis -ac 2 -strict -2 "$WORK/fixture.ogg" -y
"$ffmpeg_bin" "${audio[@]}" -c:a libopus "$WORK/fixture.opus" -y
"$ffmpeg_bin" "${audio[@]}" -c:a pcm_s16le "$WORK/fixture.caf" -y

make_video() {
  local extension="$1" video_codec="$2" audio_codec="$3"
  "$ffmpeg_bin" -nostdin -hide_banner -loglevel error \
    -f lavfi -i 'color=c=black:s=64x64:r=5:d=0.6' \
    -f lavfi -i 'sine=frequency=660:sample_rate=44100:duration=0.6' \
    -map 0:v:0 -map 1:a:0 -shortest -c:v "$video_codec" -c:a "$audio_codec" \
    "$WORK/fixture.$extension" -y
}
make_video mp4 mpeg4 aac
make_video mov mpeg4 aac
make_video mkv mpeg4 aac
make_video avi mpeg4 libmp3lame
make_video webm libvpx libopus

# The bundled CLI reads raw f32le from the helper for every input format.
"$HELPER" -nostdin -v error -threads 1 -max_alloc 16777216 \
  -i "$WORK/fixture.mkv" -map 0:a:0 -vn -sn -dn -ac 1 -ar 16000 \
  -c:a pcm_f32le -f f32le "$WORK/decoded.f32le"
[[ -s "$WORK/decoded.f32le" ]] || { echo 'Finder decoder produced no raw audio.' >&2; exit 1; }

SPEECH_RUNTIME_FFMPEG_PATH="$HELPER" \
SPEECH_RUNTIME_FIXTURE_DIRECTORY="$WORK" \
  swift test --package-path "$UI" --filter FinderDecoderTests
