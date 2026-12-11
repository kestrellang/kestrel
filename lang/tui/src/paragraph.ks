// Paragraph: styled text, optionally wrapped, scrolled and boxed.

module tui

import ansi.(Style)

/// Text drawn into an area: one `Line` per row, or wrapped at word
/// boundaries to fit the width.
///
/// # Examples
///
/// ```
/// let p = Paragraph("Hello, \(Style.bold("world"))!").wrapped().inside(Block.bordered());
/// frame.render(p, in: area);
/// ```
public struct Paragraph: Widget, Cloneable {
    public var text: Text
    /// Laid over the whole area before the text is drawn.
    public var style: Style
    /// Wrap long lines at word boundaries instead of cutting them off.
    public var wraps: Bool
    /// Rows skipped from the top, for scrolling.
    public var scroll: Int64
    /// Alignment applied to every line, overriding each line's own.
    public var alignment: Alignment?
    public var block: Block?

    public init(text: Text) {
        self.text = text;
        self.style = Style();
        self.wraps = false;
        self.scroll = 0;
        self.alignment = null;
        self.block = null;
    }

    public func clone() -> Paragraph {
        var p = Paragraph(self.text.clone());
        p.style = self.style;
        p.wraps = self.wraps;
        p.scroll = self.scroll;
        p.alignment = self.alignment;
        p.block = match self.block { some b => .Some(b.clone()), null => null };
        p
    }

    /// Wrapping long lines at word boundaries.
    public consuming func wrapped() -> Paragraph {
        var p = self;
        p.wraps = true;
        p
    }

    /// Scrolled down `rows` rows.
    public consuming func scrolled(by rows: Int64) -> Paragraph {
        var p = self;
        p.scroll = rows;
        p
    }

    /// With every line aligned to `alignment`.
    public consuming func aligned(alignment: Alignment) -> Paragraph {
        var p = self;
        p.alignment = .Some(alignment);
        p
    }

    /// With `style` laid over the area.
    public consuming func styled(style: Style) -> Paragraph {
        var p = self;
        p.style = style;
        p
    }

    /// Drawn inside `block`.
    public consuming func inside(block: Block) -> Paragraph {
        var p = self;
        p.block = .Some(block);
        p
    }

    /// The rows the text takes at `width` columns, after wrapping.
    public func height(width: Int64) -> Int64 {
        self.layoutLines(width).count
    }

    func layoutLines(width: Int64) -> Array[Line] {
        var lines = Array[Line]();
        for line in self.text.lines {
            var l = line.clone();
            if let some a = self.alignment { l.alignment = a; }
            if not self.wraps {
                lines.append(l);
                continue;
            }
            for w in wrap(l, width) { lines.append(w); }
        }
        lines
    }

    public func render(in area: Rect, mutating into buffer: Buffer) {
        buffer.setStyle(area: area, style: self.style);
        let inner = renderBlock(self.block, area, buffer);
        if inner.isEmpty { return }
        let lines = self.layoutLines(inner.width);
        var row = inner.y;
        var i = self.scroll;
        while i < lines.count and row < inner.bottom {
            buffer.write(line: lines(i), area: inner, row: row);
            row = row + 1;
            i = i + 1;
        }
    }
}

// ============================================================================
// WRAPPING
// ============================================================================

/// One grapheme of a line being wrapped, with its style and width.
struct Piece: Cloneable {
    var symbol: String
    var style: Style
    var width: Int64

    func clone() -> Piece { Piece(symbol: self.symbol.clone(), style: self.style, width: self.width) }

    var isSpace: Bool { self.symbol == " " }
}

/// Breaks `line` into lines at most `width` columns wide, at spaces where
/// it can and mid-word where a word is longer than the width. The space at
/// each break is dropped.
func wrap(line: &Line, width: Int64) -> Array[Line] {
    var out = Array[Line]();
    if width <= 0 { return out }
    var pieces = Array[Piece]();
    for span in line.spans {
        for g in span.content.graphemes {
            var s = String();
            for c in g.chars { s.append(char: c); }
            pieces.append(Piece(symbol: s, style: span.style, width: g.displayWidth));
        }
    }
    var current = Array[Piece]();
    var used: Int64 = 0;
    // Index in `current` of the last space, or -1.
    var lastSpace: Int64 = -1;
    for p in pieces {
        if used + p.width > width and not current.isEmpty {
            if p.isSpace {
                out.append(joinPieces(current, 0, current.count, line.alignment));
                current = Array[Piece]();
                used = 0;
                lastSpace = -1;
                continue;
            }
            var rest = Array[Piece]();
            if lastSpace >= 0 {
                out.append(joinPieces(current, 0, lastSpace, line.alignment));
                for k in (lastSpace + 1)..<current.count { rest.append(current(k).clone()); }
            } else {
                out.append(joinPieces(current, 0, current.count, line.alignment));
            }
            current = rest;
            used = 0;
            for q in current { used = used + q.width; }
            lastSpace = -1;
        }
        if p.isSpace { lastSpace = current.count; }
        used = used + p.width;
        current.append(p.clone());
    }
    if not current.isEmpty or out.isEmpty {
        out.append(joinPieces(current, 0, current.count, line.alignment));
    }
    out
}

/// A line from `pieces[start..<end]`, merging runs of one style into spans.
func joinPieces(pieces: &Array[Piece], start: Int64, end: Int64, alignment: Alignment) -> Line {
    var spans = Array[Span]();
    var text = String();
    var style = Style();
    for i in start..<end {
        let p = pieces(i);
        if p.style != style and not text.isEmpty {
            spans.append(Span(content: text, style: style));
            text = String();
        }
        style = p.style;
        text.append(p.symbol);
    }
    if not text.isEmpty { spans.append(Span(content: text, style: style)); }
    var line = Line(spans: spans);
    line.alignment = alignment;
    line
}
