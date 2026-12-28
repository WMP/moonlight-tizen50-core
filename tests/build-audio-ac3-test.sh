#!/bin/sh
# Build and run the real AC-3 encoder with a simulated ESPlusPlayer sink.
set -eu
cd "$(dirname "$0")/.."
OUT=$(mktemp "${TMPDIR:-/tmp}/audio_ac3_test.XXXXXX")
trap 'rm -f "$OUT"' 0
FFMPEG_FLAGS=$(pkg-config --cflags --libs libavcodec libavutil)
# The TV header's struct layout checks describe 32-bit ARM, not the test host.
gcc -std=gnu11 -Wall -Wextra -Werror -DML_ENABLE_AC3 '-D_Static_assert(a,b)=' -I. -Imlclient \
    -o "$OUT" tests/audio_ac3_test.c mlclient/audio_ac3.c $FFMPEG_FLAGS -pthread
"$OUT"
