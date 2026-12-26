# tui

Terminal user interfaces for Kestrel: layout, styled text, widgets and
keyboard input, drawn either inline below the cursor (progress displays,
prompts) or fullscreen on the alternate screen (editors, browsers).
Styling comes from [`ansi`](../ansi).

## Installation

```toml
[dependencies]
tui = { path = "../../lang/tui" }
ansi = { path = "../../lang/ansi" }
```

`tui` includes a small C file (`tui_term.c`) for raw mode, the terminal
size, reads with a timeout and resize signals. Unix only for now.

## Prompts

```kestrel
import tui.(Confirm, Select, Input)

if try Confirm("Overwrite config?").defaulting(to: false).ask() == .Some(true) { ... }
let color = try Select("Pick a color", options: ["red", "green", "blue"]).ask();   // Int64?
let name = try Input("Project name").placeholder("my-app").ask();               // String?
let token = try Input("Token").masked().ask();
```

Each prompt takes a line or a few, then leaves a one-line summary such as
`? Pick a color blue`. Esc or Ctrl+C cancels and returns `null`.

## Inline: progress

```kestrel
import tui.(Screen, ProgressBar, Spinner, Rect)

var screen = try Screen.inline(height: 2);
let clock = Stopwatch.start();
for i in 0..<files.count {
    try screen.printAbove("copied \(files(i))");  // scrolls up above the bars
    try screen.draw { frame in
        let a = frame.area;
        frame.render(Spinner.dots().at(clock.elapsed).labeled("copying"), in: Rect(x: 0, y: 0, width: a.width, height: 1));
        frame.render(ProgressBar(done: i, total: files.count).labeled("\(i)/\(files.count)"),
                     in: Rect(x: 0, y: 1, width: a.width, height: 1));
    };
}
```

The last frame stays on screen when the `Screen` ends. Call `clear()`
first to leave nothing behind.

## Fullscreen: an app

```kestrel
import tui.(Screen, List, ListState, Paragraph, Block, Event, Key)

var state = ListState(selected: 0);
var screen = try Screen.fullscreen();
loop {
    try screen.draw { frame in
        let panes = frame.area.split(.Horizontal, [.Length(20), .Fill(1)]);
        frame.render(List(items: items.clone()).highlighted(Style.cyan, symbol: "❯ ")
                         .inside(Block.bordered().titled("Files")), in: panes(0), state: state);
        frame.render(Paragraph(preview).wrapped().inside(Block.bordered()), in: panes(1));
    };
    match try screen.next(timeout: null) {
        some .Key(.Char('q')) => break,
        some .Key(.Down) => state.selectNext(count: items.count),
        some .Key(.Up) => state.selectPrevious(count: items.count),
        _ => {}
    };
}
```

See [`examples/browser.ks`](examples/browser.ks) for the whole program.

## How it works

- **Immediate mode.** Each `draw` builds a fresh `Frame` (a grid of cells),
  your closure renders widgets into it, and the screen sends only the cells
  that changed since the last frame.
- **Inline mode** reserves rows below the cursor and moves relative to them,
  so it works without knowing which screen row it's on. `printAbove` prints
  normal output above the area and redraws it underneath.
- **Raw mode starts with the first `next` call.** A progress display that
  never reads input keeps Ctrl+C working as usual. Once raw mode is on,
  Ctrl+C arrives as `Key.Ctrl('c')`.
- **The terminal is always put back**: on normal exit, on `exit()`, on Ctrl+C
  before raw mode, and on crashes (SIGSEGV, SIGABRT, traps). The C shim
  restores the cursor, leaves the alternate screen and turns off raw mode,
  then lets the signal carry on.
- **Output goes through `ansi.Terminal`,** so widgets can use any color and
  it is downsampled to what the terminal supports (or removed for `NO_COLOR`).

## API

| | |
|---|---|
| `Screen` | `fullscreen()`, `inline(height:)`, `draw`, `printAbove`, `clear`, `next(timeout:)`, `size` |
| `Frame` | `area`, `buffer`, `render(widget, in:)`, `render(widget, in:, state:)`, `setCursor` |
| `Widget`, `StatefulWidget` | `render(in:into:)`; stateful ones take `state:` too |
| `Rect`, `Constraint`, `Direction` | `split(direction, [.Length(n), .Percent(p), .Min(n), .Max(n), .Fill(weight)])`, `inset`, `intersection` |
| `Span`, `Line`, `Text`, `Alignment` | Styled text; string literals and interpolation with `Style` calls build them |
| `Buffer`, `Cell` | The cell grid: `write(text:...)`, `write(line:area:row:)`, `setCell`, `setStyle`, `fill` |
| `Block`, `BorderType` | Borders (plain, rounded, double, thick), title, padding |
| `Clear` | Blanks an area, under a popup |
| `Paragraph` | Text, word wrap, scrolling, alignment |
| `ProgressBar`, `Spinner` | Eighth-cell bar with a label; time-based spinners (`dots`, `line`, `pulse`) |
| `List`, `Table`, `ListState` | Selectable, scrolling rows; tables with column constraints and a header |
| `TextInput`, `TextInputState` | One-line editor with the readline keys, masking, placeholder |
| `Confirm`, `Select`, `Input` | Prompts |
| `Event`, `Key` | Keys (characters, Ctrl, Alt, arrows, Home/End, PageUp/Down, F1–F12), paste, resize |

## Limits

- Mouse input and key modifiers on special keys (Shift+Up) aren't reported yet.
- A `fatalError` in fullscreen mode prints its message on the alternate
  screen, which disappears when the terminal is restored. The std has no
  hook to restore the terminal before the message is printed.
- Unix terminals only.

## Testing

```sh
lang/tui/tests/run.sh            # in-repo compiler, -O 1
lang/tui/tests/run.sh "" 2       # -O 2
```
