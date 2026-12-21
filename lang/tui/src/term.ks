// Bindings to tui_term.c: raw mode, terminal size, input with a timeout,
// resize notification and restoring the terminal. Internal to tui.

module tui

import std.memory.(Pointer)

@extern(.C)
func tui_enable_raw() -> Int32

@extern(.C)
func tui_disable_raw() -> Int32

@extern(.C)
func tui_restore()

@extern(.C)
func tui_set_restore_sequence(bytes: Pointer[UInt8], count: Int64)

@extern(.C)
func tui_size() -> Int64

@extern(.C)
func tui_read(bytes: Pointer[UInt8], count: Int64, timeoutMilliseconds: Int64) -> Int64

@extern(.C)
func tui_take_resized() -> Int32

/// The terminal's size as (columns, rows), or `null` when stdout isn't a
/// terminal.
public func terminalSize() -> (Int64, Int64)? {
    let packed = unsafe tui_size();
    if packed == 0 { return null }
    .Some((packed / 4294967296, packed % 4294967296))
}

/// Turns raw mode on. Undone by `disableRawMode`, by `restoreTerminal`,
/// and automatically when the process exits or crashes.
func enableRawMode() -> Result[(), IoError] {
    if unsafe tui_enable_raw() < 0 { return .Err(IoError.last()) }
    .Ok(())
}

func disableRawMode() -> Result[(), IoError] {
    if unsafe tui_disable_raw() < 0 { return .Err(IoError.last()) }
    .Ok(())
}

/// Sets the escape sequence written when the terminal is restored, on exit
/// or on a crash.
func setRestoreSequence(text: String) {
    var bytes = Array[UInt8]();
    bytes.append(contentsOf: text.bytes);
    unsafe tui_set_restore_sequence(bytes.asPointer(), bytes.count);
}

/// Writes the restore sequence and leaves raw mode, now.
func restoreTerminal() {
    unsafe tui_restore();
}

/// Reads whatever input is waiting, waiting up to `timeout` milliseconds
/// (negative: forever). Empty on timeout; `null` at end of input.
func readInput(timeoutMilliseconds: Int64) -> Result[Array[UInt8]?, IoError] {
    var buf = Array[UInt8](repeating: 0, count: 256);
    let n = unsafe tui_read(buf.asPointer(), 256, timeoutMilliseconds);
    if n == -2 { return .Ok(null) }
    if n < 0 { return .Err(IoError.last()) }
    var out = Array[UInt8](capacity: n);
    for i in 0..<n { out.append(buf(i)); }
    .Ok(.Some(out))
}

/// Whether the terminal was resized since the last check.
func takeResized() -> Bool {
    unsafe tui_take_resized() != 0
}
