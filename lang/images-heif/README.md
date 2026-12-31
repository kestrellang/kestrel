# images/heif

AVIF and HEIC for [`images`](../images), in pure Kestrel: what the file says about its image, without the pixels. Both are HEIF files (an ISOBMFF `meta` box listing coded items and their properties), with AV1 or HEVC inside. Decoding AV1 and HEVC pixels isn't supported yet, so `RawImage.decode` and `Image.load` fail with `.unsupported`; `ImageInfo.probe` describes the image.

```kestrel
import images.(ImageInfo, Formats)
import images.heif.(AvifFormat, HeicFormat)

var formats = Formats.standard;
formats.add(AvifFormat());
formats.add(HeicFormat());
let info = (try ImageInfo.probe(path: "IMG_0001.heic", formats: formats))(0);
print("\(info.width) x \(info.height), \(info.planes(0).layout.description)");
```

## What `probe` reports

For the primary item:

- **Size:** from `ispe`, cropped by each `clean aperture` (`clap`) in turn. For a grid or overlay, the size of the whole canvas.
- **Layout:** the layout decoding will give. It is gray for monochrome AV1 or HEVC (4:0:0) and RGB otherwise, with alpha when an auxiliary alpha item (`auxl` with an alpha `auxC`) points at the primary. Samples are 8-bit, or 16-bit past 8 bits. The bit depth comes from `pixi`, or else `av1C` or `hvcC`; a grid takes its first tile's.
- **Alpha:** straight, or premultiplied when the primary has a `prem` reference to its alpha.
- **Orientation:** `irot` and `imir`, applied in the order the item lists them, as an EXIF orientation. `imir` 0 swaps top and bottom and 1 swaps left and right, as libheif and libavif read it. EXIF orientation inside the file is ignored, as HEIF requires.
- **Colour:** `nclx` primaries and transfer as `ColorInfo` (matrix 0 and full range, since decoding gives RGB). The default is sRGB. ICC profiles (`prof`, `rICC`) go to `metadata.iccProfile`.
- **Metadata:** EXIF items (as TIFF bytes, after the item's header offset) and XMP (`mime` items of type `application/rdf+xml`) that describe the primary.

`AvifFormat` matches files with an `avif` or `avis` brand. `HeicFormat` matches files with HEVC brands, or a plain `mif1`/`msf1` file without an AVIF brand. A file with no `meta` box (a sequence with no still image) fails as unsupported.

## Tests

```sh
lang/images-heif/tests/run.sh       # needs target/release/kestrel
```

`make_fixtures.py` writes 45 fixtures. Base files come from Pillow (libavif), imagecodecs (10 and 12-bit, monochrome) and pillow-heif (libheif with x265, including 10-bit, gray and metadata). `heif_boxes.py` rewrites copies of them to add every single rotation and mirror, both orders of a rotation with a mirror, a clean aperture, nclx and ICC colour, premultiplied alpha and 2 × 1 grids. The script checks every HEIC fixture against libheif, which applies the transforms when it decodes: its size and its pixels must match the untransformed file turned by the expected orientation, and its depth, alpha and metadata must match too. Pillow's reading of AVIF orientation is checked as well. There are five corrupt files. `fixtures.ks` probes each file whole and in 7-byte pieces, checks every field and the CRCs of the ICC, EXIF and XMP, and checks that decoding pixels fails as unsupported.
