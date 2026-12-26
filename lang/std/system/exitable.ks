// Process exit codes and the `Exitable` protocol for `@main` return types.
//
// A `@main` function may return any `Exitable` type. The compiler synthesizes
// the real C `main` as a wrapper that calls `report()` on whatever `@main`
// returns and uses the resulting `ExitCode` as the process exit status.

module std.system

import std.numeric.(Int8, Int16, Int32, Int64, UInt8, UInt16, UInt32, UInt64)
import std.text.(Formattable)
import std.core.(Bool, Equatable, ExpressibleByIntLiteral)
import std.result.(Result)
import std.streams.(eprintln)

/// A process exit code.
///
/// Conventionally `0` means success and any non-zero value means failure. Only
/// the low 8 bits survive on POSIX (`WEXITSTATUS`), so the meaningful range is
/// `0`–`255`. The byte is private; build one with `ExitCode(_:)` or use the
/// `.success` / `.failure` constants.
@builtin(.ExitCode)
public struct ExitCode: ExpressibleByIntLiteral, Equatable {
    // Signed `lang.i8` backing: a returned code sign-extends into the C `int`
    // exactly the way `Process.exit(-1)` truncates to 255. The synthesized `@main`
    // wrapper reads this field directly.
    private var rawValue: lang.i8

    /// Builds an exit code from a byte. `Process.exit(-1)`-style codes are spelled
    /// `ExitCode(255)`.
    public init(value: UInt8) {
        self.rawValue = value.raw
    }

    /// The conventional success code, `0`.
    public static var success: ExitCode { ExitCode(0) }

    /// The conventional generic-failure code, `1`.
    public static var failure: ExitCode { ExitCode(1) }

    /// The code as a byte, `0`–`255`.
    public var value: UInt8 { UInt8(intLiteral: lang.cast_i8_i64(self.rawValue)) }

    /// True for `0`, the conventional success code.
    public var isSuccess: Bool { self.value == 0 }

    /// `Process.exit(2)` takes a literal. Only the low 8 bits are kept, as
    /// `WEXITSTATUS` does.
    public init(intLiteral value: lang.i64) {
        self.rawValue = lang.cast_i64_i8(value)
    }

    public func isEqual(to other: ExitCode) -> Bool { self.value == other.value }
}


/// A type that a `@main` function may return: it knows how to produce a process
/// exit code.
///
/// The compiler synthesizes C `main` as a wrapper that calls `report()` on the
/// value `@main` returns. `report()` is `consuming` so move-only conformers
/// (e.g. `Result`) can move out their payload.
@builtin(.Exitable)
public protocol Exitable {
    /// Produce the process exit code for this value.
    @builtin(.ExitableReport)
    consuming func report() -> ExitCode
}

extend ExitCode: Exitable {
    consuming func report() -> ExitCode { self }
}

// ============================================================================
// Integer conformances — a returned integer is its own exit code (low 8 bits).
// Declared here (retroactively) so std.numeric needn't depend on std.system.
// ============================================================================

extend Int8: Exitable {
    consuming func report() -> ExitCode { ExitCode(UInt8(truncating: self)) }
}
extend Int16: Exitable {
    consuming func report() -> ExitCode { ExitCode(UInt8(truncating: self)) }
}
extend Int32: Exitable {
    consuming func report() -> ExitCode { ExitCode(UInt8(truncating: self)) }
}
extend Int64: Exitable {
    consuming func report() -> ExitCode { ExitCode(UInt8(truncating: self)) }
}
extend UInt8: Exitable {
    consuming func report() -> ExitCode { ExitCode(self) }
}
extend UInt16: Exitable {
    consuming func report() -> ExitCode { ExitCode(UInt8(truncating: self)) }
}
extend UInt32: Exitable {
    consuming func report() -> ExitCode { ExitCode(UInt8(truncating: self)) }
}
extend UInt64: Exitable {
    consuming func report() -> ExitCode { ExitCode(UInt8(truncating: self)) }
}

// ============================================================================
// Structural singletons. `()` — a `main` with no explicit return, and the `.Ok`
// payload of `main() throws E` — exits 0. `!` is uninhabited, so its `report()`
// is never reached; the conformance only lets `!` satisfy an `Exitable` bound.
// ============================================================================

extend (): Exitable {
    consuming func report() -> ExitCode { ExitCode.success }
}
extend !: Exitable {
    consuming func report() -> ExitCode { ExitCode.failure } // unreachable
}

// ============================================================================
// Throwing `main`: `main() throws E` desugars to `Result[(), E]`, but the
// conformance is generic over any `Exitable` `Ok` type — on `.Ok(value)` the
// value's own `report()` gives the exit code (`()` → 0); on `.Err` the error is
// printed to stderr and the process exits non-zero.
// ============================================================================

extend Result[T, E]: Exitable where T: Exitable, E: Formattable, E: Copyable {
    consuming func report() -> ExitCode {
        match self {
            .Ok(value)  => value.report(),
            .Err(error) => {
                 eprintln(error);
                ExitCode.failure
            }
        }
    }
}
