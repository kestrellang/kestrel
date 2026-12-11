# images-jpeg

JPEG decoding for [`images`](../images), in pure Kestrel. Register it with a `Formats` value:

```kestrel
import images.(Image, Rgba8, Formats)
import images.jpeg.(JpegFormat)

var formats = Formats.standard;
formats.add(JpegFormat());
let photo = try Image[Rgba8].load(path: "photo.jpg", formats: formats);
```

## Scope

Decoding matches libjpeg-turbo (what Pillow uses) sample for sample: the same integer IDCT ("islow"), the same "fancy" chroma upsampling and the same YCbCr tables. The tests check every fixture against Pillow byte for byte.

| | Supported |
|---|---|
| Processes | Baseline and extended sequential (SOF0, SOF1) and progressive (SOF2), Huffman coded, 8-bit samples |
| Components | 1 (gray), 3 (YCbCr or RGB) and 4 (CMYK or YCCK) |
| Sampling | Any integer ratio: 4:4:4, 4:2:2, 4:2:0, 4:4:0, 4:1:1 and others. 2× ratios use libjpeg's triangular ("fancy") filter, other ratios replicate samples. |
| Scans | Interleaved and non-interleaved, restart intervals, multi-scan sequential files |
| Metadata | EXIF (orientation applied by the load helpers), XMP, ICC profiles split over several APP2 segments, JFIF density, comments; other APPn segments kept raw |

**Color.** The output layout is `gray8`, `rgb8` or `cmyk8`, never planar YCbCr. The color transform follows libjpeg's rules: three components are YCbCr unless an Adobe marker says "no transform" or the component IDs spell R, G, B; four components are CMYK unless the Adobe marker says YCCK. CMYK and YCCK files written by Adobe software store inverted values, so files with an Adobe marker are inverted back, the same as Pillow, and `cmyk8` always means 0 = no ink. Converting CMYK to RGB uses `images`' naive formula; the embedded ICC profile is kept but not applied.

**Streaming.** Markers are parsed as bytes arrive. Each scan's entropy-coded data is decoded once the whole scan is buffered, and rows go to the sink after the last scan, so a progressive file costs one coefficient buffer (2 bytes per sample) and a baseline file one sample plane per component.

**Not supported:** files with no DHT segment (Motion JPEG frames that rely on the standard tables), arithmetic coding (SOF9 to SOF11), lossless and hierarchical JPEG (SOF3, SOF5 to SOF7), 12-bit and 16-bit samples, DNL-defined heights, fractional sampling ratios (libjpeg rejects these too), MPO's extra images, and encoding (planned).

## Performance

On a 2000 × 1500 photo-like image built with `-O 1`, a whole-process decode to RGBA takes about 0.07 s for baseline 4:2:0 and 0.10 s for progressive. Pillow (libjpeg-turbo with SIMD) takes about 0.021 s and 0.035 s.

## Tests

```sh
lang/images-jpeg/tests/run.sh       # needs target/release/kestrel
```

`make_fixtures.py` writes the fixture JPEGs with Pillow (every sampling factor, progressive, restart intervals, gray, CMYK, odd sizes, metadata) and records the CRC-32 of the pixels Pillow decodes. `fixtures.ks` decodes each file whole and in 1 and 7 byte chunks and compares, along with truncated and corrupt files that must fail.
