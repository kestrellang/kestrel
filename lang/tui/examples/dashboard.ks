// Demo from the tui screenshots. Build like examples/browser.ks.

module dashboard

import ansi.(Style, Color)
import tui.(Screen, Frame, Block, BorderType, List, ListState, Table, Paragraph, ProgressBar, Spinner, Line, Text, Rect, Constraint, Direction, Event, Key, Alignment)
import std.time.(Duration, Stopwatch)

func rgb(r: UInt8, g: UInt8, b: UInt8) -> Style { Style().foreground(.Rgb(r: r, g: g, b: b)) }

func draw(mutating frame: Frame, state: &ListState, tick: Int64) {
    let accent = rgb(130, 170, 255);
    let ok = rgb(120, 220, 140);
    let warn = rgb(250, 200, 90);
    let bad = rgb(255, 110, 110);
    let muted = rgb(120, 120, 140);
    let rows = frame.area.split(.Vertical, [.Length(1), .Fill(1), .Length(1)]);

    // Title bar
    let titleBar: Style = [.Bg(.Rgb(r: 40, g: 44, b: 70)), .Fg(.Rgb(r: 220, g: 225, b: 255))];
    frame.buffer.fill(area: rows(0), symbol: " ", style: titleBar);
    let title: Line = " \(Style.bold("kestrel ci")) · nightly @ a37f5cbe";
    let _ = frame.buffer.write(line: title, area: rows(0), row: rows(0).y);
    let clock: Line = "\(Spinner.dots().atFrame(tick).symbol) running  ";
    let _ = frame.buffer.write(line: clock.aligned(.Right), area: rows(0), row: rows(0).y);

    let cols = rows(1).split(.Horizontal, [.Length(30), .Fill(1)]);
    let jobs: Array[Line] = [
        "\(ok("✓")) lint            \(muted("12s"))",
        "\(ok("✓")) build release   \(muted("3m04s"))",
        "\(ok("✓")) std tests       \(muted("1m51s"))",
        "\(warn("●")) test suite      \(muted("4m12s"))",
        "\(warn("●")) bootstrap       \(muted("2m40s"))",
        "\(bad("✗")) macOS smoke     \(muted("0m58s"))",
        "\(muted("○")) package flock",
        "\(muted("○")) publish docs"
    ];
    let border = rgb(90, 95, 130);
    let list = List(items: jobs)
        .highlighted(Style().background(.Rgb(r: 50, g: 55, b: 90)), symbol: "▌")
        .inside(Block.bordered().titled(" \(accent("Jobs")) ").withBorder(.Rounded).borderStyled(border));
    var s = ListState(selected: state.selected ?? 0);
    frame.render(list, in: cols(0), state: s);

    let right = cols(1).split(.Vertical, [.Length(6), .Fill(1), .Length(8)]);
    let progress = Block.bordered().titled(" \(accent("Progress")) ").withBorder(.Rounded).borderStyled(border);
    frame.render(progress, in: right(0));
    let inner = progress.inner(right(0)).inset(horizontal: 1, vertical: 0);
    let bars = inner.split(.Vertical, [.Length(1), .Length(1), .Length(1), .Length(1)]);
    let names: Array[String] = ["compile", "test suite", "bootstrap", "docs"];
    let ratios: Array[Float64] = [1.0, 0.64, 0.37, 0.0];
    let colors: Array[Style] = [ok, warn, warn, muted];
    for i in 0..<4 {
        let parts = bars(i).split(.Horizontal, [.Length(12), .Fill(1), .Length(6)]);
        let name = Line(text: names(i).clone());
        let _ = frame.buffer.write(line: name, area: parts(0), row: parts(0).y);
        frame.render(ProgressBar(ratio: ratios(i)).filledStyle(colors(i)).emptyStyle(symbol: "·", style: muted), in: parts(1));
        let pct = Int64(truncating: ratios(i) * 100.0);
        let label: Line = " \(pct)%";
        let _ = frame.buffer.write(line: label.aligned(.Right), area: parts(2), row: parts(2).y);
    }

    let header: Array[Line] = ["Test", "Time", "Result"];
    let table = Table(rows: [
        ["codegen.enums.payloads", "0.42s", "\(ok("pass"))"],
        ["codegen.closures.escaping", "0.88s", "\(ok("pass"))"],
        ["stdlib.char.display_width", "0.31s", "\(ok("pass"))"],
        ["stdlib.streams.is_terminal", "0.12s", "\(ok("pass"))"],
        ["mir.drops.nested_optional", "1.20s", "\(bad("fail"))"],
        ["validation.initializers.self", "0.27s", "\(ok("pass"))"],
        ["types.inference.literals", "0.19s", "\(warn("slow"))"]
    ], widths: [.Fill(1), .Length(7), .Length(6)])
        .withHeader(header)
        .highlighted(Style().background(.Rgb(r: 50, g: 55, b: 90)), symbol: "")
        .inside(Block.bordered().titled(" \(accent("Tests")) \(muted("1,204 / 1,880")) ").withBorder(.Rounded).borderStyled(border).padded(0));
    var ts = ListState(selected: 4);
    frame.render(table, in: right(1), state: ts);

    let log: Text = "\(muted("14:02:11")) compiled 412 crates in 3m04s\n\(muted("14:05:20")) \(bad("FAIL")) mir.drops.nested_optional: expected 3 drops, found 2\n\(muted("14:06:02")) retrying macOS smoke on a fresh runner\n\(muted("14:06:40")) bootstrap stage 2 linking kestrel-driver";
    frame.render(Paragraph(log).wrapped().inside(Block.bordered().titled(" \(accent("Log")) ").withBorder(.Rounded).borderStyled(border).padded(0)), in: right(2));

    let help: Line = " \(accent("↑↓")) select  \(accent("enter")) open  \(accent("r")) retry  \(accent("q")) quit";
    let _ = frame.buffer.write(line: help, area: rows(2), row: rows(2).y);
}

@main
func main() -> () throws IoError {
    var state = ListState(selected: 3);
    var screen = try Screen.fullscreen();
    var tick: Int64 = 0;
    loop {
        try screen.draw { frame in draw(frame, state, tick); };
        tick = tick + 1;
        match try screen.next(timeout: .Some(Duration.milliseconds(80))) {
            some .Key(.Char('q')) => break,
            some .Key(.Down) => state.selectNext(count: 8),
            some .Key(.Up) => state.selectPrevious(count: 8),
            _ => {}
        };
    }
    .Ok(())
}
