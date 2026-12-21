/// YAML 1.2 parser for the core schema.
///
/// Reads block mappings and sequences, flow collections, plain, quoted
/// and block (`|`, `>`) scalars, anchors and aliases, comments, and
/// `---` / `...` document markers. Plain scalars resolve by the core
/// schema: `null`, `~` and empty are `.Null`; `true` / `false` are
/// booleans; decimal, `0o` octal and `0x` hex numbers are integers; and
/// decimals, exponents, `.inf` and `.nan` are floats. Quoted scalars are
/// always strings.
///
/// Explicit `? key` entries are read when the key is a scalar.
///
/// Not supported, each with an error naming it: collections or aliases
/// as keys, `?` inside flow mappings, and tags other than the core `!!str`,
/// `!!int`, `!!float`, `!!bool`, `!!null`, `!!seq` and `!!map`. `!!str`
/// keeps a plain scalar as a string; the others change nothing. `<<`
/// merge keys (a YAML 1.1 feature) are ordinary keys.

module quill.yaml.parser

import quill.value.(Value)
import quill.object.(Object)
import quill.error.(SyntaxError)
import quill.cursor.(TextCursor, isDigit, hexDigitValue)

// ============================================================================
// ENTRY POINTS
// ============================================================================

/// Parses a YAML stream holding at most one document. An empty stream is
/// `.Null`.
///
/// # Errors
///
/// Throws `SyntaxError` for malformed YAML, an unsupported feature, or a
/// second document.
public func parseYaml(source: String) -> Value throws SyntaxError {
    var parser = YamlParser(source);
    let documents = try parser.parseStream();
    if documents.count > 1 {
        throw parser.cursor.error("expected one document, found \(documents.count); use parseYamlDocuments", at: parser.secondDocument)
    }
    documents.first ?? Value.Null
}

/// Parses every document in a YAML stream, in order.
public func parseYamlDocuments(source: String) -> [Value] throws SyntaxError {
    var parser = YamlParser(source);
    parser.parseStream()
}

// ============================================================================
// PARSER
// ============================================================================

/// A scalar as written: its text, and whether it was quoted (quoted
/// scalars are never resolved to another type).
struct Scalar {
    var text: String
    var quoted: Bool
}

/// A block mapping key. An explicit `? key` may have no `:` value.
struct Key {
    var text: String
    var hasValue: Bool
    /// `? key`, whose `: value` may hold a compact collection, as after `- `.
    var explicit: Bool
}

/// A flow node and, when it was a scalar, its text for use as a key.
struct FlowNode {
    var value: Value
    var key: String?
}

/// An anchor and tag written before a node.
struct Properties {
    var anchor: String?
    /// `!!str`: keep a plain scalar as a string.
    var forceString: Bool
}

struct YamlParser {
    var cursor: TextCursor
    /// Values recorded by `&name`, for `*name`.
    var anchors: Object
    var depth: Int64
    /// Values copied in by aliases so far.
    var aliasValues: Int64
    /// Where the second document starts, for `parseYaml`'s error.
    var secondDocument: Int64

    /// Deepest collection nesting accepted, so hostile input can't exhaust the stack.
    static var maxDepth: Int64 { 512 }

    /// Most values aliases may copy in, so a few nested aliases can't
    /// expand into billions of values.
    static var maxAliasValues: Int64 { 1_000_000 }

    init(source: String) {
        self.cursor = TextCursor(source);
        self.anchors = Object();
        self.depth = 0;
        self.aliasValues = 0;
        self.secondDocument = 0;
    }

    // ------------------------------------------------------------------------
    // Documents
    // ------------------------------------------------------------------------

    mutating func parseStream() -> [Value] throws SyntaxError {
        let _ = self.cursor.eat(literal: "\u{FEFF}");
        var documents: [Value] = [];
        try self.skipBlankLines();
        while not self.cursor.atEnd {
            if documents.count == 1 { self.secondDocument = self.cursor.pos; }
            var directives = false;
            while self.cursor.peek() == .Some('%') {
                self.skipRestOfLine();
                try self.skipBlankLines();
                directives = true;
            }
            let explicit = self.atMarker("---");
            if directives and not explicit {
                throw self.cursor.error("expected '---' after directives")
            }
            if explicit { self.cursor.advance(by: 3); }
            documents.append(try self.parseRoot());
            try self.skipBlankLines();
            if self.atMarker("...") {
                self.cursor.advance(by: 3);
                try self.finishLine();
                try self.skipBlankLines();
            } else if not self.cursor.atEnd and not self.atMarker("---") {
                throw self.cursor.error("unexpected content after the document")
            }
        }
        documents
    }

    /// The node after `---` (on its line or the next), or at the start of
    /// an implicit document.
    mutating func parseRoot() -> Value throws SyntaxError {
        self.skipSpaces();
        if not self.atLineEnd() {
            return self.parseBlockNode(-1, false)
        }
        try self.finishLine();
        if try self.nextNodeOnNewLine(-1, false) {
            return self.parseBlockNode(-1, false)
        }
        Value.Null
    }

    // ------------------------------------------------------------------------
    // Block nodes
    //
    // A block node starts at its first character and ends at the start of
    // the line after it, with the rest of its last line consumed.
    // `parentIndent` is the column of the collection that holds it.
    // ------------------------------------------------------------------------

    /// A node with optional properties. `inline` is set when the node
    /// follows `key:` on the same line, where a block collection can't
    /// start.
    mutating func parseBlockNode(parentIndent: Int64, inline: Bool) -> Value throws SyntaxError {
        let props = try self.parseProperties();
        let value = if not self.atLineEnd() {
            try self.parseBareNode(parentIndent, inline, props.forceString)
        } else {
            // Properties alone on their line: the node is on the next lines.
            try self.finishLine();
            if try self.nextNodeOnNewLine(parentIndent, false) {
                try self.parseBareNode(parentIndent, false, props.forceString)
            } else {
                emptyNode(props.forceString)
            }
        };
        self.record(props, value);
        value
    }

    mutating func parseBareNode(parentIndent: Int64, inline: Bool, forceString: Bool) -> Value throws SyntaxError {
        let column = self.column();
        let start = self.cursor.pos;
        let b = self.cursor.peek() ?? 0;
        if b == '-' and isBlankOrEnd(self.cursor.peek(at: 1)) {
            if inline {
                throw self.cursor.error("a block sequence can't start on the same line as its key")
            }
            return self.parseBlockSequence(column)
        }
        if b == '|' or b == '>' {
            return .Ok(Value.Str(try self.parseBlockScalar(parentIndent)))
        }
        if b == '?' and isBlankOrEnd(self.cursor.peek(at: 1)) {
            if inline {
                throw self.cursor.error("mapping values are not allowed here")
            }
            let key = try self.parseExplicitKey(column);
            return self.parseBlockMapping(column, key, start)
        }
        if b == '[' or b == '{' or b == '*' {
            let value = if b == '*' { try self.parseAlias() } else { try self.parseFlowCollection() };
            self.skipSpaces();
            if self.isMappingColon() {
                throw self.cursor.error("only scalars can be mapping keys", at: start)
            }
            try self.finishLine();
            return .Ok(value)
        }
        let scalar = try self.parseScalar(false);
        self.skipSpaces();
        if self.isMappingColon() {
            if inline {
                throw self.cursor.error("mapping values are not allowed here")
            }
            return self.parseBlockMapping(column, Key(text: scalar.text, hasValue: true, explicit: false), start)
        }
        if scalar.quoted {
            try self.finishLine();
            return .Ok(Value.Str(scalar.text))
        }
        let text = try self.continuePlain(scalar.text, parentIndent);
        resolveScalar(text, forceString)
    }

    /// A block mapping whose first key, `firstKey`, has been read; its
    /// `:` is next when it has a value.
    mutating func parseBlockMapping(column: Int64, firstKey: Key, firstKeyStart: Int64) -> Value throws SyntaxError {
        try self.enter();
        var obj = Object();
        var key = firstKey;
        var keyStart = firstKeyStart;
        loop {
            let value = if key.hasValue {
                self.cursor.advance();
                try self.parseMappingValue(column, key.explicit)
            } else {
                Value.Null
            };
            if obj.contains(key.text) {
                throw self.cursor.error("duplicate key '\(key.text)'", at: keyStart)
            }
            let _ = obj.insert(key.text, value);
            guard let some indent = try self.nextLineIndent() else { break; }
            if indent < column { break; }
            self.cursor.advance(by: indent);
            if indent > column {
                throw self.cursor.error("bad indentation of a mapping entry")
            }
            keyStart = self.cursor.pos;
            key = try self.parseKey(column);
        }
        self.depth = self.depth - 1;
        Value.Obj(obj)
    }

    /// The value after `key:`: on the same line, on the lines below (a
    /// sequence may sit at the key's own column), or empty. `compact`
    /// lets a collection start on the same line.
    mutating func parseMappingValue(column: Int64, compact: Bool) -> Value throws SyntaxError {
        self.skipSpaces();
        if not self.atLineEnd() {
            return self.parseBlockNode(column, not compact)
        }
        try self.finishLine();
        if try self.nextNodeOnNewLine(column, true) {
            return self.parseBlockNode(column, false)
        }
        Value.Null
    }

    /// A key at the start of a mapping entry, up to its `:`.
    mutating func parseKey(column: Int64) -> Key throws SyntaxError {
        let b = self.cursor.peek() ?? 0;
        if b == '?' and isBlankOrEnd(self.cursor.peek(at: 1)) {
            return self.parseExplicitKey(column)
        }
        if b == '-' and isBlankOrEnd(self.cursor.peek(at: 1)) {
            throw self.cursor.error("expected a mapping key, found a sequence entry")
        }
        let scalar = try self.parseScalar(false);
        self.skipSpaces();
        if not self.isMappingColon() {
            throw self.cursor.error("expected ':' after a mapping key")
        }
        Key(text: scalar.text, hasValue: true, explicit: false)
    }

    /// `? key` (a scalar, on this line or indented below), then an
    /// optional `:` line at the same column for its value.
    mutating func parseExplicitKey(column: Int64) -> Key throws SyntaxError {
        self.cursor.advance();
        self.skipSpaces();
        var empty = false;
        if self.atLineEnd() {
            try self.finishLine();
            empty = not (try self.nextNodeOnNewLine(column, false));
        }
        let text = if empty {
            String()
        } else {
            let keyStart = self.cursor.pos;
            let b = self.cursor.peek() ?? 0;
            if b == '[' or b == '{' or b == '*' or b == '|' or b == '>' or b == '&' or b == '!' or (b == '-' and isBlankOrEnd(self.cursor.peek(at: 1))) {
                throw self.cursor.error("only scalars can be mapping keys", at: keyStart)
            }
            let scalar = try self.parseScalar(false);
            self.skipSpaces();
            if self.isMappingColon() {
                throw self.cursor.error("only scalars can be mapping keys", at: keyStart)
            }
            if scalar.quoted {
                try self.finishLine();
                scalar.text
            } else {
                try self.continuePlain(scalar.text, column)
            }
        };
        guard let some indent = try self.nextLineIndent() else { return .Ok(Key(text: text, hasValue: false, explicit: true)) }
        if indent != column or self.cursor.peek(at: indent) != .Some(':') or not isBlankOrEnd(self.cursor.peek(at: indent + 1)) {
            return .Ok(Key(text: text, hasValue: false, explicit: true))
        }
        self.cursor.advance(by: indent);
        Key(text: text, hasValue: true, explicit: true)
    }

    /// A block sequence; the cursor is on its first `-`.
    mutating func parseBlockSequence(column: Int64) -> Value throws SyntaxError {
        try self.enter();
        var items: [Value] = [];
        loop {
            self.cursor.advance();
            self.skipSpaces();
            let item = if not self.atLineEnd() {
                try self.parseBlockNode(column, false)
            } else {
                try self.finishLine();
                if try self.nextNodeOnNewLine(column, false) {
                    try self.parseBlockNode(column, false)
                } else {
                    Value.Null
                }
            };
            items.append(item);
            guard let some indent = try self.nextLineIndent() else { break; }
            if indent < column { break; }
            let entry = self.cursor.peek(at: indent) == .Some('-') and isBlankOrEnd(self.cursor.peek(at: indent + 1));
            // At the same column, anything but `-` is the next key of the
            // mapping this sequence is a value of.
            if indent == column and not entry { break; }
            self.cursor.advance(by: indent);
            if indent > column {
                throw self.cursor.error("bad indentation of a sequence entry")
            }
        }
        self.depth = self.depth - 1;
        Value.Arr(items)
    }

    // ------------------------------------------------------------------------
    // Scalars
    // ------------------------------------------------------------------------

    /// A quoted scalar, or one line of a plain one.
    mutating func parseScalar(flow: Bool) -> Scalar throws SyntaxError {
        let b = self.cursor.peek() ?? 0;
        if b == '"' {
            return .Ok(Scalar(text: try self.parseDoubleQuoted(), quoted: true))
        }
        if b == '\'' {
            return .Ok(Scalar(text: try self.parseSingleQuoted(), quoted: true))
        }
        if not self.canStartPlain(flow) {
            throw self.unexpectedCharacter()
        }
        Scalar(text: self.scanPlainLine(flow), quoted: false)
    }

    /// Plain scalars can't start with an indicator, except `-`, `?` and
    /// `:` followed by a non-space.
    func canStartPlain(flow: Bool) -> Bool {
        guard let some b = self.cursor.peek() else { return false; }
        if b == '-' or b == '?' or b == ':' {
            let next = self.cursor.peek(at: 1);
            return not isBlankOrEnd(next) and not (flow and isFlowIndicator(next ?? 0))
        }
        not isBreak(b) and b != ' ' and b != '\t' and not isFlowIndicator(b) and b != '#' and b != '&' and b != '*' and b != '!' and b != '|' and b != '>' and b != '\'' and b != '"' and b != '%' and b != '@' and b != '`'
    }

    func unexpectedCharacter() -> SyntaxError {
        match self.cursor.peek() {
            null => self.cursor.error("unexpected end of input"),
            some b => if isBreak(b) {
                self.cursor.error("unexpected end of line")
            } else {
                var copy = self.cursor;
                let c = copy.nextChar() ?? ' ';
                self.cursor.error("unexpected character '\(c)'")
            }
        }
    }

    /// Reads plain text up to the line end, a ` #` comment, or `: `
    /// (and in flow context `,[]{}`), dropping trailing spaces.
    mutating func scanPlainLine(flow: Bool) -> String {
        let start = self.cursor.pos;
        var end = start;
        while let some b = self.cursor.peek() {
            if isBreak(b) { break; }
            if b == ':' {
                let next = self.cursor.peek(at: 1);
                if isBlankOrEnd(next) or (flow and isFlowIndicator(next ?? 0)) { break; }
            }
            if b == '#' and self.cursor.pos > start and isSpace(self.cursor.source.bytes(self.cursor.pos - 1)) { break; }
            if flow and isFlowIndicator(b) { break; }
            self.cursor.advance();
            if not isSpace(b) { end = self.cursor.pos; }
        }
        self.cursor.pos = end;
        self.cursor.text(from: start)
    }

    /// Folds the lines that continue a plain scalar (those indented past
    /// `parentIndent`) into `first`, then finishes the last line.
    mutating func continuePlain(first: String, parentIndent: Int64) -> String throws SyntaxError {
        var text = first;
        while self.cursor.peek().map { isBreak(it) } ?? false {
            let save = self.cursor.pos;
            let _ = self.eatBreak();
            var blankLines: Int64 = 0;
            loop {
                let lineStart = self.cursor.pos;
                self.skipSpaces();
                if not self.eatBreak() {
                    self.cursor.pos = lineStart;
                    break;
                }
                blankLines += 1;
            }
            let indent = self.spacesAhead();
            let next = self.cursor.peek(at: indent);
            if indent <= parentIndent or next == .Some('#') or next == null or self.atMarker("---") or self.atMarker("...") {
                self.cursor.pos = save;
                break;
            }
            self.cursor.advance(by: indent);
            self.skipSpaces();
            if blankLines == 0 {
                text.append(" ")
            } else {
                for _ in 0..<blankLines { text.append("\n") }
            }
            text.append(self.scanPlainLine(false));
            self.skipSpaces();
            if self.isMappingColon() {
                throw self.cursor.error("mapping values are not allowed here")
            }
        }
        try self.finishLine();
        text
    }

    /// `"..."`, with escapes and line folding.
    mutating func parseDoubleQuoted() -> String throws SyntaxError {
        let open = self.cursor.pos;
        self.cursor.advance();
        var result = String();
        loop {
            self.appendRun(result, { it != '"' and it != '\\' });
            guard let some b = self.cursor.peek() else {
                throw self.cursor.error("unterminated double-quoted string", at: open)
            }
            self.cursor.advance();
            if b == '"' { return .Ok(result) }
            if b != '\\' {
                // `appendRun` stopped at a line break.
                self.cursor.pos = self.cursor.pos - 1;
                self.foldLines(result);
                continue
            }
            if self.eatBreak() {
                // An escaped line break joins the lines with nothing between.
                self.skipSpaces();
                continue
            }
            result.append(char: try self.parseEscape());
        }
    }

    /// `'...'`, where `''` is one quote, with line folding.
    mutating func parseSingleQuoted() -> String throws SyntaxError {
        let open = self.cursor.pos;
        self.cursor.advance();
        var result = String();
        loop {
            self.appendRun(result, { it != '\'' });
            guard let some b = self.cursor.peek() else {
                throw self.cursor.error("unterminated single-quoted string", at: open)
            }
            if isBreak(b) {
                self.foldLines(result);
                continue
            }
            self.cursor.advance();
            if not self.cursor.eat('\'') { return .Ok(result) }
            result.append("'")
        }
    }

    /// Appends text up to a byte `keep` rejects or a line break. Spaces
    /// before a line break are dropped, as YAML folding requires.
    mutating func appendRun(mutating result: String, keep: (UInt8) -> Bool) {
        let start = self.cursor.pos;
        let _ = self.cursor.skip(while: { keep(it) and not isBreak(it) });
        var end = self.cursor.pos;
        if self.cursor.peek().map { isBreak(it) } ?? false {
            while end > start and isSpace(self.cursor.source.bytes(end - 1)) { end -= 1; }
        }
        result.append(self.cursor.source.bytes.substring(start..<end))
    }

    /// At a line break inside a quoted scalar: one break becomes a space,
    /// and each blank line after it a `\n`.
    mutating func foldLines(mutating result: String) {
        let _ = self.eatBreak();
        var blankLines: Int64 = 0;
        loop {
            self.skipSpaces();
            if not self.eatBreak() { break; }
            blankLines += 1;
        }
        if blankLines == 0 {
            result.append(" ")
        } else {
            for _ in 0..<blankLines { result.append("\n") }
        }
    }

    /// The character after `\` in a double-quoted scalar.
    mutating func parseEscape() -> Char throws SyntaxError {
        let start = self.cursor.pos - 1;
        guard let some b = self.cursor.peek() else {
            throw self.cursor.error("unterminated double-quoted string")
        }
        self.cursor.advance();
        let code: UInt32 = match b {
            '0' => 0,
            'a' => 7,
            'b' => 8,
            't' => 9,
            '\t' => 9,
            'n' => 10,
            'v' => 11,
            'f' => 12,
            'r' => 13,
            'e' => 27,
            ' ' => 32,
            '"' => 34,
            '/' => 47,
            '\\' => 92,
            'N' => 0x85,
            '_' => 0xA0,
            'L' => 0x2028,
            'P' => 0x2029,
            'x' => try self.parseHexEscape(2, start),
            'u' => try self.parseHexEscape(4, start),
            'U' => try self.parseHexEscape(8, start),
            _ => throw self.cursor.error("invalid escape", at: start)
        };
        guard let some c = Char(code) else {
            throw self.cursor.error("escape is not a valid character", at: start)
        }
        c
    }

    mutating func parseHexEscape(digits: Int64, start: Int64) -> UInt32 throws SyntaxError {
        var value: Int64 = 0;
        for _ in 0..<digits {
            guard let some digit = hexDigitValue(self.cursor.peek() ?? 0) else {
                throw self.cursor.error("invalid escape", at: start)
            }
            value = value * 16 + digit;
            self.cursor.advance();
        }
        guard let some code = UInt32(exactly: value) else {
            throw self.cursor.error("escape is not a valid character", at: start)
        }
        code
    }

    /// `|` (literal) or `>` (folded), with optional chomping (`-`, `+`)
    /// and indentation (`1`-`9`) indicators.
    mutating func parseBlockScalar(parentIndent: Int64) -> String throws SyntaxError {
        let folded = self.cursor.peek() == .Some('>');
        self.cursor.advance();
        var chomp: Int64 = 0;
        var explicitIndent: Int64 = 0;
        for _ in 0..<2 {
            guard let some b = self.cursor.peek() else { break; }
            if b == '-' and chomp == 0 {
                chomp = -1;
            } else if b == '+' and chomp == 0 {
                chomp = 1;
            } else if b >= '1' and b <= '9' and explicitIndent == 0 {
                explicitIndent = Int64(from: b - '0');
            } else {
                break;
            }
            self.cursor.advance();
        }
        try self.finishLine();
        let floor = if parentIndent < 0 { 0 } else { parentIndent + 1 };
        let indent = if explicitIndent > 0 { floor + explicitIndent - 1 } else { self.detectBlockIndent(floor) };

        var result = String();
        var pendingBreaks: Int64 = 0;
        var sawContent = false;
        var lastHadBreak = false;
        var previousMoreIndented = false;
        while not self.cursor.atEnd {
            if indent == 0 and (self.atMarker("---") or self.atMarker("...")) { break; }
            let spaces = self.spacesAhead();
            let blank = isBlankOrEnd(self.cursor.peek(at: spaces)) and self.cursor.peek(at: spaces) != .Some(' ') and self.cursor.peek(at: spaces) != .Some('\t');
            if blank and spaces <= indent {
                self.cursor.advance(by: spaces);
                if not self.eatBreak() { break; }
                pendingBreaks += 1;
                continue
            }
            if spaces < indent { break; }
            self.cursor.advance(by: indent);
            let start = self.cursor.pos;
            let _ = self.cursor.skip(while: { not isBreak(it) });
            let line = self.cursor.text(from: start);
            let moreIndented = line.starts(with: " ") or line.starts(with: "\t");
            if not sawContent {
                for _ in 0..<pendingBreaks { result.append("\n") }
            } else if folded and not moreIndented and not previousMoreIndented {
                if pendingBreaks == 0 {
                    result.append(" ")
                } else {
                    for _ in 0..<pendingBreaks { result.append("\n") }
                }
            } else {
                for _ in 0..<(pendingBreaks + 1) { result.append("\n") }
            }
            result.append(line);
            sawContent = true;
            previousMoreIndented = moreIndented;
            pendingBreaks = 0;
            lastHadBreak = self.eatBreak();
            if not lastHadBreak { break; }
        }
        if chomp == 1 {
            if lastHadBreak { result.append("\n") }
            for _ in 0..<pendingBreaks { result.append("\n") }
        } else if chomp == 0 and sawContent and lastHadBreak {
            result.append("\n")
        }
        result
    }

    /// The indentation of a block scalar's first non-blank line, or
    /// `floor` when it has none (or it isn't indented enough).
    func detectBlockIndent(floor: Int64) -> Int64 {
        var offset: Int64 = 0;
        loop {
            var spaces: Int64 = 0;
            while self.cursor.peek(at: offset + spaces) == .Some(' ') { spaces += 1; }
            let b = self.cursor.peek(at: offset + spaces);
            if b == .Some('\n') or b == .Some('\r') {
                offset = offset + spaces + 1;
                continue
            }
            if b == null or spaces < floor { return floor }
            return spaces
        }
    }

    // ------------------------------------------------------------------------
    // Flow collections
    // ------------------------------------------------------------------------

    mutating func parseFlowCollection() -> Value throws SyntaxError {
        if self.cursor.peek() == .Some('[') { self.parseFlowSequence() } else { self.parseFlowMapping() }
    }

    /// A node inside `[...]` or `{...}`.
    mutating func parseFlowNode() -> FlowNode throws SyntaxError {
        let props = try self.parseProperties();
        try self.skipFlowSpace();
        let b = self.cursor.peek() ?? 0;
        let node = if b == '[' or b == '{' {
            FlowNode(value: try self.parseFlowCollection(), key: null)
        } else if b == '*' {
            FlowNode(value: try self.parseAlias(), key: null)
        } else if (b == ',' or b == ']' or b == '}') and (props.anchor.isSome or props.forceString) {
            FlowNode(value: emptyNode(props.forceString), key: .Some(""))
        } else {
            let scalar = try self.parseScalar(true);
            let value = if scalar.quoted { Value.Str(scalar.text.clone()) } else { resolveScalar(scalar.text.clone(), props.forceString) };
            FlowNode(value: value, key: .Some(scalar.text))
        };
        self.record(props, node.value);
        node
    }

    mutating func parseFlowSequence() -> Value throws SyntaxError {
        try self.enter();
        self.cursor.advance();
        var items: [Value] = [];
        loop {
            try self.skipFlowSpace();
            if self.cursor.eat(']') { break; }
            let entryStart = self.cursor.pos;
            let node = try self.parseFlowNode();
            try self.skipFlowSpace();
            if self.cursor.eat(':') {
                // `[key: value]` is a one-entry mapping.
                guard let some key = node.key else {
                    throw self.cursor.error("only scalars can be mapping keys", at: entryStart)
                }
                let value = try self.parseFlowValue(']');
                items.append(Value.Obj([key: value]));
            } else {
                items.append(node.value);
            }
            try self.skipFlowSpace();
            if self.cursor.eat(',') { continue }
            if self.cursor.eat(']') { break; }
            throw self.cursor.error("expected ',' or ']' in a flow sequence")
        }
        self.depth = self.depth - 1;
        Value.Arr(items)
    }

    mutating func parseFlowMapping() -> Value throws SyntaxError {
        try self.enter();
        self.cursor.advance();
        var obj = Object();
        loop {
            try self.skipFlowSpace();
            if self.cursor.eat('}') { break; }
            let keyStart = self.cursor.pos;
            if self.cursor.peek() == .Some('?') and isBlankOrEnd(self.cursor.peek(at: 1)) {
                throw self.cursor.error("explicit keys ('?') are not supported in flow mappings")
            }
            let node = try self.parseFlowNode();
            guard let some key = node.key else {
                throw self.cursor.error("only scalars can be mapping keys", at: keyStart)
            }
            try self.skipFlowSpace();
            let value = if self.cursor.eat(':') { try self.parseFlowValue('}') } else { Value.Null };
            if obj.contains(key) {
                throw self.cursor.error("duplicate key '\(key)'", at: keyStart)
            }
            let _ = obj.insert(key, value);
            try self.skipFlowSpace();
            if self.cursor.eat(',') { continue }
            if self.cursor.eat('}') { break; }
            throw self.cursor.error("expected ',' or '}' in a flow mapping")
        }
        self.depth = self.depth - 1;
        Value.Obj(obj)
    }

    /// The value after `:` in a flow collection; empty before `,` or `close`.
    mutating func parseFlowValue(close: UInt8) -> Value throws SyntaxError {
        try self.skipFlowSpace();
        let b = self.cursor.peek();
        if b == .Some(',') or b == .Some(close) { return .Ok(Value.Null) }
        let node = try self.parseFlowNode();
        node.value
    }

    /// Skips spaces, line breaks and comments between flow tokens.
    mutating func skipFlowSpace() -> () throws SyntaxError {
        loop {
            self.skipSpaces();
            guard let some b = self.cursor.peek() else {
                throw self.cursor.error("unterminated flow collection")
            }
            if b == '#' {
                self.skipRestOfLine();
            } else if not self.eatBreak() {
                return .Ok(())
            }
        }
    }

    // ------------------------------------------------------------------------
    // Anchors, aliases and tags
    // ------------------------------------------------------------------------

    /// Reads any `&anchor` and `!tag` before a node.
    mutating func parseProperties() -> Properties throws SyntaxError {
        var props = Properties(anchor: null, forceString: false);
        loop {
            let start = self.cursor.pos;
            if self.cursor.eat('&') {
                props.anchor = .Some(try self.readName("anchor"));
            } else if self.cursor.peek() == .Some('!') {
                let _ = self.cursor.skip(while: { not isBlankOrEnd(.Some(it)) and not isFlowIndicator(it) });
                let tag = self.cursor.text(from: start);
                if tag == "!!str" {
                    props.forceString = true;
                } else if not isCoreTag(tag) {
                    throw self.cursor.error("unsupported tag '\(tag)'", at: start)
                }
            } else {
                break;
            }
            self.skipSpaces();
        }
        props
    }

    /// The name after `&` or `*`.
    mutating func readName(what: String) -> String throws SyntaxError {
        let start = self.cursor.pos;
        let _ = self.cursor.skip(while: { not isBlankOrEnd(.Some(it)) and not isFlowIndicator(it) });
        if self.cursor.pos == start {
            throw self.cursor.error("expected \(what) name")
        }
        self.cursor.text(from: start)
    }

    /// `*name`: a copy of the anchored value.
    mutating func parseAlias() -> Value throws SyntaxError {
        let start = self.cursor.pos;
        self.cursor.advance();
        let name = try self.readName("alias");
        guard let some value = self.anchors(name) else {
            throw self.cursor.error("unknown alias '*\(name)'", at: start)
        }
        self.aliasValues = self.aliasValues + countValues(value);
        if self.aliasValues > YamlParser.maxAliasValues {
            throw self.cursor.error("aliases expand to more than \(YamlParser.maxAliasValues) values", at: start)
        }
        value
    }

    mutating func record(props: Properties, value: Value) {
        if let some name = props.anchor {
            let _ = self.anchors.insert(name, value.clone());
        }
    }

    mutating func enter() -> () throws SyntaxError {
        self.depth = self.depth + 1;
        if self.depth > YamlParser.maxDepth {
            throw self.cursor.error("nesting deeper than \(YamlParser.maxDepth) levels")
        }
        .Ok(())
    }

    // ------------------------------------------------------------------------
    // Lines and whitespace
    // ------------------------------------------------------------------------

    /// The cursor's column: bytes since the line start.
    func column() -> Int64 {
        var start = self.cursor.pos;
        while start > 0 and not isBreak(self.cursor.source.bytes(start - 1)) { start -= 1; }
        self.cursor.pos - start
    }

    /// Spaces from the cursor to the next other byte.
    func spacesAhead() -> Int64 {
        var count: Int64 = 0;
        while self.cursor.peek(at: count) == .Some(' ') { count += 1; }
        count
    }

    mutating func skipSpaces() {
        let _ = self.cursor.skip(while: { isSpace(it) });
    }

    mutating func skipRestOfLine() {
        let _ = self.cursor.skip(while: { not isBreak(it) });
        let _ = self.eatBreak();
    }

    /// Consumes one `\r\n`, `\n` or `\r`.
    mutating func eatBreak() -> Bool {
        if self.cursor.eat('\n') { return true }
        if not self.cursor.eat('\r') { return false }
        let _ = self.cursor.eat('\n');
        true
    }

    /// At the end of input, a line break, or a comment.
    func atLineEnd() -> Bool {
        match self.cursor.peek() {
            null => true,
            some b => isBreak(b) or b == '#'
        }
    }

    /// `:` followed by a space, line break or end: a mapping key ends here.
    func isMappingColon() -> Bool {
        self.cursor.peek() == .Some(':') and isBlankOrEnd(self.cursor.peek(at: 1))
    }

    /// `---` or `...` at the start of a line, followed by a blank.
    func atMarker(marker: String) -> Bool {
        self.column() == 0 and self.cursor.looks(at: marker) and isBlankOrEnd(self.cursor.peek(at: 3))
    }

    /// Consumes trailing spaces and a comment, then the line break.
    mutating func finishLine() -> () throws SyntaxError {
        self.skipSpaces();
        if self.cursor.peek() == .Some('#') {
            let _ = self.cursor.skip(while: { not isBreak(it) });
        }
        if self.cursor.atEnd or self.eatBreak() { return .Ok(()) }
        throw self.unexpectedCharacter()
    }

    /// From a line start, skips lines that are blank or only a comment.
    mutating func skipBlankLines() -> () throws SyntaxError {
        loop {
            let lineStart = self.cursor.pos;
            self.skipSpaces();
            if self.cursor.atEnd { return .Ok(()) }
            if not self.atLineEnd() {
                self.cursor.pos = lineStart;
                return .Ok(())
            }
            try self.finishLine();
        }
    }

    /// Skips blank lines and returns the next line's indentation, or
    /// `null` at the end of the document. The cursor stays at the line
    /// start.
    mutating func nextLineIndent() -> Int64? throws SyntaxError {
        try self.skipBlankLines();
        if self.cursor.atEnd or self.atMarker("---") or self.atMarker("...") { return .Ok(null) }
        let indent = self.spacesAhead();
        if self.cursor.peek(at: indent) == .Some('\t') {
            self.cursor.advance(by: indent);
            throw self.cursor.error("tabs can't be used for indentation")
        }
        .Some(indent)
    }

    /// From a line start, moves to the next node if it is indented past
    /// `parentIndent` (or, with `sequenceAtParent`, is a `-` entry at it).
    mutating func nextNodeOnNewLine(parentIndent: Int64, sequenceAtParent: Bool) -> Bool throws SyntaxError {
        guard let some indent = try self.nextLineIndent() else { return .Ok(false) }
        let entry = self.cursor.peek(at: indent) == .Some('-') and isBlankOrEnd(self.cursor.peek(at: indent + 1));
        if indent > parentIndent or (sequenceAtParent and indent == parentIndent and entry) {
            self.cursor.advance(by: indent);
            return .Ok(true)
        }
        false
    }
}

// ============================================================================
// CORE SCHEMA
// ============================================================================

func emptyNode(forceString: Bool) -> Value {
    if forceString { Value.Str("") } else { Value.Null }
}

/// Resolves a plain scalar by the YAML 1.2 core schema.
public func resolveScalar(text: String, forceString: Bool = false) -> Value {
    if forceString { return Value.Str(text) }
    if text.isEmpty or text == "~" or text == "null" or text == "Null" or text == "NULL" { return Value.Null }
    if text == "true" or text == "True" or text == "TRUE" { return Value.Boolean(true) }
    if text == "false" or text == "False" or text == "FALSE" { return Value.Boolean(false) }
    if let some integer = resolveInteger(text) { return integer }
    if let some float = resolveFloat(text) { return Value.Float(float) }
    Value.Str(text)
}

/// `[-+]?[0-9]+`, `0o[0-7]+` or `0x[0-9a-fA-F]+`. Values past `Int64`
/// become `.UInt` when they fit, else they aren't integers.
func resolveInteger(text: String) -> Value? {
    let count = text.bytes.count;
    if count > 2 and (text.starts(with: "0x") or text.starts(with: "0o")) {
        let radix: Int64 = if text.starts(with: "0x") { 16 } else { 8 };
        let digits = text.bytes.substring(2..<count);
        let valid = digits.bytes.all(where: { b in
            match hexDigitValue(b) {
                some d => d < radix,
                null => false
            }
        });
        if not valid { return null }
        return UInt64(parsing: digits, radix: radix).map { Value.integer(it) }
    }
    let signed = text.starts(with: "-") or text.starts(with: "+");
    let digits = if signed { text.bytes.substring(1..<count) } else { text.clone() };
    if digits.isEmpty or not digits.bytes.all(where: { isDigit(it) }) { return null }
    let negative = text.starts(with: "-");
    if let some n = Int64(parsing: if negative { text.clone() } else { digits.clone() }) {
        return .Some(Value.Int(n))
    }
    if negative { return null }
    UInt64(parsing: digits).map { Value.integer(it) }
}

/// `[-+]?(\.[0-9]+|[0-9]+(\.[0-9]*)?)([eE][-+]?[0-9]+)?`, `[-+]?.inf`
/// or `.nan` (in lowercase, title case or uppercase).
func resolveFloat(text: String) -> Float64? {
    let bytes = text.bytes;
    let count = bytes.count;
    var i: Int64 = 0;
    var normalized = String();
    var negative = false;
    if count > 0 and (bytes(0) == '-' or bytes(0) == '+') {
        negative = bytes(0) == '-';
        if negative { normalized.append("-") }
        i = 1;
    }
    let rest = bytes.substring(i..<count);
    if rest == ".inf" or rest == ".Inf" or rest == ".INF" {
        return if negative { .Some(-1.0 / 0.0) } else { .Some(1.0 / 0.0) }
    }
    if text == ".nan" or text == ".NaN" or text == ".NAN" { return .Some(0.0 / 0.0) }
    let intStart = i;
    while i < count and isDigit(bytes(i)) { i += 1; }
    let intDigits = i - intStart;
    normalized.append(if intDigits > 0 { bytes.substring(intStart..<i) } else { "0" });
    var fracDigits: Int64 = 0;
    if i < count and bytes(i) == '.' {
        i += 1;
        let fracStart = i;
        while i < count and isDigit(bytes(i)) { i += 1; }
        fracDigits = i - fracStart;
        normalized.append(".");
        normalized.append(if fracDigits > 0 { bytes.substring(fracStart..<i) } else { "0" });
    }
    if intDigits == 0 and fracDigits == 0 { return null }
    if i < count and (bytes(i) == 'e' or bytes(i) == 'E') {
        i += 1;
        normalized.append("e");
        if i < count and (bytes(i) == '-' or bytes(i) == '+') {
            if bytes(i) == '-' { normalized.append("-") }
            i += 1;
        }
        let expStart = i;
        while i < count and isDigit(bytes(i)) { i += 1; }
        if i == expStart { return null }
        normalized.append(bytes.substring(expStart..<i));
    }
    if i != count { return null }
    Float64(parsing: normalized)
}

func isCoreTag(tag: String) -> Bool {
    tag == "!!int" or tag == "!!float" or tag == "!!bool" or tag == "!!null" or tag == "!!seq" or tag == "!!map"
}

/// The number of values in `value`, itself included.
func countValues(value: Value) -> Int64 {
    match value {
        .Arr(items) => items.iter().fold(from: 1, by: { total, item in total + countValues(item) }),
        .Obj(obj) => obj.iter().fold(from: 1, by: { total, entry in total + countValues(entry.1) }),
        _ => 1
    }
}

// ============================================================================
// BYTE CLASSES
// ============================================================================

func isSpace(b: UInt8) -> Bool {
    b == ' ' or b == '\t'
}

func isBreak(b: UInt8) -> Bool {
    b == '\n' or b == '\r'
}

/// A space, tab, line break, or the end of input.
func isBlankOrEnd(b: UInt8?) -> Bool {
    match b {
        null => true,
        some byte => isSpace(byte) or isBreak(byte)
    }
}

func isFlowIndicator(b: UInt8) -> Bool {
    b == ',' or b == '[' or b == ']' or b == '{' or b == '}'
}
