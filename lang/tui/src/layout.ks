// Layout: rectangles of cells and splitting them into rows and columns.

module tui

/// A rectangle of terminal cells. `x` and `y` are the top-left corner,
/// counted from 0.
@derive(Equatable)
public struct Rect {
    public var x: Int64
    public var y: Int64
    public var width: Int64
    public var height: Int64

    /// The column just past the right edge.
    public var right: Int64 { self.x + self.width }
    /// The row just past the bottom edge.
    public var bottom: Int64 { self.y + self.height }
    /// Number of cells.
    public var area: Int64 { self.width * self.height }
    /// True when the rectangle has no cells.
    public var isEmpty: Bool { self.width <= 0 or self.height <= 0 }

    /// Whether (`column`, `row`) lies inside.
    public func contains(column: Int64, row: Int64) -> Bool {
        column >= self.x and column < self.right and row >= self.y and row < self.bottom
    }

    /// The rectangle shrunk by `margin` cells on every side.
    public func inset(by margin: Int64) -> Rect {
        self.inset(horizontal: margin, vertical: margin)
    }

    /// The rectangle shrunk by `horizontal` cells on the left and right and
    /// `vertical` cells on the top and bottom.
    public func inset(horizontal horizontal: Int64, vertical vertical: Int64) -> Rect {
        let w = self.width - 2 * horizontal;
        let h = self.height - 2 * vertical;
        Rect(
            x: self.x + horizontal,
            y: self.y + vertical,
            width: if w > 0 { w } else { 0 },
            height: if h > 0 { h } else { 0 }
        )
    }

    /// The overlap of two rectangles (empty if they don't overlap).
    public func intersection(with other: Rect) -> Rect {
        let x0 = max(self.x, other.x);
        let y0 = max(self.y, other.y);
        let x1 = min(self.right, other.right);
        let y1 = min(self.bottom, other.bottom);
        Rect(x: x0, y: y0, width: max(x1 - x0, 0), height: max(y1 - y0, 0))
    }

    /// Splits the rectangle into rows (`.Vertical`) or columns
    /// (`.Horizontal`) sized by `constraints`, one result per constraint.
    ///
    /// `Length` and `Percent` take their size first. `Min` and `Max`
    /// share the rest like `Fill(1)`, bounded below or above. `Fill`
    /// shares what's left by weight. If the fixed sizes don't fit, later
    /// parts get less.
    ///
    /// # Examples
    ///
    /// ```
    /// let parts = area.split(.Vertical, [.Length(1), .Fill(1), .Length(1)]);
    /// // header row, body, status row
    /// ```
    public func split(direction: Direction, constraints: &Array[Constraint]) -> Array[Rect] {
        let total = if direction == .Vertical { self.height } else { self.width };
        let sizes = solve(total, constraints);
        var rects = Array[Rect](capacity: sizes.count);
        var offset: Int64 = 0;
        for size in sizes {
            if direction == .Vertical {
                rects.append(Rect(x: self.x, y: self.y + offset, width: self.width, height: size));
            } else {
                rects.append(Rect(x: self.x + offset, y: self.y, width: size, height: self.height));
            }
            offset = offset + size;
        }
        rects
    }
}

/// Which way `Rect.split` cuts.
@derive(Equatable)
public enum Direction {
    /// Side by side columns.
    case Horizontal
    /// Stacked rows.
    case Vertical
}

/// How big one part of a `Rect.split` should be.
public enum Constraint {
    /// Exactly this many cells.
    case Length(Int64)
    /// This percentage of the whole.
    case Percent(Int64)
    /// At least this many cells, growing like `Fill(1)`.
    case Min(Int64)
    /// At most this many cells, growing like `Fill(1)`.
    case Max(Int64)
    /// A share of what's left, by weight.
    case Fill(Int64)
}

/// Sizes for `constraints` along a length of `total` cells.
func solve(total: Int64, constraints: &Array[Constraint]) -> Array[Int64] {
    var sizes = Array[Int64](repeating: 0, count: constraints.count);
    var remaining = total;
    // Fixed sizes first, in order, clipped to what's left.
    for i in 0..<constraints.count {
        let want = match constraints(i) {
            .Length(n) => n,
            .Percent(p) => total * p / 100,
            .Min(n) => n,
            _ => 0
        };
        let given = clamp(want, 0, remaining);
        sizes(i) = given;
        remaining = remaining - given;
    }
    // Then the flexible parts share the rest by weight.
    var weights: Int64 = 0;
    for c in constraints {
        weights = weights + flexWeight(c);
    }
    if weights == 0 or remaining <= 0 { return sizes }
    let pool = remaining;
    var lastFlexible: Int64 = -1;
    for i in 0..<constraints.count {
        let w = flexWeight(constraints(i));
        if w == 0 { continue; }
        var share = pool * w / weights;
        if let .Max(n) = constraints(i) { share = min(share, n); }
        sizes(i) = sizes(i) + share;
        remaining = remaining - share;
        lastFlexible = i;
    }
    // Rounding leftovers go to the last flexible part that can take them.
    if remaining > 0 and lastFlexible >= 0 {
        if let .Max(_) = constraints(lastFlexible) {} else {
            sizes(lastFlexible) = sizes(lastFlexible) + remaining;
        }
    }
    sizes
}

func flexWeight(c: &Constraint) -> Int64 {
    match c {
        .Fill(w) => max(w, 0),
        .Min(_) => 1,
        .Max(_) => 1,
        _ => 0
    }
}

func clamp(v: Int64, low: Int64, high: Int64) -> Int64 {
    if v < low { low } else if v > high { high } else { v }
}

func max(a: Int64, b: Int64) -> Int64 { if a > b { a } else { b } }

func min(a: Int64, b: Int64) -> Int64 { if a < b { a } else { b } }
