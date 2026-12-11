// perch Content-Encoding checks: opt-in response compression through
// `App.respond(to:)`, and gzip/deflate request bodies through
// `parseHttpRequest`. Prints one PASS/FAIL line per check.
//
// With an argument, serves the compressed app on that port instead, for
// run.sh's curl --compressed round trip.

module perch.tests

import perch.(App, Get, Post, Request, Response, HttpError, ResponseCompression, parseHttpRequest)
import http.method.(HttpMethod)
import http.headers.(Headers)
import http.content.(Html, Bytes)
import deflate.(Gzip, Zlib)
import std.streams.(Cursor, IoErrorKind)

struct Ctx: Cloneable {
    func clone() -> Ctx = Ctx()
}

func page() -> String {
    var text = String();
    for i in 0..<200 { text.append("<p>paragraph \(i) of a compressible page</p>\n"); }
    text
}

func routes(app: App[Ctx]) {
    app.on(Get("/page"), { (ctx: Ctx, input: ()) in Html(page()) });
    app.on(Get("/short"), { (ctx: Ctx, input: ()) in Html("<p>hi</p>") });
    app.on(Get("/binary"), { (ctx: Ctx, input: ()) in Bytes(Array[UInt8](repeating: 65, count: 5000)) });
    app.on(Get("/precompressed"), { (ctx: Ctx, input: ()) in
        Response.text(.ok(), page()).withHeader("Content-Encoding", "br")
    });
    app.on(Get("/no-transform"), { (ctx: Ctx, input: ()) in
        Response.text(.ok(), page()).withHeader("Cache-Control", "no-transform")
    });
    app.on(Post("/echo"), { (ctx: Ctx, request: Request) in request.body });
}

func fetch(app: App[Ctx], url: String, accept: String?) -> Response {
    var headers = Headers();
    if let .Some(value) = accept { headers.setValue("Accept-Encoding", value); }
    app.respond(to: Request(HttpMethod.Get, url: url, headers: headers, body: String()))
}

func check(name: String, ok: Bool) {
    if ok { println("PASS \(name)"); } else { println("FAIL \(name)"); }
}

func gunzips(response: Response, expected: String) -> Bool {
    match Gzip.decompress(response.wireBody) {
        .Ok(bytes) => String(fromUtf8: bytes.asSlice()) == .Some(expected),
        .Err(_) => false
    }
}

/// A raw HTTP request with `body` sent under `encoding`.
func rawRequest(body: Array[UInt8], encoding: String) -> Array[UInt8] {
    var request = Array[UInt8]();
    request.append(contentsOf: "POST /echo HTTP/1.1\r\nHost: x\r\nContent-Encoding: \(encoding)\r\nContent-Length: \(body.count)\r\n\r\n".bytes);
    request.append(contentsOf: body);
    request
}

func bytes(text: String) -> Array[UInt8] {
    var out = Array[UInt8]();
    out.append(contentsOf: text.bytes);
    out
}

@main
func main() -> Int64 {
    let plain = App(Ctx());
    routes(plain);
    let app = App(Ctx()).compressingResponses();
    routes(app);

    let args = Process.arguments();
    if args.count > 1 {
        let port = UInt16(parsing: args(1)) ?? 0;
        match app.listen(port) { .Ok(_) => {}, .Err(e) => println("listen failed: \(e)") };
        return 1
    }

    // Off by default.
    let off = fetch(plain, "/page", .Some("gzip"));
    check("off by default", not off.headers.has("Content-Encoding") and off.bodyContent == page());

    let gz = fetch(app, "/page", .Some("gzip, deflate"));
    check("gzip chosen", gz.headers.value(forName: "Content-Encoding") == .Some("gzip"));
    check("gzip body decodes", gunzips(gz, page()));
    check("gzip smaller", gz.wireBody.count < page().bytes.count);
    check("vary set", gz.headers.value(forName: "Vary") == .Some("Accept-Encoding"));

    let df = fetch(app, "/page", .Some("deflate"));
    check("deflate chosen", df.headers.value(forName: "Content-Encoding") == .Some("deflate"));
    check("deflate body is zlib", match Zlib.decompress(df.wireBody) { .Ok(b) => String(fromUtf8: b.asSlice()) == .Some(page()), .Err(_) => false });

    let none = fetch(app, "/page", .None);
    check("no accept-encoding, no compression", not none.headers.has("Content-Encoding") and none.bodyContent == page());
    check("no accept-encoding still varies", none.headers.has("Vary"));
    let refused = fetch(app, "/page", .Some("gzip;q=0, identity"));
    check("refused gzip", not refused.headers.has("Content-Encoding"));

    let short = fetch(app, "/short", .Some("gzip"));
    check("short body skipped", not short.headers.has("Content-Encoding"));
    let binary = fetch(app, "/binary", .Some("gzip"));
    check("binary type skipped", not binary.headers.has("Content-Encoding") and not binary.headers.has("Vary"));
    let pre = fetch(app, "/precompressed", .Some("gzip"));
    check("existing encoding kept", pre.headers.value(forName: "Content-Encoding") == .Some("br") and pre.bodyContent == page());
    let noTransform = fetch(app, "/no-transform", .Some("gzip"));
    check("no-transform respected", not noTransform.headers.has("Content-Encoding"));
    let missing = fetch(app, "/missing", .Some("gzip"));
    check("404 still works", missing.status.code == 404);

    // Request bodies.
    let body = page();
    for (name, encoded, encoding) in [("gzip", Gzip.compress(bytes(body)), "gzip"), ("deflate", Zlib.compress(bytes(body)), "deflate")] {
        var stream = Cursor(bytes: rawRequest(encoded, encoding));
        match parseHttpRequest(stream) {
            .Ok(request) => {
                check("\(name) request body decoded", request.body == body);
                check("\(name) request header removed", not request.headers.has("Content-Encoding"));
                check("\(name) request routes", plain.respond(to: request).bodyContent == body);
            },
            .Err(e) => check("\(name) request body decoded (\(e))", false)
        }
    }
    var corruptBrotli = Cursor(bytes: rawRequest(bytes("abc"), "br"));
    check("corrupt br request", match parseHttpRequest(corruptBrotli) { .Ok(_) => false, .Err(_) => true });
    var unsupported = Cursor(bytes: rawRequest(bytes("abc"), "compress"));
    check("unsupported request encoding", match parseHttpRequest(unsupported) { .Ok(_) => false, .Err(e) => e.kind == .Unsupported });
    var corrupt = Cursor(bytes: rawRequest(bytes("not gzip at all"), "gzip"));
    check("corrupt request body", match parseHttpRequest(corrupt) { .Ok(_) => false, .Err(e) => e.kind == .InvalidData });
    0
}
