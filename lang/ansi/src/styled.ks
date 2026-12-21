// Styled values: text with a style (and optionally a link), formatted with
// its escape sequences around it. Calling a Style makes one.

module ansi

/// Text with a style and an optional hyperlink.
///
/// Formatting writes the style's prefix, the text, then its suffix, so a
/// `Styled` value can go anywhere a string can, including interpolation.
/// Format specs apply to the text: `"\(Style.bold(name):<10)"` pads to 10 columns
/// outside the escapes.
///
/// Make one by calling a style: `Style.red("error")`.
///
/// # Examples
///
/// ```
/// let error: Style = [.Red, .Bold];
/// println("\(error("error")): file not found");
/// println("see \(Style.underline("the docs").link(to: "https://kestrel-lang.com"))");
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
