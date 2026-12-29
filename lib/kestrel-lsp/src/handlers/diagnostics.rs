//! Diagnostics: pushed after every change (`textDocument/publishDiagnostics`)
//! and pulled per document (`textDocument/diagnostic`).
//!
//! A push happens in two steps, because the user looks at the open files and
//! the rest of the workspace can be large: check and publish the open files,
//! then everything else. A newer change makes both steps obsolete, and the
//! worker drops them (see [`crate::compiler_worker`]).
//!
//! The std and registry packages are not checked unless they are open or part
//! of the workspace. Their own problems are not the user's, and user code
//! that misuses them is reported where the user wrote it.
//!
//! A client that pulls gets its open documents' diagnostics that way only:
//! pushing them too would show each one twice.

use std::collections::{HashMap, HashSet};

use kestrel_compiler::Compiler;
use kestrel_compiler_driver::CompilerDriver;
use kestrel_hecs::Entity;
use tower_lsp_server::Client;
use tower_lsp_server::ls_types::{Diagnostic, DocumentDiagnosticParams, Uri};

use crate::convert::{FileMap, from_analyze, from_codespan};
use crate::request::in_document;
use crate::server::{ServerState, SharedState, path_to_url};
use crate::sources::Sources;

/// Diagnostics per compiler key.
type ByFile = HashMap<String, Vec<Diagnostic>>;

/// What the client was told about one file.
#[derive(Debug, Clone, PartialEq)]
pub struct Publication {
    uri: Uri,
    diagnostics: Vec<Diagnostic>,
    /// The open document's version it describes.
    version: Option<i32>,
}

impl Publication {
    /// Whether it needs taking back when it stops being true.
    fn says_something(&self) -> bool {
        !self.diagnostics.is_empty() || self.version.is_some()
    }

    fn cleared(self) -> Self {
        Self {
            diagnostics: Vec::new(),
            version: None,
            ..self
        }
    }
}

/// Client addresses of open files, for pointing at related locations.
type OpenUris = HashMap<String, Uri>;

/// Check the files in `paths` and convert what was found. Every one of them
/// has an entry in the result. `None` when `stop` said so.
fn check(
    compiler: &Compiler,
    sources: &Sources,
    open: &OpenUris,
    paths: &HashSet<String>,
    stop: impl Fn() -> bool,
) -> Option<ByFile> {
    let in_scope: HashSet<Entity> = paths
        .iter()
        .filter_map(|path| compiler.files().get(path).copied())
        .collect();
    let analyzed =
        CompilerDriver::new(compiler).check_files(|file| in_scope.contains(&file), stop)?;
    let accumulated = compiler.diagnostics();

    let files = FileMap::new(compiler, sources, open);
    let mut found: ByFile = paths.iter().map(|p| (p.clone(), Vec::new())).collect();
    // The two streams are disjoint by construction: inference errors are
    // rendered only by the accumulated one (F15).
    let diagnostics = accumulated
        .iter()
        .filter_map(|d| from_codespan(d, &files))
        .chain(analyzed.iter().filter_map(|d| from_analyze(d, &files)));
    for (path, diagnostic) in diagnostics {
        // A file out of scope was not re-checked, so what the compiler still
        // has on it may be out of date.
        if let Some(list) = found.get_mut(path) {
            list.push(diagnostic);
        }
    }
    Some(found)
}

fn open_uris(state: &ServerState) -> OpenUris {
    let docs = state.docs.iter();
    docs.map(|(path, doc)| (path.clone(), doc.uri.clone()))
        .collect()
}

/// `textDocument/diagnostic`: one document, now.
pub async fn pull(state: SharedState, params: DocumentDiagnosticParams) -> Vec<Diagnostic> {
    let open = open_uris(&*state.lock().await);
    in_document(&state, &params.text_document.uri, move |cx| {
        let paths = HashSet::from([cx.path.to_string()]);
        check(cx.compiler, cx.sources, &open, &paths, || false)?.remove(cx.path)
    })
    .await
    .unwrap_or_default()
}

/// Re-check and publish, open files first. Returns early once the sources
/// have moved on: whoever moved them asks for another refresh.
pub async fn refresh(state: SharedState, client: Client) {
    let (open, workspace, pulls) = {
        let s = state.lock().await;
        let open: HashSet<String> = s.docs.keys().cloned().collect();
        let paths = s.sources.iter().map(|(path, _)| path);
        let workspace: HashSet<String> = paths
            .filter(|path| open.contains(*path) || s.is_workspace_file(path))
            .cloned()
            .collect();
        (open, workspace, s.client.pulls_diagnostics)
    };

    if !pulls && !open.is_empty() && !refresh_files(&state, &client, open, false).await {
        return;
    }
    refresh_files(&state, &client, workspace, true).await;
}

/// Check `paths` and publish what changed. With `is_everything`, files that
/// are not in `paths` any more are cleared. Returns whether it got to the end.
async fn refresh_files(
    state: &SharedState,
    client: &Client,
    paths: HashSet<String>,
    is_everything: bool,
) -> bool {
    let (handle, sources, open) = {
        let s = state.lock().await;
        (s.compiler_handle.clone(), s.sources.clone(), open_uris(&s))
    };
    let snapshot = sources.clone();
    let found = handle.check(sources, move |compiler, preempt| {
        check(compiler, &snapshot, &open, &paths, || preempt.requested())
            .map(|found| (found, snapshot.revision()))
    });
    let Some((found, revision)) = found.await else {
        return false;
    };

    let to_publish = {
        let mut s = state.lock().await;
        if s.sources.revision() != revision {
            return false;
        }
        publications(&mut s, found, is_everything)
    };
    for p in to_publish {
        client
            .publish_diagnostics(p.uri, p.diagnostics, p.version)
            .await;
    }
    true
}

/// What to tell the client, given what was `found`: whatever differs from what
/// it was told last. With `is_everything`, a file that is not in `found` has
/// no diagnostics any more.
fn publications(
    state: &mut ServerState,
    mut found: ByFile,
    is_everything: bool,
) -> Vec<Publication> {
    if is_everything {
        for path in state.published.keys() {
            found.entry(path.clone()).or_default();
        }
    }
    let mut out = Vec::new();
    for (path, mut diagnostics) in found {
        let doc = state.docs.get(&path);
        if doc.is_some() && state.client.pulls_diagnostics {
            diagnostics.clear();
        }
        let version = doc.map(|d| d.version);
        let Some(uri) = state.uri_of(&path) else {
            continue;
        };
        let new = Publication {
            uri,
            diagnostics,
            version,
        };
        let old = state.published.remove(&path);
        if new.says_something() {
            state.published.insert(path, new.clone());
        }
        match old {
            Some(old) if old == new => continue,
            // Opened under another name: its diagnostics move there.
            Some(old) if old.uri != new.uri => out.push(old.cleared()),
            None if !new.says_something() => continue,
            _ => {},
        }
        out.push(new);
    }
    out
}

impl<'a> FileMap<'a> {
    fn new(compiler: &Compiler, sources: &'a Sources, open: &OpenUris) -> Self {
        let by_id = compiler.files().iter().filter_map(|(path, file)| {
            let (path, source) = sources.get_key(path)?;
            let uri = open.get(path).cloned().or_else(|| path_to_url(path))?;
            Some((file.index(), (path, uri, &**source)))
        });
        Self {
            by_id: by_id.collect(),
        }
    }
}
