# images-tga

Truevision TGA decoding and encoding for [`images`](../images), in pure Kestrel.

```kestrel
import images.(Image, Rgba8, Formats, EncodeOptions)
import images.tga.(TgaFormat)

var formats = Formats.standard;
formats.add(TgaFormat());
let texture = try Image[Rgba8].load(path: "grass.tga", formats: formats);
let bytes = try TgaFormat(rle: false).encode(texture.toRaw(), EncodeOptions());
```

## Decoding

- **Types:** color-mapped (1, 9), true color (2, 10) and gray (3, 11), raw or run-length encoded, including packets that cross rows.
- **Pixels:** 8 and 16-bit indices into 15, 16, 24 or 32-bit color maps (which may start past entry 0); 15, 16, 24 and 32-bit color; 8-bit gray, 16-bit gray+alpha, and 1-bit gray as Pillow writes it.
- **Orientation:** bottom-up or top-down, left-to-right or right-to-left, always delivered top row first.
- **Output layouts:** `gray8`, `grayAlpha8`, `rgb8` and `rgba8`. 5-bit channels are widened to 8 bits.
- **Alpha:** 32-bit pixels and 16-bit pixels with an attribute bit carry alpha. A TGA 2.0 extension area decides when present: type 0 or 1 drops the alpha, 3 keeps it and 4 marks it `.premultiplied`. Without one, an alpha that is zero everywhere is treated as unused, as many writers leave it.

TGA has no magic number, so `matches` checks that the header's fields are consistent. Every other format here fails that check on its magic number (its second byte would be the color map type, which must be 0 or 1, and ICO's type 1 needs a color map it doesn't declare). Decoding starts in `finish`, since the footer is at the end.

## Encoding

`gray8`, `grayAlpha8`, `rgb8` and `rgba8`, top-down, run-length encoded by default (`TgaFormat(rle: false)` for raw). Packets don't cross rows. A TGA 2.0 extension area and footer record the alpha type (straight or premultiplied).

## Performance

A 2000 × 1500 RGBA file decodes in about 0.07 s run-length encoded and 0.045 s raw, whole process, built with `-O 1`.

## Tests

```sh
lang/images-tga/tests/run.sh       # needs target/release/kestrel
```

`make_fixtures.py` writes 39 fixtures with Pillow, ImageMagick and a small TGA writer of its own, and records each file's expected layout, alpha mode and pixel CRC from the source pixels. They cover every type and depth, color maps with 16-bit indices, offsets and 15 or 32-bit entries, both row orders and directions, packets across rows, image IDs, every extension-area alpha type and four corrupt files. `fixtures.ks` decodes each whole and in 7-byte pieces, then re-encodes every image and a synthetic image of each layout both ways and checks they round-trip. `check_encoded_with_python.py` checks Pillow and ImageMagick read every encoded file to the same pixels.
