// The cell grid widgets draw into, and the renderer that turns the
// difference between two grids into escape sequences.

module tui

import ansi.(Style, Cursor)

/// One terminal cell: a grapheme and its style. A wide character fills
/// its cell and leaves the next one empty (`""`) as its continuation.
public struct Cell: Cloneable {
    public var symbol: String
    public var style: Style

    /// A blank cell.
    public init() {
        self.symbol = " ";
        self.style = Style();
    }

    /// A deep copy.
    public func clone() -> Cell {
        var c = Cell();
        c.symbol = self.symbol.clone();
        c.style = self.style;
        c
    }

    /// Same symbol and style.
    public func isSame(as other: &Cell) -> Bool {
        self.style == other.style and self.symbol == other.symbol
    }
}

/// A grid of cells covering `area`. Widgets draw into one; the screen
/// compares it with the previous frame and sends only what changed.
public struct Buffer: Cloneable {
    /// The cells covered. Writes outside it are ignored.
    public var area: Rect
    var cells: Array[Cell]

    /// @name Blank
    /// A buffer of blank cells over `area`.
    public init(area area: Rect) {
        self.area = area;
        self.cells = Array[Cell](repeating: Cell(), count: max(area.area, 0));
    }

    /// A deep copy.
    public func clone() -> Buffer {
        var b = Buffer(area: Rect(x: 0, y: 0, width: 0, height: 0));
        b.area = self.area;
        b.cells = self.cells.clone();
        b
    }

    /// The index of (`column`, `row`), or `null` outside the area.
    func index(column: Int64, row: Int64) -> Int64? {
        if not self.area.contains(column, row) { return null }
        .Some((row - self.area.y) * self.area.width + (column - self.area.x))
    }

    /// The cell at (`column`, `row`), or `null` outside the area.
    public func cell(column column: Int64, row row: Int64) -> Cell? {
        guard let some i = self.index(column, row) else { return null; }
        .Some(self.cells(i).clone())
    }

    /// Sets one cell.
    public mutating func setCell(column column: Int64, row row: Int64, symbol symbol: String, style style: Style) {
        guard let some i = self.index(column, row) else { return; }
        self.cells(i).symbol = symbol;
        self.cells(i).style = style;
    }

    /// Lays `style` over every cell in `area`: its colors replace the
    /// cells' where it sets them, and attributes add.
    public mutating func setStyle(area area: Rect, style style: Style) {
        let r = area.intersection(with: self.area);
        for row in r.y..<r.bottom {
            for column in r.x..<r.right {
                if let some i = self.index(column, row) {
                    self.cells(i).style = self.cells(i).style.merged(with: style);
                }
            }
        }
    }

    /// Fills `area` with `symbol` in `style`.
    public mutating func fill(area area: Rect, symbol symbol: String, style style: Style) {
        let r = area.intersection(with: self.area);
        for row in r.y..<r.bottom {
            for column in r.x..<r.right {
                self.setCell(column: column, row: row, symbol: symbol.clone(), style: style);
            }
        }
    }

    /// Writes `text` from (`column`, `row`), at most `width` columns, laying
    /// `style` over the cells' style. Returns the column after the last
    /// one written. A wide character that doesn't fit is left out.
    public mutating func write(text text: &StringSlice, column column: Int64, row row: Int64, width width: Int64, style style: Style) -> Int64 {
        let limit = min(column + width, self.area.right);
        var x = column;
        for g in text.graphemes {
            let w = g.displayWidth;
            var symbol = String();
            for c in g.chars { symbol.append(char: c); }
            if w == 0 {
                // Combining marks and the like join the previous cell.
                if x > column {
                    if let some i = self.index(x - 1, row) { self.cells(i).symbol.append(symbol); }
                }
                continue;
            }
            if x + w > limit { break; }
            if let some i = self.index(x, row) {
                self.cells(i).symbol = symbol;
                self.cells(i).style = self.cells(i).style.merged(with: style);
            }
            if w == 2 {
                if let some i = self.index(x + 1, row) {
                    self.cells(i).symbol = "";
                    self.cells(i).style = self.cells(i).style.merged(with: style);
                }
            }
            x = x + w;
        }
        x
    }

    /// Writes `line` into row `row` of `area`, honoring its alignment and
    /// clipping at the area's right edge. Returns the column after it.
    public mutating func write(line line: &Line, area area: Rect, row row: Int64) -> Int64 {
        let w = line.width;
        var x = match line.alignment {
            .Left => area.x,
            .Center => area.x + max((area.width - w) / 2, 0),
            .Right => area.x + max(area.width - w, 0)
        };
        for span in line.spans {
            if x >= area.right { break; }
            x = self.write(text: span.content, column: x, row: row, width: area.right - x, style: span.style);
        }
        x
    }

    /// Each row as plain text, without styles. Continuation cells of wide
    /// characters are skipped. Handy in tests.
    public func rows() -> Array[String] {
        var rows = Array[String]();
        for row in 0..<self.area.height {
            var s = String();
            for column in 0..<self.area.width {
                s.append(self.cells(row * self.area.width + column).symbol);
            }
            rows.append(s);
        }
        rows
    }
}

// ============================================================================
// RENDERING
// ============================================================================

/// Where the terminal cursor is, relative to the buffer's top-left cell,
/// and how to move it: absolute positioning (fullscreen) or relative
/// moves (an inline area whose screen row is unknown).
struct CursorTracker {
    var row: Int64
    var column: Int64
    var absolute: Bool
    var style: Style

    /// Appends the moves from the tracked position to (`column`, `row`).
    mutating func moveTo(column: Int64, row: Int64, mutating out: String) {
        if row == self.row and column == self.column { return }
        if self.absolute {
            out.append("\(Cursor.MoveTo(row: row, column: column))");
        } else {
            if row > self.row { out.append("\(Cursor.Down(row - self.row))"); }
            if row < self.row { out.append("\(Cursor.Up(self.row - row))"); }
            out.append("\r");
            if column > 0 { out.append("\(Cursor.Forward(column))"); }
        }
        self.row = row;
        self.column = column;
    }
}

/// The escape sequences that turn `previous` into `next` on screen, cell
/// by cell. With no previous buffer every cell is drawn. `tracker` holds
/// the cursor position before and after.
func renderDiff(next: &Buffer, previous: &Buffer?, mutating tracker: CursorTracker) -> String {
    var out = String();
    let width = next.area.width;
    for row in 0..<next.area.height {
        var column: Int64 = 0;
        while column < width {
            let i = row * width + column;
            let cell = next.cells(i);
            let w = max(cell.symbol.displayWidth, 1);
            var changed = true;
            if let some p = previous {
                if p.area == next.area and p.cells(i).isSame(as: cell) { changed = false; }
            }
            if not changed or cell.symbol.isEmpty {
                column = column + 1;
                continue;
            }
            tracker.moveTo(column, row, out);
            if cell.style != tracker.style {
                out.append("\u{1b}[0m");
                out.append(cell.style.prefix);
                tracker.style = cell.style;
            }
            out.append(cell.symbol);
            tracker.column = tracker.column + w;
            column = column + w;
        }
    }
    if not tracker.style.isPlain {
        out.append("\u{1b}[0m");
        tracker.style = Style();
    }
    out
}
