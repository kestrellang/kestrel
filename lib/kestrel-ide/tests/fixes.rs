//! Each fix, applied to a program with the problem, gives a program without
//! it. Problems come from the real checks, so a diagnostic whose label moves
//! fails here instead of quietly losing its fix.

use std::path::Path;

use kestrel_compiler::Compiler;
use kestrel_compiler_driver::CompilerDriver;
use kestrel_hecs::Entity;
use kestrel_ide::fixes::{Fix, Problem, fixes};

struct Program {
    compiler: Compiler,
    file: Entity,
}

impl Program {
    fn new(source: &str) -> Program {
        Self::build(Compiler::new(), source)
    }

    fn with_std(source: &str) -> Program {
        let mut compiler = Compiler::new();
        let std = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../lang/std");
        compiler.load_std_dir(&std);
        Self::build(compiler, source)
    }

    fn build(mut compiler: Compiler, source: &str) -> Program {
        let file = compiler.set_source("/tmp/fixes.ks", source.into());
        compiler.build(file);
        Program { compiler, file }
    }

    fn problems(&self) -> Vec<Problem> {
        let driver = CompilerDriver::new(&self.compiler);
        let analyzed = driver
            .check_files(|f| f == self.file, || false)
            .expect("not stopped");
        let analyzed = analyzed.into_iter().filter_map(|d| {
            let label = d.labels.iter().find(|l| l.is_primary)?;
            Some(Problem {
                code: d.descriptor_id.into(),
                message: d.message.clone(),
                file: self.file,
                range: label.span.range(),
            })
        });
        let here = self.compiler.diagnostics().into_iter().filter_map(|d| {
            let label = d.labels.iter().find(|l| l.file_id == self.file.index())?;
            Some(Problem {
                code: d.code.clone()?,
                message: d.message.clone(),
                file: self.file,
                range: label.range.clone(),
            })
        });
        here.chain(analyzed).collect()
    }

    fn fixes(&self, code: &str) -> Vec<Fix> {
        let problems = self.problems();
        let mut with_code = problems.iter().filter(|p| p.code == code);
        let problem = with_code
            .next()
            .unwrap_or_else(|| panic!("no {code} in {problems:#?}"));
        fixes(self.compiler.world(), self.compiler.root(), problem)
    }
}

/// Apply the first fix for `code` and check the text it leaves.
#[track_caller]
fn check(program: &Program, code: &str, before: &str, title: &str, after: &str) {
    let fixes = program.fixes(code);
    let fix = fixes.first().unwrap_or_else(|| panic!("no fix for {code}"));
    assert_eq!(fix.title, title);
    assert_eq!(fix.apply(program.file, before), after);
}

/// [`check`], and that what it leaves no longer has the problem.
#[track_caller]
fn resolves(code: &str, before: &str, title: &str, after: &str) {
    check(&Program::new(before), code, before, title, after);
    let left = Program::new(after).problems();
    assert!(left.iter().all(|p| p.code != code), "{left:#?}");
}

#[test]
fn a_missing_semicolon_goes_after_the_statement() {
    resolves(
        "E801",
        "module T\nfunc f() {\n    let a = 1\n    let b = 2;\n}\n",
        "Insert ';'",
        "module T\nfunc f() {\n    let a = 1;\n    let b = 2;\n}\n",
    );
}

#[test]
fn unreachable_code_goes_with_its_line() {
    resolves(
        "E002",
        "module T\nfunc f() {\n    return;\n    let z = 1;\n}\n",
        "Remove unreachable code",
        "module T\nfunc f() {\n    return;\n}\n",
    );
}

#[test]
fn windows_line_endings_are_kept() {
    resolves(
        "E801",
        "module T\r\nfunc f() {\r\n    let a = 1\r\n    let b = 2;\r\n}\r\n",
        "Insert ';'",
        "module T\r\nfunc f() {\r\n    let a = 1;\r\n    let b = 2;\r\n}\r\n",
    );
    resolves(
        "E002",
        "module T\r\nfunc f() {\r\n    return;\r\n    let z = 1;\r\n}\r\n",
        "Remove unreachable code",
        "module T\r\nfunc f() {\r\n    return;\r\n}\r\n",
    );
}

#[test]
fn unreachable_code_leaves_the_rest_of_its_line() {
    resolves(
        "E002",
        "module T\nfunc f() { return; let z = 1; }\n",
        "Remove unreachable code",
        "module T\nfunc f() { return;  }\n",
    );
}

#[test]
fn an_assigned_let_becomes_var() {
    // The `let` that declares it, not an earlier one on the line.
    resolves(
        "E200",
        "module T\nfunc f() {\n    let y = 0; let x = 1;\n    x = 2;\n}\n",
        "Change 'let' to 'var' for 'x'",
        "module T\nfunc f() {\n    let y = 0; var x = 1;\n    x = 2;\n}\n",
    );
}

#[test]
fn an_assigned_parameter_has_no_let_to_change() {
    let program = Program::new("module T\nfunc g(p: lang.i64) {\n    p = 2;\n}\n");
    let problems = program.problems();
    assert!(!problems.is_empty());
    for problem in &problems {
        let found = fixes(program.compiler.world(), program.compiler.root(), problem);
        assert_eq!(found, vec![]);
    }
}

const SIZED: &str = "module T\n\
    func size(width w: lang.i64, height h: lang.i64, _ d: lang.i64) -> lang.i64 { w }\n";

#[test]
fn a_calls_labels_become_the_declared_ones() {
    let before = format!("{SIZED}func f() -> lang.i64 {{ size(w: 1, 2, depth: 3) }}\n");
    let after = format!("{SIZED}func f() -> lang.i64 {{ size(width: 1, height: 2, 3) }}\n");
    resolves("E113", &before, "Correct the argument labels", &after);
}

#[test]
fn a_call_with_too_few_arguments_has_no_label_fix() {
    let source = format!("{SIZED}func f() -> lang.i64 {{ size(w: 1, 2) }}\n");
    assert_eq!(Program::new(&source).fixes("E113"), vec![]);
}

const COLOR: &str = "module T\nenum Color { case Red case Green(lang.i64) case Blue }\n";

#[test]
fn a_match_gets_the_missing_cases() {
    let program = Program::new(&format!(
        "{COLOR}func f(c: Color) -> lang.i64 {{\n    match c {{\n        .Red => 1\n    }}\n}}\n"
    ));
    let text = |arms: &str| {
        format!("{COLOR}func f(c: Color) -> lang.i64 {{\n    match c {{\n{arms}    }}\n}}\n")
    };
    let before = text("        .Red => 1\n");
    let fixes = program.fixes("E305");
    let titles: Vec<_> = fixes.iter().map(|f| f.title.as_str()).collect();
    assert_eq!(titles, ["Add the missing cases", "Add a '_' arm"]);

    let todo = "fatalError(\"TODO\")";
    let cases =
        format!("        .Red => 1,\n        .Green(_) => {todo},\n        .Blue => {todo},\n");
    assert_eq!(fixes[0].apply(program.file, &before), text(&cases));
    let wildcard = format!("        .Red => 1,\n        _ => {todo},\n");
    assert_eq!(fixes[1].apply(program.file, &before), text(&wildcard));
}

#[test]
fn a_type_gets_a_missing_method() {
    let protocol = "module T\nprotocol Shape {\n    /// How big.\n    func area(by k: lang.i64) -> lang.i64\n    func name() -> lang.i64\n}\n";
    resolves(
        "E454",
        &format!(
            "{protocol}struct Sq: Shape {{\n    var w: lang.i64\n\n    func name() -> lang.i64 {{ 1 }}\n}}\n"
        ),
        "Implement 'area' from 'Shape'",
        &format!(
            "{protocol}struct Sq: Shape {{\n    var w: lang.i64\n\n    func name() -> lang.i64 {{ 1 }}\n\n    func area(by k: lang.i64) -> lang.i64 {{ fatalError(\"TODO\") }}\n}}\n"
        ),
    );
}

#[test]
fn an_empty_type_opens_up_for_a_method() {
    let protocol = "module T\nprotocol Named { func name() -> lang.i64 }\n";
    resolves(
        "E454",
        &format!("{protocol}struct Sq {{}}\nextend Sq: Named {{}}\n"),
        "Implement 'name' from 'Named'",
        &format!(
            "{protocol}struct Sq {{}}\nextend Sq: Named {{\n    func name() -> lang.i64 {{ fatalError(\"TODO\") }}\n}}\n"
        ),
    );
}

#[test]
fn a_misspelled_attribute_is_respelled() {
    resolves(
        "E461",
        "module T\n@deprected(\"x\")\nfunc f() {}\n",
        "Change to 'deprecated'",
        "module T\n@deprecated(\"x\")\nfunc f() {}\n",
    );
    resolves(
        "E904",
        "module T\n@deprecated(\"x\", replacment: \"g\")\nfunc f() {}\n",
        "Change to 'replacement'",
        "module T\n@deprecated(\"x\", replacement: \"g\")\nfunc f() {}\n",
    );
}

#[test]
fn a_deprecated_name_becomes_its_replacement() {
    let decls = "module T\n@deprecated(\"old\", replacement: \"fresh\")\nfunc stale() {}\nfunc fresh() {}\n";
    resolves(
        "E908",
        &format!("{decls}func f() {{ stale() }}\n"),
        "Use 'fresh'",
        &format!("{decls}func f() {{ fresh() }}\n"),
    );
}

#[test]
fn an_unknown_name_is_imported() {
    let other = "module lib.shapes\npublic struct Circle {}\npublic func draw() {}\n";
    let program = |source: &str| {
        let mut compiler = Compiler::new();
        let file = compiler.set_source("/tmp/shapes.ks", other.into());
        compiler.build(file);
        Program::build(compiler, source)
    };

    let before = "module T\n\nfunc f(c: Circle) {}\n";
    let after = "module T\n\nimport lib.shapes.(Circle)\n\nfunc f(c: Circle) {}\n";
    let title = "Import 'Circle' from 'lib.shapes'";
    check(&program(before), "E476", before, title, after);
    assert_eq!(program(after).problems(), vec![]);

    // A second name joins the import that is there.
    let before = "module T\n\nimport lib.shapes.(Circle)\n\nfunc f(c: Circle) { draw() }\n";
    let after = "module T\n\nimport lib.shapes.(Circle, draw)\n\nfunc f(c: Circle) { draw() }\n";
    let title = "Import 'draw' from 'lib.shapes'";
    check(&program(before), "E132", before, title, after);
    assert_eq!(program(after).problems(), vec![]);
}

#[test]
fn the_std_has_what_a_placeholder_needs() {
    let source =
        "module T\nfunc f(b: Bool) -> Int64 {\n    match b {\n        true => 1,\n    }\n}\n";
    let program = Program::with_std(source);
    let fixed = program.fixes("E305")[0].apply(program.file, source);
    assert_eq!(Program::with_std(&fixed).problems(), vec![]);
}

#[test]
fn a_preview_shows_the_fixed_lines() {
    let source = "module T\nfunc f() {\n    let x = 1;\n    x = 2;\n}\n";
    let program = Program::new(source);
    let preview = program.fixes("E200")[0].preview(program.file, source);
    assert_eq!(preview.as_deref(), Some("    var x = 1;"));

    let source = "module T\nfunc f() { return; let z = 1; }\n";
    let program = Program::new(source);
    assert_eq!(program.fixes("E002")[0].preview(program.file, source), None);
}
