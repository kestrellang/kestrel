// test: execution
// stdlib: true
// backends: cranelift,llvm
// expect-stdout: 5 0 2\n6 5 1\n2 2 1 2 2\n4 2 2 2 2\n1 0 2 2 1 0\n

// Display width: terminal columns for Char, Grapheme, and Str. Wide CJK and
// emoji count 2; controls, combining marks, and zero-width format characters
// count 0; ZWJ sequences, flags, and decomposed Hangul count once per
// grapheme; U+FE0F widens a narrow base to 2.
module Test

import std.text.unicode as unicode

@main
func main() -> lang.i64 {
    // ASCII fast path, empty, controls
    println("\("hello".displayWidth) \("".displayWidth) \("a\tb\n".displayWidth)");
    // CJK, mixed, decomposed e + combining acute
    println("\("\u{65E5}\u{672C}\u{8A9E}".displayWidth) \("ab\u{65E5}c".displayWidth) \("e\u{301}".displayWidth)");
    // emoji, family ZWJ sequence, text-style heart, heart + VS16, US flag
    println("\("\u{1F600}".displayWidth) \("\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}".displayWidth) \("\u{2764}".displayWidth) \("\u{2764}\u{FE0F}".displayWidth) \("\u{1F1FA}\u{1F1F8}".displayWidth)");
    // Hangul syllables, conjoining jamo, fullwidth A, kana + combining voicing mark, zero-width space
    println("\("\u{D55C}\u{AE00}".displayWidth) \("\u{1100}\u{1161}\u{11A8}".displayWidth) \("\u{FF21}".displayWidth) \("\u{304B}\u{3099}".displayWidth) \("a\u{200B}b".displayWidth)");
    // Per-Char: ASCII, combining mark, ideographic space, unassigned CJK plane, soft hyphen, DEL
    println("\('a'.displayWidth) \('\u{301}'.displayWidth) \('\u{3000}'.displayWidth) \(unicode.displayWidth(of: '\u{20000}')) \('\u{AD}'.displayWidth) \('\u{7F}'.displayWidth)");
    0
}
