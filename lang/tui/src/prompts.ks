// Prompts: ask one question inline, then leave a one-line summary of the
// answer behind.

module tui

import ansi.(Style)

/// The marker before a question, and its answered form.
func questionLine(question: &String, answer: &Line) -> Line {
    var spans = Array[Span]();
    spans.append(Span(content: "? ", style: Style.green));
    spans.append(Span(content: question.clone(), style: Style.bold));
    spans.append(Span(content: " ", style: Style()));
    for s in answer.spans { spans.append(s.clone()); }
    Line(spans: spans)
}

/// Replaces the prompt with `summary`, or erases it when `summary` is null.
func finishPrompt(mutating screen: Screen, summary: Line?) -> Result[(), IoError] {
    try screen.clear();
    guard let some line = summary else { return .Ok(()) }
    var text = String();
    for s in line.spans {
        let style = s.style;
        text.append("\(style(s.content))");
    }
    try screen.printAbove(text);
    screen.clear()
}

/// Whether `event` cancels a prompt: Esc or Ctrl+C.
func isCancel(event: &Event) -> Bool {
    match event {
        .Key(.Esc) => true,
        .Key(.Ctrl(c)) => c == 'c' or c == 'd',
        _ => false
    }
}

/// A yes/no question.
///
/// # Examples
///
/// ```
/// match try Confirm("Delete 3 files?").defaulting(to: false).ask() {
///     some true => deleteFiles(),
///     _ => println("kept them")
/// };
/// ```
public struct Confirm {
    public var question: String
    /// The answer Enter gives.
    public var defaultAnswer: Bool

    public init(question: String) {
        self.question = question;
        self.defaultAnswer = true;
    }

    /// With Enter answering `answer`.
    public consuming func defaulting(to answer: Bool) -> Confirm {
        var c = self;
        c.defaultAnswer = answer;
        c
    }

    /// Asks. `y` or `n` answers, Enter takes the default; `null` if the
    /// user cancels with Esc or Ctrl+C.
    public func ask() -> Result[Bool?, IoError] {
        var screen = try Screen.inline(height: 1);
        let hint: Line = if self.defaultAnswer { Line(text: "(Y/n)", style: Style.dim) } else { Line(text: "(y/N)", style: Style.dim) };
        var answer: Bool? = null;
        loop {
            try screen.draw { frame in
                frame.buffer.write(line: questionLine(self.question, hint), area: frame.area, row: 0);
            };
            guard let some event = try screen.next(timeout: null) else { continue; }
            if isCancel(event) { break; }
            match event {
                .Key(.Enter) => { answer = .Some(self.defaultAnswer); break; },
                .Key(.Char(c)) => {
                    if c == 'y' or c == 'Y' { answer = .Some(true); break; }
                    if c == 'n' or c == 'N' { answer = .Some(false); break; }
                },
                _ => {}
            };
        }
        let summary: Line? = match answer {
            some true => .Some(questionLine(self.question, Line(text: "yes", style: Style.cyan))),
            some false => .Some(questionLine(self.question, Line(text: "no", style: Style.cyan))),
            null => null
        };
        try finishPrompt(screen, summary);
        .Ok(answer)
    }
}

/// Pick one option from a list with the arrow keys.
///
/// # Examples
///
/// ```
/// let picked = try Select("Pick a color", options: ["red", "green", "blue"]).ask();
/// ```
public struct Select {
    public var prompt: String
    public var options: Array[Line]
    /// The option selected at first.
    public var initial: Int64
    /// The most options shown at once; the rest scroll.
    public var visibleCount: Int64

    public init(prompt: String, options options: Array[Line]) {
        self.prompt = prompt;
        self.options = options;
        self.initial = 0;
        self.visibleCount = 8;
    }

    /// With option `index` selected at first.
    public consuming func startingAt(index: Int64) -> Select {
        var s = self;
        s.initial = index;
        s
    }

    /// Asks. Up and Down (or k and j) move, Enter picks. Returns the
    /// index picked, or `null` if the user cancels or there are no options.
    public func ask() -> Result[Int64?, IoError] {
        if self.options.isEmpty { return .Ok(null) }
        let rows = min(self.options.count, max(self.visibleCount, 1));
        var screen = try Screen.inline(height: rows + 1);
        var state = ListState(selected: clamp(self.initial, 0, self.options.count - 1));
        let list = List(items: self.options.clone()).highlighted(Style.cyan, symbol: "❯ ");
        let hint = Line(text: "↑↓ to move, enter to pick", style: Style.dim);
        var picked: Int64? = null;
        loop {
            try screen.draw { frame in
                let area = frame.area;
                frame.buffer.write(line: questionLine(self.prompt, hint), area: area, row: area.y);
                frame.render(list, in: Rect(x: area.x, y: area.y + 1, width: area.width, height: area.height - 1), state: state);
            };
            guard let some event = try screen.next(timeout: null) else { continue; }
            if isCancel(event) { break; }
            match event {
                .Key(.Up) => state.selectPrevious(count: self.options.count),
                .Key(.Down) => state.selectNext(count: self.options.count),
                .Key(.Char('k')) => state.selectPrevious(count: self.options.count),
                .Key(.Char('j')) => state.selectNext(count: self.options.count),
                .Key(.Tab) => state.selectNext(count: self.options.count),
                .Key(.BackTab) => state.selectPrevious(count: self.options.count),
                .Key(.Enter) => { picked = state.selected; break; },
                _ => {}
            };
        }
        let summary: Line? = match picked {
            some i => .Some(questionLine(self.prompt, self.options(i).styled(with: Style.cyan))),
            null => null
        };
        try finishPrompt(screen, summary);
        .Ok(picked)
    }
}

/// Ask for a line of text.
///
/// # Examples
///
/// ```
/// let name = try Input("Project name").placeholder("my-app").ask();
/// let secret = try Input("Token").masked().ask();
/// ```
public struct Input {
    public var prompt: String
    public var placeholderText: String?
    /// The text Enter gives when the field is empty.
    public var defaultValue: String?
    public var isMasked: Bool

    public init(prompt: String) {
        self.prompt = prompt;
        self.placeholderText = null;
        self.defaultValue = null;
        self.isMasked = false;
    }

    /// Showing `text`, dimmed, while the field is empty.
    public consuming func placeholder(text: String) -> Input {
        var i = self;
        i.placeholderText = .Some(text);
        i
    }

    /// With Enter on an empty field giving `value`, which is also shown as
    /// the placeholder.
    public consuming func defaulting(to value: String) -> Input {
        var i = self;
        i.placeholderText = .Some(value.clone());
        i.defaultValue = .Some(value);
        i
    }

    /// Hiding what is typed, for passwords.
    public consuming func masked() -> Input {
        var i = self;
        i.isMasked = true;
        i
    }

    /// Asks. Returns the text entered, or `null` if the user cancels.
    public func ask() -> Result[String?, IoError] {
        var screen = try Screen.inline(height: 1);
        var state = TextInputState();
        var field = TextInput();
        if let some p = self.placeholderText { field = field.placeholder(Line(text: p.clone())); }
        if self.isMasked { field = field.masked("•"); }
        let label = questionLine(self.prompt, Line(text: ""));
        var answer: String? = null;
        loop {
            try screen.draw { frame in
                let area = frame.area;
                let x = frame.buffer.write(line: label, area: area, row: area.y);
                frame.render(field, in: Rect(x: x, y: area.y, width: area.right - x, height: 1), state: state);
                if let some (cx, cy) = state.cursorPosition { frame.setCursor(column: cx, row: cy); }
            };
            guard let some event = try screen.next(timeout: null) else { continue; }
            if isCancel(event) { break; }
            if let .Key(.Enter) = event {
                if state.isEmpty {
                    if let some d = self.defaultValue { answer = .Some(d.clone()); break; }
                }
                answer = .Some(state.text);
                break;
            }
            let _ = state.handle(event);
        }
        let summary: Line? = match answer {
            some text => {
                let shown = if self.isMasked { spaces(0) + "••••" } else { text.clone() };
                .Some(questionLine(self.prompt, Line(text: shown, style: Style.cyan)))
            },
            null => null
        };
        try finishPrompt(screen, summary);
        .Ok(answer)
    }
}
