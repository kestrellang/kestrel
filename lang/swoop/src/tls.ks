/// TLS stream using OpenSSL/LibreSSL.
///
/// Provides `TlsStream`, a TLS-encrypted TCP connection that implements
/// the `Readable` and `Writable` protocols. Uses OpenSSL 3.x or LibreSSL.

module swoop.tls

import std.streams.(IoError, Readable, Writable)
import std.collections.(Slice)
import std.memory.(RcBox)
import http.wire.(stringToBytes)

// ============================================================================
// OPENSSL C BINDINGS
// ============================================================================

// OPENSSL_init_ssl(opts, settings) — OpenSSL 3.x init (replaces SSL_library_init)
@extern(.C, mangleName: "OPENSSL_init_ssl")
func libc_OPENSSL_init_ssl(opts: lang.i64, settings: lang.ptr[lang.i8]) -> lang.i32

@extern(.C, mangleName: "TLS_client_method")
func libc_TLS_client_method() -> lang.ptr[lang.i8]

@extern(.C, mangleName: "SSL_CTX_new")
func libc_SSL_CTX_new(method: lang.ptr[lang.i8]) -> lang.ptr[lang.i8]

@extern(.C, mangleName: "SSL_CTX_free")
func libc_SSL_CTX_free(ctx: lang.ptr[lang.i8])

@extern(.C, mangleName: "SSL_CTX_set_default_verify_paths")
func libc_SSL_CTX_set_default_verify_paths(ctx: lang.ptr[lang.i8]) -> lang.i32

@extern(.C, mangleName: "SSL_CTX_set_verify")
func libc_SSL_CTX_set_verify(ctx: lang.ptr[lang.i8], mode: lang.i32, cb: lang.ptr[lang.i8])

@extern(.C, mangleName: "SSL_new")
func libc_SSL_new(ctx: lang.ptr[lang.i8]) -> lang.ptr[lang.i8]

@extern(.C, mangleName: "SSL_free")
func libc_SSL_free(ssl: lang.ptr[lang.i8])

@extern(.C, mangleName: "SSL_set_fd")
func libc_SSL_set_fd(ssl: lang.ptr[lang.i8], fd: lang.i32) -> lang.i32

// Sets the name (or IP address) that the server's certificate must be for.
@extern(.C, mangleName: "SSL_set1_host")
func libc_SSL_set1_host(ssl: lang.ptr[lang.i8], name: lang.ptr[lang.i8]) -> lang.i32

@extern(.C, mangleName: "SSL_ctrl")
func libc_SSL_ctrl(ssl: lang.ptr[lang.i8], cmd: lang.i32, larg: lang.i64, parg: lang.ptr[lang.i8]) -> lang.i64

@extern(.C, mangleName: "SSL_connect")
func libc_SSL_connect(ssl: lang.ptr[lang.i8]) -> lang.i32

@extern(.C, mangleName: "SSL_read")
func libc_SSL_read(ssl: lang.ptr[lang.i8], buf: lang.ptr[lang.i8], num: lang.i32) -> lang.i32

@extern(.C, mangleName: "SSL_write")
func libc_SSL_write(ssl: lang.ptr[lang.i8], buf: lang.ptr[lang.i8], num: lang.i32) -> lang.i32

@extern(.C, mangleName: "SSL_shutdown")
func libc_SSL_shutdown(ssl: lang.ptr[lang.i8]) -> lang.i32

@extern(.C, mangleName: "close")
func posix_close(fd: lang.i32) -> lang.i32

// ============================================================================
// CONSTANTS
// ============================================================================

func SSL_VERIFY_PEER() -> Int32 { 1 }
func SSL_CTRL_SET_TLSEXT_HOSTNAME() -> Int32 { 55 }

// ============================================================================
// TLS STREAM
// ============================================================================

/// A TLS-encrypted TCP stream that implements `Readable` and `Writable`.
///
/// Created via `TlsStream.connect(host, port)`. Cleans up the SSL
/// context and closes the socket on `deinit`.
///
/// # Examples
///
/// ```
/// var stream = try TlsStream.connect("example.com", 443);
/// ```
// Plain, owns-nothing record of the OpenSSL resources for one connection.
// It has no `deinit`, so being `Copyable` is sound — copying it just copies
// three scalars and confers no ownership. Ownership (the one-time SSL/socket
// teardown) lives in `TlsStream.deinit`, fired only by the last live handle.
// It is held inside an `RcBox` purely as shared, reference-counted storage.
struct SslHandles {
    var ssl: lang.ptr[lang.i8]
    var ctx: lang.ptr[lang.i8]
    var fd: Int32
}

/// `@observabledrop`: the last drop shuts the TLS session down
/// (`SSL_shutdown`), so copies must live to the end of their scope rather than
/// being dropped early at their last use.
@observabledrop
public struct TlsStream: Readable, Writable, Cloneable {
    // Shared, reference-counted handle to the live connection. Cloning a
    // `TlsStream` (e.g. passing it by value through the request pipeline)
    // bumps the refcount rather than bit-copying; the connection is torn
    // down exactly once, by whichever handle drops last (`isUnique`).
    private var conn: RcBox[SslHandles]

    init(ssl: lang.ptr[lang.i8], ctx: lang.ptr[lang.i8], fd: Int32) {
        self.conn = RcBox(SslHandles(ssl: ssl, ctx: ctx, fd: fd));
    }

    // Adopts an already-bumped storage handle; used by `clone()`.
    private init(conn conn: RcBox[SslHandles]) {
        self.conn = conn;
    }

    // Shares the connection: bump the refcount, hand back a second handle.
    // Explicitly clones the `conn` field (the compiler suppresses automatic
    // clone-insertion inside a clone impl), so this is a refcount bump — not
    // an aliasing bit-copy.
    public func clone() -> TlsStream {
        TlsStream(conn: self.conn.clone())
    }

    public mutating func read(mutating into buf: Slice[UInt8]) -> Int64 throws IoError {
        let raw = buf.asUnsafeSlice();
        let ssl = self.conn.value.ssl;
        let count32 = if raw.count > 2147483647 { 2147483647 } else { Int32(truncating: raw.count) };
        let n = Int32(raw: unsafe libc_SSL_read(
            ssl,
            lang.cast_ptr[_, lang.i8](raw.pointer.raw),
            count32.raw
        ));
        if n < 0 {
            throw IoError.last()
        }
        .Ok(Int64(from: n))
    }

    public mutating func write(from buf: Slice[UInt8]) -> Int64 throws IoError {
        let ssl = self.conn.value.ssl;
        let count32 = if buf.count > 2147483647 { 2147483647 } else { Int32(truncating: buf.count) };
        let n = Int32(raw: unsafe libc_SSL_write(
            ssl,
            lang.cast_ptr[_, lang.i8](buf.pointer.raw),
            count32.raw
        ));
        if n < 0 {
            throw IoError.last()
        }
        .Ok(Int64(from: n))
    }

    public mutating func flush() -> () throws IoError = .Ok(())

    // Tear the connection down once, when the last shared handle drops.
    // Non-final handles see `isUnique == false` and skip teardown; the
    // RcBox refcount falls to zero on this same drop, freeing the storage.
    deinit {
        if self.conn.isUnique {
            let h = &self.conn.value;
            // SSL_free and SSL_CTX_free are no-ops on null in LibreSSL
             unsafe libc_SSL_shutdown(h.ssl);
            unsafe libc_SSL_free(h.ssl);
            unsafe libc_SSL_CTX_free(h.ctx);
            if h.fd >= 0 {
                 unsafe posix_close(h.fd.raw);
            }
        }
    }
}

// ============================================================================
// CONNECT
// ============================================================================

extend TlsStream {
    /// Connects to a remote host over TLS, returning a TlsStream.
    ///
    /// The server must present a certificate for `host` that leads to one
    /// of the system's certificate authorities. If there is a `timeout`,
    /// connecting and each read and write fail after that long.
    public static func connect(host: String, port: UInt16, timeout timeout: Duration? = null) -> TlsStream throws IoError {
        // One-time init (safe to call multiple times)
        // OPENSSL_INIT_LOAD_SSL_STRINGS (0x00200000) | OPENSSL_INIT_LOAD_CRYPTO_STRINGS (0x00000002)
        let initOpts: Int64 = 2097154;
         unsafe libc_OPENSSL_init_ssl(initOpts.raw, lang.ptr_null[lang.i8]());

        // TCP connect, then take ownership of the fd
        let tcpStream = try connectTcp(host, port, timeout);
        let fd = tcpStream.intoRawDescriptor().value;

        // Create SSL_CTX
        let method = unsafe libc_TLS_client_method();
        let ctx = unsafe libc_SSL_CTX_new(method);
        if lang.ptr_is_null(ctx) {
             unsafe posix_close(fd.raw);
            throw IoError(kind: .OutOfMemory)
        }

        // Load system CA certificates and enable peer verification
         unsafe libc_SSL_CTX_set_default_verify_paths(ctx);
        let verifyMode = SSL_VERIFY_PEER();
        unsafe libc_SSL_CTX_set_verify(ctx, verifyMode.raw, lang.ptr_null[lang.i8]());

        // Create SSL
        let ssl = unsafe libc_SSL_new(ctx);
        if lang.ptr_is_null(ssl) {
            unsafe libc_SSL_CTX_free(ctx);
             unsafe posix_close(fd.raw);
            throw IoError(kind: .OutOfMemory)
        }

        // Attach socket fd
         unsafe libc_SSL_set_fd(ssl, fd.raw);

        // Set SNI hostname (null-terminated)
        var hostBuf = stringToBytes(host);
        hostBuf.append(0);
         unsafe libc_SSL_ctrl(
            ssl,
            SSL_CTRL_SET_TLSEXT_HOSTNAME().raw,
            0,
            lang.cast_ptr[_, lang.i8](hostBuf.asPointer().raw)
        );

        // Peer verification alone only checks that some authority issued the
        // certificate, for whatever name.
        let hostResult = Int32(raw: unsafe libc_SSL_set1_host(ssl, lang.cast_ptr[_, lang.i8](hostBuf.asPointer().raw)));
        if hostResult != 1 {
            unsafe libc_SSL_free(ssl);
            unsafe libc_SSL_CTX_free(ctx);
            unsafe posix_close(fd.raw);
            throw IoError(kind: .InvalidInput)
        }

        // TLS handshake
        let connectResult = Int32(raw: unsafe libc_SSL_connect(ssl));
        if connectResult != 1 {
            unsafe libc_SSL_free(ssl);
            unsafe libc_SSL_CTX_free(ctx);
             unsafe posix_close(fd.raw);
            // Handshake or certificate verification failed.
            throw IoError.invalidData
        }

        .Ok(TlsStream(ssl, ctx, fd))
    }
}

/// Connects over TCP. If there is a `timeout`, connecting and every later
/// read and write on the socket fail after that long.
func connectTcp(host: String, port: UInt16, timeout: Duration?) -> TcpStream throws IoError {
    guard let some limit = timeout else { return TcpStream.connect(host, port) }
    var stream = try TcpStream.connect(host, port, timeout: limit);
    try stream.setReadTimeout(.Some(limit));
    try stream.setWriteTimeout(.Some(limit));
    .Ok(stream)
}
