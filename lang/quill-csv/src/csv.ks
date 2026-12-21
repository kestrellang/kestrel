/// CSV and TSV (RFC 4180) for the quill framework.
///
/// With headers (the default), a document is an `.Arr` of rows and each
/// row is an `.Obj` keyed by the header line, in column order. Without
/// headers, each row is an `.Arr`. Every field decodes as untyped
/// `.Text`, which becomes whatever the target field asks for: a
/// `String` as is, a number or `Bool` by parsing, and `null` for an
/// optional field when empty.
///
/// Reading follows RFC 4180 and the common extensions:
///
/// - Fields are separated by the delimiter (`,` for CSV, tab for TSV).
/// - A quoted field may hold delimiters, line breaks and `""` (one `"`).
/// - `\r\n`, `\n` and `\r` all end a record. Blank lines are skipped, and
///   a leading byte-order mark is ignored.
/// - Every row must have as many fields as the header, and header names
///   must be unique.
///
/// # Examples
///
/// ```
/// let v = try Csv.decode("name,age\nAna,31\n");
/// // .Arr([.Obj(["name": .Text("Ana"), "age": .Text("31")])])
/// let rows = try fromCsv[Person]("name,age\nAna,31\n");
/// ```

module quill.csv

import quill.value.(Value)
import quill.object.(Object)
import quill.error.(SerializeError, DeserializeError, SyntaxError)
import quill.serialize.(Serialize)
import quill.deserialize.(Deserialize)
import quill.format.(Format)
import quill.cursor.(TextCursor)

// ============================================================================
// OPTIONS
// ============================================================================

/// How a CSV document is laid out.
public struct CsvOptions {
    /// The byte between fields: `,` for CSV, `\t` for TSV.
    public var delimiter: UInt8

    /// Whether the first record names the columns.
    public var headers: Bool

    /// Comma-separated with a header line, unless told otherwise.
    public init(delimiter delimiter: UInt8 = ',', headers headers: Bool = true) {
        self.delimiter = delimiter;
        self.headers = headers;
    }
}

// ============================================================================
// FORMAT CONFORMANCE
// ============================================================================

/// Comma-separated values with a header line, as a quill `Format`.
public struct Csv: Format {
    /// CSV is text.
    type Encoded = String

    /// Encodes an `.Arr` of `.Obj` rows; see `emitCsv`.
    public static func encode(value: Value) -> String throws SerializeError {
        emitCsv(value, CsvOptions())
    }

    /// Decodes a CSV document; see `parseCsv`.
    public static func decode(source: String) -> Value throws DeserializeError {
        parseCsv(source, CsvOptions()).mapErr { DeserializeError.syntax(it) }
    }

    /// `"text/csv"`.
    public static func contentType() -> String { "text/csv" }
}

/// Tab-separated values with a header line, as a quill `Format`.
public struct Tsv: Format {
    /// TSV is text.
    type Encoded = String

    /// Encodes an `.Arr` of `.Obj` rows; see `emitCsv`.
    public static func encode(value: Value) -> String throws SerializeError {
        emitCsv(value, CsvOptions(delimiter: '\t'))
    }

    /// Decodes a TSV document; see `parseCsv`.
    public static func decode(source: String) -> Value throws DeserializeError {
        parseCsv(source, CsvOptions(delimiter: '\t')).mapErr { DeserializeError.syntax(it) }
    }

    /// `"text/tab-separated-values"`.
    public static func contentType() -> String { "text/tab-separated-values" }
}

/// Serializes each row and writes them as CSV. With headers, each row
/// must serialize to an object; the columns are every key, in the order
/// they first appear.
public func toCsv[T](rows: &Slice[T], options: CsvOptions = CsvOptions()) -> String throws SerializeError where T: Serialize {
    var values: [Value] = [];
    for row in rows {
        values.append(try row.toValue())
    }
    emitCsv(Value.Arr(values), options)
}

/// Parses CSV and deserializes each row as `T`. Numeric and `Bool`
/// fields parse their text. A type error's path starts with the row's
/// 0-based index among the data rows.
public func fromCsv[T](source: String, options: CsvOptions = CsvOptions()) -> [T] throws DeserializeError where T: Deserialize {
    let value = try parseCsv(source, options).mapErr { DeserializeError.syntax(it) };
    Array[T].fromValue(value)
}

// ============================================================================
// PARSE
// ============================================================================

/// One record's fields and the offset it starts at, for errors.
struct Record {
    var fields: [String]
    var start: Int64
}

/// Parses a CSV document into an `.Arr` of rows.
///
/// # Errors
///
/// Throws `SyntaxError` for an unterminated quoted field, text after a
/// closing quote, a duplicate header name, or a row whose field count
/// differs from the header's.
public func parseCsv(source: String, options: CsvOptions = CsvOptions()) -> Value throws SyntaxError {
    var cursor = TextCursor(source);
    let records = try readRecords(cursor, options.delimiter);
    var rows: [Value] = [];
    if not options.headers {
        for record in records {
            var fields: [Value] = [];
            for field in record.fields {
                fields.append(Value.Text(field.clone()))
            }
            rows.append(Value.Arr(fields))
        }
        return .Ok(Value.Arr(rows))
    }
    if records.isEmpty { return .Ok(Value.Arr(rows)) }
    let header = records(0).fields.clone();
    let headerStart = records(0).start;
    try checkUniqueHeaders(cursor, header, headerStart);
    for record in records(1..<records.count) {
        if record.fields.count != header.count {
            throw cursor.error("row has \(record.fields.count) fields, the header has \(header.count)", at: record.start)
        }
        var obj = Object();
        for (index, name) in header.iter().enumerate() {
            let _ = obj.insert(name.clone(), Value.Text(record.fields(index).clone()));
        }
        rows.append(Value.Obj(obj))
    }
    Value.Arr(rows)
}

func checkUniqueHeaders(cursor: TextCursor, header: &Slice[String], start: Int64) -> () throws SyntaxError {
    var seen = Object();
    for name in header {
        if seen.contains(name) {
            throw cursor.error("duplicate header '\(name)'", at: start)
        }
        let _ = seen.insert(name.clone(), Value.Null);
    }
    .Ok(())
}

/// Reads every record, skipping blank lines and a leading byte-order mark.
func readRecords(mutating cursor: TextCursor, delimiter: UInt8) -> [Record] throws SyntaxError {
    let _ = cursor.eat(literal: "\u{FEFF}");
    var records: [Record] = [];
    while not cursor.atEnd {
        if eatLineBreak(cursor) { continue }
        let start = cursor.pos;
        var fields: [String] = [];
        fields.append(try readField(cursor, delimiter));
        while cursor.eat(delimiter) {
            fields.append(try readField(cursor, delimiter));
        }
        let _ = eatLineBreak(cursor);
        records.append(Record(fields: fields, start: start));
    }
    records
}

/// Consumes one `\r\n`, `\n` or `\r`.
func eatLineBreak(mutating cursor: TextCursor) -> Bool {
    if cursor.eat('\n') { return true }
    if not cursor.eat('\r') { return false }
    let _ = cursor.eat('\n');
    true
}

/// Reads one field, quoted or not, stopping before the delimiter or the
/// line break that ends it. A `"` inside an unquoted field is literal.
func readField(mutating cursor: TextCursor, delimiter: UInt8) -> String throws SyntaxError {
    if cursor.peek() != .Some('"') {
        let start = cursor.pos;
        let _ = cursor.skip(while: { it != delimiter and it != '\n' and it != '\r' });
        return .Ok(cursor.text(from: start))
    }
    let open = cursor.pos;
    cursor.advance();
    var field = String();
    loop {
        let run = cursor.pos;
        let _ = cursor.skip(while: { it != '"' });
        field.append(cursor.text(from: run));
        if not cursor.eat('"') {
            throw cursor.error("unterminated quoted field", at: open)
        }
        if not cursor.eat('"') { break; }
        field.append("\"")
    }
    if let some b = cursor.peek() {
        if b != delimiter and b != '\n' and b != '\r' {
            throw cursor.error("unexpected text after closing quote")
        }
    }
    field
}

// ============================================================================
// EMIT
// ============================================================================

/// Encodes an `.Arr` of rows as CSV, one `\n`-terminated line per record.
///
/// With headers, every row must be an `.Obj`. The header line lists every
/// key in the order it first appears, and a row without a key leaves that
/// field empty. Without headers, every row must be an `.Arr`.
///
/// Strings, numbers and booleans are written as text and `.Null` as an
/// empty field. A field is quoted when it holds the delimiter, a `"` or a
/// line break.
///
/// # Errors
///
/// Throws `SerializeError` if the root isn't an `.Arr`, a row has the
/// wrong shape, or a field is an array, object or bytes.
public func emitCsv(value: Value, options: CsvOptions = CsvOptions()) -> String throws SerializeError {
    guard let some rows = value.asArray() else {
        throw SerializeError.unsupportedValue("CSV needs an array of rows, got \(value.typeName())")
    }
    var buf = String();
    if not options.headers {
        for row in rows {
            guard let some fields = row.asArray() else {
                throw SerializeError.unsupportedValue("a CSV row without headers must be an array, got \(row.typeName())")
            }
            for (index, item) in fields.iter().enumerate() {
                if index > 0 { buf.append(char: Char(UInt32(from: options.delimiter)).unwrap()) }
                writeField(try fieldText(item, "\(index)"), options.delimiter, buf);
            }
            buf.append("\n")
        }
        return .Ok(buf)
    }
    let columns = try columnNames(rows);
    if columns.isEmpty { return .Ok(buf) }
    let blank = Object();
    var cells: [Value] = [];
    for name in columns {
        cells.append(Value.Str(name.clone()))
    }
    try writeRecord(cells, columns, options.delimiter, buf);
    for row in rows {
        let obj = row.asObject() ?? blank.clone();
        cells = [];
        for name in columns {
            cells.append(obj(name) ?? Value.Null)
        }
        try writeRecord(cells, columns, options.delimiter, buf);
    }
    buf
}

/// Every key of every row, in the order each first appears.
func columnNames(rows: &Slice[Value]) -> [String] throws SerializeError {
    var seen = Object();
    for row in rows {
        guard let some obj = row.asObject() else {
            throw SerializeError.unsupportedValue("a CSV row with headers must be an object, got \(row.typeName())")
        }
        for key in obj.keys {
            if not seen.contains(key) {
                let _ = seen.insert(key, Value.Null);
            }
        }
    }
    seen.keys
}

func writeRecord(cells: &Slice[Value], columns: &Slice[String], delimiter: UInt8, mutating buf: String) -> () throws SerializeError {
    for (index, item) in cells.iter().enumerate() {
        if index > 0 { buf.append(char: Char(UInt32(from: delimiter)).unwrap()) }
        writeField(try fieldText(item, columns(index)), delimiter, buf);
    }
    buf.append("\n");
    .Ok(())
}

/// The text of one scalar field; `column` names it in errors.
func fieldText(item: Value, column: String) -> String throws SerializeError {
    match item {
        .Null => "",
        .Str(s) or .Text(s) => s.clone(),
        .Int(n) => "\(n)",
        .UInt(n) => "\(n)",
        .Float(f) => "\(f)",
        .Boolean(b) => if b { "true" } else { "false" },
        _ => throw SerializeError.unsupportedValue("CSV field '\(column)' can't hold a \(item.typeName())")
    }
}

/// Appends `text`, quoted and with `"` doubled when it needs to be.
func writeField(text: String, delimiter: UInt8, mutating buf: String) {
    let plain = text.bytes.all(where: { b in b != delimiter and b != '"' and b != '\n' and b != '\r' });
    if plain {
        buf.append(text);
        return;
    }
    buf.append("\"");
    buf.append(text.replaced("\"", with: "\"\""));
    buf.append("\"")
}
