# images-webp

WebP decoding and lossless encoding for [`images`](../images), in pure Kestrel: lossy (VP8) and lossless (VP8L) stills and animations, with alpha.

```kestrel
import images.(Image, Rgba8, Formats, Animation)
import images.webp.(WebpFormat)

var formats = Formats.standard;
formats.add(WebpFormat());
let logo = try Image[Rgba8].load(path: "logo.webp", formats: formats);
let frames = (try Animation.load(path: "loader.webp", formats: formats)).composited[Rgba8]();
```

## What's supported

- **Lossless (VP8L):** the whole bitstream. That covers all four transforms (predictor with all 14 modes, color, subtract green, and color indexing with packed 1, 2 and 4-bit indices), the color cache, LZ77 back-references with the 120 short distance codes, and meta prefix codes. Output is `rgb8`, or `rgba8` when the file says it uses alpha.
- **Lossy (VP8):** key frames as libwebp decodes them, sample for sample: segments, token partitions, every intra mode, the simple and normal loop filters with sharpness, and libwebp's "fancy" chroma upsampling and YUV to RGB conversion. Output is `rgb8`, or `rgba8` with an ALPH chunk or in an animation.
- **Alpha (ALPH):** raw or VP8L-compressed, with the horizontal, vertical and gradient filters. Preprocessing only affects libwebp's optional alpha dithering, which is off by default, so it's ignored.
- **Container:** simple files and the extended VP8X layout.
- **Animation:** ANIM and ANMF frames become images with `FrameInfo`, holding the region, duration, disposal, blending (`.over` or `.source`) and loop count (0 = forever). Compose them with `Animation` or `FrameCompositor` from `images`.
- **Metadata:** ICC profiles, EXIF (the load helpers apply its orientation) and XMP. Unknown chunks are kept raw.
- **Streaming:** chunks are parsed as bytes arrive, and each image is decoded once its whole chunk has arrived.

## Encoding

`WebpFormat().encode(image, options)` and `encode(animation:options:)` (or `save(path:)` on an image or `Animation`) write lossless VP8L. Pixels survive exactly, including the color of fully transparent pixels.

- Images with at most 256 colors use the color-indexing transform, packing 2, 4 or 8 indices per pixel for small palettes. Others use subtract green and the predictor transform, picking the best of the 14 modes for each 16 × 16 tile.
- LZ77 looks at the pixel to the left, the one above and a hash chain, and sends nearby offsets with the short distance codes. A color cache of 16, 128 or 1024 entries is added when its estimated size is smaller. One group of length-limited prefix codes covers the image.
- Animations keep each frame's region, duration, disposal, blending and loop count. WebP can't restore the previous canvas or place a frame at an odd offset, so when a frame needs either, every frame is composited and stored whole instead.
- ICC, EXIF and XMP are written when `keepMetadata` is set.

Files come out about 4% larger than libwebp's default lossless setting on the test fixtures, and 10% larger on a 2000 × 1500 photo, mostly for lack of the cross-color transform and per-region prefix codes. That photo encodes in about 1.8 s including loading the PNG; Pillow takes 1.05 s.

**Not supported yet:** lossy encoding.

## Performance

A 2000 × 1500 RGBA lossless file (libwebp method 4) decodes in about 0.22 s, whole process, built with `-O 1`. Pillow takes about 0.085 s. A 2000 × 1500 lossy file (quality 80) takes about 0.13 s, or 0.20 s with alpha; Pillow takes about 0.06 s and 0.09 s.

## Tests

```sh
lang/images-webp/tests/run.sh       # needs target/release/kestrel
```

`make_fixtures.py` writes lossless fixtures with Pillow (libwebp). They cover 1×1 to 150×100, RGB and RGBA, every compression method, 2 to 200-color images that use color indexing, a flat image, metadata, and opaque and transparent animations. It also writes lossy fixtures: 1×1 to 128×96 with and without alpha, qualities 0 to 100, every method, flat blocks, lossy alpha, metadata and lossy animations, plus ImageMagick-encoded files for each loop filter type and sharpness, no filter, one or four segments, eight token partitions, sharp YUV, and raw, unfiltered, horizontal, vertical and gradient alpha. It records each composited frame as Pillow decodes it. `fixtures.ks` decodes every file as an `Animation`, whole and in 1 and 7 byte chunks, and checks the canvas, the loop count, the durations and every frame's pixels. Corrupt files, including a truncated lossy one, must fail. `encode.ks` re-encodes every fixture (lossy ones too) and synthetic images (palettes of 1 to 257 colors, gradients, alpha, extreme aspect ratios, animations with odd offsets and restore-previous) and checks they decode to the same pixels; `check_encoded_with_python.py` checks Pillow sees the same frames.
