// Demo from the tui screenshots. Build like examples/browser.ks.

module install

import ansi.(Style)
import tui.(Screen, ProgressBar, Spinner, Line, Rect, Constraint, Direction)
import std.time.(Duration, Stopwatch, sleep)

@main
func main() -> () throws IoError {
    let names: Array[String] = ["ansi 0.1.0", "tui 0.1.0", "semver 1.2.0", "json 0.4.1", "http 0.9.3", "sqlite 3.45.0", "regex 0.7.2"];
    let speed: Array[Int64] = [9, 6, 11, 4, 3, 2, 5];
    var done = Array[Int64](repeating: 0, count: names.count);
    var reported = Array[Bool](repeating: false, count: names.count);
    let clock = Stopwatch.start();
    var screen = try Screen.inline(height: 6);
    for step in 0..<400 {
        var active: Int64 = 0;
        for i in 0..<names.count {
            if done(i) < 100 and active < 4 {
                done(i) = done(i) + speed(i);
                if done(i) > 100 { done(i) = 100; }
                active = active + 1;
            }
            if done(i) == 100 and not reported(i) {
                reported(i) = true;
                try screen.printAbove("  \(Style.green("✓")) \(names(i))  \(Style.dim("\(speed(i) * 37) KB"))");
            }
        }
        var finished: Int64 = 0;
        for d in done { if d == 100 { finished = finished + 1; } }
        try screen.draw { frame in
            let a = frame.area;
            let head: Line = "\(Spinner.dots().at(clock.elapsed).styled(Style.cyan).symbol) \(Style.bold("Installing")) \(Style.dim("\(finished)/\(names.count) packages"))";
            let _ = frame.buffer.write(line: head, area: a, row: 0);
            var row: Int64 = 1;
            for i in 0..<names.count {
                if done(i) == 100 or row > 4 { continue; }
                if done(i) == 0 { continue; }
                let parts = Rect(x: 2, y: row, width: a.width - 2, height: 1).split(.Horizontal, [.Length(16), .Fill(1), .Length(6)]);
                let _ = frame.buffer.write(line: Line(text: names(i).clone()), area: parts(0), row: row);
                frame.render(ProgressBar(ratio: Float64(rounding: done(i)) / 100.0).filledStyle(Style.blue).emptyStyle(symbol: "─", style: Style.dim), in: parts(1));
                let pct: Line = "\(done(i))%";
                let _ = frame.buffer.write(line: pct.aligned(.Right), area: parts(2), row: row);
                row = row + 1;
            }
            let overall = Rect(x: 0, y: 5, width: a.width, height: 1);
            frame.render(ProgressBar(done: finished, total: names.count).filledStyle(Style.green).labeled("\(finished) of \(names.count)"), in: overall);
        };
        if finished == names.count { break; }
        sleep(for: Duration.milliseconds(60));
    }
    try screen.clear();
    try screen.printAbove("\(Style.green("Installed")) \(names.count) packages in 2.4s");
    .Ok(())
}
