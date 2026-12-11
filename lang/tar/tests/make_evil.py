"""Writes archives extraction must refuse. Usage: make_evil.py <dir>"""
import io
import os
import sys
import tarfile

out = sys.argv[1]
os.makedirs(out, exist_ok=True)


def archive(name, members):
    with tarfile.open(os.path.join(out, name), "w", format=tarfile.PAX_FORMAT) as t:
        for info, data in members:
            t.addfile(info, io.BytesIO(data) if data is not None else None)


def file(path, data=b"pwned\n"):
    info = tarfile.TarInfo(path)
    info.size = len(data)
    return (info, data)


def link(path, target):
    info = tarfile.TarInfo(path)
    info.type = tarfile.SYMTYPE
    info.linkname = target
    return (info, None)


archive("dotdot.tar", [file("ok.txt", b"fine\n"), file("../escaped.txt")])
archive("deep-dotdot.tar", [file("a/b/../../../escaped.txt")])
archive("absolute.tar", [file(os.path.abspath(os.path.join(out, "escaped-abs.txt")))])
archive("link-out.tar", [link("evil", "../"), file("evil/escaped.txt")])
archive("link-abs.tar", [link("evil", "/tmp")])
# Each link stays inside on its own, but "sub/s1" is the root, so
# "sub/s2" -> "s1/../x" lands outside. Writing through it must fail.
archive("link-chain.tar", [link("sub/s1", ".."), link("sub/s2", "s1/.."), file("sub/s2/escaped.txt")])
