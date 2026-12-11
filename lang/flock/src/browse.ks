// flock browse (and bare `flock` in a terminal): a fullscreen package
// browser with three tabs.
//
//   Search        type to search every store; Enter adds the highlighted
//                 package (or every marked one), Ctrl+S marks, Ctrl+V picks
//                 a version first
//   Dependencies  what flock.toml asks for and what flock.lock holds;
//                 d removes one
//   Stores        the configured stores; x removes one
//
// There are no threads, so a store request freezes the screen while it
// runs. The browser waits for a pause in typing before it searches, says
// "searching…" first, and keeps every result and package detail it has
// fetched, so going back is instant. Edits go into flock.toml as they are
// made; flock.lock is brought up to date when the browser closes.

module flock.browse

import ansi.(Style, StyleOption)
import tui.(Screen, Block, BorderType, List, ListState, Paragraph, Line, Span, Text, Rect, Constraint, Direction, Event, Key, TextInput, TextInputState)
import flock.error.(FlockError)
import flock.source.(joinPath)
import flock.context.(Project)
import flock.cmd_build.(singleProject)
import flock.cmd_deps.(relock)
import flock.store.(Store, StoreSet, PackageSummary, PackageDetails, removeStore)
import flock.edit.(setEntry, removeEntry, tableKeys, tomlString)
import flock.lock.(LockFile)
import flock.manifest.(readManifest)
import flock.dependency.(DependencySpec)
import clutch.output.(status)

/// How long typing must pause before a search runs.
let searchDelayMs: Int64 = 250

/// Everything the browser shows.
struct BrowserState {
    var project: Project
    var stores: StoreSet
    var tab: Int64
    var query: TextInputState
    /// The query the results are for, and whether a new search is due.
    var searchedFor: String?
    var searchDue: Bool
    var lastKey: Stopwatch
    var results: Array[PackageSummary]
    var cache: [String: Array[PackageSummary]]
    var resultList: ListState
    var marked: Set[String]
    var details: [String: PackageDetails]
    var depList: ListState
    var storeList: ListState
    /// A version picker over the details of this package, when open.
    var picking: String?
    var versionList: ListState
    var message: String
    var changed: Bool
}

/// Runs the browser until the person quits, then updates flock.lock if
/// flock.toml changed.
public func browseCommand() -> () throws FlockError {
    let project = try singleProject();
    var state = BrowserState(
        project: project.clone(), stores: try project.stores(), tab: 0,
        query: TextInputState(), searchedFor: null, searchDue: true, lastKey: Stopwatch.start(),
        results: [], cache: [:], resultList: ListState(selected: 0), marked: [], details: [:],
        depList: ListState(selected: 0), storeList: ListState(selected: 0),
        picking: null, versionList: ListState(selected: 0),
        message: "", changed: false
    );
    match runBrowser(state) {
        .Ok(_) => {},
        .Err(e) => throw FlockError.IoError("terminal: \(e)")
    };
    if state.changed {
        status("Updating", "flock.lock for the changes made in the browser");
        try relock(joinPath(base: project.rootDir, rel: "flock.toml"), false);
    }
    .Ok(())
}

func runBrowser(mutating state: BrowserState) -> () throws IoError {
    var screen = try Screen.fullscreen();
    loop {
        try screen.draw { frame in drawBrowser(frame, state) };
        // Run a due search once typing pauses; draw "searching…" first.
        if state.tab == 0 and state.searchDue and state.lastKey.elapsed.totalMilliseconds >= searchDelayMs {
            state.message = "searching…";
            try screen.draw { frame in drawBrowser(frame, state) };
            runSearch(state);
            try screen.draw { frame in drawBrowser(frame, state) };
        }
        let timeout = if state.searchDue { Duration.milliseconds(searchDelayMs) } else { Duration.seconds(60) };
        guard let some event = try screen.next(timeout: .Some(timeout)) else { continue }
        if not handle(event, state) { break }
    }
    .Ok(())
}

// ============================================================================
// INPUT
// ============================================================================

/// Applies one event. Returns false to quit.
func handle(event: Event, mutating state: BrowserState) -> Bool {
    if state.picking.isSome { return handlePicker(event, state) }
    match event {
        .Key(.Ctrl('c')) => return false,
        .Key(.Tab) => { state.tab = (state.tab + 1) % 3; state.message = ""; return true },
        .Key(.BackTab) => { state.tab = (state.tab + 2) % 3; state.message = ""; return true },
        _ => {}
    };
    if state.tab == 0 { return handleSearch(event, state) }
    if state.tab == 1 { return handleDependencies(event, state) }
    handleStores(event, state)
}

func handleSearch(event: Event, mutating state: BrowserState) -> Bool {
    match event {
        .Key(.Esc) => {
            if state.query.isEmpty { return false }
            state.query.clear();
            state.searchDue = true;
            state.lastKey = Stopwatch.start();
        },
        .Key(.Up) => state.resultList.selectPrevious(count: state.results.count),
        .Key(.Down) => state.resultList.selectNext(count: state.results.count),
        .Key(.PageDown) => { for _ in 0..<10 { state.resultList.selectNext(count: state.results.count); } },
        .Key(.PageUp) => { for _ in 0..<10 { state.resultList.selectPrevious(count: state.results.count); } },
        .Key(.Ctrl('s')) => {
            if let some r = selectedResult(state) {
                if state.marked.contains(r.name) { let _ = state.marked.remove(r.name); } else { state.marked.insert(r.name.clone()); }
            }
        },
        .Key(.Ctrl('v')) => {
            if let some r = selectedResult(state) {
                loadDetails(state, r.name, r.store);
                state.picking = .Some(r.name.clone());
                state.versionList = ListState(selected: 0);
            }
        },
        .Key(.Enter) => addSelected(state, version: null),
        _ => {
            if state.query.handle(event) {
                state.searchDue = true;
                state.lastKey = Stopwatch.start();
            }
        }
    };
    true
}

func handlePicker(event: Event, mutating state: BrowserState) -> Bool {
    let name = state.picking ?? "";
    let count = state.details(name).map({ it.versions.count }) ?? 0;
    match event {
        .Key(.Esc) => state.picking = null,
        .Key(.Up) => state.versionList.selectPrevious(count: count),
        .Key(.Down) => state.versionList.selectNext(count: count),
        .Key(.Enter) => {
            if let some d = state.details(name) {
                let i = state.versionList.selected ?? 0;
                if i < d.versions.count {
                    addPackage(state, name, "^\(d.versions(i).version)");
                }
            }
            state.picking = null;
        },
        _ => {}
    };
    true
}

func handleDependencies(event: Event, mutating state: BrowserState) -> Bool {
    let deps = dependencyRows(state);
    match event {
        .Key(.Esc) => return false,
        .Key(.Char('q')) => return false,
        .Key(.Up) => state.depList.selectPrevious(count: deps.count),
        .Key(.Down) => state.depList.selectNext(count: deps.count),
        .Key(.Char('d')) => {
            let i = state.depList.selected ?? 0;
            if i < deps.count {
                let name = deps(i).0.clone();
                let table = deps(i).1.clone();
                match editManifest(state, { text in removeEntry(text, table: table, key: name).map({ it ?? text }) }) {
                    .Ok(_) => { state.message = "Removed \(name)"; state.changed = true; },
                    .Err(e) => state.message = e.description()
                };
            }
        },
        _ => {}
    };
    true
}

func handleStores(event: Event, mutating state: BrowserState) -> Bool {
    let count = state.stores.stores.count;
    match event {
        .Key(.Esc) => return false,
        .Key(.Char('q')) => return false,
        .Key(.Up) => state.storeList.selectPrevious(count: count),
        .Key(.Down) => state.storeList.selectNext(count: count),
        .Key(.Char('x')) => {
            let i = state.storeList.selected ?? 0;
            if i < count {
                let name = state.stores.stores(i).name.clone();
                match removeStore(name) {
                    .Ok(true) => {
                        state.message = "Removed store \(name)";
                        if let .Ok(s) = state.project.stores() { state.stores = s; }
                        state.cache = [:];
                        state.searchDue = true;
                    },
                    .Ok(false) => state.message = "\(name) is built in and can't be removed",
                    .Err(e) => state.message = e.description()
                };
            }
        },
        _ => {}
    };
    true
}

// ============================================================================
// ACTIONS
// ============================================================================

/// Searches every store for the current query, from the cache when it can.
func runSearch(mutating state: BrowserState) {
    let query = state.query.text;
    state.searchDue = false;
    if let some cached = state.cache(query) {
        state.results = cached.clone();
    } else {
        var found = Array[PackageSummary]();
        var failures = Array[String]();
        for store in state.stores.stores {
            match store.search(query) {
                .Ok(list) => { for r in list { found.append(r.clone()); } },
                .Err(_) => failures.append(store.name.clone())
            };
        }
        state.results = found.clone();
        state.cache(query.clone()) = found;
        state.message = if failures.isEmpty { "" } else { "couldn't search: \(failures.joined(by: ", "))" };
    }
    if state.message == "searching…" { state.message = ""; }
    state.searchedFor = .Some(query);
    state.resultList = ListState(selected: 0);
}

/// Adds the marked packages, or the highlighted one.
func addSelected(mutating state: BrowserState, version version: String?) {
    if not state.marked.isEmpty {
        var names = Array[String]();
        for n in state.marked { names.append(n.clone()); }
        for name in names {
            let store = storeOf(state, name);
            loadDetails(state, name, store);
            addPackage(state, name, newestRequirement(state, name));
        }
        state.marked = [];
        return
    }
    guard let some r = selectedResult(state) else { return }
    loadDetails(state, r.name, r.store);
    addPackage(state, r.name, newestRequirement(state, r.name));
}

/// Writes `name = requirement` into `[dependencies]`.
func addPackage(mutating state: BrowserState, name: String, requirement: String) {
    let pinned = storeOf(state, name);
    let value = if pinned == "default" { tomlString(requirement) } else { "{ version = \(tomlString(requirement)), store = \(tomlString(pinned)) }" };
    match editManifest(state, { text in setEntry(text, table: "dependencies", key: name, value: value) }) {
        .Ok(_) => { state.message = "Added \(name) \(requirement)"; state.changed = true; },
        .Err(e) => state.message = e.description()
    };
}

/// Applies `edit` to flock.toml and saves it.
func editManifest(state: BrowserState, edit: (String) -> String throws FlockError) -> () throws FlockError {
    let path = joinPath(base: state.project.rootDir, rel: "flock.toml");
    let text = match File.readText(Path(path)) {
        .Ok(t) => t,
        .Err(e) => throw FlockError.IoError("cannot read \(path): \(e)")
    };
    let edited = try edit(text);
    match File.writeText(Path(path), edited) {
        .Ok(_) => .Ok(()),
        .Err(e) => .Err(FlockError.IoError("cannot write \(path): \(e)"))
    }
}

/// Fetches and keeps a package's details, if not already kept.
func loadDetails(mutating state: BrowserState, name: String, storeName: String) {
    if state.details(name).isSome { return }
    guard let .Ok(store) = state.stores.named(storeName) else { return }
    match store.details(of: name) {
        .Ok(some d) => state.details(name.clone()) = d,
        .Ok(null) => {},
        .Err(e) => state.message = e.description()
    };
}

/// `^<newest release>` from the kept details or the search result.
func newestRequirement(state: BrowserState, name: String) -> String {
    if let some d = state.details(name) {
        for v in d.versions {
            if not v.version.isPreRelease { return "^\(v.version)" }
        }
        if let some first = d.versions.first { return "^\(first.version)" }
    }
    for r in state.results {
        if r.name == name { return "^\(r.version)" }
    }
    "*"
}

func storeOf(state: BrowserState, name: String) -> String {
    for r in state.results {
        if r.name == name { return r.store.clone() }
    }
    "default"
}

func selectedResult(state: BrowserState) -> PackageSummary? {
    let i = state.resultList.selected ?? 0;
    if i < state.results.count { .Some(state.results(i).clone()) } else { null }
}

/// `(name, table, label)` for every dependency in flock.toml, with the
/// locked version where there is one.
func dependencyRows(state: BrowserState) -> Array[(String, String, String)] {
    var rows = Array[(String, String, String)]();
    let path = joinPath(base: state.project.rootDir, rel: "flock.toml");
    let text = File.readText(Path(path)) ?? "";
    let lock = LockFile.read(state.project.lockPath) ?? LockFile();
    let manifest = readManifest(state.project.rootDir).ok();
    for table in ["dependencies", "dev-dependencies"] {
        for key in tableKeys(text, table: table) {
            var requirement = "";
            if let some m = manifest {
                let list = if table == "dependencies" { m.dependencies.clone() } else { m.devDependencies.clone() };
                for d in list {
                    if d.name != key { continue }
                    requirement = match d.spec {
                        .Registry(req) => "\(req)",
                        .Path(p) => "path \(p)"
                    };
                }
            }
            let locked = lock.registryEntry(key).map({ "locked \(it.version)" }) ?? "";
            let dev = if table == "dev-dependencies" { "  (dev)" } else { "" };
            rows.append((key.clone(), table.clone(), "\(key)  \(requirement)  \(locked)\(dev)"));
        }
    }
    rows
}

// ============================================================================
// DRAWING
// ============================================================================

func drawBrowser(mutating frame: tui.Frame, state: BrowserState) {
    let rows = frame.area.split(.Vertical, [.Length(1), .Fill(1), .Length(1), .Length(1)]);
    // Tabs.
    var spans = [Span(content: " flock · \(state.project.package.name) \(state.project.package.version)   ", style: Style.bold)];
    for (i, name) in ["Search", "Dependencies", "Stores"].iter().enumerate() {
        let style: Style = if i == state.tab { [.Black, .Bg(.Cyan), .Bold] } else { Style.dim };
        spans.append(Span(content: " \(name) ", style: style));
        spans.append(Span(content: " ", style: Style()));
    }
    frame.render(Paragraph(Text(lines: [Line(spans: spans)])), in: rows(0));

    if state.tab == 0 { drawSearch(frame, rows(1), state); }
    else if state.tab == 1 { drawDependencies(frame, rows(1), state); }
    else { drawStores(frame, rows(1), state); }

    frame.render(Paragraph(Text(text: state.message.clone())).styled(Style.yellow), in: rows(2));
    let keys = if state.picking.isSome { "↑↓ move · ⏎ add this version · Esc back" }
        else if state.tab == 0 { "type to search · ↑↓ move · ⏎ add · ^S mark · ^V version · Tab next tab · Esc quit" }
        else if state.tab == 1 { "↑↓ move · d remove · Tab next tab · q quit" }
        else { "↑↓ move · x remove store · add with `flock store add` · Tab next tab · q quit" };
    frame.render(Paragraph(Text(text: keys)).styled(Style.dim), in: rows(3));
}

func drawSearch(mutating frame: tui.Frame, area: Rect, state: BrowserState) {
    let parts = area.split(.Vertical, [.Length(3), .Fill(1)]);
    let input = TextInput().placeholder(Line(text: "search packages", style: Style.dim));
    let inputBlock = Block.bordered().titled(" Search ").withBorder(.Rounded);
    frame.render(inputBlock, in: parts(0));
    var inputState = state.query;
    frame.render(input, in: parts(0).inset(by: 1), state: inputState);
    if let some (cx, cy) = inputState.cursorPosition { frame.setCursor(column: cx, row: cy); }

    let panes = parts(1).split(.Horizontal, [.Percent(45), .Fill(1)]);
    var items = Array[Line]();
    for r in state.results {
        let mark = if state.marked.contains(r.name) { "◆ " } else { "  " };
        let added = if isDependency(state, r.name) { " ✓" } else { "" };
        items.append(Line(spans: [
            Span(content: mark, style: Style.yellow),
            Span(content: r.name.clone(), style: Style.bold),
            Span(content: "  \(r.version)\(added)", style: Style.dim)
        ]));
    }
    let title = match state.searchedFor {
        some q => if q.isEmpty { " Packages " } else { " Results for \"\(q)\" " },
        null => " Packages "
    };
    var listState = state.resultList;
    frame.render(List(items: items).highlighted(Style.cyan, symbol: "› ").inside(Block.bordered().titled(title).withBorder(.Rounded)), in: panes(0), state: listState);

    // Details of the highlighted package, or the version picker.
    var lines = Array[Line]();
    if let some r = selectedResult(state) {
        lines.append(Line(spans: [Span(content: r.name.clone(), style: Style.bold), Span(content: " \(r.version)", style: Style())]));
        lines.append(Line(text: "store \(r.store)", style: Style.dim));
        lines.append(Line(text: ""));
        if not r.description.isEmpty { lines.append(Line(text: r.description.clone())); lines.append(Line(text: "")); }
        if let some d = state.details(r.name) {
            if let some l = d.license { lines.append(Line(text: "License   \(l)")); }
            if let some repo = d.repository { lines.append(Line(text: "Repo      \(repo)")); }
            var shown = Array[String]();
            for v in d.versions {
                if shown.count == 6 { shown.append("…"); break }
                shown.append("\(v.version)");
            }
            lines.append(Line(text: "Versions  \(shown.joined(by: "  "))"));
            if let some newest = d.versions.first {
                if not newest.dependencies.isEmpty {
                    lines.append(Line(text: "Depends   \(newest.dependencies.map({ "\(it.0) \(it.1)" }).joined(by: ", "))"));
                }
            }
        } else {
            lines.append(Line(text: "^V shows its versions", style: Style.dim));
        }
    } else if state.searchedFor.isSome {
        lines.append(Line(text: "Nothing matches.", style: Style.dim));
    }
    let detailBlock = Block.bordered().titled(" Details ").withBorder(.Rounded).padded(1);
    frame.render(Paragraph(Text(lines: lines)).wrapped().inside(detailBlock), in: panes(1));

    if let some name = state.picking {
        var versions = Array[Line]();
        if let some d = state.details(name) {
            for v in d.versions { versions.append(Line(text: "\(v.version)")); }
        }
        let popup = centered(panes(1), width: 30, height: 12);
        var pickState = state.versionList;
        frame.render(Block().styled(Style()), in: popup);
        frame.render(List(items: versions).highlighted(Style.cyan, symbol: "› ").inside(Block.bordered().titled(" Version of \(name) ").withBorder(.Double)), in: popup, state: pickState);
    }
}

func drawDependencies(mutating frame: tui.Frame, area: Rect, state: BrowserState) {
    var items = Array[Line]();
    for (_, _, label) in dependencyRows(state) { items.append(Line(text: label.clone())); }
    if items.isEmpty { items.append(Line(text: "No dependencies yet: add some from the Search tab", style: Style.dim)); }
    var listState = state.depList;
    frame.render(List(items: items).highlighted(Style.cyan, symbol: "› ").inside(Block.bordered().titled(" Dependencies ").withBorder(.Rounded)), in: area, state: listState);
}

func drawStores(mutating frame: tui.Frame, area: Rect, state: BrowserState) {
    var items = Array[Line]();
    for (i, s) in state.stores.stores.iter().enumerate() {
        let marker = if i == 0 { "● " } else { "  " };
        items.append(Line(spans: [Span(content: marker, style: Style.green), Span(content: s.name.clone(), style: Style.bold), Span(content: "  \(s.address)  \(s.authDescription)", style: Style.dim)]));
    }
    var listState = state.storeList;
    frame.render(List(items: items).highlighted(Style.cyan, symbol: "› ").inside(Block.bordered().titled(" Stores (searched in this order) ").withBorder(.Rounded)), in: area, state: listState);
}

/// A `width` × `height` rect centered in `area`, clipped to it.
func centered(area: Rect, width width: Int64, height height: Int64) -> Rect {
    let w = if width < area.width { width } else { area.width };
    let h = if height < area.height { height } else { area.height };
    Rect(x: area.x + (area.width - w) / 2, y: area.y + (area.height - h) / 2, width: w, height: h)
}

/// True if flock.toml already depends on `name`.
func isDependency(state: BrowserState, name: String) -> Bool {
    let text = File.readText(Path(joinPath(base: state.project.rootDir, rel: "flock.toml"))) ?? "";
    tableKeys(text, table: "dependencies").contains(name) or tableKeys(text, table: "dev-dependencies").contains(name)
}
