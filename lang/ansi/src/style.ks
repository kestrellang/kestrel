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
/// Styles also chain: `Style().bold.red`, `Style().foreground(.Indexed(208))`.
/// Every chain returns a new style.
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

    public var bold: Style { self.adding(.Bold) }
    public var dim: Style { self.adding(.Dim) }
    public var italic: Style { self.adding(.Italic) }
    public var underline: Style { self.adding(.Underline) }
    public var blink: Style { self.adding(.Blink) }
    public var reverse: Style { self.adding(.Reverse) }
    public var hidden: Style { self.adding(.Hidden) }
    public var strikethrough: Style { self.adding(.Strikethrough) }
    public var black: Style { self.adding(.Black) }
    public var red: Style { self.adding(.Red) }
    public var green: Style { self.adding(.Green) }
    public var yellow: Style { self.adding(.Yellow) }
    public var blue: Style { self.adding(.Blue) }
    public var magenta: Style { self.adding(.Magenta) }
    public var cyan: Style { self.adding(.Cyan) }
    public var white: Style { self.adding(.White) }
    public var gray: Style { self.adding(.Gray) }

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
