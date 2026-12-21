# images-tiff

TIFF decoding and encoding for [`images`](../images), in pure Kestrel.

```kestrel
import images.(Image, Rgb8, RawImage, Formats)
import images.tiff.(TiffFormat)

var formats = Formats.standard;
formats.add(TiffFormat());
let scan = try Image[Rgb8].load(path: "scan.tif", formats: formats);
let pages = try RawImage.loadAll(path: "document.tif", formats: formats);   // every page
let bytes = try TiffFormat(compression: .deflate).encode(scan.toRaw(), EncodeOptions());
```

## Decoding

- **Files:** classic TIFF and BigTIFF, little and big endian, every page in the directory chain (as images 0, 1, …). Reduced-resolution pages (thumbnails) come through as pages too.
- **Storage:** strips and tiles, chunky and planar, partial last strips and edge tiles, FillOrder 2.
- **Compression:** none, LZW (with pre-6.0 bit order detected), Deflate (8 and 32946) and PackBits, with horizontal differencing (8 to 32-bit samples) and the floating-point predictor.
- **Samples:** 1, 2, 4, 8, 10, 12, 14, 16, 24 and 32-bit unsigned and signed integers, and 16, 24, 32 and 64-bit floats.
- **Color:** WhiteIsZero and BlackIsZero gray, RGB, palettes, CMYK and unsubsampled YCbCr. The first extra sample is alpha when ExtraSamples says so (associated alpha gives `.premultiplied`).
- **Output layouts:** `gray8`, `grayAlpha8`, `rgb8`, `rgba8`, their 16-bit versions (deeper integers are cut to 16 bits, shallower ones scaled up), `cmyk8`, and `grayF32` to `rgbaF32` for floats. Palettes give `rgb8`.
- **Metadata:** orientation (applied by the load helpers), ICC profile, XMP and resolution.

Decoding starts in `finish`, since a TIFF's directories and data can be anywhere in the file.

**Not supported:** JPEG (old and new style), CCITT Group 3 and 4 fax, LZMA, ZSTD and WebP compression; subsampled YCbCr; CIELab and other photometric interpretations; EXIF sub-directories.

## Encoding

One little-endian page in strips of about 64 KiB, uncompressed or Deflate (the default) with horizontal differencing, or the floating-point predictor for floats. Layouts: 8 and 16-bit gray, gray+alpha, RGB and RGBA, `cmyk8`, and 32-bit float gray, gray+alpha, RGB and RGBA. Premultiplied images are marked as associated alpha. ICC profiles, XMP and resolution are written.

## Performance

A 2000 × 1500 RGB file decodes in about 0.16 s (LZW) or 0.14 s (Deflate), whole process, built with `-O 1`. Pillow (libtiff) takes about 0.04 s and 0.05 s.

## Tests

```sh
lang/images-tiff/tests/run.sh       # needs target/release/kestrel
```

`make_fixtures.py` writes 40 fixtures with Pillow (libtiff) and ImageMagick from synthetic pixels and records each page's expected layout and pixel CRC from those pixels. They cover every supported compression, 1 to 16-bit integers, half and single floats, gray with and without alpha, palettes, CMYK, tiles, planar storage, both byte orders, BigTIFF, several pages, orientation, resolution and an ICC profile. `fixtures.ks` decodes each whole and in 7-byte pieces, then re-encodes every page and a synthetic image of each layout both ways and checks they round-trip. `check_encoded_with_python.py` checks Pillow (8-bit, gray 16-bit and gray float) or ImageMagick (16-bit and float color) reads every encoded file to the same pixels.
