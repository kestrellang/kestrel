#!/usr/bin/env python3
"""Checks that Pillow decodes every WebP encode.ks wrote to the frames our
decoder sees. Each `name.webp` has a `name.webp.crcs` file with the CRC-32
of each composited RGBA frame. Prints one PASS/FAIL line per file.

Usage: python3 check_encoded_with_python.py <directory>   (needs Pillow)
"""
import os
import sys
import zlib

from PIL import Image, ImageSequence


def check(path):
    with open(path + ".crcs") as f:
        want = [int(line) for line in f if line.strip()]
    image = Image.open(path)
    got = [zlib.crc32(frame.convert("RGBA").tobytes()) for frame in ImageSequence.Iterator(image)]
    return got == want


def main():
    directory = sys.argv[1]
    for name in sorted(os.listdir(directory)):
        if not name.endswith(".webp"):
            continue
        try:
            ok = check(os.path.join(directory, name))
        except Exception as error:  # report any reader failure as a FAIL
            print(f"FAIL pillow reads {name}: {error}")
            continue
        print(f"{'PASS' if ok else 'FAIL'} pillow reads {name}")


if __name__ == "__main__":
    main()
