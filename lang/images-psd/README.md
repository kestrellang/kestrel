# images-psd

Photoshop PSD and PSB decoding for [`images`](../images), in pure Kestrel. It reads the merged composite that Photoshop stores after the layers, so a document opens as it last looked. Layers themselves are skipped, and PSD can't be written.

```kestrel
import images.(Image, Rgba8, Formats)
import images.psd.(PsdFormat)

var formats = Formats.standard;
formats.add(PsdFormat());
let poster = try Image[Rgba8].load(path: "poster.psd", formats: formats);
```

## Decoding

- **Files:** PSD and PSB (large documents, with 8-byte section lengths and 4-byte row counts).
- **Modes and depths:** bitmap (1-bit, a set bit is black), grayscale and duotone (shown as grayscale) at 8, 16 and 32 bits, indexed (8-bit, through the palette), RGB at 8, 16 and 32 bits, CMYK and Lab at 8 and 16 bits. Multichannel documents are refused as unsupported.
- **Compression:** raw, PackBits, ZIP, and ZIP with prediction (byte, 16-bit and 32-bit byte-plane differences).
- **Output layouts:** `gray8` for bitmap; `gray`, `grayAlpha`, `rgb` or `rgba` at 8 or 16 bits, or `F32` at 32 bits (linear, as Photoshop's 32-bit documents are); `cmyk8` or `cmyk16` with 0 as no ink (CMYK alpha is dropped, since there's no CMYK+alpha layout); Lab converted to `rgb`/`rgba` 8 or 16-bit sRGB through D50 XYZ, as psd-tools does.
- **Transparency:** the first extra channel is the composite's alpha when the layer section has a negative layer count (in the layer info or the `Lr16`/`Lr32` block) or an `Mtrn`/`Mt16`/`Mt32` block, or the extra channel whose alpha identifier (resource 1053) is 0. Photoshop stores those composites over white, which is undone for gray and RGB, as psd-tools and stb_image do. A file with no layers and one unnamed extra channel, as simple writers (psd-tools among them) make, has it as straight alpha, like Pillow reads it; Photoshop names its saved selections, which stay out. Indexed documents get alpha from the transparent index (resource 1047).
- **Metadata:** ICC profile (1039), EXIF (1058), XMP (1060) and resolution (1005, per inch or per centimetre).

Decoding starts in `finish`, since the composite is at the end of the file.

## Performance

Whole process, built with `-O 1`: a 2000 × 1500 RGBA document decodes in 0.13 s with PackBits, 0.16 s as 16-bit RGB with ZIP prediction, and 0.33 s as Lab.

## Tests

```sh
lang/images-psd/tests/run.sh       # needs target/release/kestrel
```

`make_fixtures.py` writes 67 fixtures: its own PSD writer covers every mode, depth and compression, PSB, the three transparency signals, unnamed and named extra channels, palettes with a transparent index, and the metadata resources; ImageMagick and psd-tools write more; and nine files are corrupt or unsupported. Expected pixels come from the source pixels. The script checks every composite against psd-tools and ImageMagick (or Pillow, where those read an unnamed extra channel differently) before writing `expected.ks`, and checks that Lab converts back to the sRGB it came from. `fixtures.ks` decodes each file whole and in 7-byte pieces and checks its layout, alpha mode and pixels, then the metadata.
