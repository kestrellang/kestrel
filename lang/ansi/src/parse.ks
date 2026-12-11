// Finding escape sequences in text: an incremental byte scanner shared by
// `tokens`, `strip` and the `Terminal` writer.

module ansi

/// A run of text or one escape sequence.
@derive(Equatable)
public enum Token {
    /// Printable text, including newlines and other plain control bytes.
    case Text(String)
    /// One whole escape sequence, starting with ESC.
    case Escape(String)
}

/// Splits `text` into runs of plain text and escape sequences.
///
/// Recognizes CSI sequences (`ESC [ … final`), OSC and other string
/// sequences (`ESC ] … BEL` or `ESC ] … ESC \`) and two-byte escapes
/// (`ESC 7`). An unfinished sequence at the end comes back as an `Escape`.
///
/// # Examples
///
/// ```
/// tokens("\u{1b}[1mhi\u{1b}[22m")
/// // [.Escape("\u{1b}[1m"), .Text("hi"), .Escape("\u{1b}[22m")]
/// ```
public func tokens(of text: &StringSlice) -> Array[Token] {
    var result = Array[Token]();
    var scanner = EscapeScanner();
    var run = Array[UInt8]();
    for b in text.bytes {
        match scanner.feed(b) {
            .Text => run.append(b),
            .Partial => {
                if not run.isEmpty {
                    result.append(.Text(utf8(run)));
                    run.clear();
                }
            },
            .Complete => result.append(.Escape(utf8(scanner.take())))
        };
    }
    if not run.isEmpty { result.append(.Text(utf8(run))); }
    if scanner.isInside { result.append(.Escape(utf8(scanner.take()))); }
    result
}

/// `text` with every escape sequence removed.
///
/// # Examples
///
/// ```
/// strip("\(Style.green("ok"))")   // "ok"
/// ```
public func strip(text: &StringSlice) -> String {
    var scanner = EscapeScanner();
    var kept = Array[UInt8]();
    for b in text.bytes {
        if let .Text = scanner.feed(b) { kept.append(b); }
    }
    utf8(kept)
}

/// A run of text and the style it is shown in.
public struct StyledRun: Cloneable {
    public var text: String
    public var style: Style

    /// A deep copy.
    public func clone() -> StyledRun { StyledRun(text: self.text.clone(), style: self.style) }
}

/// Splits text containing SGR escape sequences into runs of text and the
/// style each is shown in, starting from a plain style. Other escape
/// sequences are dropped. This turns already-styled output (from
/// `Styled`, or another program) back into styled values.
///
/// # Examples
///
/// ```
/// styledRuns(of: "a \(Style.bold("b"))")
/// // [StyledRun(text: "a ", style: Style()), StyledRun(text: "b", style: Style.bold)]
/// ```
public func styledRuns(of text: &StringSlice) -> Array[StyledRun] {
    var runs = Array[StyledRun]();
    var style = Style();
    for token in tokens(of: text) {
        match token {
            .Text(t) => {
                // Merge with the previous run when the style didn't change.
                if runs.count > 0 and runs(runs.count - 1).style == style {
                    runs(runs.count - 1).text.append(t);
                } else {
                    runs.append(StyledRun(text: t, style: style));
                }
            },
            .Escape(e) => {
                var bytes = Array[UInt8]();
                bytes.append(contentsOf: e.bytes);
                if isSgr(bytes) {
                    style = style.applying(sgrParams(bytes));
                }
            }
        };
    }
    runs
}

/// The number of terminal columns `text` fills once its escape sequences
/// are removed. Wide characters count 2.
public func visibleWidth(of text: &StringSlice) -> Int64 {
    strip(text).displayWidth
}

/// Bytes that are known to be valid UTF-8 as a `String`. Escape sequences
/// are ASCII, so cutting valid text at them keeps it valid.
func utf8(bytes: &Array[UInt8]) -> String {
    String(fromUtf8Unchecked: bytes.asSlice())
}

// ============================================================================
// SCANNER
// ============================================================================

/// What a byte fed to `EscapeScanner` turned out to be.
enum ScanStep {
    /// A byte of plain text.
    case Text
    /// Part of an escape sequence that isn't finished yet.
    case Partial
    /// The last byte of an escape sequence; `take()` returns it whole.
    case Complete
}

/// Finds escape sequences in a byte stream, one byte at a time, so a
/// sequence split across two writes is still recognized.
struct EscapeScanner {
    /// 0 text, 1 after ESC, 2 in CSI, 3 in a string sequence (OSC, DCS…),
    /// 4 after ESC inside a string sequence.
    var state: Int64
    /// The escape sequence read so far.
    var pending: Array[UInt8]

    init() {
        self.state = 0;
        self.pending = Array[UInt8]();
    }

    /// Whether an escape sequence has started but not finished.
    var isInside: Bool { self.state != 0 }

    /// Classifies the next byte.
    mutating func feed(b: UInt8) -> ScanStep {
        if self.state == 0 {
            if b != 0x1B { return .Text }
            self.state = 1;
            self.pending.append(b);
            return .Partial
        }
        self.pending.append(b);
        if self.state == 1 {
            // '[' starts CSI; ']', 'P', 'X', '^', '_' start string sequences.
            if b == 0x5B { self.state = 2; return .Partial }
            if b == 0x5D or b == 0x50 or b == 0x58 or b == 0x5E or b == 0x5F {
                self.state = 3;
                return .Partial
            }
            return self.finish()
        }
        if self.state == 2 {
            if b >= 0x40 and b <= 0x7E { return self.finish() }
            return .Partial
        }
        if self.state == 3 {
            if b == 0x07 { return self.finish() }
            if b == 0x1B { self.state = 4; }
            return .Partial
        }
        // State 4: the byte after ESC ends the string sequence (ESC \).
        self.finish()
    }

    /// The pending sequence, leaving the scanner in text state.
    mutating func take() -> Array[UInt8] {
        let sequence = self.pending.clone();
        self.pending.clear();
        self.state = 0;
        sequence
    }

    mutating func finish() -> ScanStep {
        self.state = 0;
        .Complete
    }
}
