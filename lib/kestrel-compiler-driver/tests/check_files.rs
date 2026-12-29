//! `check_files` says about a file what checking the whole program would.

use kestrel_compiler::Compiler;
use kestrel_compiler_driver::CompilerDriver;
use kestrel_hecs::Entity;

/// Two files of one module, with problems in bodies, in declarations, in the
/// module as a whole (`twice`) and in an extension of the other file's type.
const ONE: &str = "module Main\n\
struct Point { var x: lang.i64; }\n\
func twice() {}\n\
func twice() {}\n\
func late() { return; let a = 1; }\n\
func wrong() -> lang.i64 { missing }\n";
const TWO: &str = "module Main\n\
extend Point { func sum() -> lang.i64 { self.y } }\n\
func change() { let a = 1; a = 2; }\n\
struct Hole { var gap: Absent; }\n";

/// Every problem in `file`, sorted, from what analysis returned and what the
/// compiler collected.
fn problems(
    compiler: &Compiler,
    analyzed: Vec<kestrel_analyze::AnalyzeDiagnostic>,
    file: Entity,
) -> Vec<String> {
    let id = file.index();
    let analyzed = analyzed
        .into_iter()
        .filter(|d| d.labels.iter().any(|l| l.span.file_id == id))
        .map(|d| format!("{}: {}", d.descriptor_id, d.message));
    let collected = compiler.diagnostics().into_iter();
    let collected = collected
        .filter(|d| d.labels.iter().any(|l| l.file_id == id))
        .map(|d| format!("{}: {}", d.code.unwrap_or_default(), d.message));
    let mut all: Vec<_> = analyzed.chain(collected).collect();
    all.sort();
    all
}

fn program() -> (Compiler, [Entity; 2]) {
    let mut compiler = Compiler::new();
    let files = [("/tmp/one.ks", ONE), ("/tmp/two.ks", TWO)].map(|(path, text)| {
        let file = compiler.set_source(path, text.into());
        compiler.build(file);
        file
    });
    (compiler, files)
}

#[test]
fn a_file_alone_has_the_problems_it_has_in_the_whole_program() {
    let (whole, files) = program();
    let driver = CompilerDriver::new(&whole);
    driver.infer_all();
    let analyzed = driver.analyze_all(false).diagnostics;

    for (index, &file) in files.iter().enumerate() {
        let expected = problems(&whole, analyzed.clone(), file);
        assert!(expected.len() >= 3, "{expected:#?}");

        // Its own compiler, so nothing is left over from the other checks.
        let (alone, files) = program();
        let file = files[index];
        let found = CompilerDriver::new(&alone)
            .check_files(|f| f == file, || false)
            .expect("not stopped");
        assert_eq!(problems(&alone, found, file), expected);
    }
}

#[test]
fn a_check_can_be_stopped() {
    let (compiler, _) = program();
    let driver = CompilerDriver::new(&compiler);
    assert!(driver.check_files(|_| true, || true).is_none());
}
