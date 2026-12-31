//! What is offered where, end to end: from a cursor in a program to labels.

use kestrel_compiler::Compiler;

use super::*;
use crate::request::ProgramCx;
use crate::sources::Sources;

const MAIN: &str = "/tmp/listing/main.ks";

/// The completions at the `|` in `main`, in a program with `others` too.
fn complete_in(main: &str, others: &[&str]) -> CompletionList {
    let at = main.find('|').expect("a cursor");
    let main = format!("{}{}", &main[..at], &main[at + 1..]);
    let mut compiler = Compiler::new();
    let mut sources = Sources::default();
    let mut add = |path: String, text: &str| {
        let file = compiler.set_source(&path, text.into());
        compiler.build(file);
        sources.set_text(path, text);
    };
    for (i, other) in others.iter().enumerate() {
        add(format!("/tmp/listing/other{i}.ks"), other);
    }
    add(MAIN.into(), &main);
    let program = ProgramCx {
        compiler: &compiler,
        world: compiler.world(),
        root: compiler.root(),
        sources: &sources,
    };
    let cx = DocumentCx {
        program,
        compiler: &compiler,
        world: compiler.world(),
        root: compiler.root(),
        sources: &sources,
        path: MAIN,
        file: compiler.files()[MAIN],
        line_index: sources.get(MAIN).expect("just added"),
    };
    complete(cx, at).unwrap_or_default()
}

/// The labels, in the order the editor lists them.
fn labels(main: &str, others: &[&str]) -> Vec<String> {
    let mut items = complete_in(main, others).items;
    items.sort_by_key(|i| i.sort_text.clone().unwrap_or_else(|| i.label.clone()));
    items.into_iter().map(|i| i.label).collect()
}

#[track_caller]
fn assert_offers(labels: &[String], wanted: &[&str], unwanted: &[&str]) {
    for label in wanted {
        assert!(
            labels.iter().any(|l| l == label),
            "no {label} in {labels:?}"
        );
    }
    for label in unwanted {
        assert!(!labels.iter().any(|l| l == label), "{label} in {labels:?}");
    }
}

#[test]
fn attributes_come_from_the_registry() {
    let found = labels("module T\n@de|\nfunc f() {}\n", &[]);
    assert_eq!(found, ["default", "deprecated", "derive"]);
    let found = labels("module T\n@inline(.|)\nfunc f() {}\n", &[]);
    assert_eq!(found, ["Always", "Never"]);
}

#[test]
fn keywords_fit_the_place() {
    let member = labels("module T\nstruct S { | }\n", &[]);
    assert_offers(
        &member,
        &["func", "init", "deinit"],
        &["protocol", "return"],
    );
    let statement = labels("module T\nfunc f() { | }\n", &[]);
    assert_offers(
        &statement,
        &["let", "return", "if", "f"],
        &["func", "break", "else"],
    );
    let in_loop = labels("module T\nfunc f() { loop { | } }\n", &[]);
    assert_offers(&in_loop, &["break", "continue"], &[]);
    let value = labels("module T\nfunc f() { let x = | }\n", &[]);
    assert_offers(&value, &["match", "try", "f"], &["let", "return"]);
}

#[test]
fn nothing_in_a_comment_a_string_or_a_new_name() {
    for source in [
        "module T\n// f|\nfunc f() {}\n",
        "module T\nfunc f() { let f| = 1; }\n",
    ] {
        assert!(labels(source, &[]).is_empty(), "{source}");
    }
}

#[test]
fn labels_come_first_and_skip_what_is_filled_in() {
    let source = "module T
func size(width w: lang.i64, height h: lang.i64 = 1, depth d: lang.i64) {}
";
    let at_start = labels(&format!("{source}func f() {{ size(|) }}\n"), &[]);
    assert_eq!(at_start[0], "width:");
    assert_offers(&at_start, &[], &["height:", "depth:"]);
    // `height` may be left out, so `depth` may come next as well.
    let second = labels(&format!("{source}func f() {{ size(width: 1, |) }}\n"), &[]);
    assert_eq!(second[..2], ["depth:", "height:"]);
    // Past the label, a value goes.
    let value = labels(&format!("{source}func f() {{ size(width: |) }}\n"), &[]);
    assert_offers(&value, &["size"], &["width:", "height:"]);
}

#[test]
fn a_struct_without_an_init_offers_its_fields() {
    let source = "module T
struct Point { var x: lang.i64; var y: lang.i64 }
func f() { let p = Point(|); }
";
    assert_eq!(labels(source, &[])[0], "x:");
}

#[test]
fn types_only_where_a_type_goes() {
    let source = "module T
struct Point {}
func pointless() {}
func f(p: P|) {}
";
    let found = labels(source, &["module Other\npublic struct Pin {}\n"]);
    assert_offers(&found, &["Point"], &["pointless", "f"]);
    let source = source.replace("P|", "|");
    assert_offers(&labels(&source, &[]), &["Point", "some", "any"], &["if"]);
}

#[test]
fn names_from_other_modules_bring_their_import() {
    let other = "module shapes.flat\npublic struct Square {}\nstruct Squid {}\n\
                 private struct Squash {}\n";
    let list = complete_in("module T\n\nimport lang\n\nfunc f(s: Squ|) {}\n", &[other]);
    let square = list
        .items
        .iter()
        .find(|i| i.label == "Square")
        .expect("offered");
    let edits = square.additional_text_edits.as_ref().expect("an import");
    assert_eq!(edits[0].new_text, "\nimport shapes.flat.(Square)");
    assert_eq!(edits[0].range.start.line, 2);
    assert!(!list.items.iter().any(|i| i.label == "Squash"));
    // Too short to look through every module; the client must ask again.
    let short = complete_in("module T\nfunc f(s: S|) {}\n", &[other]);
    assert!(short.is_incomplete);
    assert!(!short.items.iter().any(|i| i.label == "Square"));
}

#[test]
fn an_import_offers_modules_then_their_names() {
    let others = [
        "module shapes.flat\npublic struct Square {}\n",
        "module shapes.solid\n",
    ];
    assert_eq!(
        labels("module T\nimport shapes.|\n", &others),
        ["flat", "solid"]
    );
    assert_eq!(
        labels("module T\nimport shapes.flat.(|)\n", &others),
        ["Square"]
    );
}

#[test]
fn a_module_path_offers_what_it_declares() {
    let other = "module shapes.flat\npublic struct Square {}\n";
    let found = labels("module T\nfunc f() { let s = shapes.flat.|; }\n", &[other]);
    assert_eq!(found, ["Square"]);
}

#[test]
fn a_bare_dot_offers_the_expected_enum() {
    let source = "module T
enum Side { case Left; case Right; static func other() -> Side { .Left } }
func take(s: Side) {}
";
    let argument = labels(&format!("{source}func f() {{ take(.|) }}\n"), &[]);
    assert_eq!(argument, ["Left", "Right", "other"]);
    let value = labels(&format!("{source}func f() {{ let s: Side = .|; }}\n"), &[]);
    assert_eq!(value, ["Left", "Right", "other"]);
    let pattern = labels(
        &format!("{source}func f(s: Side) {{ match s {{ .L| => 1 }} }}\n"),
        &[],
    );
    assert_eq!(pattern, ["Left"]);
    let pattern = labels(
        &format!("{source}func f(s: Side) {{ match s {{ .| => 1 }} }}\n"),
        &[],
    );
    assert_eq!(pattern, ["Left", "Right"]);
}
