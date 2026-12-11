// Block: a border, title and background around other widgets.

module tui

import ansi.(Style)

/// The line style of a block's border.
@derive(Equatable)
public enum BorderType {
    /// `┌─┐`
    case Plain
    /// `╭─╮`
    case Rounded
    /// `╔═╗`
    case Double
    /// `┏━┓`
    case Thick
}

/// A box drawn around an area, with an optional title in its top border.
/// Other widgets take one to draw themselves inside it.
///
/// # Examples
///
/// ```
/// let block = Block.bordered().titled("Files").withBorder(.Rounded);
/// frame.render(block, in: area);
/// let inside = block.inner(area);
/// ```
public struct Block: Widget, Cloneable {
    /// The title shown in the top border.
    public var title: Line?
    /// Whether the border is drawn.
    public var hasBorder: Bool
    public var borderType: BorderType
    public var borderStyle: Style
    /// Laid over the whole area, inside and border.
    public var style: Style
    /// Blank columns and rows kept between the border and the content.
    public var padding: Int64

    /// @name Empty
    /// No border, title or style: just padding, if given.
    public init() {
        self.title = null;
        self.hasBorder = false;
        self.borderType = .Plain;
        self.borderStyle = Style();
        self.style = Style();
        self.padding = 0;
    }

    /// A block with a plain border on all sides.
    public static func bordered() -> Block {
        var b = Block();
        b.hasBorder = true;
        b
    }

    public func clone() -> Block {
        var b = Block();
        b.title = match self.title { some t => .Some(t.clone()), null => null };
        b.hasBorder = self.hasBorder;
        b.borderType = self.borderType;
        b.borderStyle = self.borderStyle;
        b.style = self.style;
        b.padding = self.padding;
        b
    }

    /// With `title` in the top border.
    public consuming func titled(title: Line) -> Block {
        var b = self;
        b.title = .Some(title);
        b
    }

    /// With a border of `kind`.
    public consuming func withBorder(kind: BorderType) -> Block {
        var b = self;
        b.hasBorder = true;
        b.borderType = kind;
        b
    }

    /// With the border drawn in `style`.
    public consuming func borderStyled(style: Style) -> Block {
        var b = self;
        b.borderStyle = style;
        b
    }

    /// With `style` laid over the whole area.
    public consuming func styled(style: Style) -> Block {
        var b = self;
        b.style = style;
        b
    }

    /// With `padding` blank cells inside the border on every side.
    public consuming func padded(padding: Int64) -> Block {
        var b = self;
        b.padding = padding;
        b
    }

    /// The part of `area` left for content inside the border and padding.
    public func inner(area: Rect) -> Rect {
        var r = area;
        if self.hasBorder { r = r.inset(by: 1); }
        else if let some _ = self.title {
            r = Rect(x: r.x, y: r.y + 1, width: r.width, height: max(r.height - 1, 0));
        }
        r.inset(by: self.padding)
    }

    public func render(in area: Rect, mutating into buffer: Buffer) {
        if area.isEmpty { return }
        buffer.setStyle(area: area, style: self.style);
        if self.hasBorder { self.renderBorder(area, buffer); }
        guard let some title = self.title else { return; }
        let inset: Int64 = if self.hasBorder { 1 } else { 0 };
        let row = Rect(x: area.x + inset, y: area.y, width: max(area.width - 2 * inset, 0), height: 1);
        buffer.write(line: title, area: row, row: area.y);
    }

    func renderBorder(area: Rect, mutating buffer: Buffer) {
        let g = borderGlyphs(self.borderType);
        let s = self.borderStyle;
        let right = area.right - 1;
        let bottom = area.bottom - 1;
        for x in area.x..<area.right {
            buffer.setCell(column: x, row: area.y, symbol: g.horizontal.clone(), style: s);
            buffer.setCell(column: x, row: bottom, symbol: g.horizontal.clone(), style: s);
        }
        for y in area.y..<area.bottom {
            buffer.setCell(column: area.x, row: y, symbol: g.vertical.clone(), style: s);
            buffer.setCell(column: right, row: y, symbol: g.vertical.clone(), style: s);
        }
        buffer.setCell(column: area.x, row: area.y, symbol: g.topLeft, style: s);
        buffer.setCell(column: right, row: area.y, symbol: g.topRight, style: s);
        buffer.setCell(column: area.x, row: bottom, symbol: g.bottomLeft, style: s);
        buffer.setCell(column: right, row: bottom, symbol: g.bottomRight, style: s);
    }
}

/// The six characters of a border.
struct BorderGlyphs {
    var horizontal: String
    var vertical: String
    var topLeft: String
    var topRight: String
    var bottomLeft: String
    var bottomRight: String
}

func borderGlyphs(kind: BorderType) -> BorderGlyphs {
    match kind {
        .Plain => BorderGlyphs(horizontal: "─", vertical: "│", topLeft: "┌", topRight: "┐", bottomLeft: "└", bottomRight: "┘"),
        .Rounded => BorderGlyphs(horizontal: "─", vertical: "│", topLeft: "╭", topRight: "╮", bottomLeft: "╰", bottomRight: "╯"),
        .Double => BorderGlyphs(horizontal: "═", vertical: "║", topLeft: "╔", topRight: "╗", bottomLeft: "╚", bottomRight: "╝"),
        .Thick => BorderGlyphs(horizontal: "━", vertical: "┃", topLeft: "┏", topRight: "┓", bottomLeft: "┗", bottomRight: "┛")
    }
}

/// Renders `block`, if any, and returns the area left inside it.
func renderBlock(block: &Block?, area: Rect, mutating buffer: Buffer) -> Rect {
    guard let some b = block else { return area }
    b.render(in: area, into: buffer);
    b.inner(area)
}

/// Blanks its area to plain spaces. Render it under a popup so the widgets
/// drawn there earlier in the frame don't show through.
public struct Clear: Widget {
    public init() {}

    public func render(in area: Rect, mutating into buffer: Buffer) {
        buffer.fill(area: area, symbol: " ", style: Style());
    }
}
