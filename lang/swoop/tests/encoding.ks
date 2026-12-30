// swoop Content-Encoding checks against tests/gzip_server.py, whose port
// is the first argument. A second argument `br` adds the Brotli pages.
// Prints one PASS/FAIL line per check.

module swoop.tests

import swoop.swoop.(Swoop)
import http.encoding.(ContentDecoders)

func check(name: String, ok: Bool) {
    if ok { println("PASS \(name)"); } else { println("FAIL \(name)"); }
}

func page() -> String {
    var text = String();
    for i in 0..<2000 { text.append("line \(i) of a gzip-served page\n"); }
    text
}

@main
func main() {
    let args = Process.arguments();
    let base = "http://127.0.0.1:\(args(1))";
    let client = Swoop(baseUrl: base);
    let expected = page();

    let withBrotli = args.count > 2 and args(2) == "br";
    var paths = ["/plain", "/gzip", "/deflate", "/raw-deflate", "/stacked"];
    if withBrotli { paths.append("/br"); }
    for path in paths {
        match client.fetch(path) {
            .Ok(res) => {
                check("\(path) body", res.body == expected);
                check("\(path) drops Content-Encoding", not res.headers.has("Content-Encoding"));
            },
            .Err(e) => check("\(path) body (\(e))", false)
        }
    }

    match client.fetch("/echo-accept") {
        .Ok(res) => check("sends Accept-Encoding", res.body == "gzip, deflate, br"),
        .Err(e) => check("sends Accept-Encoding (\(e))", false)
    }
    match client.header("Accept-Encoding", "identity").fetch("/echo-accept") {
        .Ok(res) => check("caller's Accept-Encoding wins", res.body == "identity"),
        .Err(e) => check("caller's Accept-Encoding wins (\(e))", false)
    }

    let raw = client.contentDecoders(ContentDecoders.none());
    match raw.fetch("/echo-accept") {
        .Ok(res) => check("none sends no Accept-Encoding", res.body == "<none>"),
        .Err(e) => check("none sends no Accept-Encoding (\(e))", false)
    }
    match raw.fetch("/gzip") {
        .Ok(res) => check("none leaves body encoded", res.headers.has("Content-Encoding") and res.bodyBytes.count < expected.bytes.count),
        .Err(e) => check("none leaves body encoded (\(e))", false)
    }

    match client.fetch("/corrupt") {
        .Ok(_) => check("corrupt body fails", false),
        .Err(e) => check("corrupt body fails", e.description().contains("checksum mismatch"))
    }
    if withBrotli {
        match client.fetch("/corrupt-br") {
            .Ok(_) => check("corrupt br fails", false),
            .Err(e) => check("corrupt br fails", e.description().contains("brotli"))
        }
    }
    match client.fetch("/unknown") {
        .Ok(_) => check("unknown encoding fails", false),
        .Err(e) => check("unknown encoding fails", e.description().contains("unsupported content encoding"))
    }
}
