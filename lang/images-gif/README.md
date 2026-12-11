# images-gif

GIF decoding and encoding for [`images`](../images), in pure Kestrel: still images and animations.

```kestrel
import images.(Image, Rgba8, Formats, Animation)
import images.gif.(GifFormat)

var formats = Formats.standard;
formats.add(GifFormat());
let still = try Image[Rgba8].load(path: "logo.gif", formats: formats);   // first frame, on its canvas
let animation = try Animation.load(path: "spinner.gif", formats: formats);
let frames = try animation.composited[Rgba8]();                          // every frame, full canvas
```

## What's supported

- GIF87a and GIF89a, any palette size, global and local color tables, interlacing.
- **Animation:** each frame goes to the sink as its own `rgba8` image with `FrameInfo`: its region on the canvas, its duration, its disposal (none, background or previous) and `.over` blending, since a transparent index leaves the canvas showing. `Animation` and `FrameCompositor` from `images` draw the frames onto the canvas. Disposal to background clears to transparent, as browsers do.
- **Loop count:** from the NETSCAPE2.0 extension. GIF stores repeats after the first play, so a stored 3 becomes `loopCount` 4. 0 means forever, and files without the extension play once.
- **Metadata:** comments as text, and the XMP application extension.
- **Leniency:** a file that stops between blocks without a trailer is accepted once it holds a frame. LZW data that ends early leaves the rest of the frame at index 0. Indices past the palette are black.
- **Streaming:** blocks are parsed as bytes arrive, and each frame is decoded and delivered once all of its data has arrived.

## Encoding

`GifFormat(maxColors:dither:)` encodes a still (`encode(image, options)`, or `save(path:)` on any image) or an animation (`encode(animation:options:)`, or `Animation.save(path:)`).

- **Colors:** each frame goes through `IndexedImage` from `images`. A frame with at most `maxColors` colors (256 by default) keeps them exactly. Other frames get a median-cut palette from a 6-bit-per-channel histogram, mapped to the nearest entry, with optional Floyd–Steinberg dithering. Pixels with alpha below 128 become the transparent index.
- **Palettes:** the first frame's palette is the global color table; later frames carry a local table when theirs differs.
- **Animation:** each frame keeps its region, duration (rounded to GIF's hundredths of a second), disposal and loop count (`loopCount` 1 writes no NETSCAPE2.0 extension). GIF always draws a frame over the canvas, so a `.source` frame with transparent pixels shows what was under it.
- **Metadata:** "comment" text entries become comment extensions when `keepMetadata` is set.
- **Speed:** a 2000 × 1500 photo encodes in about 0.35 s (0.47 s dithered) including loading the PNG, at `-O 1`. Pillow takes 2.4 s to save the same image.

**Not supported:** plain-text extensions (skipped as browsers do), and writing interlaced or XMP-carrying files.

## Tests

```sh
lang/images-gif/tests/run.sh        # needs target/release/kestrel
```

`make_fixtures.py` writes still and animated fixtures with Pillow: 1×1 to 160×120, 2 to 256 colors, interlaced and not, every disposal method, transparency, local palettes and loop counts. It records each composited frame as Pillow shows it. `fixtures.ks` decodes each file as an `Animation`, whole and in 1 and 7 byte chunks, and checks the canvas, the loop count, the durations and each frame's pixels. Truncated and corrupt files must fail. `encode.ks` re-encodes the fixtures and checks every composited frame, loop count and duration survives, then checks exact palettes, LZW table resets, quantization error (lower than Pillow's median cut on the same image) and transparency. `check_encoded_with_python.py` checks Pillow decodes every file it wrote to the same frames.
