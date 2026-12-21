#!/usr/bin/env python3
"""Differential test: random byte strings in every charset, decoded by this
package (the binary built from differential.ks) and by encoding_rs (the
binary built from reference/). Prints one PASS line per charset, or FAIL
with the first few disagreements.

Usage: differential.py <ours> <reference> [cases per charset]
"""

import random
import subprocess
import sys

LABELS = [
    "utf-8", "utf-16le", "utf-16be", "ibm866", "iso-8859-2", "iso-8859-3",
    "iso-8859-4", "iso-8859-5", "iso-8859-6", "iso-8859-7", "iso-8859-8",
    "iso-8859-8-i", "iso-8859-10", "iso-8859-13", "iso-8859-14",
    "iso-8859-15", "iso-8859-16", "koi8-r", "koi8-u", "macintosh",
    "windows-874", "windows-1250", "windows-1251", "windows-1252",
    "windows-1253", "windows-1254", "windows-1255", "windows-1256",
    "windows-1257", "windows-1258", "x-mac-cyrillic", "gbk", "gb18030",
    "big5", "euc-jp", "iso-2022-jp", "shift_jis", "euc-kr", "replacement",
    "x-user-defined",
]


def random_bytes(rng, label):
    """Bytes biased toward each family's lead, trail and escape bytes."""
    out = []
    for _ in range(rng.randint(1, 12)):
        pick = rng.randrange(10)
        if label == "iso-2022-jp" and pick < 2:
            out += [0x1B, rng.choice([0x24, 0x28]), rng.choice([0x40, 0x42, 0x49, 0x4A, 0x41])]
        elif label.startswith("utf-16") and pick < 3:
            unit = 0xD800 + rng.randrange(0x800)
            pair = [unit >> 8, unit & 0xFF]
            out += pair if label == "utf-16be" else pair[::-1]
        elif label == "gb18030" and pick < 2:
            out += [0x81 + rng.randrange(4), 0x30 + rng.randrange(10),
                    0x81 + rng.randrange(126), 0x30 + rng.randrange(10)]
        elif label == "utf-8" and pick < 3:
            out += list(chr(rng.randrange(0x80, 0x110000)).encode("utf-8", "surrogatepass"))
        elif pick < 3:
            out.append(rng.randrange(0x80))
        else:
            out.append(rng.randrange(0x80, 0x100))
    return out


def run(binary, lines):
    result = subprocess.run([binary], input="".join(lines), capture_output=True, text=True, check=True)
    return result.stdout.split("\n")


def main():
    ours, reference = sys.argv[1], sys.argv[2]
    per_label = int(sys.argv[3]) if len(sys.argv) > 3 else 500
    rng = random.Random(20261211)  # fixed, so failures reproduce
    cases = [(label, random_bytes(rng, label)) for label in LABELS for _ in range(per_label)]
    lines = [f"{label} {bytes(data).hex()}\n" for label, data in cases]
    got, want = run(ours, lines), run(reference, lines)
    failures = {label: [] for label in LABELS}
    for i, (label, data) in enumerate(cases):
        if got[i] != want[i]:
            failures[label].append(f"{bytes(data).hex()}: ours {got[i]} reference {want[i]}")
    for label, found in failures.items():
        if not found:
            print(f"PASS differential {label}")
            continue
        print(f"FAIL differential {label} ({len(found)} of {per_label})")
        for line in found[:3]:
            print(f"  {line}")


if __name__ == "__main__":
    main()
