#!/usr/bin/env python3
"""Checks every Radiance HDR file fixtures.ks wrote against the rgbF32
pixels it encoded (`name.rgbF32.raw`). A reader here (independent of the
Kestrel one) must decode each to within RGBE's precision: 1/128 of the
pixel's largest component. ImageMagick must read each at the right size
and, where values fit its 0..1 range, to within 1/128 plus its 16-bit
steps. Prints one
PASS/FAIL line per file and reader.

Usage: python3 check_encoded_with_python.py <directory>   (needs numpy; ImageMagick for its check)
"""
import os
import shutil
import subprocess
import sys

import numpy as np


def read_rgbe(data):
    """RGBE pixels of a -Y H +X W file, flat or run-length encoded."""
    at = data.index(b"\n\n") + 2
    end = data.index(b"\n", at)
    words = data[at:end].split()
    assert words[0] == b"-Y" and words[2] == b"+X"
    height, width = int(words[1]), int(words[3])
    at = end + 1
    rows = []
    for _ in range(height):
        if 8 <= width < 32768 and data[at] == 2 and data[at + 1] == 2:
            assert (data[at + 2] << 8 | data[at + 3]) == width
            at += 4
            line = np.zeros((width, 4), np.uint8)
            for c in range(4):
                j = 0
                while j < width:
                    count = data[at]
                    at += 1
                    if count > 128:
                        line[j:j + count - 128, c] = data[at]
                        at += 1
                        j += count - 128
                    else:
                        line[j:j + count, c] = list(data[at:at + count])
                        at += count
                        j += count
                assert j == width
        else:
            line = np.frombuffer(data[at:at + width * 4], np.uint8).reshape(width, 4)
            at += width * 4
        rows.append(line)
    assert at == len(data)
    rgbe = np.stack(rows)
    e = rgbe[..., 3:4].astype(np.float64)
    values = (rgbe[..., :3] + 0.5) * np.exp2(e - 136.0)
    return np.where(e == 0, 0.0, values)


def close(got, want, slack=0.0):
    """Within 1/128 of each pixel's largest component, plus `slack`.
    Negative and NaN components were written as 0."""
    want = np.where(want > 0.0, want, 0.0)
    limit = want.max(axis=-1, keepdims=True) / 128.0 + slack
    return got.shape == want.shape and bool((np.abs(got - want) <= limit).all())


def with_magick(path, shape):
    arguments = ["convert", path, "-define", "quantum:format=floating-point", "-depth", "32", "-endian", "LSB", "rgb:-"]
    raw = subprocess.run(arguments, capture_output=True, check=True).stdout
    return np.frombuffer(raw, "<f4").astype(np.float64).reshape(shape)


def main():
    directory = sys.argv[1]
    magick = shutil.which("convert") is not None
    for name in sorted(os.listdir(directory)):
        if name.endswith(".raw"):
            continue
        with open(os.path.join(directory, name), "rb") as f:
            data = f.read()
        want = np.fromfile(os.path.join(directory, name + ".rgbF32.raw"), "<f4").astype(np.float64)
        try:
            got = read_rgbe(data)
            ok = close(got, want.reshape(got.shape))
        except Exception as error:  # report any reader failure as a FAIL
            print(f"FAIL reference reader reads {name}: {error}")
            continue
        print(f"{'PASS' if ok else 'FAIL'} reference reader reads {name}")
        if not magick:
            continue
        try:
            seen = with_magick(os.path.join(directory, name), got.shape)
            # ImageMagick Q16 clamps to 0..1 in steps of 1/65535; compare
            # the pixels that fit, allowing two steps more.
            fits = (want.reshape(got.shape) <= 1.0).all(axis=-1)
            ok = close(seen[fits][None], want.reshape(got.shape)[fits][None], 2.0 / 65535.0)
        except Exception as error:  # report any reader failure as a FAIL
            print(f"FAIL ImageMagick reads {name}: {error}")
            continue
        print(f"{'PASS' if ok else 'FAIL'} ImageMagick reads {name}")


if __name__ == "__main__":
    main()
