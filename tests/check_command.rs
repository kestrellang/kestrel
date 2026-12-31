//! `kestrel check` reports what `kestrel build` would, without building.

use std::path::PathBuf;
use std::process::{Command, Output};

/// Runs `kestrel --no-std check` on `source`, with `flags`.
fn check(name: &str, source: &str, flags: &[&str]) -> Output {
    let dir = PathBuf::from(env!("CARGO_TARGET_TMPDIR"));
    let file = dir.join(format!("{name}.ks"));
    std::fs::write(&file, source).unwrap();
    Command::new(env!("CARGO_BIN_EXE_kestrel"))
        .args(["--no-std", "check"])
        .args(flags)
        .arg(&file)
        .output()
        .unwrap()
}

/// Returns a reference into its own frame: E494, found on MIR.
const ESCAPE: &str = "module Main\n\
struct Point { var x: lang.i64; }\n\
func dangling(n: lang.i64) -> &Point { let p = Point(x: n); p }\n";

#[test]
fn reports_errors_found_on_mir() {
    let out = check("escape", ESCAPE, &[]);
    let stderr = String::from_utf8_lossy(&out.stderr);
    assert!(!out.status.success());
    assert!(stderr.contains("E494"), "{stderr}");
}

#[test]
fn front_end_only_stops_before_mir() {
    let out = check("escape_front_end", ESCAPE, &["--front-end-only"]);
    let stderr = String::from_utf8_lossy(&out.stderr);
    assert!(out.status.success(), "{stderr}");
}

#[test]
fn accepts_a_library_and_prints_warnings() {
    let source = "module Main\n\
        func late() -> lang.i64 { return 1; let a: lang.i64 = 2; a }\n";
    let out = check("library", source, &[]);
    let stderr = String::from_utf8_lossy(&out.stderr);
    assert!(out.status.success(), "{stderr}");
    assert!(stderr.contains("E002"), "{stderr}");
}
