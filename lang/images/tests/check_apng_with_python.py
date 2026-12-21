#!/usr/bin/env python3
"""Checks that Pillow decodes every APNG apng.ks wrote to the frames our
decoder sees. Each `name.png` has a `name.png.crcs` file with the CRC-32
of each composited RGBA frame. Where Pillow departs from the APNG spec
(see make_apng_fixtures.py), the spec reading in `spec_frames` is used.
Prints one PASS/FAIL line per file.

Usage: python3 check_apng_with_python.py <directory>   (needs Pillow and numpy)
"""
import os
import sys
import zlib

from PIL import Image, ImageSequence

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from make_apng_fixtures import rgba_bytes, spec_frames  # noqa: E402


def check(path):
    with open(path + ".crcs") as f:
        want = [int(line) for line in f if line.strip()]
    image = Image.open(path)
    skip = 1 if image.info.get("default_image") and getattr(image, "n_frames", 1) > 1 else 0
    got = [zlib.crc32(rgba_bytes(frame)) for i, frame in enumerate(ImageSequence.Iterator(image)) if i >= skip]
    if got == want:
        return True
    with open(path, "rb") as f:
        return spec_frames(f.read()) == want


def main():
    directory = sys.argv[1]
    for name in sorted(os.listdir(directory)):
        if not name.endswith(".png"):
            continue
        try:
            ok = check(os.path.join(directory, name))
        except Exception as error:  # report any reader failure as a FAIL
            print(f"FAIL pillow reads {name}: {error}")
            continue
        print(f"{'PASS' if ok else 'FAIL'} pillow reads {name}")


if __name__ == "__main__":
    main()
