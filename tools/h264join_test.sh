#!/bin/bash
# Checks the AVC444 stream join with x264 streams: the joined stream must
# decode to exactly main 1, aux 1, main 2, aux 2, ... Needs ffmpeg (libx264),
# a C compiler and python3 with numpy. Run from the repository root.
set -euo pipefail
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cc -O1 -g -Wall -Wextra -Wno-unused-parameter -fsanitize=address,undefined \
  -Iserver server/h264join.c tools/h264join_test.c -o "$work/jt"
export ASAN_OPTIONS=detect_leaks=0
status=0
for extra in "" ":cabac=0" ":slices=4" ":fake-interlaced=1" ":cabac=0:slices=3"; do
  p="ref=1:bframes=0:scenecut=0:keyint=1000:min-keyint=1:aud=1:weightp=0$extra"
  # Keyframes together at 0 and 30; lone ones at 15 (main) and 45 (aux).
  ffmpeg -v error -y -f lavfi -i testsrc2=s=640x360:r=30 -frames:v 60 -pix_fmt yuv420p \
    -c:v libx264 -profile:v high -x264-params "$p" \
    -force_key_frames "expr:eq(n,0)+eq(n,15)+eq(n,30)" "$work/a.h264"
  ffmpeg -v error -y -f lavfi -i mandelbrot=s=640x360:r=30 -frames:v 60 -pix_fmt yuv420p \
    -c:v libx264 -profile:v high -x264-params "$p" \
    -force_key_frames "expr:eq(n,0)+eq(n,30)+eq(n,45)" "$work/b.h264"
  "$work/jt" "$work/a.h264" "$work/b.h264" "$work/j.h264"
  for f in a b j; do
    ffmpeg -v error -y -err_detect explode -i "$work/$f.h264" -f rawvideo -pix_fmt yuv420p "$work/$f.yuv"
  done
  if python3 - "$work" <<'PY'
import sys, numpy as np
w = sys.argv[1]
fs = 640 * 360 * 3 // 2
a, b, j = (np.fromfile(f"{w}/{n}.yuv", np.uint8).reshape(-1, fs) for n in "abj")
bad = [i for i in range(len(a)) if not (np.array_equal(j[2 * i], a[i]) and np.array_equal(j[2 * i + 1], b[i]))]
ok = len(j) == 2 * len(a) == 2 * len(b) and not bad
print(f"{len(j)} pictures, {len(bad)} pairs wrong")
sys.exit(0 if ok else 1)
PY
  then echo "join with x264${extra:+ ($extra)}: identical"; else echo "join with x264 ($extra): WRONG"; status=1; fi
done
exit $status
