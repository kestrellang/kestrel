// Style: colors plus text attributes, built from an array literal or by
// chaining, and rendered as the SGR sequences that turn it on and off.

module ansi

/// One element of a `Style` array literal.
///
/// The named colors set the foreground; `Fg` and `Bg` take any `Color`.
///
/// # Examples
///
/// ```
/// let warning: Style = [.Yellow, .Bold];
/// let badge: Style = [.Fg(.Black), .Bg(.Rgb(r: 255, g: 200, b: 0))];
/// ```
public enum StyleOption {
    case Bold
    case Dim
    case Italic
    case Underline
    case Blink
    case Reverse
    case Hidden
    case Strikethrough
    case Black
    case Red
    case Green
    case Yellow
    case Blue
    case Magenta
    case Cyan
    case White
    case Gray
    case Fg(Color)
    case Bg(Color)
}

/// A foreground and background color plus text attributes.
///
/// Copyable and cheap, so define styles once and reuse them. Calling a
/// style on a value styles it:
///
/// ```
/// let info: Style = [.White, .Bold];
/// println(info("hello, world"));
/// ```
///
/// Presets cover single attributes and colors: `Style.red("text")`,
/// `Style.bold(count)`. `adding`, `foreground`, `background` and `merged`
/// return a new style with more set.
@derive(Equatable)
public struct Style: ExpressibleByArrayLiteral {
    type Element = StyleOption

    /// The text color, or `null` for the terminal's default.
    public var foregroundColor: Color?
    /// The background color, or `null` for the terminal's default.
    public var backgroundColor: Color?
    public var isBold: Bool
    public var isDim: Bool
    public var isItalic: Bool
    public var isUnderlined: Bool
    public var isBlinking: Bool
    public var isReversed: Bool
    public var isHidden: Bool
    public var isStruckThrough: Bool

    /// @name Plain
    /// No colors and no attributes.
    public init() {
        self.foregroundColor = null;
        self.backgroundColor = null;
        self.isBold = false;
        self.isDim = false;
        self.isItalic = false;
        self.isUnderlined = false;
        self.isBlinking = false;
        self.isReversed = false;
        self.isHidden = false;
        self.isStruckThrough = false;
    }

    /// @name Array Literal
    /// Applies each option in order; a later color replaces an earlier one.
    public init(arrayLiteral elements: LiteralSlice[StyleOption]) {
        self.init();
        for option in elements {
            self = self.adding(option);
        }
    }

    // ========================================================================
    // CHAINING
    // ========================================================================

    /// This style with `option` applied.
    public func adding(option: StyleOption) -> Style {
        var s = self;
        match option {
            .Bold => s.isBold = true,
            .Dim => s.isDim = true,
            .Italic => s.isItalic = true,
            .Underline => s.isUnderlined = true,
            .Blink => s.isBlinking = true,
            .Reverse => s.isReversed = true,
            .Hidden => s.isHidden = true,
            .Strikethrough => s.isStruckThrough = true,
            .Black => s.foregroundColor = Color.Black,
            .Red => s.foregroundColor = Color.Red,
            .Green => s.foregroundColor = Color.Green,
            .Yellow => s.foregroundColor = Color.Yellow,
            .Blue => s.foregroundColor = Color.Blue,
            .Magenta => s.foregroundColor = Color.Magenta,
            .Cyan => s.foregroundColor = Color.Cyan,
            .White => s.foregroundColor = Color.White,
            .Gray => s.foregroundColor = Color.BrightBlack,
            .Fg(c) => s.foregroundColor = c,
            .Bg(c) => s.backgroundColor = c
        };
        s
    }

    // Presets: `Style.red("text")`. Combine several with an array literal
    // (`[.Red, .Bold]`) or `merged(with:)`.
    public static var plain: Style { Style() }
    public static var bold: Style { Style().adding(.Bold) }
    public static var dim: Style { Style().adding(.Dim) }
    public static var italic: Style { Style().adding(.Italic) }
    public static var underline: Style { Style().adding(.Underline) }
    public static var blink: Style { Style().adding(.Blink) }
    public static var reverse: Style { Style().adding(.Reverse) }
    public static var hidden: Style { Style().adding(.Hidden) }
    public static var strikethrough: Style { Style().adding(.Strikethrough) }
    public static var black: Style { Style().adding(.Black) }
    public static var red: Style { Style().adding(.Red) }
    public static var green: Style { Style().adding(.Green) }
    public static var yellow: Style { Style().adding(.Yellow) }
    public static var blue: Style { Style().adding(.Blue) }
    public static var magenta: Style { Style().adding(.Magenta) }
    public static var cyan: Style { Style().adding(.Cyan) }
    public static var white: Style { Style().adding(.White) }
    public static var gray: Style { Style().adding(.Gray) }

    /// This style with text color `color`.
    public func foreground(color: Color) -> Style { self.adding(.Fg(color)) }

    /// This style with background color `color`.
    public func background(color: Color) -> Style { self.adding(.Bg(color)) }

    /// This style with `other` laid over it: `other`'s colors replace
    /// these where it sets them, and attributes from both are kept.
    public func merged(with other: Style) -> Style {
        var s = self;
        if let some c = other.foregroundColor { s.foregroundColor = c; }
        if let some c = other.backgroundColor { s.backgroundColor = c; }
        s.isBold = s.isBold or other.isBold;
        s.isDim = s.isDim or other.isDim;
        s.isItalic = s.isItalic or other.isItalic;
        s.isUnderlined = s.isUnderlined or other.isUnderlined;
        s.isBlinking = s.isBlinking or other.isBlinking;
        s.isReversed = s.isReversed or other.isReversed;
        s.isHidden = s.isHidden or other.isHidden;
        s.isStruckThrough = s.isStruckThrough or other.isStruckThrough;
        s
    }

    /// This style after a terminal applies the SGR parameters `params`
    /// (the `1;31` in `ESC [ 1;31 m`). An empty list resets.
    public func applying(params: &Array[String]) -> Style {
        if params.isEmpty { return Style() }
        var s = self;
        var i: Int64 = 0;
        while i < params.count {
            let code = Int64(parsing: params(i)) ?? -1;
            i = i + 1;
            match code {
                0 => s = Style(),
                1 => s.isBold = true,
                2 => s.isDim = true,
                3 => s.isItalic = true,
                4 => s.isUnderlined = true,
                5 => s.isBlinking = true,
                7 => s.isReversed = true,
                8 => s.isHidden = true,
                9 => s.isStruckThrough = true,
                22 => { s.isBold = false; s.isDim = false; },
                23 => s.isItalic = false,
                24 => s.isUnderlined = false,
                25 => s.isBlinking = false,
                27 => s.isReversed = false,
                28 => s.isHidden = false,
                29 => s.isStruckThrough = false,
                39 => s.foregroundColor = null,
                49 => s.backgroundColor = null,
                38 => {
                    let (color, used) = extendedColor(params, i);
                    i = i + used;
                    if let some c = color { s.foregroundColor = c; }
                },
                48 => {
                    let (color, used) = extendedColor(params, i);
                    i = i + used;
                    if let some c = color { s.backgroundColor = c; }
                },
                58 => {
                    let (_, used) = extendedColor(params, i);
                    i = i + used;
                },
                _ => {
                    if code >= 30 and code <= 37 { s.foregroundColor = namedColor(code - 30); }
                    if code >= 90 and code <= 97 { s.foregroundColor = namedColor(code - 82); }
                    if code >= 40 and code <= 47 { s.backgroundColor = namedColor(code - 40); }
                    if code >= 100 and code <= 107 { s.backgroundColor = namedColor(code - 92); }
                }
            };
        }
        s
    }

    // ========================================================================
    // APPLYING
    // ========================================================================

    /// Styles `value`: `info("hello")`.
    public subscript[T](value: T) -> Styled where T: Formattable {
        get { Styled(text: value.formatted(), style: self) }
    }

    /// True when the style sets nothing.
    public var isPlain: Bool { self == Style() }

    /// The SGR sequence that turns this style on, such as `"\u{1b}[1;31m"`.
    /// Empty for a plain style.
    public var prefix: String {
        var codes = Array[String]();
        if self.isBold { codes.append("1"); }
        if self.isDim { codes.append("2"); }
        if self.isItalic { codes.append("3"); }
        if self.isUnderlined { codes.append("4"); }
        if self.isBlinking { codes.append("5"); }
        if self.isReversed { codes.append("7"); }
        if self.isHidden { codes.append("8"); }
        if self.isStruckThrough { codes.append("9"); }
        if let some c = self.foregroundColor { codes.append(c.sgr(background: false)); }
        if let some c = self.backgroundColor { codes.append(c.sgr(background: true)); }
        sgrSequence(codes)
    }

    /// The SGR sequence that turns this style back off.
    ///
    /// It resets only what the style set (`22` for bold, `39` for the text
    /// color, …) rather than everything (`0`), so a styled value inside
    /// another one doesn't end the outer style. Empty for a plain style.
    public var suffix: String {
        var codes = Array[String]();
        if self.isBold or self.isDim { codes.append("22"); }
        if self.isItalic { codes.append("23"); }
        if self.isUnderlined { codes.append("24"); }
        if self.isBlinking { codes.append("25"); }
        if self.isReversed { codes.append("27"); }
        if self.isHidden { codes.append("28"); }
        if self.isStruckThrough { codes.append("29"); }
        if let some _ = self.foregroundColor { codes.append("39"); }
        if let some _ = self.backgroundColor { codes.append("49"); }
        sgrSequence(codes)
    }
}

/// `ESC [ codes m`, or empty when there are no codes.
func sgrSequence(codes: &Array[String]) -> String {
    if codes.isEmpty { return "" }
    var s = "\u{1b}[";
    for i in 0..<codes.count {
        if i > 0 { s.append(";"); }
        s.append(codes(i));
    }
    s.append("m");
    s
}
