// test: execution
// stdlib: true
// backends: cranelift,llvm
// c-source: c_abi_callbacks.c
// expect-stdout: 47\ntrue\n0\n0\n

// An `@export(.C)` function named straight into `NullableCFunction(...)`,
// with `F` taken from the expected type rather than from a `let f: CFn`
// first, as wgpu's `*CallbackInfo` fields are filled. The named function
// adopts the expected C kind; it must not be pinned to a normal function
// type by the generic `init(f: F)` (E624 / E647 regression, e16b942d).

module Test

type IntFn = @extern(.C) (Int64, Pointer[Int64]) -> Int64

struct CallbackInfo: FFISafe {
    var callback: NullableCFunction[IntFn];
    var userdata: Pointer[Int64];
}

@export(.C, mangleName: "kestrel_nullable_add_userdata")
func addUserdata(x: Int64, userdata: Pointer[Int64]) -> Int64 {
    x + unsafe userdata.read()
}

@extern(.C, mangleName: "cb_apply_info")
func applyInfo(info: CallbackInfo, x: Int64) -> Int64
@extern(.C, mangleName: "cb_is_null")
func isNull(f: NullableCFunction[IntFn]) -> Int64

@main
func main() -> lang.i64 {
    var offset: Int64 = 40;
    let state = Pointer(to: offset);
    // A struct field's expected type picks `F`.
    let info = CallbackInfo(callback: NullableCFunction(addUserdata), userdata: state);
    // A binding's annotation picks `F`.
    let annotated: NullableCFunction[IntFn] = NullableCFunction(addUserdata);
    unsafe {
        println(applyInfo(info, 7));
        println(annotated.isNull == false);
        // A parameter's type picks `F`.
        println(isNull(NullableCFunction(addUserdata)));
        println(isNull(annotated));
    }
    0
}
