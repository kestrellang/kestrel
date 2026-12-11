# images-exr

OpenEXR decoding and encoding for [`images`](../images), in pure Kestrel.

```kestrel
import images.(RawImage, Formats, EncodeOptions)
import images.exr.(ExrFormat)

var formats = Formats.standard;
formats.add(ExrFormat());
let render = try RawImage.load(path: "beauty.exr", formats: formats);       // rgbaF32, premultiplied
let parts = try RawImage.loadAll(path: "passes.exr", formats: formats);     // one image per part
let bytes = try ExrFormat(compression: .zip, pixelType: .half).encode(render, EncodeOptions());
```

## Decoding

- **Files:** scanline and tiled images, single-part or multi-part (each image part is an image; deep parts are skipped), any line order, data windows anywhere. Tiled files give level 0 of one-level, mipmap and ripmap files.
- **Compression:** NONE, RLE, ZIPS, ZIP, PIZ, PXR24, B44 and B44A.
- **Samples:** HALF, FLOAT and UINT channels, in any mix.
- **Channels:** R, G, B (and A) give `rgbF32` or `rgbaF32`; Y (and A) give `grayF32` or `grayAlphaF32`; a single channel of any name gives `grayF32`. When there are no such unlayered channels, the first layer with R, G and B (`diffuse.R`, …) is used. Other channels are skipped.
- **Output:** 32-bit floats, `ColorInfo.linearSrgb`, alpha `.premultiplied` (as EXR stores it). The image covers the data window; the display window is ignored.

**Not supported:** DWAA, DWAB, HTJ2K and ZSTD compression; deep images; luminance/chroma (RY, BY) images and other subsampled channels that would be shown; B44 with perceptually linear (pLinear) channels; reading mipmap levels other than 0.

## Encoding

Scanline images with channels A, B, G, R (or A, Y), uncompressed, RLE, ZIPS or ZIP (the default, zlib level 4), stored as FLOAT (the default, lossless) or HALF. Takes `grayF32`, `grayAlphaF32`, `rgbF32` and `rgbaF32`; straight alpha is premultiplied on the way out.

## Performance

Decoding a 2000 × 1500 RGBA half file takes about 0.29 s for PIZ, 0.31 s for ZIP, 0.23 s for B44 and 0.37 s for PXR24, whole process, built with `-O 1` (most of ZIP's time is zlib). Writing it as half-float ZIP takes about 1.5 s, nearly all in the `deflate` package's compressor.

## Tests

```sh
lang/images-exr/tests/run.sh       # needs target/release/kestrel; the Python checks need `pip install OpenEXR`
```

`make_fixtures.py` writes 42 fixtures with the OpenEXR library: every supported compression for RGBA half and RGB float, uint gray, gray+alpha, a lone depth channel, layers, half colour mixed with float and uint channels, noise over the whole half range (for PIZ's 16-bit wavelet and long Huffman codes), offset data windows, decreasing line order, tiles (with partial edge tiles), two parts, and mipmapped and ripmapped files from a writer of its own. Expected pixels are the library's own decoding. Five files must fail, including DWAA. `fixtures.ks` decodes each whole and in 7-byte pieces, then re-encodes it with every compression as float and half and checks the round trip. `check_encoded_with_python.py` checks the OpenEXR library reads every encoded file to the same pixels.
