//! End-to-end LSP integration tests over stdio.
//!
//! Each test spawns a fresh `kestrel-lsp` binary, sends JSON-RPC messages
//! over stdin/stdout, and asserts on the responses.

use std::io::{BufRead, BufReader, Read as _, Write};
use std::path::PathBuf;
use std::process::{Command, Stdio};
use std::sync::mpsc;
use std::time::Duration;

use serde_json::{Value, json};

// ---------------------------------------------------------------------------
// Harness
// ---------------------------------------------------------------------------

/// Reads LSP messages on a background thread and sends them over a channel.
/// This avoids blocking the test thread on `read_line`.
struct LspClient {
    child: std::process::Child,
    stdin: std::process::ChildStdin,
    rx: mpsc::Receiver<Value>,
    next_id: i64,
}

impl LspClient {
    fn spawn() -> Self {
        let bin = cargo_bin("kestrel-lsp");
        let mut child = Command::new(&bin)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .unwrap_or_else(|e| panic!("failed to spawn {}: {e}", bin.display()));

        let stdin = child.stdin.take().unwrap();
        let stdout = child.stdout.take().unwrap();

        let (tx, rx) = mpsc::channel();
        std::thread::spawn(move || {
            let mut reader = BufReader::new(stdout);
            while let Some(msg) = read_lsp_message(&mut reader) {
                if tx.send(msg).is_err() {
                    break;
                }
            }
        });

        Self {
            child,
            stdin,
            rx,
            next_id: 1,
        }
    }

    fn send(&mut self, msg: &Value) {
        let body = serde_json::to_string(msg).unwrap();
        write!(self.stdin, "Content-Length: {}\r\n\r\n{}", body.len(), body).unwrap();
        self.stdin.flush().unwrap();
    }

    fn request(&mut self, method: &str, params: Value) -> Value {
        let id = self.next_id;
        self.next_id += 1;
        self.send(&json!({"jsonrpc":"2.0","id":id,"method":method,"params":params}));
        self.wait_for_response(id)
    }

    fn notify(&mut self, method: &str, params: Value) {
        self.send(&json!({"jsonrpc":"2.0","method":method,"params":params}));
    }

    fn wait_for_response(&self, id: i64) -> Value {
        let deadline = Duration::from_secs(30);
        let start = std::time::Instant::now();
        loop {
            let remaining = deadline.saturating_sub(start.elapsed());
            if remaining.is_zero() {
                panic!("timeout waiting for response id={id}");
            }
            match self.rx.recv_timeout(remaining) {
                Ok(msg) => {
                    if msg.get("id").and_then(|v| v.as_i64()) == Some(id) {
                        return msg;
                    }
                    // Server notification or different response — skip.
                },
                Err(mpsc::RecvTimeoutError::Timeout) => {
                    panic!("timeout waiting for response id={id}");
                },
                Err(mpsc::RecvTimeoutError::Disconnected) => {
                    panic!("server closed connection while waiting for id={id}");
                },
            }
        }
    }

    /// Wait for server to settle, then send a barrier request and collect
    /// all notifications that arrived before and shortly after the barrier.
    fn flush_notifications(&mut self) -> Vec<Value> {
        std::thread::sleep(Duration::from_secs(2));
        let id = self.next_id;
        self.next_id += 1;
        self.send(
            &json!({"jsonrpc":"2.0","id":id,"method":"textDocument/hover","params":{
                "textDocument":{"uri":"file:///tmp/__flush__.ks"},
                "position":{"line":0,"character":0}
            }}),
        );
        let mut notifications = Vec::new();
        let mut got_barrier = false;
        loop {
            let timeout = if got_barrier {
                Duration::from_millis(500)
            } else {
                Duration::from_secs(30)
            };
            match self.rx.recv_timeout(timeout) {
                Ok(msg) => {
                    if msg.get("id").and_then(|v| v.as_i64()) == Some(id) {
                        got_barrier = true;
                        continue;
                    }
                    notifications.push(msg);
                },
                Err(mpsc::RecvTimeoutError::Timeout) if got_barrier => {
                    return notifications;
                },
                Err(_) => {
                    panic!("timeout in flush_notifications");
                },
            }
        }
    }

    /// Block until the server publishes non-empty diagnostics for `uri` that
    /// satisfy `accept`, and return them. Waits on the actual notification
    /// instead of a fixed sleep, so a slow compile (e.g. a workspace that
    /// pulls in the stdlib) can't race the assertion.
    fn wait_for_diagnostics(&self, uri: &str, accept: impl Fn(&[Value]) -> bool) -> Vec<Value> {
        let deadline = std::time::Instant::now() + Duration::from_secs(120);
        let mut seen = Vec::new();
        loop {
            let remaining = deadline.saturating_duration_since(std::time::Instant::now());
            let msg = match self.rx.recv_timeout(remaining) {
                Ok(msg) => msg,
                Err(_) => panic!("timeout waiting for diagnostics on {uri}; saw {seen:#?}"),
            };
            let diags = last_non_empty_diagnostics(std::slice::from_ref(&msg), uri);
            if diags.is_empty() {
                continue;
            }
            if accept(&diags) {
                return diags;
            }
            seen.push(diags);
        }
    }

    fn initialize(&mut self) -> Value {
        let resp = self.request(
            "initialize",
            json!({
                "processId": std::process::id(),
                "capabilities": {},
                "rootUri": null,
            }),
        );
        self.notify("initialized", json!({}));
        resp
    }

    /// Initialize with a real workspace folder, so `load_workspace` walks the
    /// tree for `flock.toml` and pulls its `.ks` sources in from disk.
    ///
    /// `initializationOptions` is deliberately omitted: the server then falls
    /// through to `default_std_path()`, which for a repo-built binary resolves
    /// to the in-repo `lang/std`. That makes the workspace compile for real.
    fn initialize_with_workspace(&mut self, root_uri: &str) -> Value {
        let resp = self.request(
            "initialize",
            json!({
                "processId": std::process::id(),
                "capabilities": {},
                "workspaceFolders": [{"uri": root_uri, "name": "ws"}],
            }),
        );
        self.notify("initialized", json!({}));
        resp
    }

    fn open(&mut self, uri: &str, text: &str) {
        self.notify(
            "textDocument/didOpen",
            json!({
                "textDocument": {"uri": uri, "languageId": "kestrel", "version": 1, "text": text}
            }),
        );
    }

    fn change(&mut self, uri: &str, version: i32, text: &str) {
        self.notify(
            "textDocument/didChange",
            json!({
                "textDocument": {"uri": uri, "version": version},
                "contentChanges": [{"text": text}]
            }),
        );
    }

    fn close(&mut self, uri: &str) {
        self.notify(
            "textDocument/didClose",
            json!({"textDocument": {"uri": uri}}),
        );
    }

    fn shutdown(mut self) {
        let _ = self.request("shutdown", json!(null));
        self.notify("exit", json!(null));
        std::thread::sleep(Duration::from_millis(200));
        if self.child.try_wait().ok().flatten().is_none() {
            let _ = self.child.kill();
        }
        let _ = self.child.wait();
    }
}

impl Drop for LspClient {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

fn read_lsp_message(reader: &mut BufReader<std::process::ChildStdout>) -> Option<Value> {
    let mut line = String::new();
    let mut content_length: usize = 0;
    loop {
        line.clear();
        match reader.read_line(&mut line) {
            Ok(0) | Err(_) => return None,
            Ok(_) => {},
        }
        let trimmed = line.trim();
        if trimmed.is_empty() {
            break;
        }
        if let Some(val) = trimmed.strip_prefix("Content-Length:") {
            content_length = val.trim().parse().ok()?;
        }
    }
    if content_length == 0 {
        return None;
    }
    let mut buf = vec![0u8; content_length];
    reader.read_exact(&mut buf).ok()?;
    serde_json::from_slice(&buf).ok()
}

fn cargo_bin(name: &str) -> PathBuf {
    let mut path = PathBuf::from(env!("CARGO_MANIFEST_DIR"));
    path.pop();
    path.pop();
    let debug = path.join("target/debug").join(name);
    assert!(debug.exists(), "`{name}` not found at {}", debug.display());
    debug
}

#[allow(dead_code)]
fn diagnostics_for(notifications: &[Value], uri: &str) -> Vec<Value> {
    notifications
        .iter()
        .filter(|n| {
            n.get("method").and_then(|m| m.as_str()) == Some("textDocument/publishDiagnostics")
                && n.pointer("/params/uri").and_then(|u| u.as_str()) == Some(uri)
        })
        .flat_map(|n| {
            n.pointer("/params/diagnostics")
                .and_then(|d| d.as_array().cloned())
                .unwrap_or_default()
        })
        .collect()
}

/// The diagnostics array of the last `publishDiagnostics` for `uri` that
/// carried at least one entry. `didClose` publishes an empty array before the
/// following refresh republishes the real set, so "the last publish" and "the
/// last publish that said anything" are different questions.
fn last_non_empty_diagnostics(notifications: &[Value], uri: &str) -> Vec<Value> {
    notifications
        .iter()
        .filter(|n| {
            n.get("method").and_then(|m| m.as_str()) == Some("textDocument/publishDiagnostics")
                && n.pointer("/params/uri").and_then(|u| u.as_str()) == Some(uri)
        })
        .filter_map(|n| {
            n.pointer("/params/diagnostics")
                .and_then(|d| d.as_array())
                .filter(|a| !a.is_empty())
                .cloned()
        })
        .next_back()
        .unwrap_or_default()
}

/// Start lines of every diagnostic in the list, sorted.
fn start_lines(diags: &[Value]) -> Vec<u64> {
    let mut lines: Vec<u64> = diags
        .iter()
        .filter_map(|d| d.pointer("/range/start/line").and_then(|v| v.as_u64()))
        .collect();
    lines.sort_unstable();
    lines
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

#[test]
fn initialize_and_shutdown() {
    let mut c = LspClient::spawn();
    let resp = c.initialize();
    assert_eq!(
        resp.pointer("/result/serverInfo/name")
            .and_then(|v| v.as_str()),
        Some("kestrel-lsp"),
    );
    assert!(resp.pointer("/result/capabilities").is_some());
    c.shutdown();
}

#[test]
fn open_invalid_file_does_not_crash() {
    let mut c = LspClient::spawn();
    c.initialize();
    c.open("file:///tmp/test_diag.ks", "module Bad\nstruct Foo {");
    let _ = c.flush_notifications();
    // Server must survive opening a file with syntax errors.
    let resp = c.request(
        "textDocument/documentSymbol",
        json!({
            "textDocument": {"uri": "file:///tmp/test_diag.ks"}
        }),
    );
    assert!(
        resp.get("result").is_some(),
        "server should respond after opening invalid file"
    );
    c.shutdown();
}

#[test]
fn document_symbols() {
    let mut c = LspClient::spawn();
    c.initialize();
    let uri = "file:///tmp/test_sym.ks";
    c.open(
        uri,
        "module Sym\nstruct Point { var x: Int64 }\nfunc greet() {}",
    );
    let _ = c.flush_notifications();

    let resp = c.request(
        "textDocument/documentSymbol",
        json!({"textDocument":{"uri":uri}}),
    );
    let syms = resp.pointer("/result").and_then(|v| v.as_array());
    assert!(syms.is_some(), "should return symbol array");
    let names: Vec<&str> = syms
        .unwrap()
        .iter()
        .filter_map(|s| s.get("name").and_then(|n| n.as_str()))
        .collect();
    assert!(names.contains(&"Point"), "missing Point in {names:?}");
    assert!(names.contains(&"greet"), "missing greet in {names:?}");
    c.shutdown();
}

#[test]
fn hover_responds() {
    let mut c = LspClient::spawn();
    c.initialize();
    let uri = "file:///tmp/test_hov.ks";
    c.open(uri, "module Hov\nstruct Foo {}");
    let _ = c.flush_notifications();

    let resp = c.request(
        "textDocument/hover",
        json!({
            "textDocument": {"uri": uri},
            "position": {"line": 1, "character": 7}
        }),
    );
    assert!(resp.get("result").is_some());
    c.shutdown();
}

#[test]
fn completion_responds() {
    let mut c = LspClient::spawn();
    c.initialize();
    let uri = "file:///tmp/test_comp.ks";
    c.open(
        uri,
        "module Comp\nstruct Foo { var x: Int64 }\nfunc f() { let a = Foo(x: 1); a. }",
    );
    let _ = c.flush_notifications();

    let resp = c.request(
        "textDocument/completion",
        json!({
            "textDocument": {"uri": uri},
            "position": {"line": 2, "character": 32}
        }),
    );
    assert!(resp.get("result").is_some());
    c.shutdown();
}

#[test]
fn rapid_edits_survive() {
    let mut c = LspClient::spawn();
    c.initialize();
    let uri = "file:///tmp/test_rapid.ks";
    c.open(uri, "module Rapid\nstruct A {}");

    for i in 0..10 {
        c.change(uri, i + 2, &format!("module Rapid\nstruct A{i} {{}}"));
    }

    let _ = c.flush_notifications();

    let resp = c.request(
        "textDocument/documentSymbol",
        json!({"textDocument":{"uri":uri}}),
    );
    assert!(
        resp.get("result").is_some(),
        "server alive after rapid edits"
    );
    c.shutdown();
}

#[test]
fn goto_definition_responds() {
    let mut c = LspClient::spawn();
    c.initialize();
    let uri = "file:///tmp/test_goto.ks";
    c.open(
        uri,
        "module Goto\nstruct Foo {}\nfunc bar() -> Foo { Foo() }",
    );
    let _ = c.flush_notifications();

    let resp = c.request(
        "textDocument/definition",
        json!({
            "textDocument": {"uri": uri},
            "position": {"line": 2, "character": 14}
        }),
    );
    assert!(resp.get("result").is_some());
    c.shutdown();
}

#[test]
fn document_highlight_returns_highlights() {
    let mut c = LspClient::spawn();
    c.initialize();
    let uri = "file:///tmp/test_hl.ks";
    c.open(
        uri,
        "module Hl\nfunc target() -> lang.i64 { 1 }\nfunc caller() -> lang.i64 { target() }",
    );
    let _ = c.flush_notifications();

    let resp = c.request(
        "textDocument/documentHighlight",
        json!({
            "textDocument": {"uri": uri},
            "position": {"line": 1, "character": 5}
        }),
    );
    let result = resp.pointer("/result").and_then(|v| v.as_array());
    assert!(result.is_some(), "expected highlights array");
    assert!(
        result.unwrap().len() >= 2,
        "expected >=2 highlights (decl + call), got {}",
        result.unwrap().len()
    );
    c.shutdown();
}

#[test]
fn workspace_symbol_search() {
    let mut c = LspClient::spawn();
    c.initialize();
    let uri = "file:///tmp/test_ws.ks";
    c.open(
        uri,
        "module Ws\nstruct Alpha {}\nfunc beta() -> lang.i64 { 1 }",
    );
    let _ = c.flush_notifications();

    let resp = c.request("workspace/symbol", json!({"query": "Alpha"}));
    let result = resp.pointer("/result").and_then(|v| v.as_array());
    assert!(result.is_some(), "expected symbols array");
    let names: Vec<&str> = result
        .unwrap()
        .iter()
        .filter_map(|s| s.get("name").and_then(|n| n.as_str()))
        .collect();
    assert!(names.contains(&"Alpha"), "expected Alpha in {names:?}");
    assert!(
        !names.contains(&"beta"),
        "beta should be filtered out by query"
    );
    c.shutdown();
}

#[test]
fn hover_content_includes_signature() {
    let mut c = LspClient::spawn();
    c.initialize();
    let uri = "file:///tmp/test_hov2.ks";
    c.open(
        uri,
        "module Hov2\n/// Adds numbers.\nfunc add(a: lang.i64, b: lang.i64) -> lang.i64 { a }",
    );
    let _ = c.flush_notifications();

    let resp = c.request(
        "textDocument/hover",
        json!({
            "textDocument": {"uri": uri},
            "position": {"line": 2, "character": 5}
        }),
    );
    let content = resp
        .pointer("/result/contents/value")
        .and_then(|v| v.as_str())
        .unwrap_or("");
    assert!(
        content.contains("func add"),
        "hover should include signature: {content}"
    );
    assert!(
        content.contains("Adds numbers"),
        "hover should include doc: {content}"
    );
    c.shutdown();
}

#[test]
fn goto_definition_points_to_decl() {
    let mut c = LspClient::spawn();
    c.initialize();
    let uri = "file:///tmp/test_goto2.ks";
    c.open(
        uri,
        "module Goto2\nfunc target() -> lang.i64 { 1 }\nfunc caller() -> lang.i64 { target() }",
    );
    let _ = c.flush_notifications();

    // Cursor on `target()` call on line 2.
    let resp = c.request(
        "textDocument/definition",
        json!({
            "textDocument": {"uri": uri},
            "position": {"line": 2, "character": 28}
        }),
    );
    let target_line = resp
        .pointer("/result/range/start/line")
        .and_then(|v| v.as_u64());
    assert_eq!(
        target_line,
        Some(1),
        "definition should point to line 1 (the decl)"
    );
    c.shutdown();
}

/// F38: after `didClose` on an *edited* buffer, diagnostics must still be
/// positioned against the text the user last typed — not the text that was on
/// disk when the workspace was walked.
///
/// `did_close` deliberately leaves the edited buffer in `sources` (other files
/// may still need to resolve it) while dropping the `OpenDoc`. The server used
/// to keep a parallel path-keyed line-index map written only from disk loads,
/// so the next refresh compiled the *edited* text and rendered its spans
/// through the *disk* index. With five lines prepended, every squiggle
/// slid five lines. It never panicked — F24's clamp turned the out-of-range
/// offset into a plausible-looking position, which is why it stayed invisible.
///
/// This is the first workspace-rooted test in this file, so it is noticeably
/// slower than its neighbours: `initialize` walks the tree, loads the in-repo
/// stdlib, and the first refresh compiles it. It is *not* exposed to the
/// recorded worktree duplicate-symbol hazard — that needs two overlapping
/// `flock.toml` trees visible in one session, and this is a fresh private
/// tempdir holding exactly one manifest.
#[test]
fn diagnostics_stay_put_after_closing_an_edited_buffer() {
    let dir = tempfile::tempdir().unwrap();
    // macOS puts tempdirs behind the /var -> /private/var symlink; the server
    // keys sources by canonical path and publishes canonical URLs, so the test
    // has to speak the same dialect.
    let root = dir.path().canonicalize().unwrap();
    std::fs::write(
        root.join("flock.toml"),
        "[package]\nname = \"f38\"\nversion = \"0.1.0\"\nsource = \"src\"\n",
    )
    .unwrap();
    std::fs::create_dir_all(root.join("src")).unwrap();
    // Error on 0-based line 2: `NotAThingF38` resolves to nothing.
    let original = "module F38\n\nfunc f() { NotAThingF38(); }\n";
    let main_ks = root.join("src/main.ks");
    std::fs::write(&main_ks, original).unwrap();
    // Tempdir paths are ASCII with no reserved characters, so plain
    // concatenation is a faithful file URL here.
    let uri = format!("file://{}", main_ks.display());
    let root_uri = format!("file://{}", root.display());

    let mut c = LspClient::spawn();
    c.initialize_with_workspace(&root_uri);

    // 1. Disk load only — nothing open in the editor.
    let from_disk = c.wait_for_diagnostics(&uri, |_| true);
    assert_eq!(
        start_lines(&from_disk),
        vec![2],
        "disk-loaded diagnostics should sit on line 2"
    );

    // 2. Open it unchanged — same answer.
    c.open(&uri, original);
    let opened = c.wait_for_diagnostics(&uri, |_| true);
    assert_eq!(
        start_lines(&opened),
        vec![2],
        "opening the file unchanged must not move the diagnostic"
    );

    // 3. Prepend five blank lines; the error moves to line 7. Earlier
    //    publishes may still be in flight, so wait for the one that reflects
    //    the edit rather than taking the first that arrives.
    let edited = format!("\n\n\n\n\n{original}");
    c.change(&uri, 2, &edited);
    c.wait_for_diagnostics(&uri, |d| start_lines(d) == vec![7]);

    // 4. Close without saving. The buffer stays in `sources`, so the compiler
    //    still sees the edited text — and so must the position mapping. The
    //    next publish is the post-close refresh; the bug re-anchored it to 2.
    c.close(&uri);
    let closed = c.wait_for_diagnostics(&uri, |_| true);
    assert_eq!(
        start_lines(&closed),
        vec![7],
        "closing an unsaved buffer must not re-anchor its diagnostics to the \
         stale on-disk text"
    );

    c.shutdown();
}

/// F38, second failure mode: a file the workspace walk never visited had no
/// disk line index at all, so once its `OpenDoc` went away on `didClose` the
/// `FileMap` lookup returned `None` and `from_codespan` bailed at its `?` —
/// the diagnostic vanished with nothing logged.
///
/// `rootUri: null` keeps `load_workspace` from ever running, which is exactly
/// the orphan-file situation.
#[test]
fn diagnostics_survive_closing_a_file_the_workspace_never_saw() {
    let mut c = LspClient::spawn();
    c.initialize();
    let uri = "file:///tmp/f38_orphan.ks";
    let text = "module F38Orphan\n\nfunc f() { NotAThingF38(); }\n";
    c.open(uri, text);

    let notes = c.flush_notifications();
    let while_open = last_non_empty_diagnostics(&notes, uri);
    assert!(
        !while_open.is_empty(),
        "expected a diagnostic while the file is open; got {notes:#?}"
    );
    let open_lines = start_lines(&while_open);
    assert_eq!(open_lines, vec![2], "error is on line 2 while open");

    c.close(uri);
    let notes = c.flush_notifications();
    let while_closed = last_non_empty_diagnostics(&notes, uri);
    assert!(
        !while_closed.is_empty(),
        "closing the file must not make its diagnostic disappear; got {notes:#?}"
    );
    assert_eq!(
        start_lines(&while_closed),
        open_lines,
        "closed-file diagnostics must land where the open-file ones did"
    );

    c.shutdown();
}

#[test]
fn call_hierarchy_prepare_responds() {
    let mut c = LspClient::spawn();
    c.initialize();
    let uri = "file:///tmp/test_ch.ks";
    c.open(
        uri,
        "module Ch\nfunc foo() -> lang.i64 { 1 }\nfunc bar() -> lang.i64 { foo() }",
    );
    let _ = c.flush_notifications();

    let resp = c.request(
        "textDocument/prepareCallHierarchy",
        json!({
            "textDocument": {"uri": uri},
            "position": {"line": 1, "character": 5}
        }),
    );
    let items = resp.pointer("/result").and_then(|v| v.as_array());
    assert!(items.is_some(), "expected call hierarchy items");
    let name = items
        .unwrap()
        .first()
        .and_then(|i| i.get("name"))
        .and_then(|n| n.as_str());
    assert_eq!(name, Some("foo"), "prepare should return foo");
    c.shutdown();
}

/// A package on disk, opened as a workspace with the real std. The other
/// tests run without it, where most of the language has no meaning.
struct Package {
    client: LspClient,
    uri: String,
    text: String,
    _dir: tempfile::TempDir,
}

impl Package {
    /// Open a package whose `main.ks` is `text`, and wait until it is checked:
    /// `text` must contain an error.
    fn open(text: &str) -> (Package, Vec<Value>) {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap();
        let manifest = "[package]\nname = \"app\"\nversion = \"0.1.0\"\nsource = \"src\"\n";
        std::fs::write(root.join("flock.toml"), manifest).unwrap();
        std::fs::create_dir_all(root.join("src")).unwrap();
        let main = root.join("src/main.ks");
        std::fs::write(&main, text).unwrap();

        let uri = format!("file://{}", main.display());
        let mut client = LspClient::spawn();
        client.initialize_with_workspace(&format!("file://{}", root.display()));
        client.open(&uri, text);
        let problems = client.wait_for_diagnostics(&uri, |_| true);
        let package = Package {
            client,
            uri,
            text: text.to_string(),
            _dir: dir,
        };
        (package, problems)
    }

    /// Where `needle` starts, `into` characters further on.
    fn position(&self, needle: &str, into: usize) -> Value {
        let at = self.text.find(needle).expect("needle in the text") + into;
        let before = &self.text[..at];
        let line_start = before.rfind('\n').map_or(0, |i| i + 1);
        json!({"line": before.matches('\n').count(), "character": at - line_start})
    }

    /// The result of a request about the place `into` characters into `needle`.
    fn ask(&mut self, method: &str, needle: &str, into: usize) -> Value {
        let position = self.position(needle, into);
        let params = json!({"textDocument": {"uri": self.uri}, "position": position});
        self.result(method, params)
    }

    fn result(&mut self, method: &str, params: Value) -> Value {
        let response = self.client.request(method, params);
        assert!(response.get("error").is_none(), "{method}: {response:#}");
        response["result"].clone()
    }
}

fn labels(completion: &Value) -> Vec<&str> {
    let items = completion.get("items").unwrap_or(completion);
    let items = items.as_array().into_iter().flatten();
    items.filter_map(|i| i["label"].as_str()).collect()
}

#[test]
fn a_package_that_uses_the_std() {
    let text = "module App\n\
                \n\
                struct Point {\n\
                \x20   var x: Int64\n\
                }\n\
                \n\
                func total(of items: Array[Int64]) -> Int64 {\n\
                \x20   let size = items.count;\n\
                \x20   let point = Point(x: size);\n\
                \x20   point.x+1\n\
                }\n\
                \n\
                func broken() {\n\
                \x20   let fixed = 1;\n\
                \x20   fixed = 2;\n\
                }\n";
    let (mut package, problems) = Package::open(text);
    let codes: Vec<_> = problems.iter().map(|p| p["code"].clone()).collect();
    assert_eq!(codes, [json!("E200")], "{problems:#?}");

    // A std type reads as it is written, and leads into the std.
    let hover = package
        .ask("textDocument/hover", "size = items", 1)
        .to_string();
    assert!(hover.contains("Int64"), "{hover}");
    let definition = package
        .ask("textDocument/definition", "Array[", 1)
        .to_string();
    assert!(definition.contains("/lang/std/"), "{definition}");
    let kind = package
        .ask("textDocument/typeDefinition", "point.x", 1)
        .to_string();
    assert!(
        kind.contains("main.ks") && kind.contains("\"line\":2"),
        "{kind}"
    );

    let members = package.ask("textDocument/completion", "items.count", 6);
    let members = labels(&members);
    assert!(members.contains(&"count"), "{members:?}");

    // The std isn't this package's to rename; its own names are.
    let std_name = package.ask("textDocument/prepareRename", "Array[", 1);
    assert_eq!(std_name, Value::Null);
    let own_name = package.ask("textDocument/prepareRename", "Point {", 1);
    assert_eq!(own_name["placeholder"], json!("Point"));

    let document = json!({"uri": package.uri});
    let options = json!({"tabSize": 4, "insertSpaces": true});
    let edits = package.result(
        "textDocument/formatting",
        json!({"textDocument": document, "options": options}),
    );
    // `point.x+1` gets its two spaces, and nothing else moves.
    let line = package.position("point.x+1", 0)["line"].clone();
    let edits = edits.as_array().expect("a list of edits");
    assert_eq!(edits.len(), 2, "{edits:#?}");
    for edit in edits {
        assert_eq!(edit["newText"], json!(" "));
        assert_eq!(edit["range"]["start"]["line"], line);
    }
    let folds = package.result(
        "textDocument/foldingRange",
        json!({"textDocument": document}),
    );
    assert_eq!(folds.as_array().map(Vec::len), Some(3), "{folds:#}");

    let problem = &problems[0];
    let actions = package.result(
        "textDocument/codeAction",
        json!({
            "textDocument": document,
            "range": problem["range"],
            "context": {"diagnostics": [problem]},
        }),
    );
    assert!(
        actions.to_string().contains("Change 'let' to 'var'"),
        "{actions:#}"
    );
    package.client.shutdown();
}

/// Typing must not queue up behind the checks it makes stale: with the std
/// loaded and an edit on every keystroke, the answer after the last one comes
/// in about the time one edit takes. The bound is loose, since this also runs
/// unoptimised on busy machines; `examples/edit_latency.rs` measures.
#[test]
fn an_answer_comes_soon_after_a_burst_of_edits() {
    let text = "module App\n\nfunc f() -> Int64 {\n    let broken: Int64 = \"\";\n    1\n}\n";
    let (mut package, _) = Package::open(text);
    let ask = |package: &mut Package| {
        let start = std::time::Instant::now();
        let hover = package.ask("textDocument/hover", "func f", 5);
        assert!(hover.to_string().contains("func f"), "{hover:#}");
        start.elapsed()
    };
    let uri = package.uri.clone();
    package.client.change(&uri, 2, &format!("{text}// 0\n"));
    let one = ask(&mut package);

    const KEYSTROKES: i32 = 20;
    for i in 0..KEYSTROKES {
        let edited = format!("{text}// {i}\n");
        package.client.change(&uri, 3 + i, &edited);
    }
    let burst = ask(&mut package);
    let limit = one * 5 + Duration::from_secs(2);
    assert!(
        burst < limit,
        "one edit: {one:?}, {KEYSTROKES} edits: {burst:?}"
    );
    package.client.shutdown();
}
