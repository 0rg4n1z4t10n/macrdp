#!/usr/bin/env python3
"""Compares what the client shows with what the server captured.

Both pictures are 32-bit BMPs of the same size: the client's from rdptest
--screenshot, the server's from macrdp --dump-frame. Each 64x64 tile (the
RemoteFX tile size) is compared on its own, so a tile left with an old
picture stands out even when the rest matches.

Usage: compare_frames.py CLIENT.bmp SERVER.bmp [--max-bad N] [--tile-limit L]
Exits 1 when more than N tiles (default 2) differ by more than L (default
10) on average per colour channel, or the sizes differ.
"""

import struct
import sys


def read_bmp(path):
    with open(path, "rb") as f:
        data = f.read()
    if data[:2] != b"BM":
        raise ValueError(f"{path}: not a BMP")
    offset = struct.unpack_from("<I", data, 10)[0]
    width, height = struct.unpack_from("<ii", data, 18)
    bpp = struct.unpack_from("<H", data, 28)[0]
    if bpp != 32:
        raise ValueError(f"{path}: {bpp} bits per pixel, want 32")
    top_down = height < 0
    height = abs(height)
    stride = width * 4
    rows = [data[offset + y * stride: offset + (y + 1) * stride] for y in range(height)]
    if not top_down:
        rows.reverse()
    return width, height, rows


def main(argv):
    import argparse
    parser = argparse.ArgumentParser()
    parser.add_argument("client")
    parser.add_argument("server")
    parser.add_argument("--max-bad", type=int, default=2)
    parser.add_argument("--tile-limit", type=float, default=10.0)
    opts = parser.parse_args(argv[1:])
    client_path, server_path = opts.client, opts.server
    max_bad, limit = opts.max_bad, opts.tile_limit
    cw, ch, crows = read_bmp(client_path)
    sw, sh, srows = read_bmp(server_path)
    print(f"client {cw}x{ch}, server {sw}x{sh}")
    if (cw, ch) != (sw, sh):
        print("the sizes differ")
        return 1

    bad = []
    total = 0.0
    tiles = 0
    for ty in range(0, ch, 64):
        th = min(64, ch - ty)
        for tx in range(0, cw, 64):
            tw = min(64, cw - tx)
            diff = 0
            count = 0
            # Every other pixel of every other row is plenty.
            for y in range(ty, ty + th, 2):
                a = crows[y][tx * 4:(tx + tw) * 4]
                b = srows[y][tx * 4:(tx + tw) * 4]
                for x in range(0, tw * 4, 8):
                    diff += abs(a[x] - b[x]) + abs(a[x + 1] - b[x + 1]) + abs(a[x + 2] - b[x + 2])
                    count += 3
            mean = diff / max(count, 1)
            total += mean
            tiles += 1
            if mean > limit:
                bad.append((tx, ty, mean))
    print(f"{tiles} tiles, average difference {total / max(tiles, 1):.2f} of 255, "
          f"{len(bad)} over {limit:g}")
    for tx, ty, mean in bad[:20]:
        print(f"  tile at {tx},{ty}: {mean:.1f}")
    return 0 if len(bad) <= max_bad else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv))
