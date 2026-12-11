// List and Table: rows the user can scroll through and select from.

module tui

import ansi.(Style)

/// Which row of a `List` or `Table` is selected, and how far it is
/// scrolled. The application keeps it between frames.
public struct ListState {
    /// The selected row, if any.
    public var selected: Int64?
    /// The first row shown. Rendering adjusts it to keep the selection
    /// in view.
    public var offset: Int64

    /// @name Empty
    /// Nothing selected, scrolled to the top.
    public init() {
        self.selected = null;
        self.offset = 0;
    }

    /// @name Selected
    public init(selected selected: Int64) {
        self.selected = .Some(selected);
        self.offset = 0;
    }

    /// Selects the next of `count` rows, wrapping to the first.
    public mutating func selectNext(count count: Int64) {
        if count <= 0 { self.selected = null; return; }
        self.selected = match self.selected {
            some i => .Some((i + 1) % count),
            null => .Some(0)
        };
    }

    /// Selects the previous of `count` rows, wrapping to the last.
    public mutating func selectPrevious(count count: Int64) {
        if count <= 0 { self.selected = null; return; }
        self.selected = match self.selected {
            some i => .Some((i + count - 1) % count),
            null => .Some(count - 1)
        };
    }

    /// Moves the offset so `height` rows from it include the selection.
    mutating func scrollToSelection(height: Int64, count: Int64) {
        if let some i = self.selected {
            if i < self.offset { self.offset = i; }
            if i >= self.offset + height { self.offset = i - height + 1; }
        }
        self.offset = clamp(self.offset, 0, max(count - height, 0));
    }
}

/// A vertical list of lines; the selected one is highlighted and marked.
///
/// # Examples
///
/// ```
/// var state = ListState(selected: 0);
/// // each frame:
/// let list = List(items: ["apple", "banana", "cherry"]).highlighted(Style.reverse, symbol: "> ");
/// frame.render(list, in: area, state: state);
/// ```
public struct List: StatefulWidget, Cloneable {
    type State = ListState

    public var items: Array[Line]
    public var style: Style
    /// Laid over the selected row.
    public var highlightStyle: Style
    /// Drawn before the selected row; other rows get as many spaces.
    public var highlightSymbol: String
    public var block: Block?

    /// @name Items
    public init(items items: Array[Line]) {
        self.items = items;
        self.style = Style();
        self.highlightStyle = Style.reverse;
        self.highlightSymbol = "";
        self.block = null;
    }

    public func clone() -> List {
        var l = List(items: self.items.clone());
        l.style = self.style;
        l.highlightStyle = self.highlightStyle;
        l.highlightSymbol = self.highlightSymbol.clone();
        l.block = match self.block { some b => .Some(b.clone()), null => null };
        l
    }

    /// With the selected row in `style`, marked by `symbol`.
    public consuming func highlighted(style: Style, symbol symbol: String = "") -> List {
        var l = self;
        l.highlightStyle = style;
        l.highlightSymbol = symbol;
        l
    }

    /// With `style` laid over the area.
    public consuming func styled(style: Style) -> List {
        var l = self;
        l.style = style;
        l
    }

    /// Drawn inside `block`.
    public consuming func inside(block: Block) -> List {
        var l = self;
        l.block = .Some(block);
        l
    }

    public func render(in area: Rect, mutating into buffer: Buffer, mutating state state: ListState) {
        buffer.setStyle(area: area, style: self.style);
        let inner = renderBlock(self.block, area, buffer);
        if inner.isEmpty { return }
        state.scrollToSelection(inner.height, self.items.count);
        let marker = self.highlightSymbol.displayWidth;
        let blank = spaces(marker);
        let textArea = Rect(x: inner.x + marker, y: inner.y, width: max(inner.width - marker, 0), height: inner.height);
        for r in 0..<inner.height {
            let i = state.offset + r;
            if i >= self.items.count { break; }
            let y = inner.y + r;
            var isSelected = false;
            if let some s = state.selected { isSelected = s == i; }
            let mark = if isSelected { self.highlightSymbol.clone() } else { blank.clone() };
            buffer.write(text: mark, column: inner.x, row: y, width: marker, style: Style());
            buffer.write(line: self.items(i), area: textArea, row: y);
            if isSelected {
                buffer.setStyle(area: Rect(x: inner.x, y: y, width: inner.width, height: 1), style: self.highlightStyle);
            }
        }
    }
}

/// Rows of cells in columns, with an optional header row.
///
/// # Examples
///
/// ```
/// let table = Table(
///     rows: [["ls", "list files"], ["cd", "change directory"]],
///     widths: [.Length(6), .Fill(1)]
/// ).withHeader(["Command", "Does"]);
/// frame.render(table, in: area, state: state);
/// ```
public struct Table: StatefulWidget, Cloneable {
    type State = ListState

    public var rows: Array[Array[Line]]
    public var header: Array[Line]?
    /// One per column, solved against the width left after spacing.
    public var widths: Array[Constraint]
    /// Blank columns between columns.
    public var columnSpacing: Int64
    public var style: Style
    public var headerStyle: Style
    public var highlightStyle: Style
    public var highlightSymbol: String
    public var block: Block?

    /// @name Rows
    public init(rows rows: Array[Array[Line]], widths widths: Array[Constraint]) {
        self.rows = rows;
        self.header = null;
        self.widths = widths;
        self.columnSpacing = 1;
        self.style = Style();
        self.headerStyle = Style.bold;
        self.highlightStyle = Style.reverse;
        self.highlightSymbol = "";
        self.block = null;
    }

    public func clone() -> Table {
        var t = Table(rows: self.rows.clone(), widths: self.widths.clone());
        t.header = match self.header { some h => .Some(h.clone()), null => null };
        t.columnSpacing = self.columnSpacing;
        t.style = self.style;
        t.headerStyle = self.headerStyle;
        t.highlightStyle = self.highlightStyle;
        t.highlightSymbol = self.highlightSymbol.clone();
        t.block = match self.block { some b => .Some(b.clone()), null => null };
        t
    }

    /// With `header` as the first row, which doesn't scroll.
    public consuming func withHeader(header: Array[Line]) -> Table {
        var t = self;
        t.header = .Some(header);
        t
    }

    /// With the selected row in `style`, marked by `symbol`.
    public consuming func highlighted(style: Style, symbol symbol: String = "") -> Table {
        var t = self;
        t.highlightStyle = style;
        t.highlightSymbol = symbol;
        t
    }

    /// With `spacing` blank columns between columns.
    public consuming func spaced(spacing: Int64) -> Table {
        var t = self;
        t.columnSpacing = spacing;
        t
    }

    /// Drawn inside `block`.
    public consuming func inside(block: Block) -> Table {
        var t = self;
        t.block = .Some(block);
        t
    }

    public func render(in area: Rect, mutating into buffer: Buffer, mutating state state: ListState) {
        buffer.setStyle(area: area, style: self.style);
        let inner = renderBlock(self.block, area, buffer);
        if inner.isEmpty { return }
        let marker = self.highlightSymbol.displayWidth;
        let columns = self.columnAreas(Rect(x: inner.x + marker, y: inner.y, width: max(inner.width - marker, 0), height: 1));
        var y = inner.y;
        if let some header = self.header {
            renderRow(header, columns, y, buffer);
            buffer.setStyle(area: Rect(x: inner.x, y: y, width: inner.width, height: 1), style: self.headerStyle);
            y = y + 1;
        }
        let height = inner.bottom - y;
        if height <= 0 { return }
        state.scrollToSelection(height, self.rows.count);
        let blank = spaces(marker);
        for r in 0..<height {
            let i = state.offset + r;
            if i >= self.rows.count { break; }
            var isSelected = false;
            if let some s = state.selected { isSelected = s == i; }
            let mark = if isSelected { self.highlightSymbol.clone() } else { blank.clone() };
            buffer.write(text: mark, column: inner.x, row: y + r, width: marker, style: Style());
            renderRow(self.rows(i), columns, y + r, buffer);
            if isSelected {
                buffer.setStyle(area: Rect(x: inner.x, y: y + r, width: inner.width, height: 1), style: self.highlightStyle);
            }
        }
    }

    /// The x and width of each column within `row`.
    func columnAreas(row: Rect) -> Array[Rect] {
        let n = self.widths.count;
        if n == 0 { return Array[Rect]() }
        // Lay columns and gaps out together: gaps are fixed-width.
        var constraints = Array[Constraint]();
        for i in 0..<n {
            if i > 0 { constraints.append(.Length(self.columnSpacing)); }
            constraints.append(self.widths(i));
        }
        let parts = row.split(.Horizontal, constraints);
        var out = Array[Rect]();
        for i in 0..<n { out.append(parts(i * 2)); }
        out
    }
}

/// Draws `cells` into `columns` on row `y`, clipping each to its column.
func renderRow(cells: &Array[Line], columns: &Array[Rect], y: Int64, mutating buffer: Buffer) {
    for c in 0..<min(cells.count, columns.count) {
        let col = columns(c);
        buffer.write(line: cells(c), area: Rect(x: col.x, y: y, width: col.width, height: 1), row: y);
    }
}

/// `n` spaces.
func spaces(n: Int64) -> String {
    var s = String();
    for _ in 0..<n { s.append(" "); }
    s
}
