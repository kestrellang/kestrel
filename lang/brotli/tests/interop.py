"""Writes Brotli streams from the reference encoder into a directory, for
run.sh to decode: every quality, several window sizes and modes, over text,
binary and incompressible inputs. Each stream is <name>.br next to <name>.

Usage: python3 interop.py <dir>
"""
import os
import random
import sys

import brotli

out = sys.argv[1]
rng = random.Random(7)
words = [b"alpha ", b"beta ", b"gamma ", b"<td>", b"</td>", b"\n", b"\xe2\x82\xac", b"delta "]
inputs = {
    "text": b"".join(rng.choice(words) for _ in range(150000)),
    "binary": bytes(rng.choice([0, 1, 2, 255, rng.randrange(256)]) for _ in range(300000)),
    "random": os.urandom(100000),
    "repeats": b"abc" * 400000,
}
count = 0
for name, data in inputs.items():
    for quality in range(12):
        for window in [10, 16, 22, 24]:
            for mode in [brotli.MODE_GENERIC, brotli.MODE_TEXT]:
                stem = os.path.join(out, "%s-q%d-w%d-m%d" % (name, quality, window, mode))
                open(stem, "wb").write(data)
                open(stem + ".br", "wb").write(brotli.compress(data, quality=quality, lgwin=window, mode=mode))
                count += 1
print(count)
