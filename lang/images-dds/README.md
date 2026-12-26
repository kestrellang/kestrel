# images-dds

DirectDraw Surface (DDS) texture decoding and encoding for [`images`](../images), in pure Kestrel, including every block-compressed format from BC1 to BC7.

```kestrel
import images.(Image, Rgba8, Formats, EncodeOptions)
import images.dds.(DdsFormat, DdsCompression)

var formats = Formats.standard;
formats.add(DdsFormat());
let texture = try Image[Rgba8].load(path: "rock.dds", formats: formats);
let bytes = try DdsFormat(compression: .bc3).encode(texture.toRaw(), EncodeOptions());
```

## Decoding

- **Block formats:** BC1 (DXT1, with its 1-bit alpha mode), BC2 (DXT2/3), BC3 (DXT4/5), BC4 and BC5 unsigned and signed (ATI1/ATI2, BC4U/S, BC5U/S), BC6H unsigned and signed, and BC7 in every mode. BC1 to BC5 use the same integer arithmetic as [bcdec](https://github.com/iOrange/bcdec), so the pixels match it exactly; BC6H and BC7 follow the format specification.
- **Uncompressed:** any 8, 16, 24 or 32-bit bit-mask format (BGRA, RGBA, BGRX, BGR, 565, 1555, 4444, 10:10:10:2, 16:16, luminance, luminance+alpha, alpha only), 16-bit RGBA and RG integers, and half and float formats with 1 to 4 channels, from either the legacy header (bit masks or D3DFMT numbers) or a DX10 header (DXGI formats).
- **Structure:** cube maps (all six faces, or the faces a legacy header lists), DX10 texture arrays, and volume textures. Each face, array element or volume slice is delivered as its own image at full size; mipmap levels below the first are skipped.
- **Output layouts:** BC1, BC2, BC3 and BC7 give `rgba8`; BC4 gives `gray8`, BC5 `rgb8` with blue 0; signed BC4 and BC5 give `grayF32` and `rgbF32` in -1 to 1; BC6H gives `rgbF32` in linear sRGB. Bit-mask formats give 8-bit samples, or 16-bit when a mask is wider than 8 bits, each channel scaled with rounding. Halves and floats give `F32` layouts.
- **Alpha:** straight, or premultiplied for DXT2, DXT4 and a DX10 header that says so.

Pillow writes luminance files with masks for 32-bit pixels; those are read as the usual layout.

## Encoding

`DdsFormat(compression:)` writes one surface with a legacy header, which every reader understands, and no mipmaps.

- `.none` (default): `gray8`, `grayAlpha8`, `rgb8` and `rgba8` as luminance, luminance+alpha, BGR and BGRA.
- `.bc1`: `rgb8` and `rgba8`. A block with any alpha under 128 uses BC1's three-colour mode, so those pixels become transparent black.
- `.bc3`: `rgb8` and `rgba8`, with smooth alpha.
- `.bc4`: `gray8`.
- `.bc5`: the red and green of `rgb8` or `rgba8`, as for normal maps.

Colour endpoints come from the block's principal axis, refined twice by least squares, then each pixel takes the nearest colour the decoder will produce. Pixels past the image's edge are left out of the fit. Single-channel blocks try both of the format's modes and keep the better. On the test pictures, BC1 reaches a mean squared error of 9 where ImageMagick's encoder reaches 12 and Pillow's 15.

## Performance

Whole process, built with `-O 1`: a 2048 × 2048 texture decodes in 0.11 s as BC1, 0.24 s as BC7 and 0.33 s as BC6H; a 2000 × 1500 image encodes in 0.39 s as BC1 and 0.5 s as BC3.

## Tests

```sh
lang/images-dds/tests/run.sh       # needs target/release/kestrel
```

`make_fixtures.py` writes 94 fixtures: seeded random blocks for every BC format under both header kinds (so they reach every BC6H and BC7 mode), 40 uncompressed formats, a mipmap chain, a DX10 cube map, a legacy cube map with three faces, a texture array, a volume, files from Pillow and ImageMagick, and seven corrupt files. Expected pixels for block formats come from bcdec itself, compiled by the script from the header `$BCDEC` names; the rest come from the source pixels. `fixtures.ks` decodes each file whole and in 7-byte pieces and checks every image, round-trips each uncompressed image, and checks each block encoder's error on pictures with whole, partial and sub-block sizes. `check_encoded_with_python.py` checks Pillow and ImageMagick read every encoded file to the same pixels (within 1 for block formats).
