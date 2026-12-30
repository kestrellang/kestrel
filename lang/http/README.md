# HTTP

Shared HTTP types for Kestrel. Provides foundational types used by both client (swoop) and server (perch) libraries.

## Installation

```toml
[dependencies]
"kestrel/http" = "^0.3.0"
```

## Key Types

### HttpMethod

Enum representing HTTP methods: Get, Post, Put, Delete, Patch, Head, Options.

```kestrel
let method = HttpMethod.Post
let _ = println(method.toString())  // "POST"
let hasBody = method.hasBody()      // true
```

### ParsedUrl

URL parsing with path segments and query string extraction.

```kestrel
let url = parseUrl("/users/42?page=1&limit=10")
// url.path == "/users/42"
// url.segments == ["users", "42"]
// url.queryString == "page=1&limit=10"

let params = parseQueryString(url.queryString)
// [("page", "1"), ("limit", "10")]
```

### Headers

Case-insensitive HTTP header collection.

```kestrel
var headers = Headers()
headers.add(name: "Content-Type", value: "application/json")
let ct = headers.value(forName: "content-type")  // "application/json"
```

### StatusCode

HTTP status codes with helper constructors and category checks.

```kestrel
let status = StatusCode.ok()          // 200
let notFound = StatusCode.notFound()  // 404
let _ = println(status.text())        // "OK"
let _ = println(status.isSuccess())   // true
```

### Content-Encoding

`ContentDecoders` maps Content-Encoding tokens to decoders. `standard()` has
gzip (and its alias `x-gzip`), deflate and br, using the `deflate` and
`brotli` packages. swoop
decodes responses with it and perch decodes request bodies with it. A codec
package plugs in by conforming a type to `ContentDecoding` and calling
`adding(_:)`; the `zstd` package does this with `ZstdDecoding`.

```kestrel
let decoders = ContentDecoders.standard();
decoders.acceptEncoding()                                        // "gzip, deflate, br"
let body = try decoders.decode(raw, contentEncoding: "gzip", limit: 1 << 26);
```

`decode` undoes stacked codings (`"deflate, gzip"`) last to first. It fails
with an `IoError` whose cause says what went wrong: `Unsupported` for an
unknown token, `InvalidData` or `UnexpectedEnd` for a corrupt or truncated
body, and `OutOfMemory` past `limit`.

`ContentEncoding.negotiate(acceptEncoding, offered:)` picks a response
encoding from a client's `Accept-Encoding`, honouring q-values and `*`.

`tests/run.sh` builds and runs the encoding checks.

