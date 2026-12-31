// Widgets and the frame they are drawn into.

module tui

/// Something that draws itself into a rectangle of a buffer. Widgets are
/// cheap values built fresh for each frame.
///
/// # Examples
///
/// ```
/// struct Banner: Widget {
///     func render(in area: Rect, mutating into buffer: Buffer) {
///         buffer.fill(area: area, symbol: "=", style: Style.blue);
///     }
/// }
/// ```
public protocol Widget {
    /// Draws into `area` of `buffer`. Drawing outside `area` is a bug in
    /// the widget; the buffer ignores writes outside its own area only.
    func render(in area: Rect, mutating into buffer: Buffer)
}

/// A widget that keeps state between frames, such as a list's selection
/// and scroll offset. The application owns the state and passes it in.
public protocol StatefulWidget {
    /// What the widget remembers between frames.
    type State

    /// Draws into `area` of `buffer`, reading and updating `state`.
    func render(in area: Rect, mutating into buffer: Buffer, mutating state state: State)
}

/// One frame being drawn: the buffer for the whole drawing area, plus
/// where the cursor should be left. `Screen.draw` hands one to its closure.
public struct Frame: not Copyable {
    /// The cells of this frame.
    public var buffer: Buffer
    /// Where to show the cursor after drawing, as (column, row); `null`
    /// hides it.
    public var cursor: (Int64, Int64)?

    /// @name Blank
    /// A blank frame covering `area`.
    public init(area area: Rect) {
        self.buffer = Buffer(area: area);
        self.cursor = null;
    }

    /// The whole drawing area.
    public var area: Rect { self.buffer.area }

    /// Draws `widget` into `area`, clipped to the frame.
    public mutating func render[W](widget: W, in area: Rect) where W: Widget {
        widget.render(in: area.intersection(with: self.buffer.area), into: self.buffer);
    }

    /// Draws a stateful `widget` into `area`, clipped to the frame.
    public mutating func render[W](widget: W, in area: Rect, mutating state state: W.State) where W: StatefulWidget {
        widget.render(in: area.intersection(with: self.buffer.area), into: self.buffer, state: state);
    }

    /// Shows the cursor at (`column`, `row`) once the frame is drawn.
    public mutating func setCursor(column column: Int64, row row: Int64) {
        self.cursor = .Some((column, row));
    }
}
