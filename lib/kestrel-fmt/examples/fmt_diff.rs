//! Formats files into a directory, to compare with the originals:
//!
//! ```text
//! cargo run --release -p kestrel-fmt --example fmt_diff -- /tmp/out a.ks b.ks
//! ```

use std::path::Path;

fn main() {
    let mut args = std::env::args().skip(1);
    let out = args.next().expect("an output directory");
    for path in args {
        let source = std::fs::read_to_string(&path).expect("a readable file");
        let formatted = match kestrel_fmt::format(&source) {
            Ok(formatted) => formatted,
            Err(error) => {
                eprintln!("{path}: {error}");
                continue;
            },
        };
        match kestrel_fmt::format(&formatted) {
            Ok(again) if again == formatted => {},
            _ => eprintln!("{path}: formatting again changes it"),
        }
        let target = Path::new(&out).join(path.trim_start_matches('/'));
        std::fs::create_dir_all(target.parent().expect("a parent")).expect("a new directory");
        std::fs::write(target, formatted).expect("a writable file");
    }
}
