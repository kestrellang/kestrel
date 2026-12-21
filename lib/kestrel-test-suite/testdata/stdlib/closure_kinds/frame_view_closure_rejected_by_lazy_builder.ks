// test: diagnostics
// stdlib: true

// A normal-kind closure value holds *views* of its frame, so it can never fill
// an `escaping` parameter: row 1, column 4 of the passing table in
// docs/design/closures.md ("frame-bound"). A builder that stores its callback
// as `any` (`split(where:)`) rejects a frame-view closure value.
//
// The iterator adapters `map(as:)` and `filter(where:)` take `some` closures
// and hold them inline, so the adapter itself is frame-bound like the view it
// holds: a frame-view closure value fills them.
module Test

func mapTakesFrameView() {
    var factor: Int64 = 2;
    let scale: (Int64) -> Int64 = { (x) in x * factor };
    let mapped = [1, 2, 3].iter().map(as: scale);
}

func filterTakesFrameView() {
    var threshold: Int64 = 2;
    let big: (Int64) -> Bool = { (x) in x > threshold };
    let filtered = [1, 2, 3].iter().filter(where: big);
}

func splitWhereRejectsFrameView() {
    var sepChar: Char = ' ';
    let isSep: (Char) -> Bool = { (c) in c == sepChar };
    let text: String = "one two";
    let words = text.split(where: isSep); // ERROR(E624)
}
