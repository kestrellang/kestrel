# images/jxl

JPEG XL for [`images`](../images), in pure Kestrel: what the file's headers say about its image, without the pixels. Decoding JPEG XL frames isn't supported yet, so `RawImage.decode` and `Image.load` fail with `.unsupported`; `ImageInfo.probe` describes the image.

```kestrel
import images.(ImageInfo, Formats)
import images.jxl.(JxlFormat)

var formats = Formats.standard;
formats.add(JxlFormat());
let info = (try ImageInfo.probe(path: "photo.jxl", formats: formats))(0);
```

## What `probe` reports

It reads a bare codestream (`FF 0A`) or a container, whose codestream is in a `jxlc` box or split across `jxlp` boxes. It reads the codestream's bit-packed `SizeHeader` and `ImageMetadata` up to the colour encoding.

- **Size:** every `SizeHeader` form (small sizes, U32 sizes and the seven aspect ratios). This is the stored size; the orientation is separate.
- **Layout:** gray or RGB from the colour space, plus alpha when an extra channel is alpha. Samples are 8-bit for up to 8 bits, 16-bit for up to 16, and `F32` for floating-point samples.
- **Alpha:** straight, or premultiplied when the alpha channel is marked associated.
- **Orientation:** the codestream's orientation (1 to 8, as EXIF numbers them).
- **Colour:** CICP-style `ColorInfo`. Primaries are sRGB, BT.2100, Display P3 (P3 with a D65 white) or DCI-P3, and custom primaries or white points report 2 (unspecified). Transfer is sRGB, linear, BT.709, PQ, HLG, DCI, or a gamma of 2.2 or 2.8 (CICP 4 and 5). When the file carries an ICC profile instead, only gray or colour is known, and the profile itself isn't read, since it is entropy-coded.
- **Metadata:** the container's `Exif` box (as TIFF bytes, after its header offset; some writers leave the offset out, which is tolerated) and `xml ` box (XMP). Brotli-compressed `brob` boxes are skipped.

Previews, animation headers and intrinsic sizes are read past but not reported.

## Tests

```sh
lang/images-jxl/tests/run.sh       # needs target/release/kestrel
```

`make_fixtures.py` writes 38 fixtures. Real files come from libjxl through imagecodecs (8 and 16-bit, gray, float, lossy and lossless) and pillow-jxl-plugin (a container with EXIF and XMP). A bit writer makes header-only files for every orientation, the size forms, previews, animation and intrinsic sizes, 6, 12 and half-float samples, extra channels with names, spot colours and colour filter arrays, premultiplied alpha, and each colour encoding. Further containers split the codestream into `jxlp` boxes inside its headers, declare a codestream box longer than the file, or use a 64-bit box size. There are four corrupt files. Before writing `expected.ks`, the script checks every valid file against libjxl's own reading of its headers, through `libjxl_info.py` (ctypes on the system libjxl). `fixtures.ks` probes each file whole and in 7-byte pieces, checks every field and the CRCs of the EXIF and XMP, and checks that decoding pixels fails as unsupported.
