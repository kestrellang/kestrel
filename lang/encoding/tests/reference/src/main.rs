//! Decodes "<label> <hex bytes>" lines from stdin with encoding_rs and
//! prints the hex of the UTF-8 result, or "?" for an unknown label. Same
//! protocol as differential.ks.

use std::io::{self, BufRead, Write};

fn main() {
    let stdin = io::stdin();
    let mut out = io::BufWriter::new(io::stdout());
    for line in stdin.lock().lines() {
        let line = line.expect("read stdin");
        let Some((label, digits)) = line.split_once(' ') else { continue };
        let (Some(encoding), Some(bytes)) = (encoding_rs::Encoding::for_label(label.as_bytes()), decode_hex(digits)) else {
            writeln!(out, "?").unwrap();
            continue;
        };
        // `decode` sniffs a byte order mark, as `Charset.decode` does.
        let (text, _, _) = encoding.decode(&bytes);
        let hex: String = text.as_bytes().iter().map(|b| format!("{b:02x}")).collect();
        writeln!(out, "{hex}").unwrap();
    }
}

fn decode_hex(digits: &str) -> Option<Vec<u8>> {
    (0..digits.len())
        .step_by(2)
        .map(|i| u8::from_str_radix(digits.get(i..i + 2)?, 16).ok())
        .collect()
}
