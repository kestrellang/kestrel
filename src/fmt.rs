//! `kestrel fmt`: format source files in place, or check that they are.

use std::io::Read;
use std::path::{Path, PathBuf};
use std::process::ExitCode;

use clap::Args;
use kestrel_fmt::FormatError;

#[derive(Args)]
pub struct FmtArgs {
    /// Files, or directories to search for `.ks` files. `-` formats stdin
    /// to stdout.
    #[arg(required = true)]
    paths: Vec<PathBuf>,

    /// Change nothing; list the files that aren't formatted, and fail if
    /// there are any.
    #[arg(long)]
    check: bool,
}

/// What came of formatting one file.
enum Outcome {
    Unchanged,
    Changed,
}

pub fn fmt(args: &FmtArgs, verbose: bool) -> Result<(), ExitCode> {
    if args.paths == [Path::new("-")] {
        return fmt_stdin(args.check);
    }
    let mut files = Vec::new();
    let mut failed = false;
    for path in &args.paths {
        if let Err(error) = collect_sources(path, &mut files) {
            eprintln!("error: {}: {error}", path.display());
            failed = true;
        }
    }
    files.sort();
    files.dedup();

    let mut changed = 0;
    for file in &files {
        match fmt_file(file, args.check) {
            Ok(Outcome::Unchanged) => {},
            Ok(Outcome::Changed) => {
                changed += 1;
                if args.check || verbose {
                    println!("{}", file.display());
                }
            },
            Err(message) => {
                eprintln!("error: {message}");
                failed = true;
            },
        }
    }
    let verb = if args.check { "to format" } else { "formatted" };
    eprintln!("{changed} of {} files {verb}", files.len());
    if failed || (args.check && changed > 0) {
        return Err(ExitCode::FAILURE);
    }
    Ok(())
}

fn fmt_stdin(check: bool) -> Result<(), ExitCode> {
    let mut source = String::new();
    let formatted = std::io::stdin()
        .read_to_string(&mut source)
        .map_err(|e| format!("stdin: {e}"))
        .and_then(|_| format_source("stdin", &source))
        .map_err(|message| {
            eprintln!("error: {message}");
            ExitCode::FAILURE
        })?;
    if !check {
        print!("{formatted}");
        return Ok(());
    }
    if formatted == source {
        Ok(())
    } else {
        Err(ExitCode::FAILURE)
    }
}

fn fmt_file(path: &Path, check: bool) -> Result<Outcome, String> {
    let name = path.display();
    let source = std::fs::read_to_string(path).map_err(|e| format!("{name}: {e}"))?;
    let formatted = format_source(&name.to_string(), &source)?;
    if formatted == source {
        return Ok(Outcome::Unchanged);
    }
    if !check {
        std::fs::write(path, formatted).map_err(|e| format!("{name}: {e}"))?;
    }
    Ok(Outcome::Changed)
}

fn format_source(name: &str, source: &str) -> Result<String, String> {
    kestrel_fmt::format(source).map_err(|error| match error {
        FormatError::Syntax { at, .. } => {
            let before = &source[..at.min(source.len())];
            let line = before.matches('\n').count() + 1;
            format!("{name}:{line}: not formatted: {error}")
        },
        FormatError::Changed => format!("{name}: not formatted: {error}"),
    })
}

/// The file at `path`, or every `.ks` file below it. Hidden directories are
/// skipped; a file named outright is taken whatever it is called.
fn collect_sources(path: &Path, files: &mut Vec<PathBuf>) -> std::io::Result<()> {
    if !std::fs::metadata(path)?.is_dir() {
        files.push(path.to_path_buf());
        return Ok(());
    }
    for entry in std::fs::read_dir(path)? {
        let entry = entry?;
        let path = entry.path();
        let is_hidden = entry.file_name().to_string_lossy().starts_with('.');
        // `file_type` doesn't follow links, so a link to a parent can't loop.
        if entry.file_type()?.is_dir() {
            if !is_hidden {
                collect_sources(&path, files)?;
            }
        } else if path.extension().is_some_and(|e| e == "ks") {
            files.push(path);
        }
    }
    Ok(())
}
