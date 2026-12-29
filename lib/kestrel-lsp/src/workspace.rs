//! Loading the workspace from disk: the std, every package under the
//! workspace folders, and their dependencies.

use std::collections::HashMap;
use std::path::{Path, PathBuf};

use walkdir::WalkDir;

use crate::project;
use crate::sources::{Origin, SourceFile};

/// The server's settings, from `initializationOptions` or
/// `workspace/didChangeConfiguration` (under `kestrel`).
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Settings {
    /// `stdlibPath`; found like the `kestrel` CLI finds it when unset.
    pub stdlib_path: Option<PathBuf>,
    /// `flockCachePath`; `~/.flock/packages` when unset.
    pub flock_cache_path: Option<PathBuf>,
}

impl Settings {
    pub fn from_json(json: &serde_json::Value) -> Self {
        let path = |key: &str| {
            json.get(key)
                .and_then(|v| v.as_str())
                .filter(|s| !s.is_empty())
                .map(PathBuf::from)
        };
        Self {
            stdlib_path: path("stdlibPath"),
            flock_cache_path: path("flockCachePath"),
        }
    }

    /// The std to load. The chain behind the default lives in
    /// `kestrel_compiler::stdlib_path`, shared with the CLI and the test
    /// suite, so the server and the compiler cannot disagree about it.
    fn stdlib_dir(&self) -> Option<PathBuf> {
        self.stdlib_path
            .clone()
            .or_else(|| kestrel_compiler::stdlib_path::default_std_path().ok())
    }
}

/// What a workspace scan found.
#[derive(Default)]
pub struct Loaded {
    pub files: HashMap<String, SourceFile>,
    /// Registry dependencies that are not in the flock cache.
    pub missing: Vec<String>,
}

/// Read everything the workspace compiles. Blocking: call it off the async
/// threads.
pub fn load(roots: &[PathBuf], settings: &Settings) -> Loaded {
    let mut loaded = Loaded::default();

    if let Some(std_dir) = settings.stdlib_dir() {
        let mut paths = Vec::new();
        project::walk_kestrel_sources(&std_dir, &mut paths);
        loaded.read(paths, |_| Origin::Std);
    }

    let cache = settings
        .flock_cache_path
        .clone()
        .or_else(project::default_cache_root)
        .and_then(|dir| dir.canonicalize().ok());
    let origin = |path: &Path| match &cache {
        Some(cache) if path.starts_with(cache) => Origin::Package,
        _ => Origin::User,
    };
    // Every manifest at any depth: a folder can hold several packages side by
    // side (e.g. `examples/`).
    for manifest in roots.iter().flat_map(|root| manifests_under(root)) {
        let report = project::collect_sources(&manifest, settings.flock_cache_path.as_deref());
        loaded.read(report.sources, origin);
        loaded.missing.extend(report.missing_cache);
    }
    loaded.missing.sort();
    loaded.missing.dedup();
    loaded
}

impl Loaded {
    fn read(&mut self, paths: Vec<PathBuf>, origin: impl Fn(&Path) -> Origin) {
        for path in paths {
            let Ok(path) = path.canonicalize() else {
                continue;
            };
            let key = path.to_string_lossy().into_owned();
            // First come, first served: with the std itself open as a
            // workspace, its files are still the std's.
            if self.files.contains_key(&key) {
                continue;
            }
            if let Ok(text) = std::fs::read_to_string(&path) {
                self.files.insert(key, SourceFile::new(origin(&path), text));
            }
        }
    }
}

fn manifests_under(root: &Path) -> impl Iterator<Item = PathBuf> {
    WalkDir::new(root)
        .into_iter()
        .filter_entry(|entry| entry.depth() == 0 || !is_noise(entry))
        .filter_map(Result::ok)
        .filter(|entry| entry.file_type().is_file() && entry.file_name() == "flock.toml")
        .map(walkdir::DirEntry::into_path)
}

/// Directories no package lives in, and that can hold very many files.
fn is_noise(entry: &walkdir::DirEntry) -> bool {
    let name = entry.file_name().to_string_lossy();
    entry.file_type().is_dir()
        && (name.starts_with('.') || name == "target" || name == "node_modules")
}

#[cfg(test)]
mod tests {
    use super::*;

    fn write(path: &Path, text: &str) {
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        std::fs::write(path, text).unwrap();
    }

    #[test]
    fn files_know_where_they_came_from() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap();
        write(&root.join("std/core.ks"), "module std\n");
        write(&root.join("ws/a/flock.toml"), "[package]\nsource = \".\"\n");
        write(&root.join("ws/a/main.ks"), "module Main\n");
        write(
            &root.join("ws/a/flock.lock"),
            "[[package]]\nname = \"dep\"\nversion = \"1.0.0\"\nsource = \"registry\"\n",
        );
        write(
            &root.join("cache/dep/1.0.0/flock.toml"),
            "[package]\nsource = \".\"\n",
        );
        write(&root.join("cache/dep/1.0.0/lib.ks"), "module Dep\n");
        // Build output is not searched for packages.
        write(
            &root.join("ws/target/x/flock.toml"),
            "[package]\nsource = \".\"\n",
        );
        write(&root.join("ws/target/x/old.ks"), "module Old\n");

        let settings = Settings {
            stdlib_path: Some(root.join("std")),
            flock_cache_path: Some(root.join("cache")),
        };
        let loaded = load(&[root.join("ws")], &settings);
        let mut found: Vec<(String, Origin)> = loaded
            .files
            .iter()
            .map(|(path, file)| {
                let relative = Path::new(path).strip_prefix(&root).unwrap();
                (relative.to_string_lossy().into_owned(), file.origin)
            })
            .collect();
        found.sort();
        assert_eq!(
            found,
            [
                ("cache/dep/1.0.0/lib.ks".to_string(), Origin::Package),
                ("std/core.ks".to_string(), Origin::Std),
                ("ws/a/main.ks".to_string(), Origin::User),
            ]
        );
        assert!(loaded.missing.is_empty());
    }

    #[test]
    fn settings_ignore_empty_paths() {
        let json = serde_json::json!({ "stdlibPath": "", "flockCachePath": "/cache" });
        let settings = Settings::from_json(&json);
        assert_eq!(settings.stdlib_path, None);
        assert_eq!(settings.flock_cache_path, Some(PathBuf::from("/cache")));
    }
}
