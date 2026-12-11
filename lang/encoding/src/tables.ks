module encoding

// The WHATWG index tables, loaded from the little-endian files in data/
// that tools/generate_tables.py writes. Each maps a pointer to a code
// point, with 0 for pointers the index leaves out.

import std.memory.(LiteralSlice)

/// The upper halves (bytes 0x80 to 0xFF) of every single-byte charset,
/// 128 entries each, in the order of `Charset.singleByteBlock`.
@fileconstant("data/single_byte.bin")
let SINGLE_BYTE_TABLE: LiteralSlice[UInt16]

/// index jis0208: Shift_JIS, EUC-JP and ISO-2022-JP.
@fileconstant("data/jis0208.bin")
let JIS0208_TABLE: LiteralSlice[UInt16]

/// index jis0212: EUC-JP's three-byte sequences.
@fileconstant("data/jis0212.bin")
let JIS0212_TABLE: LiteralSlice[UInt16]

/// index EUC-KR.
@fileconstant("data/euc-kr.bin")
let EUC_KR_TABLE: LiteralSlice[UInt16]

/// index gb18030: GBK and gb18030's two-byte sequences.
@fileconstant("data/gb18030.bin")
let GB18030_TABLE: LiteralSlice[UInt16]

/// index Big5. 32-bit, because some entries are above U+FFFF.
@fileconstant("data/big5.bin")
let BIG5_TABLE: LiteralSlice[UInt32]

/// index gb18030 ranges, as (pointer, code point) pairs ascending by pointer.
@fileconstant("data/gb18030-ranges.bin")
let GB18030_RANGES: LiteralSlice[UInt32]

/// The code point for `pointer` in a 16-bit index, or null.
func indexCodePoint(table: LiteralSlice[UInt16], pointer: Int64) -> Int64? {
    guard let some value = table(checked: pointer) else { return null; }
    if value == 0 { return null; }
    Int64(from: value)
}

/// The code point for `pointer` in index Big5, or null.
func big5CodePoint(pointer: Int64) -> Int64? {
    guard let some value = BIG5_TABLE(checked: pointer) else { return null; }
    if value == 0 { return null; }
    Int64(from: value)
}

/// The index gb18030 ranges code point for `pointer`, or null: four-byte
/// gb18030 sequences map whole ranges of code points arithmetically.
func gb18030RangesCodePoint(pointer: Int64) -> Int64? {
    if (pointer > 39419 and pointer < 189000) or pointer > 1237575 {
        return null;
    }
    if pointer == 7457 {
        return 0xE7C7;
    }
    // Binary search for the last range starting at or before `pointer`.
    var low: Int64 = 0;
    var high = GB18030_RANGES.count / 2 - 1;
    while low < high {
        let middle = (low + high + 1) / 2;
        if Int64(from: GB18030_RANGES(2 * middle)) <= pointer {
            low = middle;
        } else {
            high = middle - 1;
        }
    }
    let start = Int64(from: GB18030_RANGES(2 * low));
    Int64(from: GB18030_RANGES(2 * low + 1)) + pointer - start
}
