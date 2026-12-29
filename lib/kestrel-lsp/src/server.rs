//! Server state shared between request handlers.
//!
//! [`ServerState::sources`] is the only copy of any file's text: open-document
//! edits and disk loads both write there, and every request answers from a
//! snapshot of it. The persistent `Compiler` lives on a worker thread behind
//! [`CompilerHandle`]; see [`crate::compiler_worker`] for how it follows the
//! sources.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::Arc;

use tokio::sync::Mutex;
use tower_lsp_server::ls_types::Uri;

use crate::compiler_worker::CompilerHandle;
use crate::documents::OpenDocs;
use crate::handlers::diagnostics::Publication;
use crate::sources::{Origin, Sources};
use crate::workspace::Settings;

/// What this client can do, from its `initialize` request.
#[derive(Debug, Clone, Copy, Default)]
pub struct ClientFeatures {
    /// It asks for an open document's diagnostics (`textDocument/diagnostic`),
    /// so the server must not push them as well.
    pub pulls_diagnostics: bool,
    pub refreshes_diagnostics: bool,
    pub refreshes_semantic_tokens: bool,
    pub refreshes_inlay_hints: bool,
    pub work_done_progress: bool,
    pub configuration: bool,
    /// Completion items may be snippets.
    pub snippets: bool,
    /// It can be told, once running, that there is a type hierarchy.
    pub registers_type_hierarchy: bool,
}

pub struct ServerState {
    pub sources: Sources,
    pub docs: OpenDocs,
    /// Workspace roots received from `initialize`, canonical.
    pub workspace_roots: Vec<PathBuf>,
    /// The diagnostics last pushed for each file, so that the next pass sends
    /// only what changed and clears what went away.
    pub published: HashMap<String, Publication>,
    pub settings: Settings,
    pub client: ClientFeatures,
    pub compiler_handle: CompilerHandle,
}

impl ServerState {
    pub fn new(compiler_handle: CompilerHandle) -> Self {
        Self {
            sources: Sources::default(),
            docs: OpenDocs::default(),
            workspace_roots: Vec::new(),
            published: HashMap::new(),
            settings: Settings::default(),
            client: ClientFeatures::default(),
            compiler_handle,
        }
    }

    /// Whether problems in `path` are shown without it being open.
    pub fn is_workspace_file(&self, path: &str) -> bool {
        is_workspace_file(&self.sources, &self.workspace_roots, path)
    }

    /// The address to show `path` under: the client's own when it is open.
    pub fn uri_of(&self, path: &str) -> Option<Uri> {
        match self.docs.get(path) {
            Some(doc) => Some(doc.uri.clone()),
            None => path_to_url(path),
        }
    }
}

/// Whether `path` is the user's to change: one of their own files, or any
/// file under a workspace folder (which is how one works on the std). The
/// rest is the std and the packages they depend on.
pub fn is_workspace_file(sources: &Sources, roots: &[PathBuf], path: &str) -> bool {
    let is_user = |f: &crate::sources::SourceFile| f.origin == Origin::User;
    sources.file(path).is_some_and(is_user)
        || roots.iter().any(|root| Path::new(path).starts_with(root))
}

pub type SharedState = Arc<Mutex<ServerState>>;

/// Convert a Kestrel file path (compiler key) to an LSP `Uri`.
pub fn path_to_url(path: &str) -> Option<Uri> {
    let path = Path::new(path);
    path.is_absolute()
        .then(|| Uri::from_file_path(path))
        .flatten()
}

/// Convert an LSP `Uri` to a compiler-friendly path string. Canonicalizes
/// when the file exists so two URLs that point at the same on-disk file
/// land on the same compiler entity.
pub fn url_to_path(uri: &Uri) -> String {
    match file_path(uri) {
        Some(path) => canonical_key(&path),
        None => uri.to_string(),
    }
}

/// The path a `file:` address names. `Uri::to_file_path` alone would turn
/// `untitled:Untitled-1` into a relative path.
pub fn file_path(uri: &Uri) -> Option<PathBuf> {
    let is_file = uri.scheme().as_str().eq_ignore_ascii_case("file");
    is_file
        .then(|| uri.to_file_path().map(std::borrow::Cow::into_owned))
        .flatten()
}

/// The compiler key of a path on disk.
pub fn canonical_key(path: &Path) -> String {
    let canonical = path.canonicalize();
    canonical
        .as_deref()
        .unwrap_or(path)
        .to_string_lossy()
        .into_owned()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_unsaved_buffer_is_not_a_path() {
        let uri: Uri = "untitled:Untitled-1".parse().unwrap();
        assert_eq!(file_path(&uri), None);
        assert_eq!(url_to_path(&uri), "untitled:Untitled-1");
    }

    #[test]
    fn paths_survive_the_round_trip() {
        let uri = path_to_url("/no/such dir/é+(1).ks").unwrap();
        assert_eq!(url_to_path(&uri), "/no/such dir/é+(1).ks");
    }
}
