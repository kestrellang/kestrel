// TextInput: a one-line text field with the usual editing keys.

module tui

import ansi.(Style)

/// The contents of a `TextInput` and where the cursor is in it. The
/// application keeps it and feeds it events with `handle`.
///
/// Keys: printable characters insert; Backspace and Delete remove; Left,
/// Right, Home and End (or Ctrl+A, Ctrl+E) move; Ctrl+U clears before the
/// cursor, Ctrl+K after it, Ctrl+W removes the word before it. Pasted text
/// is inserted with line breaks turned into spaces.
public struct TextInputState {
    /// The text as graphemes, so the cursor never splits a character.
    var graphemes: Array[String]
    /// The cursor, as a grapheme index: 0 is before the first.
    public var cursor: Int64
    /// The first column shown, when the text is wider than the field.
    var offset: Int64
    /// Where the terminal cursor belongs after the last render, for
    /// `Frame.setCursor`.
    public var cursorPosition: (Int64, Int64)?

    /// @name Empty
    public init() {
        self.graphemes = Array[String]();
        self.cursor = 0;
        self.offset = 0;
        self.cursorPosition = null;
    }

    /// @name Text
    /// Holding `text`, with the cursor at its end.
    public init(text text: String) {
        self.init();
        self.insert(text);
    }

    /// The text.
    public var text: String {
        var s = String();
        for g in self.graphemes { s.append(g); }
        s
    }

    /// Whether the text is empty.
    public var isEmpty: Bool { self.graphemes.isEmpty }

    /// Inserts `text` at the cursor and moves past it.
    public mutating func insert(text: String) {
        for g in text.graphemes {
            var s = String();
            for c in g.chars { s.append(char: c); }
            self.graphemes.insert(s, at: self.cursor);
            self.cursor = self.cursor + 1;
        }
    }

    /// Empties the field.
    public mutating func clear() {
        self.graphemes = Array[String]();
        self.cursor = 0;
        self.offset = 0;
    }

    /// Applies an editing key or a paste. Returns whether the event was
    /// used; Enter, Esc, Tab and arrows other than Left and Right aren't.
    public mutating func handle(event: &Event) -> Bool {
        match event {
            .Paste(text) => {
                var flat = String();
                for c in text.chars {
                    if c == '\n' or c == '\r' { flat.append(" "); } else { flat.append(char: c); }
                }
                self.insert(flat);
                true
            },
            .Key(key) => self.handleKey(key),
            _ => false
        }
    }

    mutating func handleKey(key: &Key) -> Bool {
        match key {
            .Char(c) => {
                var s = String();
                s.append(char: c);
                self.insert(s);
            },
            .Backspace => self.removeBefore(1),
            .Delete => {
                if self.cursor < self.graphemes.count { let _ = self.graphemes.remove(at: self.cursor); }
            },
            .Left => { if self.cursor > 0 { self.cursor = self.cursor - 1; } },
            .Right => { if self.cursor < self.graphemes.count { self.cursor = self.cursor + 1; } },
            .Home => self.cursor = 0,
            .End => self.cursor = self.graphemes.count,
            .Ctrl(c) => {
                if c == 'a' { self.cursor = 0; }
                else if c == 'e' { self.cursor = self.graphemes.count; }
                else if c == 'u' { self.removeBefore(self.cursor); }
                else if c == 'k' { while self.graphemes.count > self.cursor { let _ = self.graphemes.popLast(); } }
                else if c == 'w' { self.removeWordBefore(); }
                else if c == 'h' { self.removeBefore(1); }
                else { return false }
            },
            _ => return false
        };
        true
    }

    /// Removes up to `n` graphemes before the cursor.
    mutating func removeBefore(n: Int64) {
        var k = min(n, self.cursor);
        while k > 0 {
            self.cursor = self.cursor - 1;
            let _ = self.graphemes.remove(at: self.cursor);
            k = k - 1;
        }
    }

    /// Removes the spaces, then the word, before the cursor.
    mutating func removeWordBefore() {
        var n: Int64 = 0;
        while self.cursor - n > 0 and self.graphemes(self.cursor - n - 1) == " " { n = n + 1; }
        while self.cursor - n > 0 and self.graphemes(self.cursor - n - 1) != " " { n = n + 1; }
        self.removeBefore(n);
    }

    /// Display columns from the start of the text to grapheme `index`.
    func columns(to index: Int64) -> Int64 {
        var w: Int64 = 0;
        for i in 0..<index { w = w + self.graphemes(i).displayWidth; }
        w
    }
}

/// A one-line text field. Text wider than the field scrolls to keep the
/// cursor in view. After rendering, put the terminal cursor at
/// `state.cursorPosition`.
///
/// # Examples
///
/// ```
/// var name = TextInputState();
/// // each frame:
/// frame.render(TextInput().placeholder("your name"), in: row, state: name);
/// if let some (x, y) = name.cursorPosition { frame.setCursor(column: x, row: y); }
/// // on input:
/// name.handle(event);
/// ```
public struct TextInput: StatefulWidget, Cloneable {
    type State = TextInputState

    public var style: Style
    /// Shown, dimmed, while the field is empty.
    public var placeholderText: Line?
    /// Drawn in place of each character, for passwords.
    public var mask: String?
    public var block: Block?

    /// @name Default
    public init() {
        self.style = Style();
        self.placeholderText = null;
        self.mask = null;
        self.block = null;
    }

    public func clone() -> TextInput {
        var t = TextInput();
        t.style = self.style;
        t.placeholderText = match self.placeholderText { some l => .Some(l.clone()), null => null };
        t.mask = match self.mask { some m => .Some(m.clone()), null => null };
        t.block = match self.block { some b => .Some(b.clone()), null => null };
        t
    }

    /// Showing `text` while empty.
    public consuming func placeholder(text: Line) -> TextInput {
        var t = self;
        t.placeholderText = .Some(text.styled(with: Style.dim));
        t
    }

    /// Showing `symbol` for each character.
    public consuming func masked(symbol: String) -> TextInput {
        var t = self;
        t.mask = .Some(symbol);
        t
    }

    /// With `style` over the field.
    public consuming func styled(style: Style) -> TextInput {
        var t = self;
        t.style = style;
        t
    }

    /// Drawn inside `block`.
    public consuming func inside(block: Block) -> TextInput {
        var t = self;
        t.block = .Some(block);
        t
    }

    public func render(in area: Rect, mutating into buffer: Buffer, mutating state state: TextInputState) {
        buffer.setStyle(area: area, style: self.style);
        let inner = renderBlock(self.block, area, buffer);
        state.cursorPosition = null;
        if inner.isEmpty { return }
        let y = inner.y;
        if state.isEmpty {
            if let some p = self.placeholderText { buffer.write(line: p, area: inner, row: y); }
            state.offset = 0;
            state.cursorPosition = .Some((inner.x, y));
            return;
        }
        // Scroll so the cursor (and one cell after it) stays in view.
        let cursorColumn = self.width(state, state.cursor);
        if cursorColumn < state.offset { state.offset = cursorColumn; }
        if cursorColumn - state.offset >= inner.width { state.offset = cursorColumn - inner.width + 1; }
        var column: Int64 = 0;
        for i in 0..<state.graphemes.count {
            let symbol = match self.mask { some m => m.clone(), null => state.graphemes(i).clone() };
            let w = symbol.displayWidth;
            let x = inner.x + column - state.offset;
            column = column + w;
            if x < inner.x { continue; }
            if x + w > inner.right { break; }
            buffer.write(text: symbol, column: x, row: y, width: w, style: Style());
        }
        state.cursorPosition = .Some((inner.x + cursorColumn - state.offset, y));
    }

    /// Display columns from the start of the shown text to grapheme `index`.
    func width(state: &TextInputState, index: Int64) -> Int64 {
        guard let some m = self.mask else { return state.columns(to: index) }
        index * m.displayWidth
    }
}
