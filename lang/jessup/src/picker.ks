// Bare `jessup` in a terminal: a fullscreen list of the installed
// toolchains. A key picks an action; the screen closes and the action runs
// as the matching command would, so its output and prompts look the same.

module jessup.picker

import ansi.(Style)
import tui.(Screen, Block, BorderType, List, ListState, Paragraph, Line, Span, Text, Rect, Constraint, Direction, Event, Key)
import clutch.output.(formatBytes)
import jessup.error.(JessupError)
import jessup.config.(readConfig)
import jessup.toolchain.(Toolchain, installedToolchains, directorySize)
import jessup.proxy.(activeRequest, currentDirectory)

/// What the person chose.
public enum PickerAction {
    case SetDefault(String)
    case Remove(String)
    case Update
    case Install
    case Quit
}

/// Shows the picker until a key picks an action.
public func runPicker() -> PickerAction throws JessupError {
    let all = try installedToolchains();
    let current = readConfig().defaultChannel;
    let here = activeRequest(currentDirectory(), null);
    var rows = Array[Line]();
    var start: Int64 = 0;
    for (i, tc) in all.iter().enumerate() {
        if tc.name == current { start = i; }
        let mark = if tc.name == current { "* " } else { "  " };
        let tag = if tc.record.tag.isEmpty { "" } else { "  \(tc.record.tag)" };
        rows.append(Line(spans: [
            Span(content: mark, style: Style.green),
            Span(content: pad(tc.name, 28), style: Style.bold),
            Span(content: "\(pad(tc.channel, 9))\(pad(formatBytes(directorySize(tc.dir)), 10))\(tag)", style: Style.dim)
        ]));
    }
    if rows.isEmpty { rows.append(Line(text: "No toolchains installed: press i to install one", style: Style.dim)); }
    let context = match here {
        some r => "In this directory: \(r.spec), from \(r.source)",
        null => "No toolchain selected in this directory"
    };

    var list = ListState(selected: start);
    let result = pickLoop(rows, context, all, list);
    match result {
        .Ok(action) => .Ok(action),
        .Err(e) => throw JessupError.IoError("terminal: \(e)")
    }
}

func pickLoop(rows: Array[Line], context: String, all: Array[Toolchain], mutating list: ListState) -> PickerAction throws IoError {
    var screen = try Screen.fullscreen();
    loop {
        try screen.draw { frame in
            let parts = frame.area.split(.Vertical, [.Length(1), .Fill(1), .Length(1)]);
            frame.render(Paragraph(Text(lines: [Line(spans: [Span(content: " jessup ", style: [.Black, .Bg(.Cyan), .Bold]), Span(content: "  \(context)", style: Style.dim)])])), in: parts(0));
            var shown = list;
            frame.render(List(items: rows).highlighted(Style.cyan, symbol: "› ").inside(Block.bordered().titled(" Toolchains (* default) ").withBorder(.Rounded)), in: parts(1), state: shown);
            frame.render(Paragraph(Text(text: "↑↓ move · ⏎ make default · d remove · u update all · i install · q quit")).styled(Style.dim), in: parts(2));
        };
        guard let some event = try screen.next(timeout: null) else { continue }
        let index = list.selected ?? -1;
        let selected: String? = if index >= 0 and index < all.count { .Some(all(index).name.clone()) } else { null };
        match event {
            .Key(.Up) => list.selectPrevious(count: all.count),
            .Key(.Down) => list.selectNext(count: all.count),
            .Key(.Char('k')) => list.selectPrevious(count: all.count),
            .Key(.Char('j')) => list.selectNext(count: all.count),
            .Key(.Enter) => { if let some name = selected { return .Ok(.SetDefault(name)) } },
            .Key(.Char('d')) => { if let some name = selected { return .Ok(.Remove(name)) } },
            .Key(.Char('u')) => return .Ok(.Update),
            .Key(.Char('i')) => return .Ok(.Install),
            .Key(.Char('q')) => return .Ok(.Quit),
            .Key(.Esc) => return .Ok(.Quit),
            .Key(.Ctrl('c')) => return .Ok(.Quit),
            _ => {}
        };
    }
}

/// `text` padded with spaces to `width` characters.
func pad(text: String, width: Int64) -> String {
    var out = text.clone();
    var n = width - text.chars.count;
    if n < 1 { n = 1; }
    while n > 0 { out.append(" "); n = n - 1; }
    out
}
