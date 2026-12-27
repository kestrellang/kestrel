/// One-time passwords for two-factor login: the six digits an authenticator
/// app shows.
///
/// `TOTP` codes change with the time (RFC 6238) and are what apps use.
/// `HOTP` codes change with a counter (RFC 4226).
module otp

import crypto.digest.(SHA1, SHA256, SHA512)
import crypto.key.(SymmetricKey)
import crypto.mac.(HMAC)
import encoding.(Percent, PercentEncodeSet)

/// The hash under a one-time password. Authenticator apps are only sure to
/// support `SHA1`, whose weakness against collisions doesn't matter here.
public enum OTPAlgorithm {
    case SHA1
    case SHA256
    case SHA512
}

/// Counter-based one-time passwords (RFC 4226).
///
/// Both sides count the codes used. `verify` accepts a few codes ahead, for
/// ones that were generated but never sent, and returns the counter to
/// store for next time.
///
/// # Examples
///
/// ```
/// guard let some hotp = HOTP(secret: user.secret) else { return false; }
/// guard let some next = hotp.verify(code, counter: user.counter) else { return false; }
/// user.counter = next;
/// ```
public struct HOTP {
    private var key: SymmetricKey;
    private var hash: OTPAlgorithm;
    private var length: Int64;

    /// Creates a generator. Returns null if the secret is empty or
    /// `digits` is not 6, 7 or 8.
    public init(secret secret: SymmetricKey, algorithm algorithm: OTPAlgorithm = .SHA1, digits digits: Int64 = 6)? {
        if secret.count == 0 or digits < 6 or digits > 8 { return null; }
        self.key = secret;
        self.hash = algorithm;
        self.length = digits;
    }

    /// The secret shared with the user's device.
    public var secret: SymmetricKey { self.key }

    public var algorithm: OTPAlgorithm { self.hash }

    /// The length of a code.
    public var digits: Int64 { self.length }

    /// The code for `counter`, with leading zeros. The counter is treated
    /// as unsigned.
    public func code(for counter: Int64) -> String {
        let message = counter.toBytesBigEndian();
        let mac = match self.hash {
            .SHA1 => HMAC[crypto.digest.SHA1].authenticate(message, using: self.key).bytes,
            .SHA256 => HMAC[crypto.digest.SHA256].authenticate(message, using: self.key).bytes,
            .SHA512 => HMAC[crypto.digest.SHA512].authenticate(message, using: self.key).bytes
        };
        // Dynamic truncation (RFC 4226 §5.3): the last four bits say where
        // in the MAC to read 31 bits.
        let offset = Int64(from: mac(mac.count - 1) & 0x0f);
        var value: Int64 = 0;
        for i in 0..<4 { value = (value << 8) | Int64(from: mac(offset + i)); }
        value = value & 0x7fffffff;

        var digits: [UInt8] = [];
        for _ in 0..<self.length {
            digits.insert(0x30 + UInt8(truncating: value % 10), at: 0);
            value = value / 10;
        }
        String(fromUtf8Unchecked: digits)
    }

    /// Checks `code` against `counter` and the `lookAhead` counters after
    /// it. Returns the counter to expect next, one past the match, or null
    /// if none matches.
    ///
    /// Store the returned counter before letting the user in, or the same
    /// code works again. Limit the attempts too: six digits are quickly
    /// guessed by someone who may keep trying.
    public func verify(code: String, counter counter: Int64, lookAhead lookAhead: Int64 = 3) -> Int64? {
        if lookAhead < 0 { return null; }
        for step in 0..=lookAhead {
            if codesMatch(code, self.code(for: counter + step)) { return .Some(counter + step + 1); }
        }
        null
    }

    /// The `otpauth://` link that authenticator apps read from a QR code.
    /// `issuer` is the name of the service and `account` the user's.
    public func provisioningURI(issuer issuer: String, account account: String, counter counter: Int64 = 0) -> String {
        otpauthURI("hotp", self, issuer, account, "counter=\(counter)")
    }
}

/// Time-based one-time passwords (RFC 6238): what Google Authenticator,
/// 1Password and the like show.
///
/// # Examples
///
/// ```
/// // Enrolling: store the secret, show the link as a QR code
/// let secret = TOTP.randomSecret();
/// let totp = TOTP(secret: secret).expect("defaults are valid");
/// showQR(totp.provisioningURI(issuer: "Example", account: "ana@example.com"));
///
/// // Logging in
/// guard let some step = totp.verify(code, after: user.lastStep) else { return false; }
/// user.lastStep = step;   // so that the code can't be used again
/// ```
public struct TOTP {
    private var hotp: HOTP;
    private var seconds: Int64;

    /// Creates a generator whose codes change every `period` seconds. The
    /// defaults are what every authenticator app supports; some ignore any
    /// others and show wrong codes. Returns null if the secret is empty,
    /// `digits` is not 6, 7 or 8, or `period` is below 1.
    public init(
        secret secret: SymmetricKey, algorithm algorithm: OTPAlgorithm = .SHA1, digits digits: Int64 = 6, period period: Int64 = 30
    )? {
        if period < 1 { return null; }
        guard let some hotp = HOTP(secret: secret, algorithm: algorithm, digits: digits) else { return null; }
        self.hotp = hotp;
        self.seconds = period;
    }

    /// A fresh 20-byte secret, the length RFC 4226 recommends.
    public static func randomSecret() -> SymmetricKey { SymmetricKey.random(count: 20).expect("20 is a valid length") }

    /// The secret shared with the user's device.
    public var secret: SymmetricKey { self.hotp.secret }

    public var algorithm: OTPAlgorithm { self.hotp.algorithm }

    /// The length of a code.
    public var digits: Int64 { self.hotp.digits }

    /// How long each code lasts, in seconds.
    public var period: Int64 { self.seconds }

    /// The code for the current time.
    public func code() -> String { self.code(at: currentUnixTime()) }

    /// The code for `time`, in seconds since 1970 (UTC).
    public func code(at time: Int64) -> String { self.hotp.code(for: self.step(at: time)) }

    /// Checks `code` against the current time. See `verify(_:at:)`.
    public func verify(code: String, after lastStep: Int64? = null, window window: Int64 = 1) -> Int64? {
        self.verify(code, at: currentUnixTime(), after: lastStep, window: window)
    }

    /// Checks `code` against `time`, in seconds since 1970 (UTC), and
    /// `window` periods to either side, for clocks that disagree and users
    /// who type slowly. Returns the number of the period it matched, or
    /// null.
    ///
    /// Store that number and pass it as `after` next time: codes of that
    /// period and earlier are then refused, so nobody who saw a code can
    /// use it a second time. Limit the attempts too.
    public func verify(code: String, at time: Int64, after lastStep: Int64? = null, window window: Int64 = 1) -> Int64? {
        let current = self.step(at: time);
        for step in (current - window)..=(current + window) {
            if let some last = lastStep {
                if step <= last { continue; }
            }
            if codesMatch(code, self.hotp.code(for: step)) { return .Some(step); }
        }
        null
    }

    /// The `otpauth://` link that authenticator apps read from a QR code.
    /// `issuer` is the name of the service and `account` the user's. It
    /// contains the secret, so treat it like one.
    public func provisioningURI(issuer issuer: String, account account: String) -> String {
        otpauthURI("totp", self.hotp, issuer, account, "period=\(self.seconds)")
    }

    /// The number of the period that `time` falls in, rounding down.
    func step(at time: Int64) -> Int64 {
        let step = time / self.seconds;
        if time % self.seconds < 0 { step - 1 } else { step }
    }
}

/// Compares two codes without giving away through timing how many digits
/// were right.
func codesMatch(given: String, expected: String) -> Bool {
    let a = given.toBytes();
    let b = expected.toBytes();
    if a.count != b.count { return false; }
    var difference: UInt8 = 0;
    for i in 0..<a.count { difference = difference | (a(i) ^ b(i)); }
    difference == 0
}

func otpauthURI(kind: String, hotp: HOTP, issuer: String, account: String, last: String) -> String {
    let service = Percent.encode(issuer, set: PercentEncodeSet.component);
    let name = Percent.encode(account, set: PercentEncodeSet.component);
    let algorithm = match hotp.algorithm { .SHA1 => "SHA1", .SHA256 => "SHA256", .SHA512 => "SHA512" };
    let secret = Base32.encode(hotp.secret.bytes);
    "otpauth://\(kind)/\(service):\(name)?secret=\(secret)&issuer=\(service)&algorithm=\(algorithm)&digits=\(hotp.digits)&\(last)"
}

/// Base32 (RFC 4648 §6), the form secrets are shown and typed in.
///
/// # Examples
///
/// ```
/// let shown = Base32.encode(secret.bytes);          // "JBSWY3DPEHPK3PXP"
/// guard let some bytes = Base32.decode("jbsw y3dp ehpk 3pxp") else { … }
/// let secret = SymmetricKey(bytes: bytes);
/// ```
public struct Base32 {
    /// Encodes without `=` padding, which authenticator apps don't want.
    public static func encode(bytes: &Slice[UInt8]) -> String {
        var out: [UInt8] = [];
        var buffer: UInt64 = 0;
        var bits: Int64 = 0;
        for byte in bytes {
            buffer = ((buffer << 8) | UInt64(from: byte)) & 0xffff;
            bits += 8;
            while bits >= 5 {
                bits -= 5;
                out.append(Base32.digit((buffer >> bits) & 31));
            }
        }
        if bits > 0 { out.append(Base32.digit((buffer << (5 - bits)) & 31)); }
        String(fromUtf8Unchecked: out)
    }

    /// Decodes either case, ignoring spaces, hyphens and trailing `=`, as
    /// people type secrets in groups. Returns null for any other character
    /// or an impossible length.
    public static func decode(text: String) -> Array[UInt8]? {
        var out: [UInt8] = [];
        var buffer: UInt64 = 0;
        var bits: Int64 = 0;
        var count: Int64 = 0;
        var hasEnded = false;
        for c in text.toBytes() {
            if c == 0x20 or c == 0x2d { continue; }
            if c == 0x3d { hasEnded = true; continue; }
            if hasEnded { return null; }
            guard let some value = Base32.value(c) else { return null; }
            buffer = ((buffer << 5) | value) & 0xffff;
            bits += 5;
            count += 1;
            if bits >= 8 {
                bits -= 8;
                out.append(UInt8(truncating: buffer >> bits));
            }
        }
        // 1, 3 and 6 characters past a multiple of 8 hold no whole byte
        // more than one fewer would.
        let rest = count % 8;
        if rest == 1 or rest == 3 or rest == 6 { return null; }
        .Some(out)
    }

    static func digit(value: UInt64) -> UInt8 {
        // A–Z, then 2–7.
        UInt8(truncating: if value < 26 { value + 0x41 } else { value - 26 + 0x32 })
    }

    static func value(c: UInt8) -> UInt64? {
        if c >= 0x41 and c <= 0x5a { return .Some(UInt64(from: c - 0x41)); }
        if c >= 0x61 and c <= 0x7a { return .Some(UInt64(from: c - 0x61)); }
        if c >= 0x32 and c <= 0x37 { return .Some(UInt64(from: c - 0x32) + 26); }
        null
    }
}

@extern(.C, mangleName: "time")
func libcTime(consuming result: Int64) -> Int64

/// Seconds since 1970 (UTC) by the system clock.
func currentUnixTime() -> Int64 { unsafe libcTime(0) }
