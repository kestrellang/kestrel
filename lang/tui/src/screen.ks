// Screen: owns the terminal while a TUI runs. Draws frames by diffing
// against the last one, reads input, and puts the terminal back when it
// ends, including on a crash or Ctrl-C.

module tui

import ansi.(Terminal, ColorProfile, Cursor, Erase)
import std.time.(Duration, Stopwatch)
import ansi.(Style)

/// The terminal, taken over for drawing.
///
/// - `fullscreen()` switches to the alternate screen, like an editor; the
///   shell's screen comes back when the `Screen` ends.
/// - `inline(height:)` draws in `height` rows below the cursor, like a
///   progress display or a prompt; what was drawn last stays on screen
///   when it ends, and `printAbove` adds lines above it.
///
/// Drawing doesn't need raw mode. Raw mode starts with the first call to
/// `next`: from then on Ctrl-C arrives as the key `Ctrl('c')` instead of
/// stopping the program.
///
/// # Examples
///
/// ```
/// var screen = try Screen.inline(height: 1);
/// for i in 0..=100 {
///     try screen.draw { frame in
///         frame.render(ProgressBar(done: i, total: 100), in: frame.area);
///     };
/// }
/// ```
public struct Screen: not Copyable {
    var out: Terminal[StandardOutput]
    var isFullscreen: Bool
    /// Rows asked for in inline mode.
    var requestedHeight: Int64
    var area: Rect
    /// What is on screen now; `null` when it must be redrawn in full.
    var previous: Buffer?
    /// The last frame drawn, kept to redraw after `printAbove`.
    var last: Buffer?
    var tracker: CursorTracker
    var input: InputParser
    /// Parsed events not yet returned by `next`.
    var queued: Array[Event]
    var isRaw: Bool
    /// Set by `clear`: leave nothing behind when the screen ends.
    var isCleared: Bool

    init(fullscreen fullscreen: Bool, height height: Int64) {
        self.out = Terminal(wrapping: StandardOutput(), profile: ColorProfile.forStandardOutput());
        self.isFullscreen = fullscreen;
        self.requestedHeight = height;
        self.area = Rect(x: 0, y: 0, width: 0, height: 0);
        self.previous = null;
        self.last = null;
        self.tracker = CursorTracker(row: 0, column: 0, absolute: fullscreen, style: Style());
        self.input = InputParser();
        self.queued = Array[Event]();
        self.isRaw = false;
        self.isCleared = false;
    }

    /// Takes over the whole terminal, on the alternate screen.
    public static func fullscreen() -> Result[Screen, IoError] {
        var screen = Screen(fullscreen: true, height: 0);
        screen.area = currentArea(null);
        setRestoreSequence("\u{1b}[0m\u{1b}[?25h\u{1b}[?2004l\u{1b}[?1049l");
        try screen.out.write(text: "\u{1b}[?1049h\u{1b}[?25l\u{1b}[H\u{1b}[2J");
        try screen.out.flush();
        .Ok(screen)
    }

    /// Takes `height` rows starting at the cursor's line, scrolling the
    /// terminal up if there isn't room below.
    public static func inline(height height: Int64) -> Result[Screen, IoError] {
        var screen = Screen(fullscreen: false, height: max(height, 1));
        screen.area = currentArea(.Some(screen.requestedHeight));
        setRestoreSequence("\u{1b}[0m\u{1b}[?25h\u{1b}[?2004l");
        try screen.reserve();
        try screen.out.flush();
        .Ok(screen)
    }

    /// The drawing area, at (0, 0).
    public var size: Rect { self.area }

    /// What the output can show.
    public var profile: ColorProfile { self.out.profile }

    /// Draws one frame. `render` draws into a blank frame; only the cells
    /// that differ from the last frame are sent to the terminal.
    public mutating func draw(mutating render: mutating (mutating Frame) -> ()) -> Result[(), IoError] {
        if takeResized() { try self.resize(); }
        var frame = Frame(area: self.area);
        render(frame);
        var out = String();
        out.append("\u{1b}[?25l");
        out.append(renderDiff(frame.buffer, self.previous, self.tracker));
        if let some (column, row) = frame.cursor {
            self.tracker.moveTo(column, row, out);
            out.append("\u{1b}[?25h");
        }
        self.previous = .Some(frame.buffer.clone());
        self.last = .Some(frame.buffer);
        self.isCleared = false;
        try self.out.write(text: out);
        self.out.flush()
    }

    /// Prints `text` above an inline screen, which moves down to make room
    /// and is redrawn. Like `println`, but it doesn't tear the screen. In
    /// fullscreen mode the text is dropped.
    public mutating func printAbove(text: String) -> Result[(), IoError] {
        if self.isFullscreen { return .Ok(()) }
        var out = String();
        self.tracker.moveTo(0, 0, out);
        out.append("\u{1b}[0m\u{1b}[J");
        out.append(text);
        out.append("\r\n");
        try self.out.write(text: out);
        try self.reserve();
        try self.redraw();
        self.out.flush()
    }

    /// Erases the drawing area. If nothing is drawn after this, an inline
    /// screen leaves no trace when it ends: the cursor goes back to the
    /// line where the screen began.
    public mutating func clear() -> Result[(), IoError] {
        var out = String();
        self.tracker.moveTo(0, 0, out);
        out.append("\u{1b}[0m");
        if self.isFullscreen { out.append("\u{1b}[2J"); } else { out.append("\u{1b}[J"); }
        try self.out.write(text: out);
        self.previous = .Some(Buffer(area: self.area));
        self.last = null;
        self.isCleared = true;
        self.out.flush()
    }

    /// Waits for the next event, up to `timeout` (`null`: forever).
    /// Returns `null` when the time runs out, so an animation can redraw.
    /// The first call turns on raw mode and bracketed paste.
    ///
    /// End of input (stdin closed) is reported as `UnexpectedEnd`.
    public mutating func next(timeout timeout: Duration?) -> Result[Event?, IoError] {
        try self.startInput();
        var waited = Stopwatch.start();
        loop {
            if takeResized() {
                try self.resize();
                return .Ok(.Some(Event.Resize(width: self.area.width, height: self.area.height)))
            }
            if let some e = self.takeQueued() { return .Ok(.Some(e)) }
            var wait: Int64 = -1;
            if let some t = timeout {
                wait = max(t.totalMilliseconds - waited.elapsed.totalMilliseconds, 0);
            }
            // A held ESC might be the Esc key or the start of a sequence:
            // give the rest 25ms to arrive.
            if self.input.isWaiting {
                if wait < 0 or wait > 25 { wait = 25; }
            }
            match try readInput(wait) {
                null => return .Err(IoError(kind: .UnexpectedEnd)),
                some bytes => {
                    if bytes.isEmpty {
                        if self.input.isWaiting {
                            self.queued.append(contentsOf: self.input.flush().asSlice());
                            continue;
                        }
                        if wait >= 0 { return .Ok(null) }
                        continue;
                    }
                    self.queued.append(contentsOf: self.input.feed(bytes).asSlice());
                }
            };
        }
    }

    // ------------------------------------------------------------------
    // Internals
    // ------------------------------------------------------------------

    mutating func takeQueued() -> Event? {
        if self.queued.isEmpty { return null }
        .Some(self.queued.remove(at: 0))
    }

    mutating func startInput() -> Result[(), IoError] {
        if self.isRaw { return .Ok(()) }
        try enableRawMode();
        self.isRaw = true;
        try self.out.write(text: "\u{1b}[?2004h");
        self.out.flush()
    }

    /// Makes room for an inline screen: newlines scroll the terminal if
    /// the area would run off the bottom, then the cursor goes back up to
    /// the area's first row.
    mutating func reserve() -> Result[(), IoError] {
        var out = String();
        out.append("\r");
        for _ in 1..<self.area.height { out.append("\n"); }
        if self.area.height > 1 { out.append("\(Cursor.Up(self.area.height - 1))"); }
        try self.out.write(text: out);
        self.tracker.row = 0;
        self.tracker.column = 0;
        self.previous = null;
        .Ok(())
    }

    /// Draws the last frame again in full.
    mutating func redraw() -> Result[(), IoError] {
        guard let some buffer = self.last.take() else { return .Ok(()) }
        let none: Buffer? = null;
        var out = renderDiff(buffer, none, self.tracker);
        self.previous = .Some(buffer.clone());
        self.last = .Some(buffer);
        self.out.write(text: out)
    }

    /// Picks up a new terminal size. Everything is drawn again next frame.
    mutating func resize() -> Result[(), IoError] {
        let height: Int64? = if self.isFullscreen { null } else { .Some(self.requestedHeight) };
        self.area = currentArea(height);
        var out = String();
        self.tracker.moveTo(0, 0, out);
        out.append("\u{1b}[0m");
        if self.isFullscreen { out.append("\u{1b}[2J"); } else { out.append("\u{1b}[J"); }
        self.previous = null;
        self.last = null;
        self.out.write(text: out)
    }

    deinit {
        var out = String();
        if self.isFullscreen {
            out.append("\u{1b}[0m");
        } else if self.isCleared {
            self.tracker.moveTo(0, 0, out);
            out.append("\u{1b}[0m\u{1b}[J");
        } else {
            self.tracker.moveTo(0, self.area.height - 1, out);
            out.append("\u{1b}[0m\r\n");
        }
        let _ = self.out.write(text: out);
        let _ = self.out.flush();
        restoreTerminal();
    }
}

/// The drawing area for the terminal's current size: all of it, or
/// `height` rows (at most the terminal's height).
func currentArea(height: Int64?) -> Rect {
    var columns: Int64 = 80;
    var rows: Int64 = 24;
    if let some (c, r) = terminalSize() {
        columns = c;
        rows = r;
    }
    if let some h = height { rows = min(h, rows); }
    Rect(x: 0, y: 0, width: columns, height: rows)
}
