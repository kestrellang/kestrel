// test: execution
// stdlib: true
// expect-exit: 0

// A character literal typed as an integer wider than a byte holds the whole
// scalar value, not only ASCII.
module Test

func omega() -> lang.i32 { 'Ω' }
func grin() -> lang.i32 { '\u{1F600}' }

@main
func main() -> Int64 {
    if Int32(raw: omega()) != 937 { return 1 }
    if Int32(raw: grin()) != 128512 { return 2 }
    0
}
