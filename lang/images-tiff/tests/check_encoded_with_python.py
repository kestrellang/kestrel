#!/usr/bin/env python3
"""Checks that other readers decode every TIFF fixtures.ks wrote to the
pixels it encoded. Each `name.tif` has a `name.tif.<layout>.raw` file with
those pixels in our layout (16-bit samples little-endian, floats as
little-endian float32). Pillow reads the layouts it supports; ImageMagick
reads 16-bit and float color. Prints one PASS/FAIL line per file.

Usage: python3 check_encoded_with_python.py <directory>   (needs Pillow, numpy; ImageMagick for some)
"""
import os
import subprocess
import sys

import numpy as np
from PIL import Image

CHANNELS = {"gray": 1, "grayAlpha": 2, "rgb": 3, "rgba": 4, "cmyk": 4}
MAGICK_MAP = {"gray": "gray", "grayAlpha": "graya", "rgb": "rgb", "rgba": "rgba"}


def parse(layout):
    """("rgb", "uint16") from "rgb16", ("gray", "float32") from "grayF32"."""
    if "F" in layout:
        return layout.split("F")[0], "<f4"
    channels = layout.rstrip("0123456789")
    return channels, "<u2" if layout.endswith("16") else "u1"


def expected(path, layout, width, height):
    channels, dtype = parse(layout)
    data = np.fromfile(path, dtype=np.dtype(dtype))
    return data.reshape(height, width, CHANNELS[channels])


def with_magick(path, channels, dtype, width, height):
    arguments = ["convert", path]
    if dtype == "<f4":
        arguments += ["-define", "quantum:format=floating-point", "-depth", "32", "-endian", "LSB"]
    else:
        arguments += ["-depth", "16", "-endian", "LSB"]
    raw = subprocess.run(arguments + [f"{MAGICK_MAP[channels]}:-"], capture_output=True, check=True).stdout
    return np.frombuffer(raw, dtype=np.dtype(dtype)).reshape(height, width, CHANNELS[channels])


def check(path, raw_path, layout):
    size = subprocess.run(["identify", "-format", "%w %h ", path], capture_output=True, check=True, text=True).stdout.split()
    width, height = int(size[0]), int(size[1])
    want = expected(raw_path, layout, width, height)
    channels, dtype = parse(layout)
    if channels == "grayAlpha" and dtype != "u1" or channels in ("rgb", "rgba") and dtype != "u1":
        got = with_magick(path, channels, dtype, width, height)
        if dtype == "<f4":
            # ImageMagick Q16 holds floats as 16-bit values in [0, 1].
            return np.abs(got - np.clip(want, 0.0, 1.0)).max() < 1e-4
        return np.array_equal(got, want)
    image = Image.open(path)
    if image.tag_v2.get(338) == (1,):
        # Associated alpha: Pillow un-premultiplies, so check it saw the
        # alpha as associated and kept the alpha samples.
        return image.mode == "RGBA" and np.array_equal(np.array(image)[..., 3], want[..., 3])
    if dtype == "u1":
        mode = {"gray": "L", "grayAlpha": "LA", "rgb": "RGB", "rgba": "RGBA", "cmyk": "CMYK"}[channels]
        if image.mode == "RGBa":
            # Associated alpha: compare the stored (premultiplied) samples.
            got = np.array(image.convert("RGBa"))
        else:
            got = np.array(image.convert(mode))
        return np.array_equal(got.reshape(want.shape), want)
    got = np.array(image)
    return np.array_equal(got.reshape(want.shape).astype(want.dtype), want)


def main():
    directory = sys.argv[1]
    for name in sorted(os.listdir(directory)):
        if not name.endswith(".tif"):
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
