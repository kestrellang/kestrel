# Kestrel Compiler Error Codes

> Generated from the compiler source (diagnostic descriptors in `lib/`) on
> 2026-07-01, updated 2026-07-17. Every code below corresponds to a descriptor
> or emit site in the compiler; message templates use `{name}`-style
> placeholders for interpolated values. Unless marked *(warning)*, a code is an
> error. Each code maps to exactly one diagnostic (enforced by a unit test in
> `kestrel-analyze`).

Most diagnostics print as `message [E-code]` with source labels. Inference
errors carry a code per kind (E102–E118 below); the detailed message comes from
the type checker, and the code is assigned in one place,
`InferError::code` in `kestrel-type-infer/src/error.rs`.

## Contents

- [E001–E012 — Control flow & definite initialization](#e001e012--control-flow--definite-initialization)
- [E100–E141 — Type checking, names, parameters & literals](#e100e141--type-checking-names-parameters--literals)
- [E200–E215 — Mutability, access modes & assignment](#e200e215--mutability-access-modes--assignment)
- [E300–E321 — Patterns & exhaustiveness](#e300e321--patterns--exhaustiveness)
- [E400–E409, E411–E479 — Declarations, generics & protocol conformance](#e400e409-e411e479--declarations-generics--protocol-conformance)
- [E480–E499 — References & escape checking](#e480e499--references--escape-checking)
- [E500–E509 — Moves & ownership](#e500e509--moves--ownership)
- [E600–E614, E623 — Closures, externs & declaration shape](#e600e614-e623--closures-externs--declaration-shape)
- [E615–E618 — Entry point](#e615e618--entry-point)
- [E619–E622 — Place accessors](#e619e622--place-accessors)
- [E624–E626 — Closure kinds](#e624e626--closure-kinds)
- [E641–E646 — `unsafe`](#e641e646--unsafe)
- [E647 — C callbacks](#e647--c-callbacks)
- [E700–E710 — String & character literals, escapes, format specs](#e700e710--string--character-literals-escapes-format-specs)
- [E800–E813 — Syntax](#e800e813--syntax)
- [E900–E999 — Attributes & derives](#e900e999--attributes--derives)

---

## E001–E012 — Control flow & definite initialization

| Code | Message | Explanation |
|---|---|---|
| E001 | function '{name}' does not return a value on all code paths | A function with a return type has a path that falls off the end without returning. |
| E002 *(warning)* | unreachable code | Code after a `return`, `break`, `continue`, `throw`, or other diverging statement can never run. |
| E003 | guard else block must diverge (return, break, continue, or throw) | The `else` of a `guard` must exit the scope; execution cannot fall through it. |
| E004 | access to uninitialized variable '{name}' | A variable is read before any assignment gives it a value. |
| E005 | initializer does not initialize all fields: {field_list} · initializer does not give 'self' a value | An `init` can finish without assigning every stored field, whether it is declared in the struct or in an extension. An enum's or a protocol extension's `init` has no fields to set, so it must assign `self` (or delegate). |
| E006 | cannot assign to 'let' field '{name}' more than once | Inside `init`, a `let` field may only be assigned once. |
| E007 | cannot read field '{name}' before it is initialized | An `init` body reads a field that has not been assigned yet. |
| E008 | cannot use 'self' before all fields are initialized · cannot use 'self' before it has a value | Whole-`self` uses (`let s = self`, passing or capturing `self`, calling a method, subscript or computed property) read every field, so every field must be set first. |
| E009 | cannot return before all fields are initialized · cannot return before 'self' has a value | An `init` has an early `return` while some fields are still unassigned. |
| E010 | '{keyword}' outside of loop | `break`/`continue` used where no loop encloses it. |
| E011 | undeclared label '{label}' | `break`/`continue` names a loop label that no enclosing loop declares. |
| E012 | `{keyword}` can't appear on the right side of `{op}` | The right side of `and`/`or`/`??` runs inside the short-circuit closure, so `try`, `throw` and `return` there would leave that closure instead of the function, and `break`/`continue` would leave it instead of the loop. A jump aimed at a loop written inside the right side, or anything inside a closure written there, is fine. Bind the value first, move the `try` to the left side, or write the branch as an `if`/`guard`/`match`. |

## E100–E141 — Type checking, names, parameters & literals

| Code | Message | Explanation |
|---|---|---|
| E100 | *(retired umbrella)* | Used to cover every inference error. Now carried only by an internal error that is never shown (an expression HIR lowering already reported); each kind below has its own code. |
| E101 | {kind} condition must be Bool | An `if`/`while`/`guard` condition has a non-`Bool` type. |
| E102 | no member '{name}' on type '{type}' | The member, associated type or tuple element does not exist on the receiver's type (includes tuple index out of bounds and member access on a primitive). When the receiver is an `Indirection` wrapper that peeled, the message names the receiver as written and adds "or its pointee '{pointee}'". |
| E103 | ambiguous member / call to '{name}' | More than one candidate fits equally well. |
| E104 | implicit member '.{name}' not found | `.Case` / `.member` has no match on the expected type. |
| E105 | could not infer type / cannot infer type parameter | Nothing determines the type; add an annotation. |
| E106 | the type of this value must be known here | A member is accessed on a value whose type nothing to its left determined (bidi ruling D3; Rust E0282). Annotate where the value is defined. |
| E107 | does not conform to protocol | A type does not satisfy a required conformance or where clause. Types written in declarations (fields, params, aliases, cases) are checked too. |
| E108 | implicit 'it' parameter requires single-parameter context | `it` was used where the closure's expected type does not take exactly one parameter. |
| E109 | type mismatch | The value's type is not the one the context requires (also: a mutating closure where a non-mutating one is expected). |
| E113 | wrong number of arguments / wrong label / no matching overload / ambiguous trailing closure | The call's shape (arity, argument labels, type-argument count) fits no declaration, or a trailing closure could fill more than one closure-typed parameter. |
| E114 | literal not accepted | The literal's kind cannot be written as the expected type. |
| E115 | member '{name}' is not accessible / '{name}' can only be used through its syntax | Visibility forbids the access from this scope, or the member is (or implements) a `@sugarOnly` requirement named outside its protocol's module. |
| E116 | wrong kind of member use | A static member used on an instance, an instance method on a type, a type parameter as a value, or a method not called. |
| E117 | infinite type | Unification would build a recursive type. |
| E118 | opaque return type error | A circular `some P` return, or a `some P` that hides a non-`Copyable` type. |
| E110 | duplicate binding '{name}' in parameter pattern | The same name is bound twice in one parameter's destructuring pattern. |
| E111 | tuple pattern has {n} elements but type has {m} | A tuple-destructuring parameter doesn't match the tuple type's arity. |
| E112 | tuple pattern used with non-tuple type | A parameter uses tuple destructuring but its type is not a tuple. |
| E120 | character literal '{c}' is not ASCII, so it is not one \`{type}\` byte | A character literal typed as an 8-bit integer (`let b: UInt8 = 'é'`) must be ASCII; a wider character is several UTF-8 bytes. Patterns are checked too. |
| E121 | integer literal out of range for \`{type}\` | The literal cannot be represented by the resolved integer type; it would silently wrap. Pattern literals and range bounds are checked against the matched type. |
| E122 | unsupported unary operator '{op}' | The operator's protocol lang item (`@builtin(.…OperatorProtocol)`) is missing — usually the standard library is not imported. |
| E124 | unsupported postfix operator '{op}' | Same, for a postfix operator. |
| E125 | unsupported binary operator '{op}' | Same, for a binary operator. |
| E126 | unsupported compound assignment operator '{op}' | Same, for a compound assignment (`op=`). |
| E127 | \`for\` loop requires the \`Iterable\` protocol | `for` desugars through the `@builtin(.IterableProtocol)` lang item, which is missing (no standard library). |
| E128 | \`try\` expression requires the \`Tryable\` protocol | `try` desugars through the `@builtin(.TryableProtocol)` lang item, which is missing. |
| E129 | string interpolation requires the standard library | Interpolation builds a `DefaultStringInterpolation`, a standard-library lang item. |
| E130 | variable '{name}' does not accept type arguments | `x[T]` where `x` names a local or parameter. |
| E131 | empty type argument list | `f[]` — a type argument list needs at least one type. |
| E132 | undefined name '{path}' | A value path does not resolve in scope. |
| E133 | ambiguous name '{path}' | A value path resolves to several unrelated declarations; qualify it. |
| E134 | 'Self' is only valid inside a type, extension, or protocol body | `Self` in an expression outside any type scope. |
| E135 | cannot use 'self' in static method / free function | `self` outside an instance method. |
| E136 | cannot call 'init' outside of an initializer | `self.init(…)` delegation is only valid inside another initializer. |
| E137 | undeclared variable '{name}' | An assignment target names no binding in scope. |
| E138 | 'Self' is not valid in this scope | `Self` in a type position outside any type scope. |
| E139 | '{name}' is not a type | A type annotation names a value or module. |
| E140 | negative bound on an opaque type must be 'Copyable' or 'Static' | `some P and not Q` only supports `not Copyable` and `not Static`. |
| E141 | {name} is not defined | A type operator's lang item (`Optional`, `Result`, …) or the default existential box (`AnyBox`, for plain `any P`) is missing; is the standard library imported? |
| E142 *(warning)* | implicit parameter 'it' shadows the 'it' of an enclosing closure | A closure written without a parameter list uses `it` inside another such closure; the inner `it` is the inner closure's own parameter. Name one of the parameters to make the intent explicit. |
| E143 *(warning)* | implicit parameter 'it' shadows the outer binding 'it' | A closure's implicit `it` hides an outer `let it` or parameter named `it`; the closure uses its own parameter, never the outer binding. |
| E144 | protocol '{name}' cannot be used as a type; write 'any {name}' for a boxed existential or 'some {name}' for an opaque type | A protocol names a type only through `any` (a boxed existential) or `some` (an opaque type). Bounds (`T: P`, `some P`, `any P`) and `extend P` are unaffected. |
| E145 | '{member}' cannot be called on '{any P}': {reason} | A protocol requirement that can't go through an existential's function table: `it is a static requirement`, `it is generic`, `it uses 'Self' as a parameter or return type`, or `it mentions associated type '{A}', which '{any P}' leaves unbound`. Emitted by type inference. |
| E146 | '{any P}' does not conform to '{P}': {why} | An existential passed where `T: P` is needed, but `any P: P` doesn't hold: a requirement can't be called through the table and has no `@existentialOnly` default, or the box lacks the access a requirement needs. Emitted by type inference. |
| E147 | cannot convert '{from}' to '{to}': existentials in different boxes are different types | `any[A] P` and `any[B] P` are unrelated types; boxes are never converted into each other. Emitted by type inference. |
| E148 | cannot call {consuming/mutating} method '{m}' on '{any P}': {reason} / cannot consume the payload of '{any P}': {reason} | The existential's box doesn't grant the access the call needs: `consuming` (and `consuming x as? T`) needs `ConsumingIndirection` (shared boxes can't give up their payload), `mutating` needs `MutableIndirection`. Suggests `any[OwnedBox] P`. Calls: type inference; `consuming as?`: the `type_test` analyzer. |
| E149 *(warning)* | cast from '{any P}' to '{T}' always fails: '{T}' does not conform to '{P}' | `x as? T`, `x is T` or an `is T` pattern whose target can't conform to every bound, so it never matches. |
| E150 | '{protocol}' has no associated type named '{name}' | An `any P[Name = T]` bound pins an associated type the protocol (and its parents) doesn't declare. |
| E151 | cannot convert '{T}' to '{any P[A = X]}': its '{A}' is '{Y}' | A value converted to an existential that pins an associated type the value's own type binds differently. Emitted by type inference. |
| E152 | 'is' needs an existential on the left: '{T}' {is known at compile time / is a generic parameter} | `x is T` (and `as?`, `is` patterns) only test an existential's payload. A concrete type's answer is static; a generic parameter is rejected for now. |
| E153 | an 'is' pattern binds a borrow of the payload, so it cannot be 'var' | `var c is Circle`: the binding refers to the payload in place. |
| E154 | '{type}' in an 'any' bound is not a protocol | Every bound of `any` must be a protocol. |
| E156 | a slice cannot be assigned as a whole | The target of an assignment is unsized (`xs(1..<3) = ys`, a `Slice[T]` place), as in Rust. Copy into it with `xs(1..<3).assign(from: ys)` (lengths must match) or resize with `replaceSubrange`. |
| E157 | \`?.\` requires a type that conforms to \`OptionalChain\`, found '{T}' | `a?.b` on a value with no payload to chain on (not an `Optional`, a `Result`, or another `OptionalChain` type). Use `.` for a non-optional value. Emitted by type inference. |
| E158 | can't consume through \`?.\` on a place | A chain on a variable or field lends its payload by reference, so a `consuming` method or argument can't take it. Move the value out first: `a.take()?.…`. Emitted by the `optional_chain` analyzer. |
| E159 | {construct} requires the \`{Builtin}\` lang item | Compiler-generated code (a `for` loop, `try`, `throw`, an operator, `?.`, `as?`, `lazy`, a format spec, a failable `init`) needs a lang item that no declaration carries the `@builtin(.X)` tag for. Usually the standard library is not imported; a `--no-std` program must declare and tag the item itself. Emitted by HIR lowering. |
| E160 | a \`let\` condition can't be joined with \`and\` | `if let .Some(e) = end and start < e`: `and` binds tighter than the `let`, so the whole `end and start < e` would be the value matched, with `e` not yet bound. Separate conditions with `,` (`if let .Some(e) = end, start < e`); parenthesize to match against a `Bool` `and`. Applies to `if`, `guard` and `while`. Emitted by HIR lowering. |

### Example — E109 (type mismatch)

```kestrel
func pick(cond: Bool) -> Int64 {
    if cond { 42 } else { "hello" }  // error[E109]: both branches must have the same type
}
```

### Example — E121 (integer literal out of range)

```kestrel
let tiny: Int8 = 200  // error[E121]: integer literal out of range for `Int8`
                      // Int8 holds -128...127
```

## E200–E215 — Mutability, access modes & assignment

| Code | Message | Explanation |
|---|---|---|
| E200 | cannot assign to immutable variable '{name}' | Assignment to a `let` binding; declare it `var` to mutate. |
| E201 | cannot assign to immutable field '{name}' | Assignment to a `let` field, to a field without a setter, or through an immutable base (`s.items(0).x = 1` with `let s`). |
| E202 | cannot assign to this expression | The left-hand side of the assignment is not an assignable place (e.g. a call result or literal). |
| E203 | cannot pass immutable binding '{name}' to 'mutating' parameter · cannot call `mutating` closure '{name}': it is bound with 'let' | A `let` binding can't be handed to a parameter that mutates it. Calling a `mutating`-kind closure is an exclusive use of whatever holds it, so it must live in a `var` (or a `mutating` parameter). An argument for a `&mutating T` field or enum payload follows the same rule. |
| E204 | cannot pass immutable field '{name}' to 'mutating' parameter | An immutable field can't be passed where mutation is required. |
| E205 | cannot pass temporary value to 'mutating' parameter | A temporary (rvalue) has no place to write the mutation back to. |
| E206 | *(declared; not currently emitted)* | Reserved: passing a `let` binding to a `consuming` parameter. |
| E207 | cannot call a 'mutating' method through a shared reference | A `&T` reference is read-only; mutating calls need `&mutating` or an owned `var`. |
| E208 | cannot assign through a shared reference | Writing through `&T` is not allowed; take `&mutating` instead. |
| E209 | a ref binding must be a simple \`let\` | A borrow initializer (`let r = &x`) can't be combined with `var` or a destructuring pattern. |
| E210 | cannot take a \`&mutating\` borrow of immutable variable '{name}' | Mutable borrows need a mutable place (`var`, mutable field, or `Pointer.mutatingValue`). |
| E211 | *(retired)* | Was "\`&\` pattern bindings are not supported in this position". `&` binders are now allowed in every pattern position; a `let` destructure of a temporary is rejected as E499 instead. |
| E214 | cannot assign to failable/throwing place '{name}' | A failable (`var first?: T`, `subscript(...)? -> T`) or throwing (`-> T throws E`) property or subscript can't be assigned: the place may not exist. Write through its `mutating ref` with a `&mutating` payload binder. A failable member that declares `set` accepts plain `=` (its `newValue` is `Optional[T]`, so `dict(k) = null` removes); compound assignment (`dict(k) += 1`) is still E214, since it needs the current value. |
| E213 | left-hand side of compound assignment is not assignable | `a op= b` needs a place (variable, field, subscript) on the left. |
| E215 | cannot tell whether this sets reference field '{name}' or writes through it | In an `init`, the first assignment to a reference field sets what it refers to and every later one writes through it. Here the field is set on only some of the paths that arrive (one `if` branch, or an earlier pass of a loop). Set it on every path or on none before this line. |
| E212 | *(retired)* | Was "closure cannot capture non-Static binding '{name}'". Retired with closure kinds (docs/design/closures.md): a view-kind closure's environment is frame-bound, so it may capture ref bindings and non-`Static` values freely. The owning tier keeps the rejection under E624. |

## E300–E321 — Patterns & exhaustiveness

| Code | Message | Explanation |
|---|---|---|
| E300 | refutable pattern in let binding | A `let` pattern must always match; use `if let` / `guard let` for patterns that can fail. |
| E301 | refutable pattern in for-loop binding | A `for` loop pattern must match every element the iterator produces. |
| E302 *(warning)* | this pattern always matches | An `if let` whose pattern is irrefutable — the condition is pointless. |
| E303 *(warning)* | this pattern always matches | A `match` arm before the end that always matches makes later arms dead. |
| E304 | empty match on inhabited type | A `match` with no arms is only legal on uninhabited types. |
| E305 | non-exhaustive match: missing {cases} | The `match` does not cover every possible value; the message lists missing cases. |
| E306 *(warning)* | unreachable pattern | This pattern can never match because earlier arms cover it. |
| E307 *(warning)* | overlapping range patterns | Two range patterns overlap; the later one is partly shadowed. |
| E308 *(warning)* | this pattern always matches | An irrefutable `while let` loops forever (or should be `while true`). |
| E309 *(warning)* | this pattern always matches | An irrefutable `guard let` never takes the `else` branch. |
| E310 | duplicate binding '{name}' in pattern | The same name is bound twice within a single pattern. |
| E311 | float literal in pattern | Float equality is unreliable; match on an integer or a range instead. |
| E312 | unknown enum case '{name}' on type '{ty}' | The pattern names a case the enum doesn't have. |
| E313 | variant '{name}' takes {expected} argument(s), got {got} | Payload pattern arity doesn't match the enum case. |
| E314 | tuple pattern has {pat} elements but type has {ty} | Tuple pattern arity doesn't match the matched tuple type. |
| E315 | inconsistent bindings across or-pattern alternatives | Every `|` alternative must bind the same names with the same types. |
| E316 | *(retired)* | String-literal matches no longer warn; an `if` chain costs the same per arm. |
| E317 | only one rest pattern (\`..\`) is allowed per tuple pattern | A tuple pattern can elide one run of elements, not two. |
| E318 | invalid range bounds: start must be less than or equal to end | A range pattern whose bounds are reversed matches nothing. |
| E319 | nested @ patterns are not allowed | `a @ (b @ p)` — bind one name per pattern. |
| E320 | struct \`{type}\` has no field \`{field}\` | A struct pattern names a field the struct does not declare. |
| E321 | pattern does not cover field(s) {fields} | A struct pattern without `..` must mention every field. |

### Example — E305 (non-exhaustive match)

```kestrel
func unwrap(opt: Int64?) -> Int64 {
    match opt {          // error[E305]: non-exhaustive match: missing null case
        some x => x
    }
}
```

## E400–E409, E411–E479 — Declarations, generics & protocol conformance

| Code | Message | Explanation |
|---|---|---|
| E400 | duplicate @builtin(.{feature}): already declared by '{name}' | Two declarations carry the same `@builtin` annotation. A lang item is identified by its annotation alone, so only the first (in declaration order) is used. |
| E401 | @builtin(.{feature}) is reserved for the standard library | With a stdlib loaded, only declarations in `std` may claim a lang item; the annotation is ignored. `--no-std` programs declare their own. |
| E402 | '{B}' cannot box an existential: {reason} | `any[B] P` names a box that cannot hold a raw existential. `B` needs exactly one type parameter without a default (any others must have one), declared `not Sized`, a conformance to `Box`, and no stored field holding `T` by value. Reasons: `it must have exactly one type parameter without a default`, `its type parameter is not declared 'not Sized'`, `it does not conform to 'Box'`, `field '{f}' stores '{T}' by value`. |
| E403 | '{T}' may be unsized here ('where {T}: not Sized'), so it can only be used behind a pointer or as the last stored field | A `not Sized` type parameter used by value in a signature or a non-tail field. Move by-value members into an extension `where T: Sized`. |
| E404 | the box in 'any[...]' is written without type arguments: '{suggestion}' / must name a box type | `any[B] P` takes the box unapplied (`any[RcBox] P`, not `any[RcBox[T]] P`), and it must be a type name. Emitted by HIR lowering. |
| E405 | property '{name}' must lend a reference (\`ref\` / \`mutating ref\`) to satisfy protocol '{proto}' | The protocol requires `{ ref }` or `{ ref mutating ref }`, and the witness is a computed property without that accessor (a `get` returns a copy, not the place). Declare the ref accessor, or make the property stored. |
| E406 | indirect enums require the standard library | Boxing a recursive case uses `std.memory.OwnedBox`, which `--no-std` programs lack. |
| E407 | indirect enum '{name}' contains itself with different type arguments | Polymorphic recursion (`case Nest(Nested[Array[T]])` in `Nested[T]`): every level would need a new instantiation. |
| E408 | opaque return type of '{name}' contains itself | Functions whose `some P` bodies wrap each other's opaque returns (`g` returns `W(inner: h())`, `h` returns `W(inner: g())`) describe an infinite type. |
| E409 | `indirect` has no effect: enum '{name}' has no recursive case | *(warning)* An `indirect enum` none of whose cases contains the enum boxes nothing. |
| E410 | '{type}' binds '{proto}.{name}' to '{actual}', but protocol '{req}' requires '{expected}' | A protocol's `where Self.P.Name = X` pins an associated type for every conformer, including conformers of its refinements; this one binds it to something else. |
| E411 | duplicate method '{name}': defined on both the type and an extension | An extension redefines a method the type already declares. |
| E412 | duplicate method '{name}' in extensions of '{type}' | Two extensions of the same type instantiation define the same method. |
| E413 | computed properties must use 'var' | A computed property (with `get`/`set`) can't be declared `let`. |
| E414 | this file has no `module` declaration | A file that declares anything must start with a `module` line; without one its names leak into every other module. |
| E415 | enums cannot have stored fields | Enums carry data in case payloads, not stored fields. |
| E416 | static stored properties not supported in generic types | A stored static has one storage cell, so it cannot belong to a generic type (`Box[Int64].count` and `Box[String].count` would have to be one cell or many). This also applies in any `extend` of a generic type, `extend Box[Int64]` included, and in protocol extensions, whose `Self` is generic. Use a computed static instead (Swift's rule). |
| E417 | protocol method '{method}' in '{protocol}' cannot have a body | Protocol requirements are signatures only; put default bodies in a protocol extension. |
| E418 | '{name}' cannot be static in this context | `static` is not allowed at module level. |
| E419 | @builtin(.{feature}) must be a marker protocol (no required methods or types) | Builtin language-feature protocols cannot declare requirements. |
| E420 | fields of '{type_name}' do not conform to '{protocol}' | A field-checked conformance (e.g. `FFISafe`) requires every stored field to conform too. |
| E421 | *(retired)* | Conforming to a child protocol now conforms to its parents; a missing parent requirement is E454. |
| E422 | enum '{enum_name}' cannot conform to protocol '{protocol_name}' | This protocol is restricted to non-enum types. |
| E423 | cannot conform to \`{protocol_name}\` and opt out of \`Copyable\` | A conformance that requires `Copyable` conflicts with `: not Copyable`. |
| E424 | '{name}' is not a language feature protocol | `not P` (negative conformance) is only allowed for language-feature protocols like `Copyable`. |
| E425 | '{type}' conforms to Copyable but contains non-Copyable field '{field}' | A `Copyable` type must be copyable field-by-field. |
| E426 | duplicate {kind} signature: {signature} | Two functions/inits/subscripts have identical signatures — overloads must differ. |
| E427 | duplicate enum case '{case_name}' | The same case name is declared twice in one enum. |
| E428 | duplicate label '{label}' in case '{case_name}' | An enum case payload uses the same label twice. |
| E429 | recursive enum requires `indirect` | A case payload contains the enum itself by value (directly, or through a tuple, struct field or `Optional`); mark the enum `indirect` to box its recursive cases. |
| E430 | return type of '{name}' is less visible than the function | A `public` function can't expose a non-public type in its return. |
| E431 | parameter type in '{name}' is less visible than the function | A `public` function can't take a non-public parameter type. |
| E432 | aliased type in '{name}' is less visible than the type alias | A `public` alias can't point at a non-public type. |
| E433 | field '{name}' has type less visible than the field | A `public` field can't have a non-public type. |
| E434 | duplicate type parameter name '{name}' | The same generic parameter name appears twice in one parameter list. |
| E435 | type parameter '{without}' without default follows '{with_default}' which has a default | Defaulted type parameters must come last. |
| E436 | bound '{type_name}' is a {type_kind}, not a protocol | Generic bounds (`T: X`) must name protocols. |
| E437 | undeclared type parameter '{name}' in where clause | The `where` clause constrains a name that isn't a type parameter in scope. |
| E438 | too few/too many type arguments for '{name}': expected {n}, got {m} | Wrong number of generic arguments (also: the type doesn't accept arguments at all). |
| E439 | type parameter '{name}' shadows outer type parameter | A nested declaration reuses an enclosing generic parameter's name. |
| E440 | no associated type '{name}' on '{type}' | A `where` clause projects an associated type the bound protocol doesn't declare — as a bound subject (`T.X: P`) or as an equality's left side (`T.X = Y`), where no declared bound of `T` and no bound in the same clause declares `X`. |
| E441 | type alias '{name}' cannot have bounds outside a protocol | Bounded `type` aliases (associated types) belong in protocol bodies only. |
| E442 | type alias '{name}' requires a type definition | Outside a protocol, `type X` needs `= SomeType`. |
| E443 | '{type_name}' does not conform to '{protocol_name}' | A qualified associated-type binding (`T.[P].X`) names a protocol `T` doesn't conform to. |
| E444 | protocol '{protocol}' has no associated type '{type_name}' | A qualified binding names a member the protocol doesn't declare. |
| E445 | associated type '{name}' is ambiguous between protocols: {list} | Multiple conformed protocols declare the same associated type; qualify it. |
| E446 | *(retired)* | Was never emitted; an associated type that breaks its bound is E457. |
| E447 | circular type alias: '{A}' -> ... -> '{A}' | Type aliases form a resolution cycle. |
| E448 *(warning)* | *(reserved; not currently emitted)* | Type alias contains an inferred type. |
| E449 | struct '{name}' cannot contain itself | A struct storing itself by value would have infinite size. |
| E450 | circular struct containment: '{A}' -> ... -> '{A}' | Structs contain each other by value in a cycle. |
| E451 | circular generic constraint: '{A}' -> ... -> '{A}' | `where` clauses form a constraint cycle. |
| E452 | cannot extend '{name}' | Only structs, enums, and protocols can be extended (or the target type doesn't exist). |
| E453 | wrong number of type parameters for '{name}': expected {n}, got {m} | An extension's generic parameter count doesn't match the target type. |
| E454 | type '{type}' does not implement method '{method}' from protocol '{proto}' | A declared conformance is missing a required method. |
| E455 | type '{type}' does not provide associated type '{name}' from protocol '{proto}' | A conformance is missing a required associated-type binding. |
| E456 | property '{name}' has wrong type for protocol '{proto}' | A witness property's type doesn't match the protocol requirement. |
| E457 | type '{bound}' does not satisfy bound '{proto}' on associated type '{name}' | The associated type chosen for a conformance breaks a bound the protocol puts on it, inline (`type Element: Equatable`) or in a `where` clause. |
| E458 | method '{name}' has wrong return type for protocol '{proto}' | A witness method's return type doesn't match the requirement. |
| E459 | circular protocol inheritance: '{A}' -> ... -> '{A}' | Protocols inherit from each other in a cycle. |
| E460 | property '{name}' requires a setter to satisfy protocol '{proto}' | The protocol requires `get set` but the witness property is read-only. |
| E461 | unknown attribute '{name}' (; did you mean '@{x}'?) | An `@attribute` isn't in the attribute registry (`kestrel-ast-builder/src/attrs/registry.rs`). An error since 0.18: a misspelled attribute used to be a warning and then did nothing. |
| E462 | conflicting associated type '{name}' inherited by protocol '{proto}' | Two inherited protocols declare incompatible versions of the same associated type. |
| E463 | method '{name}' is ambiguous: satisfies requirements of multiple protocols ({list}) | One method would witness several unrelated protocols; implement each conformance in its own `extend Type: Protocol` block. |
| E464 | init has wrong effect for protocol '{proto}' | A witness `init`'s failability/throwing effect doesn't match the protocol requirement. |
| E465 | *(retired in 0.19)* | Was "indirect enums are not yet supported"; `indirect enum` is implemented. The ID stays reserved. |
| E466 | 'some' (opaque type) is not allowed in a field type | Opaque `some P` types can only appear in return position. |
| E467 | method '{name}' shadows the stored field '{name}' of '{type}' | A zero-arg extension method with a stored field's name would recurse instead of reading the field. |
| E469 | parameter '{param}' of method '{name}' has the wrong convention for protocol '{proto}' | A witness parameter's convention (`consuming`/`mutating`/plain) must match the requirement's exactly, like the receiver (E477). |
| E470 | @builtin(.{feature}) binds '{box}', which does not conform to '{protocol}' | A box binding in `std.memory.box_bindings` names a box that can't do what its feature needs: `ClosureBox`/`ClassBox` need `SharedBox`, `AnyBox` needs `Box`, `IndirectBox` and `Owned` need `Box` and `ConsumingIndirection`. Also "must name a box type" when the alias does not resolve to one. |
| E473 | struct \`{name}\` already has a deinit | A type may declare at most one `deinit`. |
| E474 | duplicate definition of {kind} '{name}' | Two declarations of the same kind share a name in the same scope. |
| E475 | '{name}' is already defined as a {original_kind} | A name is reused by a declaration of a different kind (e.g. struct vs func). |
| E476 | cannot find type '{name}' in this scope | A type annotation names a type that doesn't resolve. (Also emitted by HIR lowering for the same condition.) |
| E477 | method '{name}' has wrong receiver kind for protocol '{proto}' · '{name}' satisfies a \`{ get }\` requirement with a \`modifying\` accessor for protocol '{proto}' | The witness's receiver (`mutating`/`consuming`/plain) must match the requirement's exactly — a plain method no longer satisfies a `mutating` or `consuming` requirement, and a property whose read mutates `self` can't satisfy a `{ get }` requirement. |
| E478 | 'static' is redundant here | Global (module-level) properties are already static. |
| E479 | associated type '{name}' in where clause is ambiguous: '{type}' is bound by {protocols}, which each declare '{name}' | An equality clause `T.X = Y` where two or more protocols bound on `T` in the same clause each declare `X`. A where-clause path has no protocol-qualified form, so the clause is ignored. |

### Example — E412 (duplicate extension method)

```kestrel
struct Box { var value: Int64 }

extend Box { func show() -> String { "a" } }
extend Box { func show() -> String { "b" } }  // error[E412]: duplicate method 'show'
                                              // in extensions of 'Box'
```

### Example — E429 (recursive enum)

```kestrel
enum Tree {             // error[E429]: recursive enum requires `indirect`
    case leaf(Int64)
    case node(Tree, Tree)
}

indirect enum Tree2 {   // OK: `node` is stored behind a box
    case leaf(Int64)
    case node(Tree2, Tree2)
}
```

### Example — E454 (missing protocol method)

```kestrel
protocol Describable { func describe() -> String }

struct Point { var x: Int64; var y: Int64 }

extend Point: Describable { }  // error[E454]: type 'Point' does not implement
                               // method 'describe' from protocol 'Describable'
```

## E480–E499 — References & escape checking

References (`&T` / `&mutating T`) are second-class: they can't be stored, and
a returned reference must outlive the call. The escape checker (E494–E498)
runs on MIR and tracks each reference's *root provenance* — including
references and closures laundered through structs, enums, and tuples.

**E480–E487 and E489 are positional rejections** — "a reference type is not
allowed *here*". They are emitted from HIR lowering
(`kestrel-hir-lower/src/ty.rs`, `RefPosition::code_and_message`), not by an
analyzer, so they carry a codespan code rather than a registry descriptor.
Which of them can fire depends on the entry point's `RefPolicy`: aggregate
positions are legal since stage 2b except from STRICT entries (type-alias RHS,
protocol/extension-target arguments, where-clause types).

| Code | Message | Explanation |
|---|---|---|
| E480 | a reference-typed parameter must be written `x: &T` or `x: &mutating T` | `x: &T` borrows like `x: T`, `x: &mutating T` mutably borrows like `mutating x: T` (also in function types and closure params). Rejected when combined with a `mutating`/`consuming` keyword or written through a type alias. |
| E481 | reference return types are not supported yet | Legal since stage 1; the code is retained for the positions still rejected. |
| E482 | references cannot be stored in bindings | A `var`/`let` annotation may not be `&T`. An aggregate that *wraps* a reference is legal. |
| E483 | references cannot be stored in fields | Struct/enum fields, including enum case payloads (payloads classify as Field, not Param). Legal since 2b except from STRICT entries. |
| E484 | references cannot be stored in tuples | Tuple elements. Legal since 2b except from STRICT entries. |
| E485 | references cannot be used as type arguments | Generic arguments (`Array[&T]`). Legal since 2b except from STRICT entries. See also E492, the inference-time form. |
| E486 | reference returns are not supported in function types yet | `() -> &T` as a *type*, not a declaration. |
| E487 | a reference cannot reference a reference | `&&T` / `&mutating &T`. Reported once for the whole cluster; fixing the nesting then surfaces the positional error, if any. |
| E489 | reference types cannot be used here | The catch-all position — alias RHS, where-clause types, protocol bounds. |
| E488 | a borrow expression is only allowed as a \`let\` initializer | `&x` is not a free-standing expression; parameters already borrow by signature. |
| E490 | a throwing function cannot return a reference | `throws` wraps the return in `Result`, and a reference can't live in an enum payload. |
| E491 | a reference-returning function cannot be used as a value | `-> &T` is a return convention, not part of a function type; call it instead of storing it. A function type may take refs (`xs.refs().map { … }`); only returning one is rejected. |
| E492 | a reference cannot be a generic type argument | That would store the reference; bind the value first to store an owned copy. |
| E493 | ambiguous borrow source for the returned reference | The compiler can't tell which parameter the returned `&T` borrows from. |
| E494 | cannot return this reference/closure: it borrows local '{name}', which does not outlive the call | A reference (or a closure/value carrying one) rooted in a local would dangle after return. Also reported for one kept in an initializer's `self` or a `mutating` parameter. |
| E495 | returning \`&mutating\` requires a mutable root | A `&mutating` return needs a `mutating` receiver/parameter or `Pointer.mutatingValue` as its root; statics and `.value` don't qualify. |
| E496 | cannot return a reference rooted at consuming parameter '{name}': it is destroyed when the call returns | Consuming parameters die with the call, so references into them can't escape. |
| E497 | a reference cannot stay live across a control-flow merge in this version | A reference may not cross an `if`/`match`/loop boundary (current-version limitation). This includes an arm whose result is a reference to an unsized type (`&StringSlice`), which cannot decay, and rebinding a shared-ref `var` inside a branch or loop ("ref binding '{name}' cannot be rebound inside a branch or loop in this version"). |
| E498 | cannot consume {value} while a reference into it is live | Destroying or moving a value would leave an outstanding reference dangling. Covers a bare named reference (`let r = &x`, live until its last mention; MIR verifier) and a reference carried inside a struct, enum or tuple value, including one returned by a call that borrowed `x` (`let w = walk(bag)`), which keeps `x` frozen until the carrier leaves scope or is moved away (move-tracking analyzer). Also covers a reference a pattern binds out of a call result (`if let some v = bag.first`), live until its last read (MIR, `ref_consume_check`). |
| E499 | cannot borrow a temporary value · \`&\` pattern binding would borrow a temporary | `&` needs a named place; temporaries and get/set members have no stable storage to borrow. A `let` destructure with `&` binders must destructure a named place. |

### Example — E494 (escaping reference)

```kestrel
struct Box { var value: Int64 }

func dangling() -> &Int64 {
    let box = Box(value: 42)
    box.value     // error[E494]: cannot return this reference: it borrows
                  // local `box`, which does not outlive the call
}
```

Only parameter-rooted or `Pointer`-derived references can be returned. The
same rule rejects returning a closure that captures a local (the closure's
environment is rooted at its captures).

## E500–E509 — Moves & ownership

These apply to non-`Copyable` types, which move instead of copy.

| Code | Message | Explanation |
|---|---|---|
| E500 | use of moved value '{name}' | The value was consumed (moved) earlier and then used again, including later in the same call (`f(x, x)` with two `consuming` parameters). |
| E501 | value '{name}' may have been moved | The value is moved on some control-flow paths but not others, then used. |
| E502 | {kind} '{type_name}' has Cloneable field '{field_name}' but does not conform to Cloneable | Containers of `Cloneable` fields must themselves conform to `Cloneable`. |
| E503 | cannot move '{name}' out of a borrowed value · a function that consumes a non-copyable `{ty}` cannot be used as a function value | A non-copyable value can't be moved out of a place you only borrow (e.g. a plain `x: T` parameter, or through get/set accessors). A call through a function value only lends its arguments, so a function that consumes a move-only one can't be such a value. |
| E504 *(warning)* | returned reference points into local '{name}', whose storage dies when the function returns | A `Pointer`-derived reference into dead stack storage escapes (unverified pointer territory). |
| E505 | static variable '{name}' has non-Static type '{ty}' | A global lives for the whole program, so its type must be `Static` (reference-free). |
| E506 | cannot move captured value '{name}' out of a closure | A `normal` / `mutating` / `any` / `any mutating` closure may be called more than once but holds a single non-copyable value, so its body can't move that capture out. **Lifted inside an `any consuming` body** — a one-shot closure runs at most once, so moving captures out is exactly what it is for. |
| E507 | cannot move / consume / destroy '{name}' while a closure capturing it is live · a closure viewing '{name}' cannot outlive '{name}' | The freeze rule (docs/design/closures.md). While a live `normal` / `mutating` closure carries a view of a place, that place cannot be moved, passed to a `consuming` parameter, or `deinit`ed, and a value carrying the view cannot be stored into a longer-lived binding. Plain reassignment stays legal. The closure analogue of E498. |
| E508 *(warning)* | `Cloneable` type `{name}` has a `deinit` that calls `{extern}`; mark it `@observabledrop` | Emitted after monomorphization. A `Cloneable` type whose `deinit` reaches an observable extern (closing a file or socket) may have a copy dropped early by the copy lifetime passes; `@observabledrop` keeps its drops at scope end. See `docs/plans/observable_drop/observable_drop-design.md`. |
| E509 | a reference to '{name}' is stored somewhere that outlives '{name}' · a reference to a temporary is stored somewhere that outlives it | A value carrying a reference to `x` (written `&x`, or borrowed by a `&T` slot as in `View(r: x)`) is stored where it outlives `x`, so the reference would dangle: a binding in an outer scope, a `mutating` parameter or receiver, or the writable argument of a call that keeps its `&T` parameter. A `mutating` parameter can't keep a parameter lent as a plain `T` either: declare it `&T`. A call's result counts as a reference to a temporary when every argument it could point into is one (`o = wrap(make())`, `o = [x].first`). If another argument could be the source (`o = find(xs, "key")`), it is allowed. Returns are covered by E494. |
| E510 | cannot consume '{name}' while the same call borrows it | One call passes a non-Copyable value both to a borrowing (or `mutating`) parameter or receiver and to a `consuming` parameter, as in `f(x, x)`. |
| E511 | cannot move a field out of '{type}', which has a deinit | Moving a non-Copyable field out of a value would take it apart without running its type's `deinit`. Borrow or copy the field instead. |
| E512 | passing a '{view}' to a borrowed '{owned}' parameter copies it | Warning. A borrowed parameter that names an owned type (`x: String`) converts a view argument (`&StringSlice`) through `DecaysFrom`, copying it. The callee only reads, so a `&StringSlice` parameter would borrow the view in place. |
| E513 | cannot store a reference to '{place}' inside '{name}' itself | A reference (or a `normal`/`mutating` closure viewing a place) into a value is stored in a field of that same value (`self.r = .Some(&self.n)`). It points at the value's current storage, so moving or copying the value leaves it dangling. Store an index, or a `Pointer` into heap storage the value owns. |
| E514 | Copyable type '{type_name}' cannot have a deinit | A plain Copyable struct or enum is copied bitwise at every use, so its `deinit` would run once per copy (double-close, double-free). Mark the type `: not Copyable` (move-only) or `: Cloneable` (copies go through `clone()`). A type already non-Copyable through a field may declare `deinit`. |

### Example — E500 / E501 (use after move)

```kestrel
struct Res: not Copyable { var id: Int64 }

func consume(consuming r: Res) { }

func useTwice(consuming r: Res) {
    consume(r)
    consume(r)      // error[E500]: use of moved value 'r'
}

func maybeUse(consuming r: Res, cond: Bool) {
    if cond { consume(r) }
    consume(r)      // error[E501]: value 'r' may have been moved
}
```

### Example — E503 (move out of borrow)

```kestrel
struct Res: not Copyable { var id: Int64 }

func steal(r: Res) -> Res {   // `r: Res` borrows by default
    r                          // error[E503]: cannot move 'r' out of a borrowed value
}                              // fix: declare the parameter `consuming r: Res`
```

### Example — E506 (move captured value out of closure)

```kestrel
struct Res: not Copyable { var id: Int64 }

func runNormal(f: () -> Res) -> Int64 { f().id }

func capture() {
    let r = Res(id: 7)
    let n = runNormal({ () in r })   // error[E506]: cannot move captured value 'r'
                                     //              out of a closure
}

// The same literal is legal against an `any consuming` expected type:
func runOnce(consuming f: any consuming () -> Res) -> Int64 { f().id }
```

### Example — E507 (freeze rule)

```kestrel
struct Res: not Copyable { var id: Int64 }

func sink(consuming r: Res) { }

func frozen() {
    let r = Res(id: 1)
    let f = { r.id }   // a normal closure captures a VIEW of `r.id`
    sink(r)            // error[E507]: cannot consume 'r.id' while a closure
                       //              capturing it is live
    f()
}

func outlives() -> Int64 {
    var g: () -> Int64 = { () in 0 }
    if true {
        let r = Res(id: 9)
        g = { r.id }   // error[E507]: a closure viewing 'r.id' cannot outlive 'r.id'
    }                  // `r` dies here; `g` would dangle
    g()
}
```

## E600–E614, E623 — Closures, externs & declaration shape

| Code | Message | Explanation |
|---|---|---|
| E600 | *(reserved — not emitted)* | The check moved into the constraint solver, where an arity-mismatched `it` surfaces as inference error **E108**. The code is held so it is not reallocated. |
| E601 | closure has {actual} parameters, but expected {expected} | The closure's parameter count doesn't match the expected function type. |
| E602 | *(reserved — not implemented)* | Closure escape analysis; the descriptor is registered but no emit site exists yet. |
| E603 | cannot assign to captured variable '{name}' / cannot mutate captured variable '{name}' | A **normal** closure captures read-only views, so any write to a place rooted at a capture is rejected: an assignment (`x = v`, `c.n = 5`), a compound assignment (`x += 1`), a `mutating` method (`xs.append(1)`), a `mutating` argument, or a write inside a nested `mutating` closure. The note points at the fix: give the closure a `mutating` expected type (e.g. `mutating () -> ()`) to write back to the original, or fold the value and return it. Lifted for `mutating` (its views are `&mutating`), `any mutating` and `any consuming` (they own their captures mutably). An `any` closure owns its captures but shares them, so a write needs `any mutating`. |
| E604 | cannot assign to closure parameter '{name}' | Closure parameters are immutable. In practice the general mutability check reports E200 for the same assignment first. |
| E605 | parameter/return type does not conform to FFISafe | `@extern` signatures may only use FFI-safe types. |
| E606 | could not infer type for closure parameter | The closure needs type context (annotate the parameter or the binding). Emitted only when inference reported no other error, so a closure with no context usually shows E105 instead. |
| E607 | subscript must have at least one parameter | Subscripts index by something; zero-parameter subscripts aren't allowed. |
| E608 | subscript must have a body | Subscript declarations outside protocols need an implementation. |
| E609 | @extern functions cannot be generic | Generic functions have no stable ABI to export. |
| E610 | @extern functions cannot have a body | Extern functions are implemented in external code. |
| E611 | @{extern\|export} function parameter '{name}' must be passed by value (consuming) or by reference (&T) | `mutating x: T` on an `@extern` or `@export` function. C takes `x: T` by value; write `x: &mutating T` for a `T*`. |
| E612 | '@extern' needs a calling convention: '@extern(.C)' | Reported by attribute validation (the registry's missing-argument check, keeping its pre-registry code). |
| E613 | required parameter '{name}' cannot follow parameter '{default_name}' which has a default value | Defaulted parameters must come last. |
| E614 | default value cannot reference parameter '{name}' | Defaults are evaluated at each call site and can't see other parameters. |
| E623 | function '{name}' requires a body | A non-protocol, non-extern function was declared without a body. |

### Example — E601 (closure arity)

```kestrel
let inc: (Int64) -> Int64 = { (a, b) in a }
// error[E601]: closure has 2 parameters, but expected 1
```

`{ it + 1 }` against a two-parameter type is the same mistake, but it is caught
by the solver and reported as **E108**, not E600.

## E615–E618 — Entry point

An executable build (`kestrel build`, `flock build`/`run`) requires exactly one
`@main` function. `@main` may return `()`, `!`, or any type conforming to
`Exitable` (e.g. `ExitCode`, integer types, `Result[(), E]` for throwing mains).

| Code | Message | Explanation |
|---|---|---|
| E615 | \`@main\` on '{name}' must be a free function | `@main` is only allowed on a free (module-level) function, not a method. |
| E616 | \`@main\` function '{name}' has an invalid return type | The return type must be `()`, `!`, or conform to `Exitable`. |
| E617 | more than one \`@main\` in this build | Two functions are marked `@main`; an executable has exactly one entry point. |
| E618 | no entry point: an executable build requires a \`@main\` function | Building an executable with no `@main` anywhere in the program. |
| E627 | \`@main\` function '{name}' cannot take parameters | The entry point is called with no arguments; read program arguments through the standard library instead. |
| E628 | extensions cannot add stored properties | An `extend` block declares a non-static stored `var`/`let`. A type's storage is fixed by its declaration; use a computed property or a `static` one. |
| E629 | cannot find '{path}' / module '{path}' has no member '{name}' | An `import` names no module (nor, as `import A.B.T`, a member of one), or a selective import names a member the module does not have. |
| E630 | '{name}' is a {kind}, not a protocol | A conformance list entry (`struct S: P`, `extend T: P`, `protocol Q: P`) names a struct, enum or other non-protocol type. |
| E631 | default argument value depends on itself | A parameter's default value calls the same function without passing that argument, so inlining the default would never end. Pass the argument explicitly in the recursive call. |
| E632 | parameter '{param}' of method '{method}' has the wrong type for protocol '{proto}' | A conformance's method has the requirement's arity and labels but a different parameter type. |
| E633 | global initializer depends on itself: '{a}' -> ... -> '{a}' | A global's initializer reads that global, directly or through other globals' initializers, so no initialization order exists. |
| E634 | nested type '{nested}' cannot use type parameter '{name}' of an enclosing type | A struct or enum declared inside a generic type refers to the container's type parameter. Nested types do not inherit those parameters; declare one on the nested type instead. |
| E635 | overlapping exclusive access in one call | A place passed as a `mutating` argument (or receiver) is also written by a `mutating` closure argument of the same call. Passing one place to two `mutating` parameters (`swap(s, s)`) is allowed, and a read-only argument or read capture sees the value at the call. |

### Example

```kestrel
@main
func run() {           // OK — exactly one free @main
    println("hello")
}

struct App {
    @main func go() { }   // error[E615]: `@main` must be a free function
}

@main
func other() -> String {  // error[E616]: String does not conform to Exitable
    "done"
}
// a second free `@main` anywhere in the build   → error[E617]
// an executable build with no `@main` at all    → error[E618]
```

## E619–E622, E636–E639 — Accessors, observers and `lazy`

These govern `get` / `modifying get` / `set` / `ref` / `modifying ref` /
`mutating ref` accessor blocks, `willSet` / `didSet` observers, failable
members and `lazy` properties.

| Code | Message | Explanation |
|---|---|---|
| E619 | duplicate read provider: this member declares more than one of \`get\`, \`modifying get\`, \`ref\` and \`modifying ref\` | Reads need exactly one provider. Also reported as "\`get\` is written more than once on this member" when one read clause is repeated. |
| E620 | duplicate write provider: this member declares both \`set\` and \`mutating ref\` | Writes need exactly one provider. A failable member may declare both: `mutating ref` serves `&mutating` binders, `set` serves plain `=`. Also reported when a write clause or observer (`set`, `didSet`, …) is written twice. |
| E621 | a protocol requires \`ref\` / \`mutating ref\` with bodyless clauses, and only a protocol extension gives their bodies; \`modifying\` accessors are not allowed in either | A protocol requires a place with bodyless clauses (`var value: T { ref mutating ref }`), and a protocol extension may give default bodies (`extend P { var value: T { ref { … } } }`). A body in the protocol itself, a bodyless clause in an extension, and `modifying` accessors are rejected. |
| E622 | this member has a write provider but no read provider | A `set`/`mutating ref` without a read provider; add one. |
| E636 | \`modifying\` accessors need an instance receiver | A static member or global has no `self` to modify; use a plain `get` / `ref`. |
| E637 | a failable/throwing member needs a read accessor · a throwing place cannot have a \`set\` accessor | A failable member (`var x?: T`, `subscript(...)? -> T`) reads as `Optional`, a throwing one (`-> T throws E` with accessors) as `Result`. Write through either with a `mutating ref` (`Optional[&mutating T]` / `Result[&mutating T, E]`) and a `&mutating` payload binder. A failable member may also declare `set`, which receives `Optional[T]`; a throwing one may not. |
| E638 | (varies) | `willSet` / `didSet` on anything but an instance stored `var` of a struct or enum: a `let`, static or global property, a subscript, a failable member, a protocol member, or mixed with `get`/`set`/`ref`. Also `return` in an observer body, which would skip the store. |
| E639 | (varies) | `lazy` on anything but an instance `var` of a struct or enum with a type annotation and an `= expr` initializer and no accessors; also a `lazy` property whose type isn't Copyable. |
| E640 | a \`ref\` accessor needs a body outside a protocol | A bodyless `ref` / `mutating ref` only declares a protocol requirement. Write `ref { … }`, or drop the accessor block for a stored property. |

## E624–E626 — Closure kinds

A function type may name a closure *kind* — `mutating (T) -> U`,
`any (T) -> U`, `any mutating (T) -> U`, `any consuming (T) -> U`; an unmarked
type is the *normal* kind. The `any` kinds box an owned environment. The kind fixes how the closure holds its captures and how it may be
called — see [memory-model/closures.md](memory-model/closures.md).

| Code | Message | Explanation |
|---|---|---|
| E624 | closure kind mismatch: expected {expected}, found {actual} | The closure value's kind does not pass where the expected kind is required. Besides the same-kind diagonal, only `normal → mutating`, `any → normal`, `any → mutating`, `any → any mutating`, `any → any consuming`, `any mutating → mutating` and `any mutating → any consuming` are accepted. |
| E624 | an owning closure cannot capture '{name}': it carries a reference | An `any` / `any mutating` / `any consuming` literal snapshots its captures into an environment that may outlive the frame, so it cannot capture a ref binding or any other non-`Static` value. Copy the referenced value into a `let` first and capture that. |
| E625 | a '{kind}' closure parameter must have the '{kind}' access mode | A `mutating` / `any mutating` parameter must be declared `mutating`, and an `any consuming` parameter `consuming` — the kind dictates the access the callee needs to call it. |
| E626 | stored {field / enum case} '{name}' cannot hold a '{kind}' closure | A stored field or enum payload (directly, in a tuple, or through a type alias) cannot have a normal or `mutating` function type: a view closure keeps views into the frame that created it, and a stored one could leave that frame through a `mutating` method. Write `any`, `any mutating` or `any consuming` so the closure owns its captures. Generic storage (`[() -> ()]`) is rejected by the `Static` bound instead (E107): view closures are not `Static`. See [design/closure-fields.md](design/closure-fields.md). |

### Example — E624 (passing table)

```kestrel
func takesConsuming(consuming f: any consuming () -> Int64) -> Int64 { f() }

func demo(x: Int64) -> Int64 {
    let n: () -> Int64 = { x };
    takesConsuming(n)
    // error[E624]: closure kind mismatch: expected an 'any consuming' closure,
    //              found a normal closure
}
```

A normal or `mutating` closure holds *views* of the enclosing frame, so it
owns nothing an `any` slot could take. An `any consuming` closure is one-shot
and fits only an `any consuming` slot. An `any` closure passes everywhere: its
environment is owned and shared. An `any mutating` closure passes to
`mutating` and `any consuming` slots.

### Example — E625 (kind / access-mode pairing)

```kestrel
func each(action: mutating (Int64) -> ()) { }
// error[E625]: a 'mutating' closure parameter must have the 'mutating' access mode

func eachOk(mutating action: mutating (Int64) -> ()) { }   // ok
```

## E641–E646 — `unsafe`

See [language/unsafe.md](language/unsafe.md). An unsafe context is the operand of `unsafe expr` or the body of `unsafe { … }`; the body of an `unsafe func` is not one.

| Code | Message | Explanation |
|---|---|---|
| E641 | [extern function ]'{name}' is unsafe and requires an \`unsafe\` expression or block | A use (call, property read, initializer, subscript, or naming it as a value) of an `unsafe` declaration, a pointer-access `lang` intrinsic, or an `@extern` function, outside an unsafe context. |
| E641 | calling a C function value is unsafe and requires an \`unsafe\` expression or block | A call through a value of C function type (`@extern(.C) (…) -> …`) outside an unsafe context: nothing checks that its address is a live C function of that type. |
| E642 | unnecessary \`unsafe\`: it covers no unsafe operation | **Warning.** The region contains no unsafe use. A use marks only the innermost `unsafe` around it, so an `unsafe` wrapping another one is reported too. |
| E643 | '{name}' is unsafe, but the requirement it satisfies in protocol '{proto}' is not | Generic code calls the requirement without `unsafe`, so its witness can't need it. Mark the requirement `unsafe` or make the witness safe. |
| E644 | '{proto}' is an unsafe protocol; write the conformance as \`unsafe {proto}\` | Conforming to an `unsafe protocol` vouches for its contract (e.g. `ArrayMatchable`'s in-bounds indices), so it is written `T: unsafe P`. |
| E645 | '{proto}' is not an unsafe protocol; \`unsafe\` here has no effect | **Warning.** `unsafe P` on a safe protocol. |
| E646 | only a computed property can be \`unsafe\` | `unsafe` on a stored field. Unsafe fields aren't supported; keep the field private and expose an `unsafe` computed property. |

## E647 — C callbacks

See [language/functions.md](language/functions.md#callbacks).

| Code | Message | Explanation |
|---|---|---|
| E647 | '{name}' has no C entry point; a C function type needs a function declared '@export(.C)' or '@extern(.C)' | A C function type `@extern(.C) (…) -> …` holds a C address, so only a function with a C entry point can be named as one. Mark the function `@export(.C)`. (A closure literal has no address at all; that is E624.) |
| E647 | 'NullableCFunction' needs a C function type '@extern(.C) (…) -> …' | `NullableCFunction[F]` holds a C function pointer, so `F` must be a C function type. |

## E700–E710 — String & character literals, escapes, format specs

| Code | Message | Explanation |
|---|---|---|
| E700 | invalid escape sequence \`{seq}\` | Unknown `\x` escape in a string literal. |
| E701 | ASCII escape \`\x{NN}\` is out of range | `\x` escapes must be in `0x00`–`0x7F`. |
| E702 | invalid Unicode escape \`{value}\` | The `\u{...}` value is not a valid Unicode scalar. |
| E703 | incomplete escape sequence at end of string | The string ends in the middle of an escape. |
| E704 | multi-line string content less indented than closing delimiter | Every line must start with at least the closing `"""`'s indentation. |
| E705 | multi-line string opener \`"""\` must be followed by a newline | Content starts on the line after the opening `"""`. |
| E706 | multi-line string closer \`"""\` must be on its own line | Content ends on the line before the closing `"""`. |
| E707 | unterminated string | The string literal is never closed. |
| E708 | invalid format specifier: {detail} | The `:spec` of an interpolation hole does not parse. |
| E709 | empty character literal | `''` — a character literal needs one codepoint. |
| E710 | character literal may only contain one codepoint | `'ab'` — use a string for more than one codepoint. |

## E800–E813 — Syntax

Emitted by the parser (`kestrel-parser`, `syntax_error.rs`). Every syntax
error carries one of these codes; the message names what was expected and
what was found (`expected \`;\`, found identifier`). A missing `;`, `)` or `}`
is reported on the token *before* the gap, where it belongs.

| Code | Message | Explanation |
|---|---|---|
| E800 | expected {tokens}, found {token} | A specific token was required here (e.g. `:` after a parameter name, `=>` in a match arm). |
| E801 | expected \`;\`, found {token} | A statement that is not `if`/`while`/`for`/`loop`/`match` must end with `;` unless it is the block's final value. |
| E802 | expected \`)\` / \`]\` / \`}\`, found {token} | A bracket was opened and never closed. |
| E803 | expected expression, found {token} | An expression was required (after an operator, as an argument, as a statement). |
| E804 | expected identifier after \`.\` | A `.` must be followed by a member name (or a tuple index). |
| E805 | expected expression after \`throw\` | `throw` needs the error value to throw. |
| E806 | expected declaration / member declaration, found {token} | The token cannot begin a declaration in this position (e.g. `init` at the top level, `deinit` in an extension, a statement outside a function). |
| E807 | expected type, found {token} | A type was required (after `:`, `->`, in `[...]` type arguments). |
| E808 | expected pattern, found {token} | A pattern was required (after `let`, `case`-style match arms, parameters). |
| E809 | expected a name, found {token} | A declaration's name is missing; a keyword in name position (`func case()`) is reported here. |
| E810 | associated-type binding '{name} = ...' is only allowed in an 'any' bound | `Item = Int64` inside `[...]` pins an associated type of an existential (`any Iterator[Item = Int64]`); anywhere else it has no meaning. |
| E811 | \`_\` here isn't a placeholder | `_` is a placeholder only inside a call's arguments (`f(_, 1)`, `map(_.name)`). A closure literal is a boundary: inside `{ … }` use `it`. |
| E812 | the 'escaping' closure kind was removed | `escaping (T) -> U` is now spelled `any (T) -> U`: a boxed, shared closure that may outlive the frame. |
| E813 | a consuming closure cannot be a view | A one-shot closure moves its captures out, so it cannot borrow them from the frame. Write `any consuming (T) -> U` to box it. |

## E900–E999 — Attributes & derives

E900–E949 are attributes, E950–E999 are derives. The shape checks (E900–E907,
E914, plus E461 and E612 above) are decided next to the attribute registry
(`kestrel-ast-builder/src/attrs/`) and reported by the `attribute_validation`
analyzer. The derive checks (E950–E958) are the `derive_site` analyzer's.
See `docs/plans/attributes/attributes-design.md`.

| Code | Message | Explanation |
|---|---|---|
| E900 | '@{name}' cannot be applied to {target}; it applies to {targets} | The attribute isn't allowed on this kind of declaration. |
| E901 | duplicate attribute '@{name}' | A non-repeatable attribute is written twice; the second is ignored. `@platform` says "'@platform' appears twice; list every platform in one '@platform(...)'". |
| E902 | '@{name}' needs {what} | A required argument is missing (`@fileconstant` without a path). |
| E903 | '.{case}' is not {a noun}; expected {cases} | An argument has an unknown case or the wrong kind of value (`expected a string literal, found '42'`, `unknown builtin '.Foo'`). |
| E904 | '@{name}' has no argument '{label}' | An unknown, repeated (`argument '{label}' given twice`) or misplaced (`positional argument after a labeled one`) label. |
| E905 | '@{name}' needs a body; {target} has none | `@inline` on a bodiless protocol requirement. |
| E906 | '@{a}' cannot be combined with '@{b}': {reason} | Two attributes that contradict each other (`@inline` + `@extern`, `@main` + `@extern`, `@layout(.Packed)` + `@align`). |
| E907 | '@{name}' takes at most one argument | Too many positional arguments. |
| E908 *(warning)* | '{name}' is deprecated[ since {since}][: {message}][; use '{replacement}' instead] | A use of a `@deprecated` declaration: a call, reference, member access, enum case, or a type named in a body or signature. Not reported inside a declaration that is itself deprecated or unavailable, or nested in one. |
| E909 | '@align({n})' must be a power of two between 1 and 4096 | `@align` takes a power of two; 4096 is the most `posix_memalign` and the stack provide without a special path. |
| E910 | '@nonExhaustive' has no effect: '{name}' is not visible outside its module | An attribute that does not fit this type: `@nonExhaustive` on an enum that isn't `public` (only other modules must add a catch-all arm, so it does nothing); `'@layout(.Packed)' cannot be applied to an enum`; `'@layout(.Packed)' cannot be applied to a type with an unsized tail`; `'@layout(.C)' on an enum needs every case to be payload-less; 'Shape.Circle' has a payload`; `'@existentialOnly' needs a default for a requirement of the protocol it extends` (the attribute is not on a default, in `extend P`, for one of `P`'s requirements). |
| E911 | field '{field}' of packed struct '{name}' is not Copyable; packed fields are copied on every read | Every field of a `@layout(.Packed)` struct must be bitwise `Copyable`: it may sit at a misaligned address, so a read copies it out first. An unsized tail reports E910 only. |
| E912 | cannot borrow '{place}' in place: '{name}' is packed, so the field may be misaligned | `&h.length`, `&mutating h.length`, a `mutating` method on `h.length`, or `h.length` passed to a `mutating` parameter. Copy it first: `var n = h.length`. Reads and whole-field writes are fine. |
| E913 | '{name}' is unavailable[: {message}][; use '{replacement}' instead] | A use of an `@unavailable` declaration. Reported everywhere, including inside other unavailable code. An unavailable protocol requirement needs no witness. |
| E914 *(warning)* | '.{old}' is the old spelling; write '.{New}' | `@platform(.linux)` / `.darwin`: accepted for one release, renamed to `.Linux` / `.Darwin` in 0.18. |
| E950 | cannot find protocol '{P}' | A `@derive` argument doesn't resolve, or resolves to something that isn't a protocol (`'Point' in '@derive' is not a protocol`). |
| E951 | '{P}' cannot be derived; the derivable protocols are Equatable, Hashable, Comparable, Formattable, Defaultable and Cloneable | The protocol has no built-in deriver. `Copyable` says why instead: `'Copyable' is not derived: whether 'Plain' is Copyable follows from its fields`. |
| E952 | cannot derive '{P}' for '{S}': field '{f}' has type '{T}', which is not '{P}' | A field (or enum payload: `payload 'radius' of case 'Circle'`) doesn't conform. For a generic type the derived bound `T: P` is assumed. `Defaultable` skips fields with an initializer and reads only the `@default` case. `Cloneable` needs only `Copyable` fields (`which is not 'Copyable'`), since its `clone()` copies each one. |
| E953 | '{S}' already declares '{P}' | The type also declares the protocol itself, or a member written for it implements a requirement (`'Point' derives 'Equatable' but also implements 'isEqual'; remove one`), or `@derive` names the protocol twice. |
| E954 | '@derive' on an extension needs a type declared in this module | `@derive` on an extension of another module's type, or (0.18) of a type declared in another file; also `cannot derive 'P' for 'S': its last field is unsized`, and `cannot derive 'Cloneable' for 'S': it opts out of 'Copyable'`. |
| E957 | cannot derive 'Defaultable' for '{E}': mark exactly one case '@default' | An enum derives `Defaultable` by building its one `@default` case. |
| E958 | deriving '{P}' requires '{S}' to be '{Q}'; add '{Q}' to '@derive' | A parent protocol doesn't hold. Parents are never derived implicitly: derive them alongside, declare them, or derive them in another `@derive`. |
