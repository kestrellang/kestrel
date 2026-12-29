use super::*;

/// Check that `source` formats to `expected`, and that this is stable.
#[track_caller]
fn check(source: &str, expected: &str) {
    let formatted = format(source).expect("formats");
    assert_eq!(formatted, expected);
    assert_eq!(format(&formatted).expect("formats again"), expected);
}

#[track_caller]
fn unchanged(source: &str) {
    check(source, source);
}

#[test]
fn spaces_between_tokens() {
    check(
        "module  T\nfunc f [ T ] ( a : Int64 ,b:T )->Int64{let x=a+ -1 ;x*2}\n",
        "module T\nfunc f[T](a: Int64, b: T) -> Int64 { let x = a + -1; x * 2 }\n",
    );
    check(
        "module T\nfunc f(x: &  T, y: T ?) -> ! { g ( x ) . h (.Some( 1 ), [ 1,2 ], 0 ..< 3) }\n",
        "module T\nfunc f(x: &T, y: T?) -> ! { g(x).h(.Some(1), [1, 2], 0..<3) }\n",
    );
    check(
        "module T\nextend Box:Copyable where T:Copyable { }\n",
        "module T\nextend Box: Copyable where T: Copyable {}\n",
    );
}

#[test]
fn an_open_range_is_apart_from_what_follows() {
    unchanged(
        "module T\nfunc f(x: Int64, r: Rect) -> Int64 {\n    match x { ..<0 => 1, 0..=5 => 2, 6.. => 3 }\n    match r { is Rect { w, .. } => w }\n}\n",
    );
}

#[test]
fn a_contextual_keyword_is_apart_from_a_function_type() {
    unchanged("module T\nfunc f(g: any (Int64) -> Bool, h: some mutating (&T) -> ()) {}\n");
}

#[test]
fn a_case_starts_with_a_dot() {
    unchanged(
        "module T\nfunc f(c: C) -> C {\n    match c {\n        .A or .B => .A,\n        _ => { return .B; }\n    }\n}\n",
    );
}

#[test]
fn blocks_are_indented_by_four() {
    check(
        "module T\nstruct S {\nvar x: Int64\n  func f() {\nif a {\n\tb();\n} else {\nc();\n}\n}\n}\n",
        "module T\nstruct S {\n    var x: Int64\n    func f() {\n        if a {\n            b();\n        } else {\n            c();\n        }\n    }\n}\n",
    );
}

#[test]
fn a_body_is_measured_from_its_declaration() {
    unchanged(
        "module T\nfunc f[T](\n    a: T,\n    b: T\n) -> T\n    where T: A,\n          T: B {\n    a\n}\n",
    );
    unchanged(
        "module T\nfunc f(c: C) {\n    match c {\n        .A\n            or .B => {\n            g();\n        }\n    }\n}\n",
    );
}

#[test]
fn a_closure_is_measured_from_its_line() {
    unchanged(
        "module T\nfunc f() {\n    let x = a\n        .map { (y) in\n            y\n        }\n        .b();\n}\n",
    );
}

#[test]
fn a_continuation_is_set_in_but_stays_lined_up() {
    check(
        "module T\nfunc f() {\n    let x = a\n    .b();\n}\n",
        "module T\nfunc f() {\n    let x = a\n        .b();\n}\n",
    );
    check(
        "module T\nfunc f() {\n  g(a,\n    b,\n    c);\n}\n",
        "module T\nfunc f() {\n    g(a,\n      b,\n      c);\n}\n",
    );
}

#[test]
fn declarations_are_level_with_their_attributes() {
    check(
        "module T\n@derive(Equatable)\n  enum E { case A }\n",
        "module T\n@derive(Equatable)\nenum E { case A }\n",
    );
}

#[test]
fn comments_go_with_the_code_they_are_about() {
    check(
        "// File.\nmodule T\n\n  /// Doc.\nfunc f() {\n// First.\na();   // Lined up.\n  // Last.\n}\n",
        "// File.\nmodule T\n\n/// Doc.\nfunc f() {\n    // First.\n    a();   // Lined up.\n    // Last.\n}\n",
    );
}

#[test]
fn blank_lines() {
    check(
        "\n\nmodule T\n\n\n\nfunc f() {\n\n    a();\n\n\n    b();\n\n}\n\n\n",
        "module T\n\nfunc f() {\n    a();\n\n    b();\n}\n",
    );
    check("module T", "module T\n");
}

#[test]
fn spaces_at_the_end_of_a_line_go() {
    check(
        "module T  \nfunc f() {}   // c  \n",
        "module T\nfunc f() {}   // c\n",
    );
}

#[test]
fn windows_line_endings_stay() {
    check(
        "module T\r\nfunc f() {\r\na()  \r\n}\r\n",
        "module T\r\nfunc f() {\r\n    a()\r\n}\r\n",
    );
}

#[test]
fn strings_are_left_alone() {
    unchanged("module T\nfunc f() { g(\"a  \\( x )  b\", \"\"\"\n  raw\n    text\n\"\"\"); }\n");
}

#[test]
fn pieces_of_a_string_stay_level() {
    unchanged("module T\nfunc f() -> String {\n    \"a\" +\n    \"b\" +\n    \"c\"\n}\n");
}

#[test]
fn a_file_with_a_syntax_error_is_not_touched() {
    let at = |source| match format(source) {
        Err(FormatError::Syntax { at, .. }) => at,
        other => panic!("expected a syntax error, got {other:?}"),
    };
    assert!(at("module T\nfunc f( {\n") > 9);
    assert_eq!(at("module T\n/* never closed\n"), 9);
}

#[test]
fn edits_touch_only_what_changes() {
    let edits = edits("module T\nfunc f() { a( ) }\n").expect("formats");
    assert_eq!(
        edits,
        [Edit {
            range: 22..23,
            new_text: String::new()
        }]
    );
}

/// The std is written in the style the formatter follows; formatting it must
/// at least work, keep every token and be stable.
#[test]
fn the_std_formats() {
    let std = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../../lang/std");
    let mut pending = vec![std];
    let mut formatted = 0;
    while let Some(path) = pending.pop() {
        if path.is_dir() {
            let entries = std::fs::read_dir(&path).expect("a readable directory");
            pending.extend(entries.map(|e| e.expect("an entry").path()));
        } else if path.extension().is_some_and(|e| e == "ks") {
            let source = std::fs::read_to_string(&path).expect("a readable file");
            let once = format(&source).unwrap_or_else(|e| panic!("{}: {e}", path.display()));
            let twice = format(&once).expect("formats again");
            assert!(once == twice, "{} is not stable", path.display());
            formatted += 1;
        }
    }
    assert!(formatted > 100);
}
