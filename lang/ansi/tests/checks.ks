// Behavior checks for ansi: styles and their SGR codes, chaining, colors and
// downsampling, profile detection, escape parsing, and the Terminal writer.

module ansi_tests

import std.streams.(Buffer)
import ansi.(StyledRun, styledRuns, Color, Style, StyleOption, Styled, Cursor, Erase, ColorProfile, TerminalEnvironment, Terminal, Token, tokens, strip, visibleWidth)

func check(name: String, got: String, want: String) {
    if got == want { print("PASS \(name)\n"); } else { print("FAIL \(name)\n  got  \(visible(got))\n  want \(visible(want))\n"); }
}

func checkBool(name: String, got: Bool, want: Bool) {
    check(name, "\(got)", "\(want)")
}

/// ESC shown as `^[` so failures are readable.
func visible(text: String) -> String {
    var s = "";
    for c in text.chars {
        if c == '\u{1b}' { s.append("^["); } else { s.append(char: c); }
    }
    s
}

/// `text` written through a Terminal with `profile`, as `^[`-escaped text.
func through(text: String, profile: ColorProfile) -> String {
    var t = Terminal(wrapping: Buffer(), profile: profile);
    let _ = t.write(text: text);
    let out = t.intoInner();
    visible(out.toText() ?? "<invalid utf8>")
}

func env(term: String?, colorTerm: String?) -> TerminalEnvironment {
    var e = TerminalEnvironment();
    e.term = term;
    e.colorTerm = colorTerm;
    e
}

func profileName(p: ColorProfile) -> String {
    match p {
        .Plain => "plain",
        .NoColor => "nocolor",
        .Basic => "basic",
        .Extended => "extended",
        .TrueColor => "truecolor"
    }
}

func checkStyles() {
    let info: Style = [.White, .Bold];
    check("literal prefix", visible(info.prefix), "^[[1;37m");
    check("literal suffix", visible(info.suffix), "^[[22;39m");
    check("call syntax", visible("\(info("hello"))"), "^[[1;37mhello^[[22;39m");
    check("plain style", visible("\(Style()("x"))"), "x");
    checkBool("isPlain", Style().isPlain, true);
    checkBool("not plain", info.isPlain, false);

    let all: Style = [.Bold, .Dim, .Italic, .Underline, .Blink, .Reverse, .Hidden, .Strikethrough];
    check("all attributes on", visible(all.prefix), "^[[1;2;3;4;5;7;8;9m");
    check("all attributes off", visible(all.suffix), "^[[22;23;24;25;27;28;29m");

    let bg: Style = [.Fg(.Black), .Bg(.BrightYellow)];
    check("bright background", visible(bg.prefix), "^[[30;103m");
    let redThenBlue: Style = [.Red, .Blue];
    check("later color wins", visible(redThenBlue.prefix), "^[[34m");
    check("gray", visible(Style.gray.prefix), "^[[90m");
    check("chained style", visible(Style.bold.adding(.Red).background(.Indexed(17)).prefix), "^[[1;31;48;5;17m");
    check("merged", visible(Style.red.merged(with: [.Bold, .Blue]).prefix), "^[[1;34m");
}

func checkStyled() {
    let error: Style = [.Red, .Bold];
    check("combined style", visible("\(error("error"))"), "^[[1;31merror^[[22;39m");
    check("restyle merges", visible("\(Style.red("x").styled(with: Style.bold))"), "^[[1;31mx^[[22;39m");
    check("number", visible("\(Style.underline(42))"), "^[[4m42^[[24m");
    check("foreground", visible("\(Style().foreground(.Rgb(r: 1, g: 2, b: 3))("x"))"), "^[[38;2;1;2;3mx^[[39m");
    check("format spec pads text", visible("[\(Style.red("ab"):>4)]"), "[^[[31m  ab^[[39m]");
    check("nesting keeps outer", visible("\(Style.bold("a \(Style.red("b")) c"))"), "^[[1ma ^[[31mb^[[39m c^[[22m");
    check("link", visible("\(Style.plain("docs").link(to: "https://x.dev"))"), "^[]8;;https://x.dev^[\\docs^[]8;;^[\\");
    check("styled link", visible("\(Style.underline("docs").link(to: "u"))"), "^[]8;;u^[\\^[[4mdocs^[[24m^[]8;;^[\\");
}

func checkColors() {
    checkBool("hex 6", Color.hex("#ff8800") == Color.Rgb(r: 255, g: 136, b: 0), true);
    checkBool("hex no hash", Color.hex("FF8800") == Color.Rgb(r: 255, g: 136, b: 0), true);
    checkBool("hex 3", Color.hex("#f80") == Color.Rgb(r: 255, g: 136, b: 0), true);
    checkBool("hex bad digit", Color.hex("#ff88zz") == null, true);
    checkBool("hex bad length", Color.hex("#ff88") == null, true);

    let orange = Style().foreground(.Rgb(r: 255, g: 136, b: 0))("x");
    check("rgb to 256", through("\(orange)", .Extended), "^[[38;5;208mx^[[39m");
    check("rgb to 16", through("\(orange)", .Basic), "^[[33mx^[[39m");
    check("gray rgb to 256", through("\(Style().foreground(.Rgb(r: 128, g: 128, b: 128))("x"))", .Extended), "^[[38;5;244mx^[[39m");
    check("indexed to 16", through("\(Style().background(.Indexed(196))("x"))", .Basic), "^[[101mx^[[49m");
    check("named stays", through("\(Style.red("x"))", .Basic), "^[[31mx^[[39m");
}

func checkProfiles() {
    let none = TerminalEnvironment();
    check("pipe is plain", profileName(ColorProfile.detect(false, none)), "plain");
    check("terminal is basic", profileName(ColorProfile.detect(true, none)), "basic");
    check("256color", profileName(ColorProfile.detect(true, env("xterm-256color", null))), "extended");
    check("truecolor", profileName(ColorProfile.detect(true, env("xterm-256color", "truecolor"))), "truecolor");
    check("24bit", profileName(ColorProfile.detect(true, env(null, "24bit"))), "truecolor");
    check("dumb", profileName(ColorProfile.detect(true, env("dumb", null))), "plain");

    var noColor = env("xterm-256color", "truecolor");
    noColor.noColor = "1";
    check("NO_COLOR", profileName(ColorProfile.detect(true, noColor)), "nocolor");
    noColor.noColor = "";
    check("empty NO_COLOR ignored", profileName(ColorProfile.detect(true, noColor)), "truecolor");

    var forced = TerminalEnvironment();
    forced.cliColorForce = "1";
    check("CLICOLOR_FORCE on pipe", profileName(ColorProfile.detect(false, forced)), "basic");
    forced.cliColorForce = "0";
    check("CLICOLOR_FORCE=0", profileName(ColorProfile.detect(false, forced)), "plain");
    var force3 = TerminalEnvironment();
    force3.forceColor = "3";
    check("FORCE_COLOR=3", profileName(ColorProfile.detect(false, force3)), "truecolor");
    force3.forceColor = "2";
    check("FORCE_COLOR=2", profileName(ColorProfile.detect(false, force3)), "extended");
}

func checkParsing() {
    let styled = "\(Style.bold("hi")) \(Cursor.Up(1))\(Style.plain("link").link(to: "u"))";
    check("strip", strip(styled), "hi link");
    check("strip plain", strip("no escapes"), "no escapes");
    checkBool("visible width", visibleWidth(of: "\(Style.red("\u{65E5}\u{672C}"))") == 4, true);

    let ts = tokens(of: "\u{1b}[1mhi\u{1b}[22m!");
    checkBool("token count", ts.count == 4, true);
    checkBool("token 0", ts(0) == Token.Escape("\u{1b}[1m"), true);
    checkBool("token 1", ts(1) == Token.Text("hi"), true);
    checkBool("token 3", ts(3) == Token.Text("!"), true);
    let unfinished = tokens(of: "a\u{1b}[3");
    checkBool("unfinished escape", unfinished.count == 2 and unfinished(1) == Token.Escape("\u{1b}[3"), true);
    let osc = tokens(of: "\u{1b}]0;title\u{7}x");
    checkBool("OSC with BEL", osc.count == 2 and osc(0) == Token.Escape("\u{1b}]0;title\u{7}"), true);
    let runs = styledRuns(of: "a \(Style.bold("b")) \(Style().foreground(.Indexed(208))("c"))\u{1b}[0m!");
    checkBool("runs count", runs.count == 5, true);
    checkBool("run 0 plain", runs(0).text == "a " and runs(0).style.isPlain, true);
    checkBool("run 1 bold", runs(1).text == "b" and runs(1).style == Style.bold, true);
    checkBool("run 3 indexed", runs(3).text == "c" and runs(3).style == Style().foreground(.Indexed(208)), true);
    checkBool("run 4 reset", runs(4).text == "!" and runs(4).style.isPlain, true);
    let parsed = Style().applying(["1", "38", "2", "1", "2", "3", "4"]);
    checkBool("applying rgb", parsed == Style.bold.adding(.Underline).foreground(.Rgb(r: 1, g: 2, b: 3)), true);
    check("two-byte escape stripped", strip("\(Cursor.Save)x\(Cursor.Restore)"), "x");
}

func checkTerminal() {
    let text = "\(Style.bold.adding(.Red)("a")) \(Cursor.Up(1))\(Erase.Line)";
    check("truecolor passes", through(text, .TrueColor), "^[[1;31ma^[[22;39m ^[[1A^[[2K");
    check("plain strips all", through(text, .Plain), "a ");
    check("nocolor keeps attributes", through(text, .NoColor), "^[[1ma^[[22m ^[[1A^[[2K");
    check("nocolor drops color-only", through("\(Style.red("a"))", .NoColor), "a");
    check("reset kept", through("\u{1b}[mx\u{1b}[0m", .NoColor), "^[[mx^[[0m");
    check("underline color basic", through("\u{1b}[4;58;2;1;2;3mx", .Basic), "^[[4mx");
    check("underline color 256", through("\u{1b}[4;58;2;255;136;0mx", .Extended), "^[[4;58;5;208mx");

    // A sequence split across writes.
    var t = Terminal(wrapping: Buffer(), profile: .Basic);
    let _ = t.write(text: "a\u{1b}[38;2;25");
    let _ = t.write(text: "5;136;0mb");
    let out = t.intoInner();
    check("split sequence", visible(out.toText() ?? ""), "a^[[33mb");
}

func checkEscapes() {
    check("move to", visible("\(Cursor.MoveTo(row: 0, column: 4))"), "^[[1;5H");
    check("column", visible("\(Cursor.Column(0))"), "^[[1G");
    check("hide", visible("\(Cursor.Hide)"), "^[[?25l");
    check("erase line", visible("\(Erase.Line)"), "^[[2K");
    check("erase to end", visible("\(Erase.ToScreenEnd)"), "^[[0J");
}

@main
func main() -> Int64 {
    checkStyles();
    checkStyled();
    checkColors();
    checkProfiles();
    checkParsing();
    checkTerminal();
    checkEscapes();
    0
}
