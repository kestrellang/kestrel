#!/usr/bin/env python3
"""Checks that other readers decode every PNM file fixtures.ks wrote to the
pixels it encoded. Each `name` has a `name.<layout>.raw` file with those
pixels in our layout (16-bit samples little-endian, floats little-endian
float32). Pillow reads gray PFM; ImageMagick reads color PFM, PGM, PPM and PAM. Prints one
PASS/FAIL line per file.

Usage: python3 check_encoded_with_python.py <directory>   (needs Pillow, numpy, ImageMagick)
"""
import os
import subprocess
import sys

import numpy as np
from PIL import Image

CHANNELS = {"gray": 1, "grayAlpha": 2, "rgb": 3, "rgba": 4}
MAGICK_MAP = {"gray": "gray", "grayAlpha": "graya", "rgb": "rgb", "rgba": "rgba"}


def parse(layout):
    """("rgb", "<u2") from "rgb16", ("gray", "<f4") from "grayF32"."""
    if "F" in layout:
        return layout.split("F")[0], "<f4"
    return layout.rstrip("0123456789"), "<u2" if layout.endswith("16") else "u1"


def check(path, raw_path, layout):
    channels, dtype = parse(layout)
    want = np.fromfile(raw_path, dtype=np.dtype(dtype))
    if dtype == "<f4" and channels == "gray":
        got = np.array(Image.open(path), dtype=np.float32)
        return np.array_equal(got.reshape(-1), want)
    if dtype == "<f4":
        # Pillow reads only gray PFM. ImageMagick Q16 holds floats as
        # 16-bit values in [0, 1].
        arguments = ["convert", path, "-define", "quantum:format=floating-point", "-depth", "32", "-endian", "LSB", "rgb:-"]
        got = np.frombuffer(subprocess.run(arguments, capture_output=True, check=True).stdout, dtype="<f4")
        return got.shape == want.shape and np.abs(got - np.clip(want, 0.0, 1.0)).max() < 1e-4
    depth = "16" if dtype == "<u2" else "8"
    arguments = ["convert", path, "-depth", depth, "-endian", "LSB", f"{MAGICK_MAP[channels]}:-"]
    raw = subprocess.run(arguments, capture_output=True, check=True).stdout
    return np.array_equal(np.frombuffer(raw, dtype=np.dtype(dtype)), want)


def main():
    directory = sys.argv[1]
    for name in sorted(os.listdir(directory)):
        if name.endswith(".raw"):
            continue
        raw = [f for f in os.listdir(directory) if f.startswith(name + ".") and f.endswith(".raw")][0]
        layout = raw[len(name) + 1:-4]
        try:
            ok = check(os.path.join(directory, name), os.path.join(directory, raw), layout)
        except Exception as error:  # report any reader failure as a FAIL
            print(f"FAIL readers agree on {name}: {error}")
            continue
        print(f"{'PASS' if ok else 'FAIL'} readers agree on {name}")


if __name__ == "__main__":
    main()
