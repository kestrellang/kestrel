// Cursor and erase sequences as values you print.

module ansi

/// A cursor movement or visibility change. Print it, or interpolate it
/// into a string: `print("\(Cursor.Up(2))\(Erase.Line)")`.
///
/// Rows and columns in `MoveTo` and `Column` count from 0.
public enum Cursor: Formattable {
    case MoveTo(row: Int64, column: Int64)
    case Up(Int64)
    case Down(Int64)
    case Forward(Int64)
    case Back(Int64)
    case Column(Int64)
    case NextLine(Int64)
    case PreviousLine(Int64)
    case Hide
    case Show
    case Save
    case Restore

    /// Writes the escape sequence.
    public func format(mutating into writer: some Formatter, options: FormatOptions = FormatOptions.default()) {
        let sequence = match self {
            .MoveTo(row: r, column: c) => "\u{1b}[\(r + 1);\(c + 1)H",
            .Up(n) => "\u{1b}[\(n)A",
            .Down(n) => "\u{1b}[\(n)B",
            .Forward(n) => "\u{1b}[\(n)C",
            .Back(n) => "\u{1b}[\(n)D",
            .NextLine(n) => "\u{1b}[\(n)E",
            .PreviousLine(n) => "\u{1b}[\(n)F",
            .Column(c) => "\u{1b}[\(c + 1)G",
            .Hide => "\u{1b}[?25l",
            .Show => "\u{1b}[?25h",
            .Save => "\u{1b}7",
            .Restore => "\u{1b}8"
        };
        writer.append(sequence);
    }
}

/// Clears part of the line or screen. The cursor doesn't move.
public enum Erase: Formattable {
    /// The whole line.
    case Line
    /// From the cursor to the end of the line.
    case ToLineEnd
    /// From the start of the line to the cursor.
    case ToLineStart
    /// The whole screen.
    case Screen
    /// From the cursor to the end of the screen.
    case ToScreenEnd
    /// From the start of the screen to the cursor.
    case ToScreenStart

    /// Writes the escape sequence.
    public func format(mutating into writer: some Formatter, options: FormatOptions = FormatOptions.default()) {
        let sequence = match self {
            .Line => "\u{1b}[2K",
            .ToLineEnd => "\u{1b}[0K",
            .ToLineStart => "\u{1b}[1K",
            .Screen => "\u{1b}[2J",
            .ToScreenEnd => "\u{1b}[0J",
            .ToScreenStart => "\u{1b}[1J"
        };
        writer.append(sequence);
    }
}
