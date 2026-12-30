/// Swoop — immutable, fluent HTTP client for Kestrel.
///
/// Config methods (`.header`, `.timeout`) return new `Swoop` instances;
/// verb methods (`.fetch`, `.post`, etc.) execute requests. Supports HTTP
/// and HTTPS (via OpenSSL).
///
/// # Examples
///
/// ```
/// // One-liner
/// let res = try Swoop().fetch("http://api.example.com/users");
///
/// // Reusable client with shared config
/// let api = Swoop(baseUrl: "http://api.example.com")
///     .header("Authorization", "Bearer token123");
///
/// let users = try api.fetch("/users");
/// let user  = try api.post("/users", JsonBody(payload));
/// ```
///
/// Responses are decompressed: Swoop sends `Accept-Encoding: gzip, deflate, br`
/// and decodes the body, removing `Content-Encoding` and `Content-Length`
/// from the response headers. `.contentDecoders(ContentDecoders.none())`
/// turns that off.

module swoop.swoop

import http.method.(HttpMethod)
import http.headers.(Headers)
import swoop.error.(SwoopError)
import swoop.response.(Response)
import swoop.url.(ClientUrl, parseClientUrl)
import http.content.(Content)
import swoop.content.(JsonBody)
import swoop.send.(sendRequest)
import swoop.tls.(TlsStream, connectTcp)
import http.encoding.(ContentDecoders)
import http.status.(StatusCode)

/// The largest decoded response body Swoop accepts, so a small compressed
/// body can't expand without bound.
let maxDecodedBody: Int64 = 1 << 30

// ============================================================================
// SWOOP
// ============================================================================

/// An immutable HTTP client configuration.
///
/// Config methods return new instances; verb methods execute requests.
/// All fields are private — configure via the fluent API.
///
/// # Examples
///
/// ```
/// let api = Swoop(baseUrl: "https://api.example.com")
///     .header("Accept", "application/json");
/// let res = try api.fetch("/users");
/// ```
public struct Swoop: Cloneable {
    var _baseUrl: String
    var _headers: Headers
    var _timeout: Duration
    var _decoders: ContentDecoders
    /// How many redirects a GET, HEAD or DELETE follows; 0 returns the
    /// 3xx response itself.
    var _maxRedirects: Int64

    public init() {
        self._baseUrl = "";
        self._headers = Headers();
        self._timeout = Duration.seconds(30);
        self._decoders = ContentDecoders.standard();
        self._maxRedirects = 0;
    }

    /// Creates a client with a base URL. Relative paths passed to verb
    /// methods are resolved against this URL.
    public init(baseUrl url: String) {
        self._baseUrl = url;
        self._headers = Headers();
        self._timeout = Duration.seconds(30);
        self._decoders = ContentDecoders.standard();
        self._maxRedirects = 0;
    }

    init(baseUrl: String, headers: Headers, timeout: Duration, decoders: ContentDecoders) {
        self._baseUrl = baseUrl;
        self._headers = headers;
        self._timeout = timeout;
        self._decoders = decoders;
        self._maxRedirects = 0;
    }

    public func clone() -> Swoop {
        var copy = Swoop(self._baseUrl.clone(), self._headers.clone(), self._timeout, self._decoders.clone());
        copy._maxRedirects = self._maxRedirects;
        copy
    }

    // ====================================================================
    // CONFIG (returns new Swoop)
    // ====================================================================

    /// Returns a new Swoop with an additional header.
    public func header(name: String, value: String) -> Swoop {
        var newHeaders = self._headers;
        newHeaders.add(name, value);
        var copy = Swoop(self._baseUrl, newHeaders, self._timeout, self._decoders.clone());
        copy._maxRedirects = self._maxRedirects;
        copy
    }

    /// Returns a new Swoop with a timeout, as in `.timeout(.seconds(10))`.
    /// It limits connecting and each wait for the server, not the whole
    /// request. 30 seconds unless set.
    public func timeout(duration: Duration) -> Swoop {
        var copy = Swoop(self._baseUrl, self._headers, duration, self._decoders.clone());
        copy._maxRedirects = self._maxRedirects;
        copy
    }

    /// Returns a new Swoop that accepts and decodes the Content-Encodings in
    /// `decoders`. `ContentDecoders.none()` sends no Accept-Encoding and
    /// leaves bodies as the server sent them.
    ///
    /// # Examples
    ///
    /// ```
    /// let raw = Swoop().contentDecoders(ContentDecoders.none());
    /// ```
    public func contentDecoders(decoders: ContentDecoders) -> Swoop {
        var copy = Swoop(self._baseUrl, self._headers, self._timeout, decoders);
        copy._maxRedirects = self._maxRedirects;
        copy
    }

    /// Returns a new Swoop whose GET, HEAD and DELETE requests follow up to
    /// `max` redirects (a `Location` on a 3xx response). A redirect to
    /// another host drops the `Authorization` header, so a token for an
    /// API isn't sent on to the storage host it redirects downloads to.
    ///
    /// # Examples
    ///
    /// ```
    /// let client = Swoop().followingRedirects(max: 5);
    /// let asset = try client.fetch(releaseAssetUrl);   // ends at the CDN
    /// ```
    public func followingRedirects(max max: Int64) -> Swoop {
        var copy = self.clone();
        copy._maxRedirects = max;
        copy
    }

    // ====================================================================
    // INSTANCE VERB METHODS
    // ====================================================================

    /// Performs an HTTP GET request.
    public func fetch(url: String) -> Response throws SwoopError = self.execute(HttpMethod.Get, url)

    /// Performs an HTTP DELETE request.
    public func delete(url: String) -> Response throws SwoopError = self.execute(HttpMethod.Delete, url)

    /// Performs an HTTP HEAD request.
    public func head(url: String) -> Response throws SwoopError = self.execute(HttpMethod.Head, url)

    /// Performs an HTTP POST request with content.
    public func post[C](url: String, content: C) -> Response throws SwoopError where C: Content = self.executeWith(HttpMethod.Post, url, content)

    /// Performs an HTTP PUT request with content.
    public func put[C](url: String, content: C) -> Response throws SwoopError where C: Content = self.executeWith(HttpMethod.Put, url, content)

    /// Performs an HTTP PATCH request with content.
    public func patch[C](url: String, content: C) -> Response throws SwoopError where C: Content = self.executeWith(HttpMethod.Patch, url, content)

    // ====================================================================
    // EXECUTION (no content)
    // ====================================================================

    func execute(method: HttpMethod, url: String) -> Response throws SwoopError {
        let fullUrl = if url.starts(with: "http://") or url.starts(with: "https://") {
            url
        } else {
            self._baseUrl + url
        };
        var current = try parseClientUrl(fullUrl);
        var headers = self.requestHeaders();
        var left = self._maxRedirects;
        loop {
            let response = try self.executeOnce(method, current, headers);
            if left <= 0 or not response.status.isRedirect() { return .Ok(response) }
            guard let some location = response.headers.value(forName: "Location") else { return .Ok(response) }
            let next = try parseClientUrl(resolveLocation(location, from: current));
            // Credentials stay with the host they were meant for.
            if next.host != current.host or next.port != current.port {
                headers.remove("Authorization");
            }
            current = next;
            left = left - 1
        }
    }

    /// One request with no body, without following redirects.
    func executeOnce(method: HttpMethod, parsed: ClientUrl, headers: Headers) -> Response throws SwoopError {

        let response = if parsed.scheme == "https" {
            var tlsStream = match TlsStream.connect(parsed.host, parsed.port, timeout: .Some(self._timeout)) {
                .Ok(s) => s,
                .Err(e) => throw SwoopError.connectionFailed("TLS connection failed to " + parsed.host)
            };
            try sendRequest(tlsStream, method, parsed, headers)
        } else {
            var stream = match connectTcp(parsed.host, parsed.port, .Some(self._timeout)) {
                .Ok(s) => s,
                .Err(e) => throw SwoopError.connectionFailed("could not connect to " + parsed.host)
            };
            try sendRequest(stream, method, parsed, headers)
        };
        decodeResponse(response, self._decoders)
    }

    // ====================================================================
    // EXECUTION (with content)
    // ====================================================================

    func executeWith[C](method: HttpMethod, url: String, content: C) -> Response throws SwoopError where C: Content {
        let fullUrl = if url.starts(with: "http://") or url.starts(with: "https://") {
            url
        } else {
            self._baseUrl + url
        };

        let parsed = try parseClientUrl(fullUrl);
        let headers = self.requestHeaders();

        let response = if parsed.scheme == "https" {
            var tlsStream = match TlsStream.connect(parsed.host, parsed.port, timeout: .Some(self._timeout)) {
                .Ok(s) => s,
                .Err(e) => throw SwoopError.connectionFailed("TLS connection failed to " + parsed.host)
            };
            try sendRequest(tlsStream, method, parsed, headers, content)
        } else {
            var stream = match connectTcp(parsed.host, parsed.port, .Some(self._timeout)) {
                .Ok(s) => s,
                .Err(e) => throw SwoopError.connectionFailed("could not connect to " + parsed.host)
            };
            try sendRequest(stream, method, parsed, headers, content)
        };
        decodeResponse(response, self._decoders)
    }

    /// The configured headers plus `Accept-Encoding` from the decoders,
    /// unless the caller set one.
    func requestHeaders() -> Headers {
        var headers = self._headers.clone();
        if not self._decoders.isEmpty and not headers.has("Accept-Encoding") {
            headers.setValue("Accept-Encoding", self._decoders.acceptEncoding());
        }
        headers
    }
}

// ============================================================================
// CONTENT DECODING
// ============================================================================

/// `response` with its body decoded per its `Content-Encoding`, and that
/// header and `Content-Length` removed since they describe the encoded body.
/// A response with no Content-Encoding, or an empty body (HEAD, 204, 304),
/// comes back as is.
///
/// # Errors
///
/// `InvalidResponse` when the encoding isn't one `decoders` has, or the
/// body is corrupt, truncated or decodes past `maxDecodedBody`.
/// The absolute URL a `Location` header names, resolved against the
/// request it answered: absolute URLs pass through, `//host/...` keeps the
/// scheme, and `/path` keeps the scheme, host and port.
func resolveLocation(location: String, from base: ClientUrl) -> String {
    if location.starts(with: "http://") or location.starts(with: "https://") { return location }
    if location.starts(with: "//") { return "\(base.scheme):\(location)" }
    let defaultPort: UInt16 = if base.scheme == "https" { 443 } else { 80 };
    let authority = if base.port == defaultPort { base.host.clone() } else { "\(base.host):\(base.port)" };
    if location.starts(with: "/") { return "\(base.scheme)://\(authority)\(location)" }
    // A relative path replaces the last segment of the request path.
    var dir = base.path.clone();
    match dir.asSlice().lastIndex(of: "/") {
        some i => dir = dir.asSlice().subslice(from: 0, to: i.value + 1).toOwned(),
        null => dir = "/"
    };
    "\(base.scheme)://\(authority)\(dir)\(location)"
}

public func decodeResponse(response: Response, decoders: ContentDecoders) -> Response throws SwoopError {
    guard let .Some(encoding) = response.headers.value(forName: "Content-Encoding") else {
        return .Ok(response)
    }
    if response.bodyBytes.count == 0 or decoders.isEmpty {
        return .Ok(response)
    }
    let decoded = match decoders.decode(response.bodyBytes.asSlice(), contentEncoding: encoding, limit: maxDecodedBody) {
        .Ok(bytes) => bytes,
        .Err(e) => throw SwoopError.invalidResponse("could not decode \"\(encoding)\" body: \(e)")
    };
    var headers = response.headers.clone();
    headers.remove("Content-Encoding");
    headers.remove("Content-Length");
    let body = String(fromUtf8: decoded.asSlice()) ?? String();
    .Ok(Response(response.status.clone(), headers, body, decoded))
}
