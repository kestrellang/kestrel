// Styled values: text with a style (and optionally a link), formatted with
// its escape sequences around it, and the chaining members every
// Formattable value gets: "\(msg.red.bold)".

module ansi

/// Text with a style and an optional hyperlink.
///
/// Formatting writes the style's prefix, the text, then its suffix, so a
/// `Styled` value can go anywhere a string can, including interpolation.
/// Format specs apply to the text: `"\(name.bold:<10)"` pads to 10 columns
/// outside the escapes.
///
/// Chaining on a `Styled` value adds to its style instead of nesting
/// another one, so `msg.red.bold` writes one prefix and one suffix.
///
/// # Examples
///
/// ```
/// println("\("error".red.bold): file not found");
/// println("see \("the docs".underline.link(to: "https://kestrel-lang.com"))");
/// ```
public struct Styled: Formattable, Cloneable {
    /// The text, already formatted.
    public var text: String
    /// The style around it.
    public var style: Style
    /// An OSC 8 hyperlink target, or `null`.
    public var url: String?

    /// @name Text And Style
    public init(text text: String, style style: Style) {
        self.text = text;
        self.style = style;
        self.url = null;
    }

    /// A deep copy.
    public func clone() -> Styled {
        var s = Styled(text: self.text.clone(), style: self.style);
        if let some u = self.url { s.url = u.clone(); }
        s
    }

    /// This value with `style` merged over its own (see `Style.merged`).
    public func styled(with style: Style) -> Styled {
        var s = self.clone();
        s.style = self.style.merged(with: style);
        s
    }

    /// This value as a hyperlink to `url`. Terminals that support OSC 8
    /// make it clickable; others show just the text.
    public func link(to url: String) -> Styled {
        var s = self.clone();
        s.url = url;
        s
    }

    // The chaining members again, so they resolve here and merge into this
    // style. The `extend Formattable` versions would wrap this value in a
    // second `Styled` instead (extension methods dispatch statically).
    public var bold: Styled { self.styled(with: Style().bold) }
    public var dim: Styled { self.styled(with: Style().dim) }
    public var italic: Styled { self.styled(with: Style().italic) }
    public var underline: Styled { self.styled(with: Style().underline) }
    public var blink: Styled { self.styled(with: Style().blink) }
    public var reverse: Styled { self.styled(with: Style().reverse) }
    public var hidden: Styled { self.styled(with: Style().hidden) }
    public var strikethrough: Styled { self.styled(with: Style().strikethrough) }
    public var black: Styled { self.styled(with: Style().black) }
    public var red: Styled { self.styled(with: Style().red) }
    public var green: Styled { self.styled(with: Style().green) }
    public var yellow: Styled { self.styled(with: Style().yellow) }
    public var blue: Styled { self.styled(with: Style().blue) }
    public var magenta: Styled { self.styled(with: Style().magenta) }
    public var cyan: Styled { self.styled(with: Style().cyan) }
    public var white: Styled { self.styled(with: Style().white) }
    public var gray: Styled { self.styled(with: Style().gray) }
    public func foreground(color: Color) -> Styled { self.styled(with: Style().foreground(color)) }
    public func background(color: Color) -> Styled { self.styled(with: Style().background(color)) }

    /// Writes the link opener, style prefix, text, style suffix and link
    /// closer.
    public func format(mutating into writer: some Formatter, options: FormatOptions = FormatOptions.default()) {
        if let some u = self.url {
            writer.append("\u{1b}]8;;");
            writer.append(u);
            writer.append("\u{1b}\\");
        }
        writer.append(self.style.prefix);
        self.text.format(into: writer, options);
        writer.append(self.style.suffix);
        if let some _ = self.url {
            writer.append("\u{1b}]8;;\u{1b}\\");
        }
    }
}

/// Styling for any formattable value. Each member formats the value once
/// and returns a `Styled`; on a `Styled` value, the same members add to
/// its style instead.
extend Formattable {
    /// This value formatted, with `style`.
    public func styled(with style: Style) -> Styled {
        Styled(text: self.formatted(), style: style)
    }

    /// This value formatted, as a hyperlink to `url`.
    public func link(to url: String) -> Styled {
        self.styled(with: Style()).link(to: url)
    }

    public var bold: Styled { self.styled(with: Style().bold) }
    public var dim: Styled { self.styled(with: Style().dim) }
    public var italic: Styled { self.styled(with: Style().italic) }
    public var underline: Styled { self.styled(with: Style().underline) }
    public var blink: Styled { self.styled(with: Style().blink) }
    public var reverse: Styled { self.styled(with: Style().reverse) }
    public var hidden: Styled { self.styled(with: Style().hidden) }
    public var strikethrough: Styled { self.styled(with: Style().strikethrough) }
    public var black: Styled { self.styled(with: Style().black) }
    public var red: Styled { self.styled(with: Style().red) }
    public var green: Styled { self.styled(with: Style().green) }
    public var yellow: Styled { self.styled(with: Style().yellow) }
    public var blue: Styled { self.styled(with: Style().blue) }
    public var magenta: Styled { self.styled(with: Style().magenta) }
    public var cyan: Styled { self.styled(with: Style().cyan) }
    public var white: Styled { self.styled(with: Style().white) }
    public var gray: Styled { self.styled(with: Style().gray) }

    /// This value with text color `color`.
    public func foreground(color: Color) -> Styled { self.styled(with: Style().foreground(color)) }

    /// This value with background color `color`.
    public func background(color: Color) -> Styled { self.styled(with: Style().background(color)) }
}
