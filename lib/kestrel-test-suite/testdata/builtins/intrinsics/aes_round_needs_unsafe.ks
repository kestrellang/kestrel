// test: diagnostics
// stdlib: false

module Test

func round(block: lang.ptr[lang.i8], key: lang.ptr[lang.i8]) {
    lang.aes_round(block, key) // ERROR(E641): 'aes_round' is unsafe and requires an `unsafe` expression or block
}
