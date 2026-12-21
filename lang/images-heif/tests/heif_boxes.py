"""A small HEIF reader and writer for building test files: it reads the
items, properties and references of a real AVIF or HEIC file and writes
them back, after the caller adds or changes properties (rotation, mirror,
clean aperture, colour), references (premultiplied alpha) or items (grids).
"""
import struct


def boxes(data, start=0, end=None):
    end = len(data) if end is None else end
    out = []
    at = start
    while at + 8 <= end:
        size, kind = struct.unpack(">I4s", data[at:at + 8])
        header = 8
        if size == 1:
            size = struct.unpack(">Q", data[at + 8:at + 16])[0]
            header = 16
        elif size == 0:
            size = end - at
        out.append((kind, at + header, at + size))
        at += size
    return out


def find(found, kind):
    for k, s, e in found:
        if k == kind:
            return s, e
    return None


def box(kind, body):
    return struct.pack(">I4s", 8 + len(body), kind) + body


def full_box(kind, version, flags, body):
    return box(kind, struct.pack(">I", (version << 24) | flags) + body)


class Item:
    def __init__(self, id, kind, data=b"", content_type=None, name=b""):
        self.id = id
        self.kind = kind
        self.data = data
        self.content_type = content_type
        self.name = name
        self.properties = []  # (box bytes, essential)


class Heif:
    def __init__(self):
        self.brands = (b"mif1", 0, [b"mif1"])
        self.primary = 1
        self.items = {}
        self.references = []  # (kind, from, [to])

    @staticmethod
    def read(data):
        heif = Heif()
        top = boxes(data)
        s, e = find(top, b"ftyp")
        major = data[s:s + 4]
        minor = struct.unpack(">I", data[s + 4:s + 8])[0]
        compatible = [data[i:i + 4] for i in range(s + 8, e, 4)]
        heif.brands = (major, minor, compatible)
        ms, me = find(top, b"meta")
        meta = boxes(data, ms + 4, me)
        s, e = find(meta, b"pitm")
        heif.primary = struct.unpack(">H", data[s + 4:s + 6])[0] if data[s] == 0 else struct.unpack(">I", data[s + 4:s + 8])[0]
        s, e = find(meta, b"iinf")
        count_size = 2 if data[s] == 0 else 4
        for kind, bs, be in boxes(data, s + 4 + count_size, e):
            version = data[bs]
            at = bs + 4
            if version == 2:
                id = struct.unpack(">H", data[at:at + 2])[0]
                at += 2
            else:
                id = struct.unpack(">I", data[at:at + 4])[0]
                at += 4
            at += 2
            item_type = data[at:at + 4]
            at += 4
            name_end = data.index(b"\0", at, be)
            name = data[at:name_end]
            at = name_end + 1
            content_type = None
            if item_type == b"mime":
                ct_end = data.index(b"\0", at, be) if b"\0" in data[at:be] else be
                content_type = data[at:ct_end]
            heif.items[id] = Item(id, item_type, content_type=content_type, name=name)
        idat = find(meta, b"idat")
        s, e = find(meta, b"iloc")
        version = data[s]
        sizes, more = data[s + 4], data[s + 5]
        offset_size, length_size, base_size = sizes >> 4, sizes & 15, more >> 4
        index_size = more & 15 if version in (1, 2) else 0
        at = s + 6
        if version < 2:
            count = struct.unpack(">H", data[at:at + 2])[0]
            at += 2
        else:
            count = struct.unpack(">I", data[at:at + 4])[0]
            at += 4

        def take(n):
            nonlocal at
            v = int.from_bytes(data[at:at + n], "big") if n else 0
            at += n
            return v

        for _ in range(count):
            id = take(2 if version < 2 else 4)
            method = take(2) & 15 if version in (1, 2) else 0
            take(2)
            base = take(base_size)
            chunks = []
            for _ in range(take(2)):
                take(index_size)
                offset = base + take(offset_size)
                length = take(length_size)
                origin = idat[0] if method == 1 else 0
                chunks.append(data[origin + offset:origin + offset + length])
            heif.items[id].data = b"".join(chunks)
        s, e = find(meta, b"iprp")
        parts = boxes(data, s, e)
        cs, ce = find(parts, b"ipco")
        properties = [data[ps - 8:pe] for _, ps, pe in boxes(data, cs, ce)]
        for kind, ps, pe in parts:
            if kind != b"ipma":
                continue
            version, flags = data[ps], int.from_bytes(data[ps + 1:ps + 4], "big")
            at = ps + 4
            for _ in range(take(4)):
                id = take(2 if version < 1 else 4)
                for _ in range(take(1)):
                    if flags & 1:
                        v = take(2)
                        essential, index = bool(v & 0x8000), v & 0x7FFF
                    else:
                        v = take(1)
                        essential, index = bool(v & 0x80), v & 0x7F
                    heif.items[id].properties.append((properties[index - 1], essential))
        found = find(meta, b"iref")
        if found:
            s, e = found
            id_size = 2 if data[s] == 0 else 4
            for kind, rs, re in boxes(data, s + 4, e):
                at = rs
                frm = take(id_size)
                to = [take(id_size) for _ in range(take(2))]
                heif.references.append((kind, frm, to))
        return heif

    def write(self):
        major, minor, compatible = self.brands
        ftyp = box(b"ftyp", major + struct.pack(">I", minor) + b"".join(compatible))
        hdlr = full_box(b"hdlr", 0, 0, bytes(4) + b"pict" + bytes(12) + b"\0")
        pitm = full_box(b"pitm", 0, 0, struct.pack(">H", self.primary))
        ids = sorted(self.items)
        infes = b""
        for id in ids:
            item = self.items[id]
            body = struct.pack(">HH", id, 0) + item.kind + item.name + b"\0"
            if item.content_type is not None:
                body += item.content_type + b"\0"
            infes += full_box(b"infe", 2, 0, body)
        iinf = full_box(b"iinf", 0, 0, struct.pack(">H", len(ids)) + infes)
        unique = []
        associations = b""
        for id in ids:
            entries = b""
            for prop, essential in self.items[id].properties:
                if prop not in unique:
                    unique.append(prop)
                entries += bytes([(0x80 if essential else 0) | (unique.index(prop) + 1)])
            associations += struct.pack(">HB", id, len(self.items[id].properties)) + entries
        ipma = full_box(b"ipma", 0, 0, struct.pack(">I", len(ids)) + associations)
        iprp = box(b"iprp", box(b"ipco", b"".join(unique)) + ipma)
        refs = b"".join(box(kind, struct.pack(">HH", frm, len(to)) + b"".join(struct.pack(">H", t) for t in to)) for kind, frm, to in self.references)
        iref = full_box(b"iref", 0, 0, refs) if self.references else b""

        def meta_with(base):
            entries = b""
            offset = base
            for id in ids:
                n = len(self.items[id].data)
                entries += struct.pack(">HHHII", id, 0, 1, offset, n)
                offset += n
            iloc = full_box(b"iloc", 0, 0, bytes([0x44, 0x00]) + struct.pack(">H", len(ids)) + entries)
            return full_box(b"meta", 0, 0, hdlr + pitm + iloc + iinf + iprp + iref)

        size = len(meta_with(0))
        meta = meta_with(len(ftyp) + size + 8)
        mdat = box(b"mdat", b"".join(self.items[id].data for id in ids))
        return ftyp + meta + mdat

    def property(self, id, kind):
        for prop, _ in self.items[id].properties:
            if prop[4:8] == kind:
                return prop
        return None

    def drop_property(self, id, kind):
        self.items[id].properties = [(p, e) for p, e in self.items[id].properties if p[4:8] != kind]


def irot(quarter_turns):
    return box(b"irot", bytes([quarter_turns & 3]))


def imir(axis):
    return box(b"imir", bytes([axis & 1]))


def clap(width, height):
    return box(b"clap", struct.pack(">8I", width, 1, height, 1, 0, 1, 0, 1))


def nclx(primaries, transfer, matrix, full_range=True):
    return box(b"colr", b"nclx" + struct.pack(">HHHB", primaries, transfer, matrix, 0x80 if full_range else 0))


def icc(profile):
    return box(b"colr", b"prof" + profile)
