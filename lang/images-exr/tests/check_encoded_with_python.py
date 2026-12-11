#!/usr/bin/env python3
"""Checks that the OpenEXR library reads every file fixtures.ks wrote to the
pixels it encoded (`name.<layout>.raw`, float32). Prints one PASS/FAIL line
per file.

Usage: python3 check_encoded_with_python.py <directory>   (needs numpy and OpenEXR)
"""
import os
import sys

import numpy as np
import OpenEXR

NAMES = {"grayF32": ["Y"], "grayAlphaF32": ["Y", "A"], "rgbF32": ["R", "G", "B"], "rgbaF32": ["R", "G", "B", "A"]}


def main():
    directory = sys.argv[1]
    for name in sorted(os.listdir(directory)):
        if name.endswith(".raw"):
            continue
        raw = [f for f in os.listdir(directory) if f.startswith(name + ".") and f.endswith(".raw")][0]
        layout = raw[len(name) + 1:-4]
        want = np.fromfile(os.path.join(directory, raw), "<f4")
        try:
            channels = OpenEXR.File(os.path.join(directory, name), separate_channels=True).channels()
            got = np.stack([channels[n].pixels.astype(np.float32) for n in NAMES[layout]], axis=-1)
            ok = np.array_equal(got.reshape(-1), want, equal_nan=True)
        except Exception as error:  # report any reader failure as a FAIL
            print(f"FAIL OpenEXR reads {name}: {error}")
            continue
        print(f"{'PASS' if ok else 'FAIL'} OpenEXR reads {name}")


if __name__ == "__main__":
    main()
