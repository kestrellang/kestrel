// test: diagnostics
// stdlib: false

module Test

func testI8() -> lang.ptr[lang.i8] {
    lang.cast_ptr[_, lang.i8](lang.ptr_null[lang.i8]())
}

func testI16() -> lang.ptr[lang.i16] {
    lang.cast_ptr[_, lang.i16](lang.ptr_null[lang.i8]())
}

func testI32() -> lang.ptr[lang.i32] {
    lang.cast_ptr[_, lang.i32](lang.ptr_null[lang.i8]())
}

func testF32() -> lang.ptr[lang.f32] {
    lang.cast_ptr[_, lang.f32](lang.ptr_null[lang.i8]())
}

func testF64() -> lang.ptr[lang.f64] {
    lang.cast_ptr[_, lang.f64](lang.ptr_null[lang.i8]())
}
