// Calling protocols
// The protocols behind `some (A) -> R`: anything callable, by how it may be
// called. See docs/plans/closure-types/closure-types-design.md.

module std.core

/// A value that can be called at least once, consuming it.
///
/// The weakest of the three calling protocols, like Rust's `FnOnce`: every
/// callable conforms, because a value that can be called many times can
/// also be called once. `some consuming (A) -> R` is sugar for a generic
/// `F: ConsumingCallable` with `F.Args = (A,)` and `F.Result = R`.
///
/// Calling `f(x)` on a value whose type conforms dispatches to the strongest
/// call its type offers: `call`, then `callMutating`, then `callOnce`.
///
/// # Examples
///
/// ```
/// struct Greeting { let name: String }
///
/// extend Greeting: ConsumingCallable {
///     type Args = ();
///     type Result = String;
///     public consuming func callOnce(args: ()) -> String { "hi " + self.name }
/// }
///
/// func run(consuming f: some consuming () -> String) -> String { f() }
/// ```
@builtin(.ConsumingCallableProtocol)
public protocol ConsumingCallable {
    /// The argument tuple: `(A, B)` for a two-parameter call, `()` for none.
    /// A `mutating` parameter is a `&mutating A` element.
    @builtin(.CallableArgs)
    type Args

    /// What a call returns.
    @builtin(.CallableResult)
    type Result

    /// Calls the value, consuming it.
    @builtin(.ConsumingCallableCallMethod)
    consuming func callOnce(args: Args) -> Result
}

/// A value that can be called many times, each call with exclusive access.
///
/// Like Rust's `FnMut`: the body may update the value's own state between
/// calls. `some mutating (A) -> R` is sugar for a generic `F:
/// MutatingCallable` with `F.Args = (A,)` and `F.Result = R`.
@builtin(.MutatingCallableProtocol)
public protocol MutatingCallable: ConsumingCallable {
    /// Calls the value through exclusive access.
    @builtin(.MutatingCallableCallMethod)
    mutating func callMutating(args: Args) -> Result
}

/// A value that can be called many times through shared access.
///
/// Like Rust's `Fn`: the strongest calling protocol. `some (A) -> R` is sugar
/// for a generic `F: Callable` with `F.Args = (A,)` and `F.Result = R`.
@builtin(.CallableProtocol)
public protocol Callable: MutatingCallable {
    /// Calls the value.
    @builtin(.CallableCallMethod)
    func call(args: Args) -> Result
}

extend MutatingCallable {
    /// A one-shot call of a many-shot value: call it once, then drop it.
    public consuming func callOnce(args: Args) -> Result {
        var callee = self;
        callee.callMutating(args)
    }
}

extend Callable {
    /// An exclusive call of a shared-call value is just a call.
    public mutating func callMutating(args: Args) -> Result {
        self.call(args)
    }
}
