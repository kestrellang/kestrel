// test: execution
// stdlib: true
// backends: cranelift,llvm
// warnings: checked

// Releasing memory is not observable: no warning.
module Test

import std.memory.(RawPointer)

@extern(.C, mangleName: "malloc")
func malloc(consuming size: Int64) -> RawPointer

@extern(.C, mangleName: "free")
func free(consuming ptr: RawPointer)

struct Block: Cloneable {
    var ptr: RawPointer
    func clone() -> Block { Block(ptr: unsafe malloc(8)) }
    deinit { unsafe free(self.ptr); }
}

@main
func main() -> lang.i64 {
    let b = Block(ptr: unsafe malloc(8));
    0
}
