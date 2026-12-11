# Quill-CSV

CSV and TSV (RFC 4180) support for quill.

## Usage

```kestrel
import quill.csv.(Csv, Tsv, CsvOptions, fromCsv, toCsv, parseCsv)

let people = try fromCsv[Person]("name,city\nAna,Lisbon\n");
let text = try toCsv(people);   // "name,city\nAna,Lisbon\n"
let rows = try parseCsv(source, CsvOptions(delimiter: '\t', headers: false));
```

- With headers (the default) a document is an `.Arr` of `.Obj` rows keyed by
  the header line; without headers each row is an `.Arr`.
- Every field decodes as untyped `.Text`: a `String` field takes it as is, a
  number or `Bool` field parses it, and an empty field is `null` for an
  optional. Nothing is guessed, so `02134` stays `"02134"` in a `String`.
- Quoted fields may hold delimiters, line breaks and `""`. `\r\n`, `\n` and
  `\r` all end a record; blank lines and a leading byte-order mark are skipped.
- Every row must have as many fields as the header, and header names must be
  unique. Errors carry line and column.
- Encoding writes the header from every key in first-seen order, leaves missing
  fields empty, writes `.Null` as an empty field, and quotes fields that need
  it. Lines end in `\n`.
- Content types: `text/csv`, `text/tab-separated-values`
