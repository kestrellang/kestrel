# ansi

Terminal styling for Kestrel: colors and text attributes, cursor and erase
sequences, parsing and stripping escape codes, and a writer that adapts
styled output to what the terminal (or file, or pipe) can show.

## Installation

```toml
[dependencies]
ansi = { path = "../../lang/ansi" }
```

No dependencies beyond the std.

## Usage

```kestrel
import ansi.(Style, StyleOption, Color, Cursor, Erase, standardOutput)

// Styles are cheap values: define them once, call them on anything Formattable.
let info: Style = [.White, .Bold];
let accent: Style = [.Fg(.Rgb(r: 255, g: 136, b: 0)), .Underline];

// Or chain on the value itself, in interpolation.
let line = "\(info("hello, world")) \("error".red.bold): \(path.underline)";

// Write through a Terminal so the output fits the destination.
var out = standardOutput();
try out.write(line: line);
```

Styling always produces full color. `standardOutput()` and `standardError()`
detect what the stream supports and rewrite the escapes on the way out:
24-bit color becomes the nearest 256 or 16 color, `NO_COLOR` removes colors
but keeps bold and underline, and a pipe or file gets plain text. Plain
`print` and `println` write the escapes unchanged.

## API

### Styling

- `Color`: the 16 named colors (`Red`, `BrightRed`, …), `Indexed(UInt8)` for
  the 256-color palette, `Rgb(r:g:b:)`. `Color.hex("#ff8800")` parses hex.
- `Style`: an optional foreground and background color plus bold, dim,
  italic, underline, blink, reverse, hidden and strikethrough. Build it from
  `StyleOption`s (`[.Yellow, .Bold, .Bg(.Blue)]`) or by chaining
  (`Style().bold.red.background(.Indexed(17))`). `merged(with:)` lays one
  style over another; `prefix` and `suffix` are its SGR sequences.
- `style(value)` styles any `Formattable` value and returns a `Styled`.
- Every `Formattable` value has the same chaining members: `.bold`,
  `.italic`, `.underline`, `.red`, `.gray`, `.foreground(c)`,
  `.background(c)`, `.styled(with: style)`, `.link(to: url)` (an OSC 8
  hyperlink). Chaining on a `Styled` value adds to its style.
- A style is turned off with the matching off codes (`22`, `39`, …), not a
  full reset, so `"\("a \("b".red) c".bold)"` stays bold after the red part.
  An inner color does return the text to the default color.

### Escape sequences

- `Cursor`: `MoveTo(row:column:)` (0-based), `Up`, `Down`, `Forward`,
  `Back`, `Column`, `NextLine`, `PreviousLine`, `Hide`, `Show`, `Save`,
  `Restore`.
- `Erase`: `Line`, `ToLineEnd`, `ToLineStart`, `Screen`, `ToScreenEnd`,
  `ToScreenStart`.

Both are `Formattable`: print them or interpolate them.

### Reading text

- `strip(text)`: the text without escape sequences.
- `visibleWidth(of: text)`: terminal columns after stripping; wide
  characters count 2.
- `tokens(of: text)`: the text split into `Token.Text` and `Token.Escape`.

### Output

- `ColorProfile`: `Plain`, `NoColor`, `Basic` (16 colors), `Extended`
  (256), `TrueColor`. `ColorProfile.detect(isTerminal, environment)` reads
  `NO_COLOR`, `CLICOLOR_FORCE`, `FORCE_COLOR`, `TERM` and `COLORTERM`;
  `forStandardOutput()` and `forStandardError()` check the stream too.
- `TerminalEnvironment`: those variables, from `current()` or set by hand.
- `Terminal[W]`: a `Writable` that rewrites everything written through it
  to fit its `profile`, including sequences split across writes.

## Tests

```sh
lang/ansi/tests/run.sh            # uses target/release/kestrel, -O 1
```
