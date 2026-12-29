//! The text of every file the server compiles, as one cheap snapshot.
//!
//! A request clones a [`Sources`] (one `Arc` bump) and answers from it, so
//! what the compiler sees and what positions are computed against are the
//! same text, whatever edits land meanwhile. Edits copy the *map* only when a
//! snapshot is still in use, never the text.
//!
//! Each file's text lives inside its [`LineIndex`], so an index cannot be
//! older than the text it describes.

use std::collections::HashMap;
use std::sync::Arc;

use crate::position::LineIndex;

/// Which half of the program a file belongs to.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub enum Origin {
    /// From `kestrel.stdlibPath`; compiled with the std's privileges.
    Std,
    /// A dependency from flock's registry cache: not the user's to fix.
    Package,
    User,
}

#[derive(Debug, Clone)]
pub struct SourceFile {
    pub origin: Origin,
    pub index: Arc<LineIndex>,
}

impl SourceFile {
    pub fn new(origin: Origin, text: impl Into<Arc<str>>) -> Self {
        Self {
            origin,
            index: Arc::new(LineIndex::new(text)),
        }
    }

    /// Whether `other` compiles to the same thing. The pointer check makes
    /// this free for the files an edit did not touch.
    pub fn same_as(&self, other: &Self) -> bool {
        self.origin == other.origin
            && (Arc::ptr_eq(&self.index, &other.index) || self.index.text() == other.index.text())
    }
}

/// Compiler key (canonical path) → file.
#[derive(Debug, Clone, Default)]
pub struct Sources {
    files: Arc<HashMap<String, SourceFile>>,
    /// Counts changes, so two snapshots of one server's sources are ordered.
    revision: u64,
}

impl Sources {
    /// The text and line index of `path`.
    pub fn get(&self, path: &str) -> Option<&Arc<LineIndex>> {
        self.files.get(path).map(|f| &f.index)
    }

    /// [`Self::get`], with the key borrowed from here.
    pub fn get_key(&self, path: &str) -> Option<(&str, &Arc<LineIndex>)> {
        let (path, file) = self.files.get_key_value(path)?;
        Some((path, &file.index))
    }

    pub fn file(&self, path: &str) -> Option<&SourceFile> {
        self.files.get(path)
    }

    pub fn iter(&self) -> impl Iterator<Item = (&String, &SourceFile)> {
        self.files.iter()
    }

    pub fn len(&self) -> usize {
        self.files.len()
    }

    pub fn is_empty(&self) -> bool {
        self.files.is_empty()
    }

    /// Set the text of `path`, keeping the origin of a file already known
    /// (an edit to an open std file is still an edit to the std).
    pub fn set_text(&mut self, path: String, text: impl Into<Arc<str>>) {
        let text = text.into();
        let origin = self.files.get(&path).map_or(Origin::User, |f| f.origin);
        if self.get(&path).is_some_and(|i| i.text() == &*text) {
            return;
        }
        self.insert(path, SourceFile::new(origin, text));
    }

    pub fn insert(&mut self, path: String, file: SourceFile) {
        self.revision += 1;
        Arc::make_mut(&mut self.files).insert(path, file);
    }

    pub fn remove(&mut self, path: &str) {
        if self.files.contains_key(path) {
            self.revision += 1;
            Arc::make_mut(&mut self.files).remove(path);
        }
    }

    /// Replace every file, as after a reload from disk.
    pub fn replace_all(&mut self, files: HashMap<String, SourceFile>) {
        self.files = Arc::new(files);
        self.revision += 1;
    }

    pub fn revision(&self) -> u64 {
        self.revision
    }

    /// Whether both are the same snapshot (not merely equal ones).
    pub fn is_same_snapshot(&self, other: &Self) -> bool {
        Arc::ptr_eq(&self.files, &other.files)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_edit_leaves_earlier_snapshots_alone() {
        let mut sources = Sources::default();
        sources.set_text("/a.ks".into(), "one");
        let before = sources.clone();
        sources.set_text("/a.ks".into(), "two");
        assert_eq!(before.get("/a.ks").unwrap().text(), "one");
        assert_eq!(sources.get("/a.ks").unwrap().text(), "two");
    }

    #[test]
    fn setting_equal_text_keeps_the_snapshot() {
        let mut sources = Sources::default();
        sources.set_text("/a.ks".into(), "one");
        let before = sources.clone();
        sources.set_text("/a.ks".into(), "one");
        assert!(sources.is_same_snapshot(&before));
    }

    #[test]
    fn an_edited_std_file_stays_std() {
        let mut sources = Sources::default();
        sources.insert("/std/a.ks".into(), SourceFile::new(Origin::Std, "one"));
        sources.set_text("/std/a.ks".into(), "two");
        assert_eq!(sources.file("/std/a.ks").unwrap().origin, Origin::Std);
    }
}
