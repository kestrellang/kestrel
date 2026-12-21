/// Status output for command-line tools, in the style Cargo made familiar:
/// a bold verb right-aligned in a 12-column gutter, then the message.
///
/// ```text
///    Resolving 7 dependencies
///  Downloading kestrel/swoop 1.2.0
///     Finished my-tool in 4.2s
/// error: no version of kestrel/swoop matches ^2.0
/// ```
///
/// Everything goes to standard error, so standard output stays clean for a
/// program's real output (`flock run`, `jessup show`). Colors follow what
/// standard error supports: a pipe or file gets plain text, and `NO_COLOR`
/// drops the colors but keeps bold.

module clutch.output

import ansi.(Style, StyleOption, standardError)

/// The width of the verb gutter. Verbs longer than this push the message
/// right rather than being cut.
let gutterWidth: Int64 = 12

/// Writes one line to standard error through ansi, so its escapes fit the
/// destination. A failed write is dropped: there is nowhere left to report it.
func emit(line: String) {
    var err = standardError();
    let _ = err.write(line: line);
}

/// `verb` right-aligned in the gutter, styled with `style`.
func gutter(verb: String, style: Style) -> String {
    var padded = String();
    var pad = gutterWidth - verb.bytes.count;
    while pad > 0 {
        padded.append(" ");
        pad = pad - 1
    }
    "\(padded)\(style(verb))"
}

/// Prints a progress step: `   Compiling my-tool (release)`.
///
/// # Examples
///
/// ```
/// status("Compiling", "my-tool (release)");
/// ```
public func status(verb: String, message: String) {
    emit("\(gutter(verb, [.Green, .Bold])) \(message)")
}

/// Prints a step that was skipped or needed nothing, in cyan:
/// `       Fresh kestrel/swoop 1.2.0`.
public func statusQuiet(verb: String, message: String) {
    emit("\(gutter(verb, [.Cyan, .Bold])) \(message)")
}

/// Prints a continuation line under the previous status, aligned with its
/// message: `             14 files, 38 KB`.
public func detail(message: String) {
    var padded = String();
    for _ in 0..<(gutterWidth + 1) { padded.append(" "); }
    emit("\(padded)\(message)")
}

/// Prints `error: <message>` in bold red.
public func error(message: String) {
    let style: Style = [.Red, .Bold];
    emit("\(style("error")): \(message)")
}

/// Prints `warning: <message>` in bold yellow.
public func warning(message: String) {
    let style: Style = [.Yellow, .Bold];
    emit("\(style("warning")): \(message)")
}

/// Prints an indented `  note: <message>` under an error or warning.
public func note(message: String) {
    let style: Style = [.Cyan, .Bold];
    emit("  \(style("note")): \(message)")
}

/// Prints an indented `  help: <message>` with a suggested fix.
public func help(message: String) {
    let style: Style = [.Cyan, .Bold];
    emit("  \(style("help")): \(message)")
}

/// Formats a byte count for people: `812 B`, `38 KB`, `12.4 MB`.
///
/// # Examples
///
/// ```
/// formatBytes(38912);     // "38 KB"
/// formatBytes(13002342);  // "12.4 MB"
/// ```
public func formatBytes(bytes: Int64) -> String {
    if bytes < 1024 { return "\(bytes) B" }
    if bytes < 1024 * 1024 { return "\(bytes / 1024) KB" }
    // One decimal place for megabytes and up, computed in integers.
    let tenths = bytes * 10 / (1024 * 1024);
    if tenths < 10240 { return "\(tenths / 10).\(tenths % 10) MB" }
    let gbTenths = tenths / 1024;
    "\(gbTenths / 10).\(gbTenths % 10) GB"
}

/// Formats an elapsed duration for a `Finished` line: `0.84s`, `4.2s`, `1m 12s`.
public func formatElapsed(duration: Duration) -> String {
    let ms = duration.totalMilliseconds;
    if ms < 10000 {
        let hundredths = ms / 10;
        let frac = hundredths % 100;
        let pad = if frac < 10 { "0" } else { "" };
        return "\(hundredths / 100).\(pad)\(frac)s"
    }
    let secs = ms / 1000;
    if secs < 60 { return "\(secs)s" }
    "\(secs / 60)m \(secs % 60)s"
}

/// Prints `rows` to standard output as left-aligned columns two spaces
/// apart, the first row usually being the headings. Widths count
/// characters, so non-ASCII cells line up.
public func printTable(rows: Array[Array[String]]) {
    var widths = Array[Int64]();
    for row in rows {
        for (i, cell) in row.iter().enumerate() {
            let w = cell.chars.count;
            if i >= widths.count { widths.append(w); } else if w > widths(i) { widths(i) = w; }
        }
    }
    for row in rows {
        var line = String();
        for (i, cell) in row.iter().enumerate() {
            line.append(cell);
            if i + 1 < row.count {
                var pad = widths(i) - cell.chars.count + 2;
                while pad > 0 { line.append(" "); pad = pad - 1; }
            }
        }
        println(line.trimmedEnd().toOwned());
    }
}

/// True when both standard input and standard output are terminals, so a
/// prompt can be asked and answered.
public func isInteractive() -> Bool {
    StandardInput().isTerminal and StandardOutput().isTerminal
}
