# images-hdr

Radiance HDR (RGBE) decoding and encoding for [`images`](../images), in pure Kestrel.

```kestrel
import images.(RawImage, Formats, EncodeOptions)
import images.hdr.(HdrFormat)

var formats = Formats.standard;
formats.add(HdrFormat());
let sky = try RawImage.load(path: "sky.hdr", formats: formats);    // rgbF32, linear
let bytes = try HdrFormat().encode(sky, EncodeOptions());
```

## Decoding

- **Pixels:** `32-bit_rle_rgbe`, as run-length encoded scanlines, old-style repeat markers (including chained ones) or flat.
- **Orientation:** all eight resolution lines (`-Y H +X W` and its flips and rotations), always delivered top row first.
- **Output:** `rgbF32` with `ColorInfo.linearSrgb`, using Radiance's definition: (mantissa + 0.5) × 2^(exponent − 136), and 0 when the exponent byte is 0.
- **Header:** `#?RADIANCE`, `#?RGBE` or any `#?` signature. `EXPOSURE`, `GAMMA`, `PRIMARIES` and comments are skipped, so values come out as stored.

**Not supported:** `32-bit_rle_xyze` (CIE XYZ) files.

## Encoding

`rgbF32` (everything else converts to it), as `-Y H +X W` with run-length encoded scanlines when the width is 8 to 32767, flat otherwise. Each pixel shares the largest component's exponent; mantissas round down, so a decoded image re-encodes to the same bytes. Negative and NaN components are written as 0, and values past 2^127 saturate.

## Performance

A 2000 × 1500 file decodes in about 0.13 s, whole process, built with `-O 1`.

## Tests

```sh
lang/images-hdr/tests/run.sh       # needs target/release/kestrel
```

`make_fixtures.py` writes 20 fixtures: RGBE values made from a synthetic pattern (from 2^-30 to 2^30, with runs and zeros) in every scanline encoding and orientation, one from ImageMagick, and five corrupt files. `fixtures.ks` decodes each whole and in 7-byte pieces, checks re-encoding gives the same floats, and checks synthetic images (with negatives and a NaN) come back within RGBE's precision. `check_encoded_with_python.py` reads every encoded file with a reference reader of its own and with ImageMagick.
