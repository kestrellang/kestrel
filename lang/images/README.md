# Images

Image decoding, encoding and processing for Kestrel, in pure Kestrel. PNG, QOI, BMP and ICO are built in; other packages add formats ([JPEG](../images-jpeg), [GIF](../images-gif), [WebP](../images-webp), [TIFF](../images-tiff), [PNM](../images-pnm), [TGA](../images-tga), [Radiance HDR](../images-hdr), [OpenEXR](../images-exr), [DDS](../images-dds), [PSD](../images-psd); [AVIF and HEIC](../images-heif) and [JPEG XL](../images-jxl) are described but not yet decoded) through a registry.

## Installation

```toml
[dependencies]
images = { path = "../../lang/images" }
```

`images` depends on [`deflate`](../deflate) for PNG's compression.

## Usage

```kestrel
import images.(Image, Rgba8, Rect)

var photo = try Image[Rgba8].load(path: "cat.png");    // upright, converted to 8-bit RGBA
photo(10, 20) = Rgba8(r: 255, g: 0, b: 0, a: 255);
let thumb = photo.resized(width: 256, height: 192);      // Lanczos3 in linear light
let face = photo.cropped(rect: Rect(x: 40, y: 30, width: 100, height: 100));
try thumb.save(path: "thumb.png");                       // format from the extension
let bytes = try photo.encoded(format: "qoi");
```

`RawImage` keeps exactly what the file had (16-bit samples, HDR color, metadata) for converters and lossless re-encoding:

```kestrel
import images.(RawImage, RgbaF32, ConversionOptions)

let raw = try RawImage.load(path: "scan.png");
print(raw.layout.description);                           // "rgb16"
print(raw.color.isHighDynamicRange);
let linear = try raw.converted[RgbaF32](options: ConversionOptions());
```

Streaming: bytes go in as they arrive and rows come out to a sink, so a huge image or a network body never has to sit in memory at once.

```kestrel
import images.(PngFormat, ImageFormat, DecodeOptions, ImageSink, CollectingSink)

var decoder = PngFormat().makeDecoder(DecodeOptions());
var sink: any ImageSink = MyThumbnailSink(width: 256);
for chunk in body { try decoder.write(chunk, into: sink); }
try decoder.finish(into: sink);
```

Describing a file without decoding it (size, layout, color, orientation, ICC, EXIF, XMP):

```kestrel
import images.ImageInfo

let infos = try ImageInfo.probe(path: "photo.avif", formats: formats);
print(infos(0).width);
```

Adding a format:

```kestrel
var formats = Formats.standard;
formats.add(WebpFormat());                               // any `ImageFormat`
let image = try Image[Rgba8].load(path: "cat.webp", formats: formats);
```

## What's supported

| | Decode | Encode |
|---|---|---|
| PNG | Every color type and bit depth, Adam7 interlacing, palettes and tRNS, cICP, iCCP, gAMA, pHYs, text, eXIf; unknown chunks kept. APNG animations frame by frame (a default image that isn't a frame is skipped). | 8 and 16-bit gray, gray+alpha, RGB, RGBA; per-row filter choice; metadata and cICP written back; APNG animations (`encode(animation:options:)`) |
| QOI | RGB and RGBA | RGB and RGBA |
| BMP | 1, 4 and 8-bit palettes; 16, 24 and 32-bit, with bit-field masks and alpha | 24-bit RGB, 32-bit RGBA |
| ICO, CUR | Every entry, PNG or BMP (1 to 32-bit, AND-mask transparency), largest first, so `decode` gives the biggest size | |

- **Pixel types:** `Gray8`, `GrayAlpha8`, `Gray16`, `Rgb8`, `Rgba8`, `Bgra8`, `Rgba16`, `RgbaF16`, `RgbaF32`. Images store plain bytes, so `Image[P]` and `RawImage` convert without copying.
- **Color:** CICP code points (sRGB, linear, Display P3, BT.2020, PQ, HLG). Conversion handles transfer curves, primaries and premultiplied alpha. HDR loaded into an integer type is tone mapped with BT.2390 (1000-nit content to SDR white at 203 nits); float types get linear light with values above 1. ICC profiles are kept but not applied.
- **Operations:** crop, zero-copy views, flips, 90° rotations, resize (nearest, bilinear, Lanczos3, with pixel centers at +0.5), alpha blending, fill. Resize and blend work in linear light with premultiplied alpha.
- **Animation:** `Animation` gathers a file's frames with their timing and loop count. `FrameCompositor` draws them onto the canvas one at a time, handling disposal (none, background, previous) and blending (source, or straight-alpha over). Any format fills in `FrameInfo` and gets this for free. `RawImage.decode` returns an animation's first frame placed on its canvas. `Animation(stills:durationMilliseconds:loopCount:)` builds one to encode, and `Animation.save(path:)` writes it with any format that stores animations.
- **Palettes:** `IndexedImage(quantizing:maxColors:dither:)` turns an rgba8 image into palette indices: exact when it has few enough colors, otherwise median cut with optional Floyd–Steinberg dithering.
- **Orientation:** EXIF orientation is read and recorded on `RawImage`; `Image[P]` helpers apply it.
- **Safety:** `DecodeOptions.maxPixels` (default 100 million) and `maxMetadataBytes` guard against decompression bombs.

JPEG, GIF, WebP, TIFF, PNM, TGA, Radiance HDR, OpenEXR and DDS decoding and encoding (lossless only for WebP), and PSD decoding, are in [`images-jpeg`](../images-jpeg), [`images-gif`](../images-gif), [`images-webp`](../images-webp), [`images-tiff`](../images-tiff), [`images-pnm`](../images-pnm), [`images-tga`](../images-tga), [`images-hdr`](../images-hdr), [`images-exr`](../images-exr), [`images-dds`](../images-dds) and [`images-psd`](../images-psd). [`images-heif`](../images-heif) (AVIF, HEIC) and [`images-jxl`](../images-jxl) describe their images through `ImageInfo.probe` but can't decode pixels yet. Not yet: planar YCbCr conversion, and a streaming encoder.

## Performance

On a 2000 × 2000 RGBA PNG (8.4 MB), built with `-O 1`: decode about 0.7 s, PNG encode about 3 s, QOI encode about 0.1 s, Lanczos resize to 500 × 500 about 0.3 s. Pillow (C) decodes the same file in about 0.12 s and encodes it in about 2.2 s. Later measurement: a 2000 × 1500 noisy photo-like PNG decodes to RGBA in about 0.13 s (RGB source) and 0.16 s (RGBA source), against Pillow's 0.063 s and 0.073 s.

## Tests

```sh
lang/images/tests/run.sh            # needs target/release/kestrel
```

- `pngsuite.ks` decodes all 175 [PngSuite](http://www.schaik.com/pngsuite/) images whole and fed 1 and 7 bytes at a time, and checks pixels against Pillow (`make_fixtures.py` regenerates the expected values). The 14 corrupt files must fail.
- `ico.ks` decodes hand-built and Pillow-written icons and a cursor (PNG and 1 to 32-bit BMP entries) whole and in chunks, and checks every entry against Pillow (`make_ico_fixtures.py` regenerates them).
- `apng.ks` decodes Pillow-written APNGs (every disposal and blend, cropped frames, palettes, a default image that isn't a frame, a delay too long for milliseconds) whole and in chunks, checks every composited frame, then re-encodes each one and checks it plays the same (`make_apng_fixtures.py` regenerates them). Pillow restores the canvas wrongly after a blended frame with `APNG_DISPOSE_OP_PREVIOUS`, so those expectations come from a direct reading of the spec instead. `check_apng_with_python.py` checks Pillow reads every re-encoded file.
- `features.ks` covers round trips through every encoder, color and HDR conversion, metadata, orientation, operations, limits and malformed input.
- `check_with_python.py` checks that Pillow reads every file the package writes.
