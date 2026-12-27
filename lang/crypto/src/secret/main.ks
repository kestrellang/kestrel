module crypto.secret

import std.memory.(RawPointer, RcBox)

// Storage for key material that is overwritten before it is freed.
//
// Freed memory keeps its contents until something reuses it, so a key
// that was merely dropped can still turn up in a core dump, a swap file
// or a later out-of-bounds read. `SecretBytes` clears the buffer when
// the last copy of the value goes away.
//
// What it can't reach: arrays handed out by `.bytes` that are still
// alive, copies the caller made, and the registers, stack slots and
// temporary arrays the arithmetic used along the way.

/// Key material, wiped when the last copy is dropped. Copies share one
/// buffer, as copies of an `Array` do.
struct SecretBytes: Cloneable {
    private var box: RcBox[SecretBuffer]

    /// Takes a private copy of `bytes`.
    init(copying bytes: &Slice[UInt8]) {
        self.box = RcBox(SecretBuffer(bytes: bytes.toOwned()));
    }

    /// The contents, sharing the wiped buffer. If the returned array
    /// outlives this value, its owner is responsible for the contents.
    var bytes: Array[UInt8] { self.box.value.bytes.clone() }

    var count: Int64 { self.box.value.bytes.count }

    func clone() -> SecretBytes { SecretBytes(box: self.box.clone()) }

    init(box box: RcBox[SecretBuffer]) { self.box = box; }
}

/// The one owner of a secret buffer.
struct SecretBuffer: not Copyable {
    var bytes: Array[UInt8]

    init(bytes bytes: Array[UInt8]) { self.bytes = bytes; }

    deinit { wipe(self.bytes); }
}

/// Overwrites `bytes` with zeros in a way the optimizer can't drop. If
/// another array still shares the buffer, copy-on-write leaves that
/// array intact.
func wipe(mutating bytes: Array[UInt8]) {
    if bytes.count == 0 { return; }
    // The write makes the buffer unique before its address is taken.
    bytes(0) = UInt8.zero;
    let count = bytes.count;
    unsafe secureZero(bytes.asUnsafeSlice().pointer.asRaw(), count);
}

/// `wipe` for a number held as limbs.
func wipeLimbs(mutating limbs: Array[UInt64]) {
    if limbs.count == 0 { return; }
    limbs(0) = UInt64.zero;
    let count = limbs.count * 8;
    unsafe secureZero(limbs.asUnsafeSlice().pointer.asRaw(), count);
}

// `memset` right before `free` is a dead store that LLVM removes. These
// are specified never to be optimized away.

@platform(.Darwin)
@extern(.C, mangleName: "memset_s")
func memset_s(consuming dest: RawPointer, consuming size: Int64, consuming value: Int32, consuming count: Int64) -> Int32

@platform(.Darwin)
unsafe func secureZero(pointer: RawPointer, count: Int64) { let _ = unsafe memset_s(pointer, count, 0, count); }

@platform(.Linux)
@extern(.C, mangleName: "explicit_bzero")
func explicit_bzero(consuming dest: RawPointer, consuming count: Int64)

@platform(.Linux)
unsafe func secureZero(pointer: RawPointer, count: Int64) { unsafe explicit_bzero(pointer, count); }

@platform(.Emscripten)
@extern(.C, mangleName: "explicit_bzero")
func explicit_bzero(consuming dest: RawPointer, consuming count: Int64)

@platform(.Emscripten)
unsafe func secureZero(pointer: RawPointer, count: Int64) { unsafe explicit_bzero(pointer, count); }
