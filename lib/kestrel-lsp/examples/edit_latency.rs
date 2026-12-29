//! What one edit costs: time and query executions for the analysis the
//! server re-runs after a keystroke, without the protocol around it.
//!
//! ```sh
//! cargo run --release -p kestrel-lsp --example edit_latency -- lang/std [file.ks]
//! ```
//!
//! Each edit appends a new function to the file, then a body-only change to
//! it. "file" is what the server does first, checking only the open file;
//! "rest" is inference and analysis of everything else after it.

use std::path::Path;
use std::time::{Duration, Instant};

use kestrel_compiler::Compiler;
use kestrel_compiler_driver::CompilerDriver;

const DEFAULT_SOURCE: &str = "module Bench\n\nfunc add(x: Int64, y: Int64) -> Int64 { x + y }\n";
const USER_PATH: &str = "/bench/main.ks";

fn main() {
    let mut args = std::env::args().skip(1);
    let std_dir = args
        .next()
        .expect("usage: edit_latency <std dir> [file.ks]");
    let source = match args.next() {
        Some(path) => std::fs::read_to_string(path).expect("readable source file"),
        None => DEFAULT_SOURCE.to_string(),
    };
    std::thread::Builder::new()
        .stack_size(kestrel_compiler::COMPILER_STACK_SIZE)
        .spawn(move || run(Path::new(&std_dir), &source))
        .expect("spawn the compiler thread")
        .join()
        .expect("benchmark thread");
}

fn run(std_dir: &Path, source: &str) {
    let mut compiler = Compiler::new();
    let start = Instant::now();
    compiler.load_std_dir(std_dir);
    println!("{:<14} {:>9.1?}", "load std", start.elapsed());

    report("cold", edit(&mut compiler, source), &compiler);
    report("no change", Duration::ZERO, &compiler);
    for i in 0..3 {
        let text = format!("{source}\nfunc bench{i}() -> Int64 {{ {i} }}\n");
        report(
            &format!("edit {i}: decl"),
            edit(&mut compiler, &text),
            &compiler,
        );
        let text = format!("{source}\nfunc bench{i}() -> Int64 {{ {i} + 1 }}\n");
        report(
            &format!("edit {i}: body"),
            edit(&mut compiler, &text),
            &compiler,
        );
    }
}

/// Swap the user file's text the way the server's worker does.
fn edit(compiler: &mut Compiler, text: &str) -> Duration {
    let start = Instant::now();
    if let Some(&old) = compiler.files().get(USER_PATH) {
        compiler.unbuild_file(old);
    }
    compiler.begin_revision();
    let file = compiler.set_source(USER_PATH, text.to_string());
    compiler.build(file);
    start.elapsed()
}

fn report(label: &str, rebuild: Duration, compiler: &Compiler) {
    let driver = CompilerDriver::new(compiler);
    let queries = compiler.query_exec_count();
    let open = |file| compiler.files().get(USER_PATH) == Some(&file);
    let start = Instant::now();
    driver.check_files(open, || false);
    let file = start.elapsed();
    let start = Instant::now();
    driver.infer_all();
    driver.analyze_all(false);
    let rest = start.elapsed();
    println!(
        "{label:<14} total {:>9.1?}  (rebuild {rebuild:>8.1?}, file {file:>8.1?}, rest {rest:>8.1?})  {:>7} queries",
        rebuild + file + rest,
        compiler.query_exec_count() - queries,
    );
}
