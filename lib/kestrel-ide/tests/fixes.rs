//! Each fix, applied to a program with the problem, gives a program without
//! it. Problems come from the real checks, so a diagnostic whose label moves
//! fails here instead of quietly losing its fix.

use std::path::Path;

use kestrel_compiler::Compiler;
use kestrel_compiler_driver::{CompilerDriver, analyze_to_codespan};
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

    /// What is reported, each with the message an editor makes of it.
    fn reported(&self) -> Vec<(Problem, String)> {
        let driver = CompilerDriver::new(&self.compiler);
        let analyzed = driver
            .check_files(|f| f == self.file, || false)
            .expect("not stopped");
        let analyzed = analyzed.iter().map(analyze_to_codespan);
        let all = self.compiler.diagnostics().into_iter().chain(analyzed);
        all.filter_map(|d| {
            let label = d.labels.iter().find(|l| l.file_id == self.file.index())?;
            let shown = format!("{}: {}\n{}", d.message, label.message, d.notes.join("\n"));
            let problem = Problem {
                code: d.code.clone()?,
                message: d.message.clone(),
                file: self.file,
                range: label.range.clone(),
            };
            Some((problem, shown))
        })
        .collect()
    }

    fn problems(&self) -> Vec<Problem> {
        self.reported().into_iter().map(|(p, _)| p).collect()
    }

    /// The fixes for the first `code`, which the editor's longer message
    /// doesn't change.
    fn fixes(&self, code: &str) -> Vec<Fix> {
        let reported = self.reported();
        let (problem, shown) = reported
            .iter()
            .find(|(p, _)| p.code == code)
            .unwrap_or_else(|| panic!("no {code} in {reported:#?}"));
        let found = |p: &Problem| fixes(self.compiler.world(), self.compiler.root(), p);
        let fixes = found(problem);
        let in_editor = Problem {
            message: shown.clone(),
            ..problem.clone()
        };
        assert_eq!(found(&in_editor), fixes);
        fixes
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
    resolves_in(Program::new, code, before, title, after);
}

#[track_caller]
fn resolves_with_std(code: &str, before: &str, title: &str, after: &str) {
    resolves_in(Program::with_std, code, before, title, after);
}

#[track_caller]
fn resolves_in(program: fn(&str) -> Program, code: &str, before: &str, title: &str, after: &str) {
    check(&program(before), code, before, title, after);
    let left = program(after).problems();
    assert!(left.iter().all(|p| p.code != code), "{left:#?}");
}

/// [`resolves`] for a one-line change to a program that is otherwise `rest`.
#[track_caller]
fn rewrites(code: &str, rest: &str, before: &str, title: &str, after: &str) {
    let program = |line: &str| format!("module T\n{rest}\n{line}\n");
    resolves(code, &program(before), title, &program(after));
}

/// [`rewrites`], with the std.
#[track_caller]
fn rewrites_with_std(code: &str, rest: &str, before: &str, title: &str, after: &str) {
    let program = |line: &str| format!("module T\n{rest}\n{line}\n");
    resolves_with_std(code, &program(before), title, &program(after));
}

fn titles(fixes: &[Fix]) -> Vec<&str> {
    fixes.iter().map(|f| f.title.as_str()).collect()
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
    assert_eq!(titles(&fixes), ["Add the missing cases", "Add a '_' arm"]);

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

// ===== Calls =====

const SHAPES: &str = "struct Point { var x: lang.i64 }\n\
    enum Shape { case Rect(width: lang.i64, height: lang.i64) }";

#[test]
fn a_struct_or_case_takes_its_declared_labels() {
    rewrites(
        "E113",
        SHAPES,
        "func f() -> Point { Point(a: 1) }",
        "Change to 'x'",
        "func f() -> Point { Point(x: 1) }",
    );
    rewrites(
        "E113",
        SHAPES,
        "func f() -> Shape { Shape.Rect(1, h: 2) }",
        "Correct the argument labels",
        "func f() -> Shape { Shape.Rect(width: 1, height: 2) }",
    );
}

#[test]
fn extra_type_arguments_go() {
    let decls = "func one[T](x: T) -> T { x }\nfunc plain(x: lang.i64) -> lang.i64 { x }";
    rewrites(
        "E113",
        decls,
        "func f() -> lang.i64 { one[lang.i64, lang.i1](1) }",
        "Remove the extra type arguments",
        "func f() -> lang.i64 { one[lang.i64](1) }",
    );
    rewrites(
        "E113",
        decls,
        "func f() -> lang.i64 { plain[lang.i64](1) }",
        "Remove the type arguments",
        "func f() -> lang.i64 { plain(1) }",
    );
    rewrites(
        "E131",
        decls,
        "func f() -> lang.i64 { one[](1) }",
        "Remove the type arguments",
        "func f() -> lang.i64 { one(1) }",
    );
}

#[test]
fn a_pipe_is_written_as_its_message_says() {
    let decls = "func scale(x: Int64, by k: Int64) -> Int64 { x * k }\n\
        func grow(by k: Int64) -> Int64 { k }\n\
        func half(x: Int64) -> Int64? { .Some(x) }";
    rewrites_with_std(
        "E113",
        decls,
        "func f() -> Int64 { 3 |> grow }",
        "Change to 'grow(by: _)'",
        "func f() -> Int64 { 3 |> grow(by: _) }",
    );
    rewrites_with_std(
        "E113",
        decls,
        "func f() -> Int64 { 3 |> scale(by: 2) }",
        "Change to 'scale(_, by: 2)'",
        "func f() -> Int64 { 3 |> scale(_, by: 2) }",
    );
    rewrites_with_std(
        "E107",
        decls,
        "func f() -> Int64 { 3 |> half ?? 0 }",
        "Parenthesize the pipe",
        "func f() -> Int64 { (3 |> half) ?? 0 }",
    );
}

#[test]
fn a_lossy_conversion_says_how_it_loses() {
    let source = "module T\nfunc f(n: Int64) { let a = Int8(from: n); }\n";
    let program = Program::with_std(source);
    let fixes = program.fixes("E107");
    let expected = [
        "Convert with 'exactly:'",
        "Convert with 'truncating:'",
        "Convert with 'clamping:'",
    ];
    assert_eq!(titles(&fixes), expected);
    assert!(fixes.iter().all(|f| !f.preferred));
    for fix in &fixes {
        assert_eq!(
            Program::with_std(&fix.apply(program.file, source)).problems(),
            vec![]
        );
    }
    rewrites_with_std(
        "E107",
        "",
        "func f(n: Int64) -> Float64 { Float64(from: n) }",
        "Convert with 'rounding:'",
        "func f(n: Int64) -> Float64 { Float64(rounding: n) }",
    );
}

#[test]
fn only_a_known_conversion_is_offered() {
    let program = Program::with_std("module T\nfunc f(b: Bool) { let a = Int8(from: b); }\n");
    assert_eq!(program.fixes("E107"), vec![]);
}

// ===== Expressions =====

#[test]
fn chaining_on_a_plain_value_becomes_a_member_access() {
    rewrites_with_std(
        "E157",
        "struct Point { var x: Int64 }",
        "func f(p: Point) { let a = p?.x; }",
        "Change '?.' to '.'",
        "func f(p: Point) { let a = p.x; }",
    );
}

#[test]
fn an_unsafe_use_can_be_marked() {
    let decls = "unsafe func risky(x: lang.i64) -> lang.i64 { x }";
    let title = "Mark as 'unsafe', once you have checked its contract";
    let before = "func f() -> lang.i64 { risky(x) }".replace('x', "1");
    let after = before.replace("risky(", "unsafe risky(");
    rewrites("E641", decls, &before, title, &after);
    // Nobody but the user can say that it is safe.
    let program = Program::new(&format!("module T\n{decls}\n{before}\n"));
    assert!(!program.fixes("E641")[0].preferred);
}

#[test]
fn unsafe_goes_before_a_borrow() {
    rewrites_with_std(
        "E641",
        "",
        "func f(xs: Array[Int64]) { let a = &xs(unchecked: 0); }",
        "Mark as 'unsafe', once you have checked its contract",
        "func f(xs: Array[Int64]) { let a = unsafe &xs(unchecked: 0); }",
    );
}

#[test]
fn an_unneeded_unsafe_goes() {
    let title = "Remove the unneeded 'unsafe'";
    let fine = "func fine() -> lang.i64 { 1 }";
    let after = "func f() -> lang.i64 { fine() }";
    let before = "func f() -> lang.i64 { unsafe fine() }";
    rewrites("E642", fine, before, title, after);
    let before = "func f() -> lang.i64 { unsafe { fine() } }";
    rewrites("E642", fine, before, title, after);
    // Several statements would become a closure.
    let source = format!("module T\n{fine}\nfunc f() {{ unsafe {{ let a = 1; fine(); }} }}\n");
    assert_eq!(Program::new(&source).fixes("E642"), vec![]);
}

#[test]
fn a_wide_escape_becomes_unicode() {
    rewrites(
        "E701",
        "",
        "func f() -> lang.i32 { '\\xFF' }",
        "Change to '\\u{FF}'",
        "func f() -> lang.i32 { '\\u{FF}' }",
    );
}

// ===== Variables and fields =====

#[test]
fn a_member_makes_its_variable_var() {
    let decls = "struct Point { var x: lang.i64 }\nfunc bump(mutating n: lang.i64) {}";
    rewrites(
        "E203",
        decls,
        "func f() { let p = Point(x: 1); bump(p.x); }",
        "Change 'let' to 'var' for 'p'",
        "func f() { var p = Point(x: 1); bump(p.x); }",
    );
    rewrites(
        "E201",
        decls,
        "func f() { let p = Point(x: 1); p.x = 2; }",
        "Change 'let' to 'var' for 'p'",
        "func f() { var p = Point(x: 1); p.x = 2; }",
    );
    rewrites(
        "E210",
        decls,
        "func f() { let p = Point(x: 1); let r = &mutating p.x; }",
        "Change 'let' to 'var' for 'p'",
        "func f() { var p = Point(x: 1); let r = &mutating p.x; }",
    );
}

#[test]
fn an_assigned_field_becomes_var() {
    resolves(
        "E201",
        "module T\nstruct P { let x: lang.i64 }\nfunc f() { var p = P(x: 1); p.x = 2; }\n",
        "Change 'let' to 'var' for the field 'x'",
        "module T\nstruct P { var x: lang.i64 }\nfunc f() { var p = P(x: 1); p.x = 2; }\n",
    );
}

#[test]
fn a_reference_is_bound_by_let() {
    rewrites(
        "E209",
        "",
        "func f(x: lang.i64) { var r = &x; }",
        "Change 'var' to 'let'",
        "func f(x: lang.i64) { let r = &x; }",
    );
}

#[test]
fn a_property_that_changes_is_a_var() {
    let title = "Change 'let' to 'var'";
    let cases = [
        ("E413", "let n: Int64 { 0 }"),
        ("E638", "let n: Int64 { didSet { } }"),
        ("E639", "lazy let n: Int64 = 1"),
    ];
    for (code, property) in cases {
        let before = format!("struct S {{ {property} }}");
        let after = before.replace("let", "var");
        rewrites_with_std(code, "", &before, title, &after);
    }
}

// ===== Declarations =====

#[test]
fn a_recursive_enum_becomes_indirect() {
    rewrites(
        "E429",
        "",
        "public enum Tree { case Leaf case Node(Tree) }",
        "Make the enum 'indirect'",
        "public indirect enum Tree { case Leaf case Node(Tree) }",
    );
}

#[test]
fn a_function_without_a_body_gets_one() {
    rewrites(
        "E623",
        "",
        "func f() -> lang.i64",
        "Add a body",
        "func f() -> lang.i64 { fatalError(\"TODO\") }",
    );
    rewrites("E623", "", "func f()", "Add a body", "func f() {}");
}

#[test]
fn a_moved_parameter_can_be_consumed() {
    rewrites_with_std(
        "E503",
        "struct R: not Copyable { var x: Int64 }\nfunc take(consuming r: R) {}",
        "func f(r: R) { take(r) }",
        "Declare 'r' as 'consuming'",
        "func f(consuming r: R) { take(r) }",
    );
}

#[test]
fn a_reference_parameter_says_so_in_its_type() {
    rewrites(
        "E480",
        "",
        "func f(mutating x: &lang.i64) {}",
        "Move 'mutating' into the type",
        "func f(x: &mutating lang.i64) {}",
    );
    rewrites(
        "E480",
        "",
        "func f(consuming x: &lang.i64) {}",
        "Remove 'consuming' from 'x'",
        "func f(x: &lang.i64) {}",
    );
}

#[test]
fn an_extern_function_takes_what_c_does() {
    rewrites_with_std(
        "E611",
        "",
        "@extern(.C) func f(mutating x: Int32)",
        "Pass a '&mutating' pointer",
        "@extern(.C) func f(x: &mutating Int32)",
    );
    rewrites_with_std(
        "E612",
        "",
        "@extern func f(consuming x: Int32)",
        "Use the C calling convention",
        "@extern(.C) func f(consuming x: Int32)",
    );
    rewrites_with_std(
        "E612",
        "",
        "@extern(mangleName: \"g\") func f(consuming x: Int32)",
        "Use the C calling convention",
        "@extern(.C, mangleName: \"g\") func f(consuming x: Int32)",
    );
}

#[test]
fn a_c_function_type_needs_an_entry_point() {
    let used = "func f() { let g: @extern(.C) (Int32) -> Int32 = plain; }";
    resolves_with_std(
        "E647",
        &format!("module T\nfunc plain(x: Int32) -> Int32 {{ x }}\n{used}\n"),
        "Add '@export(.C)' to the function",
        &format!("module T\n@export(.C)\nfunc plain(x: Int32) -> Int32 {{ x }}\n{used}\n"),
    );
}

// ===== Members =====

#[test]
fn a_method_matches_its_requirement() {
    let decls = "struct Tok: not Copyable { var id: lang.i64 }\n\
        protocol Sink { func put(t: lang.i64, consuming u: Tok) }";
    rewrites(
        "E469",
        decls,
        "struct S: Sink { func put(t: lang.i64, u: Tok) {} }",
        "Declare 'u' as 'consuming'",
        "struct S: Sink { func put(t: lang.i64, consuming u: Tok) {} }",
    );
    rewrites(
        "E477",
        "protocol Factory { static func make() -> lang.i64 }",
        "struct S: Factory { public func make() -> lang.i64 { 1 } }",
        "Make 'make' 'static'",
        "struct S: Factory { public static func make() -> lang.i64 { 1 } }",
    );
    rewrites(
        "E477",
        "protocol Reader { func read() -> lang.i64 }",
        "struct S: Reader { mutating func read() -> lang.i64 { 1 } }",
        "Remove 'mutating'",
        "struct S: Reader { func read() -> lang.i64 { 1 } }",
    );
}

#[test]
fn an_unsafe_protocol_is_conformed_to_as_unsafe() {
    rewrites(
        "E644",
        "unsafe protocol Trusted {}",
        "struct A: Trusted {}",
        "Conform as 'unsafe', once you have checked its contract",
        "struct A: unsafe Trusted {}",
    );
}

// ===== Types =====

#[test]
fn a_protocol_is_held_by_any_or_some() {
    let decls = "protocol Shape { func area() -> Int64 }";
    let title = "Change to 'any Shape'";
    rewrites_with_std(
        "E144",
        decls,
        "struct S { var s: Shape }",
        title,
        "struct S { var s: any Shape }",
    );
    let source = format!("module T\n{decls}\nfunc f(s: Shape) {{}}\n");
    let program = Program::with_std(&source);
    let fixes = program.fixes("E144");
    assert_eq!(titles(&fixes), [title, "Change to 'some Shape'"]);
    for fix in &fixes {
        let fixed = fix.apply(program.file, &source);
        assert_eq!(Program::with_std(&fixed).problems(), vec![]);
    }
}

#[test]
fn a_closure_parameter_has_the_access_its_kind_needs() {
    rewrites(
        "E625",
        "",
        "func f(n: lang.i64, g: mutating () -> ()) {}",
        "Declare 'g' as 'mutating'",
        "func f(n: lang.i64, mutating g: mutating () -> ()) {}",
    );
    rewrites(
        "E625",
        "",
        "func f(mutating g: any consuming () -> ()) {}",
        "Change 'mutating' to 'consuming' for 'g'",
        "func f(consuming g: any consuming () -> ()) {}",
    );
}

#[test]
fn a_stored_closure_is_boxed() {
    let source = "module T\nstruct S { var f: (() -> Int64, mutating () -> ()) }\n";
    let program = Program::with_std(source);
    let fixes = program.fixes("E626");
    let expected = [
        "any () -> Int64, any ()",
        "any consuming () -> Int64, any consuming ()",
    ];
    assert_eq!(fixes.len(), expected.len());
    for (fix, types) in fixes.iter().zip(expected) {
        let fixed = fix.apply(program.file, source);
        assert_eq!(
            fixed,
            format!("module T\nstruct S {{ var f: ({types} -> ()) }}\n")
        );
        assert_eq!(Program::with_std(&fixed).problems(), vec![]);
    }
}

#[test]
fn a_removed_closure_kind_becomes_the_boxed_one() {
    rewrites(
        "E812",
        "",
        "func f(g: escaping () -> ()) {}",
        "Change to 'any'",
        "func f(g: any () -> ()) {}",
    );
    rewrites(
        "E813",
        "",
        "func f(consuming g: consuming () -> ()) {}",
        "Change to 'any consuming'",
        "func f(consuming g: any consuming () -> ()) {}",
    );
}

// ===== Patterns =====

#[test]
fn a_backwards_range_is_turned_round() {
    rewrites_with_std(
        "E318",
        "",
        "func f(n: Int64) -> Int64 { match n { 10..=0 => 1, _ => 2 } }",
        "Swap the bounds",
        "func f(n: Int64) -> Int64 { match n { 0..=10 => 1, _ => 2 } }",
    );
}

#[test]
fn a_struct_pattern_can_ignore_fields() {
    let decls = "struct P { var x: lang.i64; var y: lang.i64 }";
    let title = "Ignore the other fields with '..'";
    let text =
        |pattern: &str| format!("func f(p: P) -> lang.i64 {{ match p {{ {pattern} => 1 }} }}");
    for (before, after) in [
        ("P { x }", "P { x, .. }"),
        ("P { x, }", "P { x, .. }"),
        ("P { }", "P { .. }"),
    ] {
        rewrites("E321", decls, &text(before), title, &text(after));
    }
}

// ===== Attributes =====

#[test]
fn an_attribute_that_does_nothing_goes() {
    let after = "@inline\nfunc f() {}";
    let before = "@inline\n@inline\nfunc f() {}";
    rewrites("E901", "", before, "Remove '@inline'", after);
    // What else is on its line stays.
    let before = "@inline // why\nprotocol P { @inline func f() }";
    let title = "Remove '@inline'";
    let after = "@inline // why\nprotocol P { func f() }";
    check(
        &Program::new(&format!("module T\n{before}\n")),
        "E905",
        &format!("module T\n{before}\n"),
        title,
        &format!("module T\n{after}\n"),
    );
    rewrites(
        "E910",
        "",
        "@nonExhaustive\nenum E { case A }",
        "Remove '@nonExhaustive'",
        "enum E { case A }",
    );
}

#[test]
fn an_attributes_arguments_are_put_right() {
    let cases = [
        (
            "E903",
            "@extern(.Rust) func f()",
            "Change to 'C'",
            "@extern(.C) func f()",
        ),
        (
            "E904",
            "@extern(mangleName: \"a\", .C) func f()",
            "Move before the labelled arguments",
            "@extern(.C, mangleName: \"a\") func f()",
        ),
        (
            "E904",
            "@extern(.C, mangleName: \"a\", mangleName: \"b\") func f()",
            "Remove the repeated argument",
            "@extern(.C, mangleName: \"a\") func f()",
        ),
        (
            "E907",
            "@align(16, 8) struct S { var x: lang.i64 }",
            "Remove the extra argument",
            "@align(16) struct S { var x: lang.i64 }",
        ),
        (
            "E914",
            "@platform(.linux, .Darwin) func f() {}",
            "Change to 'Linux'",
            "@platform(.Linux, .Darwin) func f() {}",
        ),
    ];
    for (code, before, title, after) in cases {
        rewrites(code, "", before, title, after);
    }
}

#[test]
fn what_is_derived_is_put_right() {
    let cases = [
        (
            "E950",
            "@derive(Equtable) struct P { var x: Int64 }",
            "Change to 'Equatable'",
            "@derive(Equatable) struct P { var x: Int64 }",
        ),
        (
            "E953",
            "@derive(Equatable, Equatable) struct P { var x: Int64 }",
            "Remove 'Equatable' from '@derive'",
            "@derive(Equatable) struct P { var x: Int64 }",
        ),
        (
            "E951",
            "@derive(Copyable) struct P { var x: Int64 }",
            "Remove 'Copyable' from '@derive'",
            "struct P { var x: Int64 }",
        ),
        (
            "E958",
            "@derive(Hashable) struct P { var x: Int64 }",
            "Derive 'Equatable' too",
            "@derive(Equatable, Hashable) struct P { var x: Int64 }",
        ),
    ];
    for (code, before, title, after) in cases {
        rewrites_with_std(code, "", before, title, after);
    }
}
