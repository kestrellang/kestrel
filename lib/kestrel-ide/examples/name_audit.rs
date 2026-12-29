//! Lists what every identifier in a file names, to audit [`FileNames`]
//! against new syntax:
//!
//! ```text
//! cargo run --release -p kestrel-ide --example name_audit -- lang/std file.ks
//! ```

use std::time::Instant;

use kestrel_ast_builder::{Name, NodeKind};
use kestrel_compiler::Compiler;
use kestrel_ide::names::{FileNames, Role};
use kestrel_ide::semantic::Target;

fn main() {
    let mut args = std::env::args().skip(1);
    let (Some(std), Some(path)) = (args.next(), args.next()) else {
        eprintln!("usage: name_audit <std dir> <file.ks>");
        std::process::exit(2);
    };
    let mut c = Compiler::new();
    c.load_std_dir(std.as_ref());
    let file = match c.files().iter().find(|(p, _)| p.ends_with(&path)) {
        Some((_, &file)) => file,
        None => {
            let source = std::fs::read_to_string(&path).expect("readable file");
            let file = c.set_source(&path, source);
            c.build(file);
            file
        },
    };

    let world = c.world();
    let names = FileNames::new(world, c.root(), file).expect("a built file");
    let start = Instant::now();
    let roles: Vec<_> = names.identifiers().map(|t| (names.role(&t), t)).collect();
    let cold = start.elapsed();
    let start = Instant::now();
    names.identifiers().for_each(|t| {
        names.role(&t);
    });
    let warm = start.elapsed();

    let only_unresolved = args.next().as_deref() == Some("--unresolved");
    for (role, token) in &roles {
        if only_unresolved && *role != Role::Unresolved {
            continue;
        }
        let what = match role {
            Role::Symbol(Target::Entity(e)) => format!(
                "{:?} {}",
                world.get::<NodeKind>(*e).expect("a declaration"),
                world.get::<Name>(*e).map_or("", |n| n.0.as_str())
            ),
            Role::Symbol(Target::Local { .. }) => "local".into(),
            other => format!("{other:?}"),
        };
        let at = usize::from(token.text_range().start());
        println!("{at:>6} {:<20} {what}", token.text());
    }
    println!("{} identifiers, cold {cold:?}, warm {warm:?}", roles.len());
}
