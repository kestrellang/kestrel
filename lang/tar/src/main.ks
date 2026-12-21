/// Tar archives over any stream: read and write ustar, PAX and GNU tar.
///
/// `TarReader` reads entries one at a time from any `Readable`, so a
/// compressed archive is read by stacking: a file, then a decompressor,
/// then the reader. `TarWriter` writes entries to any `Writable`. There's
/// no compression inside; use the `deflate` package (or another codec)
/// through `transformed(by:)`.
///
/// # Examples
///
/// ```
/// import tar.(TarReader, TarWriter)
/// import deflate.(GzipDecoder, GzipEncoder)
///
/// // Unpack a .tar.gz.
/// let file = try File.open("pkg.tar.gz");
/// var archive = TarReader(file.buffered().transformed(by: GzipDecoder()));
/// try archive.extractAll(to: Path("out"));
///
/// // Pack a directory into one.
/// var writer = TarWriter(TransformWriter(try File.create("pkg.tar.gz"), transform: GzipEncoder()));
/// try writer.appendTree(from: Path("src"), as: "src");
/// let gzip = try writer.finish();
/// try gzip.finish();
/// ```
module tar
