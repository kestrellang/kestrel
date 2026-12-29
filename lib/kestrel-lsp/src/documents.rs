//! The documents the client has open. Only what the client told us about
//! them: their text is in [`crate::sources::Sources`] with everyone else's.

use std::collections::HashMap;

use tower_lsp_server::ls_types::Uri;

#[derive(Debug, Clone)]
pub struct OpenDoc {
    /// The client's own spelling of the address, which can differ from the
    /// one the canonical path would give (a symlink, an unsaved buffer).
    pub uri: Uri,
    pub version: i32,
}

/// Compiler key → open document.
pub type OpenDocs = HashMap<String, OpenDoc>;
