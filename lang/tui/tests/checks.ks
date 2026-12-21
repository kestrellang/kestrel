// Behavior checks for tui: layout, styled text, the cell buffer and diff
// renderer, input parsing, and every widget drawn into a buffer. They live
// in module tui so they can reach the renderer and the input parser.

module tui

import ansi.(Style)

func check(name: String, got: String, want: String) {
    if got == want { print("PASS \(name)\n"); } else { print("FAIL \(name)\n  got  \(visible(got))\n  want \(visible(want))\n"); }
}

/// ESC shown as `^[` so failures are readable.
func visible(text: String) -> String {
    var s = "";
    for c in text.chars {
        if c == '\u{1b}' { s.append("^["); } else { s.append(char: c); }
    }
    s
}

/// The buffer's rows joined with `/`.
func picture(buffer: &Buffer) -> String {
    var s = String();
    var first = true;
    for r in buffer.rows() {
        if not first { s.append("/"); }
        s.append(r);
        first = false;
    }
    s
}

func rects(rs: &Array[Rect]) -> String {
    var s = String();
    for r in rs { s.append("\(r.x),\(r.y),\(r.width),\(r.height) "); }
    s
}

func events(bytes: String, final: Bool) -> String {
    var p = InputParser();
    var raw = Array[UInt8]();
    raw.append(contentsOf: bytes.bytes);
    var out = p.feed(raw);
    if final { out.append(contentsOf: p.flush().asSlice()); }
    var s = String();
    for e in out { s.append("[\(e)]"); }
    if p.isWaiting { s.append("..."); }
    s
}

func checkLayout() {
    let r = Rect(x: 0, y: 0, width: 80, height: 24);
    check("split vertical", rects(r.split(.Vertical, [.Length(1), .Fill(1), .Length(3)])), "0,0,80,1 0,1,80,20 0,21,80,3 ");
    check("split percent and fill", rects(r.split(.Horizontal, [.Percent(25), .Fill(2), .Fill(1)])), "0,0,20,24 20,0,40,24 60,0,20,24 ");
    check("split min max", rects(Rect(x: 0, y: 0, width: 10, height: 1).split(.Horizontal, [.Max(3), .Min(4)])), "0,0,3,1 3,0,7,1 ");
    check("inset", rects([r.inset(by: 1)]), "1,1,78,22 ");
    check("intersection", rects([r.intersection(with: Rect(x: 70, y: 20, width: 20, height: 20))]), "70,20,10,4 ");
    check("empty intersection", "\(r.intersection(with: Rect(x: 90, y: 0, width: 5, height: 5)).isEmpty)", "true");
}

func checkText() {
    let n = 3;
    let line: Line = "a \(Style.bold("B")) c \(n)";
    var s = String();
    for sp in line.spans { s.append("[\(sp.content)|\(sp.style.isBold)]"); }
    check("interpolated spans", s, "[a |false][B|true][ c |false][3|false]");
    check("line width", "\(line.width)", "7");
    let t: Text = "one\ntwo \(Style.red("x"))";
    check("text lines", "\(t.height) \(t.width)", "2 5");
    let wide: Line = "日本";
    check("wide width", "\(wide.width)", "4");
}

func checkBuffer() {
    var b = Buffer(area: Rect(x: 0, y: 0, width: 8, height: 2));
    let l: Line = "hi \(Style.bold("日本")) yo";
    let _ = b.write(line: l, area: b.area, row: 0);
    let c: Line = "mid";
    let _ = b.write(line: c.aligned(.Center), area: b.area, row: 1);
    check("buffer write and clip", picture(b), "hi 日本 /  mid   ");
    let right: Line = "end";
    var r = Buffer(area: Rect(x: 0, y: 0, width: 6, height: 1));
    let _ = r.write(line: right.aligned(.Right), area: r.area, row: 0);
    check("right aligned", picture(r), "   end");
    var o = Buffer(area: Rect(x: 2, y: 1, width: 3, height: 1));
    o.setCell(column: 0, row: 0, symbol: "x", style: Style());
    o.setCell(column: 3, row: 1, symbol: "y", style: Style());
    check("writes outside are ignored", picture(o), " y ");
    // A wide character that doesn't fit is left out, not cut in half.
    var w = Buffer(area: Rect(x: 0, y: 0, width: 3, height: 1));
    let _ = w.write(text: "a日本", column: 0, row: 0, width: 3, style: Style());
    check("wide char at edge", picture(w), "a日");
}

func checkDiff() {
    var a = Buffer(area: Rect(x: 0, y: 0, width: 4, height: 2));
    let _ = a.write(text: "ab", column: 0, row: 0, width: 4, style: Style());
    var tracker = CursorTracker(row: 0, column: 0, absolute: true, style: Style());
    let none: Buffer? = null;
    check("full draw", visible(renderDiff(a, none, tracker)), "ab  ^[[2;1H    ");
    var b = a.clone();
    b.setCell(column: 2, row: 1, symbol: "z", style: Style.bold);
    let prev: Buffer? = .Some(a.clone());
    check("absolute diff", visible(renderDiff(b, prev, tracker)), "^[[2;3H^[[0m^[[1mz^[[0m");
    var rel = CursorTracker(row: 0, column: 4, absolute: false, style: Style());
    check("relative diff", visible(renderDiff(b, prev, rel)), "^[[1B\r^[[2C^[[0m^[[1mz^[[0m");
    check("no change", renderDiff(a, prev, tracker), "");
}

func checkInput() {
    check("plain keys", events("ab", false), "[key a][key b]");
    check("enter tab backspace", events("\r\t\u{7f}", false), "[key Enter][key Tab][key Backspace]");
    check("ctrl", events("\u{3}\u{1}", false), "[key Ctrl+C][key Ctrl+A]");
    check("arrows", events("\u{1b}[A\u{1b}[B\u{1b}OC\u{1b}[D", false), "[key Up][key Down][key Right][key Left]");
    check("tilde keys", events("\u{1b}[3~\u{1b}[5~\u{1b}[15~", false), "[key Delete][key PageUp][key F5]");
    check("modified arrow", events("\u{1b}[1;5A", false), "[key Up]");
    check("lone esc waits", events("\u{1b}", false), "...");
    check("lone esc flushed", events("\u{1b}", true), "[key Esc]");
    check("split sequence waits", events("x\u{1b}[", false), "[key x]...");
    check("alt", events("\u{1b}x", false), "[key Alt+x]");
    check("utf8", events("é日", false), "[key é][key 日]");
    check("paste", events("\u{1b}[200~hi\nthere\u{1b}[201~", false), "[paste \"hi\nthere\"]");
    check("partial paste waits", events("\u{1b}[200~hi", false), "...");
}

func checkWidgets() {
    var f = Frame(area: Rect(x: 0, y: 0, width: 20, height: 5));
    let p = Paragraph("The quick brown fox jumps over the lazy dog").wrapped().inside(Block.bordered().titled("Fox").withBorder(.Rounded));
    f.render(p, in: f.area);
    check("paragraph in block", picture(f.buffer), "╭Fox───────────────╮/│The quick brown   │/│fox jumps over the│/│lazy dog          │/╰──────────────────╯");
    var long = Frame(area: Rect(x: 0, y: 0, width: 4, height: 2));
    long.render(Paragraph("abcdefg").wrapped(), in: long.area);
    check("hard wrap", picture(long.buffer), "abcd/efg ");
    var s = Frame(area: Rect(x: 0, y: 0, width: 5, height: 2));
    s.render(Paragraph("a\nb\nc").scrolled(by: 1), in: s.area);
    check("scroll", picture(s.buffer), "b    /c    ");
    var popup = Frame(area: Rect(x: 0, y: 0, width: 5, height: 2));
    popup.render(Paragraph("xxxxx\nxxxxx"), in: popup.area);
    popup.render(Clear(), in: Rect(x: 1, y: 0, width: 3, height: 2));
    check("clear", picture(popup.buffer), "x   x/x   x");

    var g = Frame(area: Rect(x: 0, y: 0, width: 10, height: 3));
    g.render(ProgressBar(ratio: 0.43), in: Rect(x: 0, y: 0, width: 10, height: 1));
    g.render(ProgressBar(done: 1, total: 2).labeled("50%"), in: Rect(x: 0, y: 1, width: 10, height: 1));
    g.render(Spinner.dots().atFrame(3).labeled("load"), in: Rect(x: 0, y: 2, width: 10, height: 1));
    check("progress and spinner", picture(g.buffer), "████▎░░░░░/███50%░░░░/⠸ load    ");
    check("spinner timing", Spinner.line().at(Duration.milliseconds(270)).symbol, "-");

    var h = Frame(area: Rect(x: 0, y: 0, width: 12, height: 3));
    var ls = ListState(selected: 3);
    h.render(List(items: ["a", "b", "c", "d", "e"]).highlighted(Style.reverse, symbol: "> "), in: h.area, state: ls);
    check("list scrolls to selection", picture(h.buffer), "  b         /  c         /> d         ");
    check("list offset", "\(ls.offset)", "1");
    ls.selectNext(count: 5);
    ls.selectNext(count: 5);
    check("select wraps", "\(ls.selected)", "Some(0)");

    var t = Frame(area: Rect(x: 0, y: 0, width: 16, height: 3));
    var ts = ListState();
    let table = Table(rows: [["ls", "list files"], ["cd", "change dir"]], widths: [.Length(3), .Fill(1)]).withHeader(["Cmd", "Does"]);
    t.render(table, in: t.area, state: ts);
    check("table", picture(t.buffer), "Cmd Does        /ls  list files  /cd  change dir  ");

    var i = Frame(area: Rect(x: 0, y: 0, width: 6, height: 1));
    var st = TextInputState();
    for c in "hello world".chars { let _ = st.handle(Event.Key(.Char(c))); }
    let _ = st.handle(Event.Key(.Ctrl('w')));
    let _ = st.handle(Event.Key(.Left));
    i.render(TextInput(), in: i.area, state: st);
    check("text input", "\(picture(i.buffer))|\(st.text)|\(st.cursor)", "hello |hello |5");
    let _ = st.handle(Event.Key(.End));
    for c in "there".chars { let _ = st.handle(Event.Key(.Char(c))); }
    i.render(TextInput(), in: i.area, state: st);
    check("text input scrolls", picture(i.buffer), "there ");
    var m = Frame(area: Rect(x: 0, y: 0, width: 6, height: 1));
    var pw = TextInputState(text: "abc");
    m.render(TextInput().masked("*"), in: m.area, state: pw);
    check("masked", picture(m.buffer), "***   ");
    if let some (x, _) = pw.cursorPosition { check("masked cursor", "\(x)", "3"); }
}

@main
func main() -> Int64 {
    checkLayout();
    checkText();
    checkBuffer();
    checkDiff();
    checkInput();
    checkWidgets();
    0
}
