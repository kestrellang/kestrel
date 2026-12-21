"""Builds the fixture tree tests/run.sh archives: files of awkward sizes,
long and non-ASCII names, nested and empty directories, symbolic and hard
links, and odd modes. Usage: make_tree.py <dir>"""
import os
import sys

root = sys.argv[1]
os.makedirs(root)


def write(rel, data, mode=0o644):
    path = os.path.join(root, rel)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "wb") as f:
        f.write(data)
    os.chmod(path, mode)


write("empty.txt", b"")
write("one.txt", b"x")
write("block.bin", bytes(range(256)) * 2)            # exactly 512 bytes
write("block-plus.bin", bytes(range(256)) * 2 + b"!")
write("big.bin", bytes((i * 7919) % 251 for i in range(300000)))
write("script.sh", b"#!/bin/sh\necho hi\n", 0o755)
write("readonly.txt", b"look, don't touch\n", 0o444)
write("dir/nested/deeper/file.txt", b"deep\n")
os.makedirs(os.path.join(root, "dir/empty-dir"))
write("café/日本語.txt", "unicode names\n".encode())
# 99, 100 and 101 byte names straddle ustar's name field.
for n in (99, 100, 101):
    write("n" * n, b"%d\n" % n)
# A long path that splits into ustar prefix/name, and one that can't.
write("/".join(["segment%02d" % i for i in range(12)]) + "/split.txt", b"split\n")
write("x" * 120 + "/" + "y" * 150 + ".txt", b"pax\n")
os.symlink("one.txt", os.path.join(root, "link-to-one"))
os.symlink("../one.txt", os.path.join(root, "dir/up-link"))
os.symlink("l" * 150, os.path.join(root, "long-target-link"))
os.link(os.path.join(root, "one.txt"), os.path.join(root, "hard-one"))
