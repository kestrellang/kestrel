// test: execution
// stdlib: true
// expect-exit: 0

// A throwing init in a protocol extension that decodes with another init of
// `Self`, rethrows the error with `if let .Err`, then takes the value with
// `guard let .Ok` from the same `Result[Self, E]`. The second match on
// `decoded` fails OSSA verification ("address ... already uninit"). Dropping
// the `if let` line makes it build and run.
// Found while writing `crypto.der.DERRepresentable`, which works around it
// with a `match` into two `var`s.

module Test

enum DecodeError { case Bad }

protocol Decodable {
    init(raw raw: Int64) throws DecodeError
}

extend Decodable {
    init(checked raw: Int64) throws DecodeError {
        let decoded = Self(raw: raw);
        if let .Err(error) = decoded { throw error; }
        guard let .Ok(value) = decoded else { throw DecodeError.Bad; }
        self = value;
    }
}

struct Box: Decodable {
    var items: Array[Int64]

    init(raw raw: Int64) throws DecodeError {
        if raw < 0 { throw DecodeError.Bad; }
        self.items = [raw];
    }
}

@main
func main() -> Int64 {
    match Box(checked: 3) {
        .Ok(box) => { if box.items(0) != 3 { return 1; } },
        .Err(_) => { return 2; }
    };
    match Box(checked: -1) {
        .Ok(_) => { return 3; },
        .Err(_) => {}
    };
    0
}
