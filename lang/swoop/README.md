# Swoop

HTTP client library for Kestrel with a fluent, immutable API.

## Installation

```toml
[dependencies]
"kestrel/swoop" = "^0.5.0"
```

Requires OpenSSL 3.x for HTTPS support. On macOS: `brew install openssl@3`

## Usage

```kestrel
import swoop.swoop.(Swoop)
import swoop.content.(JsonBody)
import http.content.(Form)
import quill.value.(Value)
import quill.object.(Object)

// Simple GET request
let response = try Swoop().fetch("http://example.com/api/users");
println(response.body);

// Configure a reusable client
let api = Swoop(baseUrl: "https://api.example.com")
    .header("Authorization", "Bearer my-token")
    .header("Accept", "application/json");

let users = try api.fetch("/users");
let user = try api.fetch("/users/42");

// POST with JSON content
var obj = Object();
obj.insert("name", Value.Str("Alice"));
let created = try api.post("/users", JsonBody(fromRaw: Value.Obj(obj)));

// POST with form data
let login = try api.post("/login", Form([("username", "alice"), ("password", "secret")]));
```

## Key Types

- **Swoop** - immutable HTTP client (each config method returns a new instance)
- **Response** - HTTP response with body, status code, and headers
- **Content** - protocol for request body types
  - **Text** - plain text content
  - **Bytes** - raw binary content
  - **Form** - URL-encoded form data (auto-sets Content-Type)
  - **JsonBody** - JSON content (auto-sets Content-Type)

## HTTP Methods

Instance methods on a configured client:
- `fetch(url)` - GET
- `post(url, content)` - POST
- `put(url, content)` - PUT
- `patch(url, content)` - PATCH
- `delete(url)` - DELETE
- `head(url)` - HEAD

## Features

- Immutable, fluent configuration
- Automatic TLS for `https://` URLs
- Base URL with path resolution
- Custom headers and timeouts
- Compressed responses: sends `Accept-Encoding: gzip, deflate, br` and decodes
  the body, removing `Content-Encoding` and `Content-Length` from the
  response headers. A header you set yourself wins, and
  `.contentDecoders(ContentDecoders.none())` turns decoding off. Decoded
  bodies are capped at 1 GiB.
- Extensible content types via `Content` protocol

## Tests

`tests/run.sh` fetches gzip, deflate, br and stacked responses from a local
Python server (`tests/gzip_server.py`). The br pages need python's `brotli`
module and are skipped without it.
