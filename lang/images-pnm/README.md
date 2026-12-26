# images-pnm

Netpbm (PBM, PGM, PPM, PAM) and PFM decoding and encoding for [`images`](../images), in pure Kestrel.

```kestrel
import images.(Image, Rgb8, RawImage, Formats, EncodeOptions)
import images.pnm.(PnmFormat)

var formats = Formats.standard;
formats.add(PnmFormat());
let frame = try Image[Rgb8].load(path: "frame.ppm", formats: formats);
let all = try RawImage.loadAll(path: "frames.pgm", formats: formats);   // concatenated images
let bytes = try PnmFormat().encode(frame.toRaw(), EncodeOptions());
```

## Decoding

- **Kinds:** P1 and P4 bitmaps, P2 and P5 graymaps, P3 and P6 pixmaps, P7 PAM (depth 1 to 4), and PF and Pf floats in either byte order.
- **Samples:** any maximum value from 1 to 65535, scaled to 8 bits (up to 255) or 16 bits (above). Plain (ASCII) and raw data, `#` comments in headers, and plain bits that run together.
- **Output layouts:** `gray8` for bitmaps (black is 0), `gray8`/`gray16` and `rgb8`/`rgb16` for graymaps and pixmaps, `gray`, `grayAlpha`, `rgb` or `rgba` in 8 or 16 bits for PAM (alpha is straight), and `grayF32` or `rgbF32` for PFM, top row first.
- **Several images** in one file come through as images 0, 1, ….

Decoding starts in `finish`. PFM's scale factor is read only for its byte order.

## Encoding

P5 and P6 for 8 and 16-bit gray and RGB, P7 for gray+alpha and RGBA, and little-endian PF or Pf for `grayF32` and `rgbF32`. `preferredLayout` maps everything else onto these (CMYK and palettes to RGB, other floats to `rgbF32`).

## Performance

A 2000 × 1500 P6 decodes in about 0.04 s (0.09 s at 16 bits), whole process, built with `-O 1`.

## Tests

```sh
lang/images-pnm/tests/run.sh       # needs target/release/kestrel
```

`make_fixtures.py` writes 39 fixtures with Pillow, ImageMagick and hand-written bytes, and records each image's expected layout and pixel CRC from the source samples. They cover every kind, plain and raw, odd maximum values, 16 bits, every PAM depth, both PFM byte orders, comments, concatenated images and eight corrupt files. `fixtures.ks` decodes each whole and in 7-byte pieces, then re-encodes every image and a synthetic image of each layout and checks they round-trip. `check_encoded_with_python.py` checks Pillow (gray PFM) or ImageMagick reads every encoded file to the same pixels.
