// A fullscreen two-pane browser: a list on the left, details on the right.
// Up/Down or j/k move, q or Esc quits.
//
//   cc -c ../tui_term.c -o /tmp/tui_term.o && ar rcs /tmp/libtui_term.a /tmp/tui_term.o
//   kestrel build browser.ks ../src/*.ks ../../ansi/src/*.ks -L /tmp -l tui_term -o browser

module browser

import ansi.(Style)
import tui.(Text, Screen, Block, BorderType, List, ListState, Paragraph, Line, Rect, Constraint, Direction, Event, Key)

@main
func main() -> () throws IoError {
    let names: Array[String] = ["ansi", "tui", "semver", "std", "flock"];
    let about: Array[String] = [
        "Colors, styles and escape sequences, adapted to what the terminal supports.",
        "Widgets, layout and input for inline and fullscreen terminal apps.",
        "Semantic version parsing and comparison.",
        "The standard library.",
        "The package manager."
    ];
    var items = Array[Line]();
    for n in names { items.append(Line(text: n.clone())); }
    var state = ListState(selected: 0);
    var screen = try Screen.fullscreen();
    loop {
        try screen.draw { frame in
            let rows = frame.area.split(.Vertical, [.Fill(1), .Length(1)]);
            let panes = rows(0).split(.Horizontal, [.Length(16), .Fill(1)]);
            let list = List(items: items.clone())
                .highlighted(Style.cyan, symbol: "❯ ")
                .inside(Block.bordered().titled("Packages").withBorder(.Rounded));
            frame.render(list, in: panes(0), state: state);
            let i = state.selected ?? 0;
            let title: Line = " \(Style.bold(names(i))) ";
            let detail = Paragraph(Text(text: about(i).clone())).wrapped().inside(Block.bordered().titled(title).padded(1));
            frame.render(detail, in: panes(1));
            let help = Paragraph("↑↓ move · q quit").styled(Style.dim);
            frame.render(help, in: rows(1));
        };
        guard let some event = try screen.next(timeout: null) else { continue; }
        match event {
            .Key(.Char('q')) => break,
            .Key(.Esc) => break,
            .Key(.Up) => state.selectPrevious(count: items.count),
            .Key(.Char('k')) => state.selectPrevious(count: items.count),
            .Key(.Down) => state.selectNext(count: items.count),
            .Key(.Char('j')) => state.selectNext(count: items.count),
            _ => {}
        };
    }
    .Ok(())
}
