# Perch

Web server framework for Kestrel: handlers are plain functions with typed
inputs and outputs, middleware upgrades the context type, and errors are
thrown.

```kestrel
import perch.(App, Logger, Get, Post, HttpError, Json, Path, Created)

let app = App(AppCtx(db: db)).using(Logger());
app.on(Post("/auth/login"), Auth.login);

let notes = app.group("/notes").using(AuthMiddleware());   // AppCtx → AuthCtx
notes.on(Get("/:id"), Notes.read);
notes.on(Put(), Notes.create);

try app.listen(8080);
```

## Handlers

Every handler is `(ctx, input) -> R throws HttpError`:

- **`ctx`** is the group's context — whatever its middleware produced.
- **`input`** conforms to `FromRequest`: `Json[T]` (`T: Deserialize`),
  `Path[T]` (`T: PathParameter`), `Query[T]` (`T: Deserialize`), `()`, or a
  tuple of up to four extractors, or `Request` itself for raw access (form
  bodies, cookies). A failed extraction is the response
  (400/404/422) and the handler doesn't run. Destructure extractors right in
  the parameter: `Json { value: new }: Json[NewNote]`, or for a tuple
  `(Path { value: id }, Json { value: edit }): (Path[Int64], Json[Edit])`.
- **`R`** conforms to `IntoResponse`; the status lives in the type:
  `Json[T]` 200, `Created[R]` 201, `NoContent` 204, `String` 200 text,
  `Html`/`Text`/`Bytes` (from `http.content`) 200 with their content type,
  `Response` as-is.
- A thrown **`HttpError`** (`.notFound()`, `.unauthorized()`,
  `.conflict(msg)`, …) becomes a JSON `{"error": msg}` response.
- Other errors convert with `try` once they conform to `IntoHttpError`:

  ```kestrel
  extend SqliteError: IntoHttpError {
      public consuming func intoHttpError() -> HttpError = HttpError.serverError()
  }
  ```

```kestrel
static func read(ctx: AuthCtx, Path { value: id }: Path[Int64]) -> Json[Note] throws HttpError {
    guard let some note = try findNote(ctx.db, id) else {
        throw HttpError.notFound()
    }
    Json(note)
}
```

## Middleware

```kestrel
struct AuthMiddleware: Middleware[AppCtx] {
    type Output = AuthCtx;
    func handle(request: Request, ctx: AppCtx) -> MiddlewareResult[AuthCtx] { … }
}
```

`group.using(m)` returns a `Group[M.Output]`, so a handler that takes
`AuthCtx` can only be registered behind the middleware that produces one.
Middleware is stored once and borrowed; it need not be `Cloneable`.

## Compression

Request bodies sent with `Content-Encoding: gzip` or `deflate` are decoded
before routing, up to 64 MiB decoded. An encoding perch can't decode gets
415.

Response compression is opt-in:

```kestrel
let app = App(ctx).compressingResponses();                          // gzip or deflate, 1 KB and up
let app = App(ctx).compressingResponses(ResponseCompression(minimumSize: 512));
```

It compresses text responses (`text/*`, JSON, JavaScript, XML, SVG) for
clients whose `Accept-Encoding` allows it. It skips responses that already
have a `Content-Encoding` or say `Cache-Control: no-transform`, and it adds
`Vary: Accept-Encoding`. It's off by default because it costs CPU on every
response. Also, compressing a page that mixes a secret with text an
attacker controls can leak the secret through the response size (BREACH).

## Sharing

`App` and `Group` are handles onto one route table: registering through a
`let` group adds to the app that `listen`s. `using` and `group` return new
handles; they never change the one they're called on.

## Testing

`app.respond(to: Request(.Get, url: "/notes/1", headers: h, body: ""))`
runs a request through routing, middleware, and the handler without a
socket. `tests/run.sh` builds and runs `tests/checks.ks` and
`tests/compression.ks`. When `curl` is available, it also serves the
compressed app and fetches it with `curl --compressed`.

## Notes

Middleware runs only for matched routes, so `Logger` doesn't log 404s.
`Path[T]` reads the route's first `:param`; take `Path[(A, B)]` for two.

`listen` serves one connection at a time. A connection whose read or write
waits longer than `idleTimeout` (10 seconds by default) is dropped without a
response, so a silent client can't hold up the others:
`try app.listen(8080, idleTimeout: Duration.seconds(5))`.
