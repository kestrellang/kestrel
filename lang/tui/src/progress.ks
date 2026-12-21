// ProgressBar and Spinner: showing that work is moving.

module tui

import ansi.(Style)
import std.time.(Duration)

/// A horizontal bar filled to `ratio`, drawn with eighth-cell precision,
/// with an optional label centered over it.
///
/// # Examples
///
/// ```
/// let bar = ProgressBar(ratio: 0.42).labeled("42%").filledStyle(Style.green);
/// frame.render(bar, in: row);
/// ```
public struct ProgressBar: Widget, Cloneable {
    /// How full, from 0.0 to 1.0. Values outside are clamped.
    public var ratio: Float64
    public var label: Line?
    /// The style of the filled part.
    public var filled: Style
    /// The style of the empty part.
    public var empty: Style
    /// What the empty part is drawn with.
    public var emptySymbol: String
    public var block: Block?

    /// @name Ratio
    public init(ratio ratio: Float64) {
        self.ratio = ratio;
        self.label = null;
        self.filled = Style();
        self.empty = Style.dim;
        self.emptySymbol = "░";
        self.block = null;
    }

    /// @name Count
    /// `done` out of `total`; empty when `total` is 0.
    public init(done done: Int64, total total: Int64) {
        let r = if total <= 0 { 0.0 } else { Float64(rounding: done) / Float64(rounding: total) };
        self.init(ratio: r);
    }

    public func clone() -> ProgressBar {
        var p = ProgressBar(ratio: self.ratio);
        p.label = match self.label { some l => .Some(l.clone()), null => null };
        p.filled = self.filled;
        p.empty = self.empty;
        p.emptySymbol = self.emptySymbol.clone();
        p.block = match self.block { some b => .Some(b.clone()), null => null };
        p
    }

    /// With `label` centered over the bar.
    public consuming func labeled(label: Line) -> ProgressBar {
        var p = self;
        p.label = .Some(label.aligned(.Center));
        p
    }

    /// With the filled part in `style`.
    public consuming func filledStyle(style: Style) -> ProgressBar {
        var p = self;
        p.filled = style;
        p
    }

    /// With the empty part drawn as `symbol` in `style`. A space leaves it blank.
    public consuming func emptyStyle(symbol symbol: String, style style: Style) -> ProgressBar {
        var p = self;
        p.emptySymbol = symbol;
        p.empty = style;
        p
    }

    /// Drawn inside `block`.
    public consuming func inside(block: Block) -> ProgressBar {
        var p = self;
        p.block = .Some(block);
        p
    }

    public func render(in area: Rect, mutating into buffer: Buffer) {
        let inner = renderBlock(self.block, area, buffer);
        if inner.isEmpty { return }
        var r = self.ratio;
        if r < 0.0 { r = 0.0; }
        if r > 1.0 { r = 1.0; }
        // Width in eighths of a cell.
        let eighths = Int64(truncating: r * Float64(rounding: inner.width * 8) + 0.5);
        let full = eighths / 8;
        let part = eighths % 8;
        for row in inner.y..<inner.bottom {
            for i in 0..<inner.width {
                let x = inner.x + i;
                if i < full {
                    buffer.setCell(column: x, row: row, symbol: "█", style: self.filled);
                } else if i == full and part > 0 {
                    buffer.setCell(column: x, row: row, symbol: partialBlock(part), style: self.filled);
                } else {
                    buffer.setCell(column: x, row: row, symbol: self.emptySymbol.clone(), style: self.empty);
                }
            }
        }
        guard let some label = self.label else { return; }
        // Over the filled part the label is drawn reversed, so it reads as
        // a cutout of the bar instead of a gap in it.
        let row = inner.y + inner.height / 2;
        let start = inner.x + match label.alignment {
            .Left => 0,
            .Center => max((inner.width - label.width) / 2, 0),
            .Right => max(inner.width - label.width, 0)
        };
        let end = buffer.write(line: label, area: inner, row: row);
        for x in start..<end {
            guard let some i = buffer.index(x, row) else { continue; }
            buffer.cells(i).style = if x - inner.x < full { self.filled.adding(.Reverse) } else { self.empty };
        }
    }
}

/// `n` eighths of a block, from the left: `▏` for 1 up to `▉` for 7.
func partialBlock(n: Int64) -> String {
    match n {
        1 => "▏",
        2 => "▎",
        3 => "▍",
        4 => "▌",
        5 => "▋",
        6 => "▊",
        _ => "▉"
    }
}

/// An animation that shows work is happening when there's no measure of
/// how much is left. Pick the frame from the time elapsed, so the speed
/// doesn't depend on how often you draw.
///
/// # Examples
///
/// ```
/// let clock = Stopwatch.start();
/// // each frame:
/// frame.render(Spinner.dots().labeled("Fetching").at(clock.elapsed), in: row);
/// ```
public struct Spinner: Widget, Cloneable {
    /// The animation's frames, one grapheme or short string each.
    public var frames: Array[String]
    /// How long each frame shows.
    public var interval: Duration
    /// The frame shown.
    public var index: Int64
    public var label: Line?
    public var style: Style

    /// @name Frames
    public init(frames frames: Array[String], interval interval: Duration) {
        self.frames = frames;
        self.interval = interval;
        self.index = 0;
        self.label = null;
        self.style = Style();
    }

    /// Braille dots: `⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏`.
    public static func dots() -> Spinner {
        Spinner(frames: ["⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"], interval: Duration.milliseconds(80))
    }

    /// ASCII only: `|/-\`.
    public static func line() -> Spinner {
        Spinner(frames: ["|", "/", "-", "\\"], interval: Duration.milliseconds(130))
    }

    /// A growing and shrinking bar: `▁▃▄▅▆▇█▇▆▅▄▃`.
    public static func pulse() -> Spinner {
        Spinner(frames: ["▁", "▃", "▄", "▅", "▆", "▇", "█", "▇", "▆", "▅", "▄", "▃"], interval: Duration.milliseconds(100))
    }

    public func clone() -> Spinner {
        var s = Spinner(frames: self.frames.clone(), interval: self.interval);
        s.index = self.index;
        s.label = match self.label { some l => .Some(l.clone()), null => null };
        s.style = self.style;
        s
    }

    /// Showing the frame for `elapsed` time since the animation began.
    public consuming func at(elapsed: Duration) -> Spinner {
        var s = self;
        let step = max(s.interval.totalMilliseconds, 1);
        s.index = elapsed.totalMilliseconds / step;
        s
    }

    /// Showing frame `index` (wrapping around).
    public consuming func atFrame(index: Int64) -> Spinner {
        var s = self;
        s.index = index;
        s
    }

    /// With `label` after the spinner.
    public consuming func labeled(label: Line) -> Spinner {
        var s = self;
        s.label = .Some(label);
        s
    }

    /// With the spinner (not the label) in `style`.
    public consuming func styled(style: Style) -> Spinner {
        var s = self;
        s.style = style;
        s
    }

    /// The frame shown now.
    public var symbol: String {
        if self.frames.isEmpty { return " " }
        let n = self.frames.count;
        self.frames(((self.index % n) + n) % n).clone()
    }

    public func render(in area: Rect, mutating into buffer: Buffer) {
        if area.isEmpty { return }
        let symbol = self.symbol;
        var x = buffer.write(text: symbol, column: area.x, row: area.y, width: area.width, style: self.style);
        guard let some label = self.label else { return; }
        x = x + 1;
        if x >= area.right { return }
        buffer.write(line: label, area: Rect(x: x, y: area.y, width: area.right - x, height: 1), row: area.y);
    }
}
