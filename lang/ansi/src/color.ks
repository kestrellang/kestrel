// Colors: the 16 named terminal colors, the 256-color palette and 24-bit
// RGB, plus their SGR codes and conversion down to what a terminal supports.

module ansi

/// A terminal color.
///
/// The 16 named colors are the ones every color terminal has, though each
/// terminal theme picks its own shades. `Indexed` is the xterm 256-color
/// palette (0–15 are the named colors, 16–231 a 6×6×6 RGB cube, 232–255 a
/// gray ramp). `Rgb` is 24-bit color. A `Terminal` writer converts colors
/// the terminal can't show to the nearest one it can.
///
/// # Examples
///
/// ```
/// let accent = Color.Rgb(r: 255, g: 136, b: 0);
/// let same = Color.hex("#ff8800");   // some(Color.Rgb(r: 255, g: 136, b: 0))
/// let gray = Color.Indexed(244);
/// ```
@derive(Equatable)
public enum Color {
    case Black
    case Red
    case Green
    case Yellow
    case Blue
    case Magenta
    case Cyan
    case White
    case BrightBlack
    case BrightRed
    case BrightGreen
    case BrightYellow
    case BrightBlue
    case BrightMagenta
    case BrightCyan
    case BrightWhite
    case Indexed(UInt8)
    case Rgb(r: UInt8, g: UInt8, b: UInt8)

    /// Parses `#rrggbb`, `rrggbb`, `#rgb` or `rgb` (case-insensitive) as an
    /// RGB color. `null` for anything else.
    public static func hex(text: &StringSlice) -> Color? {
        var digits = Array[Int64]();
        for c in text.chars {
            if c == '#' and digits.isEmpty { continue }
            guard let some d = hexDigit(c) else { return null; }
            digits.append(d);
        }
        if digits.count == 3 {
            return .Rgb(r: channel(digits(0) * 17), g: channel(digits(1) * 17), b: channel(digits(2) * 17))
        }
        if digits.count == 6 {
            return .Rgb(
                r: channel(digits(0) * 16 + digits(1)),
                g: channel(digits(2) * 16 + digits(3)),
                b: channel(digits(4) * 16 + digits(5))
            )
        }
        null
    }

    /// The palette index of a named color: 0–7 normal, 8–15 bright.
    /// `null` for `Indexed` and `Rgb`.
    internal var namedIndex: Int64? {
        match self {
            .Black => 0, .Red => 1, .Green => 2, .Yellow => 3,
            .Blue => 4, .Magenta => 5, .Cyan => 6, .White => 7,
            .BrightBlack => 8, .BrightRed => 9, .BrightGreen => 10, .BrightYellow => 11,
            .BrightBlue => 12, .BrightMagenta => 13, .BrightCyan => 14, .BrightWhite => 15,
            _ => null
        }
    }

    /// The SGR parameters that select this color: `31`, `38;5;208`,
    /// `48;2;255;136;0` and so on. `background` picks the 4x/10x/48 forms.
    internal func sgr(background background: Bool) -> String {
        if let some i = self.namedIndex {
            let base = if i < 8 { if background { 40 } else { 30 } } else { if background { 92 } else { 82 } };
            return "\(base + i)"
        }
        let lead = if background { 48 } else { 38 };
        match self {
            .Indexed(n) => "\(lead);5;\(n)",
            .Rgb(r: r, g: g, b: b) => "\(lead);2;\(r);\(g);\(b)",
            _ => ""
        }
    }

    /// The nearest color `profile` can show, or `null` if it shows none.
    internal func downsampled(to profile: ColorProfile) -> Color? {
        match profile {
            .Plain => null,
            .NoColor => null,
            .TrueColor => self,
            .Extended => match self {
                .Rgb(r: r, g: g, b: b) => .Indexed(nearestIndexed(Int64(from: r), Int64(from: g), Int64(from: b))),
                _ => self
            },
            .Basic => {
                if let some _ = self.namedIndex { return self }
                let (r, g, b) = self.rgb();
                namedColor(nearestNamed(r, g, b))
            }
        }
    }

    /// The color as RGB, using xterm's default palette for named and
    /// indexed colors.
    internal func rgb() -> (Int64, Int64, Int64) {
        if let some i = self.namedIndex {
            return paletteRgb(i)
        }
        match self {
            .Indexed(n) => paletteRgb(Int64(from: n)),
            .Rgb(r: r, g: g, b: b) => (Int64(from: r), Int64(from: g), Int64(from: b)),
            _ => (0, 0, 0)
        }
    }
}

// ============================================================================
// PALETTE MATH
// ============================================================================

/// The six channel levels of the 256-color cube.
func cubeLevel(i: Int64) -> Int64 {
    if i == 0 { 0 } else { 55 + i * 40 }
}

/// xterm's default RGB for palette entry `i` (0–255).
func paletteRgb(i: Int64) -> (Int64, Int64, Int64) {
    if i < 16 {
        return match i {
            0 => (0, 0, 0), 1 => (205, 0, 0), 2 => (0, 205, 0), 3 => (205, 205, 0),
            4 => (0, 0, 238), 5 => (205, 0, 205), 6 => (0, 205, 205), 7 => (229, 229, 229),
            8 => (127, 127, 127), 9 => (255, 0, 0), 10 => (0, 255, 0), 11 => (255, 255, 0),
            12 => (92, 92, 255), 13 => (255, 0, 255), 14 => (0, 255, 255), _ => (255, 255, 255)
        }
    }
    if i < 232 {
        let c = i - 16;
        return (cubeLevel(c / 36), cubeLevel(c / 6 % 6), cubeLevel(c % 6))
    }
    let v = 8 + (i - 232) * 10;
    (v, v, v)
}

func distance(a: (Int64, Int64, Int64), b: (Int64, Int64, Int64)) -> Int64 {
    let dr = a.0 - b.0;
    let dg = a.1 - b.1;
    let db = a.2 - b.2;
    dr * dr + dg * dg + db * db
}

/// The cube level index (0–5) nearest to channel value `v`.
func nearestLevel(v: Int64) -> Int64 {
    if v < 48 { return 0 }
    if v < 115 { return 1 }
    (v - 35) / 40
}

/// The 256-color index nearest to an RGB color: the closer of the best
/// cube entry and the best gray-ramp entry.
func nearestIndexed(r: Int64, g: Int64, b: Int64) -> UInt8 {
    let cube = 16 + 36 * nearestLevel(r) + 6 * nearestLevel(g) + nearestLevel(b);
    let average = (r + g + b) / 3;
    let grayStep = if average < 8 { 0 } else if average > 238 { 23 } else { (average - 3) / 10 };
    let gray = 232 + grayStep;
    let target = (r, g, b);
    let best = if distance(paletteRgb(gray), target) < distance(paletteRgb(cube), target) { gray } else { cube };
    UInt8(truncating: best)
}

/// The named-color index (0–15) nearest to an RGB color.
func nearestNamed(r: Int64, g: Int64, b: Int64) -> Int64 {
    var best: Int64 = 0;
    var bestDistance = distance(paletteRgb(0), (r, g, b));
    for i in 1..<16 {
        let d = distance(paletteRgb(i), (r, g, b));
        if d < bestDistance {
            best = i;
            bestDistance = d;
        }
    }
    best
}

/// The named color for palette index 0–15.
func namedColor(i: Int64) -> Color {
    match i {
        0 => .Black, 1 => .Red, 2 => .Green, 3 => .Yellow,
        4 => .Blue, 5 => .Magenta, 6 => .Cyan, 7 => .White,
        8 => .BrightBlack, 9 => .BrightRed, 10 => .BrightGreen, 11 => .BrightYellow,
        12 => .BrightBlue, 13 => .BrightMagenta, 14 => .BrightCyan, _ => .BrightWhite
    }
}

func hexDigit(c: Char) -> Int64? {
    if c >= '0' and c <= '9' { return Int64(from: c.value() - '0'.value()) }
    if c >= 'a' and c <= 'f' { return Int64(from: c.value() - 'a'.value()) + 10 }
    if c >= 'A' and c <= 'F' { return Int64(from: c.value() - 'A'.value()) + 10 }
    null
}

func channel(v: Int64) -> UInt8 {
    UInt8(truncating: v)
}
