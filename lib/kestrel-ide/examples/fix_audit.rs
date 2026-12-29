//! Checks each file on its own and prints every problem: its code, the source
//! line with the reported part in `«»`, what it says, and the fixes offered.
//! Each fix is applied and the file checked again, to say what became of the
//! problem and which new ones appeared.
//!
//! Shows which diagnostics tell the reader what to write without a fix that
//! writes it, and which fixes don't work.
//!
//! ```sh
//! cargo run --release -p kestrel-ide --example fix_audit -- lang/std a.ks b.ks
//! ```

use std::collections::BTreeMap;
use std::path::Path;

use kestrel_compiler::Compiler;
use kestrel_compiler_driver::{CompilerDriver, analyze_to_codespan};
use kestrel_ide::fixes::{Fix, Problem, fixes};

const USER_PATH: &str = "/audit/main.ks";

/// A problem, with the rest of what was reported.
struct Found {
    problem: Problem,
    label: String,
    notes: Vec<String>,
}

fn main() {
    std::thread::Builder::new()
        .stack_size(kestrel_compiler::COMPILER_STACK_SIZE)
        .spawn(audit)
        .expect("spawn the compiler thread")
        .join()
        .expect("audit thread");
}

fn audit() {
    let mut args = std::env::args().skip(1);
    let std_dir = args
        .next()
        .expect("usage: fix_audit <std dir> <file.ks>...");
    let mut compiler = Compiler::new();
    compiler.load_std_dir(Path::new(&std_dir));
    for path in args {
        let text = std::fs::read_to_string(&path).expect("a readable file");
        let found = check(&mut compiler, &text);
        let offered: Vec<Vec<Fix>> = found
            .iter()
            .map(|f| fixes(compiler.world(), compiler.root(), &f.problem))
            .collect();
        for (found_here, offered) in found.iter().zip(offered) {
            print(&path, &text, found_here);
            for fix in offered {
                let file = found_here.problem.file;
                let written = fix.preview(file, &text).unwrap_or_default();
                let left = check(&mut compiler, &fix.apply(file, &text));
                let outcome = outcome(&found_here.problem.code, &found, &left);
                println!("  > {}: {written}", fix.title);
                println!("  = {outcome}");
            }
        }
    }
}

fn check(compiler: &mut Compiler, text: &str) -> Vec<Found> {
    if let Some(&old) = compiler.files().get(USER_PATH) {
        compiler.unbuild_file(old);
    }
    compiler.begin_revision();
    let file = compiler.set_source(USER_PATH, text.into());
    compiler.build(file);

    let driver = CompilerDriver::new(compiler);
    let analyzed = driver.check_files(|f| f == file, || false);
    let analyzed = analyzed.unwrap_or_default();
    let analyzed = analyzed.iter().map(analyze_to_codespan);
    let all = compiler.diagnostics().into_iter().chain(analyzed);
    all.filter_map(|d| {
        let label = d.labels.iter().find(|l| l.file_id == file.index())?;
        Some(Found {
            problem: Problem {
                code: d.code.unwrap_or_default(),
                message: d.message,
                file,
                range: label.range.clone(),
            },
            label: label.message.clone(),
            notes: d.notes,
        })
    })
    .collect()
}

fn print(path: &str, text: &str, found: &Found) {
    let Problem {
        code,
        message,
        range,
        ..
    } = &found.problem;
    let line = text[..range.start].rfind('\n').map_or(0, |at| at + 1);
    let rest = text[range.end..].lines().next().unwrap_or("");
    let (before, at) = (&text[line..range.start], &text[range.clone()]);
    println!("{code} {path}");
    println!("  | {before}«{at}»{rest}");
    println!("  : {message} / {} / {:?}", found.label, found.notes);
}

/// Whether there is one `code` fewer, and which codes there are more of.
fn outcome(code: &str, before: &[Found], after: &[Found]) -> String {
    let count = |found: &[Found]| {
        let mut codes = BTreeMap::new();
        for f in found {
            *codes.entry(f.problem.code.clone()).or_insert(0) += 1;
        }
        codes
    };
    let (before, after) = (count(before), count(after));
    let of = |codes: &BTreeMap<String, i32>, code: &str| codes.get(code).copied().unwrap_or(0);
    let gone = if of(&after, code) < of(&before, code) {
        "gone"
    } else {
        "STILL THERE"
    };
    let new: Vec<&str> = after
        .keys()
        .filter(|c| of(&after, c) > of(&before, c))
        .map(String::as_str)
        .collect();
    if new.is_empty() {
        return gone.into();
    }
    format!("{gone}, new: {}", new.join(" "))
}
