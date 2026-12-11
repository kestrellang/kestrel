# images-webp

WebP decoding for [`images`](../images), in pure Kestrel: lossy (VP8) and lossless (VP8L) stills and animations, with alpha.

```kestrel
import images.(Image, Rgba8, Formats, Animation)
import images.webp.(WebpFormat)

var formats = Formats.standard;
formats.add(WebpFormat());
let logo = try Image[Rgba8].load(path: "logo.webp", formats: formats);
let frames = try Animation.load(path: "loader.webp", formats: formats).composited[Rgba8]();
```

## What's supported

- **Lossless (VP8L):** the whole bitstream. That covers all four transforms (predictor with all 14 modes, color, subtract green, and color indexing with packed 1, 2 and 4-bit indices), the color cache, LZ77 back-references with the 120 short distance codes, and meta prefix codes. Output is `rgb8`, or `rgba8` when the file says it uses alpha.
- **Lossy (VP8):** key frames as libwebp decodes them, sample for sample: segments, token partitions, every intra mode, the simple and normal loop filters with sharpness, and libwebp's "fancy" chroma upsampling and YUV to RGB conversion. Output is `rgb8`, or `rgba8` with an ALPH chunk or in an animation.
- **Alpha (ALPH):** raw or VP8L-compressed, with the horizontal, vertical and gradient filters. Preprocessing only affects libwebp's optional alpha dithering, which is off by default, so it's ignored.
- **Container:** simple files and the extended VP8X layout.
- **Animation:** ANIM and ANMF frames become images with `FrameInfo`, holding the region, duration, disposal, blending (`.over` or `.source`) and loop count (0 = forever). Compose them with `Animation` or `FrameCompositor` from `images`.
- **Metadata:** ICC profiles, EXIF (the load helpers apply its orientation) and XMP. Unknown chunks are kept raw.
- **Streaming:** chunks are parsed as bytes arrive, and each image is decoded once its whole chunk has arrived.

**Not supported yet:** encoding.

## Performance

A 2000 × 1500 RGBA lossless file (libwebp method 4) decodes in about 0.22 s, whole process, built with `-O 1`. Pillow takes about 0.085 s. A 2000 × 1500 lossy file (quality 80) takes about 0.30 s, or 0.33 s with alpha; Pillow takes about 0.06 s and 0.09 s.

## Tests

```sh
lang/images-webp/tests/run.sh       # needs target/release/kestrel
```

`make_fixtures.py` writes lossless fixtures with Pillow (libwebp). They cover 1×1 to 150×100, RGB and RGBA, every compression method, 2 to 200-color images that use color indexing, a flat image, metadata, and opaque and transparent animations. It also writes lossy fixtures: 1×1 to 128×96 with and without alpha, qualities 0 to 100, every method, flat blocks, lossy alpha, metadata and lossy animations, plus ImageMagick-encoded files for each loop filter type and sharpness, no filter, one or four segments, eight token partitions, sharp YUV, and raw, unfiltered, horizontal, vertical and gradient alpha. It records each composited frame as Pillow decodes it. `fixtures.ks` decodes every file as an `Animation`, whole and in 1 and 7 byte chunks, and checks the canvas, the loop count, the durations and every frame's pixels. Corrupt files, including a truncated lossy one, must fail.
