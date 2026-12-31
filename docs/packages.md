# Packages

Every package in [`lang/`](../lang/), by area. Each links to its README.

## Web and networking

| Package | Description |
| --- | --- |
| [perch](../lang/perch) | Web framework — typed extractors, typed middleware context, throwing handlers, response compression |
| [swoop](../lang/swoop) | HTTP/HTTPS client |
| [http](../lang/http) | Shared HTTP types and content encodings |
| [html-builder](../lang/html-builder) | Type-safe HTML DSL |
| [plume](../lang/plume) | String templates |

## Serialization

| Package | Description |
| --- | --- |
| [quill](../lang/quill) | Format-agnostic serialization (`Serialize` / `Deserialize`) |
| [quill/json](../lang/quill-json) | JSON, JSON5/JSONC and JSON Lines |
| [quill/toml](../lang/quill-toml) | TOML 1.0 |
| [quill/yaml](../lang/quill-yaml) | YAML 1.2 |
| [quill/csv](../lang/quill-csv) | CSV and TSV |
| [quill/msgpack](../lang/quill-msgpack) | MessagePack |
| [quill/cbor](../lang/quill-cbor) | CBOR |
| [quill/form](../lang/quill-form) | `application/x-www-form-urlencoded` |
| [quill/env](../lang/quill-env) | `.env` files |

## Compression and archives

| Package | Description |
| --- | --- |
| [deflate](../lang/deflate) | DEFLATE, zlib and gzip |
| [brotli](../lang/brotli) | Brotli decompression |
| [zstd](../lang/zstd) | Zstandard, over the system libzstd |
| [tar](../lang/tar) | tar archives (ustar, PAX, GNU) |

## Text, data and math

| Package | Description |
| --- | --- |
| [regex](../lang/regex) | Regular expressions, matched in linear time |
| [encoding](../lang/encoding) | Base64, hex, percent-encoding and charset decoding |
| [bignum](../lang/bignum) | `BigInt` and `Decimal` |
| [containers](../lang/containers) | SlotMap, LRU cache, BitSet, Multiset, MultiMap, BiMap, Trie, Rope, IntervalMap, … |
| [datetime](../lang/datetime) | Dates, times and time zones |
| [semver](../lang/semver) | Semantic versions and version requirements |
| [uuid](../lang/uuid) | UUID generation and parsing |
| [vecmath](../lang/vecmath) | Float32 vectors and matrices for graphics |

## Images

| Package | Description |
| --- | --- |
| [images](../lang/images) | Image decoding, encoding and processing; PNG, QOI, BMP and ICO built in |
| [images/jpeg](../lang/images-jpeg) | JPEG |
| [images/webp](../lang/images-webp) | WebP |
| [images/gif](../lang/images-gif) | GIF, still and animated |
| [images/tiff](../lang/images-tiff) | TIFF |
| [images/exr](../lang/images-exr) | OpenEXR |
| [images/hdr](../lang/images-hdr) | Radiance HDR |
| [images/dds](../lang/images-dds) | DDS (BC1–BC7) |
| [images/tga](../lang/images-tga) | TGA |
| [images/pnm](../lang/images-pnm) | Netpbm and PFM |
| [images/psd](../lang/images-psd) | Photoshop PSD/PSB |
| [images/heif](../lang/images-heif) | AVIF and HEIC headers and metadata |
| [images/jxl](../lang/images-jxl) | JPEG XL headers and metadata |

## Terminal and CLI

| Package | Description |
| --- | --- |
| [clutch](../lang/clutch) | CLI argument parser with help and shell completions |
| [ansi](../lang/ansi) | ANSI styling and color detection |
| [tui](../lang/tui) | Terminal UIs: widgets, layout, input, inline and fullscreen |
| [ignore](../lang/ignore) | gitignore-style rules and a filtered file finder |

## Graphics and native libraries

| Package | Description |
| --- | --- |
| [sdl](../lang/sdl) | SDL2 bindings |
| [wgpu](../lang/wgpu) | WebGPU bindings over wgpu-native |
| [talon-sqlite](../lang/talon-sqlite) | SQLite |

## Security

| Package | Description |
| --- | --- |
| [crypto](../lang/crypto) | Hashes, HMAC, KDFs, password hashing and AEAD |
| [jwt](../lang/jwt) | Signed JSON Web Tokens and JWK sets |
| [jwks](../lang/jwks) | Checks JWTs against the keys an identity provider publishes |
| [x509](../lang/x509) | Reads X.509 certificates and checks who issued them, for whom and for what |
| [otp](../lang/otp) | One-time passwords for two-factor login: TOTP and HOTP |
