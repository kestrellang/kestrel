// Styled text for widgets: spans, lines and multi-line text. Built from
// string interpolation, where styled holes ("\(Style.bold(name))") become
// spans of their own.

module tui

import ansi.(Style, StyledRun, styledRuns)

/// A piece of text in one style.
public struct Span: Cloneable {
    public var content: String
    public var style: Style

    /// @name Text And Style
    public init(content content: String, style style: Style) {
        self.content = content;
        self.style = style;
    }

    /// A deep copy.
    public func clone() -> Span { Span(content: self.content.clone(), style: self.style) }

    /// Terminal columns the span fills.
    public var width: Int64 { self.content.displayWidth }
}

/// Where a line sits in a wider area.
@derive(Equatable)
public enum Alignment {
    case Left
    case Center
    case Right
}

/// One line of styled text.
///
/// Write it as a string literal: interpolated styled values become their
/// own spans, and escape sequences in plain holes are read as styles too.
///
/// ```
/// let title: Line = "\(Style.bold(name)) has \(Style.red(count)) errors";
/// ```
public struct Line: ExpressibleByStringInterpolation, Cloneable {
    public type Interpolation = SpanBuilder

    public var spans: Array[Span]
    public var alignment: Alignment

    /// @name Spans
    public init(spans spans: Array[Span]) {
        self.spans = spans;
        self.alignment = .Left;
    }

    /// @name Text
    /// `text` in one style. Escape sequences in it are read as styles.
    public init(text text: String, style style: Style = Style()) {
        self.init(spans: spansOf(text, style));
    }

    public init(stringLiteral ptr: lang.ptr[lang.i8], length: lang.i64) {
        self.init(text: String(stringLiteral: ptr, length));
    }

    public init(consuming interpolation: SpanBuilder) {
        var builder = interpolation;
        self.init(spans: builder.spans);
    }

    /// A deep copy.
    public func clone() -> Line {
        var l = Line(spans: self.spans.clone());
        l.alignment = self.alignment;
        l
    }

    /// Terminal columns the line fills.
    public var width: Int64 {
        var w: Int64 = 0;
        for s in self.spans { w = w + s.width; }
        w
    }

    /// This line with `alignment`.
    public func aligned(alignment: Alignment) -> Line {
        var l = self.clone();
        l.alignment = alignment;
        l
    }

    /// This line with `style` laid under every span: span styles win
    /// where they set something.
    public func styled(with style: Style) -> Line {
        var l = self.clone();
        for i in 0..<l.spans.count {
            l.spans(i).style = style.merged(with: l.spans(i).style);
        }
        l
    }
}

/// Lines of styled text. A string literal splits at `"\n"`.
public struct Text: ExpressibleByStringInterpolation, Cloneable {
    public type Interpolation = SpanBuilder

    public var lines: Array[Line]

    /// @name Lines
    public init(lines lines: Array[Line]) {
        self.lines = lines;
    }

    /// @name Text
    /// `text` in one style, split at newlines.
    public init(text text: String, style style: Style = Style()) {
        self.init(lines: splitLines(spansOf(text, style)));
    }

    public init(stringLiteral ptr: lang.ptr[lang.i8], length: lang.i64) {
        self.init(text: String(stringLiteral: ptr, length));
    }

    public init(consuming interpolation: SpanBuilder) {
        var builder = interpolation;
        self.init(lines: splitLines(builder.spans));
    }

    /// A deep copy.
    public func clone() -> Text { Text(lines: self.lines.clone()) }

    /// The widest line's width.
    public var width: Int64 {
        var w: Int64 = 0;
        for l in self.lines { w = max(w, l.width); }
        w
    }

    /// Number of lines.
    public var height: Int64 { self.lines.count }
}

/// The interpolation accumulator for `Line` and `Text`. Each hole is
/// formatted, then read back into spans, so `Styled` values (and any text
/// with SGR escapes) keep their styles.
public struct SpanBuilder: Interpolatable, Cloneable {
    var spans: Array[Span]

    public init(literalCapacity literalCapacity: Int64, interpolationCount interpolationCount: Int64) {
        self.spans = Array[Span]();
    }

    public func clone() -> SpanBuilder {
        var b = SpanBuilder(literalCapacity: 0, interpolationCount: 0);
        b.spans = self.spans.clone();
        b
    }

    public mutating func appendLiteral(literal: String) {
        if literal.isEmpty { return }
        self.spans.append(Span(content: literal, style: Style()));
    }

    public mutating func appendInterpolation[T](value: T) where T: Formattable {
        self.spans.append(contentsOf: spansOf(value.formatted(), Style()).asSlice());
    }
}

/// `text` as spans, reading any SGR escapes in it as styles over `base`.
func spansOf(text: String, base: Style) -> Array[Span] {
    var spans = Array[Span]();
    for run in styledRuns(of: text) {
        spans.append(Span(content: run.text.clone(), style: base.merged(with: run.style)));
    }
    spans
}

/// Splits spans into lines at `"\n"`.
func splitLines(spans: &Array[Span]) -> Array[Line] {
    var lines = Array[Line]();
    var current = Array[Span]();
    for span in spans {
        var piece = String();
        for c in span.content.chars {
            if c == '\n' {
                if not piece.isEmpty { current.append(Span(content: piece.clone(), style: span.style)); }
                lines.append(Line(spans: current.clone()));
                current.clear();
                piece = String();
            } else {
                piece.append(char: c);
            }
        }
        if not piece.isEmpty { current.append(Span(content: piece, style: span.style)); }
    }
    lines.append(Line(spans: current));
    lines
}
