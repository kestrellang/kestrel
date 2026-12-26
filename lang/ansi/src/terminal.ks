// Terminal: a writer that rewrites escape sequences to fit a ColorProfile,
// so styling code can always write full color.

module ansi

/// Wraps a writer and rewrites what passes through to fit `profile`.
///
/// - `TrueColor`: everything passes through unchanged.
/// - `Extended` and `Basic`: 24-bit and 256 colors in SGR sequences become
///   the nearest color the profile has.
/// - `NoColor`: colors are removed from SGR sequences; attributes and all
///   other sequences stay.
/// - `Plain`: every escape sequence is removed.
///
/// A sequence split across two writes is still recognized.
///
/// # Examples
///
/// ```
/// var out = standardOutput();          // profile detected for stdout
/// try out.write(line: "\(Style.green("ok")) \(Style.yellow("3 warnings"))");
/// ```
public struct Terminal[W]: Writable, not Copyable where W: Writable, W: not Copyable, W: not Static {
    var inner: W
    /// What the output can show.
    public var profile: ColorProfile
    var scanner: EscapeScanner

    /// @name Wrapping
    public init(consuming wrapping inner: W, profile profile: ColorProfile) {
        self.inner = inner;
        self.profile = profile;
        self.scanner = EscapeScanner();
    }

    /// Rewrites `buf` for the profile and writes it to the inner writer.
    /// Reports all of `buf` as written.
    public mutating func write(from buf: Slice[UInt8]) -> Result[Int64, IoError] {
        if self.profile == .TrueColor and not self.scanner.isInside {
            try self.inner.writeAll(from: buf);
            return .Ok(buf.count)
        }
        var out = Array[UInt8](capacity: buf.count);
        for i in 0..<buf.count {
            let b = buf(i);
            match self.scanner.feed(b) {
                .Text => out.append(b),
                .Partial => {},
                .Complete => {
                    let sequence = self.scanner.take();
                    out.append(contentsOf: rewrite(sequence, self.profile).asSlice());
                }
            };
        }
        try self.inner.writeAll(from: out.asSlice());
        .Ok(buf.count)
    }

    /// Flushes the inner writer. An unfinished escape sequence stays held
    /// until the rest of it arrives.
    public mutating func flush() -> Result[(), IoError] {
        self.inner.flush()
    }

    /// Returns the inner writer.
    public consuming func intoInner() -> W {
        self.inner
    }
}

/// Standard output, rewritten for its detected profile.
public func standardOutput() -> Terminal[StandardOutput] {
    Terminal(wrapping: StandardOutput(), profile: ColorProfile.forStandardOutput())
}

/// Standard error, rewritten for its detected profile.
public func standardError() -> Terminal[StandardError] {
    Terminal(wrapping: StandardError(), profile: ColorProfile.forStandardError())
}

// ============================================================================
// REWRITING
// ============================================================================

/// One complete escape sequence, rewritten for `profile`. Empty to drop it.
func rewrite(sequence: Array[UInt8], profile: ColorProfile) -> Array[UInt8] {
    if not profile.allowsEscapes { return Array[UInt8]() }
    if profile == .TrueColor or not isSgr(sequence) { return sequence }
    rewriteSgr(sequence, profile)
}

/// `ESC [ params m` with no private-mode marker.
func isSgr(sequence: &Array[UInt8]) -> Bool {
    let n = sequence.count;
    if n < 3 or sequence(1) != 0x5B or sequence(n - 1) != 0x6D { return false }
    for i in 2..<(n - 1) {
        let b = sequence(i);
        if not ((b >= 0x30 and b <= 0x39) or b == 0x3B or b == 0x3A) { return false }
    }
    true
}

/// Rewrites the color parameters of an SGR sequence for `profile`.
func rewriteSgr(sequence: Array[UInt8], profile: ColorProfile) -> Array[UInt8] {
    let params = sgrParams(sequence);
    // `ESC [ m` is a full reset: keep it.
    if params.isEmpty { return sequence }

    var kept = Array[String]();
    var i: Int64 = 0;
    while i < params.count {
        let p = params(i);
        let code = Int64(parsing: p) ?? -1;
        if code == 38 or code == 48 or code == 58 {
            let (color, used) = extendedColor(params, i + 1);
            i = i + 1 + used;
            guard let some c = color else { continue; }
            guard let some fitted = c.downsampled(to: profile) else { continue; }
            if code == 58 {
                // Underline color has no 16-color form.
                if profile == .Basic { continue; }
                kept.append(underlineSgr(fitted));
            } else {
                kept.append(fitted.sgr(background: code == 48));
            }
            continue;
        }
        let isColor = (code >= 30 and code <= 39) or (code >= 40 and code <= 49)
            or (code >= 90 and code <= 97) or (code >= 100 and code <= 107) or code == 59;
        if not isColor or profile.allowsColor {
            kept.append(p.clone());
        }
        i = i + 1;
    }
    if kept.isEmpty { return Array[UInt8]() }
    var out = Array[UInt8]();
    out.append(contentsOf: sgrSequence(kept).bytes);
    out
}

/// The `;`-separated parameters between `ESC [` and `m`.
func sgrParams(sequence: &Array[UInt8]) -> Array[String] {
    var params = Array[String]();
    var current = Array[UInt8]();
    for i in 2..<(sequence.count - 1) {
        let b = sequence(i);
        if b == 0x3B {
            params.append(utf8(current));
            current.clear();
        } else {
            current.append(b);
        }
    }
    if not params.isEmpty or not current.isEmpty { params.append(utf8(current)); }
    params
}

/// Reads `5;n` or `2;r;g;b` starting at `params(start)`. Returns the
/// color (or `null` if malformed) and how many parameters it used.
func extendedColor(params: &Array[String], start: Int64) -> (Color?, Int64) {
    if start >= params.count { return (null, 0) }
    let kind = Int64(parsing: params(start)) ?? -1;
    if kind == 5 and start + 1 < params.count {
        let n = Int64(parsing: params(start + 1)) ?? -1;
        if n < 0 or n > 255 { return (null, 2) }
        return (.Some(Color.Indexed(UInt8(truncating: n))), 2)
    }
    if kind == 2 and start + 3 < params.count {
        let r = Int64(parsing: params(start + 1)) ?? 0;
        let g = Int64(parsing: params(start + 2)) ?? 0;
        let b = Int64(parsing: params(start + 3)) ?? 0;
        return (.Some(Color.Rgb(r: channel(r), g: channel(g), b: channel(b))), 4)
    }
    (null, 1)
}

/// The SGR parameters for an underline color.
func underlineSgr(color: Color) -> String {
    match color {
        .Rgb(r: r, g: g, b: b) => "58;2;\(r);\(g);\(b)",
        .Indexed(n) => "58;5;\(n)",
        _ => "58;5;\(color.namedIndex ?? 0)"
    }
}
