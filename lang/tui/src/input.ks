// Keyboard input: the events a screen reports, and the parser that turns
// the bytes a terminal sends into them.

module tui

/// A key press.
///
/// Modifier keys held with arrows, Home, End and the like are not reported
/// yet: Shift+Up arrives as `Up`.
@derive(Equatable)
public enum Key: Formattable {
    /// A printable character.
    case Char(std.text.Char)
    /// Ctrl and a letter, reported lowercase: Ctrl+C is `Ctrl('c')`.
    case Ctrl(std.text.Char)
    /// Alt (or Meta) and a character.
    case Alt(std.text.Char)
    case Enter
    case Tab
    /// Shift+Tab.
    case BackTab
    case Backspace
    case Esc
    case Up
    case Down
    case Left
    case Right
    case Home
    case End
    case PageUp
    case PageDown
    case Insert
    case Delete
    /// A function key, F1 to F12.
    case F(Int64)

    /// The key's name, as in `Ctrl+C`, `Alt+x`, `PageUp` or `a`.
    public func format(mutating into writer: some Formatter, options: FormatOptions = FormatOptions.default()) {
        let name = match self {
            .Char(c) => "\(c)",
            .Ctrl(c) => "Ctrl+\(c.uppercased())",
            .Alt(c) => "Alt+\(c)",
            .Enter => "Enter",
            .Tab => "Tab",
            .BackTab => "Shift+Tab",
            .Backspace => "Backspace",
            .Esc => "Esc",
            .Up => "Up",
            .Down => "Down",
            .Left => "Left",
            .Right => "Right",
            .Home => "Home",
            .End => "End",
            .PageUp => "PageUp",
            .PageDown => "PageDown",
            .Insert => "Insert",
            .Delete => "Delete",
            .F(n) => "F\(n)"
        };
        writer.append(name);
    }
}

/// Something that happened at the terminal.
@derive(Equatable)
public enum Event: Formattable {
    /// A key was pressed.
    case Key(tui.Key)
    /// Text was pasted. Needs a terminal with bracketed paste, which the
    /// screen turns on.
    case Paste(String)
    /// The terminal changed size.
    case Resize(width: Int64, height: Int64)

    /// A short description, as in `key Ctrl+C` or `resize 80x24`.
    public func format(mutating into writer: some Formatter, options: FormatOptions = FormatOptions.default()) {
        let text = match self {
            .Key(k) => "key \(k)",
            .Paste(s) => "paste \"\(s)\"",
            .Resize(width: w, height: h) => "resize \(w)x\(h)"
        };
        writer.append(text);
    }
}

// ============================================================================
// PARSING
// ============================================================================

/// Turns terminal input bytes into events. Bytes that might begin a longer
/// sequence are kept until more arrive or `flush` gives up on them.
struct InputParser {
    var pending: Array[UInt8]

    init() {
        self.pending = Array[UInt8]();
    }

    /// Whether bytes are waiting for the rest of a sequence.
    var isWaiting: Bool { not self.pending.isEmpty }

    /// Adds `bytes` and returns every event now complete.
    mutating func feed(bytes: &Array[UInt8]) -> Array[Event] {
        self.pending.append(contentsOf: bytes.asSlice());
        self.drain(final: false)
    }

    /// Reports whatever is held as-is: a lone ESC is the Esc key, and an
    /// unfinished sequence becomes its separate keys.
    mutating func flush() -> Array[Event] {
        self.drain(final: true)
    }

    mutating func drain(final final: Bool) -> Array[Event] {
        var events = Array[Event]();
        var i: Int64 = 0;
        while i < self.pending.count {
            let step = parseOne(self.pending, i, final);
            if step.length == 0 { break; }
            if let some e = step.event { events.append(e); }
            i = i + step.length;
        }
        var rest = Array[UInt8]();
        for j in i..<self.pending.count { rest.append(self.pending(j)); }
        self.pending = rest;
        events
    }
}

/// One parse step: the bytes consumed (0 when more input is needed) and
/// the event they made, if any.
struct ParseStep {
    var length: Int64
    var event: Event?
}

func step(length: Int64, key: Key) -> ParseStep {
    ParseStep(length: length, event: .Some(Event.Key(key)))
}

func skip(length: Int64) -> ParseStep {
    ParseStep(length: length, event: null)
}

/// Parses the event starting at `bytes(i)`. Unless `final`, an incomplete
/// sequence asks for more input by consuming nothing.
func parseOne(bytes: &Array[UInt8], i: Int64, final: Bool) -> ParseStep {
    let b = bytes(i);
    if b == 0x1b { return parseEscape(bytes, i, final) }
    if b == 0x0d or b == 0x0a { return step(1, .Enter) }
    if b == 0x09 { return step(1, .Tab) }
    if b == 0x7f or b == 0x08 { return step(1, .Backspace) }
    if b == 0 { return step(1, .Ctrl(' ')) }
    if b < 0x20 { return step(1, .Ctrl(asciiChar(b + 0x60))) }
    parseUtf8(bytes, i, final)
}

/// ESC alone, ESC + key (Alt), CSI (`ESC [`) or SS3 (`ESC O`).
func parseEscape(bytes: &Array[UInt8], i: Int64, final: Bool) -> ParseStep {
    if i + 1 >= bytes.count {
        if final { return step(1, .Esc) }
        return skip(0)
    }
    let next = bytes(i + 1);
    if next == 0x5b { return parseCsi(bytes, i, final) }
    if next == 0x4f {
        if i + 2 >= bytes.count {
            if final { return step(2, .Alt('O')) }
            return skip(0)
        }
        return match ss3Key(bytes(i + 2)) {
            some k => step(3, k),
            null => skip(3)
        }
    }
    if next == 0x1b { return step(1, .Esc) }
    // Alt + whatever key follows.
    let inner = parseOne(bytes, i + 1, final);
    if inner.length == 0 { return skip(0) }
    match inner.event {
        some .Key(.Char(c)) => step(1 + inner.length, .Alt(c)),
        some .Key(.Ctrl(c)) => step(1 + inner.length, .Alt(c)),
        _ => step(1, .Esc)
    }
}

/// `ESC [ params final`. Bracketed paste (`ESC [ 200 ~`) runs to `ESC [ 201 ~`.
func parseCsi(bytes: &Array[UInt8], i: Int64, final: Bool) -> ParseStep {
    var j = i + 2;
    var param: Int64 = 0;
    var first: Int64 = -1;
    while j < bytes.count {
        let b = bytes(j);
        if b >= 0x40 and b <= 0x7e {
            if first < 0 { first = param; }
            let length = j - i + 1;
            if b == 0x7e and first == 200 { return parsePaste(bytes, i + length, i, final) }
            return match csiKey(b, first) {
                some k => step(length, k),
                null => skip(length)
            }
        }
        if b >= 0x30 and b <= 0x39 {
            param = param * 10 + Int64(from: b - 0x30);
        } else if b == 0x3b {
            if first < 0 { first = param; }
            param = 0;
        } else if b < 0x20 or b > 0x3f {
            // Not a CSI byte: drop what came before it.
            return skip(j - i)
        }
        j = j + 1;
    }
    if final { return skip(j - i) }
    skip(0)
}

/// The text between a paste's start (ending at `start`) and `ESC [ 201 ~`.
func parsePaste(bytes: &Array[UInt8], start: Int64, open: Int64, final: Bool) -> ParseStep {
    var j = start;
    while j + 5 < bytes.count {
        if bytes(j) == 0x1b and bytes(j + 1) == 0x5b and bytes(j + 2) == 0x32 and bytes(j + 3) == 0x30 and bytes(j + 4) == 0x31 and bytes(j + 5) == 0x7e {
            var text = Array[UInt8]();
            for k in start..<j { text.append(bytes(k)); }
            return ParseStep(length: j + 6 - open, event: .Some(Event.Paste(String(fromUtf8Lossy: text.asSlice()))))
        }
        j = j + 1;
    }
    if final {
        var text = Array[UInt8]();
        for k in start..<bytes.count { text.append(bytes(k)); }
        return ParseStep(length: bytes.count - open, event: .Some(Event.Paste(String(fromUtf8Lossy: text.asSlice()))))
    }
    skip(0)
}

/// The key for a CSI final byte and its first parameter.
func csiKey(final: UInt8, param: Int64) -> Key? {
    if final == 0x41 { return .Some(Key.Up) }
    if final == 0x42 { return .Some(Key.Down) }
    if final == 0x43 { return .Some(Key.Right) }
    if final == 0x44 { return .Some(Key.Left) }
    if final == 0x48 { return .Some(Key.Home) }
    if final == 0x46 { return .Some(Key.End) }
    if final == 0x5a { return .Some(Key.BackTab) }
    if final == 0x50 { return .Some(Key.F(1)) }
    if final == 0x51 { return .Some(Key.F(2)) }
    if final == 0x52 { return .Some(Key.F(3)) }
    if final == 0x53 { return .Some(Key.F(4)) }
    if final != 0x7e { return null }
    match param {
        1 => .Some(Key.Home),
        7 => .Some(Key.Home),
        2 => .Some(Key.Insert),
        3 => .Some(Key.Delete),
        4 => .Some(Key.End),
        8 => .Some(Key.End),
        5 => .Some(Key.PageUp),
        6 => .Some(Key.PageDown),
        11 => .Some(Key.F(1)),
        12 => .Some(Key.F(2)),
        13 => .Some(Key.F(3)),
        14 => .Some(Key.F(4)),
        15 => .Some(Key.F(5)),
        17 => .Some(Key.F(6)),
        18 => .Some(Key.F(7)),
        19 => .Some(Key.F(8)),
        20 => .Some(Key.F(9)),
        21 => .Some(Key.F(10)),
        23 => .Some(Key.F(11)),
        24 => .Some(Key.F(12)),
        _ => null
    }
}

/// The key for `ESC O x`, sent by some terminals for arrows and F1–F4.
func ss3Key(b: UInt8) -> Key? {
    if b == 0x50 or b == 0x51 or b == 0x52 or b == 0x53 { return .Some(Key.F(Int64(from: b - 0x4f))) }
    csiKey(b, 0)
}

/// One UTF-8 character. Invalid bytes are skipped one at a time.
func parseUtf8(bytes: &Array[UInt8], i: Int64, final: Bool) -> ParseStep {
    let b = bytes(i);
    var length: Int64 = 1;
    var value: UInt32 = UInt32(from: b);
    if b >= 0xf0 { length = 4; value = UInt32(from: b & 0x07); }
    else if b >= 0xe0 { length = 3; value = UInt32(from: b & 0x0f); }
    else if b >= 0xc0 { length = 2; value = UInt32(from: b & 0x1f); }
    else if b >= 0x80 { return skip(1) }
    if i + length > bytes.count {
        if final { return skip(bytes.count - i) }
        return skip(0)
    }
    for k in 1..<length {
        let c = bytes(i + k);
        if c & 0xc0 != 0x80 { return skip(k) }
        value = (value << 6) | UInt32(from: c & 0x3f);
    }
    match Char(value) {
        some c => step(length, .Char(c)),
        null => skip(length)
    }
}

func asciiChar(b: UInt8) -> Char {
    Char(unchecked: UInt32(from: b))
}
