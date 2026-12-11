# images-gif

GIF decoding for [`images`](../images), in pure Kestrel: still images and animations.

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

**Not supported:** encoding (planned) and plain-text extensions, which are skipped as browsers do.

## Tests

```sh
lang/images-gif/tests/run.sh        # needs target/release/kestrel
```

`make_fixtures.py` writes still and animated fixtures with Pillow: 1×1 to 160×120, 2 to 256 colors, interlaced and not, every disposal method, transparency, local palettes and loop counts. It records each composited frame as Pillow shows it. `fixtures.ks` decodes each file as an `Animation`, whole and in 1 and 7 byte chunks, and checks the canvas, the loop count, the durations and each frame's pixels. Truncated and corrupt files must fail.
